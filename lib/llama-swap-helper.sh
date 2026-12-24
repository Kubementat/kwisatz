#!/usr/bin/env bash
# shellcheck shell=bash
# =============================================================================
# lib/llama-swap-helper.sh — the reusable llama-swap procedures (smoke test,
#   config-write probe, healthCheckTimeout raise, health poll, sync,
#   up-and-listing gate, sibling-port collision check)
# =============================================================================
#
# PURPOSE:
#   One implementation of "does this model actually answer through
#   llama-swap", for every task that puts an LLM behind llama-swap. The shape
#   is what lib/strix-halo-helper.sh and lib/tensorfold-helper.sh grew and
#   converged on independently (each review had to be applied to both until
#   this file existed):
#
#     (1) auth gate   — a cheap GET /v1/models, authenticated, distinguishes
#         "the proxy rejects me" from "the model is slow to load". /health
#         answers 200 unauthenticated even when apiKeys rejects everything
#         else (verified against live llama-swap), and GET
#         /v1/chat/completions answers 405 before the key check, so neither
#         can tell the two apart; /v1/models reads the truth.
#     (2) background trigger — the first request through llama-swap IS the
#         model load and can hold a connection for minutes. A synchronous
#         trigger would make a hung proxy and a slow load one indistinguishable
#         message, so the request runs in the background while we watch.
#     (3) readiness poll — llama-swap's /running (authenticated) is the normal
#         signal; an engine endpoint passed as <engine-port> is polled too,
#         asking its /v1/models for exactly this model id, because some
#         engines bind their port before the weights are resident and a
#         /health/TCP probe goes green mid-load.
#     (4) bounded assert — retry a chat completion until the response carries
#         a non-empty assistant message or the deadline passes. A response
#         that arrived before the load finished is the wrong moment, not a
#         failure; a 200 with empty choices is a real failure.
#
# USAGE:
#   source "${SCRIPT_DIR}/../lib/helpers.sh"          # general library, first
#   source "${SCRIPT_DIR}/../lib/llama-swap-helper.sh"
#
#   kw_llama_swap_smoke <model> <proxy-url> <timeout-s> [<engine-port>] [<request-body>]
#       returns 0  the model answered through llama-swap
#       returns 1  no answer within <timeout>  (KW_SMOKE_LOADED says what was
#                seen; the caller prints its own diagnosis — the wording is
#                per-task, the procedure is not)
#       returns 2  the auth gate fired: apiKeys and no usable key. The fix-it
#                message is already printed; the caller must not re-diagnose.
#
#   The core prints no verdict. It sets:
#     KW_SMOKE_LOADED  1 when /running or the engine endpoint reported the
#                      model loaded, or the trigger request returned by itself
#     KW_SMOKE_JSON    the last response body seen
#     KW_SMOKE_BODY    the request body that was sent
#
#   Building blocks, public for one-off probes outside a smoke test:
#     kw_llama_swap_curl      <curl args>        bearer header when one exists
#     kw_llama_swap_answers   <json>             non-empty assistant message
#     kw_llama_swap_smoke_body <model>           the standard 32-token request
#
#   Config & sync chores (see the section below the smoke test), all returning
#   0/1 and printing via err_msg so the stack wrappers decide whether the
#   failure continues or exits:
#     kw_llama_swap_config_writable     <config-file>
#     kw_llama_swap_raise_health_timeout <config-file> <secs>
#     kw_llama_swap_wait_health         <url> <timeout>
#     kw_llama_swap_sync  <config-file> <port> <container> <sync-script>
#
#   Gates & cross-checks (see their own section further below):
#     kw_llama_swap_lists_model         <json> <model>   jq id-membership
#     kw_llama_swap_require_up          <model> <url> <timeout> [<install-hint>]
#     kw_llama_swap_sibling_port_warning <port> <template> <env-file>...
#     kw_env_value                      <file> <key>     quote-stripping reader
#
# AUTH:
#   LLAMA_SWAP_API_KEY wins; otherwise the first apiKeys entry of
#   ${LLAMA_SWAP_CONFIG:-${LLAMA_SWAP_DIR:-/srv/llama-swap}/config/config.yaml}.
#   The key travels in a header only — never printed, never substituted into
#   a generated file. A box without apiKeys gets plain curl.
#
# NOTES:
#   - Sourced, never executed. All definitions are guarded so re-sourcing is
#     safe and a task-local override of a function is not overwritten.
#   - Depends on lib/helpers.sh: step/info/success/warn, err_msg, mktempfile.
# =============================================================================

if ! declare -F kw_llama_swap_auth > /dev/null 2>&1; then
  # Resolve the bearer once per run into KW_LLAMA_SWAP_AUTH_ARGS.
  kw_llama_swap_auth() {
    local key="${LLAMA_SWAP_API_KEY:-}"
    if [[ -z "$key" ]]; then
      local cfg="${LLAMA_SWAP_CONFIG:-${LLAMA_SWAP_DIR:-/srv/llama-swap}/config/config.yaml}"
      if [[ -r "$cfg" ]] && command -v python3 >/dev/null 2>&1; then
        key="$(python3 - "$cfg" 2>/dev/null <<'PY' || true
import sys
import yaml

try:
    with open(sys.argv[1]) as f:
        cfg = yaml.safe_load(f) or {}
except Exception:
    sys.exit(0)
keys = cfg.get("apiKeys") or []
print(keys[0] if keys else "")
PY
)"
      fi
    fi
    KW_LLAMA_SWAP_AUTH_ARGS=()
    [[ -n "$key" ]] && KW_LLAMA_SWAP_AUTH_ARGS=(-H "Authorization: Bearer ${key}")
    KW_LLAMA_SWAP_AUTH_DONE=1
    return 0
  }
fi

if ! declare -F kw_llama_swap_curl > /dev/null 2>&1; then
  # curl with the proxy's key attached when it has one. The header arguments
  # go first so the caller's own flags stay readable.
  kw_llama_swap_curl() {
    [[ -n "${KW_LLAMA_SWAP_AUTH_DONE:-}" ]] || kw_llama_swap_auth
    curl ${KW_LLAMA_SWAP_AUTH_ARGS[@]+"${KW_LLAMA_SWAP_AUTH_ARGS[@]}"} "$@"
  }
fi

if ! declare -F kw_llama_swap_answers > /dev/null 2>&1; then
  # True when the response carries a non-empty assistant message. Checking the
  # payload and not just the HTTP status is the point: 200 with empty choices
  # is a real thing that happens to a container that is running and broken.
  kw_llama_swap_answers() {
    local json="${1:-}"
    [[ -n "$json" ]] || return 1
    if command -v jq >/dev/null 2>&1; then
      local content
      content="$(jq -r '.choices[0].message.content // empty' <<<"$json" 2>/dev/null)" || return 1
      [[ -n "$content" ]]
      return
    fi
    printf '%s' "$json" | python3 -c 'import json, sys
try:
    r = json.load(sys.stdin)
    c = r["choices"][0]["message"].get("content") or ""
except Exception:
    sys.exit(1)
sys.exit(0 if c.strip() else 1)' 2>/dev/null
  }
fi

if ! declare -F kw_llama_swap_smoke_body > /dev/null 2>&1; then
  # The standard smoke request. Three details, all load-bearing:
  #   enable_thinking: false — with the engine's default thinking mode the
  #     think block would eat the small token budget and leave
  #     message.content empty, failing the check.
  #   temperature 0 — greedy, so the answer does not depend on a sampler the
  #     engine might not have agreed to.
  #   32 tokens on "Reply with OK." — big enough to prove the whole path,
  #     small enough that no long-context bug can be involved.
  #   Engines that reject chat_template_kwargs outright do not get this body:
  #   the Mistral tokenizers answer 400 "chat_template is not supported for
  #   Mistral tokenizers", and their thinking cannot be switched off (Mistral
  #   5 knows reasoning_effort low|high|max, never none). kw_llama_swap_smoke
  #   takes the whole request as its optional fifth argument for exactly that;
  #   see the spark-e32 row of tasks/setup-mistral5-nano.sh.
  kw_llama_swap_smoke_body() {
    printf '{"model":"%s","max_tokens":32,"temperature":0,"chat_template_kwargs":{"enable_thinking":false},"messages":[{"role":"user","content":"Reply with OK."}]}' "$1"
  }
fi

if ! declare -F kw_llama_swap_smoke > /dev/null 2>&1; then
  kw_llama_swap_smoke() {
    local model="$1"
    local proxy_url="$2"
    local timeout="${3:-600}"
    local engine_port="${4:-}"
    local request_body="${5:-}"
    KW_SMOKE_LOADED=0
    KW_SMOKE_JSON=""
    KW_SMOKE_BODY="${request_body:-$(kw_llama_swap_smoke_body "$model")}"

    # (1) Auth gate. /health is exempt from apiKeys, so "the proxy is
    # reachable" stays green while every request that would load the model
    # is being rejected. Distinguish that now, on the first cheap probe.
    local code
    code="$(kw_llama_swap_curl -s -o /dev/null -w '%{http_code}' --max-time 10 \
      "${proxy_url}/v1/models" 2>/dev/null || true)"
    if [[ "$code" == "401" || "$code" == "403" ]]; then
      err_msg "llama-swap answered HTTP ${code} on ${proxy_url}/v1/models: it is configured"
      err_msg "with apiKeys and this run has no key to send, so no request — including the"
      err_msg "one that would load the model — has been accepted. Run the task once with:"
      err_msg "  LLAMA_SWAP_API_KEY=<the key in ${LLAMA_SWAP_CONFIG:-${LLAMA_SWAP_DIR:-/srv/llama-swap}/config/config.yaml}> $0"
      return 2
    fi

    local body="$KW_SMOKE_BODY"
    local deadline=$(( $(date +%s) + timeout ))

    # (2) Trigger the load without waiting for it.
    local trigger trigger_pid
    trigger="$(mktempfile smoke-trigger.json)"
    kw_llama_swap_curl -s --max-time $((timeout + 120)) \
      -H 'Content-Type: application/json' -d "$body" \
      "${proxy_url}/v1/chat/completions" >"$trigger" 2>/dev/null &
    trigger_pid=$!

    # (3) Who says it is loaded — the proxy's /running, or the engine's own
    # readiness answer? The engine endpoint is probed plain (no apiKeys
    # between us and the engine) and must list THIS id: "a model is up" is
    # not the question. If the trigger came back by itself — answered, or
    # failed fast — its response is the evidence, waiting is not information.
    local body_resp
    while (($(date +%s) < deadline)); do
      if kw_llama_swap_curl -sf --max-time 15 "${proxy_url}/running" 2>/dev/null |
        grep -qF "$model"; then
        KW_SMOKE_LOADED=1
        break
      fi
      if [[ -n "$engine_port" ]] &&
        body_resp="$(curl -sf --max-time 10 "http://127.0.0.1:${engine_port}/v1/models" 2>/dev/null)" &&
        kw_llama_swap_lists_model "$body_resp" "$model"; then
        KW_SMOKE_LOADED=1
        break
      fi
      if ! kill -0 "$trigger_pid" 2>/dev/null; then
        KW_SMOKE_LOADED=1
        break
      fi
      sleep 10
    done
    if [[ "$KW_SMOKE_LOADED" != "1" ]]; then
      warn "Nothing reported ${model} as loaded within ${timeout}s — asking it anyway"
    fi

    # (4) The assert. Retry until the deadline: a response that arrived
    # before the load finished is not a failure, it is the wrong moment.
    while :; do
      if [[ -s "$trigger" ]]; then
        KW_SMOKE_JSON="$(cat "$trigger" 2>/dev/null || true)"
        if kw_llama_swap_answers "$KW_SMOKE_JSON"; then
          break
        fi
      fi
      if (($(date +%s) >= deadline)); then
        break
      fi
      KW_SMOKE_JSON="$(kw_llama_swap_curl -sf --max-time 120 \
        -H 'Content-Type: application/json' -d "$body" \
        "${proxy_url}/v1/chat/completions" 2>/dev/null || true)"
      if kw_llama_swap_answers "$KW_SMOKE_JSON"; then
        break
      fi
      sleep 5
    done

    kill "$trigger_pid" 2>/dev/null || true
    wait "$trigger_pid" 2>/dev/null || true
    rm -f -- "$trigger"

    if kw_llama_swap_answers "$KW_SMOKE_JSON"; then
      return 0
    fi
    return 1
  }
fi

# =============================================================================
# CONFIG WRITE & SYNC — extracted from lib/strix-halo-helper.sh and
# lib/tensorfold-helper.sh
# =============================================================================
#
#   The three llama-swap chores both stacks run identically: the probe
#   "will anything be able to write config.yaml", the raise of its
#   healthCheckTimeout, and the sync/restart discipline that follows. The
#   strix implementations were the more sophisticated of the two (the
#   tensorfold copies say so at the copy site: "deliberately the same
#   contract"), so they are the base here.
#
#   All four functions return 0/1 and speak through err_msg — never error —
#   so the stack wrappers decide whether a failure continues the run or
#   exits it.
# =============================================================================

if ! declare -F kw_llama_swap_config_writable > /dev/null 2>&1; then
  # kw_llama_swap_config_writable <config_file>
  #   Read-only probe: will the sync that runs AFTER the downloads be able to
  #   write llama-swap's config.yaml? The expensive part of either stack's run
  #   is the weight pull, so the answer is needed before it, not after it.
  #
  #   Contract, deliberately the same one sync_models/llama_swap.py's pre-flight
  #   applies, so the probe's verdict and the later action's verdict cannot
  #   disagree: PASS when the file is missing, or when either the file or its
  #   directory is writable. Both writers REPLACE the file (mktemp in the parent
  #   dir + os.replace), so directory write access alone is enough, and a cold
  #   install must not be blocked over a file that does not exist yet.
  kw_llama_swap_config_writable() {
    local config_file="${1:?kw_llama_swap_config_writable: no config file}"
    local dir
    dir="$(dirname "$config_file")"
    if [[ ! -e "$config_file" ]]; then
      if [[ ! -d "$dir" ]]; then
        warn "No ${dir} yet — llama-swap is not configured, so there is no config to make writable."
      fi
      return 0
    fi
    if [[ -w "$config_file" || -w "$dir" ]]; then
      return 0
    fi
    err_msg "llama-swap config not writable: ${config_file} — one re-run of tasks/setup-llama-swap.sh converges its ownership (that file belongs to the user running the sync), or fix it by hand and re-run: sudo chown $(id -un):$(id -gn) ${config_file}. Nothing has been downloaded yet: the weights are still upstream, which is the only reason this is cheap to say."
  }
fi

if ! declare -F kw_llama_swap_raise_health_timeout > /dev/null 2>&1; then
  # kw_llama_swap_raise_health_timeout <config_file> <seconds>
  #   A ~95 GB first load does not fit in llama-swap's 120 s default, and it
  #   would get its container killed mid-read and report that as a startup
  #   failure. healthCheckTimeout is a GLOBAL key (llama-swap overwrites every
  #   per-model value with it), so this raises the top-level key and nothing else.
  #
  #   Targeted textual edit rather than a YAML round-trip: config.yaml carries
  #   ~250 lines of comments documenting every other option, and a round-trip
  #   would silently throw them away.
  #
  #   Sets KW_HEALTH_TIMEOUT_BUMPED=1 when the file changed, so the sync below
  #   knows to force the restart that loads the new value. The stack wrappers
  #   copy it back into their own *_HEALTH_TIMEOUT_BUMPED globals.
  kw_llama_swap_raise_health_timeout() {
    local config_file="$1" need="${2:?kw_llama_swap_raise_health_timeout: no seconds}"
    KW_HEALTH_TIMEOUT_BUMPED=0
    step "Ensuring llama-swap healthCheckTimeout >= ${need}s"
    if [[ ! -f "$config_file" ]]; then
      info "No ${config_file} yet — nothing to raise (run tasks/setup-llama-swap.sh first)."
      return 0
    fi

    if [[ ! -w "$config_file" && ! -w "$(dirname "$config_file")" ]]; then
      err_msg "llama-swap config not writable: ${config_file} — fix ownership/permissions or run as a user with write access, then re-run. Nothing else in ${config_file} was touched."
      return 1
    fi

    # Column 0 is what makes it the global key — an indented occurrence lives
    # inside a model mapping and is not this setting.
    local cur
    cur="$(sed -n 's/^healthCheckTimeout:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$config_file" | tail -1)"
    # Missing key => llama-swap's own default (120 s), not the template's 500.
    cur="${cur:-120}"
    if ((cur >= need)); then
      info "healthCheckTimeout already ${cur} >= ${need} (global key)."
      return 0
    fi

    local tmp
    tmp="$(mktempfile config.yaml)"
    sed -E "s/^healthCheckTimeout:.*/healthCheckTimeout: ${need}/" "$config_file" >"$tmp" \
      || {
      err_msg "could not read ${config_file} — apply the change by hand: sudo sed -i 's/^healthCheckTimeout:.*/healthCheckTimeout: ${need}/' ${config_file}"
      rm -f -- "$tmp"
      return 1
    }
    if ! grep -q "^healthCheckTimeout:" "$tmp"; then
      printf '\nhealthCheckTimeout: %s\n' "$need" >>"$tmp"
    fi
    # Mode 600, not 644: this rewrite is the one moment a task touches
    # config.yaml outside the installer, and 644 would leave a file that can
    # carry apiKeys world-readable afterwards. Ownership travels with the
    # installer's rule (the invoking user); see tasks/setup-llama-swap.sh.
    if ! install -m 600 -o "$(id -un)" -g "$(id -gn)" "$tmp" "$config_file" 2>/dev/null \
      && ! sudo install -m 600 -o "$(id -un)" -g "$(id -gn)" "$tmp" "$config_file"; then
      err_msg "cannot update ${config_file} — apply it by hand and re-run: sudo sed -i 's/^healthCheckTimeout:.*/healthCheckTimeout: ${need}/' ${config_file}"
      rm -f -- "$tmp"
      return 1
    fi
    rm -f -- "$tmp"
    KW_HEALTH_TIMEOUT_BUMPED=1
    info "healthCheckTimeout raised ${cur} -> ${need} (global key; comments in ${config_file} preserved)."
  }
fi

if ! declare -F kw_llama_swap_wait_health > /dev/null 2>&1; then
  # kw_llama_swap_wait_health <url> <timeout-s>
  #   Bounded /health poll: every 2 s, curl -sf --max-time 5 against <url>
  #   until <timeout> seconds elapse. Returns 1 on expiry.
  #
  #   This is the primitive the sync restart-wait below uses — the loop
  #   appeared identically inside both *_sync_llama_swap functions — and any
  #   future gate that must prove a restarted llama-swap answers again.
  kw_llama_swap_wait_health() {
    local url="$1" timeout="${2:-60}"
    local deadline=$(( $(date +%s) + timeout ))
    until curl -sf --max-time 5 "$url" >/dev/null 2>&1; do
      (( $(date +%s) < deadline )) \
        || {
        err_msg "no answer from ${url} within ${timeout}s — check: systemctl status llama-swap; journalctl -u llama-swap -n 50"
        return 1
      }
      sleep 2
    done
    return 0
  }
fi

if ! declare -F kw_llama_swap_sync > /dev/null 2>&1; then
  # kw_llama_swap_sync <config_file> <llama_swap_port> <container> <sync_script>
  #   Merge models.yml into config.yaml and restart only when something changed.
  #
  #   This discipline is the whole reason the function exists: llama-swap is a
  #   live queue, and a restart drops every loaded model and every waiting
  #   request. Unchanged therefore means untouched — no restart, no health poll.
  #
  #   The hash before/after the sync is what makes the healthTimeout raise
  #   reliable: sync-models.py restarts only when it has something to write, so
  #   when the raise edited the file but the merge did not, the raised value is
  #   never loaded unless this function forces the restart itself.
  #
  #   <sync_script> is the tasks/sync-models.py the stack actually runs;
  #   <port> is used only for the restart's health URL.
  kw_llama_swap_sync() {
    local config_file="$1" port="$2" container="${3:-}" sync_script="$4"
    step "Syncing llama-swap (tasks/sync-models.py)"
    local before="" after
    if [[ -f "$config_file" ]]; then
      before="$(sha256sum "$config_file" 2>/dev/null | cut -d' ' -f1)"
    fi
    if ! python3 "$sync_script"; then
      err_msg "sync-models.py failed — check ${config_file} and re-run."
      return 1
    fi

    if [[ "${KW_HEALTH_TIMEOUT_BUMPED:-0}" == "1" && -n "$before" && -f "$config_file" ]]; then
      after="$(sha256sum "$config_file" 2>/dev/null | cut -d' ' -f1)"
      if [[ "$before" == "$after" ]]; then
        info "The raise changed config.yaml but sync-models.py found nothing to write — restarting llama-swap so the new healthCheckTimeout is loaded."
        warn "llama-swap restarts now. If ${container:-the model container} was running, remove it before the next load: docker rm -f ${container:-<container>}"
        sudo systemctl restart llama-swap \
          || {
          err_msg "could not restart llama-swap — run: sudo systemctl restart llama-swap (and re-run this script)."
          return 1
        }
        kw_llama_swap_wait_health "http://127.0.0.1:${port}/health" 60 || return 1
      fi
    fi
    KW_HEALTH_TIMEOUT_BUMPED=0
    success "llama-swap in sync."
    return 0
  }
fi

# =============================================================================
# GATES & CROSS-CHECKS — extracted from lib/strix-halo-helper.sh and
# lib/tensorfold-helper.sh
# =============================================================================
#
#   The remaining llama-swap procedures both stacks run: "is the proxy
#   reachable and does it list this model" (the --skip-smoke gate), and
#   "does a sibling stack claim this port". The strix implementations are
#   again the base — the tensorfold copies diverged only in wording, and
#   where the tensorfold gate polled while strix's probed once, polling
#   with a bounded timeout is the union of both. Same contract as above:
#   err_msg + return, the stack wrappers decide exit-vs-continue.
# =============================================================================

if ! declare -F kw_llama_swap_lists_model > /dev/null 2>&1; then
  # kw_llama_swap_lists_model <json> <model>
  #   True when the model id appears in an OpenAI-style /v1/models listing:
  #   exact membership in .data[].id, not a substring of the raw body — a
  #   grep can be satisfied by the wrong model's id sitting in the same
  #   response. jq is required here and at every call site already.
  kw_llama_swap_lists_model() {
    jq -e --arg m "$2" '[.data[]?.id] | index($m)' <<<"${1:-}" >/dev/null 2>&1
  }
fi

if ! declare -F kw_env_value > /dev/null 2>&1; then
  # kw_env_value <file> <key>
  #   Quote-stripping reader for stack .env files — a superset of
  #   helpers.sh's env_file_get, not a replacement: that one answers
  #   "what is after the =" for any file, this one adds the two things
  #   the service .env format needs. Values are double-quoted (the file
  #   the service .env format needs. Values are double-quoted (the file
  #   is sourced, so `KEY=a b` without quotes would run `b` as a command),
  #   and `export` may prefix the key; a reader that strips neither
  #   compares `"qwen38-27b-gufo"` against `qwen38-27b-gufo` and concludes
  #   they are different things — which is exactly how a port collision
  #   check reads a false negative. (The strix original only handled the
  #   export form in its key-presence test; this reader handles it too,
  #   which keeps the documented promise honest.)
  kw_env_value() {
    local file="$1" key="$2"
    [[ -f "$file" ]] || return 1
    local value
    value="$(sed -n "s/^[[:space:]]*\(export[[:space:]]\+\)\{0,1\}${key}[[:space:]]*=[[:space:]]*//p" "$file" | tail -n1)"
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    if [[ "$value" == \"*\" || "$value" == \'*\' ]]; then
      value="${value:1:${#value} - 2}"
    fi
    printf '%s\n' "$value"
  }
fi

if ! declare -F kw_llama_swap_require_up > /dev/null 2>&1; then
  # kw_llama_swap_require_up <model> <url> <timeout> [<install-hint>]
  #   The gate behind --skip-smoke: the run may not claim health with
  #   nothing proven, so llama-swap is bounded-polled on /health and, if
  #   <model> is non-empty, its /v1/models listing must contain the id.
  #
  #   Three states, not two — "not reachable" is not one state and the
  #   fix differs completely: nothing listens (install it, or start it),
  #   the port is open but /health is dead (check the logs), healthy but
  #   not listing this model (the sync did not land). The middle state is
  #   what the ss probe buys: the port is parsed from the url's :port
  #   part, defaulting to 8080 (llama-swap's default) when the url is
  #   scheme+host only.
  #
  #   Polling rather than one probe: strix's original probed once, the
  #   tensorfold copy bounded-polled, and both are right at different
  #   moments of a deploy — a llama-swap that was just restarted needs a
  #   moment, one that is down needs the diagnosis, and <timeout> covers
  #   both. The catalog half is served from config.yaml, so it must list
  #   the id even when the model is not loaded.
  kw_llama_swap_require_up() {
    local model="$1"
    local url="${2:?kw_llama_swap_require_up: no url}"
    local timeout="${3:-5}"
    local install_hint="${4:-}"
    local hp="${url#*://}"; hp="${hp%%/*}"
    local port="${hp##*:}"
    [[ "$port" =~ ^[0-9]+$ ]] || port=8080

    if ! kw_llama_swap_wait_health "${url}/health" "$timeout"; then
      # ss's address column puts the port last, so a bare ":${port}"
      # grep — what both stacks used — matches every :PORTx service AND
      # the [::1] loopback address itself: both stacks could report
      # "port open but /health dead" for a service that is simply not
      # running. The port must be followed by whitespace (end of the
      # address field) to be the port that is actually listening.
      if ss -tlnp 2>/dev/null | grep -qE ":${port}([[:space:]]|$)"; then
        err_msg "llama-swap port ${port} is open but /health is not answering."
        err_msg "Check: journalctl -u llama-swap --no-pager -n 50"
        return 1
      fi
      err_msg "llama-swap is not running (nothing listens on port ${port})."
      [[ -n "$install_hint" ]] && err_msg "Install it first:  ${install_hint}"
      return 1
    fi
    info "llama-swap is reachable (${url}/health)"
    if [[ -n "$model" ]]; then
      local body
      if body="$(kw_llama_swap_curl -sf --max-time 5 "${url}/v1/models" 2>/dev/null)" \
        && kw_llama_swap_lists_model "$body" "$model"; then
        info "llama-swap lists ${model}"
      else
        err_msg "llama-swap is healthy but does not list ${model} in ${url}/v1/models."
        err_msg "The entry did not make it into config.yaml — re-run and check the sync output, or:"
        err_msg "  grep -n '${model}' ${LLAMA_SWAP_DIR:-/srv/llama-swap}/config/config.yaml"
        return 1
      fi
    fi
    return 0
  }
fi

if ! declare -F kw_llama_swap_sibling_port_warning > /dev/null 2>&1; then
  # kw_llama_swap_sibling_port_warning <port> <template> <env_file>...
  #   The shared loop of both stacks' collision warnings: every stack here
  #   binds a fixed host-network port, the usual pairs (8901/8902, 8888/
  #   8889) are only conventions, and a collision surfaces at first load,
  #   when both containers try to bind — after the operator has already
  #   waited through two model loads to notice. Never fatal, because
  #   re-setting a port is the operator's business; saying it once, at
  #   install time, is the point.
  #
  #   <template> is the stack's own sentence, printed with printf against
  #   the environment: first %s the colliding sibling's env file, second
  #   %s the port. The reader is kw_env_value, so a sibling that
  #   deliberately re-set its port is honoured and a quoted value
  #   compares unquoted.
  kw_llama_swap_sibling_port_warning() {
    local port="$1" template="$2"
    shift 2
    local env_file peer
    for env_file in "$@"; do
      [[ -f "$env_file" ]] || continue
      peer="$(kw_env_value "$env_file" PORT || true)"
      if [[ "$peer" == "$port" ]]; then
        # shellcheck disable=SC2059  # <template> IS the format string, filled by the stack wrapper
        warn "$(printf "$template" "$env_file" "$port")"
      fi
    done
    return 0
  }
fi
