#!/usr/bin/env bash
# shellcheck disable=SC1091
# =============================================================================
# setup-gufo-strix-halo-qwen38-27b.sh — shim for qwen38-27b
# =============================================================================
# WHAT THIS IS NOW.
#   This script used to be 600 lines that differed from its sibling only in
#   constants. The constants moved into lib/gufo-variants.sh and the code moved
#   into tasks/setup-gufo-strix-halo-qwen.sh, which is what actually runs. What
#   is left here is the part that cannot move: the NAME of this file, the flags
#   it accepts, the environment variables it reads, and the help text that
#   quotes its numbers.
#
#   That is not nostalgia. machine-config.yml, AUTOMATIONS.md and every install
#   already on disk reference this path and these variable names, and a
#   unification that breaks them is a breaking change that bought nothing. So:
#
#     ./setup-gufo-strix-halo-qwen38-27b.sh  ==  setup-gufo-strix-halo-qwen.sh --variant qwen38-27b
#
#   for every flag, every default, and every directory.
#
# WHAT THIS DOES
#   1. translates the legacy variable names onto the unified script's
#   2. renders its own --help (so reading --help on this file still tells you
#      about THIS model, with this model's numbers, from the table)
#   3. execs the unified task with --variant qwen38-27b
#
# Everything else — the gates, the download, the rendering, the catalog, the
# smoke test, the --check vocabulary — lives in setup-gufo-strix-halo-qwen.sh
# and lib/strix-halo-helper.sh. See docs/plans/2026-12-06-gufo-unification.md
# for what changed and why.
#
# Usage:
#   ./setup-gufo-strix-halo-qwen38-27b.sh              # install / converge
#   ./setup-gufo-strix-halo-qwen38-27b.sh --check      # status, no writes
#   ./setup-gufo-strix-halo-qwen38-27b.sh --quant UD-IQ4_XS   # smaller shard
#   ./setup-gufo-strix-halo-qwen38-27b.sh --port 8911  # different port
#   ./setup-gufo-strix-halo-qwen38-27b.sh --skip-smoke # do not load it now
#   ./setup-gufo-strix-halo-qwen38-27b.sh --help
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GUFO_VARIANT_NAME="qwen38-27b"
UNIFIED_TASK="${SCRIPT_DIR}/setup-gufo-strix-halo-qwen.sh"

# shellcheck source=../lib/helpers.sh
source "${SCRIPT_DIR}/../lib/helpers.sh"
# Only for the getters that back --help. This file must not contain a variant
# fact of its own, because that is how two files end up disagreeing.
# shellcheck source=../lib/gufo-variants.sh
source "${SCRIPT_DIR}/../lib/gufo-variants.sh"

# ── Legacy environment names → the unified task's names ──────────────────────
# The `-: ${X:-}` form is deliberate: if the caller already set the new name we
# do not overwrite it, and if they set only the old name it becomes the new one.
export GUFO_PORT="${GUFO_PORT:-${GUFO_27B_PORT:-}}"
export GUFO_HEALTH_TIMEOUT="${GUFO_HEALTH_TIMEOUT:-${GUFO_27B_HEALTH_TIMEOUT:-}}"
export GUFO_MIN_FREE_GB="${GUFO_MIN_FREE_GB:-${STRIX_27B_MIN_FREE_GB:-}}"
# GUFO_27B_MODEL_GB is derived inside the task, never set by hand.
if [[ -n "${GUFO_27B_MODEL_GB:-}" ]]; then
  warn "GUFO_27B_MODEL_GB is not a lever any more; use GUFO_MIN_FREE_GB (default $(gufo_variant_get "$GUFO_VARIANT_NAME" min_free_gb) GB for this variant) or GUFO_IMAGE_GB"
fi
# The sibling question is answered from the variant table now, so this name is
# accepted and forwarded, and it adds a directory to look at rather than being
# the only directory looked at. It must NOT be defaulted to the table's own
# sibling directory: the unified task already looks there, and naming it twice
# makes --check list the same stack twice (`flash, qwen4, flash`). It stays the
# lever for a stack that is not in the table, and STRIX_SIBLING_ENV — the name
# both legacy scripts read for the .env inside that directory — is forwarded
# with it instead of being silently dropped.
export STRIX_SIBLING_DIR="${STRIX_SIBLING_DIR:-}"
export STRIX_SIBLING_ENV="${STRIX_SIBLING_ENV:-}"

if [[ -v GUFO_GPU_MEMORY_UTILIZATION && -n "${GUFO_GPU_MEMORY_UTILIZATION:-}" ]]; then
  warn "GUFO_GPU_MEMORY_UTILIZATION is set but no longer read: --gpu-memory-utilization is not a Gufo flag (the engine answers 'unexpected argument' and exits 2)."
  warn "If you need to shrink what this stack claims, use the host aperture knobs (setup-strix-halo-tuning.sh) and GUFO_CACHE_RAM_BYTES."
fi

usage() {
  cat <<EOF
setup-gufo-strix-halo-qwen38-27b.sh — $(gufo_variant_get "$GUFO_VARIANT_NAME" title) via Gufo on AMD Strix Halo

Installs the pinned Gufo runtime as a llama-swap-managed model and downloads
the $(gufo_variant_get "$GUFO_VARIANT_NAME" repo) checkpoint ($(gufo_variant_get "$GUFO_VARIANT_NAME" quant_default)).

This file is a shim: it sets the variant and runs
  $(basename "$UNIFIED_TASK") --variant ${GUFO_VARIANT_NAME}
Nothing here installs anything, which is the point — there is one code path
that does, and this is one way of asking for one row of it.

USAGE
  $0 [OPTIONS]

OPTIONS
  --port <n>            Port Gufo binds on the host network (default: ${GUFO_PORT:-$(gufo_variant_get "$GUFO_VARIANT_NAME" port)}).
                        llama-swap's proxy points at it, so changing it after the
                        first install also needs the entry to be converged — see
                        "Re-run policy".
  --health-timeout <s>  Seconds a first load may take (default: ${GUFO_HEALTH_TIMEOUT:-$(gufo_variant_get "$GUFO_VARIANT_NAME" health_timeout)}).
                        Raises llama-swap's GLOBAL healthCheckTimeout to at least
                        this (the field is global in llama-swap, not per-model) and
                        bounds the smoke-test wait. A first load reads most of a
                        checkpoint this size off the disk; this number is
                        deliberately boring.
  --dir <path>          Service dir (default: $(gufo_variant_get "$GUFO_VARIANT_NAME" dir))
  --hf-cache <path>     Host HuggingFace cache (default: ${HF_CACHE_DIR:-$HOME/.cache/huggingface})
  --state-dir <path>    Marker/logs dir (default: ${STATE_DIR:-$(gufo_variant_get "$GUFO_VARIANT_NAME" dir)/.state})
  --quant <label>       Which shard to serve (default: $(gufo_variant_get "$GUFO_VARIANT_NAME" quant_default)). The file
                        list and the serve path both come from this, so the two
                        cannot disagree. UD-IQ3_XXS (~10.9 GB) is the label to reach
                        for when memory matters more than quality.
  --force               Stop the running model first and force the catalog
                        re-merge even if the rendered entry is unchanged
  --skip-smoke          Do not load the model after installing. llama-swap is
                        still health-checked and its /v1/models is still read —
                        what you lose is the one chat completion that proves the
                        engine actually answers.
  --check               Show installation status and exit
  --help                Show this help

ENVIRONMENT (every flag above has an env equivalent)
  GUFO_27B_PORT, GUFO_27B_HEALTH_TIMEOUT, STRIX_27B_MIN_FREE_GB,
  PROJECT_DIR, HF_CACHE_DIR, STATE_DIR, LLAMA_SWAP_PORT, LLAMA_SWAP_DIR,
  GUFO_IMAGE, GUFO_IMAGE_TAG, GUFO_IMAGE_DIGEST, GUFO_MODEL_REPO,
  GUFO_MODEL_REVISION, GUFO_QUANT, GUFO_DRAFT_REPO, CONTAINER_RUNTIME,
  CONTAINER_EXTRA_ARGS, GUFO_ENTRYPOINT, GUFO_EXTRA_ARGS, GUFO_SPEC_ARGS,
  GUFO_CONTEXT_WINDOW, GUFO_MAX_TOKENS, GUFO_SESSIONS, GUFO_SHM_SIZE,
  GUFO_CACHE_DISK_STAGING_BYTES, GUFO_CACHE_RAM_BYTES, GUFO_IMAGE_GB,
  GPU_RESERVE_GIB (read here, written by setup-strix-halo-tuning),
  STRIX_MIN_RAM_GIB (the RAM floor, 120 GiB by default),
  STRIX_ALLOW_UNTUNED, STRIX_HW_CHECK, STRIX_SIBLING_DIR, STRIX_SIBLING_ENV, SKIP_SMOKE, FORCE

  GUFO_GPU_MEMORY_UTILIZATION is no longer read — see the note above. It drove
  a flag the engine does not have, so leaving it set could only break a load.

WHAT THIS VARIANT IS
  Model id    $(gufo_variant_get "$GUFO_VARIANT_NAME" model_name)
  Aliases     $(gufo_variant_get "$GUFO_VARIANT_NAME" aliases)
  Container   $(gufo_variant_get "$GUFO_VARIANT_NAME" container)   port $(gufo_variant_get "$GUFO_VARIANT_NAME" port)
  Directory   $(gufo_variant_get "$GUFO_VARIANT_NAME" dir)
  Repo        $(gufo_variant_get "$GUFO_VARIANT_NAME" repo)
  Files       $(gufo_variant_get "$GUFO_VARIANT_NAME" shard_pattern) + $(gufo_variant_get "$GUFO_VARIANT_NAME" mmproj_pattern)
  Sidecar     $(gufo_variant_get "$GUFO_VARIANT_NAME" draft_repo) :: $(gufo_variant_get "$GUFO_VARIANT_NAME" draft_pattern)
  Speculation $(gufo_variant_get "$GUFO_VARIANT_NAME" spec_args) (the wrapper adds the path flag; clear GUFO_SPEC_ARGS to switch it off)
  Context     $(gufo_variant_get "$GUFO_VARIANT_NAME" context) tokens, $(gufo_variant_get "$GUFO_VARIANT_NAME" sessions) session(s)
  Weights     ~$(gufo_variant_get "$GUFO_VARIANT_NAME" weights_gb) GB, cold install ~${GUFO_MIN_FREE_GB:-$(gufo_variant_get "$GUFO_VARIANT_NAME" min_free_gb)} GB free

  $(gufo_variant_get "$GUFO_VARIANT_NAME" notes)

COEXISTENCE
  The sibling is $(gufo_variant_get qwen38-flash title) via
  ./setup-gufo-strix-halo-qwen38-flash.sh (port $(gufo_variant_get qwen38-flash port)), and
  Qwen4-35B-A3B via --variant qwen4-35b-a3b (port $(gufo_variant_get qwen4-35b-a3b port)).
  Both 27B and Flash-Next at UD-Q4_K_XL is ~119.9 GiB of weights against a
  ${GPU_RESERVE_GIB:-120} GiB reserve, which is the whole aperture before a single KV page:
  it does not fit. The recipe that does is Flash-Next at UD-IQ4_XS next to
  this, ~104 GiB, or one model at a time through llama-swap. Read the budget
  block of --check before assuming two can coexist.

RUNTIME MODEL
  There is no docker-compose stack for this model. llama-swap starts the
  container on demand (serve.cmd blocks for its lifetime) and stops it via
  cmdStop. Consume the API through llama-swap:
    http://localhost:${LLAMA_SWAP_PORT:-9292}/v1  (model: $(gufo_variant_get "$GUFO_VARIANT_NAME" model_name))
  Serve levers (sessions, context, the RAM-cache budget, speculation flags,
  extra docker args) live in $(gufo_variant_get "$GUFO_VARIANT_NAME" dir)/.env — a re-run re-renders
  the keys it owns and keeps every line you added. Gufo's own flags:
    docker run --rm --entrypoint gufo <the pinned Gufo image, see versions.yml> serve llm --help
  checkEndpoint is /v1/models, not /health: Gufo opens its port before the
  weights are resident, so "the port answers" is not readiness.
  To see what the container would be told without starting it:
    GUFO_DRY_RUN=1 bash $(gufo_variant_get "$GUFO_VARIANT_NAME" dir)/gufo-serve.sh

RE-RUN POLICY (converge by default)
  Re-running re-renders .env and both wrappers, short-circuits prepare when the
  weights are cached, replaces the catalog entry only if the rendered entry
  changed, raises healthCheckTimeout once, and restarts llama-swap only when
  its config changed. The one non-convergeable case is documented and exits 0:
  the GPU reserve written but not active (needs a reboot).
  Changing --port/--dir/--hf-cache here does NOT rewrite the existing
  llama-swap entry (add-only sync), even though models.yml is updated. Fix:
  delete this model's section from ${LLAMA_SWAP_DIR:-/srv/llama-swap}/config/config.yaml and
  re-run.

TRUST BOUNDARY
  llama-swap runs as root and execs $(gufo_variant_get "$GUFO_VARIANT_NAME" dir)/gufo-serve.sh, so write
  access to that directory is root access. The wrappers are rendered from this
  repo, are mode 0755, and carry no secrets.
EOF
  exit 0
}

# The flags this path has always accepted, in the same order and with the same
# error text. Anything else is this script's own error, not the unified one's,
# because "Unknown option: --prot" is a message a reader of THIS file should
# recognise.
ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
  --variant)
    # Only --variant qwen38-27b is a fact about this file, so the only
    # honest answer to the others is that they belong to the other entry.
    [[ $# -gt 1 ]] || error "--variant requires an argument"
    [[ "$2" == "$GUFO_VARIANT_NAME" ]] ||
      error "this script IS --variant ${GUFO_VARIANT_NAME}; --variant $2 is a different entry, use tasks/setup-gufo-strix-halo-qwen.sh"
    shift
    ;;
  --port | --health-timeout | --dir | --hf-cache | --state-dir | --quant)
    [[ $# -gt 1 ]] || error "$1 requires an argument"
    ARGS+=("$1" "$2")
    shift 2
    continue
    ;;
  --force | --skip-smoke | --check | --render-only)
    ARGS+=("$1")
    ;;
  -h | --help) usage ;;
  *)
    error "Unknown option: $1  (use --help for usage)"
    ;;
  esac
  shift
done

exec bash "$UNIFIED_TASK" --variant "$GUFO_VARIANT_NAME" "${ARGS[@]}"
