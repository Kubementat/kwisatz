#!/usr/bin/env bash
# =============================================================================
# gufo-legacy-compat.sh — render one Gufo stack WITHOUT installing anything.
#
# The compatibility oracle: it runs the script under test far enough to write
# .env + both wrappers + the catalog entry, then collects exactly the three
# artifacts the review compares:
#
#   1. bash <dir>/gufo-prepare.sh --list-files
#   2. the complete `docker run … serve llm …` argument vector, read out of the
#      docker stub the wrapper is forced to exec (GUFO_DRY_RUN is a feature of
#      the NEWER wrapper only, so printing it would not be a like-for-like
#      comparison — the captured argv is)
#   3. the merged models.yml entry
#
# Everything that could touch this box is neutralised, identically on both
# trees: docker/hf become stubs on PATH that record and answer but never act,
# the llama-swap-facing helper functions become no-ops so nothing is synced or
# restarted, and the whole run lives in a scratch directory with a synthetic
# cache of zero-byte weight files.
#
# Usage:
#   render_compat.sh --tree <checkout> --script <task.sh> [--variant <name>]
#                    --scratch <dir> [--cache] [-- <extra args to the task>]
# =============================================================================
# Both trees are arguments, so nothing here guesses a checkout. The legacy one
# is a worktree of a tag, created once and reused:
#
#   git worktree add /tmp/gufo-legacy v2.0.0
#
set -euo pipefail

TREE=""
SCRIPT_REL=""
VARIANT=""
SCRATCH=""
CACHE=0
EXTRA_ARGS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
  --tree) TREE="$2"; shift 2 ;;
  --script) SCRIPT_REL="$2"; shift 2 ;;
  --variant) VARIANT="$2"; shift 2 ;;
  --scratch) SCRATCH="$2"; shift 2 ;;
  --cache) CACHE=1; shift ;;
  --) shift; EXTRA_ARGS=("$@"); break ;;
  *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

[[ -n "$TREE" && -n "$SCRIPT_REL" && -n "$SCRATCH" ]] || {
  echo "usage: $0 --tree <checkout> --script <task.sh> [--variant <n>] --scratch <dir> [--cache]" >&2
  exit 2
}

rm -rf "$SCRATCH"
mkdir -p "$SCRATCH/bin" "$SCRATCH/hf" "$SCRATCH/srv" "$SCRATCH/ls/config" "$SCRATCH/cfg"
RUN="$SCRATCH/run"
mkdir -p "$RUN/tasks" "$RUN/lib" "$RUN/templates"
# Copy only what the task reads, so the harness never rewrites the tree under
# test. The merge step runs python out of the checkout, so its packages must be
# there too.
cp -a "$TREE/tasks/." "$RUN/tasks/"
cp -a "$TREE/lib/." "$RUN/lib/"
cp -a "$TREE/templates/." "$RUN/templates/"
for pkg in sync_models src; do
  [[ -d "$TREE/$pkg" ]] && { rm -rf "${RUN:?}/$pkg"; cp -a "$TREE/$pkg" "$RUN/$pkg"; }
done
for f in versions.yml models.yml.default; do
  [[ -f "$TREE/$f" ]] && cp -a "$TREE/$f" "$RUN/$f"
done

# ── Stubs: they answer, they never act ───────────────────────────────────────
cat >"$SCRATCH/bin/docker" <<'STUB'
#!/usr/bin/env bash
# docker stub. `run` records its argv (the whole point) and starts nothing;
# the rest of the surface just answers what the gates ask.
if [[ "${1:-}" == "run" ]]; then
  printf '%s\n' "$@" >>"${DOCKER_RUN_LOG:?docker stub needs DOCKER_RUN_LOG}"
  exit 0
fi
case "$1 ${2:-} ${3:-}" in
"image inspect "*) printf '4051011584\n' 2>/dev/null || true; exit 0 ;;
"pull "*) exit 0 ;;
"ps "*) printf '' ;;
*) exit 0 ;;
esac
STUB
cat >"$SCRATCH/bin/hf" <<'STUB'
#!/usr/bin/env bash
# hf stub: prints what it was asked for and downloads nothing.
printf 'hf-stub: %s\n' "$*" >&2
exit 0
STUB
chmod +x "$SCRATCH/bin/docker" "$SCRATCH/bin/hf"

# ── Neutralise the box-facing helper functions ───────────────────────────────
task="$RUN/$SCRIPT_REL"
[[ -f "$task" ]] || { echo "no such task: $task" >&2; exit 2; }
python3 - "$RUN" <<'HARNESS_PY'
import sys
root = sys.argv[1]
marker = 'source "${SCRIPT_DIR}/../lib/strix-halo-helper.sh"'
shim = """
# ── harness shims (tests/integration/gufo-legacy-compat.sh) ──────────────────
# Everything a real run would do to THIS box, turned into "we did not do it":
# no llama-swap sync, no restart, no health wait, no service probes, no image
# version container. The gates and the renders — which is what is being
# compared — are untouched.
strix_require_llama_swap() { return 0; }
strix_llama_swap_raise_health_timeout() { return 0; }
strix_sync_llama_swap() { return 0; }
strix_require_llama_swap_up() { return 0; }
strix_stop_running_model() { return 0; }
strix_record_engine_version() { return 0; }
strix_require_llama_swap_config_writable() { return 0; }
strix_smoke_test() { return 0; }
# The free-space gate would need tens of GB of scratch space for a stack whose
# weights are already in the synthetic cache, so it is silenced on both trees.
require_free_space() { return 0; }
# ── end harness shims ────────────────────────────────────────────────────────
"""
# Patch every script that talks to the box, including the shim path when the
# harness runs one of those: the shim execs the unified task, so the shims have
# to be in place in *that* file too.
import glob, os
n = 0
for path in glob.glob(os.path.join(root, "tasks", "*.sh")):
    src = open(path, encoding="utf-8").read()
    if marker not in src or "harness shims" in src:
        continue
    idx = src.index(marker) + len(marker)
    open(path, "w", encoding="utf-8").write(src[:idx] + shim + src[idx:])
    n += 1
if n == 0:
    sys.exit("harness: no task in the copy talks to the box — wrong tree?")
HARNESS_PY

# ── Synthetic cache: real file names, zero-byte contents, no network ─────────
if [[ "$CACHE" == "1" ]]; then
  bash "$(dirname "${BASH_SOURCE[0]}")/gufo-cache-stub.sh" "$SCRATCH/hf" all
fi
# --drop <glob> deletes cache files, so "what is missing" can be made to mean
# "only the projector" (the case the free-space gate charges 0 GB for on HEAD).
for pattern in ${DROP:+$DROP}; do
  find "$SCRATCH/hf" -type f -name "$pattern" -delete 2>/dev/null || true
done

# ── The run ──────────────────────────────────────────────────────────────────
dir="$SCRATCH/srv/stack"
args=(--dir "$dir" --hf-cache "$SCRATCH/hf" --skip-smoke)
# A single stack does not move .state when --dir moves its files (legacy rule,
# kept deliberately), so the harness has to say where .state goes. With several
# variants --dir *is* a root and each stack takes its own .state, and naming one
# .state for all of them is exactly what the task refuses — so do not name one.
STATE_DIR_ENV="$dir/.state"
[[ "$VARIANT" == "all" ]] && STATE_DIR_ENV=""

[[ -n "$VARIANT" ]] && args+=(--variant "$VARIANT")
args+=("${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"}")

log="$SCRATCH/task.log"
run_env=(PATH="$SCRATCH/bin:$PATH"
  DOCKER_RUN_LOG="$SCRATCH/docker.argv"
  STRIX_HW_CHECK=warn STRIX_ALLOW_UNTUNED=1 STRIX_ENGINE_VERSION_PROBE=0
  KWISATZ_CONFIG_DIR="$SCRATCH/cfg"
  LLAMA_SWAP_DIR="$SCRATCH/ls"
  LLAMA_SWAP_PORT=9393)
[[ -n "$STATE_DIR_ENV" ]] && run_env+=(STATE_DIR="$STATE_DIR_ENV")

env "${run_env[@]}" \
  bash "$task" "${args[@]}" >"$log" 2>&1 || {
    echo "harness: the task exited non-zero" >&2
    tail -30 "$log" >&2
    exit 1
  }

# ── The three artifacts, in a stable order ───────────────────────────────────
: >"$SCRATCH/docker.argv"
{
  echo "### gufo-prepare.sh --list-files"
  bash "$dir/gufo-prepare.sh" --list-files
  echo
  echo "### docker run ... serve llm ... argv"
  # The wrapper is exec'd the same way llama-swap execs it: absolute paths,
  # unpredictable cwd, docker on PATH (the harness stub here).
  (cd / && PATH="$SCRATCH/bin:$PATH" DOCKER_RUN_LOG="$SCRATCH/docker.argv" \
    bash "$dir/gufo-serve.sh" >"$SCRATCH/serve.stdout" 2>&1) || true
  # An empty argv is the one failure mode that would otherwise hide inside a
  # clean diff: the serve wrapper stops before exec'ing docker whenever the
  # weights are missing, and two runs that both stopped there produce two empty
  # sections and a diff that looks like proof. It is not — it is an absence of
  # the thing being compared. Say so, and make the run non-zero (see --cache).
  if [[ ! -s "$SCRATCH/docker.argv" ]]; then
    echo "(EMPTY — $(basename "$dir")/gufo-serve.sh never reached docker; see $SCRATCH/serve.stdout. If you did not pass --cache, that is the reason: with no weights on disk the serve wrapper is not comparable, and this artifact proves nothing.)"
    : >"$SCRATCH/serve-argv-missing"
  else
    cat "$SCRATCH/docker.argv"
  fi
  echo
  echo "### models.yml entry"
  local_model="$(sed -n 's/^GUFO_MODEL_NAME=\("[^"]*\"\|[^ ]*\)$/\1/p' "$dir/.env" | head -1 | tr -d '"')"
  yq --yaml-output --indentless-lists ".providers[] | .models[] | select(.name == \"${local_model}\")" \
    "$SCRATCH/cfg/models.yml" 2>/dev/null ||
    echo "(could not read the entry out of $SCRATCH/cfg/models.yml)"
} >"$SCRATCH/artifacts.txt" 2>&1

# Normalise: the scratch prefix would make two runs differ for the wrong reason.
sed -i "s|$SCRATCH|<SCRATCH>|g" "$SCRATCH/artifacts.txt"
printf '%s\n' "$SCRATCH/artifacts.txt"
# Fail, not print: an artifact set with no serve argv is not a comparison that
# came out clean, and the whole point of this script is to be able to say that.
if [[ -f "$SCRATCH/serve-argv-missing" ]]; then
  echo "harness: no serve argv was captured — $SCRATCH/artifacts.txt has two sections, not three" >&2
  echo "         Pass --cache so the weights exist, and re-run both trees." >&2
  exit 1
fi
