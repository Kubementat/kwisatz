#!/usr/bin/env bash
# shellcheck shell=bash
# =============================================================================
# lib/mistral5-nano-variants.sh — the data table behind tasks/setup-mistral5-nano.sh
# =============================================================================
# PURPOSE
#   Same job as lib/gufo-variants.sh, for the Mistral 5 Nano line: adding a
#   served variant should be a table entry, not a second 600-line script. The
#   unified task reads this file and nothing else decides what a variant *is*.
#
#   DATA ONLY, for the same structural reason: the task, the templates and
#   --check all read the same rows, and the moment this file has logic in it
#   they can disagree about what a variant is. Three getters, no branches.
#
# WHY TWO ENGINES IN ONE TABLE
#   The two boxes run different engines (vLLM behind a pinned DGX Spark recipe;
#   Crucible on gfx1151), so some keys only mean something to one of them. A
#   key that a row does not set is the empty string, and the caller must read
#   that as "this variant has no such setting", never as zero.
#
# PLACEHOLDERS
#   `${MISTRAL5_NANO_*}` is not expanded here. The task owns expansion, so a getter
#   never returns something half-resolved.
#
# KEY MEANINGS
#   title             display name in help, status and summary lines
#   engine            which serve path this variant drives:
#                       vllm-e32   pinned recipe + llama-swap-managed vLLM
#                       crucible   pinned crucible-strix-halo, served directly
#   model_name        catalog id AND the engine's served model name. The id is
#                     what the engine actually reports, so the API's `model`
#                     field and the catalog never disagree (see --help).
#   container         the name llama-swap's cmdStop stops (vLLM variants only;
#                     Crucible is a native process and stops with the cmd)
#   port              fixed host-network / loopback port the engine binds;
#                     llama-swap's llamaSwap.proxy points at exactly this
#   health_timeout    seconds a first load may take; raises llama-swap's GLOBAL
#                     healthCheckTimeout to at least this, and bounds the smoke
#   dir               /srv service directory
#   repo              HuggingFace repo holding the weights
#   revision          the revision this line was validated against. RECORDED.
#   revision_pin      non-empty ONLY where the engine requires the bytes: the
#                     Crucible loader reads its pinned params.json and refuses
#                     another checkpoint's config, so that line pins the
#                     download and this one is what `--check` compares to.
#   weights_gb        weight bytes of one cold install, for the disk gate
#   min_free_gb       documented total for a cold install
#   context           context tokens this variant serves
#   streams           engine concurrency (vLLM --max-num-seqs / crucible --streams)
#   batched_tokens    vLLM --max-num-batched-tokens
#   gmu               vLLM --gpu-memory-utilization
#   mtp_tokens        speculative MTP tokens (both engines, different flag spellings)
#   weights_pattern   glob of the weight files inside a snapshot (for the gate)
#   aliases           llama-swap aliases, space separated
#   input             what the catalog advertises (never more than the engine accepts)
#   reasoning         the catalog's reasoning flag
#   notes             one paragraph: why this row is shaped like this
#
#   vllm-e32 only:
#   recipe_repo       pinned recipe checkout to clone into <dir>/recipe
#   recipe_ref        commit or branch to converge that checkout to
#   recipe_env        the env the recipe's own serve script needs
#
#   crucible only:
#   crucible_tag      pinned release tag (versions.yml is the source of truth;
#                     this key exists so --help and --check print the same
#                     value without re-reading the pin)
#   crucible_flags    the serve flags the operator-facing recipe uses
# =============================================================================

if [[ "${MISTRAL5_NANO_VARIANTS_LOADED:-}" == "1" ]]; then
  return 0
fi
MISTRAL5_NANO_VARIANTS_LOADED=1

declare -A MISTRAL5_NANO_VARIANT_TABLE=(
  # ── spark-e32 — tonyd2wild's E32 recipe on one DGX Spark (GB10, sm_121) ────
  # The E32 patch line was verified at the full 1,048,576 context on GB10
  # (measured 2026-12-17: 71.5 tok/s decode C1, 1M needle PASS). The configured
  # default is 262144 tokens; that 1M result is a measured capability, not the
  # default. Upstream vLLM serves it natively since PR #75682 (2026-12-19) but
  # caps context at 262144 and needs a driver >= 620.73.04 — the other route,
  # deliberately not this row.
  [spark-e32.title]="Mistral 5 Nano (DGX Spark, E32)"
  [spark-e32.engine]="vllm-e32"
  [spark-e32.model_name]="mistral5-nano"
  [spark-e32.container]="mistral5-nano-e32"
  [spark-e32.port]="8951"
  [spark-e32.health_timeout]="1200"
  [spark-e32.dir]="/srv/mistral5-nano"
  [spark-e32.repo]="mistralai/NemoChonk-Nano-95B-A7B-Preview"
  [spark-e32.revision]="8b1fcd46eae2d962c3ccdab0d1dc929990ac2a07"
  [spark-e32.revision_pin]=""
  [spark-e32.weights_gb]="63"
  [spark-e32.min_free_gb]="110"
  [spark-e32.context]="262144"
  [spark-e32.streams]="16"
  [spark-e32.batched_tokens]="8192"
  [spark-e32.gmu]="0.75"
  [spark-e32.mtp_tokens]="3"
  [spark-e32.weights_pattern]='*.safetensors'
  [spark-e32.aliases]=""
  [spark-e32.input]="text, image"
  [spark-e32.reasoning]="true"
  [spark-e32.notes]="256K default context; the E32 recipe was also verified at full 1M on GB10. \
The recipe pins the image, the fork commit and the precompiled wheel inside \
itself, so the clone IS the pin; versions.yml carries the same three references \
only so a bump is visible in one diff. 55.6 GiB loaded at MTP-3, ~5.1M tokens \
of KV pool at GMU 0.75 — about twenty full 256K requests, and it is a 128 GiB box \
with nothing else on the GPU. reasoning_effort: none is rejected (HTTP 400): \
low|high|max only."

  # ── strix-crucible — Crucible on AMD Strix Halo (gfx1151) ──────────────────
  # Crucible is the ONLY engine we install here. llama.cpp has real support
  # (#35028/#35052, b13448) and official ggml-org GGUFs, and Ollama ships the
  # model, but every one of them is a second code path with its own quant
  # ladder, its own MTP flag spelling and its own failure modes — and none of
  # them is what this box was measured with. One engine, fully verified, beats
  # three half-understood ones; see docs/plans/2026-12-20-mistral5-nano.md.
  [strix-crucible.title]="Mistral 5 Nano (Strix Halo)"
  [strix-crucible.engine]="crucible"
  [strix-crucible.model_name]="mistral5-nano"
  [strix-crucible.container]=""
  [strix-crucible.port]="8790"
  [strix-crucible.health_timeout]="1800"
  [strix-crucible.dir]="/srv/mistral5-nano"
  [strix-crucible.repo]="mistralai/NemoChonk-Nano-95B-A7B-Preview"
  [strix-crucible.revision]="9cd610c3f4de49ebdaed5ca745acee74757713d6"
  [strix-crucible.revision_pin]="9cd610c3f4de49ebdaed5ca745acee74757713d6"
  [strix-crucible.weights_gb]="63"
  [strix-crucible.min_free_gb]="110"
  [strix-crucible.context]="262144"
  [strix-crucible.streams]="1"
  [strix-crucible.batched_tokens]=""
  [strix-crucible.gmu]=""
  [strix-crucible.mtp_tokens]=""
  [strix-crucible.weights_pattern]='*.safetensors'
  [strix-crucible.aliases]=""
  [strix-crucible.input]="text, image"
  [strix-crucible.reasoning]="true"
  [strix-crucible.crucible_tag]="v0.50.0"
  [strix-crucible.crucible_flags]="--streams 1 --ctx 262144 --vision --lookup 0"
  [strix-crucible.notes]="The engine's own default port is 8790, so this row \
does not invent one: Crucible takes --port through its setup/service config, \
not through the serve line kwisatz drives. 78.2 tok/s decode C1 (v0.50.0, \
2026-12-19), native vision. The configured default is 256K context; 1M remains \
available with YaRN above 262144. The wrapper passes --model-id mistral5-nano \
so the engine and the catalog use the same public id. State-dir is unset by \
default; above 262144 context Crucible uses YaRN there and refuses --state-dir, \
which is a config the operator should be told about rather than one written \
silently into a .env."
)

MISTRAL5_NANO_VARIANT_ORDER="spark-e32 strix-crucible"

# mistral5_nano_variant_list
mistral5_nano_variant_list() {
  printf '%s\n' "$MISTRAL5_NANO_VARIANT_ORDER"
}

# mistral5_nano_variant_is_known <name>
#   0 when known; prints the valid names on failure, because a typo here is
#   almost always a rename and the fix is right there.
mistral5_nano_variant_is_known() {
  local name="${1:-}" key
  for key in $MISTRAL5_NANO_VARIANT_ORDER; do
    if [[ "$key" == "$name" ]]; then
      return 0
    fi
  done
  printf 'unknown Mistral 5 Nano variant "%s" — expected one of: %s\n' "${name:-<empty>}" "$MISTRAL5_NANO_VARIANT_ORDER" >&2
  return 1
}

# mistral5_nano_variant_get <variant> <key>
#   Empty string for a key the row does not set.
mistral5_nano_variant_get() {
  local variant="${1:-}" key="${2:-}" value
  value="${MISTRAL5_NANO_VARIANT_TABLE["${variant}.${key}"]:-}"
  if [[ "$key" == "notes" ]]; then
    value="$(printf '%s' "$value" | tr '\n' ' ')"
    value="${value//  / }"
  fi
  printf '%s\n' "$value"
}
