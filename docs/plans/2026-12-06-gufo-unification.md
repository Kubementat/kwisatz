# Plan — Unify the Gufo Strix Halo installs and add Qwen4-35B-A3B

**Branch:** `feat/gufo-unification` (off `develop`, at `1902270`)
**Research:** `docs/research/2026-12-06-qwen4-gufo-engine-support.md`,
`docs/research/2026-12-06-qwen4-35b-a3b-gguf-and-tuning.md`

## Goal

One code path that installs any Gufo-served model on AMD Strix Halo, so adding a
model is a table entry instead of a 600-line clone — and specifically so this box
can install **and load** `Qwen4-35B-A3B` with the settings upstream measures as
fast.

Success criteria:

1. `tasks/setup-gufo-strix-halo-qwen.sh --variant qwen38-27b|qwen38-flash|qwen4-35b-a3b|all`
   installs/loads each; `--variant all` converges all three and proves
   coexistence is an aperture question, not a "did I overwrite the other entry" one.
2. The two existing scripts still work exactly as before (same flags, env names,
   ports, model ids, `/srv/<dir>`s, same `--check` output), so `machine-config.yml`
   and existing installs do not break.
3. `qwen4-35b-a3b` actually serves a chat completion **on this Strix Halo box**,
   with `--speculative mtp` on the built-in head, and its `models.yml` entry is
   reachable through llama-swap on 9292.
4. The download cost of the new variant is stated honestly and paid once: it is
   ~24.7 GB of shard 1 + 0.9 GB of projector, not 34.6 GB.
5. Every claim the code makes about Gufo's flags is a flag the binary accepts.

## What the research decided for us

| # | Fact | Consequence for the code |
|---|---|---|
| R1 | Gufo **0.40.0** (2026-12-04, digest `sha256:5879bce86ea…afec`) is the first release containing `src/models/qwen4_35b_a3b`; absent in 0.39.0 | `versions.yml`: tag `0.40.0` + new manifest digest. Flag surface is otherwise identical to 0.35.0, so existing wrappers survive the bump |
| R2 | `--gpu-memory-utilization` **does not exist** in any Gufo release → `unexpected argument`, exit 2 | `GUFO_GPU_MEMORY_UTILIZATION` is currently a lever that, if anyone pulls it, kills the container on load. Remove it from the templates/`.env` owned keys (D6) |
| R3 | The n-gram/PLE table is **a tensor inside shard 2**, bound by name and streamed from disk with `O_DIRECT` + a fixed 128 MiB cache. No flag, no sidecar file | Nothing to download separately; but shard 2 must stay mounted for the process lifetime, which the whole-cache `ro` mount already guarantees |
| R4 | Upstream's recipe is `serve llm --model <shard 1> --speculative mtp --sessions 2 --context 32768` + `--mmproj mmproj-BF16.gguf`. The built-in `blk.40.nextn` head beats the `MTP/…-Q8_0.gguf` sidecar (82.1 vs 75.9 tok/s) | Qwen4 variant: `GUFO_SPEC_ARGS="--speculative mtp"`, `GUFO_DRAFT_REPO`/`PATTERN` **empty**, so the wrapper appends no `--mtp-model` |
| R5 | Gufo's probe **rejects** the `UD-IQ4_XS` set already cached here (`ffn_*_exps` stored as IQ4_XS; accepted is `{Q4_K,Q5_K,Q6_K,Q5_1,Q8_0}`) and the Q5_K quants bundle the table as `Q5_1`, which `NgramTable::Open` does not accept | `--quant` cannot be a free string for this model. Per-variant list of quants Gufo can load, and a hard stop with the accepted list before 25 GB is spent (D4) |
| R6 | shard 2 is byte-identical across quants (`419b93…`), so only shard 1 (24.7 GB) + `mmproj-BF16.gguf` (0.9 GB) are missing here | The disk gate must count *what is missing*, which `strix_resolve_pending_downloads` already does — keep that property and verify HF does not re-fetch the shared blob (D9) |
| R7 | `--context 0` means **native = 1,048,576** for Qwen4, and `--sessions` preallocates per-session state | Context must always be an explicit positive number. Never forward 0 (D5) |
| R8 | `--enable-yarn` is Flash-Next-scoped; `dflash2` is code-present in the Qwen4 engine but not advertised ("Qwen4 has no DFlash2 drafter yet"); README lists the model as **text and images**, no video | Both belong in the variant table as data, not in the wrapper (D3, D8) |
| R9 | The runtime image measures **3.77 GB installed**, not the `GUFO_IMAGE_GB=25` kwisatz assumes | Measure the image instead of trusting the constant (D7) |
| R10 | Gufo's auto RAM cache (half free, ≤32 GiB) bit co-resident setups (#387) and cold boots (#1198) | With `--variant all` possible, set `--cache-ram-bytes` explicitly per stack (D10) |

## Architecture

Three layers, one of them new:

```
tasks/setup-gufo-strix-halo-qwen.sh      # the engine: parse, gate, render, sync, test
lib/gufo-variants.sh                     # NEW: the data table (per-variant facts)
lib/strix-halo-helper.sh                 # unchanged contract, extended (siblings, budget)
templates/gufo-strix-halo-qwen/*         # one parameterized set, replacing two
tasks/setup-gufo-strix-halo-qwen38-{27b,flash}.sh   # shims: exec the unified script with --variant
```

**No new logic in the variants file** — it must be gettable data only, so the two
shims and the unified script can never disagree about what a variant *is*.

### `lib/gufo-variants.sh`

```sh
gufo_variant_is_known <name>          # 0/1, and lists valid names in the error
gufo_variant_list                     # "qwen38-27b qwen38-flash qwen4-35b-a3b"
gufo_variant_get <variant> <key>      # empty string for a key a variant does not override
```

Keys (every one is what `tasks/setup-gufo-strix-halo-qwen.sh` currently hard-codes
at the top — the migration is a move, not a rewrite):

`title`, `model_name`, `container`, `port`, `health_timeout`, `dir`, `repo`,
`quant_default`, `quant_supported` (space-separated, probe-derived), `shard_pattern`,
`mmproj_pattern`, `draft_repo`, `draft_pattern`, `spec_args`, `context`, `sessions`,
`cache_ram_bytes`, `shm_size`, `weights_gb`, `min_free_gb`, `input`, `reasoning`,
`aliases`, `revision_hint`, `notes`.

### Table

| key | `qwen38-27b` | `qwen38-flash` | `qwen4-35b-a3b` |
|---|---|---|---|
| `model_name` | `qwen3.8-27b-gufo` | `qwen3.8-flash-next-gufo` | `qwen4-35b-a3b-gufo` |
| `dir` | `/srv/gufo-qwen38-27b` | `/srv/gufo-qwen38-flash` | `/srv/gufo-qwen4-35b-a3b` |
| `port` / `container` | 8902 / `qwen38-27b-gufo` | 8901 / `qwen38-flash-gufo` | **8903** / `qwen4-35b-a3b-gufo` |
| `repo` | `unsloth/Qwen3.8-27B-GGUF` | `unsloth/Qwen3.8-Flash-Next-GGUF` | `unsloth/Qwen4-35B-A3B-GGUF` |
| `quant_default` | `UD-Q4_K_XL` | `UD-Q4_K_XL` | `UD-Q4_K_XL` |
| `quant_supported` | as today (no probe finding) | as today | `UD-Q4_K_S UD-Q4_K_M UD-Q4_K_XL UD-Q6_K UD-Q6_K_XL Q8_0 UD-Q8_K_XL` (Q5_K_* excluded: their table is `Q5_1`, which Gufo will not open) |
| `spec_args` | `--speculative dflash2` | `--speculative mtp` | `--speculative mtp` |
| `draft_repo/pattern` | `z-lab/Qwen3.8-27B-DFlash2-GGUF` / `Qwen3.8-27B-DFlash2-Q4_K_M*.gguf` | same repo / `MTP/mtp-Qwen3.8-Flash-Next-shared-Q8_0*.gguf` | **empty / empty** |
| `mmproj_pattern` | `mmproj-BF16.gguf` | `mmproj-BF16.gguf` | `mmproj-BF16.gguf` (BF16 is required by the loader; `mmproj-F16` is rejected) |
| `context` / `sessions` | 262144 / 1 | today's values | **32768 / 2** (upstream's measured pair) |
| `weights_gb` | 17.6 | 111.3 (93.7 at UD-IQ4_XS) | 36.2 (24.7 missing on this box — see D9) |
| `input` | text, image | text, image | **text, image only** — no video, whatever the model release says |

`shard_pattern` stays `<QUANT>/*.gguf` for the two 35B-class repos (Qwen4's layout is
`UD-Q4_K_XL/…-00001-of-00002.gguf` + `-00002`, which the existing shard-set code
already resolves by the `-N-of-M` rule) and `Qwen3.8-27B-<QUANT>*` for the 27B.

## Decisions

- **D1 — one task, data-driven, shims kept.** `machine-config.yml` and
  `AUTOMATIONS.md` reference the old paths; deleting them is a breaking change that
  buys nothing. Each shim parses its own flags exactly as today, exports them onto
  the unified script's names, and execs `--variant <name>`. `--help` stays
  per-script (the shim renders the variant's own numbers) so a user reading
  `./setup-gufo-strix-halo-qwen38-flash.sh --help` gets the text they had before.
- **D2 — `--variant all` installs sequentially, not in parallel.** Three 25–110 GB
  downloads and three image pulls at once on a 43 GB-free box is how you get a
  partial cache. It converges each variant in dependency order (cheapest first) and
  prints one combined verdict.
- **D3 — flags the engine owns vs flags the model needs** live in the table.
  `--enable-yarn` is off-table (Flash-Next-only, and kwisatz never sets it);
  `--sessions`/`--context`/`--cache-ram-bytes` are per-variant numbers.
- **D4 — `--quant` gets a gate for variants that declare `quant_supported`.** A
  Qwen4 `--quant UD-IQ4_XS` must fail in the gate, in words ("Gufo's probe accepts
  Q4_K/Q5_K/Q6_K/Q8_0 expert tensors; UD-IQ4_XS stores them as IQ4_XS and will exit
  with `No text provider found for model architecture`") *before* 25 GB lands. For
  the two 35.8-variants the list is empty, so behaviour is unchanged.
- **D5 — context is never forwarded as 0.** `gufo-serve.sh` renders `--context N`
  from the variant, and a `GUFO_CONTEXT_WINDOW=0`/empty in `.env` falls back to the
  variant default with a warning, because 0 means "native 1M" on this model and
  `-j 2` would preallocate against that.
- **D6 — drop `GUFO_GPU_MEMORY_UTILIZATION`.** It is a documented lever for a flag
  Gufo rejects. Removing it is a *user-visible* change to `.env`'s owned keys;
  the renderer already carries over unknown lines, so a hand-written
  `GUFO_GPU_MEMORY_UTILIZATION=` line simply stops being read — say so in the
  release notes and in `serve.env`'s comment block.
- **D7 — the free-disk gate measures the image** (`docker image inspect
  --format '{{.Size}}'`) and keeps `GUFO_IMAGE_GB` only as a documented fallback.
  The 25 GB constant overstates a cold install by ~7×, which makes the gate refuse
  installs that would fit.
- **D8 — no MTP sidecar download, anywhere.** Qwen4 gets speculation from the
  weights; the `MTP/mtp-Qwen4-35B-A3B-Q8_0.gguf` file is 2 GB for a server that is
  6 tok/s slower. `gufo-prepare.sh --list-files` must therefore report a Qwen4
  cache that needs shard 1 + shard 2 + `mmproj-BF16.gguf` and nothing else.
- **D9 — trust the content-addressed cache, but check it.** The plan is a normal
  `hf download --include` loop over the variant's patterns (the existing
  single-source-of-truth design), and the first real run on this box measures how
  many bytes actually moved. If HF re-fetches the identical shard-2 blob, that is a
  bug to fix by naming the missing file only, not something to design around now.
- **D10 — `--cache-ram-bytes` is set explicitly when more than one Gufo stack is
  installed.** One line per stack, sized so the sums fit; `--check` prints the sum
  alongside the aperture.
- **D11 — the memory-budget helper learns about three siblings.** Generalise
  `strix_sibling_*` to iterate `gufo_variant_list` rather than hard-coding
  `/srv/gufo-qwen38-flash`, and make `strix_status_memory_budget` sum every
  installed variant against the aperture. Today it knows "27b" and "both".

## File-by-file

| File | Change |
|---|---|
| `lib/gufo-variants.sh` | **NEW.** Table + 3 getters, no logic |
| `tasks/setup-gufo-strix-halo-qwen.sh` | **NEW.** The unified task: `--variant`, `--all`, all existing flags, gates, render, sync, smoke, summary |
| `tasks/setup-gufo-strix-halo-qwen38-27b.sh` | shim → exec with `--variant qwen38-27b` |
| `tasks/setup-gufo-strix-halo-qwen38-flash.sh` | shim → exec with `--variant qwen38-flash` |
| `templates/gufo-strix-halo-qwen/{serve.env,gufo-prepare.sh,gufo-serve.sh,models-entry.yml}` | **NEW.** One parameterized set |
| `templates/gufo-strix-halo-qwen38-{27b,flash}/` | deleted after the shims point at the new set |
| `lib/strix-halo-helper.sh` | sibling iteration + budget sum + the measured-image-size helper |
| `versions.yml` | `gufo.version: "0.40.0"`, `gufo.digest: sha256:5879bce86ea…afec` |
| `machine-config-inference.yml.example` | document `gufo.variants` / the new script name |
| `AUTOMATIONS.md` | rewrite the two Gufo sections as one, with the table |
| `docs/releases/v1.3.0.md` | notes (MINOR: new task + new config option, and the `GUFO_GPU_MEMORY_UTILIZATION` removal) |
| `tests/unit/test_versions.py` | keep green against the bumped pin |

## Test plan on this box

Order matters: the box has 43 GB free, `0.35.0` (the pin in `versions.yml`) and
`0.40.0` (pulled during research) both local, and the `UD-IQ4_XS` weights are
dead weight for Gufo.

1. `--variant qwen4-35b-a3b --skip-smoke` — proves the whole path but the load.
   Expect the disk gate to name 24.7 GB + 0.9 GB and nothing more.
2. Re-run without `--skip-smoke`. `df` first: after 25.6 GB the box should sit at
   ~17 GB. `docker logs`/`STATE_DIR/logs` for the probe message; the smoke test
   must return a real completion. Record tok/s against upstream's 58.2 (AR) /
   82.1 (MTP) at `gufo bench -p 2048 -n 128`.
3. `--variant all` with the two older variants skipped for weights
   (`--skip-smoke` on those) to prove the catalog merge, the port set 8901/8902/8903
   and the budget sum without downloading 111 GB.
4. `--check` on every variant + both shims + the unified script, diffed against
   their pre-change output.

**Explicitly not tested:** quality (we are not evaluating the model), the
`UD-Q5_K_*` table-swap path, and 1M-context behaviour.

## Risks worth a line in the code

The first load is the only real verification (research stopped one step short of
it: downloading was out of scope). If decode lands far under 58 tok/s, suspect the
n-gram table's SSD behaviour before anything else — 16 rows × every decoded token,
page-aligned `O_DIRECT`, ~930 reads/s, cache size fixed at 128 MiB.
And upstream's own release notes for this model exclude ~15 devlab suites, so
tool-calling and cache-heavy agents are known-weak on 0.40.0; that belongs in the
entry's metadata, not in a surprise.

## Semver

MINOR. New `tasks/` script + new config option; the removal of
`GUFO_GPU_MEMORY_UTILIZATION` is a documented lever going away, which is a
`machine-config.yml`-visible behaviour change but not a key rename. Tag + `VERSION`
move together when released, per the repo rule.

## Implementation status (2026-12-06)

Landed on this branch. What the verification actually showed, because
"renders identically" is the claim most likely to be quietly false:

- **Renders.** Both legacy variants were rendered by their `HEAD` scripts and by
  the unified task into the same layout, then diffed. `gufo-prepare.sh`
  `--list-files` output is byte-identical for both, and `.env` differs in exactly
  four owned keys and nothing else: `GUFO_GPU_MEMORY_UTILIZATION` gone (D6),
  `GUFO_CONTEXT_LENGTH=""` and `GUFO_CACHE_RAM_BYTES=""` added (empty, so the
  engine's own rule applies — the same behaviour as before, named instead of
  assumed), `GUFO_VARIANT=` added as a label. The catalog entry parses to the same
  mapping with the same aliases; only the comments and paths differ.
- **Differences that are the design, not drift.** `--context 0` now falls back to
  the variant's number out loud; the cache flags and the mmproj probe were added
  (they were absent or hardcoded before); `GUFO_SPEC_ARGS` with no draft row emits
  the backend flag without a path (the `qwen4-35b-a3b` recipe) where the old
  wrapper would have failed to find a file.
- **Behaviour.** `--variant` is required (the old scripts default to their row);
  `--state-dir` does not follow `--dir` (the legacy resolution order, kept so a
  `--dir` change cannot orphan `.state` and silently re-download); `--quant` on a
  row that declares its accepted quantisations dies in the gate before the
  download, which is what a 130 GB checkpoint demands.
- **Qwen4-35B-A3B.** Verified against a synthetic cache: `--list-files` lists the
  shard pattern and `mmproj-BF16.gguf`, `--check` proves the shard set is complete,
  and `GUFO_DRY_RUN=1 bash gufo-serve.sh` prints
  `serve llm --host … --port 8903 --model …-00001-of-00002.gguf
  --served-model-name qwen4-35b-a3b-gufo --context 32768 --sessions 2
  --mmproj …/mmproj-BF16.gguf --speculative mtp`, i.e. upstream's recipe with the
  built-in head and no `--gpu-memory-utilization` anywhere.
- **Pin.** `gufo` moved to 0.40.0 / `sha256:5879bce86eaf…afec`, verified against a
  local `docker images --digests`, not from the model card.
- **Not covered here:** no real download or load happened on this branch (that is
  the plan's own risk note), and `tests/unit/test_cli_commands.py::
  test_doctor_turns_a_shared_port_into_a_to_fix_item` fails on this machine
  because a live container named `buzz` publishes 127.0.0.1:8080 while the test
  asserts exactly one port item. It is the test reading the box, not the change.

## Status after the first real load (2026-12-06)

The first half of that last bullet is superseded by this section. It is left intact
because this file is a dated record of what was verified when it was written, and
its `buzz`-on-8080 note stays true and stays unrelated to anything in this plan.

What happened: `unsloth/Qwen4-35B-A3B-GGUF` at `UD-Q4_K_XL` was downloaded — 24.7 GB
of shard 1, with shard 2's 11.5 GB table blob reused from cache and not re-fetched,
which is D9 holding — loaded in 9.3 s, answered text and image prompts correctly on
port 8903, and measured **2,811 tok/s prefill** (84.3% of upstream), **57.34 decode
AR** (98.5%), **76.76 decode with the built-in MTP head** (93.5%) and **draft
acceptance 56/100**, each figure taken with the machine state on the same line. The
handle is `/tmp/gufo-qwen4-first-load-report.md` — scratch, not repo, so say so
wherever these numbers are quoted and re-run them if they ever become load-bearing.

**Confirmed, not just exercised:** the recipe flags in R4; `--speculative mtp` with no
`--gpu-memory-utilization` anywhere; D8's no-sidecar design, where the wrapper appends
no `--mtp-model` and the head takes effect anyway; and D9's content-addressed cache,
which is why a 36 GB checkpoint cost 24.7 GB of network.

**Corrected, and each correction is someone else's ticket or a standing question:**

- The resident estimate. The ~23 GiB the sizing arithmetic rests on (the load
  report reconciles it as ≈23.1) measured **30.5 GiB of GTT — 7.4 GiB more**. The
  extra is mmproj, `state_reserved_mib` and graph/allocator headroom, and only the
  first of those was ever priced.
- **D11's aperture.** Gufo printed `gpu_device_total_mib=64034`, i.e. **62.53 GiB of
  TTM page pool**, and budgets against that rather than the 115–120 GiB GTT window,
  so summing installed variants against 120 is over-generous by about 2× and the
  first refusal will land near 62.5. Re-deriving the budget table and the
  `does not fit` verdict is a behaviour change, not a doc fix:
  `.tickets/strix-aperture-ceiling-is-ttm-not-gttsize.md` holds it.
- The `--sessions 2 --context 32768` pair, as a *recommendation*. It served
  correctly, but that is inheritance from upstream's recipe rather than evidence it
  is optimal here; whether something else fits the same aperture better is still open.

The 84.3% prefill is the one gap, and it is not this branch: it is flat from
`pp1024` to `pp8192` and tracks the clock (1.9–2.4 GHz observed against ~2,900 MHz
advertised, pinned near 70 W), so it belongs to
`.tickets/qwen4-prefill-power-envelope.md`.
