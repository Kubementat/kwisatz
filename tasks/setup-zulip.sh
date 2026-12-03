#!/usr/bin/env bash
# shellcheck disable=SC1091
# =============================================================================
# Zulip Chat Setup Script (official multi-container Docker deployment)
# =============================================================================
#
# DESCRIPTION:
#   Deploys a self-hosted Zulip team chat server: the official
#   docker-zulip stack (zulip, postgres, rabbitmq, redis, memcached) rendered
#   from templates/zulip/ with images pinned in versions.yml, bind-mounted
#   under /srv/zulip, optional Traefik integration.
#
# KEY ACTIONS:
#   1. Pre-flight: docker + compose v2, openssl, envsubst, curl; the Traefik
#      proxy network only when ZULIP_TRAEFIK=true
#   2. Secrets: generated once into ${ZULIP_HOME}/.env (mode 600), reused on
#      every re-run (never rotated) and materialised into the mode-600 secret
#      files /run/secrets/zulip__* that the Zulip entrypoint reads
#   3. Renders docker-compose.yml (templates/zulip/), validated against the
#      .env before it replaces the old one
#   4. Converges the stack (`up -d`), health gate (10 min budget — the image
#      start-period is 300 s) + bounded HTTP readiness poll
#   5. First boot (empty postgres datadir): prints the one-time realm
#      creation link, Zulip's documented admin bootstrap
#   6. UFW rules for a published non-loopback HTTP port
#
# IMPORTANT VARIABLES (full list in --help):
#   ZULIP_TRAEFIK            - "true" routes through Traefik (default: false)
#   ZULIP_DOMAIN             - host name (required when ZULIP_TRAEFIK=true)
#   ZULIP_EXTERNAL_HOST      - override of the derived external host name
#   ZULIP_HTTP_PORT          - published HTTP port in direct mode (8473)
#
# DEPENDENCIES:
#   - Docker + Compose v2 (setup-docker.sh); Traefik (setup-traefik.sh) when
#     ZULIP_TRAEFIK=true
#   - openssl, envsubst (gettext-base), curl
#
# OUTPUTS:
#   - ${ZULIP_HOME}/.env, docker-compose.yml, data/, postgres/, rabbitmq/,
#     redis/, secrets/
#   - containers: zulip, zulip-database, zulip-rabbitmq, zulip-redis,
#     zulip-memcached
#
# USAGE:
#   ZULIP_TRAEFIK=true ZULIP_DOMAIN=chat.example.com ./tasks/setup-zulip.sh
#   ./tasks/setup-zulip.sh --help
#
# REFERENCE:
#   README_ZULIP.md, docs/plans/zulip-setup-plan.md,
#   https://zulip.readthedocs.io/projects/docker/en/latest/
#
# =============================================================================

set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# CLEANUP TRAP — handles partial failures
# ─────────────────────────────────────────────────────────────────────────────

# Set to 1 immediately before the first 'up -d' when no stack was running,
# reset to 0 once the stack is proven healthy. The trap tears the stack down
# only while this flag is set, so a late failure never stops a stack that was
# running before this script was invoked. Bind-mounted data is never removed.
STACK_CREATED_THIS_RUN=0

cleanup_on_failure() {
  local exit_code=$?
  (( exit_code == 0 )) && return 0
  if [[ "$STACK_CREATED_THIS_RUN" != 1 ]]; then
    warn "Setup failed (exit code: ${exit_code}). Nothing torn down — this run either never started a stack or the stack was already running before."
    return 0
  fi
  echo ""
  warn "Setup failed (exit code: ${exit_code})! Removing the stack created by this run..."
  if [[ -f "${ZULIP_HOME}/docker-compose.yml" ]]; then
    sudo docker compose -f "${ZULIP_HOME}/docker-compose.yml" --env-file "${ZULIP_HOME}/.env" \
      down --remove-orphans 2>/dev/null || true
    info "Removed partially created stack — data in ${ZULIP_HOME} is preserved."
  fi
}

trap cleanup_on_failure EXIT

# ─────────────────────────────────────────────────────────────────────────────
# COLOURS & HELPERS
# ─────────────────────────────────────────────────────────────────────────────

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

info()    { echo -e "${CYAN}[INFO]${RESET}  $*"; }
success() { echo -e "${GREEN}[OK]${RESET}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${RESET}  $*"; }
error()   { echo -e "${RED}[ERROR]${RESET} $*" >&2; exit 1; }
step()    { echo -e "\n${BOLD}▶ $*${RESET}"; }

# ─────────────────────────────────────────────────────────────────────────────
# ARGUMENT PARSING (--help must not touch .env, so parse before configuration)
# ─────────────────────────────────────────────────────────────────────────────

usage() {
  cat <<EOF
Usage: $0 [OPTIONS]

Deploys a self-hosted Zulip chat server using the official multi-container
Docker deployment (zulip + PostgreSQL + RabbitMQ + Redis + memcached),
converged on re-run, borg-backupable, optionally behind the shared Traefik
proxy. Secrets live in ${ZULIP_HOME:-/srv/zulip}/.env (mode 600) and are
never rotated.

Options:
  --interactive   Offer tear-down/re-create of an existing stack (default:
                  converge). Bind-mounted data is never deleted.
  --force         Re-create all containers on this run (also ZULIP_FORCE=true).
                  Never touches data/, postgres/ or secrets/.
  -h, --help      Show this help and exit

Environment variables:
  ZULIP_HOME           Data directory (default: /srv/zulip)
  ZULIP_TRAEFIK        "true" routes Zulip through Traefik (default: false =
                       direct mode, Zulip is published on ZULIP_HTTP_PORT)
  ZULIP_DOMAIN         Host name Zulip is reached under (REQUIRED when
                       ZULIP_TRAEFIK=true; in direct mode it only feeds the
                       derived EXTERNAL_HOST)
  ZULIP_EXTERNAL_HOST  The host[:port] clients use — must equal the Host
                       header or Zulip answers HTTP 400. Derived when unset:
                       ZULIP_DOMAIN (behind Traefik),
                       <ZULIP_DOMAIN>:<ZULIP_HTTP_PORT>, else
                       localhost:<ZULIP_HTTP_PORT>
  ZULIP_HTTP_PORT      Published HTTP port in direct mode (default: 8473 —
                       pick a free one; ignored behind Traefik)
  ZULIP_HTTP_BIND      Bind address of the published port in direct mode
                       (default: 127.0.0.1; 0.0.0.0 serves the LAN, which is
                       useless unless EXTERNAL_HOST names this machine)
  ZULIP_ADMIN_EMAIL    Support/admin address Zulip sends notifications from
                       (default: zulip-admin@<EXTERNAL_HOST host part> — the
                       image refuses its example default zulip-admin@example.com)
  PROXY_NETWORK        Traefik's external Docker network (default: proxy)
  WAIT_TIMEOUT         Health-gate / readiness budget in seconds
                       (default: 600 — Zulip needs minutes for its first
                       migration pass)
  ZULIP_IMAGE            (default: $(kw_image zulip))
  ZULIP_POSTGRES_IMAGE   (default: $(kw_image zulip-postgres) — HELD, a major
                          needs the documented pg_dump/restore upgrade)
  ZULIP_RABBITMQ_IMAGE   (default: $(kw_image zulip-rabbitmq))
  ZULIP_REDIS_IMAGE      (default: $(kw_image zulip-redis))
  ZULIP_MEMCACHED_IMAGE  (default: $(kw_image zulip-memcached))

Secrets: ZULIP_SECRET_KEY, ZULIP_POSTGRES_PASSWORD, ZULIP_RABBITMQ_PASSWORD,
ZULIP_REDIS_PASSWORD, ZULIP_MEMCACHED_PASSWORD live in
${ZULIP_HOME:-/srv/zulip}/.env (mode 600), generated on the first run and
never rotated; the Zulip container additionally reads them as mode-600
files under secrets/ (mounted at /run/secrets).

Ports: behind Traefik nothing is published (TLS ends at Traefik, the container
stays plain HTTP on 80 with TRUST_GATEWAY_IP=True). In direct mode HTTP is
published on ZULIP_HTTP_BIND:ZULIP_HTTP_PORT. Incoming email (SMTP/25) is not
published by default.
EOF
}

INTERACTIVE=false
FORCE="${ZULIP_FORCE:-false}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --interactive) INTERACTIVE=true ;;
    --force)       FORCE=true ;;
    -h|--help)     usage; exit 0 ;;
    *)             error "Unknown option: $1 (see --help)" ;;
  esac
  shift
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/helpers.sh
source "${SCRIPT_DIR}/../lib/helpers.sh"

# ─────────────────────────────────────────────────────────────────────────────
# CONFIGURATION
# ─────────────────────────────────────────────────────────────────────────────

ZULIP_HOME="${ZULIP_HOME:-/srv/zulip}"
ENV_FILE="${ZULIP_HOME}/.env"
COMPOSE_FILE="${ZULIP_HOME}/docker-compose.yml"
TEMPLATE_DIR="${SCRIPT_DIR}/../templates/zulip"

# The .env is root-owned (mode 600): read it once with sudo cat, parse with
# grep/cut, never source it.
_existing_env=""
if sudo test -f "$ENV_FILE"; then
  _existing_env="$(sudo cat "$ENV_FILE")"
fi
_stored() { grep -m1 "^${1}=" <<<"$_existing_env" | cut -d= -f2- || true; }

ZULIP_TRAEFIK="${ZULIP_TRAEFIK:-false}"
[[ "$ZULIP_TRAEFIK" == "true" || "$ZULIP_TRAEFIK" == "false" ]] \
  || error "ZULIP_TRAEFIK must be true or false (got '${ZULIP_TRAEFIK}')"
[[ "$FORCE" == "true" || "$FORCE" == "false" ]] \
  || error "ZULIP_FORCE/--force must be true or false (got '${FORCE}')"

PROXY_NETWORK="${PROXY_NETWORK:-proxy}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-600}"
ZULIP_HTTP_PORT="${ZULIP_HTTP_PORT:-8473}"
[[ "$ZULIP_HTTP_PORT" =~ ^[0-9]+$ ]] \
  || error "ZULIP_HTTP_PORT must be a number (got '${ZULIP_HTTP_PORT}')"
ZULIP_HTTP_BIND="${ZULIP_HTTP_BIND:-127.0.0.1}"

ZULIP_DOMAIN="${ZULIP_DOMAIN:-}"
if [[ "$ZULIP_TRAEFIK" == "true" ]]; then
  [[ -n "$ZULIP_DOMAIN" ]] \
    || error "ZULIP_DOMAIN is required when ZULIP_TRAEFIK=true (e.g. ZULIP_DOMAIN=chat.example.com)"
fi
[[ -z "$ZULIP_DOMAIN" || "$ZULIP_DOMAIN" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] \
  || error "ZULIP_DOMAIN '${ZULIP_DOMAIN}' is not a valid host name"

# EXTERNAL_HOST must equal the Host header the browser sends; derive it from
# the mode, with an explicit override for unusual setups.
EXTERNAL_HOST="${ZULIP_EXTERNAL_HOST:-$(_stored ZULIP_EXTERNAL_HOST)}"
if [[ -z "$EXTERNAL_HOST" ]]; then
  if [[ "$ZULIP_TRAEFIK" == "true" ]]; then
    EXTERNAL_HOST="$ZULIP_DOMAIN"
  elif [[ -n "$ZULIP_DOMAIN" ]]; then
    EXTERNAL_HOST="${ZULIP_DOMAIN}:${ZULIP_HTTP_PORT}"
  else
    EXTERNAL_HOST="localhost:${ZULIP_HTTP_PORT}"
  fi
fi
[[ "$EXTERNAL_HOST" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:[0-9]+)?$ ]] \
  || error "EXTERNAL_HOST '${EXTERNAL_HOST}' must be a host name or host:port"

# The image refuses to boot while its admin address is the example value
# zulip-admin@example.com (Django system check zulip.E001) — derive a real one.
ZULIP_ADMIN_EMAIL="${ZULIP_ADMIN_EMAIL:-zulip-admin@${EXTERNAL_HOST%%:*}}"
[[ "$ZULIP_ADMIN_EMAIL" =~ ^[^[:space:]@]+@[^[:space:]@]+$ ]] \
  || error "ZULIP_ADMIN_EMAIL '${ZULIP_ADMIN_EMAIL}' must be a plain email address"

# Pinned images (versions.yml); never start a newer-major postgres against an
# older datadir (the HELD comment and renovate rule keep 14 as far as it goes).
ZULIP_IMAGE="${ZULIP_IMAGE:-$(kw_image zulip)}"
ZULIP_POSTGRES_IMAGE="${ZULIP_POSTGRES_IMAGE:-$(kw_image zulip-postgres)}"
ZULIP_RABBITMQ_IMAGE="${ZULIP_RABBITMQ_IMAGE:-$(kw_image zulip-rabbitmq)}"
ZULIP_REDIS_IMAGE="${ZULIP_REDIS_IMAGE:-$(kw_image zulip-redis)}"
ZULIP_MEMCACHED_IMAGE="${ZULIP_MEMCACHED_IMAGE:-$(kw_image zulip-memcached)}"
for _i in ZULIP_IMAGE ZULIP_POSTGRES_IMAGE ZULIP_RABBITMQ_IMAGE ZULIP_REDIS_IMAGE \
          ZULIP_MEMCACHED_IMAGE; do
  warn_moving_image "${!_i}" "$_i"
done

# ── Secrets: reuse-first, never rotated ─────────────────────────────────────
# Explicit env wins, else the stored .env value, else a fresh random value.
_env_reuse() { # <VAR_NAME> [generator...]
  local __n="$1" __old; shift
  [[ -n "${!__n:-}" ]] && return 0
  __old="$(_stored "$__n")"
  if [[ -n "$__old" ]]; then
    printf -v "$__n" '%s' "$__old"
  else
    printf -v "$__n" '%s' "$("$@")"
  fi
}
_hex32() { openssl rand -hex 32; }

_env_reuse ZULIP_SECRET_KEY           _hex32
_env_reuse ZULIP_POSTGRES_PASSWORD    _hex32
_env_reuse ZULIP_RABBITMQ_PASSWORD    _hex32
_env_reuse ZULIP_REDIS_PASSWORD       _hex32
_env_reuse ZULIP_MEMCACHED_PASSWORD   _hex32

# ─────────────────────────────────────────────────────────────────────────────
# PRE-FLIGHT CHECKS
# ─────────────────────────────────────────────────────────────────────────────

step "Running pre-flight checks"

run_preflight_checks
COMPOSE_VERSION="$(sudo docker compose version --short 2>/dev/null || echo 0)"
[[ "${COMPOSE_VERSION%%.*}" -ge 2 ]] 2>/dev/null \
  || error "Docker Compose v2 is required (found: ${COMPOSE_VERSION})"
command -v envsubst &>/dev/null \
  || error "envsubst is not installed (sudo apt-get install gettext-base)"
success "Docker $(sudo docker version --format '{{.Server.Version}}'), Compose ${COMPOSE_VERSION}, openssl, envsubst, curl."

if [[ "$ZULIP_TRAEFIK" == "true" ]]; then
  ensure_proxy_network   # exits with "run setup-traefik.sh first" when missing
fi

# ─────────────────────────────────────────────────────────────────────────────
# EXISTING STACK (converge by default)
# ─────────────────────────────────────────────────────────────────────────────

step "Checking for an existing Zulip stack"

_dc() { sudo docker compose -f "$COMPOSE_FILE" --env-file "$ENV_FILE" "$@"; }

STACK_WAS_RUNNING=false
FIRST_BOOT=true
if sudo test -s "${ZULIP_HOME}/postgres/PG_VERSION"; then
  FIRST_BOOT=false   # postgres has initialised its datadir at some point
fi
if sudo test -f "$COMPOSE_FILE"; then
  [[ -n "$(_dc ps -q 2>/dev/null || true)" ]] && STACK_WAS_RUNNING=true
  info "Existing stack found (${COMPOSE_FILE}) — converging: config re-rendered,"
  info "stored secrets reused, 'docker compose up -d' reconciles only what changed."
  if [[ "$INTERACTIVE" == "true" ]]; then
    read -rp "    Converge (default) or tear down and re-create? [c/r] " _answer
    if [[ "${_answer,,}" == "r" ]]; then
      STACK_CREATED_THIS_RUN=1
      info "Stopping and removing the containers (data in ${ZULIP_HOME} is kept)..."
      _dc down --remove-orphans || true
      STACK_WAS_RUNNING=false
    fi
  fi
else
  info "No existing stack — fresh install."
fi

# ─────────────────────────────────────────────────────────────────────────────
# DIRECTORIES
# ─────────────────────────────────────────────────────────────────────────────

step "Creating ${ZULIP_HOME}"

_dir() { # <mode> <uid> <dir...>
  local mode="$1" uid="$2"; shift 2
  sudo install -d -m "$mode" "$@"
  sudo chown "${uid}:${uid}" "$@"
}
_dir 755 0 "$ZULIP_HOME" "${ZULIP_HOME}/data"
_dir 700 0 "${ZULIP_HOME}/secrets"
# The postgres image owns/inits postgres/ itself — create it, never touch it.
sudo mkdir -p "${ZULIP_HOME}/postgres"
# rabbitmq and redis run as uid 999 inside their containers
_dir 700 999 "${ZULIP_HOME}/rabbitmq" "${ZULIP_HOME}/redis"
success "Directory tree ready."

# ─────────────────────────────────────────────────────────────────────────────
# SECRETS → .env (mode 600) → secret files
# ─────────────────────────────────────────────────────────────────────────────

step "Writing secrets to ${ENV_FILE}"

_env_new="$(mktemp)"
{
  printf '# Zulip environment — KEEP THIS FILE SECURE (mode 600)\n'
  printf '# Written by tasks/setup-zulip.sh; values are reused on every re-run.\n\n'
  printf 'ZULIP_SECRET_KEY=%s\n' "$ZULIP_SECRET_KEY"
  printf 'ZULIP_POSTGRES_PASSWORD=%s\n' "$ZULIP_POSTGRES_PASSWORD"
  printf 'ZULIP_RABBITMQ_PASSWORD=%s\n' "$ZULIP_RABBITMQ_PASSWORD"
  printf 'ZULIP_REDIS_PASSWORD=%s\n' "$ZULIP_REDIS_PASSWORD"
  printf 'ZULIP_MEMCACHED_PASSWORD=%s\n' "$ZULIP_MEMCACHED_PASSWORD"
} > "$_env_new"
if sudo test -f "$ENV_FILE" && ! sudo cmp -s "$_env_new" "$ENV_FILE"; then
  warn "${ENV_FILE} changes — previous version kept as ${ENV_FILE}.bak"
  sudo install -m 600 "$ENV_FILE" "${ENV_FILE}.bak"
fi
if ! sudo test -f "$ENV_FILE" || ! sudo cmp -s "$_env_new" "$ENV_FILE"; then
  sudo install -m 600 "$_env_new" "$ENV_FILE"
fi
rm -f "$_env_new"
success "Secrets stored in ${ENV_FILE} (mode 600)."

# The Zulip entrypoint reads /run/secrets/zulip__<key> files and refuses any
# value containing a newline — hence printf '%s' with no trailing newline.
step "Materialising secret files"
_install_secret() { # <value> <name-under-secrets/>
  local tmp
  tmp="$(mktemp)"
  printf '%s' "$1" > "$tmp"
  if ! sudo test -f "${ZULIP_HOME}/secrets/$2" || ! sudo cmp -s "$tmp" "${ZULIP_HOME}/secrets/$2"; then
    sudo install -m 600 "$tmp" "${ZULIP_HOME}/secrets/$2"
    info "Wrote secrets/$2"
  fi
  sudo chown root:root "${ZULIP_HOME}/secrets/$2"
  sudo chmod 600 "${ZULIP_HOME}/secrets/$2"
  rm -f "$tmp"
}
_install_secret "$ZULIP_SECRET_KEY"         zulip__secret_key
_install_secret "$ZULIP_POSTGRES_PASSWORD"  zulip__postgres_password
_install_secret "$ZULIP_RABBITMQ_PASSWORD"  zulip__rabbitmq_password
_install_secret "$ZULIP_REDIS_PASSWORD"     zulip__redis_password
_install_secret "$ZULIP_MEMCACHED_PASSWORD" zulip__memcached_password
success "Secret files up to date (mode 600)."

# ─────────────────────────────────────────────────────────────────────────────
# RENDER CONFIGURATION (templates/zulip/, explicit envsubst variable list)
# ─────────────────────────────────────────────────────────────────────────────

step "Rendering configuration"

# Conditional compose fragments (flow style — the template keeps these in
# value position so it stays parseable YAML before substitution). The heredoc
# keeps the literal double quotes and the escaped backticks (Traefik rule
# syntax) out of the assignment literals.
if [[ "$ZULIP_TRAEFIK" == "true" ]]; then
  ZULIP_NETWORKS="{zulip: {external: false}, ${PROXY_NETWORK}: {external: true}}"
  ZULIP_NETS="[zulip, ${PROXY_NETWORK}]"
  ZULIP_PORTS="[]"
  ZULIP_LABELS="$(cat <<EOF
["traefik.enable=true", "traefik.docker.network=${PROXY_NETWORK}", "traefik.http.routers.zulip.rule=Host(\`${ZULIP_DOMAIN}\`)", "traefik.http.routers.zulip.entrypoints=websecure", "traefik.http.routers.zulip.tls=true", "traefik.http.routers.zulip.tls.certresolver=letsencrypt", "traefik.http.services.zulip.loadbalancer.server.port=80"]
EOF
)"
  TRUST_GATEWAY_IP="True"
else
  ZULIP_NETWORKS="{zulip: {external: false}}"
  ZULIP_NETS="[zulip]"
  ZULIP_PORTS="["${ZULIP_HTTP_BIND}:${ZULIP_HTTP_PORT}:80"]"
  ZULIP_LABELS="[]"
  TRUST_GATEWAY_IP=""
fi

export ZULIP_HOME ZULIP_IMAGE ZULIP_POSTGRES_IMAGE ZULIP_RABBITMQ_IMAGE \
  ZULIP_REDIS_IMAGE ZULIP_MEMCACHED_IMAGE EXTERNAL_HOST ZULIP_ADMIN_EMAIL \
  TRUST_GATEWAY_IP ZULIP_NETWORKS ZULIP_NETS ZULIP_PORTS ZULIP_LABELS

# Only these names are substituted; every other $-string (the secret tokens,
# the $$ shell escapes) stays literal in the rendered file.
# shellcheck disable=SC2016
_LAYOUT_VARS='${ZULIP_HOME} ${ZULIP_IMAGE} ${ZULIP_POSTGRES_IMAGE} ${ZULIP_RABBITMQ_IMAGE} ${ZULIP_REDIS_IMAGE} ${ZULIP_MEMCACHED_IMAGE} ${EXTERNAL_HOST} ${ZULIP_ADMIN_EMAIL} ${TRUST_GATEWAY_IP} ${ZULIP_NETWORKS} ${ZULIP_NETS} ${ZULIP_PORTS} ${ZULIP_LABELS}'

_tmp="$(mktemp)"
envsubst "$_LAYOUT_VARS" < "${TEMPLATE_DIR}/docker-compose.yml" > "$_tmp"
sudo docker compose -f "$_tmp" --env-file "$ENV_FILE" --project-directory "$ZULIP_HOME" config -q \
  || error "Rendered docker-compose.yml does not validate (see above)"
if ! sudo test -f "$COMPOSE_FILE" || ! sudo cmp -s "$_tmp" "$COMPOSE_FILE"; then
  sudo install -m 644 "$_tmp" "$COMPOSE_FILE"
  info "Installed ${COMPOSE_FILE}"
fi
rm -f "$_tmp"
success "Configuration rendered."

# ─────────────────────────────────────────────────────────────────────────────
# PULL & START
# ─────────────────────────────────────────────────────────────────────────────

step "Pulling images (the Zulip image is large)"
_dc pull -q
success "Images ready."

step "Starting the Zulip stack"
[[ "$STACK_WAS_RUNNING" == "true" ]] || STACK_CREATED_THIS_RUN=1
_up_args=(up -d --remove-orphans)
[[ "$FORCE" == "true" ]] && _up_args+=(--force-recreate)
_dc "${_up_args[@]}"

# Health gate: the app image declares a HEALTHCHECK with a 300 s start period
# (migrations run during startup), so wait_for_healthy must tolerate
# 'starting' for minutes — WAIT_TIMEOUT defaults to 600.
mapfile -t _ids < <(_dc ps -q)
wait_for_healthy "$WAIT_TIMEOUT" "${_ids[@]}" \
  || error "Zulip stack did not come up — see the status output above"

# ─────────────────────────────────────────────────────────────────────────────
# READINESS
# ─────────────────────────────────────────────────────────────────────────────

step "Waiting for Zulip to answer HTTP"

# /health inside the container is exactly what the image's own HEALTHCHECK
# checks — it answers regardless of the Host header.
waited=0
until sudo docker exec zulip curl -fsS http://localhost/health >/dev/null 2>&1; do
  (( waited >= WAIT_TIMEOUT )) \
    && error "Zulip /health did not answer within ${WAIT_TIMEOUT}s — check: sudo docker compose -f ${COMPOSE_FILE} logs zulip"
  sleep 5; waited=$(( waited + 5 ))
done
success "Zulip /health ready."

if [[ "$ZULIP_TRAEFIK" != "true" ]]; then
  # Any HTTP answer from the published port proves the host→container mapping
  # (nginx refuses connection-less). A 2xx/3xx there is only expected once a
  # realm exists — a fresh install answers 404/500 on / while the realm
  # creation link below is unused, and /health is ACLed to container-internal
  # checks — so no response is the failure signal, not the status code.
  waited=0
  until code="$(curl -s -o /dev/null --max-time 10 -w '%{http_code}' \
                  -H "Host: ${EXTERNAL_HOST}" "http://127.0.0.1:${ZULIP_HTTP_PORT}/" 2>/dev/null || true)" \
        && [[ -n "$code" && "$code" != "000" ]]; do
    (( waited >= WAIT_TIMEOUT )) \
      && error "Zulip never answered HTTP on 127.0.0.1:${ZULIP_HTTP_PORT} (Host: ${EXTERNAL_HOST}) within ${WAIT_TIMEOUT}s — check: sudo docker compose -f ${COMPOSE_FILE} logs zulip"
    sleep 5; waited=$(( waited + 5 ))
  done
  success "Zulip answers HTTP on http://${EXTERNAL_HOST}."
  if [[ "$code" == "400" ]]; then
    warn "Root answers 400 for Host ${EXTERNAL_HOST} — if that is not the"
    warn "fresh-install state without a realm, verify ZULIP_EXTERNAL_HOST/ZULIP_DOMAIN."
  fi
else
  warn "Routes through Traefik are not verified here — until DNS points here and"
  warn "Let's Encrypt has issued a certificate, https://${ZULIP_DOMAIN} may fail."
  warn "Re-run once DNS is in place to verify."
fi
STACK_CREATED_THIS_RUN=0   # proven up: a later failure must not tear it down

# ─────────────────────────────────────────────────────────────────────────────
# FIRST BOOT: one-time realm creation link (documented admin bootstrap)
# ─────────────────────────────────────────────────────────────────────────────

REALM_LINK=""
if [[ "$FIRST_BOOT" == "true" ]]; then
  step "First boot: generating the one-time realm creation link"
  link_out="$(_dc exec -T zulip /sbin/entrypoint.sh app:managepy generate_realm_creation_link 2>&1)" \
    || warn "generate_realm_creation_link failed — generate the link manually:\n  sudo docker compose -f ${COMPOSE_FILE} exec zulip /sbin/entrypoint.sh app:managepy generate_realm_creation_link"
  REALM_LINK="$(grep -oE 'https?://[^[:space:]"<>]+' <<<"$link_out" | head -1 || true)"
  if [[ -n "$REALM_LINK" ]]; then
    success "Realm creation link generated."
  else
    warn "No link found in the command output — generate it manually:\n  sudo docker compose -f ${COMPOSE_FILE} --env-file ${ENV_FILE} exec zulip /sbin/entrypoint.sh app:managepy generate_realm_creation_link"
  fi
fi

# ─────────────────────────────────────────────────────────────────────────────
# FIREWALL
# ─────────────────────────────────────────────────────────────────────────────

if [[ "$ZULIP_TRAEFIK" == "true" ]]; then
  step "Skipping UFW (Traefik owns 80/443, nothing published)"
elif [[ "$ZULIP_HTTP_BIND" == "127.0.0.1" || "$ZULIP_HTTP_BIND" == "localhost" ]]; then
  step "Skipping UFW (HTTP bound to loopback only)"
else
  ufw_firewall_section "Zulip (HTTP)" "$ZULIP_HTTP_PORT" tcp "zulip http"
  warn "Docker-published ports bypass UFW INPUT rules — ${ZULIP_HTTP_PORT}/tcp is"
  warn "reachable whenever the host is."
fi

trap - EXIT

# ─────────────────────────────────────────────────────────────────────────────
# SUMMARY
# ─────────────────────────────────────────────────────────────────────────────

echo ""
echo -e "${BOLD}═══════════════════════════════════════════════════${RESET}"
echo -e "${GREEN}${BOLD}  Zulip setup complete!${RESET}"
echo -e "${BOLD}═══════════════════════════════════════════════════${RESET}"
echo ""
if [[ "$ZULIP_TRAEFIK" == "true" ]]; then
  echo -e "  ${BOLD}URL${RESET}              https://${ZULIP_DOMAIN}"
else
  echo -e "  ${BOLD}URL${RESET}              http://${EXTERNAL_HOST}  (Host header must match exactly)"
fi
echo -e "  ${BOLD}EXTERNAL_HOST${RESET}      ${EXTERNAL_HOST}   (Zulip answers 400 for other Host headers)"
echo -e "  ${BOLD}Data / secrets${RESET}     ${ZULIP_HOME}  (secrets: ${ENV_FILE}, mode 600)"
echo -e "  ${BOLD}Compose file${RESET}       ${COMPOSE_FILE}"
echo ""
if [[ -n "$REALM_LINK" ]]; then
  echo -e "${YELLOW}  One-time realm creation link (open it to create your organisation):${RESET}"
  echo -e "  ${REALM_LINK}"
  echo ""
else
  echo -e "${YELLOW}  Regenerate the realm creation link with:${RESET}"
  echo -e "  sudo docker compose -f ${COMPOSE_FILE} --env-file ${ENV_FILE} exec zulip \\"
  echo -e "      /sbin/entrypoint.sh app:managepy generate_realm_creation_link"
  echo ""
fi
echo -e "${YELLOW}  Next steps:${RESET}"
echo -e "  First boot      : open the creation link, set up your organisation"
echo -e "  DNS (Traefik)   : point ${ZULIP_DOMAIN:-<your domain>} at this host, re-run to verify"
echo -e "  Backups         : add 'zulip' to BACKUP_SERVICES (setup-backup-client.sh --services zulip)"
echo -e "  Upgrades        : bump versions.yml (compose up runs migrations); read README_ZULIP.md"
echo ""
echo -e "${BOLD}Useful commands:${RESET}"
echo -e "  Logs     : sudo docker compose -f ${COMPOSE_FILE} logs -f zulip"
echo -e "  Restart  : sudo docker compose -f ${COMPOSE_FILE} restart"
echo -e "  Shell    : sudo docker compose -f ${COMPOSE_FILE} exec zulip bash"
echo -e "  Backup   : sudo docker compose -f ${COMPOSE_FILE} exec zulip /sbin/entrypoint.sh app:backup"
echo ""
