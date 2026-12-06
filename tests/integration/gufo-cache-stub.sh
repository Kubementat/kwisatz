#!/usr/bin/env bash
# Build a synthetic HuggingFace cache for the three Gufo variants: real file
# names, zero-byte contents. No network, no downloads.
set -euo pipefail
cache="$1"
mk() { mkdir -p "$1"; : > "$2"; }
case "$2" in
  27b|all)
    snap="$cache/hub/models--unsloth--Qwen3.8-27B-GGUF/snapshots/1111111111111111111111111111111111111111"
    mk "$snap" "$snap/Qwen3.8-27B-UD-Q4_K_XL.gguf"
    mk "$snap" "$snap/mmproj-BF16.gguf"
    mk "$snap/draft" "$snap/z-lab-draft.txt" 2>/dev/null || true
    ;;
esac
case "$2" in
  flash|all)
    snap="$cache/hub/models--unsloth--Qwen3.8-Flash-Next-GGUF/snapshots/2222222222222222222222222222222222222222"
    mk "$snap/UD-Q4_K_XL" "$snap/UD-Q4_K_XL/Qwen3.8-Flash-Next-00001-of-00004.gguf"
    mk "$snap/UD-Q4_K_XL" "$snap/UD-Q4_K_XL/Qwen3.8-Flash-Next-00002-of-00004.gguf"
    mk "$snap/UD-Q4_K_XL" "$snap/UD-Q4_K_XL/Qwen3.8-Flash-Next-00003-of-00004.gguf"
    mk "$snap/UD-Q4_K_XL" "$snap/UD-Q4_K_XL/Qwen3.8-Flash-Next-00004-of-00004.gguf"
    mk "$snap" "$snap/mmproj-BF16.gguf"
    ;;
esac
case "$2" in
  qwen4|all)
    snap="$cache/hub/models--unsloth--Qwen4-35B-A3B-GGUF/snapshots/3333333333333333333333333333333333333333"
    mk "$snap/UD-Q4_K_XL" "$snap/UD-Q4_K_XL/Qwen4-35B-A3B-00001-of-00002.gguf"
    mk "$snap/UD-Q4_K_XL" "$snap/UD-Q4_K_XL/Qwen4-35B-A3B-00002-of-00002.gguf"
    mk "$snap" "$snap/mmproj-BF16.gguf"
    ;;
esac
