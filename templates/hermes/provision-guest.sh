#!/usr/bin/env bash
# =============================================================================
# provision-guest.sh — Install and converge Hermes Agent inside the Hermes VM
# =============================================================================
#
# Copied into the guest and executed over SSH by tasks/setup-hermes.sh, as the
# guest's cloud user (non-root, passwordless sudo). Not meant to run on the
# host. Idempotent: safe to re-run.
#
# The unit files it installs are expected next to this script (copied by the
# host): hermes-backup.service, hermes-backup.timer, hermes-serve.service.
#
# Environment (set by tasks/setup-hermes.sh):
#   HERMES_COMMIT      - hermes-agent commit to install (required)
#   HERMES_SERVE       - "true" to run `hermes serve` (default: false)
#   HERMES_SERVE_PORT  - port of `hermes serve` (default: 9119)
#   HERMES_LLM_BASE_URL / HERMES_LLM_MODEL / HERMES_LLM_API_KEY
#                      - optional: wire the main model to an OpenAI-compatible
#                         endpoint (llama-swap / vLLM / llama.cpp-server)
#   HERMES_COMPUTER_USE - "true" to converge Computer Use (default: false;
#                         false removes nothing)
#   HERMES_CUA_DRIVER_VERSION / HERMES_CUA_DRIVER_COMMIT
#                      - cua-driver release x.y.z and the trycua/cua commit
#                         whose installer scripts install it (required with
#                         HERMES_COMPUTER_USE=true)
#   WAIT_TIMEOUT       - max seconds to wait for a service (default: 180)
#
# Secrets: nothing secret is rendered into files. Dashboard credentials are
# generated here, and the HERMES_LLM_API_KEY (if given) is stored, in
# ~/.hermes/.env (mode 600) — both are read back before writing and never
# printed, and neither is ever written into config.yaml.
# =============================================================================

set -euo pipefail

: "${HERMES_COMMIT:?HERMES_COMMIT is required}"
HERMES_SERVE="${HERMES_SERVE:-false}"
HERMES_SERVE_PORT="${HERMES_SERVE_PORT:-9119}"
HERMES_LLM_BASE_URL="${HERMES_LLM_BASE_URL:-}"
HERMES_LLM_MODEL="${HERMES_LLM_MODEL:-}"
HERMES_LLM_API_KEY="${HERMES_LLM_API_KEY:-}"
HERMES_COMPUTER_USE="${HERMES_COMPUTER_USE:-false}"
HERMES_CUA_DRIVER_VERSION="${HERMES_CUA_DRIVER_VERSION:-}"
HERMES_CUA_DRIVER_COMMIT="${HERMES_CUA_DRIVER_COMMIT:-}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-180}"

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"
HERMES_HOME="${HOME}/.hermes"
INSTALL_DIR="${HERMES_HOME}/hermes-agent"
ENV_FILE="${HERMES_HOME}/.env"
UNIT_DIR="${HOME}/.config/systemd/user"
# Installer taken from the pinned commit itself, so its content is pinned too.
INSTALLER_URL="https://raw.githubusercontent.com/NousResearch/hermes-agent/${HERMES_COMMIT}/scripts/install.sh"

export PATH="${HOME}/.local/bin:${PATH}"
XDG_RUNTIME_DIR="/run/user/$(id -u)"
export XDG_RUNTIME_DIR

log()  { echo "[hermes-guest] $*"; }
fail() { echo "[hermes-guest] ERROR: $*" >&2; exit 1; }

# wait_active <unit> — bounded wait until a user unit is active, then make sure
# it is still active a few seconds later (catches an immediate crash loop).
wait_active() {
  local unit="$1" waited=0
  until systemctl --user is-active --quiet "${unit}"; do
    if (( waited >= WAIT_TIMEOUT )); then
      systemctl --user status "${unit}" --no-pager -n 30 || true
      fail "${unit} is not active after ${WAIT_TIMEOUT}s"
    fi
    sleep 3; waited=$(( waited + 3 ))
  done
  sleep 5
  if ! systemctl --user is-active --quiet "${unit}"; then
    systemctl --user status "${unit}" --no-pager -n 30 || true
    fail "${unit} started but did not stay active"
  fi
  log "${unit} is active"
}

# missing_packages <pkg>... — prints the packages that are not installed.
missing_packages() {
  local pkg
  for pkg in "$@"; do
    dpkg-query -W -f='${db:Status-Status}' "${pkg}" 2>/dev/null | grep -qx installed || echo "${pkg}"
  done
}

# install_unit <file> — install a user unit; prints "changed" when it differs.
install_unit() {
  local src="${HERE}/$1" dest="${UNIT_DIR}/$1"
  [[ -f "${src}" ]] || fail "unit file missing next to provision-guest.sh: $1"
  if ! cmp -s "${src}" "${dest}" 2>/dev/null; then
    install -D -m 0644 "${src}" "${dest}"
    echo "changed"
  fi
}

# ---------------------------------------------------------------------------
# 1. Base system
# ---------------------------------------------------------------------------
if command -v cloud-init &>/dev/null; then
  log "Waiting for cloud-init to finish"
  cloud-init status --wait >/dev/null 2>&1 || true
fi

for mnt in /workspace /mnt/backups; do
  mountpoint -q "${mnt}" \
    || fail "${mnt} is not mounted — the VM was created without its host shares (see setup-hermes.sh --help)"
done

mapfile -t missing < <(missing_packages git curl ca-certificates build-essential openssl)
if (( ${#missing[@]} > 0 )); then
  log "Installing apt packages: ${missing[*]}"
  sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${missing[@]}"
fi

# ---------------------------------------------------------------------------
# 2. Hermes Agent at the pinned commit
# ---------------------------------------------------------------------------
current_commit="$(git -C "${INSTALL_DIR}" rev-parse HEAD 2>/dev/null || true)"
installer_ran=false
if [[ "${current_commit}" == "${HERMES_COMMIT}" ]] && command -v hermes &>/dev/null; then
  log "Hermes Agent already at pinned commit ${HERMES_COMMIT} — skipping the installer"
else
  log "Installing Hermes Agent at commit ${HERMES_COMMIT} (currently: ${current_commit:-not installed})"
  installer="$(mktemp --suffix=.install.sh)"
  curl -fsSL "${INSTALLER_URL}" -o "${installer}" || fail "download failed: ${INSTALLER_URL}"
  log "Installer sha256=$(sha256sum "${installer}" | cut -d' ' -f1)"
  # --skip-computer-use always: without it the installer fetches the newest
  # cua-driver from trycua/cua main. Step 6 installs the pinned one (opt-in).
  bash "${installer}" --non-interactive --skip-computer-use --commit "${HERMES_COMMIT}" \
    || fail "Hermes installer failed — see ${HERMES_HOME}/logs/install.log"
  rm -f "${installer}"
  installer_ran=true
  current_commit="$(git -C "${INSTALL_DIR}" rev-parse HEAD 2>/dev/null || true)"
  [[ "${current_commit}" == "${HERMES_COMMIT}" ]] \
    || fail "installer finished but ${INSTALL_DIR} is at '${current_commit}', expected ${HERMES_COMMIT}"
fi
command -v hermes &>/dev/null || fail "hermes command not found in ${HOME}/.local/bin after install"
log "hermes version: $(hermes --version 2>&1 | head -n1)"

# ---------------------------------------------------------------------------
# 3. systemd user session (linger) + daily backup timer
# ---------------------------------------------------------------------------
if [[ "$(loginctl show-user "${USER}" -p Linger --value 2>/dev/null)" != "yes" ]]; then
  log "Enabling linger for ${USER}"
  sudo loginctl enable-linger "${USER}"
fi
waited=0
until systemctl --user show-environment &>/dev/null; do
  (( waited >= 30 )) && fail "systemd user manager for ${USER} is not reachable"
  sleep 2; waited=$(( waited + 2 ))
done

backup_service_changed="$(install_unit hermes-backup.service)"
backup_timer_changed="$(install_unit hermes-backup.timer)"
if [[ -n "${backup_service_changed}${backup_timer_changed}" ]]; then
  systemctl --user daemon-reload
fi
systemctl --user enable --now hermes-backup.timer
systemctl --user is-active --quiet hermes-backup.timer || fail "hermes-backup.timer is not active"
log "hermes-backup.timer is active (daily, archives in /mnt/backups)"

# ---------------------------------------------------------------------------
# 4. Diagnostics (informational: an unconfigured install reports problems)
# ---------------------------------------------------------------------------
log "Running hermes doctor"
hermes doctor </dev/null || log "hermes doctor reported problems (see output above)"

# ---------------------------------------------------------------------------
# 5. OpenAI-compatible local endpoint (opt-in): llama-swap / vLLM / llama.cpp
#    servers etc. The provider switch is deliberate — HERMES_LLM_* is the
#    source of truth for every re-run. The API key is only appended when the
#    env file has none; re-runs never rotate it.
# ---------------------------------------------------------------------------
llm_configured=false
if [[ -n "${HERMES_LLM_BASE_URL}" ]]; then
  [[ -n "${HERMES_LLM_MODEL}" ]] || fail "HERMES_LLM_MODEL is required when HERMES_LLM_BASE_URL is set"
  log "Configuring main model for local endpoint ${HERMES_LLM_BASE_URL} (model: ${HERMES_LLM_MODEL})"
  mkdir -p "${HERMES_HOME}"
  touch "${ENV_FILE}"
  # API key: read back before writing — an existing OPENAI_API_KEY is kept.
  if grep -q '^OPENAI_API_KEY=' "${ENV_FILE}" 2>/dev/null; then
    log "OPENAI_API_KEY already present in ${ENV_FILE} — keeping it"
  elif [[ -n "${HERMES_LLM_API_KEY}" ]]; then
    log "Storing the endpoint API key in ${ENV_FILE}"
    (umask 077; printf 'OPENAI_API_KEY=%s\n' "${HERMES_LLM_API_KEY}" >> "${ENV_FILE}")
  else
    log "No API key given — the endpoint must accept keyless requests"
  fi
  # Base URL is a layout value: updated on every run (in .env and in
  # config.yaml for visibility).
  if grep -q '^OPENAI_BASE_URL=' "${ENV_FILE}" 2>/dev/null; then
    sed -i "s|^OPENAI_BASE_URL=.*|OPENAI_BASE_URL=${HERMES_LLM_BASE_URL}|" "${ENV_FILE}"
  else
    printf 'OPENAI_BASE_URL=%s\n' "${HERMES_LLM_BASE_URL}" >> "${ENV_FILE}"
  fi
  chmod 600 "${ENV_FILE}"
  # Provider 'custom' is Hermes' documented route for local OpenAI-compatible
  # endpoints (llama-swap/vLLM/llama.cpp-server): it always speaks the plain
  # chat_completions wire. Do NOT use 'openai-api' here — that overlay hard-
  # codes the Codex/Responses transport and sends include=["reasoning.
  # encrypted_content"], which llama-swap rejects with HTTP 400.
  # 'custom' reads no env var by itself; model.key_env names the variable,
  # so the key itself stays in ~/.hermes/.env.
  hermes config set model.provider custom </dev/null \
    || fail "hermes config set model.provider failed"
  hermes config set model.key_env OPENAI_API_KEY </dev/null \
    || fail "hermes config set model.key_env failed"
  hermes config set model.base_url "${HERMES_LLM_BASE_URL}" </dev/null \
    || fail "hermes config set model.base_url failed"
  hermes config set model.default "${HERMES_LLM_MODEL}" </dev/null \
    || fail "hermes config set model.default failed"
  hermes config set model.api_mode chat_completions </dev/null \
    || fail "hermes config set model.api_mode failed"
  # Read-back: a config value that silently does not land surfaces as a
  # confusing provider error only later, at chat time — fail here instead.
  for _pair in "model.provider=custom" "model.key_env=OPENAI_API_KEY" \
               "model.base_url=${HERMES_LLM_BASE_URL}" \
               "model.default=${HERMES_LLM_MODEL}" \
               "model.api_mode=chat_completions"; do
    _got="$(hermes config get "${_pair%%=*}" </dev/null 2>/dev/null || true)"
    [[ "${_got}" == "${_pair#*=}" ]] \
      || fail "config verification failed: ${_pair%%=*} reads '${_got}', expected '${_pair#*=}'"
  done
  llm_configured=true
  log "Main model wired to ${HERMES_LLM_MODEL} via the custom provider (chat_completions)"
fi

# ---------------------------------------------------------------------------
# 6. Computer Use (opt-in): Bot Desktop packages, the pinned cua-driver, a
#    browser and the config, then a bounded start of the screen as proof.
#    Converged on every run; HERMES_COMPUTER_USE=false removes nothing.
#    Sources and reasoning: docs/plans/hermes-computer-use.md
# ---------------------------------------------------------------------------
# PACKAGES["apt"] of tools/bot_desktop/runtime.py at the pinned Hermes commit,
# plus at-spi2-core: cua-driver reads windows through AT-SPI, whose session
# bus service (org.a11y.Bus, at-spi-bus-launcher) comes with that package.
BOT_DESKTOP_PACKAGES=(tigervnc-standalone-server xfce4-panel xfwm4 xfdesktop4 xfce4-settings
  xfce4-terminal dbus-x11 x11-xserver-utils x11-utils x11-xkb-utils xauth fonts-dejavu-core
  at-spi2-core)

# cua_driver_version — x.y.z of the cua-driver on PATH ("" when there is none).
cua_driver_version() {
  local out
  out="$(cua-driver --version 2>/dev/null)" || return 0
  if [[ "${out}" =~ ([0-9]+\.[0-9]+\.[0-9]+) ]]; then
    echo "${BASH_REMATCH[1]}"
  fi
}

# install_cua_driver — installs HERMES_CUA_DRIVER_VERSION with the installer
# scripts of the pinned trycua/cua commit (content pinned by the commit in the
# URL). Both files must sit side by side: otherwise _install-rust.sh sources
# _install-common.sh from cua.ai, unpinned. install.sh is skipped on purpose:
# it only fetches _install-rust.sh from cua.ai.
install_cua_driver() {
  local dir f url
  dir="$(mktemp -d)"
  for f in _install-rust.sh _install-common.sh; do
    url="https://raw.githubusercontent.com/trycua/cua/${HERMES_CUA_DRIVER_COMMIT}/libs/cua-driver/scripts/${f}"
    curl -fsSL "${url}" -o "${dir}/${f}" || { rm -rf "${dir}"; fail "download failed: ${url}"; }
    log "${f} sha256=$(sha256sum "${dir}/${f}" | cut -d' ' -f1) (trycua/cua@${HERMES_CUA_DRIVER_COMMIT:0:12})"
  done
  # Telemetry off like Hermes' default (computer_use.cua_telemetry: false):
  # the installer otherwise fires an install event. 660 s = the installer's
  # 600 s stale-lock window + headroom (Hermes' _CUA_INSTALLER_TIMEOUT).
  if ! CUA_DRIVER_RS_VERSION="${HERMES_CUA_DRIVER_VERSION}" CUA_DRIVER_RS_NO_MODIFY_PATH=1 \
      CUA_DRIVER_RS_TELEMETRY_ENABLED=0 timeout 660 bash "${dir}/_install-rust.sh" </dev/null; then
    rm -rf "${dir}"
    fail "cua-driver ${HERMES_CUA_DRIVER_VERSION} installer failed — see the output above"
  fi
  rm -rf "${dir}"
}

# json_get <key> [<name>] — reads a JSON object on stdin (leading noise is
# skipped). One argument: prints that top-level field (booleans as true/false,
# lists comma-separated, null as ""). Two: prints the "status" of the entry
# named <name> in the list <key>. Exits 1 when stdin holds no JSON object.
json_get() {
  python3 -I -c '
import json, sys
raw = sys.stdin.read()
try:
    doc, _ = json.JSONDecoder().raw_decode(raw[raw.index("{"):])
except ValueError:
    sys.exit(1)
value = doc.get(sys.argv[1])
if len(sys.argv) > 2:
    value = next((e.get("status") for e in value or [] if e.get("name") == sys.argv[2]), None)
if isinstance(value, bool):
    value = str(value).lower()
elif isinstance(value, list):
    value = ",".join(map(str, value))
print("" if value is None else value)
' "$@"
}

# screen_status — `hermes computer-use screen status --json` (exit 1 = not running).
screen_status() {
  hermes computer-use screen status --json </dev/null 2>/dev/null || true
}

# config_converge <key> <value> — sets a Hermes config key only when its
# resolved value (JSON form) differs, then reads it back.
config_converge() {
  local key="$1" want="$2" got
  got="$(hermes config get "${key}" --json </dev/null 2>/dev/null || true)"
  [[ "${got}" == "${want}" ]] && return 0
  log "Setting ${key}=${want} (was: ${got:-unset})"
  hermes config set "${key}" "${want}" </dev/null >/dev/null || fail "hermes config set ${key} failed"
  got="$(hermes config get "${key}" --json </dev/null 2>/dev/null || true)"
  [[ "${got}" == "${want}" ]] || fail "config verification failed: ${key} reads '${got}', expected '${want}'"
  cua_changed=true
}

# cli_toolset_enabled — is computer_use on for platform cli? (also the list
# Hermes Desktop sessions use through `hermes serve`)
cli_toolset_enabled() {
  local out
  out="$(NO_COLOR=1 hermes tools list --platform cli </dev/null 2>/dev/null || true)"
  grep -Eq '(^|[[:space:]])enabled[[:space:]]+computer_use([[:space:]]|$)' <<<"${out}"
}

cua_changed=false
if [[ "${HERMES_COMPUTER_USE}" == true ]]; then
  [[ "${HERMES_CUA_DRIVER_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
    || fail "HERMES_CUA_DRIVER_VERSION must be x.y.z with HERMES_COMPUTER_USE=true"
  [[ "${HERMES_CUA_DRIVER_COMMIT}" =~ ^[0-9a-f]{40}$ ]] \
    || fail "HERMES_CUA_DRIVER_COMMIT must be a full commit SHA with HERMES_COMPUTER_USE=true"
  # Our own cua-driver calls follow Hermes' telemetry default as well.
  export CUA_DRIVER_RS_TELEMETRY_ENABLED=0

  # 6a. Bot Desktop packages (missing ones only). --no-install-recommends like
  #     Hermes: the recommends pull in the screensaver, power manager and polkit
  #     agent that tools/bot_desktop/launcher.sh keeps out.
  mapfile -t missing < <(missing_packages "${BOT_DESKTOP_PACKAGES[@]}")
  if (( ${#missing[@]} > 0 )); then
    log "Installing Bot Desktop packages: ${missing[*]}"
    sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "${missing[@]}"
    cua_changed=true
  fi

  # 6b. cua-driver at the pinned release. Also converges a newer driver a human
  #     installed with `hermes computer-use install --upgrade` back to the pin.
  installed_cua="$(cua_driver_version)"
  if [[ "${installed_cua}" == "${HERMES_CUA_DRIVER_VERSION}" ]]; then
    log "cua-driver ${HERMES_CUA_DRIVER_VERSION} already installed"
  else
    log "Installing cua-driver ${HERMES_CUA_DRIVER_VERSION} (currently: ${installed_cua:-not installed})"
    install_cua_driver
    installed_cua="$(cua_driver_version)"
    [[ "${installed_cua}" == "${HERMES_CUA_DRIVER_VERSION}" ]] \
      || fail "cua-driver reports '${installed_cua}' after the install, expected ${HERMES_CUA_DRIVER_VERSION}"
    cua_changed=true
  fi
  # Hermes' own runtime-contract check (version floor + manifest verbs) — the
  # same one whose failure makes Hermes "repair" the driver from trycua main.
  # Never `hermes computer-use install` here: that repair is unpinned.
  if ! cu_status="$(hermes computer-use status </dev/null 2>&1)"; then
    echo "${cu_status}"
    fail "Hermes cannot use cua-driver ${HERMES_CUA_DRIVER_VERSION} (runtime contract) — see the status above"
  fi
  log "$(head -n1 <<<"${cu_status}") — runtime contract ok"

  # 6c. Config — only the keys this step owns.
  #     auto_start: start the screen on first computer_use use (headless VM).
  #     refresh_cua_driver: `hermes update` would otherwise move the driver to
  #     the newest release and break the pin.
  config_converge bot_desktop.auto_start true
  config_converge updates.refresh_cua_driver false
  #     The toolset is on by default (hermes-cli composite); `tools enable`
  #     turns the default into an explicit list, so call it only when it is off.
  if ! cli_toolset_enabled; then
    log "Enabling the computer_use toolset for platform cli (CLI + Hermes Desktop)"
    hermes tools enable computer_use --platform cli </dev/null >/dev/null || true
    cli_toolset_enabled || fail "hermes tools enable computer_use --platform cli did not take effect"
    cua_changed=true
  fi

  # 6d. Hermes' view of the screen: packages complete, then a browser. The
  #     Hermes installer installs Playwright Chromium best-effort and only
  #     when it runs, so converge it here.
  bd_json="$(screen_status)"
  json_get supported <<<"${bd_json}" >/dev/null \
    || fail "hermes computer-use screen status --json returned no JSON: ${bd_json:-<empty>}"
  [[ "$(json_get installed <<<"${bd_json}")" == true ]] \
    || fail "Bot Desktop is incomplete — missing: $(json_get missing <<<"${bd_json}")"
  if [[ -z "$(json_get browser <<<"${bd_json}")" ]]; then
    log "No Chromium for the Bot Desktop — installing Playwright Chromium from the Hermes checkout"
    (
      export PATH="${HERMES_HOME}/node/bin:${PATH}"
      cd "${INSTALL_DIR}" && timeout 900 npx playwright install --with-deps chromium </dev/null
    ) || fail "Playwright Chromium install failed — retry: cd ${INSTALL_DIR} && npx playwright install --with-deps chromium"
    bd_json="$(screen_status)"
    [[ -n "$(json_get browser <<<"${bd_json}" || true)" ]] \
      || fail "Hermes still finds no Chromium for the Bot Desktop after the Playwright install"
    cua_changed=true
  fi

  # 6e. Proof: the screen starts and cua-driver can capture it.
  bd_started_here=false
  # bd_fail <message> — stop a screen this step started, then fail.
  bd_fail() {
    if [[ "${bd_started_here}" == true ]]; then
      hermes computer-use screen stop </dev/null >/dev/null 2>&1 || true
    fi
    fail "$*"
  }
  if [[ "$(json_get running <<<"${bd_json}" || true)" == true ]]; then
    log "Bot Desktop is already running — verifying it as it is"
  else
    log "Starting the Bot Desktop once to verify it (Hermes bounds the start to 15 s)"
    bd_started_here=true
    hermes computer-use screen start </dev/null \
      || bd_fail "Bot Desktop did not start — see ~/.hermes/bot-desktop/launcher.log (too little free memory? see setup-hermes.sh --help)"
    [[ "$(json_get running <<<"$(screen_status)" || true)" == true ]] \
      || bd_fail "Bot Desktop started but does not report running"
  fi
  doctor_rc=0
  doctor_json="$(hermes computer-use doctor --json </dev/null 2>/dev/null)" || doctor_rc=$?
  (( doctor_rc != 2 )) || bd_fail "hermes computer-use doctor cannot reach cua-driver (exit 2)"
  # An explicit fail is fatal. A missing row (Hermes' fallback report for old
  # drivers has none) is only a warning.
  capture="$(json_get checks screen_capture_capability <<<"${doctor_json}" || true)"
  if [[ "${capture}" == fail ]]; then
    bd_fail "cua-driver cannot capture the Bot Desktop (screen_capture_capability: fail) — run: hermes computer-use doctor"
  elif [[ "${capture}" != pass ]]; then
    log "WARNING: hermes computer-use doctor reported no screen_capture_capability result (${capture:-missing})"
  fi
  ax="$(json_get checks ax_capability <<<"${doctor_json}" || true)"
  if [[ "${ax}" != pass ]]; then
    log "WARNING: AT-SPI is not reachable on the Bot Desktop (ax_capability: ${ax:-missing})."
    log "  Clicks and typing by pixel work; element trees may come back empty until"
    log "  org.a11y.Bus runs on the screen's session bus. Check: hermes computer-use doctor"
  fi
  if [[ "${bd_started_here}" == true ]]; then
    hermes computer-use screen stop </dev/null >/dev/null \
      || fail "could not stop the Bot Desktop started for verification"
    log "Bot Desktop verified and stopped again (bot_desktop.auto_start starts it on first use)"
  else
    log "Bot Desktop verified"
  fi
elif command -v cua-driver &>/dev/null; then
  log "HERMES_COMPUTER_USE is not true — the existing cua-driver $(cua_driver_version), Bot Desktop"
  log "packages and config are left untouched; Hermes keeps offering computer_use while it exists."
fi

# ---------------------------------------------------------------------------
# 7. Messaging gateway (idles until platforms are configured with
#    `hermes setup`; `hermes gateway restart` picks up new settings)
# ---------------------------------------------------------------------------
if ! systemctl --user cat hermes-gateway.service &>/dev/null; then
  log "Installing the gateway user service"
  hermes gateway install </dev/null || fail "hermes gateway install failed"
elif [[ "${installer_ran}" == true || "${llm_configured}" == true || "${cua_changed}" == true ]]; then
  log "Restarting the gateway after the Hermes update / model endpoint / Computer Use change"
  hermes gateway restart </dev/null || true
fi
systemctl --user enable --now hermes-gateway.service
wait_active hermes-gateway.service

# ---------------------------------------------------------------------------
# 8. hermes serve (Desktop remote gateway / dashboard) — opt-in
# ---------------------------------------------------------------------------
if [[ "${HERMES_SERVE}" == true ]]; then
  # A non-loopback bind requires auth. Read back before generating: existing
  # credentials are never rotated.
  if ! grep -q '^HERMES_DASHBOARD_BASIC_AUTH_USERNAME=' "${ENV_FILE}" 2>/dev/null; then
    log "Generating dashboard basic-auth credentials in ${ENV_FILE}"
    mkdir -p "${HERMES_HOME}"
    (
      umask 077
      {
        echo "HERMES_DASHBOARD_BASIC_AUTH_USERNAME=admin"
        echo "HERMES_DASHBOARD_BASIC_AUTH_PASSWORD=$(openssl rand -hex 16)"
        echo "HERMES_DASHBOARD_BASIC_AUTH_SECRET=$(openssl rand -base64 32)"
      } >> "${ENV_FILE}"
    )
  fi
  chmod 600 "${ENV_FILE}"

  serve_changed="$(install_unit hermes-serve.service)"
  # Desktop sessions run inside hermes serve: restart it on a Computer Use change too.
  if [[ -n "${serve_changed}" || "${installer_ran}" == true || "${cua_changed}" == true ]]; then
    systemctl --user daemon-reload
    systemctl --user enable hermes-serve.service
    systemctl --user restart hermes-serve.service
  else
    systemctl --user enable --now hermes-serve.service
  fi
  wait_active hermes-serve.service

  waited=0
  until curl -s -o /dev/null --max-time 5 "http://127.0.0.1:${HERMES_SERVE_PORT}/"; do
    if (( waited >= WAIT_TIMEOUT )); then
      fail "hermes serve does not answer on port ${HERMES_SERVE_PORT} after ${WAIT_TIMEOUT}s"
    fi
    sleep 3; waited=$(( waited + 3 ))
  done
  log "hermes serve answers on port ${HERMES_SERVE_PORT}"
elif systemctl --user is-enabled --quiet hermes-serve.service 2>/dev/null; then
  log "HERMES_SERVE is not true, but hermes-serve.service is still enabled — left untouched."
  log "Disable it with: systemctl --user disable --now hermes-serve.service"
fi
