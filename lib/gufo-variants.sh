#!/usr/bin/env bash
# shellcheck shell=bash
# =============================================================================
# lib/gufo-variants.sh — the data table behind setup-gufo-strix-halo-qwen.sh
# =============================================================================
# PURPOSE
#   Adding a model to the Gufo Strix Halo line is supposed to be a table entry,
#   not a 600-line clone. This file is that entry list: one row per served
#   variant, one key per fact the installer and the wrappers need.
#
#   It is deliberately DATA ONLY. Three getters, no branches, no arithmetic,
#   no derived values, nothing that could decide something on the installer's
#   behalf. The reason is structural: the unified task, the two legacy shims
#   and the templates all read the same rows, and the moment this file has
#   logic in it they can disagree about what a variant *is* — which is exactly
#   the failure the two 600-line clones had.
#
# USAGE
#   source lib/gufo-variants.sh
#
#   gufo_variant_is_known <name>     # 0 when known, prints the valid names on
#                                    # failure so a typo names its own fix
#   gufo_variant_list                # "qwen38-27b qwen38-flash qwen4-35b-a3b"
#   gufo_variant_get <variant> <key> # the value, or the empty string for a key
#                                    # this variant does not set
#
# PLACEHOLDERS
#   Two values are per-run, not per-variant, so they are stored as a literal
#   placeholder and expanded by the task:
#
#     ${GUFO_QUANT}        — in `shard_pattern`, because the shard directory is
#                            named after the quant the operator chose
#     ${GUFO_MODEL_REPO}   — in `draft_repo`, because a sidecar that lives in
#                            the weights repo must follow a repo override
#
#   The substitution is done by the task (see `_gufo_expand`), not here, so a
#   getter never returns something half-resolved.
#
# KEY MEANINGS
#   title             display name in help, status and summary lines
#   model_name        catalog id AND Gufo's --served-model-name
#   container         docker container name llama-swap's cmdStop stops
#   port              host-network port Gufo binds (the llama-swap proxy target)
#   health_timeout    seconds a first load may take; raises llama-swap's GLOBAL
#                     healthCheckTimeout to at least this
#   dir               /srv service directory
#   repo              HuggingFace repo holding the weights
#   quant_default     --quant default
#   quant_supported   SPACE-SEPARATED list of quants Gufo's probe accepts for
#                     this checkpoint. EMPTY means "not probed / no gate": the
#                     flag passes through as it always has. A non-empty list is
#                     a hard stop, because a rejected quant costs the whole
#                     download and then exits with an error that mentions
#                     nothing about the quantisation.
#   shard_pattern     download pattern AND serve resolution pattern
#   mmproj_pattern    the vision projector inside the repo
#   mmproj_mode       `auto` — let the engine discover the sidecar beside the
#                     model, i.e. what every variant did before this file
#                     existed; `explicit` — pass --mmproj ourselves because the
#                     sidecar sits above the shard directory and the recipe
#                     that was measured with it says so
#   draft_repo        repo holding the speculative draft (empty = none)
#   draft_pattern     pattern inside that repo (empty = no draft file exists)
#   spec_args         the speculation switch the engine is given. A variant with
#                     spec_args AND no draft file is the "the weights carry the
#                     head" case: the wrapper passes the switch and NO path
#                     flag, because there is no file to name.
#   context           --context per session. Never 0: 0 means "model native",
#                     which is a huge number on some models and is
#                     preallocated per session by --sessions.
#   sessions          --sessions
#   state_kib_per_token
#                     Measured engine state, in KiB, per token of context PER
#                     SESSION, not per model: the row is what --check multiplies
#                     and the only place the number is written. 23.4 KiB is
#                     measured and linear on qwen4-35b-a3b and reproduces
#                     upstream's 5.85 GiB for a 262144-token session exactly
#                     (.tickets/qwen4-256k-context-config.md). Empty means this
#                     checkpoint was never made to measure it, and the budget
#                     arithmetic then says so rather than borrowing qwen4's
#                     number — a state constant copied across model lines is a
#                     measurement nobody has, and it fails by being confidently
#                     wrong about a box.
#   resident_gib      What is already on the GPU aperture before one session
#                     state is allocated: weights plus the n-gram table plus the
#                     projector plus the engine's own `state_reserved_bytes`, as
#                     measured on this silicon. Not `weights_gb`, which is bytes
#                     on disk. Not a formula. Empty means unmeasured, and the
#                     --check line prints that instead of inventing a sum.
#   cache_ram_bytes   --cache-ram-bytes for this stack when more than one Gufo
#                     stack is installed on the box. Gufo's own default is
#                     "half of free RAM, at most 32 GiB" per process, and with
#                     several stacks those budgets are not coordinated, so
#                     co-resident installs get an explicit number each. A
#                     single stack is left on the engine's default.
#   shm_size          --shm-size for the container
#   weights_gb        weight bytes of one cold install of this checkpoint, for
#                     the memory-budget table and the coexistence advice. GiB
#                     and GB differ; quote what the repo itself quotes and let
#                     the budget table say which one it is.
#   gate_weights_gb   what the free-space gate CHARGES for the checkpoint. It
#                     is the legacy constant, kept verbatim so re-running the
#                     old script and the new task hand down the same verdict.
#   gate_shared_gb    bytes of that weight set that a box which has cached any
#                     other quant of the same checkpoint already owns, because
#                     that shard is byte-identical across the quant ladder.
#                     The gate subtracts it, so the ask names what is actually
#                     missing instead of the whole ladder.
#   gate_mmproj_gb    what the gate charges for the vision projector when only
#                     that file is missing. Include it in `gate_weights_gb` (the
#                     projector is part of the checkpoint, not extra on top of
#                     it), so charging the whole budget for missing shards does
#                     not double-count it. A row that declares NO per-piece
#                     numbers is read by the gate as "one legacy number": that
#                     is what the two Strix stacks have always printed, and it
#                     is kept verbatim for them.
#   min_free_gb       documented total for a cold install, and the thing
#                     GUFO_MIN_FREE_GB (the old STRIX_*_MIN_FREE_GB) overrides.
#   input             what the entry advertises in the catalog. Gufo's own
#                     modality column, not the model release's claim: a client
#                     that is told "video" will send video and get an error.
#   reasoning         the catalog's reasoning capability flag
#   aliases           llama-swap aliases, space separated
#   revision_hint     the revision a recipe was validated against. RECORDING
#                     it is the point; PINNING it in the download line is not,
#                     because a hard --revision makes a normal re-run re-fetch
#                     tens of GB after any upstream push.
#   notes             the one-paragraph "why this row is shaped like this"
#   install_order     convergence order for --variant all: cheapest first, so a
#                     run that runs out of disk stops after the cheap part
#                     rather than half-fetched in the middle of the largest
#                     download.
# =============================================================================

if [[ "${GUFO_VARIANTS_LOADED:-}" == "1" ]]; then
  return 0
fi
GUFO_VARIANTS_LOADED=1

# The table. Key format is "<variant>.<key>".
declare -A GUFO_VARIANT_TABLE=(
  # ── qwen38-27b — the row setup-gufo-strix-halo-qwen38-27b.sh shipped with ──
  [qwen38-27b.title]="Qwen3.8-27B"
  [qwen38-27b.model_name]="qwen3.8-27b-gufo"
  [qwen38-27b.container]="qwen38-27b-gufo"
  [qwen38-27b.port]="8902"
  [qwen38-27b.health_timeout]="600"
  [qwen38-27b.dir]="/srv/gufo-qwen38-27b"
  [qwen38-27b.repo]="unsloth/Qwen3.8-27B-GGUF"
  [qwen38-27b.quant_default]="UD-Q4_K_XL"
  [qwen38-27b.quant_supported]=""
  [qwen38-27b.shard_pattern]='Qwen3.8-27B-${GUFO_QUANT}*'
  [qwen38-27b.mmproj_pattern]="mmproj-BF16.gguf"
  [qwen38-27b.mmproj_mode]="auto"
  [qwen38-27b.draft_repo]="z-lab/Qwen3.8-27B-DFlash2-GGUF"
  [qwen38-27b.draft_pattern]="Qwen3.8-27B-DFlash2-Q4_K_M*.gguf"
  [qwen38-27b.spec_args]="--speculative dflash2"
  [qwen38-27b.context]="262144"
  [qwen38-27b.sessions]="1"
  [qwen38-27b.state_kib_per_token]=""
  [qwen38-27b.resident_gib]=""
  [qwen38-27b.cache_ram_bytes]="8589934592"
  [qwen38-27b.shm_size]="16g"
  [qwen38-27b.weights_gb]="17.6"
  [qwen38-27b.gate_weights_gb]="20"
  [qwen38-27b.gate_shared_gb]=""
  [qwen38-27b.gate_mmproj_gb]=""
  [qwen38-27b.min_free_gb]="45"
  [qwen38-27b.input]="text, image"
  [qwen38-27b.reasoning]="true"
  [qwen38-27b.aliases]="Qwen3.8-27B-GGUF"
  [qwen38-27b.revision_hint]=""
  [qwen38-27b.install_order]="1"
  [qwen38-27b.notes]="DFlash2 is the configuration this model's throughput
numbers were measured with, and Gufo refuses the switch without the draft
path. Deliberately not aliased to qwen3.8-27, qwen3.8 or Qwen3.8-27B: the
first two belong to TensorFold entries and the last lower-cases onto the
llama.cpp entry, so a client that normalises model names would land there."

  # ── qwen38-flash — the row setup-gufo-strix-halo-qwen38-flash.sh shipped ──
  [qwen38-flash.title]="Qwen3.8 Flash Next"
  [qwen38-flash.model_name]="qwen3.8-flash-next-gufo"
  [qwen38-flash.container]="qwen38-flash-gufo"
  [qwen38-flash.port]="8901"
  [qwen38-flash.health_timeout]="1800"
  [qwen38-flash.dir]="/srv/gufo-qwen38-flash"
  [qwen38-flash.repo]="unsloth/Qwen3.8-Flash-Next-GGUF"
  [qwen38-flash.quant_default]="UD-Q4_K_XL"
  [qwen38-flash.quant_supported]=""
  [qwen38-flash.shard_pattern]='${GUFO_QUANT}/*.gguf'
  [qwen38-flash.mmproj_pattern]="mmproj-BF16.gguf"
  [qwen38-flash.mmproj_mode]="auto"
  [qwen38-flash.draft_repo]='${GUFO_MODEL_REPO}'
  [qwen38-flash.draft_pattern]="MTP/mtp-Qwen3.8-Flash-Next-shared-Q8_0*.gguf"
  [qwen38-flash.spec_args]="--speculative mtp"
  [qwen38-flash.context]="262144"
  [qwen38-flash.sessions]="1"
  [qwen38-flash.state_kib_per_token]=""
  [qwen38-flash.resident_gib]=""
  [qwen38-flash.cache_ram_bytes]="4294967296"
  [qwen38-flash.shm_size]="16g"
  [qwen38-flash.weights_gb]="111.3"
  [qwen38-flash.gate_weights_gb]="95"
  [qwen38-flash.gate_shared_gb]=""
  [qwen38-flash.gate_mmproj_gb]=""
  [qwen38-flash.min_free_gb]="120"
  [qwen38-flash.input]="text, image"
  [qwen38-flash.reasoning]="true"
  [qwen38-flash.aliases]="Qwen3.8-Flash-Next-GGUF qwen3.8-flash-gufo"
  [qwen38-flash.revision_hint]=""
  [qwen38-flash.install_order]="3"
  [qwen38-flash.notes]="Upstream's validated recipe is the MTP backend plus the
shared-Q8_0 sidecar, which is a subdirectory of the weights repo — hence
GUFO_DRAFT_REPO defaulting to the weights repo, not to a second repo. The
checkpoint is 111.3 GB at UD-Q4_K_XL, so next to any other stack this one is
the coexistence problem, not the coexistence bystander."

  # ── qwen4-35b-a3b — Gufo 0.40.0's first supported build of the new line ──
  [qwen4-35b-a3b.title]="Qwen4-35B-A3B"
  [qwen4-35b-a3b.model_name]="qwen4-35b-a3b-gufo"
  [qwen4-35b-a3b.container]="qwen4-35b-a3b-gufo"
  [qwen4-35b-a3b.port]="8903"
  [qwen4-35b-a3b.health_timeout]="900"
  [qwen4-35b-a3b.dir]="/srv/gufo-qwen4-35b-a3b"
  [qwen4-35b-a3b.repo]="unsloth/Qwen4-35B-A3B-GGUF"
  [qwen4-35b-a3b.quant_default]="UD-Q4_K_XL"
  [qwen4-35b-a3b.quant_supported]="UD-Q4_K_S UD-Q4_K_M UD-Q4_K_XL UD-Q6_K UD-Q6_K_XL Q8_0 UD-Q8_K_XL"
  [qwen4-35b-a3b.shard_pattern]='${GUFO_QUANT}/*.gguf'
  [qwen4-35b-a3b.mmproj_pattern]="mmproj-BF16.gguf"
  [qwen4-35b-a3b.mmproj_mode]="explicit"
  [qwen4-35b-a3b.draft_repo]=""
  [qwen4-35b-a3b.draft_pattern]=""
  [qwen4-35b-a3b.spec_args]="--speculative mtp"
  # 256K is the default (user request, 2026-12-07): the unification ticket kept
  # 32768 until the measurements below made 256K a capacity question with a
  # numeric answer — 2 sessions x 262144 tokens fits the measured 62.53 GiB
  # aperture with ~15 GiB spare.
  [qwen4-35b-a3b.context]="262144"
  [qwen4-35b-a3b.sessions]="2"
  # The two numbers that make 256K a capacity question with a numeric answer.
  # Both are measurements of this checkpoint on this silicon, not derived: 23.4
  # KiB/token/session comes from the load report's linear state curve, and
  # 36.1 GiB is 23.0 of shard 1 + 10.73 of the shard-2 table + 2.32 of mmproj
  # and `state_reserved_bytes` added at the point Gufo counts them. Raising
  # --context without raising nothing else moves the first term; raising
  # --sessions moves it twice. The other two rows leave both blank because no
  # box has been made to measure them, and --check prints that rather than
  # borrowing these.
  [qwen4-35b-a3b.state_kib_per_token]="23.4"
  [qwen4-35b-a3b.resident_gib]="36.1"
  [qwen4-35b-a3b.cache_ram_bytes]="8589934592"
  [qwen4-35b-a3b.shm_size]="16g"
  [qwen4-35b-a3b.weights_gb]="36.2"
  [qwen4-35b-a3b.gate_weights_gb]="37.1"
  [qwen4-35b-a3b.gate_shared_gb]="11.5"
  # 36.2 GB of shards + 0.9 GB of projector = 37.1 GB, so "shards missing" can
  # charge the whole budget without adding the projector a second time, and
  # "only the projector is missing" charges 0.9 and not 0.
  [qwen4-35b-a3b.gate_mmproj_gb]="0.9"
  [qwen4-35b-a3b.min_free_gb]="41"
  [qwen4-35b-a3b.input]="text, image"
  [qwen4-35b-a3b.reasoning]="true"
  # NOT "…qwen4-35b-a3b-gufo": this row's container name is also its model id,
  # and llama-swap rejects an alias that equals the id it is declared under
  # ("model X alias must not equal its own model ID") — which is the whole
  # config refusing to load, not one entry missing. The flash row gets away
  # with a second alias only because its id has "next" in it and its container
  # does not; copying that pattern here made the entry unstartable.
  [qwen4-35b-a3b.aliases]="Qwen4-35B-A3B-GGUF"
  [qwen4-35b-a3b.revision_hint]="85a51187d937d87d799be9a10fa30732ee31432c"
  [qwen4-35b-a3b.install_order]="2"
  [qwen4-35b-a3b.notes]="Two rows' worth of surprises, both from reading the
engine rather than the model card. (1) Speculation is free here and costs
2 GB elsewhere: the MTP head is a tensor in shard 1, and the built-in head
measures faster than the MTP/*.gguf sidecar, so this variant downloads no
draft file and the wrapper appends no --mtp-model. That is a serve-path
property only, for one reason and not the length of the flag list: gufo bench
resolves nothing from this table, so a bench run is not this recipe and its
numbers are not upstream's serve-path numbers. Naming speculation there means
'--speculative mtp --mtp-model <shard 1>' by hand, and '--mtp-model' alone is
a silent trap -- it prints drafted=0 accepted=0, benches plain AR, and does
not warn, so an MTP column taken that way is AR numbers with an MTP label.
(2) The quants are not
all loadable. Gufo's probe accepts only a fixed set of expert tensor types,
and the IQ-family checkpoints store the experts in a type it rejects — so a
--quant below the Q4_K ladder is 25 GB spent to reach an error that never
mentions quantisation. The UD-Q5_K_* rungs bundle their n-gram table as Q5_1,
which the table reader will not open, so they are out too. The table is not
a sidecar and has no flag: it is shard 2, bound by name and streamed from
disk, which is why shard 2 must stay mounted for the life of the process and
why a box that cached any other quant of this repo only needs shard 1."
)

# The row order --help prints, and the order --variant all converges in.
GUFO_VARIANT_ORDER="qwen38-27b qwen38-flash qwen4-35b-a3b"

# gufo_variant_list
gufo_variant_list() {
  printf '%s\n' "$GUFO_VARIANT_ORDER"
}

# gufo_variant_is_known <name>
#   0/1. On failure it prints the valid names, because the commonest mistake
#   this getter sees is a name that does not exist and the fix is a rename.
gufo_variant_is_known() {
  local name="${1:-}" key
  for key in $GUFO_VARIANT_ORDER; do
    if [[ "$key" == "$name" ]]; then
      return 0
    fi
  done
  printf 'unknown Gufo variant "%s" — expected one of: %s\n' "${name:-<empty>}" "$GUFO_VARIANT_ORDER" >&2
  return 1
}

# gufo_variant_get <variant> <key>
#   Empty string for a key the variant does not override, which the caller is
#   expected to read as "no setting", not as "zero".
gufo_variant_get() {
  local variant="${1:-}" key="${2:-}" value
  value="${GUFO_VARIANT_TABLE["${variant}.${key}"]:-}"
  # notes are stored wrapped for readability; the consumer wants one string.
  if [[ "$key" == "notes" ]]; then
    value="$(printf '%s' "$value" | tr '\n' ' ')"
    value="${value//  / }"
  fi
  printf '%s\n' "$value"
}
