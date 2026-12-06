#!/usr/bin/env bash
# shellcheck disable=SC2086,SC1091,SC2016
# =============================================================================
# setup-llama-swap.sh — Deploy llama-swap as a systemd daemon
# =============================================================================
#
# DESCRIPTION:
#   Installs llama-swap, a multi-model LLM proxy with hot-swap support, as a
#   native systemd service. Runs the single Go binary directly on the host.
#
# KEY ACTIONS:
#   1. Pre-flight checks: systemctl, curl, port availability
#   2. Keeps an existing installation unless `--force`; prompts only with `--interactive`
#   3. Downloads the pinned llama-swap binary from GitHub releases
#   4. Generates config.yaml from template (comprehensive example with all options)
#   5. Generates and installs llama-swap.service from template, including
#      --config-dir for config fragments other tasks drop in (e.g. ComfyUI)
#   5b. Converges the ownership of config.yaml and its directory onto the user
#       running this script, so llama-swap's own sync can rewrite it later
#       without a manual `chown` (see CONFIG OWNERSHIP below)
#   6. Reloads systemd, starts and enables the service
#   7. Waits for the /health endpoint to respond
#   8. Displays access information and management commands
#
# IMPORTANT VARIABLES:
#   LLAMA_SWAP_PORT       - Host port for web UI access (default: 9292)
#   LLAMA_SWAP_DIR        - Host directory for config & data (default: /srv/llama-swap)
#   LLAMA_SWAP_HEALTH_TIMEOUT - Health check timeout in seconds (default: 500)
#   LLAMA_SWAP_LOG_LEVEL  - Log level: debug, info, warn, error (default: info)
#   LLAMA_SWAP_START_PORT - Starting port for ${PORT} macro in config (default: 10001)
#   LLAMA_SWAP_GLOBAL_TTL - Default model idle TTL in seconds (default: 0 = never)
#   LLAMA_SWAP_LISTEN_ADDR - Bind address (default: 0.0.0.0:9292)
#   LLAMA_SWAP_USER       - Service runtime user (default: root)
#   LLAMA_SWAP_BIN_PATH   - Binary install path (default: /usr/local/bin/llama-swap)
#   LLAMA_SWAP_VERSION    - Release version to install, or latest (default: versions.yml key llama-swap)
#   LLAMA_SWAP_FRAGMENT_DIR - Extra config files merged into config.yaml
#                           (default: ${LLAMA_SWAP_DIR}/conf.d)
#   LLAMA_SWAP_CONFIG_MODE - Mode of config.yaml (default: 600 — the file can
#                           carry apiKeys; only the owner and root may read it)
#   LLAMA_SWAP_CONFIG_DIR_MODE - Mode of the directory holding config.yaml
#                           (default: 750 — the sync rewrites config.yaml with
#                           mktemp+os.replace *inside that directory*)
#
# DEPENDENCIES:
#   - curl: Used for health check polling and binary download
#   - systemctl: systemd management
#   - envsubst: Used for template rendering
#   - jq: Used for GitHub API parsing (binary download)
#
# OUTPUTS:
#   - ${LLAMA_SWAP_DIR}/config/config.yaml - llama-swap configuration
#   - ${LLAMA_SWAP_FRAGMENT_DIR}/          - config fragments (--config-dir)
#   - /etc/systemd/system/llama-swap.service - systemd unit file
#   - ${LLAMA_SWAP_BIN_PATH} - installed binary
#
# USAGE:
#   ./setup-llama-swap.sh                          # defaults
#   ./setup-llama-swap.sh --check                  # check status only
#   ./setup-llama-swap.sh --force                  # force reinstall/update without prompts
#   ./setup-llama-swap.sh --interactive            # prompt before replacing an existing install
#   ./setup-llama-swap.sh --help                   # show help and exit
#
#   An existing installation is kept by default: binary and the contents of
#   config.yaml stay untouched, while the unit, the fragment directory and the
#   ownership/mode of config.yaml are converged.
#   --force takes precedence over --interactive (no prompt, re-install).
#
# OWNERSHIP OF config.yaml:
#   ${LLAMA_SWAP_DIR}/config and its config.yaml end up owned by the user
#   running this script (through sudo: by SUDO_USER), mode 600 / 750. The
#   llama-swap unit runs as root by default and reads it regardless, and the
#   user who later runs tasks/sync-models.py (Gufo, TensorFold) can rewrite it
#   without a chown. Re-runs leave a correct file alone: no chown, no chmod.
#   A box that predates this change is fixed by one re-run of this script.
#
# REFERENCE:
#   https://github.com/mostlygeek/llama-swap
#
# =============================================================================

set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# CLEANUP TRAP — handles partial failures
# ─────────────────────────────────────────────────────────────────────────────

# Set to 1 immediately BEFORE this run stops/disables or enables/starts the
# llama-swap unit, and reset to 0 once the service is proven healthy. The trap
# touches the unit only while this flag is set, so a late failure (download,
# config write, ufw) cannot stop a unit that was running before this script
# was invoked.
SERVICE_TOUCHED_THIS_RUN=0

cleanup_on_failure() {
  local exit_code=$?
  (( exit_code == 0 )) && return 0
  if (( SERVICE_TOUCHED_THIS_RUN != 1 )); then
    warn "Setup failed (exit code: ${exit_code}). The llama-swap service was not touched by this run — nothing stopped or disabled."
    return 0
  fi
  echo ""
  warn "Setup failed (exit code: ${exit_code})! Cleaning up the service state from this run..."
  # If service was partially installed, disable and stop it
  if sudo systemctl cat llama-swap &>/dev/null 2>&1; then
    if sudo systemctl is-active llama-swap &>/dev/null; then
      info "Disabling and stopping partially installed service..."
      sudo systemctl stop llama-swap 2>/dev/null || true
      sudo systemctl disable llama-swap 2>/dev/null || true
      sudo systemctl daemon-reload 2>/dev/null || true
      success "Partial service removed."
    else
      info "Service from this run is already stopped — config and data in ${LLAMA_SWAP_DIR} are preserved."
    fi
  fi
}

trap cleanup_on_failure EXIT

# ─────────────────────────────────────────────────────────────────────────────
# SCRIPT DIRECTORY & LIBRARY
# ─────────────────────────────────────────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_PATH="$(realpath "${SCRIPT_DIR}/../lib/helpers.sh")"
TEMPLATE_DIR="$(realpath "${SCRIPT_DIR}/../templates/llama-swap")"

# shellcheck source=lib/helpers.sh
source "${LIB_PATH}"

# ─────────────────────────────────────────────────────────────────────────────
# CONFIGURATION
# ─────────────────────────────────────────────────────────────────────────────

LLAMA_SWAP_PORT="${LLAMA_SWAP_PORT:-9292}"               # Host port
LLAMA_SWAP_DIR="${LLAMA_SWAP_DIR:-/srv/llama-swap}"      # Base directory
LLAMA_SWAP_HEALTH_TIMEOUT="${LLAMA_SWAP_HEALTH_TIMEOUT:-500}"  # Health check timeout (s)
LLAMA_SWAP_LOG_LEVEL="${LLAMA_SWAP_LOG_LEVEL:-info}"     # Log level
LLAMA_SWAP_START_PORT="${LLAMA_SWAP_START_PORT:-10001}"  # Starting port macro
LLAMA_SWAP_GLOBAL_TTL="${LLAMA_SWAP_GLOBAL_TTL:-0}"      # Global model TTL
LLAMA_SWAP_LISTEN_ADDR="${LLAMA_SWAP_LISTEN_ADDR:-0.0.0.0:9292}"  # Bind address
LLAMA_SWAP_USER="${LLAMA_SWAP_USER:-root}"               # Service user
LLAMA_SWAP_BIN_PATH="${LLAMA_SWAP_BIN_PATH:-/usr/local/bin/llama-swap}"  # Binary path
LLAMA_SWAP_VERSION="${LLAMA_SWAP_VERSION:-$(kw_version llama-swap)}"       # Release version
LLAMA_SWAP_FRAGMENT_DIR="${LLAMA_SWAP_FRAGMENT_DIR:-${LLAMA_SWAP_DIR}/conf.d}"  # --config-dir
# Ownership of config.yaml is decided once, in this file. See CONFIG OWNERSHIP.
LLAMA_SWAP_CONFIG_MODE="${LLAMA_SWAP_CONFIG_MODE:-600}"        # apiKeys live here
LLAMA_SWAP_CONFIG_DIR_MODE="${LLAMA_SWAP_CONFIG_DIR_MODE:-750}"  # atomicio writes here

# ─────────────────────────────────────────────────────────────────────────────
# COMPUTED VALUES
# ─────────────────────────────────────────────────────────────────────────────

CONFIG_DIR="${LLAMA_SWAP_DIR}/config"
CONFIG_FILE="${CONFIG_DIR}/config.yaml"
SERVICE_FILE="/etc/systemd/system/llama-swap.service"

# Normalise both modes to what stat prints. Otherwise a value with a leading
# zero ("0600") could never compare equal to what the file actually carries and
# every re-run would chmod it again.
for _mode_var in LLAMA_SWAP_CONFIG_MODE LLAMA_SWAP_CONFIG_DIR_MODE; do
  [[ "${!_mode_var}" =~ ^[0-7]{1,3}$ ]] \
    || error "${_mode_var}=${!_mode_var} is not an octal mode (e.g. 600, 750)"
  printf -v "$_mode_var" '%o' "$(( 8#${!_mode_var} ))"
done
unset _mode_var

# The party that must be able to write config.yaml is the human who runs
# llama-swap's own sync afterwards, not the owner of the unit. Run through
# sudo, that is SUDO_USER: handing the file back to root there would undo the
# fix for the next unprivileged run. Run without sudo we are that user.
if [[ $EUID -eq 0 && -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
  LLAMA_SWAP_CONFIG_OWNER="$SUDO_USER"
else
  LLAMA_SWAP_CONFIG_OWNER="$(id -un)"
fi
LLAMA_SWAP_CONFIG_OWNER_GROUP="$(id -gn "$LLAMA_SWAP_CONFIG_OWNER" 2>/dev/null || id -gn)"
LLAMA_SWAP_CONFIG_OWNER_UID="$(id -u "$LLAMA_SWAP_CONFIG_OWNER" 2>/dev/null || id -u)"
if (( 8#$LLAMA_SWAP_CONFIG_MODE & 8#077 )) || (( 8#$LLAMA_SWAP_CONFIG_DIR_MODE & 8#007 )); then
  warn "LLAMA_SWAP_CONFIG_MODE=${LLAMA_SWAP_CONFIG_MODE} / LLAMA_SWAP_CONFIG_DIR_MODE=${LLAMA_SWAP_CONFIG_DIR_MODE} make the config readable outside its owner."
  warn "config.yaml can hold apiKeys — 600/750 is the mode this task installs by default."
fi

CHECK_ONLY=0
FORCE=0
INTERACTIVE=false
GITHUB_REPO="mostlygeek/llama-swap"

# ─────────────────────────────────────────────────────────────────────────
# USAGE / HELP
# ─────────────────────────────────────────────────────────────────────────

usage() {
  cat <<EOF
${BOLD}Usage:${RESET} $0 [OPTIONS]

Installs llama-swap, a multi-model LLM proxy with hot-swap support, as a
native systemd service. Runs the single Go binary directly on the host.

${BOLD}Options:${RESET}
  --check        Check installation status only (no changes)
  --force        Force reinstall/update without prompts
  --interactive  Prompt before replacing an existing install (default: keep it, exit 0)
  -h, --help     Show this help and exit

  An existing installation is kept by default: the binary and the contents of
  config.yaml stay untouched, while the unit, the fragment directory and the
  ownership/mode of config.yaml are converged.
  --force wins: no prompt, re-installs and updates the binary.

${BOLD}Ownership of config.yaml${RESET}
  config:   ${CONFIG_FILE}
  owner:    ${LLAMA_SWAP_CONFIG_OWNER}:${LLAMA_SWAP_CONFIG_OWNER_GROUP}
            (the user running this script; through sudo, the sudoing user)
  modes:    ${LLAMA_SWAP_CONFIG_MODE} for the file, ${LLAMA_SWAP_CONFIG_DIR_MODE} for the directory

  llama-swap reads that file as root (its default service user) at any mode,
  so the mode is decided by the other writer: the user who runs
  tasks/sync-models.py afterwards, which is what the llama-swap-backed tasks
  (Gufo, TensorFold) do to add a model. Owning it is what lets them finish
  without a manual chown. The directory is part of the rule because that sync
  replaces the file by renaming a temp file created inside that directory.

  A file that is already correct is left exactly where it is, so a re-run
  issues no chown, no chmod and no restart. A box that predates this rule is
  repaired by one re-run:
    ./tasks/setup-llama-swap.sh        # or: ./kwisatz apply llama-swap

${BOLD}Environment variables${RESET} (all optional):
  LLAMA_SWAP_PORT          Host port for web UI access (default: 9292)
  LLAMA_SWAP_DIR           Host directory for config & data (default: /srv/llama-swap)
  LLAMA_SWAP_HEALTH_TIMEOUT  Health check timeout in seconds (default: 500)
  LLAMA_SWAP_LOG_LEVEL     Log level: debug, info, warn, error (default: info)
  LLAMA_SWAP_START_PORT    Starting port for \${PORT} macro in config (default: 10001)
  LLAMA_SWAP_GLOBAL_TTL    Default model idle TTL in seconds (default: 0 = never)
  LLAMA_SWAP_LISTEN_ADDR   Bind address (default: 0.0.0.0:9292)
  LLAMA_SWAP_USER          Service runtime user (default: root)
  LLAMA_SWAP_BIN_PATH      Binary install path (default: /usr/local/bin/llama-swap)
  LLAMA_SWAP_VERSION       Release version to install, or latest (default: $(kw_version llama-swap))
  LLAMA_SWAP_FRAGMENT_DIR  Directory of extra *.yaml config files merged into
                           config.yaml via --config-dir (default: \${LLAMA_SWAP_DIR}/conf.d)
                           Other tasks drop their models here (e.g. setup-comfyui.sh).
  LLAMA_SWAP_CONFIG_MODE   Mode of config.yaml (default: 600). Lower it only if
                           you know apiKeys are never written there; raising it
                           makes every key in the file readable by group/world.
  LLAMA_SWAP_CONFIG_DIR_MODE  Mode of the directory holding config.yaml
                           (default: 750). It must stay writable by the owner of
                           config.yaml: that is how sync-models.py replaces the
                           file (mktemp in that directory + os.replace).
EOF
}

# Parse additional flags
while [[ $# -gt 0 ]]; do
  case "$1" in
    --check) CHECK_ONLY=1 ;;
    --force) FORCE=1 ;;
    --interactive) INTERACTIVE=true ;;
    -h|--help) usage; exit 0 ;;
    *) error "Unknown option: $1 (use --help for usage)" ;;
  esac
  shift
done

# ─────────────────────────────────────────────────────────────────────────────
# PRE-FLIGHT CHECKS
# ─────────────────────────────────────────────────────────────────────────────

step "Running pre-flight checks"

# Check systemd
if ! command -v systemctl &>/dev/null; then
  error "systemctl is not available. This script requires systemd."
fi

# Check curl
if ! command -v curl &>/dev/null; then
  error "curl is not installed. Required for binary download and health checks."
fi

# Check envsubst
if ! command -v envsubst &>/dev/null; then
  error "envsubst is not installed. Required for template rendering. Install with: sudo apt-get install gettext-base"
fi

# Check jq (for GitHub API)
if ! command -v jq &>/dev/null; then
  error "jq is not installed. Required for GitHub release detection. Install with: sudo apt-get install jq"
fi

# llama-swap refuses a --config-dir that also contains the --config file.
if [[ "$(realpath -m "$LLAMA_SWAP_FRAGMENT_DIR")" == "$(realpath -m "$CONFIG_DIR")" ]]; then
  error "LLAMA_SWAP_FRAGMENT_DIR must not be ${CONFIG_DIR} — that directory holds config.yaml"
fi

# Warn if not running as root (will use sudo for privileged commands)
if [[ $EUID -ne 0 ]]; then
  warn "Not running as root. Commands requiring root privileges will use sudo."
fi

# No fallback argument: an unsupported architecture must fail this task loudly.
# shellcheck disable=SC2119
LLAMA_SWAP_ARCH="$(detect_arch)"
info "Detected architecture: ${LLAMA_SWAP_ARCH}"

# ─────────────────────────────────────────────────────────────────────────────
# UNIT RENDERING
# ─────────────────────────────────────────────────────────────────────────────

render_unit() {
  export LLAMA_SWAP_USER LLAMA_SWAP_DIR LLAMA_SWAP_BIN_PATH CONFIG_FILE LLAMA_SWAP_LISTEN_ADDR LLAMA_SWAP_FRAGMENT_DIR
  envsubst '${LLAMA_SWAP_USER} ${LLAMA_SWAP_DIR} ${LLAMA_SWAP_BIN_PATH} ${CONFIG_FILE} ${LLAMA_SWAP_LISTEN_ADDR} ${LLAMA_SWAP_FRAGMENT_DIR}' \
    < "${TEMPLATE_DIR}/llama-swap.service"
}

# Converges what an existing installation may legitimately be missing: the
# config ownership (see CONFIG OWNERSHIP) and the unit, so a template change
# (e.g. --config-dir) reaches it without replacing the binary. Ownership first:
# a run that cannot make the config writable must not restart the service on
# the way out.
converge_existing_install() {
  converge_config_ownership
  local rendered
  # The directory must exist before the unit references it: llama-swap does
  # not start with a missing --config-dir.
  sudo install -d -m 755 "$LLAMA_SWAP_FRAGMENT_DIR"
  rendered="$(mktempfile llama-swap.service)"
  render_unit > "$rendered"
  if cmp -s "$rendered" "$SERVICE_FILE"; then
    rm -f "$rendered"
    success "Service file up to date (${SERVICE_FILE})"
  else
    sudo install -m 644 "$rendered" "$SERVICE_FILE"
    rm -f "$rendered"
    sudo systemctl daemon-reload
    success "Service file updated (${SERVICE_FILE})"
  fi
  # Restart whenever the running process predates the unit file — this also
  # applies an update from an earlier run that did not restart.
  if sudo systemctl is-active --quiet llama-swap && unit_newer_than_service; then
    warn "Restarting llama-swap to apply the unit change — loaded models are unloaded"
    sudo systemctl restart llama-swap
  fi
}

# True when the unit file changed after the running llama-swap was started.
unit_newer_than_service() {
  local started
  started="$(sudo systemctl show -p ActiveEnterTimestamp --value llama-swap)"
  [[ -n "$started" ]] && (( $(stat -c %Y "$SERVICE_FILE") > $(date -d "$started" +%s) ))
}

# ─────────────────────────────────────────────────────────────────────────────
# CONFIG OWNERSHIP — one rule, decided in one place
# ─────────────────────────────────────────────────────────────────────────────
#
# The rule: ${CONFIG_FILE} and ${CONFIG_DIR} belong to ${LLAMA_SWAP_CONFIG_OWNER}
# and carry mode ${LLAMA_SWAP_CONFIG_MODE} / ${LLAMA_SWAP_CONFIG_DIR_MODE}. That
# is what makes `kwisatz apply` of a llama-swap-backed model finish without a
# manual chown: the sync that task runs is
# tasks/sync-models.py, and it rewrites config.yaml as the invoking user.
#
# Why the user owns it and not root, and not a dedicated group at 640:
#   * The service is root (`LLAMA_SWAP_USER`, default `root`), and root reads a
#     600 file without help, so a user-owned file costs the service nothing.
#   * A shared group would be a second answer to the same question, and the
#     only members it needs are already covered: root, which ignores the mode,
#     and the deployer, who is already the owner. And `id -gn` is not a promise
#     of a private group — where the primary group is `users`, 640 is
#     world-readable with extra steps, while config.yaml can hold apiKeys.
#   * This is also what the library already does to this file when it edits it:
#     strix_llama_swap_raise_health_timeout installs the result as
#     `$(id -un):$(id -gn)`. Converging here just moves that decision to the
#     install, where it is made once instead of whenever a task edits a line.
#
# The directory is part of the rule, not an afterthought: sync_models/atomicio.py
# creates its temp file *inside* the target's own directory and os.replace()s it
# over the original, and rename needs write+execute on that directory. A
# file-only fix would move the failure from a clean stop before the download to
# a crash inside the sync — strictly worse.
#
# Every run converges this, so a box that is already correct gets no chown, no
# chmod, and no restart; a box that predates the rule gets exactly one of each.

# True when <path> is already what the rule above wants.
config_path_converged() {
  local path="$1" mode="$2"
  [[ -e "$path" ]] || return 1
  [[ "$(stat -c '%u' "$path")" == "$LLAMA_SWAP_CONFIG_OWNER_UID" ]] || return 1
  [[ "$(stat -c '%a' "$path")" == "$mode" ]] || return 1
  [[ -w "$path" ]]
}

# One path, fixed only if it is wrong. Unprivileged first, sudo only when the
# unprivileged call cannot do it — a chmod on a file we already own does not
# need a root ticket.
converge_config_path() {
  local path="$1" mode="$2" label="$3" before uid
  [[ -e "$path" ]] || return 0
  if config_path_converged "$path" "$mode"; then
    info "${label}: $(stat -c '%U:%G %a' "$path") — correct"
    return 0
  fi
  before="$(stat -c '%U:%G %a' "$path")"
  uid="$(stat -c '%u' "$path")"
  if [[ "$uid" != "$LLAMA_SWAP_CONFIG_OWNER_UID" ]]; then
    chown "${LLAMA_SWAP_CONFIG_OWNER}:${LLAMA_SWAP_CONFIG_OWNER_GROUP}" "$path" 2>/dev/null \
      || sudo chown "${LLAMA_SWAP_CONFIG_OWNER}:${LLAMA_SWAP_CONFIG_OWNER_GROUP}" "$path" \
      || error "could not chown ${path} to ${LLAMA_SWAP_CONFIG_OWNER}:${LLAMA_SWAP_CONFIG_OWNER_GROUP}. Run that by hand and re-run: sudo chown ${LLAMA_SWAP_CONFIG_OWNER}:${LLAMA_SWAP_CONFIG_OWNER_GROUP} ${path}"
  fi
  if [[ "$(stat -c '%a' "$path")" != "$mode" ]]; then
    chmod "$mode" "$path" 2>/dev/null || sudo chmod "$mode" "$path" \
      || error "could not chmod ${path} to ${mode}. Run it by hand and re-run: sudo chmod ${mode} ${path}"
  fi
  config_path_converged "$path" "$mode" \
    || error "${path} is still not writable by ${LLAMA_SWAP_CONFIG_OWNER} (now $(stat -c '%U:%G %a' "$path")) — this box needs ${LLAMA_SWAP_CONFIG_OWNER} to own it, see --help"
  info "${label}: ${before} -> $(stat -c '%U:%G %a' "$path")"
}

# Install a rendered file as ${CONFIG_FILE}-shaped ownership in one step: the
# same shape as env_file_write(), whose root:root fallback is exactly what this
# task used to leave behind.
install_config_file() {
  local src="$1" dst="$2"
  install -m "$LLAMA_SWAP_CONFIG_MODE" -o "$LLAMA_SWAP_CONFIG_OWNER" -g "$LLAMA_SWAP_CONFIG_OWNER_GROUP" "$src" "$dst" 2>/dev/null \
    || sudo install -m "$LLAMA_SWAP_CONFIG_MODE" -o "$LLAMA_SWAP_CONFIG_OWNER" -g "$LLAMA_SWAP_CONFIG_OWNER_GROUP" "$src" "$dst" \
    || { rm -f "$src"; error "could not install ${dst}"; }
  rm -f "$src"
}

# Both installation paths call this, so nothing else decides who owns the file.
converge_config_ownership() {
  step "Converging config ownership (owner ${LLAMA_SWAP_CONFIG_OWNER}, mode ${LLAMA_SWAP_CONFIG_MODE}/${LLAMA_SWAP_CONFIG_DIR_MODE})"

  # A non-root service user reads this file itself, so mode 600 must not be
  # pushed onto a unit this script may not have rendered. Locking the service
  # out of its own config is not a trade this script will make silently, and it
  # cannot guess which group that service belongs to.
  local svc_uid
  svc_uid="$(id -u "$LLAMA_SWAP_USER" 2>/dev/null || printf '%s' "$LLAMA_SWAP_USER")"
  if [[ "$svc_uid" != "0" && "$svc_uid" != "$LLAMA_SWAP_CONFIG_OWNER_UID" ]]; then
    warn "llama-swap runs as ${LLAMA_SWAP_USER}, not as root or ${LLAMA_SWAP_CONFIG_OWNER} — leaving the config's ownership alone."
    warn "If ${CONFIG_FILE} is not writable for ${LLAMA_SWAP_CONFIG_OWNER}, either of:"
    warn "  sudo chown ${LLAMA_SWAP_CONFIG_OWNER} ${CONFIG_FILE} && sudo setfacl -m u:${LLAMA_SWAP_USER}:r ${CONFIG_FILE}"
    warn "  sudo chown ${LLAMA_SWAP_CONFIG_OWNER} ${CONFIG_FILE} && sudo chmod 640 ${CONFIG_FILE}   # group-readable — check for apiKeys first"
    warn "Set LLAMA_SWAP_USER=root (the default) and re-run to get the ownership model this script converges by."
    return 0
  fi

  converge_config_path "$CONFIG_DIR" "$LLAMA_SWAP_CONFIG_DIR_MODE" "Config dir"
  converge_config_path "$CONFIG_FILE" "$LLAMA_SWAP_CONFIG_MODE" "Config file"
}

# ─────────────────────────────────────────────────────────────────────────────
# CHECK FOR EXISTING INSTALLATION
# ─────────────────────────────────────────────────────────────────────────────

step "Checking for existing llama-swap installation"

if [[ "$CHECK_ONLY" -eq 1 ]]; then
  if [[ -f "$SERVICE_FILE" ]]; then
    success "systemd service file found at ${SERVICE_FILE}"
    if sudo systemctl is-active llama-swap &>/dev/null; then
      success "Service is currently running."
      sudo systemctl status llama-swap --no-pager
    else
      warn "Service is not running. Start with: sudo systemctl start llama-swap"
    fi
    if [[ -f "$CONFIG_FILE" ]]; then
      success "Config file found at ${CONFIG_FILE} ($(stat -c '%U:%G %a' "$CONFIG_FILE"))"
      # The same test the Gufo/TensorFold gate applies: what matters is whether
      # the sync that runs later can replace this file, and it replaces it by
      # renaming through the directory. --check reads, it never fixes.
      if [[ ! -w "$CONFIG_FILE" && ! -w "$CONFIG_DIR" ]]; then
        warn "Config is not writable by $(id -un): re-run this script without --check to converge ownership, or"
        warn "  sudo chown ${LLAMA_SWAP_CONFIG_OWNER}:${LLAMA_SWAP_CONFIG_OWNER_GROUP} \"${CONFIG_DIR}\" \"${CONFIG_FILE}\" && sudo chmod ${LLAMA_SWAP_CONFIG_MODE} \"${CONFIG_FILE}\""
      fi
    else
      warn "Config file not found at ${CONFIG_FILE}"
    fi
    if grep -q -- '--config-dir' "$SERVICE_FILE"; then
      success "Config fragments loaded from ${LLAMA_SWAP_FRAGMENT_DIR}"
    else
      warn "Service file has no --config-dir — re-run this script to add ${LLAMA_SWAP_FRAGMENT_DIR}"
    fi
    if [[ -x "$LLAMA_SWAP_BIN_PATH" ]]; then
      success "Binary found at ${LLAMA_SWAP_BIN_PATH} ($(llama-swap -version 2>/dev/null || echo 'unknown version'))"
    else
      warn "Binary not found at ${LLAMA_SWAP_BIN_PATH}"
    fi
    exit 0
  else
    warn "No existing installation found."
    info "Run without --check to install."
    exit 0
  fi
fi

# Check for existing service
if [[ -f "$SERVICE_FILE" ]]; then
  warn "Existing systemd service file found at ${SERVICE_FILE}."
  echo ""
  info "Existing config at ${CONFIG_FILE} will be PRESERVED (not overwritten)."
  info "The llama-swap binary will be updated to ${LLAMA_SWAP_VERSION}."
  if [[ "$FORCE" -eq 1 ]]; then
    info "--force flag set — proceeding automatically."
  elif [[ "$INTERACTIVE" == "true" ]]; then
    read -rp "    Re-install and update binary? [y/N] " answer
    if [[ "${answer,,}" != "y" ]]; then
      info "Keeping existing binary and config.yaml; converging the unit."
      converge_existing_install
      exit 0
    fi
  else
    info "Non-interactive: keeping existing binary and config.yaml; converging the unit."
    info "Re-run with --interactive to be asked, or --force to re-install and update the binary."
    converge_existing_install
    exit 0
  fi
  # Stop and disable existing service before re-install
  info "Stopping existing service..."
  # The operator accepted the re-install: from here on the unit is owned by
  # this run, so a later failure must not leave it half-configured running.
  SERVICE_TOUCHED_THIS_RUN=1
  sudo systemctl stop llama-swap 2>/dev/null || true
  sudo systemctl disable llama-swap 2>/dev/null || true
  success "Old service stopped and disabled."
else
  # No existing installation — check port availability
  if ss -tln 2>/dev/null | grep -q ":${LLAMA_SWAP_PORT} " || \
     netstat -tln 2>/dev/null | grep -q ":${LLAMA_SWAP_PORT} "; then
    error "Port ${LLAMA_SWAP_PORT} is already in use. Choose a different LLAMA_SWAP_PORT."
  fi
fi

# ─────────────────────────────────────────────────────────────────────────────
# CREATE DIRECTORIES
# ─────────────────────────────────────────────────────────────────────────────

step "Creating directories at ${LLAMA_SWAP_DIR}"

# Ownership is converged before anything is written into it, so the render
# below lands on a directory the invoking user can write into without sudo.
sudo mkdir -p "$CONFIG_DIR"
converge_config_path "$CONFIG_DIR" "$LLAMA_SWAP_CONFIG_DIR_MODE" "Config dir"
# Must exist before the unit references it (llama-swap fails on a missing --config-dir).
sudo install -d -m 755 "$LLAMA_SWAP_FRAGMENT_DIR"
success "Directories ready."

# ─────────────────────────────────────────────────────────────────────────────
# DOWNLOAD AND INSTALL BINARY
# ─────────────────────────────────────────────────────────────────────────────

step "Downloading llama-swap binary"

SKIP_BINARY_DOWNLOAD=0
if [[ -x "$LLAMA_SWAP_BIN_PATH" ]]; then
  EXISTING_VERSION=$("$LLAMA_SWAP_BIN_PATH" -version 2>/dev/null || echo "unknown")
  info "Existing binary found: ${EXISTING_VERSION}"
  if [[ "$FORCE" -eq 1 ]]; then
    info "--force flag set — proceeding with binary replacement."
  elif [[ "$INTERACTIVE" == "true" ]]; then
    read -rp "    Re-download and replace binary? [y/N] " answer
    if [[ "${answer,,}" != "y" ]]; then
      info "Keeping existing binary. Skipping download."
      SKIP_BINARY_DOWNLOAD=1
    fi
  else
    info "Non-interactive: keeping existing binary (${LLAMA_SWAP_BIN_PATH})."
    info "Re-run with --interactive to be asked, or --force to update it."
    SKIP_BINARY_DOWNLOAD=1
  fi
fi

if [[ "$SKIP_BINARY_DOWNLOAD" -eq 1 ]]; then
  INSTALLED_VERSION=$("$LLAMA_SWAP_BIN_PATH" -version 2>/dev/null || echo "unknown")
  success "Binary unchanged at ${LLAMA_SWAP_BIN_PATH} (version: ${INSTALLED_VERSION})"
else
  # Determine download URL
  if [[ "$LLAMA_SWAP_VERSION" == "latest" ]]; then
    info "Fetching latest release from GitHub..."
    RELEASE_INFO=$(curl -s "https://api.github.com/repos/${GITHUB_REPO}/releases/latest" | jq -r '.tag_name')
    if [[ -z "$RELEASE_INFO" || "$RELEASE_INFO" == "null" ]]; then
      error "Failed to fetch latest release from GitHub. Check network connectivity."
    fi
    LLAMA_SWAP_VERSION="$RELEASE_INFO"
    info "Latest release: ${LLAMA_SWAP_VERSION}"
  fi

  # Build tarball name: llama-swap_<version_without_v>_linux_<arch>.tar.gz
  VERSION_TAG="${LLAMA_SWAP_VERSION#v}"  # strip leading 'v' if present
  TARBALL_NAME="llama-swap_${VERSION_TAG}_linux_${LLAMA_SWAP_ARCH}.tar.gz"
  DOWNLOAD_URL="https://github.com/${GITHUB_REPO}/releases/download/${LLAMA_SWAP_VERSION}/${TARBALL_NAME}"

  info "Downloading from: ${DOWNLOAD_URL}"

  # Download the tar.gz archive to a temp file
  TEMP_TARBALL="$(mktemp /tmp/llama-swap-download.XXXXXX.tar.gz)"
  if ! curl -fsSL --retry 3 --retry-delay 5 -o "$TEMP_TARBALL" "$DOWNLOAD_URL"; then
    error "Failed to download binary archive from ${DOWNLOAD_URL}"
  fi

  # Extract the binary from the archive
  TEMP_EXTRACT_DIR="$(mktemp -d /tmp/llama-swap-extract.XXXXXX)"
  if ! tar -xzf "$TEMP_TARBALL" -C "$TEMP_EXTRACT_DIR"; then
    error "Failed to extract binary archive from ${TEMP_TARBALL}"
  fi

  # Find the extracted binary (it may be named llama-swap inside the tarball)
  TEMP_BIN="$(find "$TEMP_EXTRACT_DIR" -name 'llama-swap' -type f | head -1)"
  if [[ -z "$TEMP_BIN" ]]; then
    error "Could not find 'llama-swap' binary inside extracted archive. Contents:"
    ls -laR "$TEMP_EXTRACT_DIR"
  fi

  # Verify it's a valid ELF binary
  if ! file "$TEMP_BIN" | grep -q "ELF"; then
    error "Extracted file is not a valid ELF binary. Possible corrupted download."
  fi

  # Install to target path
  if [[ -x "$LLAMA_SWAP_BIN_PATH" ]]; then
    info "Replacing existing binary at ${LLAMA_SWAP_BIN_PATH}"
  fi

  sudo install -m 755 "$TEMP_BIN" "$LLAMA_SWAP_BIN_PATH"

  # Cleanup temp files
  rm -f "$TEMP_TARBALL"
  rm -rf "$TEMP_EXTRACT_DIR"

  INSTALLED_VERSION=$("$LLAMA_SWAP_BIN_PATH" -version 2>/dev/null || echo "unknown")
  success "Binary installed at ${LLAMA_SWAP_BIN_PATH} (version: ${INSTALLED_VERSION})"
fi

# ─────────────────────────────────────────────────────────────────────────────
# GENERATE CONFIG.YAML FROM TEMPLATE
# ─────────────────────────────────────────────────────────────────────────────

step "Generating ${CONFIG_FILE}"

if [[ -f "$CONFIG_FILE" ]]; then
  info "Config file already exists at ${CONFIG_FILE}. Skipping generation to preserve existing configuration."
  info "Edit ${CONFIG_FILE} manually if you need to update settings."
else
  export LLAMA_SWAP_HEALTH_TIMEOUT LLAMA_SWAP_LOG_LEVEL LLAMA_SWAP_START_PORT LLAMA_SWAP_GLOBAL_TTL

  # Rendered into a temp file, then installed with the ownership this script's
  # rule asks for. `sudo tee` is what used to make every later run read-only
  # for the operator, and `chmod 644` afterwards leaked whatever apiKeys the
  # box picked up.
  rendered_config="$(mktempfile config.yaml)"
  # shellcheck disable=SC2016  # envsubst wants the literal variable list
  if ! envsubst '${LLAMA_SWAP_HEALTH_TIMEOUT} ${LLAMA_SWAP_LOG_LEVEL} ${LLAMA_SWAP_START_PORT} ${LLAMA_SWAP_GLOBAL_TTL}' \
    < "${TEMPLATE_DIR}/config.yaml" > "$rendered_config"; then
    error "Rendering ${TEMPLATE_DIR}/config.yaml failed"
  fi
  install_config_file "$rendered_config" "$CONFIG_FILE"
  success "Config file created with all available options documented."
  info "Edit ${CONFIG_FILE} to customize model configurations. (owner ${LLAMA_SWAP_CONFIG_OWNER}, mode ${LLAMA_SWAP_CONFIG_MODE})"
fi

# The generation block above installs a fresh file with the right ownership;
# this is what converges one that was already there (--force, or a box that
# predates the rule). It is a no-op when the file is already correct.
converge_config_ownership

# ─────────────────────────────────────────────────────────────────────────────
# GENERATE AND INSTALL SYSTEMD SERVICE
# ─────────────────────────────────────────────────────────────────────────────

step "Generating systemd service file"

render_unit | sudo tee "$SERVICE_FILE" > /dev/null

sudo chmod 644 "$SERVICE_FILE"
success "Service file installed at ${SERVICE_FILE}"

# ─────────────────────────────────────────────────────────────────────────────
# RELOAD SYSTEMD AND START SERVICE
# ─────────────────────────────────────────────────────────────────────────────

step "Reloading systemd daemon"

sudo systemctl daemon-reload
success "Daemon reloaded."

step "Starting llama-swap service"

# This run now owns the unit: a failure from here on may stop/disable it.
SERVICE_TOUCHED_THIS_RUN=1
sudo systemctl enable llama-swap
sudo systemctl start llama-swap
success "Service started and enabled."

# ─────────────────────────────────────────────────────────────────────────────
# WAIT FOR HEALTH CHECK
# ─────────────────────────────────────────────────────────────────────────────

step "Waiting for llama-swap to respond"

MAX_WAIT=120
INTERVAL=5
ELAPSED=0
READY=false

ACCESS_URL="http://localhost:${LLAMA_SWAP_PORT}/health"

while [[ $ELAPSED -lt $MAX_WAIT ]]; do
  HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" "$ACCESS_URL" 2>/dev/null || echo "000")
  if [[ "$HTTP_CODE" == "200" ]]; then
    READY=true
    break
  fi
  echo -ne "\r    Waited ${ELAPSED}s / ${MAX_WAIT}s ... (HTTP ${HTTP_CODE})"
  sleep $INTERVAL
  ELAPSED=$((ELAPSED + INTERVAL))
done

echo ""

if [[ "$READY" == "true" ]]; then
  success "llama-swap is up and responding!"
  SERVICE_TOUCHED_THIS_RUN=0   # proven healthy -> a later failure must not stop the service
else
  warn "llama-swap did not respond within ${MAX_WAIT}s."
  warn "Check service status and logs:"
  warn "  systemctl status llama-swap"
  warn "  journalctl -u llama-swap -n 50"
fi

# ─────────────────────────────────────────────────────────────────────────────
# DISABLE CLEANUP TRAP ON SUCCESS
# ─────────────────────────────────────────────────────────────────────────────

trap - EXIT

# ─────────────────────────────────────────────────────────────────────────────
# SUMMARY
# ─────────────────────────────────────────────────────────────────────────────

echo ""
echo -e "${BOLD}═══════════════════════════════════════════════════${RESET}"
echo -e "${GREEN}${BOLD}  llama-swap setup complete!${RESET}"
echo -e "${BOLD}═══════════════════════════════════════════════════${RESET}"
echo ""

echo -e "  ${BOLD}Web UI${RESET}            http://localhost:${LLAMA_SWAP_PORT}/ui"
echo -e "  ${BOLD}OpenAI API${RESET}        http://localhost:${LLAMA_SWAP_PORT}/v1/chat/completions"
echo -e "  ${BOLD}Health check${RESET}      http://localhost:${LLAMA_SWAP_PORT}/health"
echo -e "  ${BOLD}Running models${RESET}    http://localhost:${LLAMA_SWAP_PORT}/running"
echo -e "  ${BOLD}Config file${RESET}       ${CONFIG_FILE}"
echo -e "  ${BOLD}Config owner${RESET}      ${LLAMA_SWAP_CONFIG_OWNER}:${LLAMA_SWAP_CONFIG_OWNER_GROUP} (mode ${LLAMA_SWAP_CONFIG_MODE}; the service reads it as ${LLAMA_SWAP_USER})"
echo -e "  ${BOLD}Config fragments${RESET}  ${LLAMA_SWAP_FRAGMENT_DIR}"
echo -e "  ${BOLD}Service file${RESET}      ${SERVICE_FILE}"
echo -e "  ${BOLD}Binary${RESET}            ${LLAMA_SWAP_BIN_PATH} (${INSTALLED_VERSION})"
echo -e "  ${BOLD}Listen address${RESET}    ${LLAMA_SWAP_LISTEN_ADDR}"
echo -e "  ${BOLD}Runtime user${RESET}      ${LLAMA_SWAP_USER}"

echo ""
echo -e "${YELLOW}  Next steps:${RESET}"
echo -e "  1. Edit ${CONFIG_FILE} to add your model configurations."
echo -e "  2. Restart the service: sudo systemctl restart llama-swap"
echo -e "  3. Test with: curl http://localhost:${LLAMA_SWAP_PORT}/v1/models"

echo ""
echo -e "${BOLD}Useful commands:${RESET}"
echo -e "  Start:          sudo systemctl start llama-swap"
echo -e "  Stop:           sudo systemctl stop llama-swap"
echo -e "  Restart:        sudo systemctl restart llama-swap"
echo -e "  Enable on boot: sudo systemctl enable llama-swap"
echo -e "  Status:         sudo systemctl status llama-swap"
echo -e "  Follow logs:    sudo journalctl -u llama-swap -f"
echo -e "  Recent logs:    sudo journalctl -u llama-swap --no-pager -n 50"
echo -e "  Check status:   $0 --check"

echo ""
echo -e "${YELLOW}  Note:${RESET}"
echo -e "  The config.yaml contains a comprehensive example with ALL available"
echo -e "  options documented. Uncomment and customize sections as needed."

echo ""
info "llama-swap is now running as a systemd service. Add models to config.yaml and restart to load them."
