#!/usr/bin/env bash
# shellcheck disable=SC1091
# =============================================================================
# setup-gufo-strix-halo-qwen.sh
# Installs a Gufo-served model on an AMD Strix Halo machine (Ryzen AI MAX+ 395
# / Radeon 8060S / gfx1151), managed by llama-swap. One script, every variant.
#
# WHY THIS EXISTS
#   Two 600-line scripts used to be the Gufo line: they differed only in
#   constants, and every fix had to be made twice. The variant constants now
#   live in lib/gufo-variants.sh as data, and this file is the one code path
#   that reads them. The two old scripts are shims that set a variant and
#   exec this one, so nothing that references their paths or their environment
#   variables changes.
#
# Engine (pinned):
#   ghcr.io/gufo-org/toolboxes/gufo-runtime — GUFO_IMAGE_TAG plus a verified
#   GUFO_IMAGE_DIGEST, so the reference is immutable and still readable. The
#   image id resolved at pull time is recorded in .engine-version, so --check
#   can tell "the tag moved" from "you are still running what we installed".
#   The registry publishes tags WITHOUT a "v" prefix, which is the one thing a
#   copied `vX.Y.Z` always gets wrong: a v-prefixed tag is a 404 on ghcr.io and
#   fails a cold install.
#
# Weights:
#   Per variant — repo, quant, shard pattern and the sidecars are in the table.
#   Revisions are recorded, not pinned: a hard --revision in the download line
#   would make a normal re-run re-fetch tens of GB after any upstream push.
#   The recorded-vs-current comparison is an advisory warning.
#
# Workflow (all steps idempotent, converge on a re-run):
#   1. pre-flight in cost order: docker, tooling, llama-swap, the Strix Halo
#      gate, the tuning state, memlock/devices/swap — and only then what still
#      needs downloading, then free disk for the missing pieces only. A re-run
#      with everything cached runs no disk check at all.
#   2. llama-swap config.yaml writability probe (read-only) — before the
#      download, because a cold install must not burn tens of GB against a
#      root:root file it cannot write.
#   3. engine image pull (only if missing), directories, render .env + the two
#      wrappers
#   4. gufo-prepare.sh downloads the checkpoint files it lists itself (single
#      source of truth) and records the resolved revisions
#   5. merge the catalog entry additively, raise the global healthCheckTimeout,
#      sync llama-swap (restart only on change), smoke test
#
# Trust boundary: the llama-swap service (root) execs gufo-serve.sh out of
# /srv/<variant dir>, so anyone who can write that directory owns the host.
# The wrappers render from templates in this repo, are mode 0755, and contain
# no secrets; secrets stay in the mode-600 .env and are referenced, never
# substituted into a generated file.
#
# The steps shared with the old scripts (pre-flight, the hardware and tuning
# gates, the download gate, rendering, the catalog round-trip, the smoke test,
# the --check vocabulary) live in lib/strix-halo-helper.sh. The per-variant
# constants live in lib/gufo-variants.sh. This file keeps the sequencing and
# the gates that are nobody else's.
#
# Usage:
#   ./setup-gufo-strix-halo-qwen.sh --variant qwen38-27b            # converge one
#   ./setup-gufo-strix-halo-qwen.sh --variant all                  # converge each, cheapest first
#   ./setup-gufo-strix-halo-qwen.sh --variant qwen4-35b-a3b --check
#   ./setup-gufo-strix-halo-qwen.sh --variant qwen4-35b-a3b --skip-smoke
#   ./setup-gufo-strix-halo-qwen.sh --variant all --render-only    # what would be written
#   ./setup-gufo-strix-halo-qwen.sh --help                         # every flag, per variant
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATE_DIR="${SCRIPT_DIR}/../templates/gufo-strix-halo-qwen"
REPO_ROOT="${SCRIPT_DIR}/.."

# shellcheck source=../lib/helpers.sh
source "${SCRIPT_DIR}/../lib/helpers.sh"
# The RAM floor (STRIX_MIN_RAM_GIB, default 120 GiB of reported MemTotal) is
# published by lib/strix-halo-helper.sh and deliberately not re-specified here:
# this script used to assign 120 before sourcing a library that published 125,
# so the value a bare `source` saw and the value a run used were different
# numbers for the same gate. Set the variable in the environment to move it.
# shellcheck source=../lib/strix-halo-helper.sh
source "${SCRIPT_DIR}/../lib/strix-halo-helper.sh"
# shellcheck source=../lib/gufo-variants.sh
source "${SCRIPT_DIR}/../lib/gufo-variants.sh"

# ── Pinned engine ─────────────────────────────────────────────────────────────
GUFO_IMAGE_REPO="$(kw_pin gufo package)"
# The tag is what makes the reference readable, the digest is what makes it
# reproducible; both default to the gufo entry in versions.yml (shared by every
# gufo script; Renovate moves tag and digest together). Verified against the
# ghcr HTTP API — see the versions.yml comment. The tags carry no "v" prefix,
# and that is the single most common way a copied pin fails a cold install.
#
# Review a bump deliberately — tag AND digest move together — and re-read the
# serve flags from the new tag's source, because a flag rename shows up as a
# container that exits at once rather than as a slow load.
GUFO_IMAGE_TAG="${GUFO_IMAGE_TAG:-$(kw_version gufo)}"
# Leave empty to pin by tag only. Set it to a registry digest (sha256:…) to
# make the reference immutable; docker then ignores the tag, and the recorded
# image id still tells --check what actually ran.
GUFO_IMAGE_DIGEST="${GUFO_IMAGE_DIGEST:-$(kw_pin gufo digest)}"
# The tag reference is what a human pulls; the digest reference is what we
# install. Both are checked before the disk gate charges for the image, because
# `docker pull repo:0.40.0` does not make `repo@sha256:…` inspectable, and
# charging 25 GB for an image that is already on the box is how a gate refuses
# an install that would fit.
GUFO_IMAGE_TAGREF="${GUFO_IMAGE_REPO}:${GUFO_IMAGE_TAG}"
GUFO_IMAGE="${GUFO_IMAGE:-${GUFO_IMAGE_REPO}:${GUFO_IMAGE_TAG}}"
if [[ -n "$GUFO_IMAGE_DIGEST" && "$GUFO_IMAGE" == "$GUFO_IMAGE_TAGREF" ]]; then
  GUFO_IMAGE="${GUFO_IMAGE_REPO}@${GUFO_IMAGE_DIGEST}"
fi

# ── Layout shared by every variant ───────────────────────────────────────────
HF_CACHE_DIR="${HF_CACHE_DIR:-${HOME:-/root}/.cache/huggingface}"
LLAMA_SWAP_PORT="${LLAMA_SWAP_PORT:-9292}"
LLAMA_SWAP_DIR="${LLAMA_SWAP_DIR:-/srv/llama-swap}"
CONTAINER_RUNTIME="${CONTAINER_RUNTIME:-docker}"
# The binary the wrappers pass as --entrypoint. The pinned runtime ships
# without an entrypoint (CMD is /bin/bash), so naming it is the wrapper's
# job; empty defers to the image's own entrypoint (only for images that
# have one).
GUFO_ENTRYPOINT="${GUFO_ENTRYPOINT:-gufo}"
CONTAINER_EXTRA_ARGS="${CONTAINER_EXTRA_ARGS:-}"
GUFO_MAX_TOKENS="${GUFO_MAX_TOKENS:-32768}"
HSA_OVERRIDE_GFX_VERSION="${HSA_OVERRIDE_GFX_VERSION:-11.5.1}"
HSA_ENABLE_SDMA="${HSA_ENABLE_SDMA:-0}"
# A box that is about to run two engines at once wants the aperture knobs it
# can see, not the ones the engine guesses. This script prints what it found.
GPU_RESERVE_GIB="${GPU_RESERVE_GIB:-120}"

# Disk headroom. The runtime image measures ~3.8 GB installed, but that number
# is only knowable for an image that is already here, so GUFO_IMAGE_GB stays as
# the documented fallback the gate uses when it cannot measure. The 25 GB it
# used to default to is not the installed size of anything, which is why the
# gate now measures first.
GUFO_IMAGE_GB="${GUFO_IMAGE_GB:-25}"

# 1 = a non-Strix machine is a hard error (default). warn = print and carry on,
# for a developer who is testing the script on other hardware.
STRIX_HW_CHECK="${STRIX_HW_CHECK:-error}"
# The tuning script's GPU reserve must be ACTIVE, not merely written. Set to 1
# to install anyway on a box you know you are about to reboot.
STRIX_ALLOW_UNTUNED="${STRIX_ALLOW_UNTUNED:-0}"
# Skip the container that reads the engine's version string out of the image.
STRIX_ENGINE_VERSION_PROBE="${STRIX_ENGINE_VERSION_PROBE:-1}"

FORCE="${FORCE:-0}"
SKIP_SMOKE="${SKIP_SMOKE:-0}"
CHECK_ONLY=0
RENDER_ONLY=0
# Set by the aperture block during --check: 1 while nothing says "this will not
# fit", 0 as soon as one variant's sessions x context overruns the ceiling this
# box reports. It is the only reason --check exits non-zero, and it never
# refuses an install — a ceiling that comes from a half-tuned box is a fact
# about the box's tuning, not a fact about the configuration.
GUFO_FITS_OK=1

# Flags whose meaning is per-variant, so giving them together with more than
# one variant is a contradiction rather than a preference.
#
# "Set" means *this run was told* — by flag OR by environment. It has to mean
# that, because the guards below are what stop `--variant all` from binding
# three stacks to one port, and a guard armed only by the command line is armed
# by half the ways an operator expresses an intent.
PORT_SET=0
HT_SET=0
DIR_SET=0
STATE_SET=0
PORT_OVERRIDE="${GUFO_PORT:-}"
HT_OVERRIDE="${GUFO_HEALTH_TIMEOUT:-}"
# PROJECT_DIR is the environment name --dir has always had in this line of
# scripts (`PROJECT_DIR="${PROJECT_DIR:-/srv/gufo-qwen38-27b}"`, with --dir
# overriding it), so it is read here rather than advertised and dropped: an
# operator who set it got a layout they could see move, and reading the docs
# without reading the code should not be the only way to find out it does not.
DIR_OVERRIDE="${PROJECT_DIR:-}"
# --dir and PROJECT_DIR are the same lever, but not the same *moment*: the flag
# arrives after STATE_DIR has been resolved (which is what both legacy scripts
# did), while PROJECT_DIR is in the environment at load and therefore owns the
# whole layout, .state included. That difference is kept on purpose, so a --dir
# change cannot orphan the prepared marker and PROJECT_DIR still moves it.
DIR_FROM_FLAG=0
# The state directory follows the same rule as the others: the environment is
# the operator talking, not a stale default. It stays a one-stack lever — with
# several stacks it belongs under each of them, and saying so beats quietly
# writing one shared .state for three variants.
STATE_OVERRIDE="${STATE_DIR:-}"
# Whatever was in the environment counts as "the operator said so": the old
# scripts did exactly this, resolving STATE_DIR from the environment or the
# variant's /srv dir and never from --dir.
STATE_DIR_FROM_ENV="${STATE_DIR:-}"
# Only the port is a collision: healthCheckTimeout is a single global field in
# llama-swap, so giving it one number for several stacks is a choice, not a
# conflict. It therefore reads as a preference and does not arm the guard that
# --health-timeout-on-the-command-line does.
if [[ -n "${PORT_OVERRIDE}" ]]; then PORT_SET=1; fi
if [[ -n "${DIR_OVERRIDE}" ]]; then DIR_SET=1; fi
if [[ -n "${STATE_OVERRIDE}" ]]; then STATE_SET=1; fi

GUFO_VARIANT="${GUFO_VARIANT:-}"
VARIANT_ALL=0

usage() {
  cat <<EOF
setup-gufo-strix-halo-qwen.sh — Gufo-served models on AMD Strix Halo, by variant

Installs the pinned Gufo runtime as a llama-swap-managed model and downloads
the checkpoint for one variant (or for all of them, one at a time).

VARIANTS (the table in lib/gufo-variants.sh is the source of truth)
$(for v in $(gufo_variant_list); do _variant_help_block "$v"; printf '\n'; done)

USAGE
  $0 --variant <name> [OPTIONS]
  $0 --all [OPTIONS]              same as --variant all

OPTIONS
  --variant <name>     Which row of the table to converge: a variant name, or
                       all. Required, because "which model" is the one question
                       this script cannot guess.
  --all                Shorthand for --variant all. Converges every variant
                       SEQUENTIALLY, cheapest checkpoint first: three tens-to-
                       hundreds-of-GB downloads and three image pulls at once
                       is how you end up with a partially filled cache and no
                       idea which download was the one that failed.
  --port <n>           Port Gufo binds on the host network (default: the
                       variant's own). Applies to one variant only: three stacks
                       on one port is a collision, so --port and GUFO_PORT are
                       both refused together with --variant all.
  --health-timeout <s> Seconds a first load may take (default: the variant's
                       own). Raises llama-swap's GLOBAL healthCheckTimeout to
                       at least this, and bounds the smoke-test wait.
  --dir <path>         Service dir (default: the variant's /srv/<name>). With
                       more than one variant it means a ROOT instead: each stack
                       goes to <dir>/<variant> with its own .state under it,
                       which is also the only way to run --variant all against
                       a scratch directory rather than /srv.
  --hf-cache <path>    Host HuggingFace cache (default: ${HF_CACHE_DIR})
  --state-dir <path>   Marker/logs dir. Default is <variant /srv dir>/.state,
                       NOT <dir>/.state — that is how both legacy scripts
                       behaved (STATE_DIR was resolved before --dir was
                       parsed), and keeping it means a --dir change does not
                       orphan the prepared marker, the engine-version record
                       and the revision records under the old path. It names
                       one directory, so with more than one variant it is
                       refused (each stack's .state sits under its own dir).
  --cache-ram-bytes <n|off>
                       Retained RAM-cache budget in bytes, or 'off' for none.
                       Default: unset when this is the only Gufo stack here, so
                       the engine applies its own rule; this variant's slice
                       from the table when another stack is installed, because
                       that rule is per-process and nothing reconciles it across
                       stacks. --check prints the sum.
  --quant <label>      Which shard to serve (default: the variant's). The file
                       list and the serve path both come from this, so the two
                       cannot disagree. Variants that declare which quants the
                       engine can load are gated here, before the download.
  --force              Stop the running model first and force the catalog
                       re-merge even if the rendered entry is unchanged
  --skip-smoke         Do not load the model after installing. llama-swap is
                       still health-checked and its /v1/models is still read —
                       what you lose is the one chat completion that proves the
                       engine actually answers.
  --check              Show installation status and exit. Writes nothing.
  --render-only        Render .env, both wrappers and a preview of the catalog
                       entry into --dir, then exit. No pulls, no downloads, no
                       llama-swap, no catalog write: this answers "what would
                       this run write here?" for a directory you chose.
  --help               Show this help

ENVIRONMENT
  Every flag above has an env equivalent, and the per-variant ones follow the
  variant:

    GUFO_VARIANT, GUFO_PORT, GUFO_HEALTH_TIMEOUT, GUFO_MIN_FREE_GB,
    PROJECT_DIR, HF_CACHE_DIR, STATE_DIR, LLAMA_SWAP_PORT, LLAMA_SWAP_DIR,
    GUFO_IMAGE, GUFO_IMAGE_TAG, GUFO_IMAGE_DIGEST, GUFO_MODEL_REPO,
    GUFO_MODEL_REVISION, GUFO_QUANT, GUFO_DRAFT_REPO, CONTAINER_RUNTIME,
    CONTAINER_EXTRA_ARGS, GUFO_ENTRYPOINT, GUFO_EXTRA_ARGS, GUFO_SPEC_ARGS,
    GUFO_CONTEXT_WINDOW, GUFO_MAX_TOKENS, GUFO_SESSIONS, GUFO_SHM_SIZE,
    GUFO_CACHE_DISK_STAGING_BYTES, GUFO_CACHE_RAM_BYTES, GUFO_IMAGE_GB,
    GUFO_ALIASES_OVERRIDE,
    STRIX_SIBLING_DIR (adds a stack directory to the coexistence check),
    STRIX_SIBLING_ENV (its .env, the legacy spelling of the same question),
    GPU_RESERVE_GIB (read here, written by setup-strix-halo-tuning.sh),
    STRIX_MIN_RAM_GIB (the RAM floor, 120 GiB by default),
    STRIX_ALLOW_UNTUNED, STRIX_HW_CHECK, STRIX_ENGINE_VERSION_PROBE,
    STRIX_SIBLING_DIR, STRIX_SIBLING_ENV, SKIP_SMOKE, FORCE

  PROJECT_DIR is the environment name --dir has had in this line of scripts
  since before the variants existed, so it is honoured, not advertised: it is
  the value --dir overrides, and because it is in the environment when STATE_DIR
  is resolved it moves .state along with the stack (which --dir deliberately
  does not, so a --dir change cannot orphan the prepared marker). With several
  variants it is the same root --dir is. STRIX_SIBLING_DIR / STRIX_SIBLING_ENV
  add one stack to the "what is installed here" list beyond the variant table (a
  directory, and the .env inside it, which is exactly what the two legacy
  scripts read) and are de-duplicated against the table, so the same stack is
  never counted twice.

  The legacy per-stack names (GUFO_FLASH_PORT, GUFO_27B_PORT,
  STRIX_FLASH_MIN_FREE_GB, STRIX_27B_MIN_FREE_GB) still work — but through the
  shims setup-gufo-strix-halo-qwen38-flash.sh / -27b.sh, which translate them.
  They are also what the older machine-config.yml entries set, which is the
  reason the shims stay.

  REMOVED: GUFO_GPU_MEMORY_UTILIZATION. It drove --gpu-memory-utilization, a
  flag Gufo has never had; the engine answers 'unexpected argument' and exits
  2, so the lever was a way to break a load, not to tune it. A line you added
  to a .env survives a re-run and is simply not read any more.

REQUIREMENTS
  An AMD Strix Halo (Ryzen AI MAX+ 395, Radeon 8060S, gfx1151) with
  kernel >= 6.18.9 and >= 120 GiB of RAM, setup-docker.sh, setup-llama-swap.sh,
  and setup-strix-halo-tuning.sh already run with its GPU reserve ACTIVE — this
  script checks that and stops within seconds if it is not, rather than loading
  a model that will fail partway. For a cold install, see the FREE DISK line
  for the variant you are about to download, and the 'hf' CLI
  (pip install -U "huggingface_hub[cli]").

FREE DISK
  The disk check runs only for what is still missing: weights are probed by
  file presence (gufo-prepare.sh --list-files), the image by docker inspect —
  of BOTH the digest and the tag reference, because pulling one does not make
  the other inspectable. Both present → no free-space check at all, and the run
  converges on a nearly-full filesystem. Weights missing and space short is a
  hard error naming the pieces and the remediation (hf cache rm / HF_CACHE_DIR=),
  never a partial download. A checkpoint whose second shard is byte-identical
  across the quant ladder is charged as what is missing, not as the whole
  ladder: if any other quant of that repo is cached, the gate says so.

RUNTIME MODEL
  There is no docker-compose stack for these models. llama-swap starts the
  container on demand (serve.cmd blocks for its lifetime) and stops it via
  cmdStop. Consume the API through llama-swap:
    http://localhost:${LLAMA_SWAP_PORT}/v1  (model: <variant's model id>)
  Serve levers (sessions, context, the RAM-cache budget, speculation flags,
  extra docker args) live in <variant dir>/.env — a re-run re-renders the keys
  it owns and keeps every line you added. Gufo's own flags:
    docker run --rm --entrypoint gufo ${GUFO_IMAGE} serve llm --help
  checkEndpoint is /v1/models, not /health: Gufo opens its port before the
  weights are resident, so "the port answers" is not readiness.

  To see the command line without starting anything:
    GUFO_DRY_RUN=1 bash <variant dir>/gufo-serve.sh

COEXISTENCE
  Every variant binds a fixed host-network port and shares one GPU aperture,
  and Gufo's RAM-cache default (half of free RAM, at most 32 GiB, per process)
  is not coordinated across stacks. When more than one Gufo stack is installed
  this task therefore writes an explicit --cache-ram-bytes per stack and prints
  the sums next to the aperture on --check; a single stack keeps the engine's
  own default. The weights are the constraint: see --help's table and the
  budget block in --check for the numbers, and load one model at a time.

RE-RUN POLICY (converge by default)
  Re-running re-renders .env and both wrappers, short-circuits prepare when the
  weights are cached, replaces the catalog entry only if the rendered entry
  changed, raises healthCheckTimeout once, and restarts llama-swap only when
  its config changed. The one non-convergeable case is documented and exits 0:
  the GPU reserve written but not active (needs a reboot).
  Changing --port/--dir/--hf-cache here does NOT rewrite the existing
  llama-swap entry (add-only sync), even though models.yml is updated. Fix:
  delete that model's section from ${LLAMA_SWAP_DIR}/config/config.yaml and
  re-run.

TRUST BOUNDARY
  llama-swap runs as root and execs <variant dir>/gufo-serve.sh, so write
  access to that directory is root access. The wrappers are rendered from this
  repo, are mode 0755, and carry no secrets.
EOF
  exit 0
}

# One "variant" block, printed in the help's table without repeating the row's
# prose twice.
_variant_help_block() {
  local v="$1" min_free
  # The free-disk number is the value this run will actually charge, not the
  # table's: GUFO_MIN_FREE_GB (and, through the shims, STRIX_*_MIN_FREE_GB)
  # changes what the gate asks for, so quoting the row instead would print a
  # different number from the one the same run prints a minute later.
  min_free="${GUFO_MIN_FREE_GB:-$(gufo_variant_get "$v" min_free_gb)}"
  printf '  %-16s %s\n' "$v" "$(gufo_variant_get "$v" title)"
  printf '  %-16s dir %s   port %s   container %s\n' "" \
    "$(gufo_variant_get "$v" dir)" "$(gufo_variant_get "$v" port)" "$(gufo_variant_get "$v" container)"
  printf '  %-16s repo %s   quant %s   weights ~%s GB   cold install ~%s GB free\n' "" \
    "$(gufo_variant_get "$v" repo)" "$(gufo_variant_get "$v" quant_default)" \
    "$(gufo_variant_get "$v" weights_gb)" "$min_free"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
  --variant)
    [[ $# -gt 1 ]] || error "--variant requires an argument"
    GUFO_VARIANT="$2"
    if [[ "$2" == "all" ]]; then VARIANT_ALL=1; fi
    shift
    ;;
  --all)
    GUFO_VARIANT="all"
    VARIANT_ALL=1
    ;;
  --port)
    [[ $# -gt 1 ]] || error "--port requires an argument"
    PORT_OVERRIDE="$2"
    PORT_SET=1
    shift
    ;;
  --health-timeout)
    [[ $# -gt 1 ]] || error "--health-timeout requires an argument"
    HT_OVERRIDE="$2"
    HT_SET=1
    shift
    ;;
  --dir)
    [[ $# -gt 1 ]] || error "--dir requires an argument"
    DIR_OVERRIDE="$2"
    DIR_SET=1
    DIR_FROM_FLAG=1
    shift
    ;;
  --hf-cache)
    [[ $# -gt 1 ]] || error "--hf-cache requires an argument"
    HF_CACHE_DIR="$2"
    shift
    ;;
  --state-dir)
    [[ $# -gt 1 ]] || error "--state-dir requires an argument"
    STATE_OVERRIDE="$2"
    STATE_SET=1
    shift
    ;;
  --cache-ram-bytes)
    [[ $# -gt 1 ]] || error "--cache-ram-bytes requires an argument"
    GUFO_CACHE_RAM_BYTES="$2"
    shift
    ;;
  --quant)
    [[ $# -gt 1 ]] || error "--quant requires an argument"
    GUFO_QUANT="$2"
    shift
    ;;
  --force) FORCE=1 ;;
  --skip-smoke) SKIP_SMOKE=1 ;;
  --check) CHECK_ONLY=1 ;;
  --render-only) RENDER_ONLY=1 ;;
  -h | --help) usage ;;
  *)
    error "Unknown option: $1  (use --help for the variant list)"
    ;;
  esac
  shift
done

# ── Which variants, in what order ────────────────────────────────────────────
if [[ "$GUFO_VARIANT" == "all" ]]; then
  VARIANT_ALL=1
fi
if [[ -z "$GUFO_VARIANT" ]]; then
  die "no --variant given. Expected one of: $(gufo_variant_list)  (or all / --all). Run $0 --help for the whole table."
fi

# The install order is the table's, and it is not the listing order: --variant
# all has to pay for the cheap checkpoint first, so a run that runs out of disk
# stops before the 111 GB download instead of halfway through it.
GUFO_TARGETS=()
if [[ "$VARIANT_ALL" == "1" ]]; then
  # Appending `$(printf '%s %s\n' …)` to a string loses the separator on every
  # iteration, because command substitution strips the newline it just printed.
  # The sort then sees one line holding three names and builds a target literally
  # called "qwen38-27b3". Nothing here needs to be accumulated, so pipe the pairs
  # straight in and let sort do the one job.
  while read -r _order v; do
    if [[ -n "$v" ]]; then GUFO_TARGETS+=("$v"); fi
  done < <(
    for v in $(gufo_variant_list); do
      printf '%s\t%s\n' "$(gufo_variant_get "$v" install_order)" "$v"
    done | sort -n
  )
  if [[ ${#GUFO_TARGETS[@]} -gt 1 && $PORT_SET -eq 1 ]]; then
    die "--port / GUFO_PORT with more than one variant is a contradiction: three stacks on one port is a collision, not a preference. Give it one variant, or give each variant its own run."
  fi
  if [[ ${#GUFO_TARGETS[@]} -gt 1 && $HT_SET -eq 1 ]]; then
    die "--health-timeout with more than one variant is a contradiction: it raises one GLOBAL llama-swap field, so name one variant, or set GUFO_HEALTH_TIMEOUT in the environment and let the whole run share it."
  fi
  if [[ ${#GUFO_TARGETS[@]} -gt 1 && $STATE_SET -eq 1 ]]; then
    die "--state-dir / STATE_DIR with more than one variant is a contradiction: it is one directory for every stack. Drop it and .state lands next to each stack."
  fi
else
  gufo_variant_is_known "$GUFO_VARIANT" || die "unknown --variant '$GUFO_VARIANT'"
  GUFO_TARGETS=("$GUFO_VARIANT")
fi


# ── The per-variant constants, with the operator's overrides winning ─────────
# Everything the legacy scripts hard-coded is a getter here, in the same shape:
# `override wins, else the table`. Nothing is derived from anything else.
#
# ── Why the snapshot below exists ────────────────────────────────────────────
# The shape that leaks is `GUFO_QUANT="${GUFO_QUANT:-<table>}"` inside a
# function a loop calls three times: row 1's answer is sitting in the variable
# by the time row 2 arrives, and row 2 reads it back as though the operator had
# asked for it. `--variant all` rendering row 1's repo into every stack is
# exactly that. Telling the next author to "remember to reset the globals" does
# not fix the lever added next week, so the fix is structural instead: snapshot
# what the run *started* with, and restore every scoped name from that snapshot
# at the top of each iteration. `${X:-table}` can then only ever see the
# operator or the table — an iteration's answer is never written back, so it is
# not reachable.

# Every name gufo_variant_vars owns. A name is scoped if the iteration gives it
# an answer, including the ones derived from an answer (MODEL_CACHE_DIR is not
# an operator lever, but last iteration's is wrong all the same).
GUFO_SCOPED_VARS=(
  GUFO_VARIANT_NAME GUFO_TITLE GUFO_MODEL_NAME GUFO_CONTAINER GUFO_PORT
  GUFO_HEALTH_TIMEOUT PROJECT_DIR STATE_DIR GUFO_MODEL_REPO GUFO_QUANT
  GUFO_MODEL_CACHE_NAME MODEL_CACHE_DIR GUFO_MODEL_REVISION GUFO_SHARD_PATTERN
  GUFO_MMPROJ_PATTERN GUFO_MMPROJ_MODE GUFO_DRAFT_REPO GUFO_DRAFT_PATTERN
  GUFO_OPTIONAL_FILES_ENTRY GUFO_SPEC_ARGS GUFO_CONTEXT_WINDOW GUFO_SESSIONS
  GUFO_SHM_SIZE GUFO_CACHE_DISK_STAGING_BYTES GUFO_CACHE_RAM_BYTES
  GUFO_VARIANT_GATE_GB GUFO_VARIANT_SHARED_GB GUFO_VARIANT_MMPROJ_GB
  GUFO_VARIANT_MIN_FREE GUFO_VARIANT_NOTES GUFO_INPUT GUFO_REASONING
  GUFO_ALIASES
)
declare -gA GUFO_RUN_SNAPSHOT=()

# Take the snapshot once, from the parsed-and-defaulted values, before the first
# variant resolves anything.
gufo_snapshot_run_values() {
  local key
  GUFO_RUN_SNAPSHOT=()
  for key in "${GUFO_SCOPED_VARS[@]}"; do
    if [[ -v "$key" ]]; then GUFO_RUN_SNAPSHOT["$key"]="${!key}"; fi
  done
}

# Back to "the state this run arrived with". An unset name is unset again, so
# the `:-` fallbacks see the table and not a leftover.
gufo_restore_run_values() {
  local key
  for key in "${GUFO_SCOPED_VARS[@]}"; do
    if [[ -v GUFO_RUN_SNAPSHOT["$key"] ]]; then
      printf -v "$key" '%s' "${GUFO_RUN_SNAPSHOT[$key]}"
    else
      unset "$key"
    fi
  done
}

# Called here, once, because bash runs a function definition when it reaches it
# and a call before line 512 would have been "command not found". Everything
# that decides what a variant *is* runs after this line.
gufo_snapshot_run_values

gufo_variant_vars() {
  local v="$1"
  # First statement on purpose: every line below is a `x="${x:-table}"` shape,
  # and this is what makes that shape mean one variant.
  gufo_restore_run_values
  GUFO_VARIANT_NAME="$v"
  GUFO_TITLE="$(gufo_variant_get "$v" title)"
  GUFO_MODEL_NAME="$(gufo_variant_get "$v" model_name)"
  GUFO_CONTAINER="$(gufo_variant_get "$v" container)"
  GUFO_PORT="${PORT_OVERRIDE:-$(gufo_variant_get "$v" port)}"
  GUFO_HEALTH_TIMEOUT="${HT_OVERRIDE:-$(gufo_variant_get "$v" health_timeout)}"
  # `--dir` means "this stack goes here", which is a one-stack answer. With
  # several variants it can only mean a ROOT, because three stacks cannot share
  # one directory: each lands in <dir>/<variant> and carries its own .state
  # along. That is the same reading render-only has always had, and it is what
  # makes `--variant all` runnable somewhere that is not /srv.
  if [[ -n "${DIR_OVERRIDE:-}" && ${#GUFO_TARGETS[@]} -gt 1 ]]; then
    PROJECT_DIR="${DIR_OVERRIDE}/${v}"
    STATE_DIR="${PROJECT_DIR}/.state"
  else
    PROJECT_DIR="${DIR_OVERRIDE:-$(gufo_variant_get "$v" dir)}"
    # Legacy semantics, kept on purpose. The old scripts resolved STATE_DIR
    # before parsing --dir, so a --dir change moved the rendered files and left
    # .state — the prepared marker, the engine-version record, the revision
    # records — under the variant's own /srv path. Relocating those would
    # silently re-download on the first run after a move, which is the kind of
    # nothing-has-changed surprise this unification removes, not adds.
    # PROJECT_DIR is different: it was in the environment when STATE_DIR was
    # resolved, so it owned both, and honouring it means honouring both.
    if [[ "$DIR_FROM_FLAG" == "1" ]]; then
      STATE_DIR="${STATE_OVERRIDE:-${STATE_DIR_FROM_ENV:-$(gufo_variant_get "$v" dir)/.state}}"
    else
      STATE_DIR="${STATE_OVERRIDE:-${PROJECT_DIR}/.state}"
    fi
  fi
  GUFO_MODEL_REPO="${GUFO_MODEL_REPO:-$(gufo_variant_get "$v" repo)}"
  GUFO_QUANT="${GUFO_QUANT:-$(gufo_variant_get "$v" quant_default)}"
  GUFO_MODEL_CACHE_NAME="${GUFO_MODEL_REPO//\//--}"
  MODEL_CACHE_DIR="${HF_CACHE_DIR}/hub/models--${GUFO_MODEL_CACHE_NAME}"
  GUFO_MODEL_REVISION="${GUFO_MODEL_REVISION:-}"

  # Two table values are per-run rather than per-variant, so they carry a
  # placeholder and the task expands it. Expanding here (and only here) keeps
  # the getters pure and keeps the serve/gate/prepare view of the pattern
  # identical, which is the property the whole design rests on.
  GUFO_SHARD_PATTERN="$(_gufo_expand "$(gufo_variant_get "$v" shard_pattern)")"
  GUFO_MMPROJ_PATTERN="$(gufo_variant_get "$v" mmproj_pattern)"
  GUFO_MMPROJ_MODE="$(gufo_variant_get "$v" mmproj_mode)"
  GUFO_DRAFT_REPO="${GUFO_DRAFT_REPO:-$(_gufo_expand "$(gufo_variant_get "$v" draft_repo)")}"
  GUFO_DRAFT_PATTERN="$(gufo_variant_get "$v" draft_pattern)"
  # The one place a rendered wrapper would otherwise have a literal string in a
  # test. The task owns the shape, the template just interpolates it, so the
  # generated file reads as bash and not as a conditional the shellcheck pass
  # has to be told about.
  if [[ -n "${GUFO_DRAFT_PATTERN}" ]]; then
    GUFO_OPTIONAL_FILES_ENTRY="\$'${GUFO_DRAFT_REPO}"$'\t'"${GUFO_DRAFT_PATTERN}"$'\t'"0'"
  else
    GUFO_OPTIONAL_FILES_ENTRY=""
  fi
  if [[ ! -v GUFO_SPEC_ARGS ]]; then
    GUFO_SPEC_ARGS="$(gufo_variant_get "$v" spec_args)"
  fi
  # Sessions and context, resolved as env > this stack's .env > the variant row.
  #
  # The middle layer is the point, and it is the reason this is not written as
  # `${X:-table}`. `/srv/<service>/.env` is where a stack setting lands: the
  # serve wrapper already sources it, it already honours `GUFO_CONTEXT_LENGTH`
  # and passes `GUFO_SESSIONS` through, and `machine-config.yml`'s
  # `scripts.<name>.env:` mapping is only how a value *arrives* at the task.
  # Before this, the task read environment-then-table and rendered both keys
  # back down, so an edit made in the file the wrapper actually reads was
  # overwritten on the next run and `--check` and `models.yml` described a
  # configuration the stack was not serving.
  #
  # Convergence direction, because it is the part someone will trip over: the
  # value is *written* back into `.env`, but what is written is what was read,
  # so a hand-edit in the stack's own file is the override that survives a
  # re-run, and the variant row is a first-install default rather than the
  # answer of record for a stack that already exists.
  #
  # The two names are not one name, and that is not an accident to fix here.
  # `GUFO_CONTEXT_WINDOW` is the task's environment lever (tasks/*.sh) and
  # `GUFO_CONTEXT_LENGTH` is the serve wrapper's file lever
  # (templates/gufo-strix-halo-qwen/gufo-serve.sh). Unifying them renames a
  # documented variable, which is a release-note change, not a unification.
  if [[ -z "${GUFO_CONTEXT_WINDOW:-}" ]]; then
    GUFO_CONTEXT_WINDOW="$(strix_env_value "${PROJECT_DIR}/.env" GUFO_CONTEXT_LENGTH 2>/dev/null || true)"
  fi
  GUFO_CONTEXT_WINDOW="${GUFO_CONTEXT_WINDOW:-$(gufo_variant_get "$v" context)}"
  if [[ -z "${GUFO_SESSIONS:-}" ]]; then
    GUFO_SESSIONS="$(strix_env_value "${PROJECT_DIR}/.env" GUFO_SESSIONS 2>/dev/null || true)"
  fi
  GUFO_SESSIONS="${GUFO_SESSIONS:-$(gufo_variant_get "$v" sessions)}"
  GUFO_SHM_SIZE="${GUFO_SHM_SIZE:-$(gufo_variant_get "$v" shm_size)}"
  # Off by default for every variant, exactly as both legacy scripts had it:
  # caching long prompts to disk costs RAM this machine wants for weights.
  GUFO_CACHE_DISK_STAGING_BYTES="${GUFO_CACHE_DISK_STAGING_BYTES:-0}"
  if [[ ! -v GUFO_CACHE_RAM_BYTES ]]; then
    GUFO_CACHE_RAM_BYTES=""
  fi
  GUFO_VARIANT_GATE_GB="$(gufo_variant_get "$v" gate_weights_gb)"
  GUFO_VARIANT_SHARED_GB="$(gufo_variant_get "$v" gate_shared_gb)"
  GUFO_VARIANT_MMPROJ_GB="$(gufo_variant_get "$v" gate_mmproj_gb)"
  GUFO_VARIANT_MIN_FREE="$(gufo_variant_get "$v" min_free_gb)"
  # The old STRIX_FLASH_MIN_FREE_GB / STRIX_27B_MIN_FREE_GB knobs are now this
  # one name, and when it is set it wins: it is a *total* for a cold install,
  # so the weight piece is what is left of it after the engine image, exactly
  # the arithmetic those scripts printed. Subtract the declared image size
  # rather than a measurement, because that is what the number was calibrated
  # against; a measured 3.8 GB would silently make an operator's own budget
  # mean something else.
  if [[ -n "${GUFO_MIN_FREE_GB:-}" ]]; then
    GUFO_VARIANT_MIN_FREE="$GUFO_MIN_FREE_GB"
  fi
  GUFO_VARIANT_NOTES="$(gufo_variant_get "$v" notes)"
  GUFO_INPUT="$(gufo_variant_get "$v" input)"
  GUFO_REASONING="$(gufo_variant_get "$v" reasoning)"
  GUFO_ALIASES="${GUFO_ALIASES_OVERRIDE:-$(gufo_variant_get "$v" aliases)}"

  # The sibling question stops being "the other one": with three variants the
  # honest answer is every Gufo stack on this box except this one. The two
  # legacy knobs still add a directory to that list — STRIX_SIBLING_DIR for
  # some stack outside the table, STRIX_SIBLING_ENV for the exact .env both old
  # scripts read — and neither may duplicate what the table already found, so
  # both go through one add-if-new.
  GUFO_SIBLING_ENVS=()
  local sv sd
  for sv in $(gufo_variant_list); do
    if [[ "$sv" == "$v" ]]; then continue; fi
    sd="$(gufo_variant_get "$sv" dir)"
    if [[ -f "${sd}/.env" ]]; then _gufo_sibling_add "${sd}/.env"; fi
  done
  if [[ -n "${STRIX_SIBLING_DIR:-}" && -f "${STRIX_SIBLING_DIR}/.env" ]]; then
    _gufo_sibling_add "${STRIX_SIBLING_DIR}/.env"
  fi
  if [[ -n "${STRIX_SIBLING_ENV:-}" && -f "${STRIX_SIBLING_ENV}" ]]; then
    _gufo_sibling_add "$STRIX_SIBLING_ENV"
  fi

  # Coexistence, the part that is invisible until the second stack breaks.
  # Gufo sizes its RAM cache per process (half of free RAM, at most 32 GiB,
  # always leaving 4 GiB) and nothing reconciles that across stacks, so with
  # one install the right value is *no value* and with several the right value
  # is this stack's slice from the table. An explicit setting — from the
  # environment or --cache-ram-bytes — always wins, because an operator who
  # pinned a number made a decision this arithmetic does not get to overrule.
  # --check prints the resulting sum for exactly that reason.
  if [[ -z "${GUFO_CACHE_RAM_BYTES:-}" ]]; then
    if [[ ${#GUFO_SIBLING_ENVS[@]} -gt 0 ]]; then
      GUFO_CACHE_RAM_BYTES="$(gufo_variant_get "$v" cache_ram_bytes)"
      info "another Gufo stack is installed here; writing this stack's RAM-cache"
      info "budget of $((GUFO_CACHE_RAM_BYTES / 1073741824)) GiB so the per-process"
      info "defaults cannot collide (GUFO_CACHE_RAM_BYTES or --cache-ram-bytes overrides)"
    else
      GUFO_CACHE_RAM_BYTES=""
    fi
  elif [[ "${GUFO_CACHE_RAM_BYTES}" != "off" ]] && ! [[ "${GUFO_CACHE_RAM_BYTES}" =~ ^[0-9]+$ ]]; then
    die "GUFO_CACHE_RAM_BYTES/--cache-ram-bytes must be a byte count or 'off' (got '${GUFO_CACHE_RAM_BYTES}')"
  fi
}

# Placeholder expansion for the two per-run table values. One function so the
# rule is written once: the table stores the placeholder, the task owns the
# value.
# Comma-separated list in, one YAML flow sequence out. Both halves of this are
# deliberate: the table keeps lists as plain text (a data file that reads as a
# table, not as YAML-in-shell), and the renderer is the only place that knows
# the destination is YAML. Interpolating `${VAR}` straight into `[ ]` would
# render fine but leaves a template that no parser accepts, so the list arrives
# already bracketed and the template line is inert either way.
_gufo_flow_list() {
  # The table stores both shapes a list appears in — whitespace for the aliases
  # ("A B", read as names) and a comma for the modalities ("text, image") — and
  # normalising is cheaper than remembering which column uses which. Commas
  # become separators, the words split on whitespace, and each word is quoted
  # so a name is a name.
  local raw="${1//,/ }" item out=""
  for item in $raw; do
    [[ -n "$item" ]] || continue
    out+="${out:+, }$(printf '"%s"' "$item")"
  done
  printf '[%s]' "$out"
}

_gufo_expand() {
  local s="${1:-}"
  s="${s//\$\{GUFO_QUANT\}/${GUFO_QUANT:-}}"
  s="${s//\$\{GUFO_MODEL_REPO\}/${GUFO_MODEL_REPO:-}}"
  printf '%s\n' "$s"
}

# One sibling list, one rule: same file only once. Without this the two legacy
# knobs that say "look at this stack too" each add a directory the variant table
# already adds, and --check prints the same stack twice (`flash, qwen4, flash`).
_gufo_sibling_add() {
  local candidate="${1:-}" existing
  [[ -n "$candidate" ]] || return 0
  for existing in "${GUFO_SIBLING_ENVS[@]}"; do
    if [[ "$existing" == "$candidate" ]]; then return 0; fi
  done
  GUFO_SIBLING_ENVS+=("$candidate")
  return 0
}

# ── Validation of the FINAL values, after parsing and after the table ────────
gufo_validate_variant() {
  strix_validate_serving_settings "$GUFO_PORT" "$LLAMA_SWAP_PORT" \
    || die "serving settings are not usable — see the error above"
  [[ "$GUFO_HEALTH_TIMEOUT" =~ ^[0-9]+$ ]] \
    || die "--health-timeout must be a number of seconds (got '${GUFO_HEALTH_TIMEOUT}')"

  # Context: 0 is "the model's native context", and on the wide-context models
  # that is a number --sessions then preallocates against. Never forward it.
  #
  # The sentence names the number this run actually uses. It used to quote
  # GUFO_VARIANT_CONTEXT_DEFAULT, which is a *render* variable exported several
  # hundred lines later, so the warning printed a guess and then rendered
  # something else — the table getter here is the only honest source at this
  # point in the code path.
  local variant_context
  variant_context="$(gufo_variant_get "$GUFO_VARIANT_NAME" context)"
  if [[ -z "$GUFO_CONTEXT_WINDOW" || "$GUFO_CONTEXT_WINDOW" == "0" ]]; then
    warn "GUFO_CONTEXT_WINDOW='${GUFO_CONTEXT_WINDOW}' would mean native context; using the ${GUFO_TITLE} variant's ${variant_context} tokens (lib/gufo-variants.sh)"
    GUFO_CONTEXT_WINDOW="$variant_context"
  fi
  [[ "$GUFO_CONTEXT_WINDOW" =~ ^[1-9][0-9]*$ ]] \
    || die "GUFO_CONTEXT_WINDOW must be a positive whole number of tokens (got '${GUFO_CONTEXT_WINDOW}')"
  if [[ -n "$GUFO_SESSIONS" && ! "$GUFO_SESSIONS" =~ ^[1-9][0-9]*$ ]]; then
    die "GUFO_SESSIONS must be a positive whole number (got '${GUFO_SESSIONS}')"
  fi

  # An alias equal to the model's own id is fatal: llama-swap fails that entry
  # with "model <id> alias must not equal its own model ID", and a rejected entry
  # is a config that does not load — the service comes up with every other model
  # missing too. It is answered here, before the download, because the log that
  # says it lives in a service that cannot start. Checked case-insensitively,
  # which is stricter than llama-swap's own comparison and deliberate: a client
  # that normalises model ids sends exactly the name this check is about.
  local alias own_id="${GUFO_MODEL_NAME,,}"
  for alias in ${GUFO_ALIASES//,/ }; do
    if [[ "${alias,,}" == "$own_id" ]]; then
      die "${GUFO_TITLE}: alias '${alias}' is the model id '${GUFO_MODEL_NAME}'.
llama-swap rejects that entry and its config then refuses to load, so nothing
would answer on :${LLAMA_SWAP_PORT}. Drop the alias — the id already resolves —
or name it something no other entry uses (lib/gufo-variants.sh, or
GUFO_ALIASES_OVERRIDE if you set it yourself)."
    fi
  done

  # The quant gate. A variant that declares what the engine's probe accepts gets
  # a stop here, in words, before tens of GB land: the failure this prevents
  # costs the whole download and then prints an error that never mentions the
  # quantisation. An empty list means "never probed", so the flag passes through
  # exactly as it always did.
  local supported
  supported="$(gufo_variant_get "$GUFO_VARIANT_NAME" quant_supported)"
  if [[ -n "$supported" ]]; then
    local q
    for q in $supported; do
      if [[ "$q" == "$GUFO_QUANT" ]]; then return 0; fi
    done
    # One err_msg, not several: err_msg returns 1, so a line of it followed by
    # another command is the end of the run rather than the middle of a message.
    err_msg "${GUFO_TITLE}: Gufo cannot load ${GUFO_QUANT} from this checkpoint.
The probe accepts these quantisations only: ${supported}
The IQ-family rungs store the expert tensors as an IQ type the probe rejects
(the load exits with \"No text provider found for model architecture\"), and
UD-Q5_K_* bundles its n-gram table as Q5_1, which the table reader will not open.
Pick a quantisation from the list above: nothing has been downloaded."
    die "change --quant to one of the accepted labels and re-run."
  fi
}

# ── What the free-space gate charges, per variant ────────────────────────────
# Legacy rule for the two stacks that do not declare the per-piece numbers:
# "anything missing → charge the whole weight budget this script always
# charged". A variant that declares the piece sizes gets the honest version:
# the shards pattern is worth its weight, the projector is worth 0.9 GB, and a
# shard that the cache already holds (byte-identical across the quant ladder)
# is worth nothing.
gufo_weight_cost_gb() {
  GUFO_WEIGHT_GB=0
  GUFO_WEIGHT_WHY=""
  local shards_missing=0 mmproj_missing=0
  local p
  for p in "${GUFO_REQUIRED_PATTERNS[@]}"; do
    if path_has_gguf_snapshot "$MODEL_CACHE_DIR" "$p"; then
      continue
    fi
    if [[ "$p" == "$GUFO_MMPROJ_PATTERN" ]]; then
      mmproj_missing=1
    else
      shards_missing=1
    fi
  done

  # An explicit budget is the operator's arithmetic, not ours: it is a total
  # for a cold install, so the weight piece is what is left of it after the
  # engine image. That is exactly how STRIX_FLASH_MIN_FREE_GB /
  # STRIX_27B_MIN_FREE_GB computed it, and it wins over the table.
  if [[ -n "${GUFO_MIN_FREE_GB:-}" ]] && ((shards_missing || mmproj_missing)); then
    GUFO_WEIGHT_GB="$(awk -v m="$GUFO_MIN_FREE_GB" -v i="$GUFO_IMAGE_GB" 'BEGIN {v=m-i; if (v<0) v=0; printf "%.1f", v}')"
    GUFO_WEIGHT_WHY="GUFO_MIN_FREE_GB=${GUFO_MIN_FREE_GB} minus the engine image (${GUFO_IMAGE_GB} GB)"
    return 0
  fi

  if [[ -z "${GUFO_VARIANT_SHARED_GB}${GUFO_VARIANT_MMPROJ_GB}" ]]; then
    # The legacy verdict, unchanged on purpose: these two stacks have always
    # been charged one number whenever any required piece was missing, and an
    # operator who has run either script before should not get a new one.
    if ((shards_missing || mmproj_missing)); then
      GUFO_WEIGHT_GB="$GUFO_VARIANT_GATE_GB"
      GUFO_WEIGHT_WHY="the weight budget this stack has always charged"
    else
      GUFO_WEIGHT_WHY="nothing missing"
    fi
    return 0
  fi

  if [[ $shards_missing -eq 1 ]]; then
    GUFO_WEIGHT_GB="$GUFO_VARIANT_GATE_GB"
    GUFO_WEIGHT_WHY="checkpoint pieces missing"
    if [[ -n "$GUFO_VARIANT_SHARED_GB" ]] && gufo_shared_shard_cached; then
      # No command substitution around the check: it prints what it found, and
      # a substitution would swallow the message.
      GUFO_WEIGHT_GB="$(awk -v c="$GUFO_WEIGHT_GB" -v s="$GUFO_VARIANT_SHARED_GB" 'BEGIN {printf "%.1f", c - s}')"
      GUFO_WEIGHT_WHY="checkpoint minus ${GUFO_VARIANT_SHARED_GB} GB of the shard this box already has"
    fi
  elif [[ $mmproj_missing -eq 1 ]]; then
    if [[ -n "${GUFO_VARIANT_MMPROJ_GB:-}" ]]; then
      GUFO_WEIGHT_GB="$GUFO_VARIANT_MMPROJ_GB"
      GUFO_WEIGHT_WHY="only the projector is missing"
    else
      # A piece that is missing and has no declared size must never be charged
      # 0 GB: 0 reads as "nothing missing", the free-space check gets skipped,
      # and the download that follows is the surprise. Charge the whole weight
      # budget, the way this gate already charges for anything it cannot price.
      GUFO_WEIGHT_GB="${GUFO_VARIANT_GATE_GB:-0}"
      GUFO_WEIGHT_WHY="only the projector is missing, and this variant declares no size for it — charging the whole weight budget rather than nothing"
    fi
  else
    GUFO_WEIGHT_WHY="nothing missing"
  fi
  return 0
}

# True when some OTHER quant of this repo already holds the shard that is
# byte-identical across the ladder — the reason "weights_gb" is not what is
# missing, and the fact an operator cannot see from `du`.
gufo_shared_shard_cached() {
  local dir
  while read -r dir; do
    [[ -n "$dir" ]] || continue
    if [[ "${dir##*/}" != "$GUFO_QUANT" ]]; then
      info "the table's shared shard is already cached under ${dir##*/} — not charging ${GUFO_VARIANT_SHARED_GB} GB for it"
      return 0
    fi
  done < <(find "${MODEL_CACHE_DIR}/snapshots" -mindepth 1 -maxdepth 3 -type f \
    -name '*-00002-of-00002.gguf' -printf '%h\n' 2>/dev/null)
  return 1
}

# ── The table's revision_hint, consumed ─────────────────────────────────────
# The key exists because a recipe was measured against one commit and the hub
# moves. It is recorded, not pinned — a hard --revision in the download line
# would make a routine re-run re-fetch tens of GB after any upstream push — so
# the only thing that makes it more than dead metadata is something reading it
# out. That is this function: it compares what is cached with what the row was
# validated against and says the difference once. Never fatal, because cached
# weights that work must keep working.
gufo_revision_hint_notice() {
  local v="$1" repo="$2" cache_dir="$3"
  local hint now=""
  hint="$(gufo_variant_get "$v" revision_hint)"
  [[ -n "$hint" ]] || return 0
  strix_hf_cache_revision "$cache_dir" >/dev/null 2>&1 || true
  now="${STRIX_HF_CACHE_REVISION:-}"
  if [[ -z "$now" ]]; then
    info "nothing cached for ${repo} yet — this recipe was validated against ${hint:0:12}"
  elif [[ "$now" == "$hint" ]]; then
    info "cached checkpoint is ${now:0:12}, the revision the ${v} recipe was measured against"
  else
    warn "cached checkpoint is ${now:0:12} but the ${v} recipe was measured against ${hint:0:12}."
    warn "The weights load and nothing refuses them; it only means the throughput and"
    warn "quantisation claims behind this row came from a different commit than what"
    warn "is on this box. Delete that snapshot under the cache dir to take the newer one."
  fi
  return 0
}

# ── --check ───────────────────────────────────────────────────────────────────
check_status() {
  local v="$1"
  echo ""
  echo -e "${BOLD}gufo-${v} status${RESET}  ${GUFO_MODEL_NAME}  (${GUFO_TITLE}, variant ${v})"
  echo ""
  strix_status_gpu
  strix_status_gtt "${GPU_RESERVE_GIB}"
  strix_status_locked_memory
  strix_status_swap
  strix_status_devices
  echo
  strix_status_weights "$MODEL_CACHE_DIR"
  gufo_revision_hint_notice "$v" "$GUFO_MODEL_REPO" "$MODEL_CACHE_DIR"
  strix_status_engine_image "$GUFO_IMAGE"
  strix_status_disk "$HF_CACHE_DIR" "$GUFO_VARIANT_MIN_FREE"
  echo
  strix_status_catalog "$(kw_config_file models.yml)" "$GUFO_MODEL_NAME"
  strix_status_llama_swap_entry "${LLAMA_SWAP_DIR}/config/config.yaml" "$GUFO_MODEL_NAME"
  strix_status_llama_swap_writable "${LLAMA_SWAP_DIR}/config/config.yaml"
  strix_status_container "$GUFO_CONTAINER"
  strix_status_proxy "$LLAMA_SWAP_PORT"
  strix_status_engine "$GUFO_PORT" "$GUFO_MODEL_NAME"
  echo
  strix_status_memory_budget "$(gufo_legacy_budget_label "$v")"
  strix_status_memory_budget_variants
  # Sessions x context, multiplied, against the aperture this box reports. The
  # line above it used to quote "headroom for KV cache and sessions", which is
  # how --check ended up telling every variant it could serve 256K: the
  # multiplication never happened, so the answer was always yes.
  local gu_state gu_resident gu_verdict=0
  gu_state="$(gufo_variant_get "$v" state_kib_per_token)"
  gu_resident="$(gufo_variant_get "$v" resident_gib)"
  strix_status_aperture "$GUFO_SESSIONS" "$GUFO_CONTEXT_WINDOW" "$gu_resident" "$gu_state" || gu_verdict=$?
  if [[ "$gu_verdict" == "1" ]]; then
    GUFO_FITS_OK=0
  fi
  local env_f
  for env_f in "${GUFO_SIBLING_ENVS[@]}"; do
    strix_sibling_port_warning "$GUFO_PORT" "$env_f"
    strix_sibling_container_warning "$GUFO_MODEL_NAME" "$env_f"
  done
  strix_engine_version_drift "${PROJECT_DIR}/.engine-version" "$GUFO_IMAGE"
  echo
  echo -e "  ${BOLD}Load:${RESET}   curl -s http://localhost:${LLAMA_SWAP_PORT}/v1/chat/completions -H 'Content-Type: application/json' -H \"Authorization: Bearer \$(grep -A1 '^apiKeys:' ${LLAMA_SWAP_DIR}/config/config.yaml | tail -1 | sed 's/^- //')\" -d '{\"model\":\"${GUFO_MODEL_NAME}\",\"messages\":[{\"role\":\"user\",\"content\":\"ping\"}],\"max_tokens\":32}'"
  echo -e "          ${YELLOW}(llama-swap >= v219 rejects JSON POSTs without Content-Type; if apiKeys are unset, drop the Authorization header)${RESET}"
  echo -e "  ${BOLD}Unload:${RESET} llama-swap unloads by TTL/swap; a stale container dies with: docker rm -f ${GUFO_CONTAINER}"
  echo -e "  ${BOLD}Command:${RESET}    GUFO_DRY_RUN=1 bash ${PROJECT_DIR}/gufo-serve.sh   (what the container would be told)"
  echo
}

# The two legacy stacks still own the "both" wording, so --check on a box that
# has exactly those two keeps the paragraph it has always had. The question is
# "which of the two legacy stacks are ON this box", so the test is whether the
# directory EXISTS, never whether it is absent — a `continue` on `-f .env` reads
# the other way round and answers "zero stacks installed" with "both".
gufo_legacy_budget_label() {
  local own="$1"
  local flash_dir x27b_dir seen_flash=0 seen_27b=0
  flash_dir="$(gufo_variant_get qwen38-flash dir)"
  x27b_dir="$(gufo_variant_get qwen38-27b dir)"
  if [[ "$own" == "qwen38-flash" || -f "${flash_dir}/.env" ]]; then seen_flash=1; fi
  if [[ "$own" == "qwen38-27b" || -f "${x27b_dir}/.env" ]]; then seen_27b=1; fi
  if [[ $seen_flash -eq 1 && $seen_27b -eq 1 ]]; then
    printf 'both\n'
  elif [[ $seen_flash -eq 1 ]]; then
    printf 'flash\n'
  else
    printf '27b\n'
  fi
}

if [[ "$CHECK_ONLY" == "1" ]]; then
  for v in "${GUFO_TARGETS[@]}"; do
    gufo_variant_vars "$v"
    check_status "$v"
  done
  if [[ "$GUFO_FITS_OK" != "1" ]]; then
    echo
    err_msg "one or more stacks above do not fit the aperture this box reports."
    err_msg "The number is sessions x context x the row's measured KiB/token/session; the"
    err_msg "source of the ceiling is printed next to it, and a box with only"
    err_msg "amdgpu.gttsize= written reports its tuning default rather than its capacity."
    err_msg "Lower --sessions or --context (or set them in the stack's .env), or tune both"
    err_msg "kernel knobs and reboot. Nothing was downloaded or changed: --check writes nothing."
    exit 1
  fi
  exit 0
fi

# =============================================================================
# RENDERING
# =============================================================================

# The three renders, in one place: .env plus both wrappers. Every path calls
# this, including --render-only, so "what would be written" is the same code as
# "what is written".
#
# Layout values are envsubst'ed; nothing secret is substituted. The operator's
# own .env levers survive because strix_render_serve_env keeps keys it does not
# own, and every template variable is exported by gufo_export_render_vars so
# _strix_assert_rendered can tell an unset one from an empty one.
gufo_render_files() {
  # shellcheck disable=SC2016  # envsubst expects the literal variable list
  strix_render_serve_env "${TEMPLATE_DIR}/serve.env" "${PROJECT_DIR}/.env" \
    "$GUFO_PORT" \
    '${PORT} ${CONTAINER_NAME} ${STATE_DIR} ${HF_CACHE} ${GUFO_MODEL_NAME} ${GUFO_IMAGE}
   ${HSA_OVERRIDE_GFX_VERSION} ${HSA_ENABLE_SDMA} ${GUFO_SHM_SIZE} ${GUFO_SESSIONS}
   ${GUFO_CACHE_DISK_STAGING_BYTES} ${GUFO_EXTRA_ARGS} ${CONTAINER_EXTRA_ARGS}
   ${GUFO_DRAFT_REPO} ${GUFO_DRAFT_PATTERN} ${GUFO_SPEC_ARGS} ${GUFO_ENTRYPOINT}
   ${GUFO_CACHE_RAM_BYTES} ${GUFO_CONTEXT_LENGTH} ${GUFO_VARIANT} ${GUFO_SERVICE_DIR}
   ${GUFO_TITLE}' \
    || die "could not render ${PROJECT_DIR}/.env"

  # Linger so the service survives logout is the tuning script's business, not
  # this one's.
  # shellcheck disable=SC2016  # envsubst expects the literal variable list
  strix_render_wrapper "${TEMPLATE_DIR}/gufo-serve.sh" "${PROJECT_DIR}/gufo-serve.sh" \
    '${STATE_DIR_PATH} ${GUFO_ENV_FILE} ${GUFO_PORT_DEFAULT} ${GUFO_CONTAINER_NAME} ${HF_CACHE_DEFAULT}
   ${GUFO_IMAGE_DEFAULT} ${GUFO_MODEL_NAME_DEFAULT} ${GUFO_CONTEXT_DEFAULT}
   ${GUFO_MODEL_CACHE_NAME} ${GUFO_SHARD_PATTERN} ${GUFO_MMPROJ_PATTERN}
   ${GUFO_MMPROJ_MODE} ${GUFO_VARIANT_NAME} ${GUFO_TITLE}' \
    || die "could not render ${PROJECT_DIR}/gufo-serve.sh"

  # shellcheck disable=SC2016  # envsubst expects the literal variable list
  strix_render_wrapper "${TEMPLATE_DIR}/gufo-prepare.sh" "${PROJECT_DIR}/gufo-prepare.sh" \
    '${STATE_DIR_PATH} ${GUFO_ENV_FILE} ${GUFO_MODEL_REPO} ${GUFO_SHARD_PATTERN} ${GUFO_MMPROJ_PATTERN}
   ${GUFO_DRAFT_REPO} ${GUFO_DRAFT_PATTERN} ${GUFO_OPTIONAL_FILES_ENTRY}
   ${GUFO_IMAGE_DEFAULT} ${GUFO_REVISION_DEFAULT} ${GUFO_VARIANT_NAME}' \
    || die "could not render ${PROJECT_DIR}/gufo-prepare.sh"
}

# Make the service layout exist, then render it. Also exactly what
# --render-only needs, which is why it is one function rather than two copies
# of the same eight lines.
gufo_prepare_dirs_and_render() {
  step "Preparing ${PROJECT_DIR}"
  if ! { install -d -m 755 -o "$(id -un)" -g "$(id -gn)" "$PROJECT_DIR" "$STATE_DIR" "$STATE_DIR/logs" 2>/dev/null \
    || sudo install -d -m 755 -o "$(id -un)" -g "$(id -gn)" "$PROJECT_DIR" "$STATE_DIR" "$STATE_DIR/logs"; }; then
    die "could not create ${PROJECT_DIR} / ${STATE_DIR}"
  fi
  # A wrapper the llama-swap service (root) will exec, so an unreadable one is
  # not a permissions detail: it is the one state this script cannot converge
  # over, because it is not this script's file any more.
  if [[ -f "${PROJECT_DIR}/gufo-serve.sh" && ! -r "${PROJECT_DIR}/gufo-serve.sh" ]]; then
    die "${PROJECT_DIR}/gufo-serve.sh exists but is not readable/writable by $(id -un) — that is not this script's file. Inspect it, then remove it deliberately."
  fi
  gufo_export_render_vars
  gufo_render_files
}

# --render-only: the same directory and the same renders, and a preview of the
# catalog entry instead of the merge. Nothing else happens — no image pull, no
# weights, no llama-swap, no models.yml.
gufo_render_only_variant() {
  local v="$1"
  step "=== render-only: ${GUFO_TITLE} (${v}) -> ${PROJECT_DIR} ==="
  gufo_prepare_dirs_and_render "$v"
  gufo_render_catalog_preview "${PROJECT_DIR}/.models-entry.preview"
  echo
  success "render-only done for ${v}: ${PROJECT_DIR}/.env, gufo-serve.sh, gufo-prepare.sh, .models-entry.preview"
  echo "   The preview entry is what --check's catalog line would add; a normal run merges it."
  echo "   Nothing was pulled, downloaded, started, or synced."
  echo "   To see what the container would be told, once it exists:"
  echo "     GUFO_DRY_RUN=1 bash ${PROJECT_DIR}/gufo-serve.sh"
  return 0
}

# ── The install/converge path ─────────────────────────────────────────────────
gufo_install_variant() {
  local v="$1"

  # --render-only asks a different question in the same dialect: no gates, no
  # pull, no download, no llama-swap, no catalog. Answering "what would this
  # write?" has to be cheap and side-effect-free, or it is a second install
  # path that drifts from the first one.
  if [[ "$RENDER_ONLY" == "1" ]]; then
    gufo_render_only_variant "$v"
    return 0
  fi

  step "=== ${GUFO_TITLE} (${v}) ==="

  # ── 1. Pre-flight, in cost order ─────────────────────────────────────────
  # Order is the design: docker, tooling and llama-swap are free, the hardware
  # gate is free, and the download is the most expensive thing this script can
  # do. Reporting the expensive one first is how a five-second problem turns
  # into an hour of wasted bandwidth.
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

  strix_require_tuning "this stack" \
    || [[ "$STRIX_ALLOW_UNTUNED" == "1" ]] \
    || die "the GPU memory reserve is not active. Run tasks/setup-strix-halo-tuning.sh (and reboot if it says so), or set STRIX_ALLOW_UNTUNED=1 to proceed anyway."

  strix_report_locked_memory
  strix_require_devices
  strix_warn_swap

  # ── 2. What still needs downloading? ─────────────────────────────────────
  #
  # The aperture question goes first, before a single byte, because the failure
  # it is guarding is the most expensive one this repo has produced: a 130 GB
  # checkpoint that loads halfway and dies, hours and one full download later.
  #
  # It warns and does not refuse, and the reason is the ceiling itself. The two
  # kernel knobs encode the same intention, and a box that only got one of them
  # written reports the other subsystem's default — 62.53 GiB against an intended
  # 120 on the box this was measured on, which is a fact about how that box was
  # tuned and not a fact about the configuration. Refusing that box's number as
  # though it were a limit would reject configurations that work, which is the
  # same class of defect as the flag that never existed. The verdict is printed
  # with its source so the reader can tell which of the two they are being told
  # about; --check is the place that exits non-zero over it, because --check
  # commits nothing to the filesystem while this path does.
  step "Checking this configuration against the aperture"
  local gu_state gu_resident gu_verdict=0
  gu_state="$(gufo_variant_get "$v" state_kib_per_token)"
  gu_resident="$(gufo_variant_get "$v" resident_gib)"
  strix_status_aperture "$GUFO_SESSIONS" "$GUFO_CONTEXT_WINDOW" "$gu_resident" "$gu_state" \
    || gu_verdict=$?
  if [[ "$gu_verdict" == "1" ]]; then
    warn "this configuration is over the aperture ceiling printed above — ${GUFO_SESSIONS} session(s)"
    warn "x ${GUFO_CONTEXT_WINDOW} tokens plus $(gufo_variant_get "$v" resident_gib) GiB resident."
    warn "This is a warning, not a refusal: the ceiling is what this box reported, and a box"
    warn "with only amdgpu.gttsize= set reports its tuning default. If the ceiling is right,"
    warn "the load will fail after the download; lower --sessions/--context or write both"
    warn "kernel knobs (tasks/setup-strix-halo-tuning.sh) and reboot first."
  fi

  step "Resolving what still needs downloading"
  GUFO_REQUIRED_PATTERNS=("$GUFO_SHARD_PATTERN" "$GUFO_MMPROJ_PATTERN")
  if [[ -r "${PROJECT_DIR}/gufo-prepare.sh" ]] \
    && mapfile -t _listed < <(bash "${PROJECT_DIR}/gufo-prepare.sh" --list-files 2>/dev/null); then
    # The wrapper is the file list, so this is the truth once it exists. The
    # patterns it prints are the same strings the serve path resolves.
    GUFO_REQUIRED_PATTERNS=()
    local _pair _r _p
    for _pair in "${_listed[@]}"; do
      IFS=$'\t' read -r _r _p <<<"$_pair"
      if [[ -n "$_p" ]]; then GUFO_REQUIRED_PATTERNS+=("$_p"); fi
    done
    if [[ ${#GUFO_REQUIRED_PATTERNS[@]} -eq 0 ]]; then
      GUFO_REQUIRED_PATTERNS=("$GUFO_SHARD_PATTERN" "$GUFO_MMPROJ_PATTERN")
    fi
  fi
  gufo_weight_cost_gb
  local weight_gb="$GUFO_WEIGHT_GB"
  info "Weight cost for this run: ${weight_gb} GB (${GUFO_WEIGHT_WHY})"

  strix_resolve_pending_downloads \
    --model-label "Checkpoint" \
    --model-gb "$weight_gb" \
    --image-gb "$GUFO_IMAGE_GB_EFFECTIVE" \
    --hf-cache "$HF_CACHE_DIR" \
    --required-from "${PROJECT_DIR}/gufo-prepare.sh" \
    --repo-dir "$MODEL_CACHE_DIR" \
    --image-ref "$GUFO_IMAGE" --image-ref "$GUFO_IMAGE_TAGREF"

  if [[ "$STRIX_NEEDS_MODEL" == "yes" || "$STRIX_NEEDS_IMAGE" == "yes" ]]; then
    require_free_space "$HF_CACHE_DIR" "$STRIX_PENDING_GB" \
      "${STRIX_PENDING:-the remaining pieces}" || die "not enough free space for what is missing — see above"
  else
    info "Nothing to download; skipping the free-disk check"
  fi

  # ── 3. llama-swap config writability (before the download) ───────────────
  # Read-only probe. Silent when there is no config yet (first sync will create
  # it); loud when it exists and is not ours, because that is the one failure
  # that should be discovered before the weights, not after.
  strix_require_llama_swap_config_writable "${LLAMA_SWAP_DIR}/config/config.yaml" \
    || die "llama-swap's config is not writable by this user — see the command above"

  # ── 4. Force: stop what is running ───────────────────────────────────────
  strix_stop_running_model "$PROJECT_DIR" "$FORCE" "$GUFO_CONTAINER"

  # ── 5. Engine image ──────────────────────────────────────────────────────
  strix_pull_engine_image "$GUFO_IMAGE" || die "could not pull ${GUFO_IMAGE} — check the tag/digest and that ghcr.io is reachable"
  warn_moving_image "$GUFO_IMAGE" "GUFO_IMAGE"

  # ── 6/7. Directories, .env and the two wrappers ──────────────────────
  # The same function --render-only calls, so "what would be written" and
  # "what gets written" cannot be two different pieces of code.
  gufo_prepare_dirs_and_render "$v"

  # ── 8. Weights ───────────────────────────────────────────────────────────
  # The wrapper owns the file list; this is the only call. It is a handful of
  # tests when everything is already cached.
  step "Preparing weights"
  if ! STATE_DIR="$STATE_DIR" HF_CACHE="${HF_CACHE:-$HF_CACHE_DIR}" HF_TOKEN="${HF_TOKEN:-}" \
    bash "${PROJECT_DIR}/gufo-prepare.sh"; then
    die "gufo-prepare.sh failed — its output above names the file and the repo"
  fi
  strix_checkpoint_revision_record "${STATE_DIR}/prepared" "$GUFO_MODEL_REPO" "$MODEL_CACHE_DIR"
  strix_checkpoint_revision_recheck "${STATE_DIR}/prepared" "$GUFO_MODEL_REPO"
  gufo_revision_hint_notice "$v" "$GUFO_MODEL_REPO" "$MODEL_CACHE_DIR"

  # ── 9. Catalog ───────────────────────────────────────────────────────────
  strix_merge_model_entry "${TEMPLATE_DIR}/models-entry.yml" \
    "$(kw_config_file models.yml)" "${REPO_ROOT}/models.yml.default" \
    "$GUFO_MODEL_NAME" "$FORCE" \
    '${PROJECT_DIR} ${STATE_DIR} ${HF_CACHE_DIR} ${GUFO_MODEL_CACHE_NAME} ${GUFO_PORT} ${LLAMA_SWAP_PORT}
   ${GUFO_MODEL_NAME} ${GUFO_CONTAINER_NAME} ${GUFO_CONTEXT_WINDOW} ${GUFO_MAX_TOKENS}
   ${GUFO_TITLE} ${GUFO_VARIANT_NAME} ${GUFO_ALIASES_YAML_LIST} ${GUFO_HEALTH_TIMEOUT}
   ${GUFO_REASONING} ${GUFO_INPUT_YAML_LIST}' \
    || die "could not merge the catalog entry for ${GUFO_MODEL_NAME}"

  strix_llama_swap_raise_health_timeout "${LLAMA_SWAP_DIR}/config/config.yaml" "$GUFO_HEALTH_TIMEOUT"

  strix_sync_llama_swap "${LLAMA_SWAP_DIR}/config/config.yaml" "$LLAMA_SWAP_PORT" "$GUFO_CONTAINER" \
    || die "llama-swap sync failed — check ${LLAMA_SWAP_DIR}/config/config.yaml"

  # ── 10. Engine version bookkeeping ───────────────────────────────────────
  strix_record_engine_version "${PROJECT_DIR}/.engine-version" "$GUFO_IMAGE"

  # ── 11. Smoke test ───────────────────────────────────────────────────────
  if [[ "$SKIP_SMOKE" == "1" ]]; then
    strix_require_llama_swap_up "$GUFO_MODEL_NAME" "$LLAMA_SWAP_PORT" \
      || die "llama-swap is not answering as expected after the sync"
    warn "Smoke test SKIPPED (--skip-smoke): the entry is installed and llama-swap"
    warn "answered /health and listed ${GUFO_MODEL_NAME}, but no request was sent —"
    warn "the engine itself has not been exercised. Load it once for real before"
    warn "relying on it; the first load is a ${weight_gb} GB read."
  else
    strix_smoke_test "$GUFO_MODEL_NAME" "http://localhost:${LLAMA_SWAP_PORT}" "$GUFO_PORT" \
      "$GUFO_HEALTH_TIMEOUT" || die "the model did not answer through llama-swap — see the diagnosis above"
  fi

  # ── 12. Summary ──────────────────────────────────────────────────────────
  echo
  success "${GUFO_TITLE} is installed via Gufo on Strix Halo"
  echo
  echo -e "  ${BOLD}Model id:${RESET}   ${GUFO_MODEL_NAME}   (aliases: ${GUFO_ALIASES})"
  echo -e "  ${BOLD}OpenAI API:${RESET} http://localhost:${LLAMA_SWAP_PORT}/v1"
  echo -e "  ${BOLD}Engine:${RESET}       http://127.0.0.1:${GUFO_PORT} (/v1/models is the readiness endpoint)"
  echo -e "  ${BOLD}Weights:${RESET}      ${MODEL_CACHE_DIR}"
  if [[ -z "${GUFO_DRAFT_PATTERN}" ]]; then
    echo -e "  ${BOLD}Draft:${RESET}        none — this variant speculates from the head in its own weights (${GUFO_SPEC_ARGS:-off})"
  else
    echo -e "  ${BOLD}Draft:${RESET}        ${GUFO_DRAFT_REPO:-?} :: ${GUFO_DRAFT_PATTERN}"
    echo -e "  ${BOLD}Speculation:${RESET}  ${GUFO_SPEC_ARGS:-off}   (clear GUFO_SPEC_ARGS to disable)"
  fi
  echo -e "  ${BOLD}Quant:${RESET}        ${GUFO_QUANT}   (change with --quant; it drives both the file list and the serve path)"
  echo -e "  ${BOLD}Service dir:${RESET}  ${PROJECT_DIR} (.env, gufo-serve.sh, gufo-prepare.sh)"
  echo -e "  ${BOLD}State:${RESET}        ${STATE_DIR}"
  echo -e "  ${BOLD}Health:${RESET}       llama-swap healthCheckTimeout >= ${GUFO_HEALTH_TIMEOUT} s"
  echo
  info "Re-run converges: $0 --variant ${v} --check shows what it thinks is true."
  info "First load reads ~${weight_gb} GB; keep other engines off the aperture."
  if [[ -n "${GUFO_VARIANT_NOTES}" ]]; then
    info "This variant: ${GUFO_VARIANT_NOTES}"
  fi
  info "If llama-swap restarts while a container is running it prints a stale-"
  echo -e "   container hint; clear it with ${BOLD}docker rm -f ${GUFO_CONTAINER}${RESET}"
  echo -e "   Trust boundary: llama-swap (root) execs ${PROJECT_DIR}/gufo-serve.sh, so keep that"
  echo -e "   directory writable only by you — ${BOLD}chmod 755 ${PROJECT_DIR} && chmod 600 ${PROJECT_DIR}/.env${RESET}"
  info "Coexistence advice for this box (what is installed, and what it costs):"
  local env_f
  for env_f in "${GUFO_SIBLING_ENVS[@]}"; do
    info "  sibling stack: ${env_f%/.env}  (port $(strix_env_value "$env_f" PORT || echo '?'))"
  done
  if [[ ${#GUFO_SIBLING_ENVS[@]} -eq 0 ]]; then
    info "  no other Gufo stack is installed on this box"
  fi
}

# Everything the templates may substitute, exported. Names ending in _DEFAULT
# exist only to be substituted into a fallback inside a wrapper, so .env stays
# the lever; the rest are the literal keys the rendered files carry.
gufo_export_render_vars() {
  export PROJECT_DIR STATE_DIR HF_CACHE_DIR GUFO_PORT LLAMA_SWAP_PORT
  export GUFO_MODEL_NAME GUFO_CONTAINER GUFO_IMAGE GUFO_MODEL_REPO
  export GUFO_SHARD_PATTERN GUFO_MMPROJ_PATTERN GUFO_DRAFT_REPO GUFO_DRAFT_PATTERN
  export GUFO_OPTIONAL_FILES_ENTRY
  export GUFO_MODEL_REVISION GUFO_CONTEXT_WINDOW GUFO_MAX_TOKENS
  export GUFO_SHM_SIZE GUFO_SESSIONS GUFO_CACHE_DISK_STAGING_BYTES
  export GUFO_EXTRA_ARGS CONTAINER_EXTRA_ARGS GUFO_SPEC_ARGS GUFO_ENTRYPOINT
  export GUFO_CACHE_RAM_BYTES GUFO_VARIANT_NAME GUFO_VARIANT="${GUFO_VARIANT_NAME}"
  # Context is the one key whose value is not simply "the task's default": the
  # .env line, if this stack has one, is what the wrapper honours, so dropping
  # it on a re-run would silently change the serving size. Read it back from
  # the file we are about to converge, so "set it once in .env" keeps working
  # and "blank = the variant's number" stays the documented default.
  GUFO_CONTEXT_LENGTH="$(strix_env_value "${PROJECT_DIR}/.env" GUFO_CONTEXT_LENGTH 2>/dev/null || true)"
  export GUFO_CONTEXT_LENGTH
  export GUFO_MMPROJ_MODE
  export CONTAINER_RUNTIME HSA_OVERRIDE_GFX_VERSION HSA_ENABLE_SDMA
  # Rendered into the wrappers as the one absolute path they start from.
  export STATE_DIR_PATH="$STATE_DIR"
  # Rendered into both wrappers as the absolute path of the env file they
  # source: it sits next to the wrappers, in PROJECT_DIR, not in .state.
  export GUFO_ENV_FILE="$PROJECT_DIR/.env"
  export GUFO_MODEL_CACHE_NAME
  # Names the templates use. Two families, on purpose:
  #   *_DEFAULT   — the fallback a wrapper prints into, so .env stays the lever
  #   CONTAINER_NAME / HF_CACHE / PORT / GUFO_PORT — the literal key names the
  #                 rendered files carry, so envsubst cannot leave a ${...} behind
  export GUFO_PORT_DEFAULT="$GUFO_PORT"
  export PORT="$GUFO_PORT"
  export CONTAINER_NAME="$GUFO_CONTAINER"
  export GUFO_CONTAINER_NAME="$GUFO_CONTAINER"
  export HF_CACHE="$HF_CACHE_DIR"
  export HF_CACHE_DEFAULT="$HF_CACHE_DIR"
  export GUFO_IMAGE_DEFAULT="$GUFO_IMAGE"
  export GUFO_MODEL_NAME_DEFAULT="$GUFO_MODEL_NAME"
  export GUFO_CONTEXT_DEFAULT="$GUFO_CONTEXT_WINDOW"
  export GUFO_VARIANT_CONTEXT_DEFAULT="$GUFO_CONTEXT_WINDOW"
  export GUFO_REVISION_DEFAULT="$GUFO_MODEL_REVISION"
  export GUFO_SERVICE_DIR="$PROJECT_DIR"
  export GUFO_TITLE
  export GUFO_HEALTH_TIMEOUT
  export GUFO_INPUT
  export GUFO_REASONING
  # The alias list, joined and quoted for a flow-style YAML sequence. Flow
  # style rather than generated block lines: the template stays a document a
  # YAML parser can read on its own, and the task is not in the business of
  # emitting indentation. Each name is quoted because a plain scalar containing
  # a dot is fine and one containing ": " would not be.
  local aliases_list input_list
  aliases_list="$(_gufo_flow_list "$GUFO_ALIASES")"
  input_list="$(_gufo_flow_list "$GUFO_INPUT")"
  export GUFO_ALIASES_YAML_LIST="$aliases_list"
  export GUFO_INPUT_YAML_LIST="$input_list"
}

# --render-only's catalog preview: the same renderer, the same variables, the
# output written next to the rest of the preview instead of merged.
gufo_render_catalog_preview() {
  local out="$1"
  local tmp
  tmp="$(mktempfile models-entry.yml)"
  # shellcheck disable=SC2016  # envsubst expects the literal variable list
  if ! envsubst \
    '${PROJECT_DIR} ${STATE_DIR} ${HF_CACHE_DIR} ${GUFO_MODEL_CACHE_NAME} ${GUFO_PORT} ${LLAMA_SWAP_PORT} ${GUFO_MODEL_NAME} ${GUFO_CONTAINER_NAME} ${GUFO_CONTEXT_WINDOW} ${GUFO_MAX_TOKENS} ${GUFO_TITLE} ${GUFO_VARIANT_NAME} ${GUFO_ALIASES_YAML_LIST} ${GUFO_HEALTH_TIMEOUT} ${GUFO_REASONING} ${GUFO_INPUT_YAML_LIST}' \
    <"${TEMPLATE_DIR}/models-entry.yml" >"$tmp"; then
    rm -f -- "$tmp"
    die "could not render the catalog preview for ${GUFO_VARIANT_NAME}"
  fi
  install -m 600 "$tmp" "$out" || die "could not write $out"
  rm -f -- "$tmp"
  info "catalog preview: $out"
}

# ── Shared measurement, once per run (the engine ref is variant-independent) ──
# The image's real installed size, or GUFO_IMAGE_GB when it cannot be read.
# Both references are tried, because pulling the tag does not make the digest
# inspectable — and charging 25 GB for a 3.8 GB image that is already here is
# how the gate says no to an install that fits.
GUFO_IMAGE_GB_EFFECTIVE="$GUFO_IMAGE_GB"
for _ref in "$GUFO_IMAGE" "$GUFO_IMAGE_TAGREF"; do
  _sz="$(strix_image_size_gb "$_ref" 2>/dev/null || true)"
  if [[ -n "${_sz:-}" && "$_sz" != "0" ]]; then
    GUFO_IMAGE_GB_EFFECTIVE="$_sz"
    if [[ "$_sz" != "$GUFO_IMAGE_GB" ]]; then
      info "engine image measures ${_sz} GB installed (GUFO_IMAGE_GB=${GUFO_IMAGE_GB} is the fallback, not a measurement)"
    fi
    break
  fi
done

for v in "${GUFO_TARGETS[@]}"; do
  gufo_variant_vars "$v"
  gufo_validate_variant "$v"
  if [[ "$RENDER_ONLY" == "1" && $DIR_SET -eq 0 && ${#GUFO_TARGETS[@]} -gt 1 ]]; then
    die "--render-only with more than one variant needs --dir: without one, three previews land in three real /srv directories. Pass --dir and it is used as a preview root, one subdirectory per variant."
  fi
  gufo_install_variant "$v"
done

# ── Combined verdict ─────────────────────────────────────────────────────────
echo
if [[ "$RENDER_ONLY" == "1" ]]; then
  success "render-only finished for: ${GUFO_TARGETS[*]}"
  exit 0
fi
if [[ "$VARIANT_ALL" == "1" ]]; then
  echo -e "${BOLD}=== every variant converged, in table order ===${RESET}"
  for v in "${GUFO_TARGETS[@]}"; do
    # Ask the table per line. $GUFO_VARIANT_NOTES is whatever the last iteration
    # resolved, so printing it here showed the same variant's prose three times.
    echo -e "  ${v}: $(gufo_variant_get "$v" notes)"
  done
fi
echo
echo -e "  ${BOLD}Coexistence is now a sizing question, not a collision question.${RESET}"
echo "  $0 --check prints what is installed here, what each stack costs, and the"
echo "  RAM-cache budgets summed against the ${GPU_RESERVE_GIB} GiB aperture."
echo
