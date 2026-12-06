#!/usr/bin/env bash
# shellcheck shell=bash
# =============================================================================
# tests/lint.sh — repo lint guards
# =============================================================================
#
# Guards 1-3 are template hardening, established by
# .tickets/improvements-2/07-socket-proxy-drop-privileged.md:
#
#   1. No `privileged:` container in templates/ — the Docker socket proxy in
#      the traefik templates must stay unprivileged. The only allowlisted
#      exception is the concourse worker: it runs a containerd runtime
#      *inside* the container, which requires privileged mode (a functional
#      requirement, not an escape surface).
#   2. No floating/untagged image reference in templates/. Every `image:` line
#      is a `${...}` placeholder that the task script substitutes from a pinned
#      default (ticket 07 for SOCKET_PROXY_IMAGE, ticket 17 for the rest), so a
#      literal `:latest`/`:main` or an untagged `image: foo` in a template means
#      the pinning regressed.
#   3. No untagged image pulls. An `image:` value without `${`, a `:` tag or a `@digest`
#      resolves to `:latest`.
#
# ...plus guards 4-5 for the orchestrator's own contract, because the VM suite cannot see
# either class of breakage: it feeds its own test config to the precheck, and the remote
# runner reads configs with jq's null-tolerant `// []`/`// {}`.
#
#   4. Both shipped example configs must parse with the orchestrator, through the CLI —
#      `kwisatz status` / `kwisatz apply` is the first command a new user runs, so an
#      unparsable example is a broken quick start. Needs `uv` (the CLI's prerequisite).
#   5. Every config key in the examples must name an existing
#      `tasks/<name>.sh` or `tasks/<name>.py`, so a disabled-but-stale key (the
#      `sync-models` case) cannot hide in a shipped example.
#
# The full lint gate (shellcheck / yamllint / config-sync / CI) is planned in
# ticket 20 (lint-gate-and-ci) and will extend this script in place.
#
# Guard 6 is the first piece of that gate that landed, and it exists because
# nothing else here looks at shell: guards 1-3 read templates as text, and
# `py_compile` says nothing about the .sh tree. A quoting regression on a changed
# file could otherwise reach a branch that looks green.
#
#   6. Shellcheck over the shell this branch touched, warning severity and
#      above. The base is the merge with `develop`, so the question asked is the
#      diff's and not every line that already shipped. Committed, staged and
#      still-untracked `.sh` files all count, because the first is what you are
#      about to push and the last is what you are still writing. Info/style
#      findings are deliberately not failures: SC2016 inside a single-quoted
#      example string is the common case, it is real, and a gate that fails on
#      it gets routed around rather than heeded. A file that must keep a
#      warning-level finding says so with an inline `# shellcheck disable=` and
#      the reason, the way the template placeholder at
#      templates/gufo-strix-halo-qwen/gufo-prepare.sh:62 does.
#
# Knobs: `LINT_BASE=<rev>` overrides the diff base, `LINT_ALL_SHELL=1` ignores
# the base and checks the whole tree.
#
# Usage:  bash tests/lint.sh
# Exit:   0 = all guards pass, 1 = at least one guard failed, 2 = environment
#         error (jq or yamllint missing, or shellcheck missing where guard 6
#         has files to check). Guard 6 reports a skip instead of a fake pass
#         when there is no `develop` to diff against.
# Tolerates: none. Every check must pass before merge.
# =============================================================================

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

fail=0

# ── Guard 1: no privileged containers (except the documented concourse worker)
privileged_hits="$(grep -rn "privileged:" templates/ || true)"
if [[ -n "${privileged_hits}" ]]; then
  unallowed="$(echo "${privileged_hits}" | grep -v '^templates/concourse/' || true)"
  if [[ -n "${unallowed}" ]]; then
    echo "FAIL: privileged container in templates/ (outside the concourse allowlist):"
    echo "${unallowed}"
    fail=1
  else
    echo "ok: privileged: only in the concourse worker (containerd runtime requires it)"
  fi
else
  echo "ok: no privileged containers in templates/"
fi

# ── Guard 2: no floating :latest/:main images anywhere in templates/
latest_hits="$(grep -rnE "image: [^$]\S*:(latest|main)[[:space:]]*$" templates/ || true)"
if [[ -n "${latest_hits}" ]]; then
  echo "FAIL: floating :latest/:main image in templates/ (render the image from a"
  echo "      script-level *_IMAGE default instead — see ticket improvements-2/17):"
  echo "${latest_hits}"
  fail=1
else
  echo "ok: no floating :latest/:main images in templates/"
fi

# ── Guard 3: no untagged image pulls. An `image:` value without `${`, a `:` tag
# or a `@digest` resolves to `:latest`.
untagged_hits="$(grep -rnE '^[[:space:]]*image:[[:space:]]+"?[A-Za-z0-9][A-Za-z0-9._/-]*"?[[:space:]]*$' templates/ \
  || true)"
if [[ -n "${untagged_hits}" ]]; then
  echo "FAIL: untagged image pull in templates/ (implicitly :latest):"
  echo "${untagged_hits}"
  fail=1
else
  echo "ok: no untagged image pulls in templates/"
fi

# ── Guard 4: every shipped example config must parse with the orchestrator.
# `kwisatz status` / `kwisatz apply` is what a new user runs first, and both example configs
# are the documented starting point — so an example that the orchestrator refuses to read is
# a broken quick start, not a config bug. The CLI path is what we check because that is what
# the operator types; the validation itself is `kwisatz.orchestrator.build_plan`, which
# deploy.py runs too. The VM suite cannot catch this: it feeds the harness config
# (tests/machine-config.test.yml) to the precheck, and the harness itself reads configs with
# jq's `// []`/`// {}`, i.e. it is null-tolerant where deploy.py is not.
for cfg in machine-config.yml.example machine-config-inference.yml.example; do
  if [[ ! -f "${cfg}" ]]; then
    echo "FAIL: ${cfg} missing — the shipped examples are the quick start"
    fail=1
    continue
  fi
  if ! command -v uv &>/dev/null; then
    echo "FAIL: uv not found — guard 4 cannot check that ${cfg} parses"
    echo "      (uv is the CLI's only prerequisite: curl -LsSf https://astral.sh/uv/install.sh | sh)"
    fail=1
    continue
  fi
  if out="$(./kwisatz apply --dry-run --config "${PWD}/${cfg}" 2>&1)"; then
    echo "ok: ${cfg} parses (./kwisatz apply --dry-run)"
  else
    echo "FAIL: ${cfg} does not parse with the orchestrator — every apply/status on it aborts:"
    echo "${out}" | grep -E 'pyinfra error|WARNING|ERROR' | sed 's/^/      /'
    echo "      reproduce: ./kwisatz status --config ${cfg}"
    fail=1
  fi
done

# ── Guard 5: every config key must name a task that exists. deploy.py fails on such a
# key, but only when it is enabled — a key that is *disabled* and points nowhere is a
# silently stale example (the `sync-models` case: the key existed while only
# tasks/sync-models.py did). Both example configs are what users copy, so keep them true.
missing=0
for cfg in machine-config.yml.example machine-config-inference.yml.example; do
  while IFS= read -r key; do
    [[ -n "${key}" ]] || continue
    if [[ ! -f "tasks/${key}.sh" && ! -f "tasks/${key}.py" ]]; then
      echo "      - ${cfg}: ${key}"
      missing=1
    fi
  done < <(yq -r '.scripts | keys[]' "${cfg}" 2>/dev/null || true)
done
if [[ "${missing}" -ne 0 ]]; then
  echo "FAIL: example config keys with no tasks/<name>.sh or tasks/<name>.py (fix the key,"
  echo "      or add the entrypoint — deploy.py will refuse to run them when enabled)"
  fail=1
else
  echo "ok: every example-config key names an existing task entrypoint"
fi

# ── Guard 6: shellcheck over the shell this branch touched.
# Warning severity and above, on the .sh files between `develop` and the working
# tree. Everything about this guard is chosen so it cannot quietly become the
# kind of check that reports nothing: the base is named in the output, the
# severity is named, a missing shellcheck is an environment error rather than an
# `ok`, and when it cannot tell the difference between "clean" and "did not
# run" it says skip.
sc_severity="warning"
sc_bin="${SHELLCHECK:-shellcheck}"
sc_files=""
sc_base=""
sc_base_label=""
if [[ "${LINT_ALL_SHELL:-0}" == "1" ]]; then
  sc_files="$(git ls-files '*.sh' | sort -u)"
  sc_base_label="whole tree (LINT_ALL_SHELL=1)"
else
  sc_base="${LINT_BASE:-}"
  if [[ -z "${sc_base}" ]]; then
    for ref in develop origin/develop upstream/develop; do
      if sc_base="$(git merge-base HEAD "${ref}" 2>/dev/null)" && [[ -n "${sc_base}" ]]; then
        sc_base_label="merge-base with ${ref}"
        break
      fi
      sc_base=""
    done
  else
    sc_base_label="LINT_BASE"
  fi
  if [[ -n "${sc_base}" ]]; then
    # Committed changes, staged changes, and files that are not in git yet: the
    # last of those is the one that would otherwise be checked for the first
    # time after it is merged.
    sc_files="$(
      { git diff --name-only "${sc_base}" -- '*.sh'
        git diff --name-only --cached --diff-filter=ACMR HEAD -- '*.sh'
        git ls-files --others --exclude-standard -- '*.sh'; } 2>/dev/null | sort -u
    )"
  else
    sc_base_label=""
  fi
fi

if [[ -z "${sc_files}" && "${LINT_ALL_SHELL:-0}" != "1" && -z "${sc_base_label:-}" ]]; then
  echo "skip: guard 6 (shellcheck) — nothing to diff against; set LINT_BASE or LINT_ALL_SHELL=1"
elif [[ -z "${sc_files}" ]]; then
  echo "ok: guard 6 (shellcheck) — no .sh changed, nothing to check"
elif ! command -v "${sc_bin}" >/dev/null 2>&1; then
  echo "FAIL: guard 6 cannot run — shellcheck is not installed and there are"
  echo "      ${sc_files//$'\n'/ } .sh files to check (apt install shellcheck)"
  echo "      A missing linter is an environment error, not a reason to report ok."
  exit 2
else
  sc_bad=0
  sc_checked=0
  sc_report=""
  while IFS= read -r f; do
    [[ -n "${f}" && -f "${f}" ]] || continue
    sc_checked=$((sc_checked + 1))
    # `|| true`: shellcheck exits 1 when it finds something, and that finding is
    # the whole answer this guard is after, not an error to die on.
    sc_out="$(${sc_bin} --severity="${sc_severity}" -f gcc "${f}" 2>&1 || true)"
    if [[ -n "${sc_out}" ]]; then
      sc_bad=1
      sc_count="$(printf '%s\n' "${sc_out}" | grep -c 'SC[0-9]\+\|^Error' || true)"
      sc_report+="  ${f} (${sc_count} finding(s)):"$'\n'
      sc_report+="$(printf '%s\n' "${sc_out}" | sed '/^$/d;s/^/      /')"$'\n'
    fi
  done <<<"${sc_files}"
  if [[ "${sc_bad}" -ne 0 ]]; then
    echo "FAIL: guard 6 — shellcheck >= ${sc_severity} on ${sc_checked} changed .sh file(s)"
    echo "      (base: ${sc_base_label})"
    printf '%s' "${sc_report}"
    echo "      Fix the finding, or keep it deliberately with an inline"
    echo "      '# shellcheck disable=SC…' plus a line saying why."
    fail=1
  else
    echo "ok: guard 6 (shellcheck ${sc_severity}+) — ${sc_checked} changed .sh file(s) clean (base: ${sc_base_label})"
  fi
fi

if [[ "${fail}" -ne 0 ]]; then
  echo "lint guards: FAIL"
  exit 1
fi
echo "lint guards: PASS"
