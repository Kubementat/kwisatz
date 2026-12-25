#!/usr/bin/env bash
# shellcheck shell=bash
# =============================================================================
# setup-ace-music-flash.sh — ACE Music V1 Flash as a native systemd service
# =============================================================================
#
# x86_64 AMD: install the checksum-verified release CLI and a ROCm Python
# environment. The language-model backend defaults to nanovllm; the upstream
# ROCm vLLM wheel is installed only when ACE_FLASH_LM_BACKEND=vllm.
#
# aarch64 NVIDIA: build the CLI from the pinned source with Cargo and use the
# locked PyTorch/vLLM Python environment. There is no ARM64 release CLI.
#
# The HTTP API is always loopback-only. Use an SSH tunnel for remote access.
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"
LIB_PATH="$(realpath "${SCRIPT_DIR}/../lib/helpers.sh")"
TEMPLATE_DIR="$(realpath "${SCRIPT_DIR}/../templates/ace-music-flash")"

# shellcheck disable=SC1090
source "${LIB_PATH}" || {
  echo "[ERROR] Shared library not found: ${LIB_PATH}" >&2
  exit 1
}

ACE_FLASH_VERSION="${ACE_FLASH_VERSION:-$(kw_version ace-music-flash)}"
ACE_FLASH_UV_VERSION="${ACE_FLASH_UV_VERSION:-$(kw_version ace-music-flash-uv)}"
ACE_FLASH_PYTHON_ROCM_VERSION="${ACE_FLASH_PYTHON_ROCM_VERSION:-$(kw_version ace-music-flash-python-rocm)}"
ACE_FLASH_PYTHON_CUDA_VERSION="${ACE_FLASH_PYTHON_CUDA_VERSION:-$(kw_version ace-music-flash-python-cuda)}"
ACE_FLASH_RUST_VERSION="${ACE_FLASH_RUST_VERSION:-$(kw_version ace-music-flash-rust)}"
ACE_FLASH_ROCM_TORCH_VERSION="${ACE_FLASH_ROCM_TORCH_VERSION:-$(kw_version ace-music-flash-torch-rocm)}"
ACE_FLASH_ROCM_TORCH_AUDIO_VERSION="${ACE_FLASH_ROCM_TORCH_AUDIO_VERSION:-$(kw_version ace-music-flash-torchaudio-rocm)}"
ACE_FLASH_ROCM_TORCH_VISION_VERSION="${ACE_FLASH_ROCM_TORCH_VISION_VERSION:-$(kw_version ace-music-flash-torchvision-rocm)}"
ACE_FLASH_ROCM_VLLM_VERSION="${ACE_FLASH_ROCM_VLLM_VERSION:-$(kw_version ace-music-flash-vllm-rocm)}"

ACE_FLASH_REPO_URL="https://github.com/ACE-Music/ACE-Music-V1-Flash.git"
ACE_FLASH_HOME="${ACE_FLASH_HOME:-/opt/ace-music-flash}"
ACE_FLASH_SRC="${ACE_FLASH_HOME}/src"
ACE_FLASH_BIN_DIR="${ACE_FLASH_HOME}/bin"
ACE_FLASH_BIN="${ACE_FLASH_BIN_DIR}/acemusic"
ACE_FLASH_UV_BIN="${ACE_FLASH_HOME}/tools/uv"
ACE_FLASH_MODELS="${ACE_FLASH_MODELS:-/srv/ace-music/models}"
ACE_FLASH_SONGS="${ACE_FLASH_SONGS:-/srv/ace-music/songs}"
ACE_FLASH_ENV_FILE="${ACE_FLASH_HOME}/.env"
ACE_FLASH_VERSION_MARKER="${ACE_FLASH_HOME}/.installed-version"
ACE_FLASH_CONFIG_MARKER="${ACE_FLASH_HOME}/.installed-config"
ACE_FLASH_SERVICE_NAME="ace-music-flash"
ACE_FLASH_SERVICE_FILE="/etc/systemd/system/${ACE_FLASH_SERVICE_NAME}.service"
ACE_FLASH_USER="${SUDO_USER:-$(id -un)}"

ACE_FLASH_MODE="${ACE_FLASH_MODE:-server}"
ACE_FLASH_PORT="${ACE_FLASH_PORT-23765}"
ACE_FLASH_GPU_VENDOR="${ACE_FLASH_GPU_VENDOR:-auto}"
ACE_FLASH_LM_BACKEND="${ACE_FLASH_LM_BACKEND:-auto}"
ACE_FLASH_BITS="${ACE_FLASH_BITS:-}"
ACE_FLASH_PYTHON="${ACE_FLASH_PYTHON:-}"
ACE_FLASH_SMOKE_TEST="${ACE_FLASH_SMOKE_TEST:-true}"
ACE_FLASH_SMOKE_TIMEOUT="${ACE_FLASH_SMOKE_TIMEOUT:-1200}"
ACE_FLASH_START_TIMEOUT="${ACE_FLASH_START_TIMEOUT:-900}"
ACE_FLASH_LD_PRELOAD="${ACE_FLASH_LD_PRELOAD:-false}"
ACE_FLASH_ROCM_TORCH_INDEX="${ACE_FLASH_ROCM_TORCH_INDEX:-https://download.pytorch.org/whl/rocm7.14}"
ACE_FLASH_ROCM_VLLM_INDEX="${ACE_FLASH_ROCM_VLLM_INDEX:-$(kw_pin ace-music-flash-vllm-rocm package)}"

FORCE_INSTALL=false
NEED_INSTALL=true
SERVICE_CHANGED=false
SERVICE_GROUP=""
ACE_FLASH_INSTALL_CONFIG=""

show_help() {
  cat <<EOF
Usage: setup-ace-music-flash.sh [OPTIONS]

Install ACE Music V1 Flash natively and run ace-music-flash.service. The API
is loopback-only (127.0.0.1); use an SSH tunnel for remote access. Docker is
not used. Run as a regular user; sudo is used for system paths and systemd.

Options:
  --force    Reinstall the CLI and Python environment even when markers match
  --help     Display this help message (-h)

Environment variables (all optional):
  ACE_FLASH_MODE             server (default; the only supported mode)
  ACE_FLASH_VERSION          Upstream tag (default: $(kw_version ace-music-flash))
  ACE_FLASH_HOME             Install root (default: /opt/ace-music-flash)
  ACE_FLASH_MODELS           Model directory (default: /srv/ace-music/models)
  ACE_FLASH_SONGS            Song library directory (default: /srv/ace-music/songs)
  ACE_FLASH_PORT             Listen port (default: 23765; empty selects a free
                             port from upstream's 23765-23784 range)
  ACE_FLASH_GPU_VENDOR       auto (default), amd, or nvidia. Supported routes:
                             x86_64 AMD and aarch64 NVIDIA.
  ACE_FLASH_LM_BACKEND       auto (default), nanovllm, vllm, or transformers.
                             AMD auto selects nanovllm; NVIDIA auto selects vllm.
  ACE_FLASH_BITS             Optional LM precision: 4, 8, or 16 (default: empty)
  ACE_FLASH_PYTHON           Existing inference interpreter override; when set,
                             the managed Python environment is not created
  ACE_FLASH_SMOKE_TEST       true (default) waits for readiness and generates a
                             10-second FLAC example; false skips both checks
  ACE_FLASH_SMOKE_TIMEOUT    Readiness/generation timeout in seconds (default: 1200)
  ACE_FLASH_START_TIMEOUT    systemd start timeout in seconds (default: 900)
  ACE_FLASH_LD_PRELOAD       true adds the opt-in host HSA LD_PRELOAD workaround
                             on AMD; it is ignored on NVIDIA (default: false)
  ACE_FLASH_ROCM_TORCH_INDEX Override the ROCm PyTorch wheel index
  ACE_FLASH_ROCM_VLLM_INDEX  Override the ROCm vLLM wheel index

The release CLI is SHA-256 verified on x86_64 AMD. ARM64 NVIDIA builds with
cargo build --release --locked using the pinned Rust toolchain. Re-runs converge
the source, unit, environment file, and service; model downloads are resumable.

Examples:
  ./setup-ace-music-flash.sh
  ACE_FLASH_LM_BACKEND=vllm ./setup-ace-music-flash.sh
  ACE_FLASH_PORT= ./setup-ace-music-flash.sh
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --force)
      FORCE_INSTALL=true
      shift
      ;;
    --help|-h)
      show_help
      exit 0
      ;;
    *)
      error "Unknown option: $1. Use --help for usage information."
      ;;
  esac
done

validate_positive_integer() {
  local name="$1" value="$2"
  if ! [[ "$value" =~ ^[0-9]+$ ]] || (( 10#$value < 1 )); then
    error "${name} must be a positive integer (got: ${value})"
  fi
}

# ---------------------------------------------------------------------------
# Pre-flight and platform selection
# ---------------------------------------------------------------------------
step "Running pre-flight checks"

if [[ $EUID -eq 0 && -z "${SUDO_USER:-}" ]]; then
  error "Run as a regular user with sudo; do not run this task directly as root."
fi
if [[ $EUID -ne 0 || "${ACE_FLASH_USER}" != "$(id -un)" ]]; then
  command -v sudo &>/dev/null \
    || error "sudo is required for system paths and systemd."
fi
if ! id "$ACE_FLASH_USER" &>/dev/null; then
  error "Service user does not exist: ${ACE_FLASH_USER}"
fi
SERVICE_GROUP="$(id -gn "$ACE_FLASH_USER")"

for tool in curl git tar sha256sum jq envsubst systemctl timeout; do
  command -v "$tool" &>/dev/null \
    || error "${tool} is not installed — required by this task."
done

if [[ "$ACE_FLASH_MODE" != server ]]; then
  error "ACE_FLASH_MODE must be 'server' (got: ${ACE_FLASH_MODE})"
fi
if [[ ! "$ACE_FLASH_VERSION" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]]; then
  error "ACE_FLASH_VERSION must be a tag/ref-shaped value (got: ${ACE_FLASH_VERSION})"
fi
for path in "$ACE_FLASH_HOME" "$ACE_FLASH_MODELS" "$ACE_FLASH_SONGS" "$ACE_FLASH_PYTHON"; do
  if [[ -n "$path" && "$path" =~ [[:space:]] ]]; then
    error "Installation paths must not contain whitespace: ${path}"
  fi
done
if [[ -n "$ACE_FLASH_PORT" ]]; then
  if ! [[ "$ACE_FLASH_PORT" =~ ^[0-9]+$ ]] \
    || (( 10#$ACE_FLASH_PORT < 1 || 10#$ACE_FLASH_PORT > 65535 )); then
    error "ACE_FLASH_PORT must be empty or a number between 1 and 65535 (got: ${ACE_FLASH_PORT})"
  fi
fi
validate_positive_integer ACE_FLASH_SMOKE_TIMEOUT "$ACE_FLASH_SMOKE_TIMEOUT"
validate_positive_integer ACE_FLASH_START_TIMEOUT "$ACE_FLASH_START_TIMEOUT"
case "$ACE_FLASH_GPU_VENDOR" in auto|amd|nvidia) ;; *) error "ACE_FLASH_GPU_VENDOR must be auto, amd, or nvidia" ;; esac
case "$ACE_FLASH_LM_BACKEND" in auto|nanovllm|vllm|transformers) ;; *) error "ACE_FLASH_LM_BACKEND must be auto, nanovllm, vllm, or transformers" ;; esac
case "$ACE_FLASH_BITS" in ""|4|8|16) ;; *) error "ACE_FLASH_BITS must be empty, 4, 8, or 16" ;; esac
case "$ACE_FLASH_SMOKE_TEST" in true|false) ;; *) error "ACE_FLASH_SMOKE_TEST must be true or false" ;; esac
case "$ACE_FLASH_LD_PRELOAD" in true|false) ;; *) error "ACE_FLASH_LD_PRELOAD must be true or false" ;; esac
if [[ -n "$ACE_FLASH_PYTHON" && ( "$ACE_FLASH_PYTHON" != /* || ! -x "$ACE_FLASH_PYTHON" ) ]]; then
  error "ACE_FLASH_PYTHON must name an executable absolute interpreter path"
fi

success "Pre-flight checks passed"

# Run a command as the systemd user without sourcing the environment file.
as_service_user() {
  if [[ "$(id -un)" == "$ACE_FLASH_USER" ]]; then
    "$@"
  else
    sudo -u "$ACE_FLASH_USER" -H "$@"
  fi
}

# Use the same state directory for the daemon, downloads, and ps discovery.
# Later KEY=VALUE assignments can deliberately set ACEMUSIC_HOST for a client.
as_service_user_state() {
  as_service_user env -u ACEMUSIC_HOST -u ACEMUSIC_ALLOWED_HOSTS \
    "HOME=${ACE_FLASH_HOME}/home" \
    "XDG_CONFIG_HOME=${ACE_FLASH_HOME}/config" \
    "XDG_DATA_HOME=${ACE_FLASH_HOME}/data" "$@"
}

# Run a command from the pinned source checkout with the user's tool paths.
as_service_user_in_src() {
  as_service_user bash -c '
    set -e
    export PATH="$HOME/.local/bin:$HOME/.cargo/bin:$PATH"
    cd "$1"
    shift
    exec "$@"
  ' _ "$ACE_FLASH_SRC" "$@"
}

files_equal() {
  if [[ "$(id -un)" == "$ACE_FLASH_USER" ]]; then
    cmp -s "$1" "$2"
  else
    sudo cmp -s "$1" "$2"
  fi
}

detect_gpu_vendor() {
  local arch has_amd=false has_nvidia=false
  arch="$(uname -m)"
  if [[ -c /dev/kfd ]] || command -v rocminfo &>/dev/null; then
    has_amd=true
  fi
  if command -v nvidia-smi &>/dev/null || compgen -G '/dev/nvidia*' >/dev/null; then
    has_nvidia=true
  fi

  case "$ACE_FLASH_GPU_VENDOR" in
    amd)
      [[ "$has_amd" == true ]] || error "ACE_FLASH_GPU_VENDOR=amd but no AMD device was detected."
      ACE_FLASH_VENDOR=amd
      ;;
    nvidia)
      [[ "$has_nvidia" == true ]] || error "ACE_FLASH_GPU_VENDOR=nvidia but no NVIDIA device was detected."
      ACE_FLASH_VENDOR=nvidia
      ;;
    auto)
      if [[ "$has_amd" == true ]]; then
        ACE_FLASH_VENDOR=amd
        [[ "$has_nvidia" == true ]] && warn "Both AMD and NVIDIA devices found; using AMD (set ACE_FLASH_GPU_VENDOR=nvidia to override)."
      elif [[ "$has_nvidia" == true ]]; then
        ACE_FLASH_VENDOR=nvidia
      else
        error "No GPU detected: this task supports x86_64 AMD and aarch64 NVIDIA hosts."
      fi
      ;;
  esac

  case "${ACE_FLASH_VENDOR}:${arch}" in
    amd:x86_64|nvidia:aarch64) ;;
    amd:*) error "ACE Music's prebuilt Linux CLI is x86_64 only; this AMD route requires x86_64 (got: ${arch})." ;;
    nvidia:*) error "The ARM64 NVIDIA source-build route requires aarch64 (got: ${arch})." ;;
  esac

  if [[ "$ACE_FLASH_LM_BACKEND" == auto ]]; then
    if [[ "$ACE_FLASH_VENDOR" == amd ]]; then
      ACE_FLASH_LM_BACKEND=nanovllm
    else
      ACE_FLASH_LM_BACKEND=vllm
    fi
  fi
  info "GPU route: ${ACE_FLASH_VENDOR}/${arch}; LM backend: ${ACE_FLASH_LM_BACKEND}"
}

prepare_dirs() {
  step "Preparing ${ACE_FLASH_HOME}, models, and song library"
  sudo mkdir -p "${ACE_FLASH_HOME}/tools" "${ACE_FLASH_BIN_DIR}" \
    "${ACE_FLASH_HOME}/home" "${ACE_FLASH_HOME}/config" \
    "${ACE_FLASH_HOME}/data" "${ACE_FLASH_HOME}/runtime" \
    "${ACE_FLASH_HOME}/hf-cache" "${ACE_FLASH_HOME}/python" \
    "${ACE_FLASH_MODELS}" "${ACE_FLASH_SONGS}"
  sudo chown "${ACE_FLASH_USER}:${SERVICE_GROUP}" \
    "${ACE_FLASH_HOME}" "${ACE_FLASH_HOME}/tools" "${ACE_FLASH_BIN_DIR}" \
    "${ACE_FLASH_HOME}/home" "${ACE_FLASH_HOME}/config" \
    "${ACE_FLASH_HOME}/data" "${ACE_FLASH_HOME}/runtime" \
    "${ACE_FLASH_HOME}/hf-cache" "${ACE_FLASH_HOME}/python" \
    "${ACE_FLASH_MODELS}" "${ACE_FLASH_SONGS}"
  if [[ "$(id -un)" != "$ACE_FLASH_USER" ]]; then
    # Converge installations made by an earlier root invocation as well.
    sudo chown -R "${ACE_FLASH_USER}:${SERVICE_GROUP}" \
      "${ACE_FLASH_HOME}" "${ACE_FLASH_MODELS}" "${ACE_FLASH_SONGS}"
  fi
}

ensure_uv() {
  if [[ -x "$ACE_FLASH_UV_BIN" ]] \
    && [[ "$("$ACE_FLASH_UV_BIN" --version 2>/dev/null)" == "uv ${ACE_FLASH_UV_VERSION}"* ]]; then
    return 0
  fi
  step "Installing pinned uv ${ACE_FLASH_UV_VERSION}"
  as_service_user rm -f "${ACE_FLASH_UV_BIN}" "${ACE_FLASH_HOME}/tools/uvx"
  as_service_user bash -c '
    set -e
    curl -fsSL "$1" | UV_UNMANAGED_INSTALL="$2" sh
  ' _ "https://astral.sh/uv/${ACE_FLASH_UV_VERSION}/install.sh" "${ACE_FLASH_HOME}/tools"
  [[ -x "$ACE_FLASH_UV_BIN" ]] || error "uv installation did not produce ${ACE_FLASH_UV_BIN}"
  "$ACE_FLASH_UV_BIN" --version
}

checkout_source() {
  if [[ ! -d "${ACE_FLASH_SRC}/.git" ]]; then
    [[ ! -e "$ACE_FLASH_SRC" ]] || error "${ACE_FLASH_SRC} exists but is not a git checkout."
    step "Cloning ${ACE_FLASH_REPO_URL} @ ${ACE_FLASH_VERSION}"
    as_service_user git clone --branch "$ACE_FLASH_VERSION" --depth 1 \
      "$ACE_FLASH_REPO_URL" "$ACE_FLASH_SRC"
    return 0
  fi

  local current_tag
  current_tag="$(as_service_user git -C "$ACE_FLASH_SRC" describe --tags --exact-match 2>/dev/null || true)"
  if [[ "$current_tag" != "$ACE_FLASH_VERSION" ]]; then
    step "Updating source checkout to ${ACE_FLASH_VERSION}"
    as_service_user git -C "$ACE_FLASH_SRC" fetch --depth 1 origin "refs/tags/${ACE_FLASH_VERSION}"
    as_service_user git -C "$ACE_FLASH_SRC" checkout --detach "refs/tags/${ACE_FLASH_VERSION}"
  else
    info "Source checkout already matches ${ACE_FLASH_VERSION}"
  fi
}

determine_install() {
  # A pin change must invalidate the profile just like a source-tag change.
  ACE_FLASH_INSTALL_CONFIG="${ACE_FLASH_VENDOR}|${ACE_FLASH_LM_BACKEND}|$(uname -m)|${ACE_FLASH_PYTHON:-${ACE_FLASH_SRC}/.venv/bin/python}|${ACE_FLASH_UV_VERSION}|${ACE_FLASH_PYTHON_ROCM_VERSION}|${ACE_FLASH_PYTHON_CUDA_VERSION}|${ACE_FLASH_RUST_VERSION}|${ACE_FLASH_ROCM_TORCH_VERSION}|${ACE_FLASH_ROCM_TORCH_AUDIO_VERSION}|${ACE_FLASH_ROCM_TORCH_VISION_VERSION}|${ACE_FLASH_ROCM_VLLM_VERSION}"
  NEED_INSTALL=true
  if [[ "$FORCE_INSTALL" != true && -f "$ACE_FLASH_VERSION_MARKER" \
    && -f "$ACE_FLASH_CONFIG_MARKER" && -x "$ACE_FLASH_BIN" && -d "${ACE_FLASH_SRC}/.git" ]] \
    && [[ "$(cat "$ACE_FLASH_VERSION_MARKER")" == "$ACE_FLASH_VERSION" ]] \
    && [[ "$(cat "$ACE_FLASH_CONFIG_MARKER")" == "$ACE_FLASH_INSTALL_CONFIG" ]]; then
    if [[ -n "$ACE_FLASH_PYTHON" || -x "${ACE_FLASH_SRC}/.venv/bin/python" ]]; then
      NEED_INSTALL=false
      info "Version and dependency markers match; installation can be skipped."
    fi
  fi
}

ensure_rust() {
  if ! as_service_user bash -c 'export PATH="$HOME/.cargo/bin:$PATH"; command -v rustup && command -v cargo' &>/dev/null; then
    step "Installing rustup"
    as_service_user bash -c '
      set -e
      curl --proto "=https" --tlsv1.2 -sSf https://sh.rustup.rs \
        | sh -s -- -y --profile minimal --default-toolchain none
    '
  fi
  step "Installing pinned Rust ${ACE_FLASH_RUST_VERSION}"
  as_service_user bash -c '
    set -e
    export PATH="$HOME/.cargo/bin:$PATH"
    rustup toolchain install "$1" --profile minimal
  ' _ "$ACE_FLASH_RUST_VERSION"
}

install_prebuilt() {
  step "Installing checksum-verified x86_64 release CLI"
  local archive checksum extracted expected actual
  archive="$(mktempfile acemusic-linux-x86_64.tar.gz)"
  checksum="$(mktempfile acemusic-linux-x86_64.tar.gz.sha256)"
  extracted="$(mktempfile acemusic)"
  local base="https://github.com/ACE-Music/ACE-Music-V1-Flash/releases/download/${ACE_FLASH_VERSION}"
  curl -fsSL "${base}/acemusic-linux-x86_64.tar.gz" -o "$archive"
  curl -fsSL "${base}/acemusic-linux-x86_64.tar.gz.sha256" -o "$checksum"
  expected="$(awk 'NR == 1 { print $1 }' "$checksum")"
  actual="$(sha256sum "$archive" | awk '{ print $1 }')"
  if [[ -z "$expected" || "$expected" != "$actual" ]]; then
    error "Release archive checksum mismatch (expected ${expected:-missing}, got ${actual})."
  fi
  tar -xOf "$archive" acemusic > "$extracted"
  chmod 644 "$extracted"
  as_service_user install -m 755 "$extracted" "$ACE_FLASH_BIN"
  as_service_user "$ACE_FLASH_BIN" --version
}

build_from_source() {
  ensure_rust
  step "Building ARM64 acemusic with Cargo (locked)"
  as_service_user_in_src env "RUSTUP_TOOLCHAIN=${ACE_FLASH_RUST_VERSION}" \
    cargo build --release --locked
  as_service_user install -m 755 "${ACE_FLASH_SRC}/target/release/acemusic" "$ACE_FLASH_BIN"
  as_service_user "$ACE_FLASH_BIN" --version
}

prepare_python() {
  if [[ -n "$ACE_FLASH_PYTHON" ]]; then
    ACE_FLASH_PYTHON_BIN="$ACE_FLASH_PYTHON"
    as_service_user "$ACE_FLASH_PYTHON_BIN" -c 'import acemusic, torch'
    return 0
  fi

  ACE_FLASH_PYTHON_BIN="${ACE_FLASH_SRC}/.venv/bin/python"
  if [[ "$NEED_INSTALL" == false ]]; then
    [[ -x "$ACE_FLASH_PYTHON_BIN" ]] || error "Python environment is missing; re-run with --force."
    as_service_user "$ACE_FLASH_PYTHON_BIN" -c 'import acemusic, torch'
    return 0
  fi

  local python_version extras
  if [[ "$ACE_FLASH_VENDOR" == amd ]]; then
    python_version="$ACE_FLASH_PYTHON_ROCM_VERSION"
    step "Preparing ROCm Python ${python_version} and vendor wheels"
    as_service_user_in_src env \
      "UV_PYTHON_INSTALL_DIR=${ACE_FLASH_HOME}/python" UV_PYTHON_DOWNLOADS=automatic \
      "$ACE_FLASH_UV_BIN" venv --clear --python "$python_version" --managed-python .venv
    as_service_user_in_src "$ACE_FLASH_UV_BIN" pip install --python .venv/bin/python \
      --extra-index-url "$ACE_FLASH_ROCM_TORCH_INDEX" \
      "torch==${ACE_FLASH_ROCM_TORCH_VERSION}" \
      "torchaudio==${ACE_FLASH_ROCM_TORCH_AUDIO_VERSION}" \
      "torchvision==${ACE_FLASH_ROCM_TORCH_VISION_VERSION}"
    if [[ "$ACE_FLASH_LM_BACKEND" == vllm ]]; then
      step "Installing opt-in ROCm vLLM ${ACE_FLASH_ROCM_VLLM_VERSION}"
      as_service_user_in_src "$ACE_FLASH_UV_BIN" pip install --python .venv/bin/python \
        --extra-index-url "$ACE_FLASH_ROCM_VLLM_INDEX" \
        "vllm==${ACE_FLASH_ROCM_VLLM_VERSION}"
    fi
    # Keep the vendor wheels: uv sync must not replace them with PyPI/CUDA builds.
    as_service_user_in_src env \
      "UV_PROJECT_ENVIRONMENT=${ACE_FLASH_SRC}/.venv" \
      "UV_PYTHON_INSTALL_DIR=${ACE_FLASH_HOME}/python" UV_PYTHON_DOWNLOADS=automatic \
      "$ACE_FLASH_UV_BIN" sync --frozen --inexact --managed-python --python "$python_version" \
      --extra pytorch \
      --no-install-package torch --no-install-package torchaudio --no-install-package torchvision
  else
    python_version="$ACE_FLASH_PYTHON_CUDA_VERSION"
    extras=(--extra pytorch)
    [[ "$ACE_FLASH_LM_BACKEND" == vllm ]] && extras+=(--extra vllm)
    step "Preparing locked NVIDIA Python ${python_version} environment"
    as_service_user_in_src env \
      "UV_PROJECT_ENVIRONMENT=${ACE_FLASH_SRC}/.venv" \
      "UV_PYTHON_INSTALL_DIR=${ACE_FLASH_HOME}/python" UV_PYTHON_DOWNLOADS=automatic \
      "$ACE_FLASH_UV_BIN" sync --frozen --managed-python --python "$python_version" "${extras[@]}"
  fi
  [[ -x "$ACE_FLASH_PYTHON_BIN" ]] || error "Python environment was not created at ${ACE_FLASH_PYTHON_BIN}"
  as_service_user "$ACE_FLASH_PYTHON_BIN" -c 'import acemusic, torch'
}

write_markers() {
  as_service_user bash -c '
    set -e
    printf "%s\n" "$1" > "$2"
    printf "%s\n" "$3" > "$4"
  ' _ "$ACE_FLASH_VERSION" "$ACE_FLASH_VERSION_MARKER" \
    "$ACE_FLASH_INSTALL_CONFIG" "$ACE_FLASH_CONFIG_MARKER"
}

download_models() {
  if [[ -d "${ACE_FLASH_MODELS}/lm" && -d "${ACE_FLASH_MODELS}/dit" \
    && -d "${ACE_FLASH_MODELS}/decoder" ]]; then
    info "Model directories are present; skipping acemusic download."
    return 0
  fi
  step "Downloading/resuming model weights in ${ACE_FLASH_MODELS}"
  as_service_user_state \
    "ACEMUSIC_PYTHON=${ACE_FLASH_PYTHON_BIN}" \
    "ACEMUSIC_RUNTIME_DIR=${ACE_FLASH_HOME}/runtime" \
    "HF_HOME=${ACE_FLASH_HOME}/hf-cache" \
    "$ACE_FLASH_BIN" download --models "$ACE_FLASH_MODELS"
}

render_config() {
  step "Rendering ${ACE_FLASH_SERVICE_NAME}.service and mode-600 environment"
  local env_tmp unit_tmp
  ACE_FLASH_SERVE_ARGS="--models ${ACE_FLASH_MODELS} --out ${ACE_FLASH_SONGS}"
  [[ -n "$ACE_FLASH_PORT" ]] && ACE_FLASH_SERVE_ARGS+=" --port ${ACE_FLASH_PORT}"
  ACE_FLASH_SERVE_ARGS+=" --backend pytorch --lm-backend ${ACE_FLASH_LM_BACKEND}"
  [[ -n "$ACE_FLASH_BITS" ]] && ACE_FLASH_SERVE_ARGS+=" --bits ${ACE_FLASH_BITS}"
  ACE_FLASH_LD_PRELOAD_LINE=""
  if [[ "$ACE_FLASH_LD_PRELOAD" == true ]]; then
    if [[ "$ACE_FLASH_VENDOR" == amd ]]; then
      ACE_FLASH_LD_PRELOAD_LINE="Environment=LD_PRELOAD=/opt/rocm/lib/libhsa-runtime64.so.1"
    else
      warn "ACE_FLASH_LD_PRELOAD=true is AMD-only; ignoring it on NVIDIA."
    fi
  fi

  export ACE_FLASH_USER ACE_FLASH_HOME ACE_FLASH_SRC ACE_FLASH_ENV_FILE ACE_FLASH_BIN \
    ACE_FLASH_SERVE_ARGS ACE_FLASH_START_TIMEOUT ACE_FLASH_LD_PRELOAD_LINE \
    ACE_FLASH_PYTHON_BIN
  env_tmp="$(mktempfile ace-music-flash.env)"
  unit_tmp="$(mktempfile ace-music-flash.service)"
  envsubst '${ACE_FLASH_PYTHON_BIN} ${ACE_FLASH_HOME}' \
    < "${TEMPLATE_DIR}/env.template" > "$env_tmp"
  # shellcheck disable=SC2016 # envsubst expects literal variable names
  envsubst '${ACE_FLASH_USER} ${ACE_FLASH_HOME} ${ACE_FLASH_SRC} ${ACE_FLASH_ENV_FILE} ${ACE_FLASH_BIN} ${ACE_FLASH_SERVE_ARGS} ${ACE_FLASH_START_TIMEOUT} ${ACE_FLASH_LD_PRELOAD_LINE}' \
    < "${TEMPLATE_DIR}/ace-music-flash.service" > "$unit_tmp"

  if [[ -f "$ACE_FLASH_ENV_FILE" ]] && files_equal "$env_tmp" "$ACE_FLASH_ENV_FILE"; then
    info "Environment file unchanged."
  else
    sudo install -m 600 -o "$ACE_FLASH_USER" -g "$SERVICE_GROUP" \
      "$env_tmp" "$ACE_FLASH_ENV_FILE"
    SERVICE_CHANGED=true
  fi

  if [[ -f "$ACE_FLASH_SERVICE_FILE" ]] && files_equal "$unit_tmp" "$ACE_FLASH_SERVICE_FILE"; then
    info "Service unit unchanged."
  else
    sudo install -m 644 -o root -g root "$unit_tmp" "$ACE_FLASH_SERVICE_FILE"
    SERVICE_CHANGED=true
  fi
}

enable_service() {
  step "Enabling ${ACE_FLASH_SERVICE_NAME}.service"
  sudo systemctl daemon-reload
  sudo systemctl enable "$ACE_FLASH_SERVICE_NAME"
  if [[ "$SERVICE_CHANGED" == true ]] \
    || ! sudo systemctl is-active --quiet "$ACE_FLASH_SERVICE_NAME"; then
    sudo systemctl restart "$ACE_FLASH_SERVICE_NAME"
    success "Service restarted."
  else
    info "Service is active with the current configuration; left untouched."
  fi
}

run_smoke_test() {
  step "Waiting for loopback API readiness (timeout: ${ACE_FLASH_SMOKE_TIMEOUT}s)"
  local waited=0 host="" readiness="" running="" ps_json=""
  while (( waited < ACE_FLASH_SMOKE_TIMEOUT )); do
    ps_json="$(as_service_user_state "$ACE_FLASH_BIN" ps --json 2>/dev/null || true)"
    if [[ -n "$ps_json" ]]; then
      host="$(jq -r '.host // empty' <<<"$ps_json" 2>/dev/null || true)"
      readiness="$(jq -r '.readiness // empty' <<<"$ps_json" 2>/dev/null || true)"
      running="$(jq -r '.running // false' <<<"$ps_json" 2>/dev/null || true)"
      if [[ "$running" == true && "$readiness" == ready && -n "$host" ]]; then
        break
      fi
    fi
    sleep 10
    waited=$((waited + 10))
  done
  if [[ "$running" != true || "$readiness" != ready || -z "$host" ]]; then
    error "API did not become ready; check: sudo journalctl -u ${ACE_FLASH_SERVICE_NAME}.service -n 50"
  fi
  case "$host" in
    http://127.0.0.1:*|http://localhost:*|http://\[::1\]:*) ;;
    *) error "Refusing a non-loopback ACE Music address discovered by acemusic ps: ${host}" ;;
  esac
  if ! curl --noproxy '*' -fsS --max-time 15 "${host}/api/info" | jq -e '.readiness == "ready"' >/dev/null; then
    error "GET ${host}/api/info did not report readiness=ready."
  fi
  success "API ready at ${host} (discovered with acemusic ps --json)"

  step "Generating a 10-second FLAC smoke-test song"
  local smoke_file bytes
  smoke_file="${ACE_FLASH_SONGS}/.kwisatz-smoke-$$.flac"
  as_service_user rm -f "$smoke_file"
  if ! as_service_user_state \
    "ACEMUSIC_HOST=${host}" "ACEMUSIC_PYTHON=${ACE_FLASH_PYTHON_BIN}" \
    "ACEMUSIC_RUNTIME_DIR=${ACE_FLASH_HOME}/runtime" \
    "HF_HOME=${ACE_FLASH_HOME}/hf-cache" \
    timeout "$ACE_FLASH_SMOKE_TIMEOUT" \
    "$ACE_FLASH_BIN" run --example 009 --duration 10 --format flac \
    -o "$smoke_file" --json; then
    as_service_user rm -f "$smoke_file"
    error "Smoke generation failed; check: sudo journalctl -u ${ACE_FLASH_SERVICE_NAME}.service -n 50"
  fi
  if ! as_service_user test -s "$smoke_file"; then
    as_service_user rm -f "$smoke_file"
    error "Smoke generation returned no non-empty FLAC file."
  fi
  bytes="$(as_service_user stat -c %s "$smoke_file")"
  as_service_user rm -f "$smoke_file"
  success "Smoke test passed (${bytes} bytes of FLAC audio)."
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
detect_gpu_vendor
prepare_dirs
checkout_source
determine_install
if [[ "$NEED_INSTALL" == true && -z "$ACE_FLASH_PYTHON" ]]; then
  ensure_uv
fi

if [[ "$NEED_INSTALL" == true ]]; then
  if [[ "$ACE_FLASH_VENDOR" == amd ]]; then
    install_prebuilt
  else
    build_from_source
  fi
  prepare_python
else
  if [[ -n "$ACE_FLASH_PYTHON" ]]; then
    ACE_FLASH_PYTHON_BIN="$ACE_FLASH_PYTHON"
  else
    ACE_FLASH_PYTHON_BIN="${ACE_FLASH_SRC}/.venv/bin/python"
  fi
  as_service_user "$ACE_FLASH_PYTHON_BIN" -c 'import acemusic, torch'
fi
write_markers
download_models
render_config
enable_service

if [[ "$ACE_FLASH_SMOKE_TEST" == true ]]; then
  run_smoke_test
else
  warn "Smoke test skipped (ACE_FLASH_SMOKE_TEST=false)."
fi

success "ACE Music V1 Flash is installed as ${ACE_FLASH_SERVICE_NAME}.service"
info "Discover the loopback API with: ${ACE_FLASH_BIN} ps"
info "Logs: sudo journalctl -u ${ACE_FLASH_SERVICE_NAME}.service -n 50"
