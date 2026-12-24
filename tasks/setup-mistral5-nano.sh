#!/usr/bin/env bash
# shellcheck disable=SC1091
# =============================================================================
# setup-mistral5-nano.sh
# Serves mistralai/NemoChonk-Nano-95B-A7B-Preview ("Mistral 5 Nano") on one
# 128 GB box, managed by llama-swap. One script, every variant.
#
# WHY THIS EXISTS
#   The model runs on two different boxes with two different engines, and the
#   shapes are similar enough that two scripts would have drifted (the Gufo
#   line's whole reason for being one script). The per-variant facts live in
#   lib/mistral5-nano-variants.sh as data and this file is the one code path.
#
# NO llama.cpp PATH, ON PURPOSE
#   llama.cpp has real support for this model and ggml-org publishes official
#   GGUFs, and Ollama ships it. None of that is installed here. This is a
#   product decision, not an oversight: a second engine on this box means a
#   second quant ladder, a second MTP flag spelling, and a second set of
#   failure modes, and none of them is what the numbers in the table were
#   measured with. One fully-verified engine per box. The alternative and how
#   to get there are written down in docs/plans/2026-12-20-mistral5-nano.md.
#
# Engine (pinned in versions.yml, read with kw_*):
#   spark-e32       tonyd2wild's E32 recipe clone, pinned commit, driven the
#                   TensorFold way: /srv/<dir>/recipe, upstream install.sh does
#                   the image + fork + venv, llama-swap owns the lifecycle.
#   strix-crucible  jaedync/crucible-strix-halo, pinned tag, installed into
#                   the service dir. Its serve blocks, so llama-swap's cmd can
#                   own it exactly like the Gufo wrapper owns a container.
#                   The engine needs a ROCm 10.2+ HIP runtime. A box with a
#                   supported one uses it; a box without one gets the isolated
#                   private runtime crucible itself pins (see below), so the
#                   row does not depend on the host distro having ROCm.
#
# Workflow (all steps idempotent, converge on a re-run):
#   1. pre-flight in cost order: docker/tooling, llama-swap, the hardware gate
#      (Strix), the GPU-reserve tuning (Strix), and only then what still needs
#      downloading, then free disk for the missing pieces only.
#   2. llama-swap config.yaml writability probe — before any download.
#   3. pinned checkout / install (only what is missing), then the HIP runtime
#      crucible links against: system ROCm if the box has a supported one,
#      otherwise the pinned private runtime crucible downloads.
#   4. weights via the repo's hf CLI, revision recorded (pinned only where the
#      engine requires the bytes).
#   5. render .env + serve/stop wrappers from templates/mistral5-nano/<variant>
#   6. merge the catalog entry additively, raise the global healthCheckTimeout,
#      sync llama-swap (restart only on change), bounded health poll + smoke
#
# Trust boundary: llama-swap (root, ProtectHome=read-only) execs the wrappers
# out of /srv/<dir>, so anyone who can write that directory owns the host. The
# wrappers render from templates in this repo, are mode 0755, and carry no
# secrets — this model needs none, and nothing is substituted from a .env into
# a generated file.
#
# Usage:
#   ./setup-mistral5-nano.sh --variant spark-e32          # install / converge
#   ./setup-mistral5-nano.sh --variant strix-crucible --check
#   ./setup-mistral5-nano.sh --help                       # every flag + fact
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${SCRIPT_DIR}/.."
TEMPLATE_ROOT="${SCRIPT_DIR}/../templates/mistral5-nano"

# shellcheck source=../lib/helpers.sh
source "${SCRIPT_DIR}/../lib/helpers.sh"
# shellcheck source=../lib/mistral5-nano-variants.sh
source "${SCRIPT_DIR}/../lib/mistral5-nano-variants.sh"
# Only strix-crucible needs the Strix gate set; sourcing it is what keeps the
# GPU-reserve question worded the same way setup-strix-halo-tuning.sh words it.
# shellcheck source=../lib/strix-halo-helper.sh
source "${SCRIPT_DIR}/../lib/strix-halo-helper.sh"
# The Spark gates, the pinned-checkout converger, the catalog merge, the sync
# and the smoke test. Named for TensorFold; every one of them is about "a
# pinned recipe checkout driven by llama-swap on a DGX Spark", which is exactly
# what this variant is.
# shellcheck source=../lib/tensorfold-helper.sh
source "${SCRIPT_DIR}/../lib/tensorfold-helper.sh"
# Both helpers define require_free_space, and NOT with the same argument order:
# the Strix one is (path, GB, what), the TensorFold one is (GB, path, what).
# Both guard on declare -F, so whichever is sourced first owns the name and the
# call sites have to match that one — here, Strix's order. Sourcing this before
# the Strix library is a silent disk-gate inversion, so it is written down in
# the source and not left to the reader. If the two helpers ever agree, this
# comment and the guard come out together.

# ── Pins that are not variant-specific ───────────────────────────────────────
# Everything here is a default of an override variable, read from versions.yml.
# No version literal lives in tasks/ (tests/unit/test_versions.py enforces it).
MISTRAL5_NANO_MODEL_REPO="$(kw_pin mistral5-nano package)"
MISTRAL5_NANO_MODEL_REV="${MISTRAL5_NANO_MODEL_REV:-$(kw_pin mistral5-nano version)}"
MISTRAL5_NANO_RECIPE_REPO="$(kw_pin mistral5-nano-e32-recipe package)"
MISTRAL5_NANO_RECIPE_REF="${MISTRAL5_NANO_E32_RECIPE_REF:-$(kw_pin mistral5-nano-e32-recipe digest)}"
MISTRAL5_NANO_E32_IMAGE="${MISTRAL5_NANO_E32_IMAGE:-$(kw_image mistral5-nano-e32-image)}"
MISTRAL5_NANO_E32_FORK_COMMIT="${MISTRAL5_NANO_E32_FORK_COMMIT:-$(kw_pin mistral5-nano-e32-fork digest)}"
MISTRAL5_NANO_E32_WHEEL_COMMIT="${MISTRAL5_NANO_E32_WHEEL_COMMIT:-$(kw_pin mistral5-nano-e32-wheel digest)}"
MISTRAL5_NANO_STRIX_VERSION="${MISTRAL5_NANO_STRIX_VERSION:-$(kw_version crucible)}"
# Where the private ROCm runtime lives, and whether this script may download
# it. auto = install it when the box has no supported HIP runtime (the default,
# and the only setting that converges a fresh Strix Halo box); yes = always
# install it; no = never, which is the operator's own responsibility and is
# reported, not installed. The runtime is pinned inside the crucible checkout
# (tools/crucible_cli/runtime-pin.json), so nothing here carries a ROCm
# version: bumping the crucible tag is what moves it.
MISTRAL5_NANO_STRIX_RUNTIME_DIR="${MISTRAL5_NANO_STRIX_RUNTIME_DIR:-}"
MISTRAL5_NANO_PRIVATE_RUNTIME="${MISTRAL5_NANO_PRIVATE_RUNTIME:-auto}"

# ── Layout shared by every variant ──────────────────────────────────────────
HF_CACHE_DIR="${HF_CACHE_DIR:-${HOME:-/root}/.cache/huggingface}"
LLAMA_SWAP_PORT="${LLAMA_SWAP_PORT:-9292}"
LLAMA_SWAP_DIR="${LLAMA_SWAP_DIR:-/srv/llama-swap}"
MISTRAL5_NANO_E32_VARIANT="${MISTRAL5_NANO_E32_VARIANT:-E32}"
MISTRAL5_NANO_E32_FORKER="${MISTRAL5_NANO_E32_FORKER:-}"
# Where the recipe keeps fork/venv/caches. Not $HOME: llama-swap runs the cmd
# as root with ProtectHome=read-only, so anything under the invoking user's
# home is unwritable to the service (the TensorFold line moved for this reason).
MISTRAL5_NANO_E32_NEMO_HOME="${MISTRAL5_NANO_E32_NEMO_HOME:-}"
MISTRAL5_NANO_E32_MODEL_DIR="${MISTRAL5_NANO_E32_MODEL_DIR:-}"
# Crucible keeps its install (engine + plugins + pack) here, for the same
# ProtectHome reason.
MISTRAL5_NANO_STRIX_DIR="${MISTRAL5_NANO_STRIX_DIR:-}"

GPU_RESERVE_GIB="${GPU_RESERVE_GIB:-120}"
STRIX_HW_CHECK="${STRIX_HW_CHECK:-error}"
STRIX_ALLOW_UNTUNED="${STRIX_ALLOW_UNTUNED:-0}"

FORCE="${FORCE:-0}"
SKIP_SMOKE="${SKIP_SMOKE:-0}"
CHECK_ONLY=0
RENDER_ONLY=0

MISTRAL5_NANO_VARIANT="${MISTRAL5_NANO_VARIANT:-}"
MISTRAL5_NANO_HEALTH_OVERRIDE="${MISTRAL5_NANO_HEALTH_TIMEOUT:-}"
PORT_OVERRIDE="${MISTRAL5_NANO_PORT:-}"
DIR_OVERRIDE="${PROJECT_DIR:-}"

# --check answers two different questions, and they exit differently.
# FITS_OK: can this box host this stack at all (the GPU reserve is the one that
# matters here — the failure is "loads halfway and dies", not "does not fit").
# COMPLETE: is it actually installed. The first is a stop, the second is a
# task, so conflating them would make --check on a fresh machine look like an
# error rather than like the next command to run.
MISTRAL5_NANO_FITS_OK=1
MISTRAL5_NANO_COMPLETE=1

usage() {
  cat <<EOF
setup-mistral5-nano.sh — Mistral 5 Nano, by variant

Installs the pinned engine for one variant, downloads the checkpoint, and
merges a llama-swap-managed entry. The model is served once per box: it is a
95B MoE on a 128 GB machine and two engines resident is a load failure.

VARIANTS (the table in lib/mistral5-nano-variants.sh is the source of truth)
$(for v in $(mistral5_nano_variant_list); do _variant_help_block "$v"; printf '\n'; done)

USAGE
  $0 --variant <name> [OPTIONS]

OPTIONS
  --variant <name>     spark-e32 | strix-crucible. Required; exactly one.
  --port <n>           Port the engine binds (default: the variant's own).
  --dir <path>         Service dir (default: /srv/mistral5-nano).
  --health-timeout <s> Seconds a first load may take; raises llama-swap's
                       GLOBAL healthCheckTimeout and bounds the smoke wait.
  --hf-cache <path>    Host HuggingFace cache (default: ${HF_CACHE_DIR})
  --e32-variant <name> Which recipe quantisation to serve (default: E32).
  --force              Stop the running model first; force the catalog re-merge.
  --skip-smoke         No chat completion after installing. llama-swap is
                       still health-checked and /v1/models still read.
  --check              Report install state. Writes nothing.
  --render-only        Write .env + wrappers + a catalog preview into --dir and
                       stop: no pull, no download, no llama-swap, no catalog.
  --help               This text.

ENVIRONMENT
  MISTRAL5_NANO_VARIANT, MISTRAL5_NANO_PORT, MISTRAL5_NANO_HEALTH_TIMEOUT, PROJECT_DIR,
  HF_CACHE_DIR, LLAMA_SWAP_PORT, LLAMA_SWAP_DIR,
  MISTRAL5_NANO_MODEL_REPO, MISTRAL5_NANO_MODEL_REV,
  MISTRAL5_NANO_E32_RECIPE_REF, MISTRAL5_NANO_E32_IMAGE, MISTRAL5_NANO_E32_FORK_COMMIT,
  MISTRAL5_NANO_E32_WHEEL_COMMIT, MISTRAL5_NANO_E32_VARIANT, MISTRAL5_NANO_E32_NEMO_HOME,
  MISTRAL5_NANO_E32_MODEL_DIR, MISTRAL5_NANO_E32_EXTRA_ARGS,
  MISTRAL5_NANO_STRIX_VERSION, MISTRAL5_NANO_STRIX_DIR, MISTRAL5_NANO_STRIX_ARGS,
  MISTRAL5_NANO_STRIX_RUNTIME_DIR, MISTRAL5_NANO_PRIVATE_RUNTIME,
  MISTRAL5_NANO_MAX_TOKENS (the completion budget the catalog advertises,
                       default 32768 — not the context window),
  GPU_RESERVE_GIB, STRIX_HW_CHECK, STRIX_ALLOW_UNTUNED, SKIP_SMOKE, FORCE

COEXISTENCE
  Exactly one variant is allowed per machine: spark-e32 is for DGX Spark;
  strix-crucible is for Strix Halo. --variant all is rejected.

  Ports: spark-e32 8951, strix-crucible 8790. Gufo holds 8901-8903, the
  TensorFold line 8888/8889, llama-swap 9292. Nothing in this repo binds these
  two. Load one model at a time — either variant wants the whole 128 GiB.

RE-RUN POLICY (converge by default)
  Re-running re-renders .env and the wrappers, converges the pinned checkout
  (fetch + force checkout), short-circuits the download when the weights are
  cached, replaces the catalog entry only if the rendered entry changed, and
  restarts llama-swap only when its config changed. Changing --port or --dir on
  an existing install does NOT rewrite the llama-swap entry (add-only sync);
  the documented fix is to delete that model's section from
  ${LLAMA_SWAP_DIR}/config/config.yaml and re-run.

HIP RUNTIME (strix-crucible)
  crucible needs a ROCm 10.2+ HIP runtime, and it accepts either one:
    system ROCm 10.2+   the host's own, used as-is. Nothing is installed and
                        nothing is removed.
    private runtime     ~140 MB of AMD's own ROCm 10.2 libraries, pinned inside
                        the crucible checkout and sha256-verified file by file
                        against its tools/crucible_cli/runtime-pin.json, into
                        <service dir>/crucible/.crucible/rocm-runtime. No
                        root, no distro packages, no system change. The serve
                        wrapper hands it to the engine through
                        LD_LIBRARY_PATH, and the line it uses is rendered into
                        the service dir's .env as MISTRAL5_NANO_STRIX_RUNTIME_LIB, so a
                        re-run re-decides it.
  Install ROCm 7.x or 10.1 and the private runtime is still what runs; install
  ROCm 10.2+ and the host's own wins instead (crucible's own precedence).
  Opt out with MISTRAL5_NANO_PRIVATE_RUNTIME=no, which is a warning and not an
  install. --check always reports which runtime the wrapper points at.
EOF
  exit 0
}

_variant_help_block() {
  local v="$1"
  printf '  %-16s %s\n' "$v" "$(mistral5_nano_variant_get "$v" title)"
  printf '  %-16s engine %s   dir %s   port %s   model id %s\n' "" \
    "$(mistral5_nano_variant_get "$v" engine)" "$(mistral5_nano_variant_get "$v" dir)" \
    "$(mistral5_nano_variant_get "$v" port)" "$(mistral5_nano_variant_get "$v" model_name)"
  printf '  %-16s weights %s @ %s   ~%s GB   cold install ~%s GB free\n' "" \
    "$(mistral5_nano_variant_get "$v" repo)" \
    "$(mistral5_nano_variant_get "$v" revision)" \
    "$(mistral5_nano_variant_get "$v" weights_gb)" \
    "$(mistral5_nano_variant_get "$v" min_free_gb)"
  printf '  %-16s context %s   streams %s   health timeout %ss\n' "" \
    "$(mistral5_nano_variant_get "$v" context)" "$(mistral5_nano_variant_get "$v" streams)" \
    "$(mistral5_nano_variant_get "$v" health_timeout)"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
  --variant)
    [[ $# -gt 1 ]] || die "--variant requires an argument"
    MISTRAL5_NANO_VARIANT="$2"
    shift
    ;;
  --port)
    [[ $# -gt 1 ]] || die "--port requires an argument"
    PORT_OVERRIDE="$2"
    shift
    ;;
  --dir)
    [[ $# -gt 1 ]] || die "--dir requires an argument"
    DIR_OVERRIDE="$2"
    shift
    ;;
  --health-timeout)
    [[ $# -gt 1 ]] || die "--health-timeout requires an argument"
    MISTRAL5_NANO_HEALTH_OVERRIDE="$2"
    shift
    ;;
  --hf-cache)
    [[ $# -gt 1 ]] || die "--hf-cache requires an argument"
    HF_CACHE_DIR="$2"
    shift
    ;;
  --e32-variant)
    [[ $# -gt 1 ]] || die "--e32-variant requires an argument"
    MISTRAL5_NANO_E32_VARIANT="$2"
    shift
    ;;
  --force) FORCE=1 ;;
  --skip-smoke) SKIP_SMOKE=1 ;;
  --check) CHECK_ONLY=1 ;;
  --render-only) RENDER_ONLY=1 ;;
  -h | --help) usage ;;
  *) error "Unknown option: $1  (use --help for the variant list)" ;;
  esac
  shift
done

if [[ -z "$MISTRAL5_NANO_VARIANT" ]]; then
  die "no --variant given. Expected exactly one of: $(mistral5_nano_variant_list). Run $0 --help for the whole table."
fi

if [[ "$MISTRAL5_NANO_VARIANT" == "all" ]]; then
  die "--variant all is not allowed: choose exactly one of spark-e32 or strix-crucible for this machine"
fi

mistral5_nano_variant_is_known "$MISTRAL5_NANO_VARIANT" || die "unknown --variant '$MISTRAL5_NANO_VARIANT'"
MISTRAL5_NANO_TARGETS=("$MISTRAL5_NANO_VARIANT")

# The per-variant names, resolved the same way every time: operator override
# first, table second. A loop must never see the previous row's answer, so
# everything is re-derived from the table at the top of each iteration.
mistral5_nano_variant_vars() {
  local v="$1"
  MISTRAL5_NANO_VARIANT_NAME="$v"
  MISTRAL5_NANO_TITLE="$(mistral5_nano_variant_get "$v" title)"
  MISTRAL5_NANO_ENGINE="$(mistral5_nano_variant_get "$v" engine)"
  MISTRAL5_NANO_MODEL_NAME="$(mistral5_nano_variant_get "$v" model_name)"
  MISTRAL5_NANO_CONTAINER="$(mistral5_nano_variant_get "$v" container)"
  MISTRAL5_NANO_PORT="${PORT_OVERRIDE:-$(mistral5_nano_variant_get "$v" port)}"
  MISTRAL5_NANO_HEALTH_TIMEOUT="${MISTRAL5_NANO_HEALTH_OVERRIDE:-$(mistral5_nano_variant_get "$v" health_timeout)}"
  PROJECT_DIR="${DIR_OVERRIDE:-$(mistral5_nano_variant_get "$v" dir)}"
  STATE_DIR="${PROJECT_DIR}/.state"
  # The revision this row was validated against. A variant that declares a
  # pin (crucible, whose loader reads the pinned params.json) wins over the
  # global one; everything else records the global revision.
  local pin
  pin="$(mistral5_nano_variant_get "$v" revision_pin)"
  if [[ -n "$pin" ]]; then
    MISTRAL5_NANO_MODEL_REVISION="$pin"
  else
    MISTRAL5_NANO_MODEL_REVISION="${MISTRAL5_NANO_MODEL_REV}"
  fi
  MISTRAL5_NANO_MODEL_REPO="${MISTRAL5_NANO_MODEL_REPO:-$(kw_pin mistral5-nano package)}"
  MISTRAL5_NANO_WEIGHT_GB="$(mistral5_nano_variant_get "$v" weights_gb)"
  MISTRAL5_NANO_CONTEXT="$(mistral5_nano_variant_get "$v" context)"
  MISTRAL5_NANO_STREAMS="$(mistral5_nano_variant_get "$v" streams)"
  MISTRAL5_NANO_ALIASES="$(mistral5_nano_variant_get "$v" aliases)"
  MISTRAL5_NANO_INPUT_YAML_LIST="$(_mistral5_nano_flow_list "$(mistral5_nano_variant_get "$v" input)")"
  MISTRAL5_NANO_ALIASES_YAML_LIST="$(_mistral5_nano_flow_list "$MISTRAL5_NANO_ALIASES")"
  MISTRAL5_NANO_GMU="$(mistral5_nano_variant_get "$v" gmu)"
  MISTRAL5_NANO_MTP_TOKENS="$(mistral5_nano_variant_get "$v" mtp_tokens)"
  MISTRAL5_NANO_MAX_TOKENS="${MISTRAL5_NANO_MAX_TOKENS:-32768}"
  if [[ "$MISTRAL5_NANO_ENGINE" == "vllm-e32" ]]; then
    MISTRAL5_NANO_E32_NEMO_HOME="${MISTRAL5_NANO_E32_NEMO_HOME:-${PROJECT_DIR}/.nemo}"
    MISTRAL5_NANO_E32_MODEL_DIR="${MISTRAL5_NANO_E32_MODEL_DIR:-${PROJECT_DIR}/weights}"
    MISTRAL5_NANO_RECIPE_DIR="${PROJECT_DIR}/recipe"
  else
    MISTRAL5_NANO_STRIX_DIR="${MISTRAL5_NANO_STRIX_DIR:-${PROJECT_DIR}/crucible}"
    MISTRAL5_NANO_STRIX_HOME="$MISTRAL5_NANO_STRIX_DIR"
    # Upstream's own location: <install folder>/.crucible/rocm-runtime, which is
    # the folder `./crucible uninstall` removes with the install.
    MISTRAL5_NANO_STRIX_RUNTIME_DIR="${MISTRAL5_NANO_STRIX_RUNTIME_DIR:-${MISTRAL5_NANO_STRIX_HOME}/.crucible}"
    MISTRAL5_NANO_STRIX_MODEL_PATH="${MISTRAL5_NANO_STRIX_MODEL_PATH:-${PROJECT_DIR}/weights}"
    MISTRAL5_NANO_STRIX_VISION="${MISTRAL5_NANO_STRIX_VISION:-1}"
    MISTRAL5_NANO_STRIX_LOOKUP_TOKENS="${MISTRAL5_NANO_STRIX_LOOKUP_TOKENS:-0}"
  fi
}

_mistral5_nano_flow_list() {
  local raw="${1//,/ }" item out=""
  for item in $raw; do
    [[ -n "$item" ]] || continue
    out+="${out:+, }$(printf '"%s"' "$item")"
  done
  printf '[%s]' "$out"
}

# ── strix-crucible ────────────────────────────────────────────────────────────
# Everything this variant needs beyond the table, in the order it runs.
#
# The engine install deliberately does NOT run `./crucible setup`: that
# subcommand downloads a model pack and prompts for the pack choice, and the
# download gate owns none of it. `install.sh engine` is the subcommand that
# exists for exactly this shape — "fetch the release engine of the checked out
# tag" — so the checkout is pinned with git and only that step runs.
install_strix_crucible() {
  local tag="$MISTRAL5_NANO_STRIX_VERSION"

  step "=== ${MISTRAL5_NANO_TITLE} (${MISTRAL5_NANO_VARIANT_NAME}) ==="

  # Same code path as the real run, one step earlier: "what would be written"
  # and "what is written" are rendered by the same function, which is the only
  # reason --render-only is worth trusting.
  if [[ "$RENDER_ONLY" == "1" ]]; then
    crucible_prepare_dirs_and_render
    crucible_export_catalog_vars
    echo
    warn "--render-only: nothing was pulled, downloaded, merged or restarted."
    warn "The rendered files are in ${PROJECT_DIR}. The catalog entry that a real run would merge:"
    echo
    # shellcheck disable=SC2016  # envsubst receives a literal variable list
    envsubst '${PROJECT_DIR} ${STATE_DIR} ${HF_CACHE_DIR} ${MISTRAL5_NANO_STRIX_MODEL_PATH} ${MISTRAL5_NANO_STRIX_PORT}
   ${LLAMA_SWAP_PORT} ${MISTRAL5_NANO_STRIX_MODEL_NAME} ${MISTRAL5_NANO_STRIX_CONTEXT_WINDOW} ${MISTRAL5_NANO_STRIX_MAX_TOKENS}
   ${MISTRAL5_NANO_STRIX_TITLE} ${MISTRAL5_NANO_STRIX_ALIASES_YAML_LIST} ${MISTRAL5_NANO_STRIX_REASONING} ${MISTRAL5_NANO_STRIX_INPUT_YAML_LIST}' \
      <"${TEMPLATE_ROOT}/strix-crucible/models-entry.yml" | grep -vE '^\s*#|^\s*$'
    return 0
  fi

  # ── 1. Pre-flight, in cost order ─────────────────────────────────────────

  # Docker, tooling and llama-swap are free; the download is the most expensive
  # thing this script can do. Reporting the expensive one first is how a
  # five-second problem turns into an hour of wasted bandwidth.
  strix_require_docker
  strix_require_tooling
  strix_require_llama_swap

  strix_require_strix_hal "this stack" || {
    if [[ "$STRIX_HW_CHECK" == "warn" ]]; then
      warn "STRIX_HW_CHECK=warn — continuing on non-Strix Halo hardware"
    else
      die "not an AMD Strix Halo machine. Set STRIX_HW_CHECK=warn to install anyway (supported only for development)."
    fi
  }

  # The GPU reserve is what makes 63 GB of weights load instead of half-loading
  # and dying. Owned by setup-strix-halo-tuning.sh; this stack reads it and
  # never writes it.
  strix_require_tuning "this stack" \
    || [[ "$STRIX_ALLOW_UNTUNED" == "1" ]] \
    || die "the GPU memory reserve is not active. Run tasks/setup-strix-halo-tuning.sh (and reboot if it says so), or set STRIX_ALLOW_UNTUNED=1 to proceed anyway."

  strix_report_locked_memory
  strix_require_devices
  strix_warn_swap

  # ── 2. What still needs downloading, and can we write the catalog? ───────
  # Both probes run before a byte moves. The writability probe is the same one
  # sync_models applies, so a cold install against the root:root config file
  # llama-swap's own setup script creates fails in seconds, not after 63 GB.
  strix_require_llama_swap_config_writable "${LLAMA_SWAP_DIR}/config/config.yaml" \
    || die "llama-swap's config is not writable by this user — see the command above"

  crucible_needs
  crucible_require_download_space || die "not enough free space for what is missing — see above"

  # ── 3. Stop what would otherwise hold the old weights ────────────────────
  # No container for this variant: the engine is the cmd's own process, so
  # there is nothing to stop here and --force means "re-render and re-merge".
  strix_stop_running_model "$PROJECT_DIR" "$FORCE" ""

  # ── 4. Engine, pinned ────────────────────────────────────────────────────
  if [[ "$MISTRAL5_NANO_NEEDS_ENGINE" == "yes" || "$FORCE" == "1" ]]; then
    crucible_checkout_pinned "$tag" || die "could not install crucible ${tag}"
  else
    info "Engine already present: ${MISTRAL5_NANO_STRIX_HOME}/build/crucible"
    # The marker is written by the checkout, so an interrupted first run that
    # placed the binary but never marked it would leave --check blind forever.
    if [[ ! -f "${STATE_DIR}/.engine-tag" ]]; then
      mistral5_nano_prepare_dir "$STATE_DIR"
      printf '%s\n' "$tag" >"${STATE_DIR}/.engine-tag"
    fi
  fi

  # ── 4b. HIP runtime, after the checkout ─────────────────────────────────
  # The pin that decides it lives in the checkout, so this cannot run earlier.
  # It also cannot run before `git clean -ffd` inside the converger, which
  # wipes an untracked .crucible — the order is what makes --force re-fetch
  # the runtime instead of losing it.
  crucible_ensure_hip_runtime

  # ── 5. Layout + runtime files ────────────────────────────────────────────
  crucible_prepare_dirs_and_render

  # ── 6. Weights ───────────────────────────────────────────────────────────
  step "Preparing weights"
  if ! STATE_DIR="$STATE_DIR" bash "${PROJECT_DIR}/mistral5-nano-prepare.sh"; then
    die "mistral5-nano-prepare.sh failed — its output above names the file and the repo"
  fi

  # ── 7. Catalog + llama-swap ──────────────────────────────────────────────
  crucible_export_catalog_vars
  # shellcheck disable=SC2016  # envsubst receives a literal variable list
  strix_merge_model_entry "${TEMPLATE_ROOT}/strix-crucible/models-entry.yml" \
    "$(kw_config_file models.yml)" "${REPO_ROOT}/models.yml.default" \
    "$MISTRAL5_NANO_MODEL_NAME" "$FORCE" \
    '${PROJECT_DIR} ${STATE_DIR} ${HF_CACHE_DIR} ${MISTRAL5_NANO_STRIX_MODEL_PATH} ${MISTRAL5_NANO_STRIX_PORT}
   ${LLAMA_SWAP_PORT} ${MISTRAL5_NANO_STRIX_MODEL_NAME} ${MISTRAL5_NANO_STRIX_CONTEXT_WINDOW} ${MISTRAL5_NANO_STRIX_MAX_TOKENS}
   ${MISTRAL5_NANO_STRIX_TITLE} ${MISTRAL5_NANO_STRIX_ALIASES_YAML_LIST} ${MISTRAL5_NANO_STRIX_REASONING}
   ${MISTRAL5_NANO_STRIX_INPUT_YAML_LIST}' \
    || die "could not merge the catalog entry for ${MISTRAL5_NANO_MODEL_NAME}"

  strix_llama_swap_raise_health_timeout "${LLAMA_SWAP_DIR}/config/config.yaml" "$MISTRAL5_NANO_HEALTH_TIMEOUT"
  strix_sync_llama_swap "${LLAMA_SWAP_DIR}/config/config.yaml" "$LLAMA_SWAP_PORT" "" \
    || die "llama-swap sync failed — check ${LLAMA_SWAP_DIR}/config/config.yaml"

  # ── 8. Smoke test ────────────────────────────────────────────────────────
  if [[ "$SKIP_SMOKE" == "1" ]]; then
    strix_require_llama_swap_up "$MISTRAL5_NANO_MODEL_NAME" "$LLAMA_SWAP_PORT" \
      || die "llama-swap is not answering as expected after the sync"
    warn "Smoke test SKIPPED (--skip-smoke): the entry is installed and llama-swap"
    warn "answered /health and listed ${MISTRAL5_NANO_MODEL_NAME}, but no request was"
    warn "sent — the engine itself has not been exercised. Load it once for real"
    warn "before relying on it; the first load is a 63 GB read."
  else
    strix_smoke_test "$MISTRAL5_NANO_MODEL_NAME" "http://localhost:${LLAMA_SWAP_PORT}" "$MISTRAL5_NANO_PORT" \
      "$MISTRAL5_NANO_HEALTH_TIMEOUT" || die "the model did not answer through llama-swap — see the diagnosis above"
  fi

  # ── 9. Summary ───────────────────────────────────────────────────────────
  echo
  success "${MISTRAL5_NANO_TITLE} is installed via crucible on Strix Halo"
  echo
  echo -e "  ${BOLD}Model id:${RESET}   ${MISTRAL5_NANO_MODEL_NAME}   (aliases: ${MISTRAL5_NANO_ALIASES:-none})"
  echo -e "  ${BOLD}OpenAI API:${RESET} http://localhost:${LLAMA_SWAP_PORT}/v1"
  echo -e "  ${BOLD}Engine:${RESET}       http://127.0.0.1:${MISTRAL5_NANO_PORT} (/v1/models is the readiness endpoint)"
  echo -e "  ${BOLD}Weights:${RESET}      ${MISTRAL5_NANO_STRIX_MODEL_PATH}"
  crucible_hip_runtime_state || true
  echo -e "  ${BOLD}HIP runtime:${RESET}   $(crucible_runtime_label)${MISTRAL5_NANO_STRIX_RUNTIME_LIB:+  ->  ${MISTRAL5_NANO_STRIX_RUNTIME_LIB}}"
  echo -e "  ${BOLD}Settings:${RESET}     ${PROJECT_DIR}/.env   (flags: MISTRAL5_NANO_STRIX_EXTRA_ARGS)"
  echo
  echo "  First request pays the load: ${MISTRAL5_NANO_WEIGHT_GB} GB of weights and the"
  echo "  KV pool. It is one request, and llama-swap holds it for up to"
  echo "  ${MISTRAL5_NANO_HEALTH_TIMEOUT} s because the task raised healthCheckTimeout for it."
}

# crucible_require_download_space — the disk gate, piece by piece.
#
# One number for the whole install is what a cold box needs and what a re-run
# does not deserve: demanding min_free_gb (the documented total for a cold
# install) over 430 MB of missing runtime tells a machine with 92 GB free to go
# buy a disk, and the gate exists to bound the download, not to become one. The
# shape it replaces also measured the wrong filesystem: the weights go to the
# checkpoint dir (--local-dir in mistral5-nano-prepare.sh), not into the HuggingFace
# cache the probe pointed at.
#
# MISTRAL5_NANO_WEIGHT_GB comes from crucible_needs, so this runs after it.
crucible_require_download_space() {
  local asked=0
  if [[ "$MISTRAL5_NANO_NEEDS_MODEL" == "yes" ]]; then
    require_free_space "$MISTRAL5_NANO_STRIX_MODEL_PATH" "${MISTRAL5_NANO_WEIGHT_GB:-0}" \
      "the weights of ${MISTRAL5_NANO_TITLE}" || return 1
    asked=1
  fi
  if [[ "$MISTRAL5_NANO_NEEDS_RUNTIME" == "yes" || "$MISTRAL5_NANO_NEEDS_ENGINE" == "yes" ]]; then
    # Measured on this box: the checkout is ~60 MB with its .git, the release
    # engine ~80 MB while staged, the private runtime ~430 MB unpacked. 1 GB is
    # that ceiling, not a scaled copy of the weights' number.
    require_free_space "$MISTRAL5_NANO_STRIX_HOME" 1 "the engine and the private ROCm runtime" \
      || return 1
    asked=1
  fi
  if [[ "$asked" == "0" ]]; then
    info "Nothing to download; skipping the free-disk check"
  fi
  return 0
}

# crucible_needs — set MISTRAL5_NANO_NEEDS_MODEL / MISTRAL5_NANO_NEEDS_ENGINE /
# MISTRAL5_NANO_NEEDS_RUNTIME.
# "Cached" means the files the engine reads, not the marker: a marker written
# by a different revision is a lie, and this is the one place that decides
# whether 63 GB moves.
crucible_needs() {
  MISTRAL5_NANO_WEIGHT_GB="$(mistral5_nano_variant_get "$MISTRAL5_NANO_VARIANT_NAME" weights_gb)"
  local pat
  pat="$(mistral5_nano_variant_get "$MISTRAL5_NANO_VARIANT_NAME" weights_pattern)"
  if [[ -f "${MISTRAL5_NANO_STRIX_MODEL_PATH}/params.json" ]] &&
    compgen -G "${MISTRAL5_NANO_STRIX_MODEL_PATH}/${pat}" >/dev/null 2>&1; then
    MISTRAL5_NANO_NEEDS_MODEL=no
    info "Checkpoint present: ${MISTRAL5_NANO_STRIX_MODEL_PATH}"
  else
    MISTRAL5_NANO_NEEDS_MODEL=yes
    info "Checkpoint missing under ${MISTRAL5_NANO_STRIX_MODEL_PATH} — ${MISTRAL5_NANO_WEIGHT_GB} GB to fetch"
  fi
  if [[ -x "${MISTRAL5_NANO_STRIX_HOME}/build/crucible" ]]; then
    MISTRAL5_NANO_NEEDS_ENGINE=no
  else
    MISTRAL5_NANO_NEEDS_ENGINE=yes
    info "Engine missing: ${MISTRAL5_NANO_STRIX_HOME}/build/crucible"
  fi
  # The third thing that can be missing, and the only one a box can have
  # without anyone installing it. Probed here so the free-disk gate covers it
  # and --check reports it from the same call.
  crucible_hip_runtime_state || true
  if crucible_hip_runtime_ok; then
    MISTRAL5_NANO_NEEDS_RUNTIME=no
    info "HIP runtime: $(crucible_runtime_label)"
  else
    MISTRAL5_NANO_NEEDS_RUNTIME=yes
    info "HIP runtime: $(crucible_runtime_label) — the private runtime the checkout pins is needed"
  fi
}

# mistral5_nano_prepare_dir <dir>... — the /srv-safe way to make this stack's
# directories exist. /srv itself is root's and stays root's; the directories
# inside it get user ownership so every later step (clone, render, download)
# runs unprivileged. Same shape as gufo_prepare_dirs_and_render's install -d
# and tensorfold-helper's recipe directory: plain user install first, sudo
# fallback, never a bare mkdir of a path under /srv.
#
# One path component at a time, never the whole operand: `install -d` applies
# -o/-g/-m only to the final component of each operand, so a sudo fallback on
# ".../.nemo/logs" would leave the intermediate ".../.nemo" root-owned and the
# next unprivileged step would die with mkdir Permission denied. Directories
# that already exist are left untouched (that is what keeps /srv itself out of
# reach); only the missing prefixes are created.
mistral5_nano_prepare_dir() {
  local d p part
  local -a parts
  for d in "$@"; do
    [[ "$d" == /* ]] || d="$PWD/$d"
    IFS=/ read -ra parts <<< "$d"
    p=""
    for part in "${parts[@]}"; do
      [[ -n "$part" ]] || continue
      p+="/$part"
      [[ -d "$p" ]] && continue
      if ! { install -d -m 755 -o "$(id -un)" -g "$(id -gn)" "$p" 2>/dev/null \
        || sudo install -d -m 755 -o "$(id -un)" -g "$(id -gn)" "$p" 2>/dev/null; }; then
        die "could not create $p (under $d) — /srv/<variant-dir> is root-owned and this script will not chown /srv itself"
      fi
    done
  done
}

# crucible_checkout_pinned <tag> — clone-at-tag, or converge an existing tree.
# Same contract as tensorfold_checkout_pinned_recipe: fetch + force checkout,
# a dirty tree is reported before anything is overwritten, and the tree must
# end AT the tag. A checkout is the pin here; `latest` is never resolved.
crucible_checkout_pinned() {
  local tag="$1"
  local url="https://github.com/jaedync/crucible-strix-halo.git"
  step "Converging the pinned crucible checkout (${tag})"
  if [[ ! -d "${MISTRAL5_NANO_STRIX_HOME}/.git" ]]; then
    mistral5_nano_prepare_dir "$MISTRAL5_NANO_STRIX_HOME"
  fi
  if [[ -d "${MISTRAL5_NANO_STRIX_HOME}/.git" ]]; then
    if ! git -C "$MISTRAL5_NANO_STRIX_HOME" diff --quiet --ignore-submodules HEAD -- 2>/dev/null; then
      warn "the crucible checkout has local changes; overwriting them. They are not supported."
    fi
    git -C "$MISTRAL5_NANO_STRIX_HOME" fetch --force --tags origin >/dev/null 2>&1 \
      || die "could not fetch from ${url}"
    git -C "$MISTRAL5_NANO_STRIX_HOME" checkout --force "tags/${tag}" >/dev/null 2>&1 \
      || git -C "$MISTRAL5_NANO_STRIX_HOME" checkout --force "$tag" >/dev/null 2>&1 \
      || die "could not check out ${tag} in ${MISTRAL5_NANO_STRIX_HOME} (is it a release tag?)"
    git -C "$MISTRAL5_NANO_STRIX_HOME" clean -ffd >/dev/null 2>&1 || true
  else
    # --depth 1 --branch on a tag is the whole tree; a shallow clone of a branch
    # would not be pinned at all.
    git clone --depth 1 --branch "$tag" "$url" "$MISTRAL5_NANO_STRIX_HOME" \
      || die "could not clone ${url} at ${tag}"
  fi
  # Only the engine, sha256-verified by the installer. `install.sh install` also
  # runs `./crucible setup`, which downloads a model pack and asks a question —
  # neither belongs in a script that owns its download contract.
  # --dir is not decoration here. install.sh resolves its folder as --dir →
  # MISTRAL5_NANO_STRIX_DIR → $HOME/crucible, and only self-locates into the clone it was
  # piped/copied from once that clone carries the .git/crucible-install marker.
  # A freshly cloned checkout has no marker, so without --dir `engine` installs
  # to $HOME/crucible and dies with "not a Crucible checkout" on the first
  # cold run. Pin the folder to the checkout we just converged.
  ( cd "$MISTRAL5_NANO_STRIX_HOME" && bash install.sh engine --dir "$MISTRAL5_NANO_STRIX_HOME" ) \
    || die "install.sh engine failed — its output above names the step"
  [[ -x "${MISTRAL5_NANO_STRIX_HOME}/build/crucible" ]] \
    || die "no engine binary at ${MISTRAL5_NANO_STRIX_HOME}/build/crucible"
  # STATE_DIR lives one directory above the checkout and prepare_dirs has not
  # run yet — same ordering trap the /srv mkdir bug had. Make it before marking.
  mistral5_nano_prepare_dir "$STATE_DIR"
  printf '%s\n' "$tag" >"${STATE_DIR}/.engine-tag"
}

# ── the HIP runtime crucible links against ───────────────────────────────────
# crucible needs a ROCm 10.2+ HIP runtime. Two of its own files hold the answer
# — tools/crucible_cli/rocm.py (which runtime is here) and runtime.py (the
# pinned private one, downloaded from AMD's index and sha256-checked against the
# checkout's runtime-pin.json). This script asks those two and never reads
# /opt/rocm itself: a distro rocminfo misreports old versions (the reason the
# Strix gate reads the KFD topology), and the private runtime only counts when
# it matches its pin.
#
# It is called as a library, not as `./crucible setup --private-runtime yes`:
# setup owns the download of a model pack and a prompt, and neither belongs in
# a script that decides for itself what moves across the wire.
crucible_runtime_probe() {
  local mode="$1"
  if ! command -v python3 &>/dev/null; then
    die "python3 is needed to read crucible's ROCm runtime helper (crucible itself needs Python 3.12+)"
  fi
  python3 - "$mode" "$MISTRAL5_NANO_STRIX_HOME" "$MISTRAL5_NANO_STRIX_RUNTIME_DIR" <<'PY'
import pathlib
import sys
import types

mode, home, work = sys.argv[1], pathlib.Path(sys.argv[2]), pathlib.Path(sys.argv[3])
sys.path.insert(0, str(home / "tools"))
from crucible_cli import host as host_mod, rocm, runtime  # noqa: E402

if mode == "detect":
    rt = rocm.detect(host_mod.Host.real(), work)
    print("\t".join([rt.state, rt.source, rt.version or "", str(rt.lib) if rt.lib else ""]))
elif mode == "install":
    try:
        work.mkdir(parents=True, exist_ok=True)
        note = runtime.install(
            host_mod.Host.real(),
            types.SimpleNamespace(work=work),
            say=lambda text: print("    " + text, flush=True),
        )
    except Exception as exc:  # RuntimeFailed, plus every OSError it wraps
        sys.exit(f"the private ROCm runtime could not be installed: {exc}")
    print("    " + note)
else:
    sys.exit(f"unknown runtime mode: {mode}")
PY
}

# crucible_hip_runtime_state — what crucible would load, as four variables.
# Never dies. A checkout this script has not met, or a python that cannot run
# the vendored code, leaves the state "unknown" and the caller decides what
# that means; a guess here would be a gate that quietly passes.
crucible_hip_runtime_state() {
  MISTRAL5_NANO_RUNTIME_STATE=unknown
  MISTRAL5_NANO_RUNTIME_SOURCE=unknown
  MISTRAL5_NANO_RUNTIME_VERSION=""
  MISTRAL5_NANO_RUNTIME_LIB=""
  [[ -d "${MISTRAL5_NANO_STRIX_HOME}/tools/crucible_cli" ]] || return 1
  local out
  out="$(crucible_runtime_probe detect 2>/dev/null)" || return 1
  # Four fields, read in order. The fourth — the lib folder crucible would
  # load — is not used anywhere: the rendered MISTRAL5_NANO_STRIX_RUNTIME_LIB is what
  # answers "which runtime does this stack load", better than a probe can.
  # It is still read, or the version field would swallow it.
  # shellcheck disable=SC2034
  IFS=$'\t' read -r MISTRAL5_NANO_RUNTIME_STATE MISTRAL5_NANO_RUNTIME_SOURCE \
    MISTRAL5_NANO_RUNTIME_VERSION MISTRAL5_NANO_RUNTIME_LIB <<<"$out"
  [[ -n "$MISTRAL5_NANO_RUNTIME_STATE" ]] || return 1
  return 0
}

# The same verdict crucible gives: 10.2 or later, from wherever it came.
crucible_hip_runtime_ok() {
  case "$MISTRAL5_NANO_RUNTIME_STATE" in
  current | tested) return 0 ;;
  *) return 1 ;;
  esac
}

crucible_runtime_label() {
  # "none (from none)" is the detector's answer. It is the one verdict that
  # reads better as a sentence than as three fields.
  if [[ "${MISTRAL5_NANO_RUNTIME_STATE:-unknown}" == "none" ]]; then
    printf 'no HIP runtime on this box'
    return 0
  fi
  local v="${MISTRAL5_NANO_RUNTIME_VERSION:+ ROCm ${MISTRAL5_NANO_RUNTIME_VERSION}}"
  printf '%s%s (from %s)' "${MISTRAL5_NANO_RUNTIME_STATE:-unknown}" "$v" "${MISTRAL5_NANO_RUNTIME_SOURCE:-unknown}"
}

crucible_runtime_lib_dir() {
  printf '%s/rocm-runtime/lib' "$MISTRAL5_NANO_STRIX_RUNTIME_DIR"
}

crucible_runtime_installed() {
  compgen -G "${MISTRAL5_NANO_STRIX_RUNTIME_DIR}/rocm-runtime/lib/libamdhip64.so.*" >/dev/null 2>&1
}

# Which HIP runtime the serve wrapper must hand to the engine: the private
# folder when that is what this box runs on, and empty when the host's own
# ROCm is good enough — crucible prefers a supported system runtime over the
# private one, and this keeps that rule instead of shadowing it. Rendering it
# into ${PROJECT_DIR}/.env (not deciding it inside the wrapper) is what makes
# `--check` able to say which one a running stack uses, and it is the one place
# LD_LIBRARY_PATH for this stack is ever set.
_crucible_runtime_lib_export() {
  crucible_hip_runtime_state || true
  if crucible_hip_runtime_ok && [[ "$MISTRAL5_NANO_RUNTIME_SOURCE" != "private" ]]; then
    return 0
  fi
  if crucible_runtime_installed; then
    crucible_runtime_lib_dir
  fi
}

# Install the private runtime when this box has nothing crucible accepts, and
# say which runtime it settled on either way. Called every run, because the
# answer can change under the install (someone installs ROCm, or the pinned
# checkout ships a newer pin) and the .env that names the path is re-rendered
# on the same run. `runtime.install` compares the folder against its pin, so
# this is a size check and not a download when it is already there.
crucible_ensure_hip_runtime() {
  step "Checking the HIP runtime crucible links against"
  case "$MISTRAL5_NANO_PRIVATE_RUNTIME" in
  auto | yes | no) ;;
  *) die "MISTRAL5_NANO_PRIVATE_RUNTIME must be auto, yes or no (got ${MISTRAL5_NANO_PRIVATE_RUNTIME})" ;;
  esac

  crucible_hip_runtime_state || true
  if crucible_hip_runtime_ok; then
    info "HIP runtime: $(crucible_runtime_label) — nothing to install"
    return 0
  fi

  if [[ "$MISTRAL5_NANO_PRIVATE_RUNTIME" == "no" ]]; then
    warn "HIP runtime: $(crucible_runtime_label). crucible needs ROCm 10.2+ and"
    warn "MISTRAL5_NANO_PRIVATE_RUNTIME=no so nothing was downloaded. The engine will"
    warn "start and answer /v1/models and fail the first request that needs HIP;"
    warn "install a system ROCm, or drop the flag and re-run to fetch the private"
    warn "runtime the checkout pins."
    return 0
  fi

  step "Installing the private ROCm runtime"
  info "HIP runtime: $(crucible_runtime_label) — installing the ROCm the crucible checkout pins"
  # ~140 MB compressed, ~430 MB unpacked, staged and swapped atomically, so the
  # gate asks for 1 GB of headroom instead of the pin's own number.
  require_free_space "$MISTRAL5_NANO_STRIX_HOME" 1 "the private ROCm runtime" \
    || die "not enough free space for the private ROCm runtime — see above"
  mistral5_nano_prepare_dir "$MISTRAL5_NANO_STRIX_RUNTIME_DIR"
  crucible_runtime_probe install \
    || die "the private ROCm runtime failed to install — its files come from AMD's own index and are checked against ${MISTRAL5_NANO_STRIX_HOME}/tools/crucible_cli/runtime-pin.json"

  crucible_hip_runtime_state || true
  if ! crucible_hip_runtime_ok; then
    die "the runtime is in place but crucible still reports $(crucible_runtime_label) — check what LD_LIBRARY_PATH points at"
  fi
  success "private ROCm runtime installed under ${MISTRAL5_NANO_STRIX_RUNTIME_DIR}/rocm-runtime"
}

# Every variable the templates interpolate, exported. The templates are the
# contract; this function is the only place that satisfies it, and
# _strix_assert_rendered catches an unset one.
crucible_export_render_vars() {
  export PORT="${MISTRAL5_NANO_PORT}"
  export MISTRAL5_NANO_STRIX_TITLE="${MISTRAL5_NANO_TITLE}"
  export MISTRAL5_NANO_STRIX_STATE_DIR="${STATE_DIR}"
  export MISTRAL5_NANO_STRIX_HOME="${MISTRAL5_NANO_STRIX_DIR}"
  export MISTRAL5_NANO_STRIX_BIN="${MISTRAL5_NANO_STRIX_HOME}/build/crucible"
  export MISTRAL5_NANO_STRIX_ENGINE="${MISTRAL5_NANO_STRIX_HOME}/engine/crucible"
  export MISTRAL5_NANO_STRIX_MODEL_PATH="${MISTRAL5_NANO_STRIX_MODEL_PATH:-${PROJECT_DIR}/weights}"
  export MISTRAL5_NANO_STRIX_MODEL_REPO="${MISTRAL5_NANO_MODEL_REPO}"
  export MISTRAL5_NANO_STRIX_MODEL_REVISION="${MISTRAL5_NANO_MODEL_REVISION}"
  export MISTRAL5_NANO_STRIX_VERSION="${MISTRAL5_NANO_STRIX_VERSION}"
  export MISTRAL5_NANO_STRIX_CONTEXT="${MISTRAL5_NANO_CONTEXT}"
  export MISTRAL5_NANO_STRIX_STREAMS="${MISTRAL5_NANO_STREAMS}"
  export MISTRAL5_NANO_STRIX_VISION="${MISTRAL5_NANO_STRIX_VISION:-1}"
  export MISTRAL5_NANO_STRIX_LOOKUP_TOKENS="${MISTRAL5_NANO_STRIX_LOOKUP_TOKENS:-0}"
  # Empty by default. Above 262144 context crucible uses YaRN and refuses
  # --state-dir, so writing one in would be a config that fails on load.
  export MISTRAL5_NANO_STRIX_STATE_PATH="${MISTRAL5_NANO_STRIX_STATE_PATH:-}"
  export MISTRAL5_NANO_STRIX_EXTRA_ARGS="${MISTRAL5_NANO_STRIX_ARGS:-}"
  export MISTRAL5_NANO_STRIX_SERVICE_DIR="${PROJECT_DIR}"
  export MISTRAL5_NANO_STRIX_STATE_DIR_PATH="${STATE_DIR}"
  # Which ROCm the wrapper hands the engine. Empty means "the host's own"; see
  # _crucible_runtime_lib_export for who decides and why it is not decided in
  # the wrapper.
  export MISTRAL5_NANO_STRIX_RUNTIME_DIR="${MISTRAL5_NANO_STRIX_RUNTIME_DIR}"
  local _runtime_lib
  _runtime_lib="$(_crucible_runtime_lib_export || true)"
  export MISTRAL5_NANO_STRIX_RUNTIME_LIB="${_runtime_lib}"
  export MISTRAL5_NANO_STRIX_RUNTIME_LIB_DEFAULT="${MISTRAL5_NANO_STRIX_RUNTIME_LIB}"
  export MISTRAL5_NANO_STRIX_ENV_FILE="${PROJECT_DIR}/.env"
  export MISTRAL5_NANO_STRIX_BIN_DEFAULT="${MISTRAL5_NANO_STRIX_BIN}"
  export MISTRAL5_NANO_STRIX_ENGINE_DEFAULT="${MISTRAL5_NANO_STRIX_ENGINE}"
  export MISTRAL5_NANO_STRIX_MODEL_PATH_DEFAULT="${MISTRAL5_NANO_STRIX_MODEL_PATH}"
  export MISTRAL5_NANO_STRIX_MODEL_NAME_DEFAULT="${MISTRAL5_NANO_MODEL_NAME}"
  export MISTRAL5_NANO_STRIX_PORT_DEFAULT="${MISTRAL5_NANO_PORT}"
  export MISTRAL5_NANO_STRIX_CONTEXT_DEFAULT="${MISTRAL5_NANO_CONTEXT}"
  export MISTRAL5_NANO_STRIX_STREAMS_DEFAULT="${MISTRAL5_NANO_STREAMS}"
  export MISTRAL5_NANO_STRIX_VISION_DEFAULT="${MISTRAL5_NANO_STRIX_VISION}"
  export MISTRAL5_NANO_STRIX_LOOKUP_DEFAULT="${MISTRAL5_NANO_STRIX_LOOKUP_TOKENS}"
  export MISTRAL5_NANO_STRIX_MODEL_REVISION_DEFAULT="${MISTRAL5_NANO_MODEL_REVISION}"
  export MISTRAL5_NANO_STRIX_MODEL_REPO_DEFAULT="${MISTRAL5_NANO_MODEL_REPO}"
  local _v; _v="$(mistral5_nano_variant_get "$MISTRAL5_NANO_VARIANT_NAME" weights_pattern)"; export MISTRAL5_NANO_STRIX_SHARD_PATTERN_DEFAULT="$_v"
  # What the weight fetch refuses to download. This engine reads the native
  # checkpoint; the same repo carries roughly 1.6 TB of sidecar GGUF re-uploads
  # that the native path never opens, so fetching them is not a slower install
  # but a different one. Split into words by the prepare wrapper, never by a
  # glob: `*.gguf*` matching the working directory would put file names into an
  # hf argument list.
  export MISTRAL5_NANO_STRIX_EXCLUDE_ARGS_DEFAULT='--exclude *.gguf* --exclude *.ggml* --exclude *.msgpack --exclude *.zip'
  export MISTRAL5_NANO_STRIX_EXCLUDE_ARGS="${MISTRAL5_NANO_STRIX_EXCLUDE_ARGS:-$MISTRAL5_NANO_STRIX_EXCLUDE_ARGS_DEFAULT}"
  export MISTRAL5_NANO_STRIX_VARIANT_NAME="${MISTRAL5_NANO_VARIANT_NAME}"
}

crucible_export_catalog_vars() {
  export MISTRAL5_NANO_STRIX_MODEL_NAME="${MISTRAL5_NANO_MODEL_NAME}"
  export MISTRAL5_NANO_STRIX_PORT="${MISTRAL5_NANO_PORT}"
  export MISTRAL5_NANO_STRIX_TITLE="${MISTRAL5_NANO_TITLE}"
  export MISTRAL5_NANO_STRIX_CONTEXT_WINDOW="${MISTRAL5_NANO_CONTEXT}"
  export MISTRAL5_NANO_STRIX_MAX_TOKENS="${MISTRAL5_NANO_MAX_TOKENS}"
  export PROJECT_DIR STATE_DIR HF_CACHE_DIR LLAMA_SWAP_PORT
  export MISTRAL5_NANO_STRIX_ALIASES_YAML_LIST="$MISTRAL5_NANO_ALIASES_YAML_LIST"
  export MISTRAL5_NANO_STRIX_INPUT_YAML_LIST="$MISTRAL5_NANO_INPUT_YAML_LIST"
  local _v; _v="$(mistral5_nano_variant_get "$MISTRAL5_NANO_VARIANT_NAME" reasoning)"; export MISTRAL5_NANO_STRIX_REASONING="$_v"
  export MISTRAL5_NANO_STRIX_HEALTH_TIMEOUT="${MISTRAL5_NANO_HEALTH_TIMEOUT}"
}

crucible_prepare_dirs_and_render() {
  step "Preparing the service layout"
  mistral5_nano_prepare_dir "$STATE_DIR" "$MISTRAL5_NANO_STRIX_DIR" "$(dirname "$MISTRAL5_NANO_STRIX_MODEL_PATH")"
  mistral5_nano_prepare_dir "$MISTRAL5_NANO_STRIX_MODEL_PATH"
  crucible_export_render_vars

  # shellcheck disable=SC2016  # envsubst expects the literal variable list
  strix_render_serve_env "${TEMPLATE_ROOT}/strix-crucible/serve.env" "${PROJECT_DIR}/.env" \
    "$MISTRAL5_NANO_PORT" \
    '${PORT} ${MISTRAL5_NANO_STRIX_STATE_DIR} ${MISTRAL5_NANO_STRIX_HOME} ${MISTRAL5_NANO_STRIX_BIN} ${MISTRAL5_NANO_STRIX_ENGINE}
   ${MISTRAL5_NANO_STRIX_MODEL_PATH} ${MISTRAL5_NANO_STRIX_MODEL_REPO} ${MISTRAL5_NANO_STRIX_MODEL_REVISION} ${MISTRAL5_NANO_STRIX_VERSION}
   ${MISTRAL5_NANO_STRIX_CONTEXT} ${MISTRAL5_NANO_STRIX_STREAMS} ${MISTRAL5_NANO_STRIX_VISION} ${MISTRAL5_NANO_STRIX_LOOKUP_TOKENS}
   ${MISTRAL5_NANO_STRIX_STATE_PATH} ${MISTRAL5_NANO_STRIX_EXCLUDE_ARGS} ${MISTRAL5_NANO_STRIX_EXTRA_ARGS}
   ${MISTRAL5_NANO_STRIX_SERVICE_DIR} ${MISTRAL5_NANO_STRIX_TITLE} ${MISTRAL5_NANO_STRIX_RUNTIME_LIB} ${MISTRAL5_NANO_STRIX_RUNTIME_DIR}' \
    || die "could not render ${PROJECT_DIR}/.env"

  # shellcheck disable=SC2016
  strix_render_wrapper "${TEMPLATE_ROOT}/strix-crucible/mistral5-nano-serve.sh" "${PROJECT_DIR}/mistral5-nano-serve.sh" \
    '${MISTRAL5_NANO_STRIX_STATE_DIR_PATH} ${MISTRAL5_NANO_STRIX_ENV_FILE} ${MISTRAL5_NANO_STRIX_TITLE} ${MISTRAL5_NANO_STRIX_BIN_DEFAULT}
   ${MISTRAL5_NANO_STRIX_ENGINE_DEFAULT} ${MISTRAL5_NANO_STRIX_MODEL_PATH_DEFAULT} ${MISTRAL5_NANO_STRIX_MODEL_NAME_DEFAULT} ${MISTRAL5_NANO_STRIX_PORT_DEFAULT}
   ${MISTRAL5_NANO_STRIX_CONTEXT_DEFAULT} ${MISTRAL5_NANO_STRIX_STREAMS_DEFAULT} ${MISTRAL5_NANO_STRIX_VISION_DEFAULT}
   ${MISTRAL5_NANO_STRIX_LOOKUP_DEFAULT} ${MISTRAL5_NANO_STRIX_MODEL_REVISION_DEFAULT} ${MISTRAL5_NANO_STRIX_MODEL_REPO_DEFAULT}
   ${MISTRAL5_NANO_STRIX_RUNTIME_LIB_DEFAULT}' \
    || die "could not render ${PROJECT_DIR}/mistral5-nano-serve.sh"

  # shellcheck disable=SC2016
  strix_render_wrapper "${TEMPLATE_ROOT}/strix-crucible/mistral5-nano-prepare.sh" "${PROJECT_DIR}/mistral5-nano-prepare.sh" \
    '${MISTRAL5_NANO_STRIX_STATE_DIR_PATH} ${MISTRAL5_NANO_STRIX_MODEL_PATH_DEFAULT} ${MISTRAL5_NANO_STRIX_MODEL_REPO_DEFAULT}
   ${MISTRAL5_NANO_STRIX_MODEL_REVISION_DEFAULT} ${MISTRAL5_NANO_STRIX_SHARD_PATTERN_DEFAULT} ${MISTRAL5_NANO_STRIX_EXCLUDE_ARGS_DEFAULT}' \
    || die "could not render ${PROJECT_DIR}/mistral5-nano-prepare.sh"
}

# ── spark-e32 ─────────────────────────────────────────────────────────────────
# Same shape as setup-tensorfold-spark-qwen38-flash.sh: pinned recipe checkout,
# upstream owns install/prepare/stop, llama-swap owns the lifecycle. That is
# also why this variant reuses lib/tensorfold-helper.sh — its helpers (the
# Spark/CDI gates, the pinned checkout, the "what still needs downloading"
# gate, the catalog merge, the health-timeout raise, the sync and the smoke
# test) are engine-agnostic; only the file is named after TensorFold. Writing a
# third copy for a third recipe is how a fixed bug stays unfixed in two places.
install_spark_e32() {
  step "=== ${MISTRAL5_NANO_TITLE} (${MISTRAL5_NANO_VARIANT_NAME}) ==="

  if [[ "$RENDER_ONLY" == "1" ]]; then
    e32_prepare_dirs_and_render
    e32_export_catalog_vars
    echo
    warn "--render-only: nothing was pulled, downloaded, merged or restarted."
    warn "The rendered files are in ${PROJECT_DIR}. The catalog entry that a real run would merge:"
    echo
    # shellcheck disable=SC2016  # envsubst receives a literal variable list
    envsubst '${PROJECT_DIR} ${STATE_DIR} ${MISTRAL5_NANO_E32_CONTAINER_NAME} ${MISTRAL5_NANO_E32_NEMO_HOME} ${MISTRAL5_NANO_E32_MODEL_DIR} ${MISTRAL5_NANO_E32_PORT}
   ${LLAMA_SWAP_PORT} ${MISTRAL5_NANO_E32_MODEL_NAME} ${MISTRAL5_NANO_E32_CONTEXT_WINDOW} ${MISTRAL5_NANO_E32_MAX_TOKENS} ${MISTRAL5_NANO_E32_TITLE}
   ${MISTRAL5_NANO_E32_ALIASES_YAML_LIST} ${MISTRAL5_NANO_E32_REASONING} ${MISTRAL5_NANO_E32_INPUT_YAML_LIST}' \
      <"${TEMPLATE_ROOT}/spark-e32/models-entry.yml" | grep -vE '^\s*#|^\s*$'
    return 0
  fi

  # ── 1. Pre-flight, in cost order ─────────────────────────────────────────
  tensorfold_require_docker
  tensorfold_require_tooling
  tensorfold_require_llama_swap
  tensorfold_require_dgx_spark
  tensorfold_require_cdi_gpu

  # ── 2. What still needs downloading, and can we write the catalog? ───────
  tensorfold_require_llama_swap_config_writable "${LLAMA_SWAP_DIR}/config/config.yaml" \
    || die "llama-swap's config is not writable by this user — see the command above"

  step "Checking what still needs downloading"
  if e32_weights_present; then
    info "Checkpoint present: ${MISTRAL5_NANO_E32_MODEL_DIR}"
    MISTRAL5_NANO_E32_NEEDS_MODEL=no
  else
    MISTRAL5_NANO_E32_NEEDS_MODEL=yes
  fi
  if [[ -x "${MISTRAL5_NANO_E32_NEMO_HOME}/venv/bin/vllm" ]]; then
    MISTRAL5_NANO_E32_NEEDS_ENGINE=no
  else
    MISTRAL5_NANO_E32_NEEDS_ENGINE=yes
    info "Engine not installed under ${MISTRAL5_NANO_E32_NEMO_HOME}"
  fi
  if [[ "$MISTRAL5_NANO_E32_NEEDS_MODEL" == "yes" || "$MISTRAL5_NANO_E32_NEEDS_ENGINE" == "yes" ]]; then
    require_free_space "$HF_CACHE_DIR" "$(mistral5_nano_variant_get "$MISTRAL5_NANO_VARIANT_NAME" min_free_gb)" \
      "the missing pieces of ${MISTRAL5_NANO_TITLE}" \
      || die "not enough free space for what is missing — see above"
  else
    info "Nothing to download; skipping the free-disk check"
  fi

  # ── 3. Recipe checkout ───────────────────────────────────────────────────
  # Two engines holding weights is the fastest route to an OOM on 128 GiB, so
  # the stop happens before anything is downloaded.
  tensorfold_stop_running_model "$PROJECT_DIR" "$FORCE" "$MISTRAL5_NANO_CONTAINER"

  tensorfold_checkout_pinned_recipe "$MISTRAL5_NANO_RECIPE_DIR" \
    "$MISTRAL5_NANO_RECIPE_REPO" "$MISTRAL5_NANO_RECIPE_REF" \
    || die "could not converge the pinned recipe checkout"

  # ── 4. Layout + runtime files ────────────────────────────────────────────
  e32_prepare_dirs_and_render

  # ── 5. Weights, image, fork and venv ─────────────────────────────────────
  if [[ "$MISTRAL5_NANO_E32_NEEDS_MODEL" == "yes" || "$MISTRAL5_NANO_E32_NEEDS_ENGINE" == "yes" || "$FORCE" == "1" ]]; then
    step "Preparing the recipe (weights, image, fork, venv)"
    if ! STATE_DIR="$STATE_DIR" CONTAINER="$MISTRAL5_NANO_CONTAINER" bash "${PROJECT_DIR}/mistral5-nano-e32-prepare.sh"; then
      die "mistral5-nano-e32-prepare.sh failed — its output above names the step"
    fi
  else
    step "Everything is on disk, nothing to prepare"
  fi

  # ── 6. Catalog + llama-swap ──────────────────────────────────────────────
  e32_export_catalog_vars
  # shellcheck disable=SC2016  # envsubst receives a literal variable list
  tensorfold_merge_model_entry "${TEMPLATE_ROOT}/spark-e32/models-entry.yml" \
    "$(kw_config_file models.yml)" "${REPO_ROOT}/models.yml.default" \
    "$MISTRAL5_NANO_MODEL_NAME" "$FORCE" \
    '${PROJECT_DIR} ${STATE_DIR} ${MISTRAL5_NANO_E32_CONTAINER_NAME} ${MISTRAL5_NANO_E32_NEMO_HOME} ${MISTRAL5_NANO_E32_MODEL_DIR} ${MISTRAL5_NANO_E32_PORT}
   ${LLAMA_SWAP_PORT} ${MISTRAL5_NANO_E32_MODEL_NAME} ${MISTRAL5_NANO_E32_CONTEXT_WINDOW} ${MISTRAL5_NANO_E32_MAX_TOKENS} ${MISTRAL5_NANO_E32_TITLE}
   ${MISTRAL5_NANO_E32_ALIASES_YAML_LIST} ${MISTRAL5_NANO_E32_REASONING} ${MISTRAL5_NANO_E32_INPUT_YAML_LIST}' \
    || die "could not merge the catalog entry for ${MISTRAL5_NANO_MODEL_NAME}"

  tensorfold_llama_swap_raise_health_timeout "${LLAMA_SWAP_DIR}/config/config.yaml" "$MISTRAL5_NANO_HEALTH_TIMEOUT"
  tensorfold_sync_llama_swap "${LLAMA_SWAP_DIR}/config/config.yaml" "$LLAMA_SWAP_PORT" "$MISTRAL5_NANO_CONTAINER" \
    || die "llama-swap sync failed — check ${LLAMA_SWAP_DIR}/config/config.yaml"

  # ── 7. Smoke test ────────────────────────────────────────────────────────
  if [[ "$SKIP_SMOKE" == "1" ]]; then
    tensorfold_require_llama_swap_up "$MISTRAL5_NANO_MODEL_NAME" "$LLAMA_SWAP_PORT" 60 "$MISTRAL5_NANO_CONTAINER" \
      || die "llama-swap is not answering as expected after the sync"
    warn "Smoke test SKIPPED (--skip-smoke): llama-swap answered /health and"
    warn "listed ${MISTRAL5_NANO_MODEL_NAME}, but no request was sent — the engine"
    warn "itself has not been exercised. Load it once before relying on it."
  else
    # The standard smoke body is wrong for this engine twice over: the Mistral
    # tokenizers reject chat_template_kwargs outright (HTTP 400 "chat_template
    # is not supported for Mistral tokenizers"), and thinking cannot be
    # switched off here at all — reasoning_effort is low|high|max, never none.
    # The measured reasoning block for "Reply with OK." is ~26 tokens even at
    # low effort, so the ask runs at 512 to make sure message.content is
    # never null. (The variant note about rejecting "none" is the same fact.)
    local mistral_smoke_body
    mistral_smoke_body="$(printf '{"model":"%s","max_tokens":512,"temperature":0,"reasoning_effort":"low","messages":[{"role":"user","content":"Reply with OK."}]}' "$MISTRAL5_NANO_MODEL_NAME")"
    tensorfold_smoke_test "$MISTRAL5_NANO_MODEL_NAME" "$LLAMA_SWAP_PORT" "$MISTRAL5_NANO_HEALTH_TIMEOUT" "$MISTRAL5_NANO_CONTAINER" \
      "the first load reads ~63 GB and starts the vLLM engine; expect a few minutes" \
      "$mistral_smoke_body" \
      || die "the model did not answer through llama-swap — see the diagnosis above"
  fi

  # ── 8. Summary ───────────────────────────────────────────────────────────
  echo
  success "${MISTRAL5_NANO_TITLE} is installed through llama-swap"
  echo
  echo -e "  ${BOLD}Model id:${RESET}   ${MISTRAL5_NANO_MODEL_NAME}   (aliases: ${MISTRAL5_NANO_ALIASES:-none})"
  echo -e "  ${BOLD}OpenAI API:${RESET} http://localhost:${LLAMA_SWAP_PORT}/v1"
  echo -e "  ${BOLD}Engine:${RESET}       http://127.0.0.1:${MISTRAL5_NANO_PORT} (/v1/models is the readiness endpoint)"
  echo -e "  ${BOLD}Recipe:${RESET}       ${MISTRAL5_NANO_RECIPE_DIR}"
  echo -e "  ${BOLD}Weights:${RESET}      ${MISTRAL5_NANO_E32_MODEL_DIR}"
  echo -e "  ${BOLD}Runtime:${RESET}      ${PROJECT_DIR}/.env   (flags: MISTRAL5_NANO_E32_EXTRA_ARGS)"
  echo
  echo "  Serving ${MISTRAL5_NANO_E32_VARIANT}: context ${MISTRAL5_NANO_CONTEXT}, ${MISTRAL5_NANO_STREAMS} concurrent"
  echo "  sequences, GMU ${MISTRAL5_NANO_GMU}, MTP ${MISTRAL5_NANO_MTP_TOKENS} of 8 draft tokens."
  echo
  echo "  One model at a time. Both variants want the whole 128 GiB."
}

e32_weights_present() {
  local pat
  pat="$(mistral5_nano_variant_get "$MISTRAL5_NANO_VARIANT_NAME" weights_pattern)"
  [[ -f "${MISTRAL5_NANO_E32_MODEL_DIR}/params.json" ]] &&
    compgen -G "${MISTRAL5_NANO_E32_MODEL_DIR}/${pat}" >/dev/null 2>&1
}

e32_export_render_vars() {
  export PORT="${MISTRAL5_NANO_PORT}"
  export MISTRAL5_NANO_E32_TITLE="${MISTRAL5_NANO_TITLE}"
  export MISTRAL5_NANO_E32_RECIPE_DIR="${MISTRAL5_NANO_RECIPE_DIR}"
  export MISTRAL5_NANO_E32_NEMO_HOME="${MISTRAL5_NANO_E32_NEMO_HOME}"
  export MISTRAL5_NANO_E32_MODEL_DIR="${MISTRAL5_NANO_E32_MODEL_DIR}"
  export MISTRAL5_NANO_E32_STATE_DIR="${STATE_DIR}"
  export MISTRAL5_NANO_E32_CONTAINER_NAME="${MISTRAL5_NANO_CONTAINER}"
  export MISTRAL5_NANO_E32_VARIANT="${MISTRAL5_NANO_E32_VARIANT}"
  export MISTRAL5_NANO_E32_CONTEXT="${MISTRAL5_NANO_CONTEXT}"
  export MISTRAL5_NANO_E32_STREAMS="${MISTRAL5_NANO_STREAMS}"
  local _v; _v="$(mistral5_nano_variant_get "$MISTRAL5_NANO_VARIANT_NAME" batched_tokens)"; export MISTRAL5_NANO_E32_BATCHED_TOKENS="$_v"
  local _v; _v="$(mistral5_nano_variant_get "$MISTRAL5_NANO_VARIANT_NAME" gmu)"; export MISTRAL5_NANO_E32_GMU="$_v"
  export MISTRAL5_NANO_E32_MTP=1
  local _v; _v="$(mistral5_nano_variant_get "$MISTRAL5_NANO_VARIANT_NAME" mtp_tokens)"; export MISTRAL5_NANO_E32_MTP_TOKENS="$_v"
  export MISTRAL5_NANO_E32_EXTRA_ARGS="${MISTRAL5_NANO_E32_EXTRA_ARGS:-}"
  export MISTRAL5_NANO_E32_SERVICE_DIR="${PROJECT_DIR}"
  # The defaults baked into the wrappers, so a key missing from .env is a
  # default and not a crash.
  export MISTRAL5_NANO_E32_RECIPE_DIR_DEFAULT="${MISTRAL5_NANO_RECIPE_DIR}"
  export MISTRAL5_NANO_E32_NEMO_HOME_DEFAULT="${MISTRAL5_NANO_E32_NEMO_HOME}"
  export MISTRAL5_NANO_E32_MODEL_DIR_DEFAULT="${MISTRAL5_NANO_E32_MODEL_DIR}"
  export MISTRAL5_NANO_E32_MODEL_NAME_DEFAULT="${MISTRAL5_NANO_MODEL_NAME}"
  export MISTRAL5_NANO_E32_STATE_DIR_PATH="${STATE_DIR}"
  export MISTRAL5_NANO_E32_ENV_FILE="${PROJECT_DIR}/.env"
  export MISTRAL5_NANO_E32_CONTAINER_NAME_DEFAULT="${MISTRAL5_NANO_CONTAINER}"
  export MISTRAL5_NANO_E32_PORT_DEFAULT="${MISTRAL5_NANO_PORT}"
  export MISTRAL5_NANO_E32_CONTEXT_DEFAULT="${MISTRAL5_NANO_CONTEXT}"
  export MISTRAL5_NANO_E32_STREAMS_DEFAULT="${MISTRAL5_NANO_STREAMS}"
  local _v; _v="$(mistral5_nano_variant_get "$MISTRAL5_NANO_VARIANT_NAME" batched_tokens)"; export MISTRAL5_NANO_E32_BATCHED_DEFAULT="$_v"
  local _v; _v="$(mistral5_nano_variant_get "$MISTRAL5_NANO_VARIANT_NAME" gmu)"; export MISTRAL5_NANO_E32_GMU_DEFAULT="$_v"
  export MISTRAL5_NANO_E32_MTP_DEFAULT="1"
  local _v; _v="$(mistral5_nano_variant_get "$MISTRAL5_NANO_VARIANT_NAME" mtp_tokens)"; export MISTRAL5_NANO_E32_MTP_TOKENS_DEFAULT="$_v"
  export MISTRAL5_NANO_E32_VARIANT_DEFAULT="${MISTRAL5_NANO_E32_VARIANT}"
  export MISTRAL5_NANO_E32_IMAGE_DEFAULT="${MISTRAL5_NANO_E32_IMAGE}"
  export MISTRAL5_NANO_E32_MODEL_REPO_DEFAULT="${MISTRAL5_NANO_MODEL_REPO}"
  export MISTRAL5_NANO_E32_MODEL_REVISION_DEFAULT="${MISTRAL5_NANO_MODEL_REVISION}"
  local _v; _v="$(mistral5_nano_variant_get "$MISTRAL5_NANO_VARIANT_NAME" weights_pattern)"; export MISTRAL5_NANO_E32_SHARD_PATTERN_DEFAULT="$_v"
  export MISTRAL5_NANO_E32_TITLE="${MISTRAL5_NANO_TITLE}"
  export MISTRAL5_NANO_E32_VARIANT_NAME="${MISTRAL5_NANO_VARIANT_NAME}"
}

e32_export_catalog_vars() {
  export MISTRAL5_NANO_E32_MODEL_NAME="${MISTRAL5_NANO_MODEL_NAME}"
  export MISTRAL5_NANO_E32_CONTAINER_NAME="${MISTRAL5_NANO_CONTAINER}"
  export MISTRAL5_NANO_E32_PORT="${MISTRAL5_NANO_PORT}"
  export MISTRAL5_NANO_E32_TITLE="${MISTRAL5_NANO_TITLE}"
  export MISTRAL5_NANO_E32_CONTEXT_WINDOW="${MISTRAL5_NANO_CONTEXT}"
  export MISTRAL5_NANO_E32_MAX_TOKENS="${MISTRAL5_NANO_MAX_TOKENS}"
  export PROJECT_DIR STATE_DIR HF_CACHE_DIR LLAMA_SWAP_PORT
  export MISTRAL5_NANO_E32_ALIASES_YAML_LIST="$MISTRAL5_NANO_ALIASES_YAML_LIST"
  export MISTRAL5_NANO_E32_INPUT_YAML_LIST="$MISTRAL5_NANO_INPUT_YAML_LIST"
  local _v; _v="$(mistral5_nano_variant_get "$MISTRAL5_NANO_VARIANT_NAME" reasoning)"; export MISTRAL5_NANO_E32_REASONING="$_v"
  export MISTRAL5_NANO_E32_HEALTH_TIMEOUT="${MISTRAL5_NANO_HEALTH_TIMEOUT}"
}

e32_prepare_dirs_and_render() {
  step "Preparing the service layout"
  mistral5_nano_prepare_dir "$STATE_DIR" "$MISTRAL5_NANO_E32_NEMO_HOME/logs" "$MISTRAL5_NANO_E32_MODEL_DIR"
  e32_export_render_vars
  # tensorfold_render_serve_env renders exactly one variable (PORT) because the
  # TensorFold template owns exactly one, and its merge step then keeps whatever
  # the operator added. This template declares its own layout keys, so the
  # varlist-taking helper is the right one; it is the same shape and the same
  # preserve-foreign-keys rule, just not blind to the rest of the file.
  # shellcheck disable=SC2016  # envsubst expects the literal variable list
  strix_render_serve_env "${TEMPLATE_ROOT}/spark-e32/serve.env" "${PROJECT_DIR}/.env" \
    "$MISTRAL5_NANO_PORT" \
    '${PORT} ${MISTRAL5_NANO_E32_CONTAINER_NAME} ${MISTRAL5_NANO_E32_STATE_DIR} ${MISTRAL5_NANO_E32_NEMO_HOME} ${MISTRAL5_NANO_E32_MODEL_DIR}
   ${MISTRAL5_NANO_E32_RECIPE_DIR} ${MISTRAL5_NANO_E32_VARIANT} ${MISTRAL5_NANO_E32_CONTEXT} ${MISTRAL5_NANO_E32_STREAMS} ${MISTRAL5_NANO_E32_BATCHED_TOKENS}
   ${MISTRAL5_NANO_E32_GMU} ${MISTRAL5_NANO_E32_MTP} ${MISTRAL5_NANO_E32_MTP_TOKENS} ${MISTRAL5_NANO_E32_EXTRA_ARGS} ${MISTRAL5_NANO_E32_SERVICE_DIR}
   ${MISTRAL5_NANO_E32_TITLE}' \
    || die "could not render ${PROJECT_DIR}/.env"

  # shellcheck disable=SC2016
  strix_render_wrapper "${TEMPLATE_ROOT}/spark-e32/mistral5-nano-e32-serve.sh" "${PROJECT_DIR}/mistral5-nano-e32-serve.sh" \
    '${MISTRAL5_NANO_E32_RECIPE_DIR_DEFAULT} ${MISTRAL5_NANO_E32_NEMO_HOME_DEFAULT} ${MISTRAL5_NANO_E32_MODEL_DIR_DEFAULT} ${MISTRAL5_NANO_E32_MODEL_NAME_DEFAULT}
   ${MISTRAL5_NANO_E32_STATE_DIR_PATH} ${MISTRAL5_NANO_E32_ENV_FILE} ${MISTRAL5_NANO_E32_CONTAINER_NAME_DEFAULT} ${MISTRAL5_NANO_E32_PORT_DEFAULT}
   ${MISTRAL5_NANO_E32_CONTEXT_DEFAULT} ${MISTRAL5_NANO_E32_STREAMS_DEFAULT} ${MISTRAL5_NANO_E32_BATCHED_DEFAULT} ${MISTRAL5_NANO_E32_GMU_DEFAULT}
   ${MISTRAL5_NANO_E32_MTP_DEFAULT} ${MISTRAL5_NANO_E32_MTP_TOKENS_DEFAULT} ${MISTRAL5_NANO_E32_VARIANT_DEFAULT}' \
    || die "could not render ${PROJECT_DIR}/mistral5-nano-e32-serve.sh"

  # shellcheck disable=SC2016
  strix_render_wrapper "${TEMPLATE_ROOT}/spark-e32/mistral5-nano-e32-stop.sh" "${PROJECT_DIR}/mistral5-nano-e32-stop.sh" \
    '${MISTRAL5_NANO_E32_RECIPE_DIR_DEFAULT} ${MISTRAL5_NANO_E32_CONTAINER_NAME_DEFAULT} ${MISTRAL5_NANO_E32_NEMO_HOME_DEFAULT} ${MISTRAL5_NANO_E32_ENV_FILE}' \
    || die "could not render ${PROJECT_DIR}/mistral5-nano-e32-stop.sh"

  # shellcheck disable=SC2016
  strix_render_wrapper "${TEMPLATE_ROOT}/spark-e32/mistral5-nano-e32-prepare.sh" "${PROJECT_DIR}/mistral5-nano-e32-prepare.sh" \
    '${MISTRAL5_NANO_E32_RECIPE_DIR_DEFAULT} ${MISTRAL5_NANO_E32_NEMO_HOME_DEFAULT} ${MISTRAL5_NANO_E32_MODEL_DIR_DEFAULT}
   ${MISTRAL5_NANO_E32_STATE_DIR_PATH} ${MISTRAL5_NANO_E32_CONTAINER_NAME_DEFAULT} ${MISTRAL5_NANO_E32_ENV_FILE}
   ${MISTRAL5_NANO_E32_IMAGE_DEFAULT} ${MISTRAL5_NANO_E32_MODEL_REPO_DEFAULT}
   ${MISTRAL5_NANO_E32_MODEL_REVISION_DEFAULT} ${MISTRAL5_NANO_E32_SHARD_PATTERN_DEFAULT}' \
    || die "could not render ${PROJECT_DIR}/mistral5-nano-e32-prepare.sh"
  chmod 0755 "${PROJECT_DIR}/mistral5-nano-e32-serve.sh" "${PROJECT_DIR}/mistral5-nano-e32-stop.sh" "${PROJECT_DIR}/mistral5-nano-e32-prepare.sh" 2>/dev/null || true
}

check_status() {
  local v="$1"
  echo ""
  echo -e "${BOLD}mistral5-nano-${v} status${RESET}  ${MISTRAL5_NANO_MODEL_NAME}  (${MISTRAL5_NANO_TITLE})"
  echo ""
  echo -e "  ${BOLD}Variant:${RESET}     ${v}  engine ${MISTRAL5_NANO_ENGINE}"
  echo -e "  ${BOLD}Service dir:${RESET} ${PROJECT_DIR}"
  if [[ "$MISTRAL5_NANO_ENGINE" == "vllm-e32" ]]; then
    echo -e "  ${BOLD}Weights:${RESET}     ${MISTRAL5_NANO_E32_MODEL_DIR}"
  else
    echo -e "  ${BOLD}Weights:${RESET}     ${MISTRAL5_NANO_STRIX_MODEL_PATH}"
  fi
  echo -e "  ${BOLD}Revision:${RESET}    ${MISTRAL5_NANO_MODEL_REVISION}$(_mistral5_nano_revision_note "$v")"
  echo -e "  ${BOLD}API:${RESET}         http://localhost:${LLAMA_SWAP_PORT}/v1  (model: ${MISTRAL5_NANO_MODEL_NAME})"

  if [[ "$MISTRAL5_NANO_ENGINE" == "crucible" ]]; then
    crucible_check
  else
    e32_check
  fi
}

e32_check() {
  local pat want have
  pat="$(mistral5_nano_variant_get "$MISTRAL5_NANO_VARIANT_NAME" weights_pattern)"
  want="$(kw_pin mistral5-nano-e32-recipe digest)"
  echo ""
  echo -e "  ${BOLD}Recipe:${RESET}"
  if [[ -d "${MISTRAL5_NANO_RECIPE_DIR}/.git" ]]; then
    have="$(git -C "$MISTRAL5_NANO_RECIPE_DIR" rev-parse HEAD 2>/dev/null || echo '?')"
    echo "    ${MISTRAL5_NANO_RECIPE_DIR}"
    echo "    HEAD ${have:0:12}  pinned ${want:0:12}$([[ "$have" == "$want" ]] && echo '  ok' || echo '  DIVERGED')"
    [[ "$have" != "$want" ]] && MISTRAL5_NANO_FITS_OK=0
    if [[ -n "$(git -C "$MISTRAL5_NANO_RECIPE_DIR" status --porcelain 2>/dev/null)" ]]; then
      warn "the recipe checkout has local changes; a re-run discards them"
    fi
  else
    echo -e "    ${YELLOW}no checkout at ${MISTRAL5_NANO_RECIPE_DIR}${RESET}"
    MISTRAL5_NANO_COMPLETE=0
  fi
  # The recipe pins image / fork / wheel internally, and versions.yml carries
  # the same three numbers so a bump is visible in one diff. That only stays
  # true if someone checks, so --check reads them out of the checkout's own
  # scripts/common.sh and says which one moved.
  echo -e "  ${BOLD}Recipe pins:${RESET}"
  if [[ -r "${MISTRAL5_NANO_RECIPE_DIR}/scripts/common.sh" ]]; then
    local have want drift=0
    for pair in "image:${MISTRAL5_NANO_RECIPE_DIR}/scripts/common.sh:IMAGE" \
                "fork:${MISTRAL5_NANO_RECIPE_DIR}/scripts/common.sh:FORK_COMMIT" \
                "wheel:${MISTRAL5_NANO_RECIPE_DIR}/scripts/common.sh:PRECOMPILED_COMMIT"; do
      local name="${pair%%:*}" file="${pair#*:}" key="${pair##*:}" var
      file="${file%:*}"
      # Both spellings the recipe uses, in one pass: IMAGE is declared as
      # `${IMAGE:-<tag>}` so an override is possible, the two commits are bare.
      var="$(grep -m1 -E "^[[:space:]]*${key}=" "$file" 2>/dev/null \
        | sed -E 's/^[^=]+=//; s/^\$\{[A-Z_]+:-//; s/\}.*$//; s/[[:space:]]+#.*$//')"
      have="$var"
      case "$name" in
        image) want="$(kw_pin mistral5-nano-e32-image package):$(kw_version mistral5-nano-e32-image)" ;;
        fork) want="$(kw_pin mistral5-nano-e32-fork digest)" ;;
        *) want="$(kw_pin mistral5-nano-e32-wheel digest)" ;;
      esac
      if [[ -z "$have" ]]; then
        echo "    ${name}: the checkout does not declare it (renamed upstream?)"
        drift=1
      elif [[ "$have" == "$want" ]]; then
        echo "    ${name}: ${have}  ok"
      else
        warn "${name}: the checkout says ${have}, versions.yml pins ${want}"
        drift=1
      fi
    done
    if [[ "$drift" == "1" ]]; then
      warn "a re-run installs what the checkout says, so one of the two is stale."
      warn "Either bump versions.yml to match, or converge the checkout (--force)."
    fi
  else
    echo -e "    ${YELLOW}no scripts/common.sh to read${RESET}"
  fi
  echo -e "  ${BOLD}Engine:${RESET}"
  if [[ -x "${MISTRAL5_NANO_E32_NEMO_HOME}/venv/bin/vllm" ]]; then
    echo "    venv ready at ${MISTRAL5_NANO_E32_NEMO_HOME}/venv"
  else
    echo -e "    ${YELLOW}no venv under ${MISTRAL5_NANO_E32_NEMO_HOME}${RESET} — a re-run installs it"
    MISTRAL5_NANO_COMPLETE=0
  fi
  echo -e "  ${BOLD}Weights:${RESET}"
  if [[ -f "${MISTRAL5_NANO_E32_MODEL_DIR}/params.json" ]] && compgen -G "${MISTRAL5_NANO_E32_MODEL_DIR}/${pat}" >/dev/null 2>&1; then
    echo "    $(du -sSh "$MISTRAL5_NANO_E32_MODEL_DIR" 2>/dev/null | cut -f1) under ${MISTRAL5_NANO_E32_MODEL_DIR}"
  else
    echo -e "    ${YELLOW}missing${RESET} — a re-run downloads ~${MISTRAL5_NANO_WEIGHT_GB} GB"
    MISTRAL5_NANO_COMPLETE=0
  fi
  echo -e "  ${BOLD}Container:${RESET}"
  if docker inspect "$MISTRAL5_NANO_CONTAINER" >/dev/null 2>&1; then
    echo "    $(docker inspect -f '{{.State.Status}}' "$MISTRAL5_NANO_CONTAINER" 2>/dev/null) — $(docker inspect -f '{{.State.Running}}' "$MISTRAL5_NANO_CONTAINER" 2>/dev/null | grep -q true && echo 'vLLM may be loaded' || echo 'stopped')"
  else
    echo -e "    ${YELLOW}${MISTRAL5_NANO_CONTAINER} does not exist${RESET}"
  fi
  echo -e "  ${BOLD}llama-swap:${RESET}"
  if curl -sf --max-time 5 "http://127.0.0.1:${LLAMA_SWAP_PORT}/v1/models" 2>/dev/null | grep -q "$MISTRAL5_NANO_MODEL_NAME"; then
    echo "    serving ${MISTRAL5_NANO_MODEL_NAME} on :${LLAMA_SWAP_PORT}"
  elif curl -sf --max-time 5 "http://127.0.0.1:${LLAMA_SWAP_PORT}/health" >/dev/null 2>&1; then
    echo -e "    running, but ${MISTRAL5_NANO_MODEL_NAME} is not listed — check ${LLAMA_SWAP_DIR}/config/config.yaml"
  else
    echo -e "    ${YELLOW}not answering on :${LLAMA_SWAP_PORT}${RESET}"
  fi
  return 0
}

_mistral5_nano_revision_note() {
  local v="$1" pin
  pin="$(mistral5_nano_variant_get "$v" revision_pin)"
  if [[ -n "$pin" ]]; then
    printf '  \033[1;33m(pinned: the engine reads params.json)\033[0m'
  else
    printf '  (recorded, not pinned)'
  fi
}

crucible_check() {
  local pat
  pat="$(mistral5_nano_variant_get "$MISTRAL5_NANO_VARIANT_NAME" weights_pattern)"
  echo ""
  echo -e "  ${BOLD}Engine:${RESET}"
  if [[ -x "${MISTRAL5_NANO_STRIX_HOME}/build/crucible" ]]; then
    local tag="?"
    [[ -f "${STATE_DIR}/.engine-tag" ]] && tag="$(cat "${STATE_DIR}/.engine-tag")"
    echo "    installed at ${MISTRAL5_NANO_STRIX_HOME}/build/crucible"
    "${MISTRAL5_NANO_STRIX_HOME}/build/crucible" --version 2>/dev/null | head -1 | sed 's/^/    version: /' || true
    if [[ "$tag" != "$MISTRAL5_NANO_STRIX_VERSION" ]]; then
      warn "checkout is at ${tag}, versions.yml pins ${MISTRAL5_NANO_STRIX_VERSION}"
      MISTRAL5_NANO_FITS_OK=0
    fi
  else
    echo -e "    ${YELLOW}not installed${RESET} — run: ./setup-mistral5-nano.sh --variant ${MISTRAL5_NANO_VARIANT_NAME}"
    MISTRAL5_NANO_COMPLETE=0
  fi
  # The engine's own answer, not this script's guess, plus the line the wrapper
  # actually got rendered from. Two different questions: "what is on this box"
  # and "what will the running stack load".
  echo -e "  ${BOLD}HIP runtime:${RESET}"
  crucible_hip_runtime_state || true
  if crucible_hip_runtime_ok; then
    echo "    $(crucible_runtime_label)"
  else
    warn "$(crucible_runtime_label) — crucible needs ROCm 10.2+. A re-run installs the private runtime this checkout pins (MISTRAL5_NANO_PRIVATE_RUNTIME=no turns that off)."
    MISTRAL5_NANO_COMPLETE=0
  fi
  if [[ -r "${PROJECT_DIR}/.env" ]]; then
    local rl
    rl="$(sed -nE 's/^MISTRAL5_NANO_STRIX_RUNTIME_LIB="(.*)"$/\1/p' "${PROJECT_DIR}/.env" 2>/dev/null | head -1)"
    if [[ -z "$rl" ]]; then
      echo "    wrapper: the host's own ROCm (MISTRAL5_NANO_STRIX_RUNTIME_LIB empty)"
    elif [[ -d "$rl" ]]; then
      echo "    wrapper: private runtime at ${rl}"
    else
      warn "the wrapper points at ${rl}, which does not exist — re-run the task"
      MISTRAL5_NANO_COMPLETE=0
    fi
  fi
  echo -e "  ${BOLD}Weights:${RESET}"
  if [[ -f "${MISTRAL5_NANO_STRIX_MODEL_PATH}/params.json" ]] && compgen -G "${MISTRAL5_NANO_STRIX_MODEL_PATH}/${pat}" >/dev/null 2>&1; then
    local n sz
    n=$(find "$MISTRAL5_NANO_STRIX_MODEL_PATH" -maxdepth 1 -name "$pat" 2>/dev/null | wc -l)
    sz=$(du -sSh "$MISTRAL5_NANO_STRIX_MODEL_PATH" 2>/dev/null | cut -f1)
    echo "    ${n} shard(s), ${sz} under ${MISTRAL5_NANO_STRIX_MODEL_PATH}"
  else
    echo -e "    ${YELLOW}missing${RESET} — a re-run downloads ~${MISTRAL5_NANO_WEIGHT_GB} GB"
    MISTRAL5_NANO_COMPLETE=0
  fi
  echo -e "  ${BOLD}Runtime files:${RESET}"
  local f
  for f in ".env" "mistral5-nano-serve.sh" "mistral5-nano-prepare.sh"; do
    if [[ -e "${PROJECT_DIR}/${f}" ]]; then
      echo -e "    ${f}  $(stat -c '%a' "${PROJECT_DIR}/${f}" 2>/dev/null || echo '?')"
    else
      echo -e "    ${YELLOW}${f} missing${RESET}"
      MISTRAL5_NANO_COMPLETE=0
    fi
  done
  echo -e "  ${BOLD}Hardware:${RESET}"
  strix_status_gpu || true
  strix_status_gtt || true
  strix_report_locked_memory || true
  # The verdict behind the line above. This is the only --check finding that
  # stops the install rather than reporting it, because the failure it guards
  # is not "will not fit" but "loads halfway and dies hours later" — on a
  # 95B/128 GiB box the reserve is what makes the weights resident, and half of
  # it (ttm only, or gttsize only) is the state that produces that.
  case "${STRIX_GTT:-unknown}" in
  active) ;;
  mismatched)
    warn "only one of the two kernel knobs is set; the engine may load and may not."
    warn "Run tasks/setup-strix-halo-tuning.sh so both agree, then reboot." ;;
  *)
    MISTRAL5_NANO_FITS_OK=0
    err_msg "the GPU memory reserve is not active. This stack refuses to start without it,"
    err_msg "because the alternative is a checkpoint that reads 30 GB in and fails." ;;
  esac
  echo -e "  ${BOLD}llama-swap:${RESET}"
  if curl -sf --max-time 5 "http://127.0.0.1:${LLAMA_SWAP_PORT}/v1/models" >/dev/null 2>&1; then
    if curl -sf --max-time 5 "http://127.0.0.1:${LLAMA_SWAP_PORT}/v1/models" 2>/dev/null | grep -q "$MISTRAL5_NANO_MODEL_NAME"; then
      echo "    serving ${MISTRAL5_NANO_MODEL_NAME} on :${LLAMA_SWAP_PORT}"
    else
      echo -e "    running, but ${MISTRAL5_NANO_MODEL_NAME} is not listed — check ${LLAMA_SWAP_DIR}/config/config.yaml"
    fi
  else
    echo -e "    ${YELLOW}not answering on :${LLAMA_SWAP_PORT}${RESET}"
  fi
  return 0
}


for v in "${MISTRAL5_NANO_TARGETS[@]}"; do
  mistral5_nano_variant_vars "$v"
  if [[ "$CHECK_ONLY" == "1" ]]; then
    check_status "$v"
    continue
  fi
  if [[ "$MISTRAL5_NANO_ENGINE" == "vllm-e32" ]]; then
    install_spark_e32
  else
    install_strix_crucible
  fi
done

if [[ "$RENDER_ONLY" == "1" ]]; then
  echo
  warn "--render-only: files written under the service dir; nothing was downloaded,"
  warn "merged, or restarted. A run without the flag is the same command."
  exit 0
fi

if [[ "$CHECK_ONLY" == "1" ]]; then
  if [[ "$MISTRAL5_NANO_FITS_OK" != "1" ]]; then
    echo
    err_msg "one or more stacks above do not fit what this box reports."
    err_msg "A 95B MoE on 128 GiB is at the ceiling by design: the GPU memory reserve is"
    err_msg "what makes the weights load instead of half-loading and dying. Run"
    err_msg "tasks/setup-strix-halo-tuning.sh, reboot, and re-run --check."
    exit 1
  fi
  if [[ "$MISTRAL5_NANO_COMPLETE" != "1" ]]; then
    echo
    warn "this box could host the stack above, but it is not installed yet."
    warn "Nothing was written: --check reads. The next command is the same invocation"
    warn "without --check."
    exit 2
  fi
  exit 0
fi

echo
success "Mistral 5 Nano is installed through llama-swap"
echo -e "  ${BOLD}OpenAI API:${RESET} http://localhost:${LLAMA_SWAP_PORT}/v1"
for v in "${MISTRAL5_NANO_TARGETS[@]}"; do
  mistral5_nano_variant_vars "$v"
  echo -e "  ${v}: model ${MISTRAL5_NANO_MODEL_NAME} on 127.0.0.1:${MISTRAL5_NANO_PORT}"
done
