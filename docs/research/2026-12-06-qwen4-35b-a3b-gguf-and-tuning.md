# Qwen4-35B-A3B: GGUF repos, file layout, and Strix Halo tuned settings

Research for `tasks/setup-gufo-strix-halo-qwen38-flash.sh`-style work on the new
Qwen4-35B-A3B checkpoint. Read-only repo work; every number below has a handle
(a URL, an API call, or local command output). Machine under consideration:
AMD Ryzen AI MAX+ 395 / Radeon 8060S (`gfx1151`), 125 GiB LPDDR5X unified,
120 GiB GPU/TTM reserve (kwisatz `GPU_RESERVE_GIB=120`), 51 GB free disk
(`df`: 761G used / 856G, 94%).

Model facts, confirmed from the model card and from GGUF metadata read locally:
35B total / ~3B active MoE (Gated DeltaNet + Qwen Sparse Attention, 256 experts,
2048 wide, 40 layers), **plus** a ~20.5B per-layer n-gram table ("PLE" /
"engram"), **plus** a ~2B MTP layer. Apache-2.0, native 1,048,576-token context,
released 2026-12-04. [Qwen model card via unsloth README](https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF)

## Verdict

Serve **`unsloth/Qwen4-35B-A3B-GGUF`, revision `85a51187d937…`** — the one kwisatz
already trusts and the one the upstream Gufo recipe pins; it is public, ungated and
needs no token, and it is what Gufo/`omarchy-local-ai`, HoodLLM and both llama.cpp
recipes run. **Quant for this box right now: `UD-IQ4_XS`**, because both of its
shards are already in the local HF cache (`~/.cache/huggingface/hub/models--unsloth--Qwen4-35B-A3B-GGUF/snapshots/85a51187d937d87d799be9a10fa30732ee31432c/`)
— 32.04 GB of weights and zero download cost — and the Strix Halo decode curve is
flat across quants (≈46 → 42 t/s from Q3 to Q8, per HoodLLM), so the bytes are
about quality, not speed. **Flags:** `gufo serve llm --model …-00001-of-00002.gguf
--mmproj mmproj-*.gguf --speculative mtp --sessions 2 --context 262144` plus Qwen's
thinking sampling (`--temperature 1.0 --top-p 0.95 --top-k 20`); **no `--mtp-model`
and no `MTP/` sidecar download** — Gufo's built-in `blk.40` head is faster than the
separate Q8_0 file (82.1 vs 75.9 tok/s) and the head is inside shard 1, and
keep `GUFO_CACHE_DISK_STAGING_BYTES=0` (the 64 GiB `--cache-disk` seen in the wild
would fill this disk). For a *fresh* install on 51 GB free the arithmetic is the
hard part, not RAM: image ~25 GB + weights + mmproj, so only `UD-IQ2_XS` and below
fit without freeing space, and the config worth freeing space for is `UD-Q4_K_XL`
(~62 GB of stack). One gotcha in the existing cache: the projector present is
`mmproj-F16.gguf`, not `mmproj-BF16.gguf`, so kwisatz's `GUFO_MMPROJ_PATTERN`
default would pull 0.9 GB more for nothing.

## 1. GGUF repos that exist today

Everything below was enumerated with `huggingface_hub.HfApi().repo_info(repo,
files_metadata=True)` on 2026-12-06; `gated: false` for all seven, i.e. **no
token is required by any of them** (`curl` to `huggingface.co/api/models/<repo>`
returns 200 without auth). "Official-derived" below means converted from
`Qwen/Qwen4-35B-A3B` weights with no behaviour change; none of the seven is an
uncensored/abliterated build — those live in *separate* repos (e.g.
`AtomicChat/Qwen4-35B-A3B-Uncensored-GGUF`, `SC117/Qwen4-35B-A3B-abliterated-UD-GGUF`,
which is the file Gufo's PR #1626 tests).

| Repo | Files | Content | Notes |
|---|---|---|---|
| `unsloth/Qwen4-35B-A3B-GGUF` | 61 (58 LFS) | 21 UD quants in per-quant dirs, 3 mmproj, `MTP/`, swappable `engram/` | Official-derived, imatrix/Dynamic 3.1. 7.4 M downloads. **kwisatz's trust anchor.** |
| `ggml-org/Qwen4-35B-A3B-GGUF` | 20 (4 quants × 3 shards, 11 MB `00001` + 28 GB + 4.9 GB) | `Q2_K`, `Q4_K`, `Q4_K_M`, `Q8_0`; `mmproj-…-Q8_0.gguf`; `mtp-…-{BF16,Q4_0,Q8_0}.gguf`; `convert.log` | The "official" GGUF (llama.cpp authors), 1.06 M downloads. **3-shard layout, so kwisatz's `<quant>/*.gguf` pattern still resolves — but note `00001` is 10,948,032 B, not a real weight file.** |
| `bartowski/Qwen4-35B-A3B-GGUF` | 78 | ~25 single-file quants IQ1_M…Q8_0, `layouts/*.json`, `perplexity.md`, imatrix, 2 mmproj, `…-imatrix.gguf` | Official-derived, imatrix from own calibration set, ships per-quant tensor layouts. 150 k downloads. Single file per quant (not sharded) for most sizes. |
| `Xylolabs/Qwen4-35B-A3B-GGUF` | 42 | 22 quants incl. VRAM-targeted `12/16/24/32GB-VRAM-Q8E`, `ple-…-{IQ4_NL,Q8_0}.gguf` tables, 2 mmproj, 3 MTP files, `BENCHMARKS.md`, `accuracy-by-size.csv` | Official-derived, cross-repo quality table (see §4). 19 k downloads. |
| `AtomicChat/Qwen4-35B-A3B-GGUF` | 103 | `AD-*` "Atomic Dynamic" quants + `split-ple/*` weight/PLE splits + `docs/low-memory.md` + 8 GB presets | Official-derived ("built from the original weights", imatrix). Uncensored variants explicitly in a **separate** repo. 63 k downloads. |
| `abacusai/Qwen4-35B-A3B-GGUF` | 15 | 7 single-file quants IQ3_M…Q8_0, `mmproj-…-F16.gguf`, `mtp-…-{Q4_K_M,Q8_0}.gguf`, `imatrix.gguf` | Official-derived from Qwen BF16, imatrix from bartowski's `calibration_datav3`, built with llama.cpp b12969. 3 k downloads. |
| `hoodllm/Qwen4-35B-A3B-GGUF` | 8 | 5 single-file quants `Q3_K_M…Q8_0`, README only | Official-derived, **imatrix-less** by its own admission, BF16 tensor protection applied (`hc_*`, `ssm_beta_alpha`, `ple_conv*` kept BF16). Carries the Strix Halo decode/prefill table. |

Not enumerated but relevant: `lmstudio-community/…-GGUF`, `mradermacher/…-GGUF`,
`KarLexAI/…`, `agentionai/…-AP-GGUF`, `huawei-csl/…-MACaQ-R-*` (2.75/3-bit), and
`ggml-org/Qwen4-35B-A3B-GGUF-old`.

**Answer to "which one"**: `unsloth` — same reason kwisatz chose it for the
Qwen3.8 line: it is the repo whose quant ladder, MTP embedding and swappable
n-gram table the other recipes benchmark against, it is public/ungated, and it is
the repo the Gufo upstream recipe pins.

## 2. Exact file layout of `unsloth/Qwen4-35B-A3B-GGUF`

From `HfApi().repo_info(..., files_metadata=True)` (bytes), revision
`85a51187d937d87d799be9a10fa30732ee31432c`:

```
README.md  LICENSE  .gitattributes
mmproj-BF16.gguf      902,822,144   <- root, not in a subdir
mmproj-F16.gguf       899,283,200
mmproj-F32.gguf     1,786,304,768
imatrix_unsloth.gguf_file             389,173,984
MTP/mtp-Qwen4-35B-A3B-Q8_0.gguf    2,006,805,984   <- the ONLY file under MTP/
engram/Qwen4-35B-A3B-engram-BF16.gguf_file  40,960,917,696
engram/Qwen4-35B-A3B-engram-Q8_0.gguf_file  21,760,487,616
engram/Qwen4-35B-A3B-engram-Q5_1.gguf_file  15,360,344,256
engram/Qwen4-35B-A3B-engram-IQ4_NL.gguf_file 11,520,258,240
engram/README.md  engram/set_split.py
BF16/Qwen4-35B-A3B-BF16-0000{1,2,3}-of-00003.gguf   3 shards
UD-*/Qwen4-35B-A3B-UD-<QUANT>-00001-of-00002.gguf   expert weights
UD-*/Qwen4-35B-A3B-UD-<QUANT>-00002-of-00002.gguf   the n-gram table ONLY
Q8_0/Qwen4-35B-A3B-Q8_0-0000{1,2}-of-00002.gguf
```

* **Per-quant subdirectory?** Yes — every UD quant lives in its own
  `<QUANT>/` directory with exactly two files. This matches kwisatz's
  `GUFO_SHARD_PATTERN="${GUFO_QUANT}/*.gguf"` unchanged.
* **Sharded?** Yes, always 1-of-2 + 2-of-2 for the UD quants (BF16 is 1-of-3).
  Verified locally against the cached shard 1: `split.no = 0`, `split.count = 2`,
  `split.tensors.count = 912`, and 911 tensor infos in shard 1.
* **What is in each shard.** Shard 1 = all transformer weights **including the
  MTP head**, whose tensors appear as `blk.40.nextn.{enorm,hnorm,eh_proj,
  hc_head_norm,hc_head_up,hc_head_down}.weight` (6 tensors at layer index 40 —
  40 model layers + 1 MTP layer). Shard 2 = **only** `per_layer_token_embd.weight`.
  Both read from the cached `UD-IQ4_XS/Qwen4-35B-A3B-UD-IQ4_XS-00001-of-00002.gguf`
  (gguf header dump, `gguf.gguf_reader`). Architecture string: `qwen4exp`.
  Other PLE metadata present: `ple.ngram_size=3`, `ple.heads_per_ngram=8`,
  `ple.conv_kernel=4`, `ple.layers`, `ple.layer_multipliers`, and 16-element
  `ple.head_offsets` / `ple.head_vocab_sizes` (≈10,000,0xx each, last offset
  150,002,747), i.e. unsloth's stated `128 × 160,003,584 = 20.5B values`.
* **mmproj?** Yes: `mmproj-BF16.gguf` (902.8 MB), also F16 (899.3 MB) and F32
  (1.79 GB), all at the repo root. Gufo's model page lists `mmproj-BF16.gguf` for
  images; every llama.cpp recipe in the wild passes `--mmproj` explicitly. The
  tokios compat page's claim that "vision is built in, so no separate `mmproj`" is
  contradicted by all four recipes that load one — treat the projector as required
  for image input.
* **MTP head?** Two ways. (a) Built into every quant at `blk.40` — unsloth: "Every
  Qwen4 GGUF includes the MTP head, so there is no separate MTP file and no `-md`
  flag"; its precision depends on the quant (Q4_K 0.49 GB … BF16 1.72 GB).
  (b) The optional sidecar `MTP/mtp-Qwen4-35B-A3B-Q8_0.gguf`
  (2,006,805,984 B). Gufo's docs: the built-in head does 82.1 tok/s vs 75.9 for the
  sidecar, with 56% vs 51% drafts kept, so **Gufo wants (a) and downloading (b) is
  2 GB for a slower server**. Gufo also converts the built-in Q5_K head to Q8_0 at
  load.
* **N-gram / PLE table: bundled *and* swappable.** Bundled as shard 2 (its exact
  size is the same across the whole 1-bit→4-bit ladder: 11,520,258,240 B
  = IQ4_NL; UD-Q5_* carry Q5_1 15,360,344,256; UD-Q6_K*/Q8_K_XL carry Q8_0
  21,760,487,616). The `engram/` copies are byte-identical to those shard-2 files
  except for three split-numbering header ints, and swap in two ways:
  `--ple <table>` on llama.cpp master (with `--exclude "UD-*/*-00002-of-00002.gguf"`
  to skip the bundled one), or hand-stamp `split.no/split.count` with
  `engram/set_split.py` for builds without `--ple`. The table files end in
  `.gguf_file` so repo scanners do not mistake them for models.
  **No `--ple`/table-offload flag is documented on the Gufo side** — Gufo's page
  lists both shards as required. (Open question, §7.)
* **Local cache state (verified).** The cached snapshot holds `UD-IQ4_XS/`
  shard 1 + shard 2 and `mmproj-F16.gguf` only: no `MTP/`, no `engram/`. Blob
  sizes 20,516,282,464 + 11,520,258,240 + 899,283,200 = 32,935,823,904 B
  (32.94 GB / 30.7 GiB). `du` agrees: 31 G.

## 3. Size ladder, and how much of it is the n-gram table

Bytes from the HF API; table share = shard 2 / total. Same numbers appear in
unsloth's own table as "download size" (and in Xylolabs' `BENCHMARKS.md`
cross-check). A `GB` here is 10⁹ bytes.

| quant | expert bytes (shard 1) | table bytes (shard 2) | total GB | table share | fits 51 GB (weights only) | fits image(25 GB)+weights inside 51 GB |
|---|---:|---:|---:|---:|---|---|
| BF16 | 112.81 (3 shards) | in-shard | 112.81 | — | no | no |
| UD-Q8_K_XL | 40.53 | 21.76 | 62.29 | 35% | no | no |
| Q8_0 | 38.23 | 21.76 | 59.99 | 36% | no | no |
| UD-Q6_K_XL | 30.45 | 21.76 | 52.21 | 42% | no | no |
| UD-Q6_K | 29.19 | 21.76 | 50.95 | 43% | no | no |
| UD-Q5_K_XL | 27.84 | 15.36 | 43.20 | 36% | yes | no |
| UD-Q5_K_M | 27.02 | 15.36 | 42.38 | 36% | yes | no |
| UD-Q5_K_S | 25.90 | 15.36 | 41.26 | 37% | yes | no |
| UD-Q4_K_XL | 24.72 | 11.52 | 36.24 | 32% | yes | no |
| UD-Q4_K_M | 23.66 | 11.52 | 35.18 | 33% | yes | no |
| UD-Q4_K_S | 22.66 | 11.52 | 34.18 | 34% | yes | no |
| UD-IQ4_NL | 21.58 | 11.52 | 33.10 | 35% | yes | no |
| **UD-IQ4_XS** | **20.52** | **11.52** | **32.04** | **36%** | **yes** | no (already on disk) |
| UD-Q3_K_XL | 19.36 | 11.52 | 30.88 | 37% | yes | no |
| UD-IQ3_S | 18.29 | 11.52 | 29.81 | 39% | yes | no |
| UD-IQ3_XXS | 17.21 | 11.52 | 28.74 | 40% | yes | no |
| UD-Q2_K_XL | 16.16 | 11.52 | 27.68 | 42% | yes | no (≈53.6 GB of stack) |
| UD-IQ2_M | 15.09 | 11.52 | 26.61 | 43% | yes | borderline |
| UD-IQ2_S | 14.02 | 11.52 | 25.54 | 45% | yes | borderline |
| UD-IQ2_XS | 12.95 | 11.52 | 24.47 | 47% | yes | **yes** |
| UD-IQ2_XXS | 11.88 | 11.52 | 23.40 | 49% | yes | yes |
| UD-IQ1_M | 10.83 | 11.52 | 22.35 | 52% | yes | yes |
| UD-IQ1_S | 9.75 | 11.52 | 21.27 | 54% | yes | yes |

Points that matter for sizing:

* **The table is a fixed cost that does not shrink with the quant** — 11.52 GB
  for everything from UD-IQ1_S to UD-Q4_K_XL, and *bigger* above that. abacusai
  puts it as "about two fifths of every file". So buying a smaller quant buys you
  expert bytes only: at UD-IQ1_S, 54% of the download is a lookup table.
* Table quality is not free either: unsloth measures relative RMSE against BF16
  of 0 (BF16), 0.0053 (Q8_0), 0.0377 (Q5_1), 0.0758 (IQ4_NL), and says a Q8_0
  table lowers mean KLD of `UD-Q4_K_XL` by ~6%, BF16 adds nothing over Q8_0, and
  dropping `UD-Q8_K_XL` to an IQ4_NL table *raises* KLD 33%.
* Byte-level cross-check of the split (my own header read of shard 1 vs the API):
  `UD-Q5_K_M`'s shard 2 is exactly `engram-Q5_1`, and `UD-Q6_K`'s is exactly
  `engram-Q8_0`, i.e. shard 2 sizes are table files, not expert leftovers.
* On **128 GB unified** the quants that fit with room are UD-Q4_K_XL … UD-IQ1_S
  (all ≤ 37 GB of weights) and the 8-bit classes too (59–62 GB); on **18–32 GB of
  disk** nothing sensible fits once the 25 GB runtime image is counted, and on
  18–32 GB of *VRAM/RAM* (unsloth's own guidance) the picks are `UD-IQ2_XXS`
  (12 GB), `UD-Q3_K_XL` (16 GB), `UD-IQ4_XS` (24 GB), `UD-Q4_K_XL` (32 GB).
* Best speed-per-byte: decode is bandwidth-bound, so within the ladder speed is
  nearly flat (see §4) and the *bigger* quant is the better deal whenever it fits.

## 4. Strix Halo measured performance (gfx1151, Radeon 8060S, 128 GB)

The strongest single statement came from HoodLLM, which measured its own quants on
a Strix Halo with MTP on and drew the obvious engineering conclusion: "decode
barely drops from Q3 to Q8 (~46 → ~42 t/s) — this model is bandwidth-bound, so buy
the biggest quant that fits your memory; speed is nearly free."
[hoodllm card](https://huggingface.co/hoodllm/Qwen4-35B-A3B-GGUF)

Gufo's own numbers (the engine kwisatz runs) come from the v0.40.0 model page and
from a merged upstream Strix Halo recipe: 58.2 tok/s AR decode / 3,336 tok/s
prefill at 2,048-token prompts, 82.1 tok/s with the built-in MTP head (56% drafts
kept); and on a 192 GB ZBook Ultra (Radeon 8065S, PRO 495): 89.3 tok/s short decode,
2,666 tok/s prefill at 31.7K, 41.7 GiB at load.
[Gufo Qwen4 page](https://gufo.blog/docs/0.40.0/models/qwen4-35b-a3b) ·
[omacom/omarchy-local-ai PR #193 + measurements/qwen4-35b-a3b-gufo-strix-halo.toml](https://github.com/omacom/omarchy-local-ai/pull/193)

Two independent Strix-Halo-on-Gufo field reports agree on the shape:
* HF discussion #68 (Gufo 0.40.0, `UD-Q4_K_XL`, 128 GiB, 100 GiB GTT cap): 1M
  context AR = 1,926.7 prefill / 43.78 decode, peak GTT 51.39 GiB; 4×262K MTP
  sessions = peak GTT 54.78 GiB, 2,659–2,664 tok/s *aggregate* prefill,
  44.0–70.5 tok/s decode; 2K prompt: 3,157.8/102.05 MTP vs 3,331.3/56.92 AR
  (64.4% acceptance). Peak GTT grew ~5.16 GiB per +262,144 tokens (AR) and
  ~5.85 GiB per added session. [link](https://huggingface.co/Qwen/Qwen4-35B-A3B/discussions/68)
* r/StrixHalo usage logs: `Q8_0` + `--mtp-model MTP/…Q8_0` + `--draft-tokens 7`
  reached PP 1,029.8 / TG 85.5, while the same box on `UD-Q8_K_XL` at 1M got
  556.3 / 51.1 and the poster's Qwen3.8-Flash-Next baseline got 703.3 / 56.1; the
  poster reports MTP "did not appear to be working effectively" on UD-Q8_K_XL.
  Log averages, not `gufo bench`. [link](https://redlib.freedit.in/r/StrixHalo/comments/1yd68cx/qwen435ba3b_on_strix_halo_with_gufo_early/)
* Gufo 0.40.0, Minisforum 128 GB, `UD-Q6_K_XL`, 64K fresh prefill + 5K decode,
  1 stream = 2,099 / 68.7 tok/s; 2 streams = 2,038 / 42.4 each (84.7 total);
  cold first round is a trap: 594–602 tok/s prefill and 218–328 s TTFT for 2×64K.
  [link](https://redlib.freedit.in/r/StrixHalo/comments/1ydsmav/qwen435ba3b_metrics/)

llama.cpp side (Vulkan and ROCm):
* `smfworks/qwen4-strix-halo`: ROCm, `UD-Q8_K_XL` (2 shards, 58 GiB) +
  `mmproj-BF16`, 262,144 ctx, `--parallel 2 --kv-unified`, MTP depth 2:
  decode 30–42 tok/s, prefill ≈868 tok/s on a 27.7K prompt; the same box on
  mainline Vulkan (b13002) got 26–36 decode / 517 prefill. GTT ≈48 GiB at idle,
  ≥59.8 GiB RAM free under 8 min load, 82 °C peak against an 85 °C guard.
  [repo + docs/BENCHMARKS.md](https://github.com/smfworks/qwen4-strix-halo)
* blog.zakaria.lu: **96 GB** box (BIOS gives 48 GB to the GPU), Vulkan build
  `a274a3948`, `UD-Q6_K_XL`, `-c 131072 -np 1`, MTP depth 2: 41.2 → 56.3 tok/s
  with MTP, prefill 784/920/883/708 tok/s at 512/2K/8K/32K, 426 tok/s at 74.5K.
  [link](https://blog.zakaria.lu/qwen4-35b-a3b-on-a-strix-halo-apu-41-tok-s-37-with-mtp-and-a-75k-token-needle)
* TokenMark (source-linked tracker) reports Strix Halo `Q4_K_M` llama.cpp/Vulkan
  at 62 tok/s (prefill 904.5) with mtp-3 and 53.2 tok/s (prefill 1,004.8) without,
  both at 131,072 ctx, from `sypherin/strix-halo-setup`.
  [link](https://tokenmark.app/model/Qwen4-35B-A3B)
* huppiflupp's one-machine list: mainline llama.cpp `1579b0254` + Vulkan,
  `UD-Q4_K_XL`, `llama-bench -fa 1 -ub 2048` = **48.5 tok/s** generation; lab/
  fork builds with a requantized dense trunk report far higher, non-comparable
  numbers on their own coding-duel harness.
  [link](https://github.com/huppiflupp/strix-halo-llm-speeds)
* Non-GGUF upper bounds for context (EXL3/FP8, Loom, SGLang) are in the table
  below; they are not on kwisatz's path.

**Methodology warnings / numbers I cannot stand behind:**
huppiflupp's 351/196 tok/s and sawansri's 102.2 tok/s "loom v2" figures are
task-specific or vendor-package numbers, not steady-state decode; `aic0d3r`
attributes "~82.1 t/s decode, 3,123–3,336 prefill on 128 GB" to Gufo 0.40.0
without measuring it (that phrasing is copied from Gufo's 2K-prompt benchmark);
the AMD launch blog's 92 tok/s is `hrx-loom` on a PRO 395 with Q4_K_M + MTP-3;
`crucible-strix-halo`'s 120–150 tok/s is EXL3/FP8 with a different engine and
`--spec 7 --lookup 7`. I would not quote any of those as this box's expected
speed. The `smfworks` prefill of ≈850 tok/s vs Gufo's 2,667 tok/s at 31.7K
prompt is a real, unexplained 3× gap between engines on near-identical hardware —
plausibly kernel quality + a different KV/recurrent state design, but I could not
find a methodology comparison.

## 5. Best-performance settings — separated by engine

### What Gufo-side sources say (kwisatz runs Gufo)

* **Quant: `UD-Q4_K_XL`** in the upstream recipe, with **both shards** and
  `mmproj-BF16.gguf`, revision pinned `85a51187d937…`.
  [recipe](https://github.com/omacom/omarchy-local-ai/blob/master/recipes/qwen4-35b-a3b-gufo.toml)
* **MTP: `--speculative mtp` only. No `--mtp-model`, no `MTP/…gguf` sidecar.**
  Gufo's page: built-in head 82.1 t/s / 56% kept vs sidecar 75.9 / 51%, and the
  recipe comment says the built-in head "outperforms the separate Q8_0 sidecar, so
  no extra MTP file is needed". Gufo's `gufo bench`/`gufo prompt` take the head
  from `--mtp-model` — pass the *first shard* there to use the built-in.
* **Context 262,144, sessions 2.** Two variants are published: `ctx=262144,
  peak_ram_gib=76, peak_gpu_gib=50`; and for 64 GB machines the same ctx with
  `--cache-ram-bytes 4294967296` → 52 / 48 GiB. "On 128 GB+ machines Gufo sizes
  its RAM prompt cache automatically (up to 32 GiB)."
* **Sampling: temperature 1.0, top_p 0.95, top_k 20** (thinking defaults). Gufo
  maps `minimal|low→low`, `medium|high→high`, higher `→xhigh`; a chat template
  refuses other efforts (a 400 on pi's default `medium`), so the recipe only lists
  `low|high|xhigh`.
* **`--sessions` matters, not just context.** Gufo reserves session state up front
  (issue #715: `--sessions 4 --context 262144` is *refused* on 128 GB), and the
  measured 2-stream cost on this model is −38% per-stream decode for +23% total
  throughput. 1 stream is the latency-optimal setting.
* **`--cache-ram-bytes`**: default = half of available RAM at load, ≤32 GiB, always
  leaving 4 GiB. Set it explicitly if you want deterministic memory, and size it to
  (state per token × longest conversation) + ~10%. Related bugs on this class of
  box: [#387 auto-cache exhausts the KFD limit when another model is co-resident],
  [#1198 load refused after cold boot because `CmaFree` is subtracted although
  `CmaTotal=0`].
* **`--cache-disk`**: off by default. A Strix Halo user runs 64 GiB of it. On 51 GB
  of free disk, keep kwisatz's `GUFO_CACHE_DISK_STAGING_BYTES=0`.
* **mmproj for vision**: `--mmproj /models/mmproj-BF16.gguf`, loaded on first use
  (~0.9 GB). No source in this set says Gufo can run Qwen4 vision without it.
* **GPU memory utilization / TTM**: no Gufo source asks for a `--gpu-memory-*`
  knob; the kwisatz side has `GUFO_GPU_MEMORY_UTILIZATION` blank by default and
  nothing here says to set it. What *is* required is the host aperture pair:
  `amdgpu.gttsize=131072 ttm.pages_limit=31457280` (kwisatz
  `GPU_RESERVE_GIB=120`).
* **KV-cache budget arithmetic (measured, not modelled):** start from Gufo's own
  published peaks. On 128 GiB: 33.75 GiB of weights in GPU/GTT; per-session /
  per-context growth ≈ 5.16 GiB per +262K tokens (AR) and ≈ 5.85 GiB per added
  session (262K×2 → 43.07 GiB GTT, ×4 → 54.78 GiB). So on this box with a
  120 GiB aperture: `120 − ~31 (UD-IQ4_XS) = ~89 GiB` of aperture for state and
  cache; `2 × 262K` needs ~43 GiB and Gufo's auto RAM cache ≤32 GiB lives in the
  host half of the same pool. 4×262K and a single 1M session are both inside the
  aperture on paper; the practical limit is the desktop/OS margin (`≥59.8 GiB
  MemAvailable` in the llama.cpp load test, `12.4 GB` as the llama.cpp-side
  thermal-guard floor).

### What llama.cpp-side sources say (for comparison / the manual fallback)

* `--load-mode mmap --lazy-mode on -ot per_layer_token_embd=CPU` in every llama.cpp
  recipe — the whole point is keeping the ~20B table out of GPU-visible memory and
  paging rows from SSD. No equivalent is documented for Gufo.
* `--n-gpu-layers all --flash-attn on`, `--ctx-size 262144 --parallel 2
  --kv-unified`, `--spec-type draft-mtp --spec-draft-n-max 2`, `--temp 1.0
  --top-p 0.95 --top-k 20 --min-p 0.0`, `--cache-ram 4096 --metrics`,
  env `HSA_ENABLE_SDMA=0` (inherited, "not A/B tested"), plus
  `amdgpu.gttsize=98304 ttm.pages_limit=25165824` (96 GiB variant in the smfworks
  recipe).
* **ROCm beat Vulkan on the same box** (35–42 vs 26–36 decode; 867 vs 517 prefill)
  in that recipe, though with different builds — while TokenMark's verified Strix
  Halo entries are Vulkan. kwisatz's Gufo stack uses HIP/ROCm already, which is
  where the better evidence points.
* MTP depth 2 is the right default: unsloth measured 1.30× at depth 2 vs 1.21× at
  1 and depth 3–4 slower, acceptance ≈0.68 at depth 2 and 0.48–0.51 at depth 3.
  Gufo's built-in head reports 56%.
* Smaller quants need `min_p=0.01` + `presence_penalty=1.5` to avoid loops
  (unsloth, for UD-IQ1_S / UD-IQ1_M / UD-IQ2_XXS).

## 6. Smallest useful config at 51 GB free, and the whole-stack disk cost

Current state: 51 GB free; 32.94 GB (30.7 GiB) of the `unsloth` weights already in
the HF cache. Runtime image `ghcr.io/gufo-org/toolboxes/gufo-runtime` is pinned at
**25 GB** in kwisatz (`GUFO_IMAGE_GB=25` in `tasks/setup-gufo-strix-halo-qwen38-flash.sh`).

| stack | bytes | free-disk check |
|---|---:|---|
| cached weights as-is (`UD-IQ4_XS` 2 shards + `mmproj-F16`) | 32.94 GB | already on disk — **0 GB download** |
| image 25 GB + `UD-IQ2_XS` (24.47) + mmproj (0.9) | 50.4 GB | fits 51 GB with ~0.7 GB spare |
| image 25 GB + `UD-IQ2_M` (26.61) + mmproj | 52.5 GB | needs ~2 GB freed |
| image 25 GB + `UD-Q2_K_XL` (27.68) + mmproj | 53.6 GB | needs ~3 GB freed |
| image 25 GB + `UD-Q4_K_XL` (36.24) + mmproj | 62.1 GB | needs ~11 GB freed |
| image 25 GB + `UD-Q4_K_XL` + mmproj + `MTP/…Q8_0` | 64.2 GB | needs ~13 GB freed, **and is slower (§5), so never pay it** |

So: **the quant that fits the ~25 GB weight budget on a clean 51 GB box is
`UD-IQ2_XS`** (24.47 GB) — and it is a real quality step: unsloth reports top-1
agreement 85.42% vs 93.20% for `UD-Q4_K_XL`, mean KLD 0.2035 vs 0.0375 (Xylolabs'
independent WikiText KL puts it at 0.2035/0.0474, same conclusion), so roughly
"1.5 generation levels down" in token fidelity, in exchange for a flat speed
advantage. The honest recommendation is therefore **not** to install `UD-IQ2_XS`
just to fit the disk: use the cached `UD-IQ4_XS` (32.04 GB, needs no download at
all, and Xylolabs scores its WikiText KL at 0.067 — 3.5× better than `UD-IQ2_XS`)
for the test, and treat `UD-Q4_K_XL` — the quant Gufo actually benchmarks and
ships as its recipe — as the install target once ~11 GB more is free.

Everything else the stack needs: no MTP file (built-in), one projector (0.9 GB),
and — if you ever want to swap the table — the `engram/` files cost 11.5–41 GB on
their own, so a table swap is a disk decision, not a memory one.

## Size table

| quant | files (relative to snapshot) | total bytes | total GB | fits 51 GB free (weights alone) | fits ~120 GiB GPU/TTM reserve |
|---|---|---:|---:|---|---|
| `UD-IQ1_S` | `UD-IQ1_S/…-00001-of-00002.gguf` 9,752,076,384 + `-00002-of-00002.gguf` 11,520,258,240 | 21,272,334,624 | 21.27 | yes | yes |
| `UD-IQ1_M` | same, 10,825,818,208 + 11,520,258,240 | 22,346,076,448 | 22.35 | yes | yes |
| `UD-IQ2_XXS` | 11,876,524,128 + 11,520,258,240 | 23,396,782,368 | 23.40 | yes | yes |
| `UD-IQ2_XS` | 12,954,108,000 + 11,520,258,240 | 24,474,366,240 | 24.47 | yes | yes |
| `UD-IQ2_S` | 14,020,075,616 + 11,520,258,240 | 25,540,333,856 | 25.54 | yes | yes |
| `UD-IQ2_M` | 15,092,736,096 + 11,520,258,240 | 26,612,994,336 | 26.61 | yes | yes |
| `UD-Q2_K_XL` | 16,161,538,144 + 11,520,258,240 | 27,681,796,384 | 27.68 | yes | yes |
| `UD-IQ3_XXS` | 17,214,963,808 + 11,520,258,240 | 28,735,222,048 | 28.74 | yes | yes |
| `UD-IQ3_S` | 18,288,935,008 + 11,520,258,240 | 29,809,193,248 | 29.81 | yes | yes |
| `UD-Q3_K_XL` | 19,360,743,520 + 11,520,258,240 | 30,881,001,760 | 30.88 | yes | yes |
| **`UD-IQ4_XS` (cached)** | 20,516,282,464 + 11,520,258,240 | 32,036,540,704 | 32.04 | yes (and already present) | yes |
| `UD-IQ4_NL` | 21,581,766,752 + 11,520,258,240 | 33,102,024,992 | 33.10 | yes | yes |
| `UD-Q4_K_S` | 22,655,508,576 + 11,520,258,240 | 34,175,766,816 | 34.18 | yes | yes |
| `UD-Q4_K_M` | 23,664,328,800 + 11,520,258,240 | 35,184,587,040 | 35.18 | yes | yes |
| **`UD-Q4_K_XL` (Gufo recipe)** | 24,719,106,144 + 11,520,258,240 | 36,239,364,384 | 36.24 | yes | yes |
| `UD-Q5_K_S` | 25,898,205,792 + 15,360,344,256 | 41,258,550,048 | 41.26 | yes | yes |
| `UD-Q5_K_M` | 27,017,822,816 + 15,360,344,256 | 42,378,167,072 | 42.38 | yes | yes |
| `UD-Q5_K_XL` | 27,838,636,640 + 15,360,344,256 | 43,198,980,896 | 43.20 | yes | yes |
| `UD-Q6_K` | 29,186,981,984 + 21,760,487,616 | 50,947,469,600 | 50.95 | no (>51 GB) | yes |
| `UD-Q6_K_XL` | 30,450,999,392 + 21,760,487,616 | 52,211,487,008 | 52.21 | no | yes |
| `Q8_0` | 38,232,743,776 + 21,760,487,616 | 59,993,231,392 | 59.99 | no | yes |
| `UD-Q8_K_XL` | 40,530,169,952 + 21,760,487,616 | 62,290,657,568 | 62.29 | no | yes |
| `BF16` | 3 shards: 36,113,704,416 + 35,736,365,888 + 40,960,917,696 | 112,810,988,000 | 112.81 | no | borderline (105.1 GiB of pure weights) |

Side files, same repo: `mmproj-BF16.gguf` 902,822,144 · `mmproj-F16.gguf`
899,283,200 · `mmproj-F32.gguf` 1,786,304,768 · `MTP/mtp-Qwen4-35B-A3B-Q8_0.gguf`
2,006,805,984 (not needed) · `engram/Qwen4-35B-A3B-engram-{BF16,Q8_0,Q5_1,IQ4_NL}.gguf_file`
40,960,917,696 / 21,760,487,616 / 15,360,344,256 / 11,520,258,240 ·
`imatrix_unsloth.gguf_file` 389,173,984. Whole repo (all quants, all side files)
992,164,357,096 B on the API, 734,878,548,000 B of deduplicated storage.

BF16 total, spelled out so the arithmetic is auditable:
36,113,704,416 + 35,736,365,888 = 71,850,070,304, and + 40,960,917,696 =
**112,810,988,000 B = 112.81 GB = 105.06 GiB**.

## Measured numbers table

Every row is one published measurement with its context. `ctx` is the server
context setting, `MTP` the speculative-drafting setting. Numbers in italic were
**not** measured by the cited source; they are attributed onward.

| quant | engine | ctx | MTP | decode t/s | prefill t/s | source / notes |
|---|---|---:|---|---:|---:|---|
| `UD-Q4_K_XL` | **Gufo 0.40.0**, HIP, 1 user | 32,768 | built-in `blk.40` | 82.1 | (bench `pp2048` method) | Gufo model page, "Two MTP heads", 2026-12-04. 56% drafts kept. |
| `UD-Q4_K_XL` | Gufo 0.40.0, HIP | 32,768 | sidecar `MTP/…Q8_0` | 75.9 | — | same page; 51% drafts kept. **Sidecar is slower.** |
| `UD-Q4_K_XL` | Gufo 0.40.0, HIP | — | off (AR) | 58.2 | 3,336 | Gufo model page Performance table, 2,048-token prompts, 0 cached prefix; 56.2/3,123 at 32,768 cached. |
| `UD-Q4_K_XL` | Gufo 0.40.0 (192 GB ZBook, 8065S) | 262,144 | built-in, 2 sessions | 89.3 short / 125.9 long / 254 code-edit | 2,666.6 at 31.7K | omacom recipe measurement TOML; 41.7 GiB at load, 123.3 GiB min available. Peak: 89.3. |
| `UD-Q4_K_XL` | Gufo 0.40.0, 128 GiB, 100 GiB GTT | 1,048,576 | off | 43.78 | 1,926.7 | HF discussion #68; 1,048,297 tokens actually prefilled, peak GTT 51.39 GiB, 0 faults. |
| `UD-Q4_K_XL` | Gufo 0.40.0, same box | 262,144 ×4 | built-in | 44.0–70.5 each | 2,659–2,664 aggregate | same; peak GTT 54.78 GiB; 66.5% acceptance across the window. |
| `UD-Q4_K_XL` | Gufo 0.40.0, same box | ~2,000 | built-in | 102.05 | 3,157.8 | same; AR reference 56.92 / 3,331.3. |
| `Q8_0` | Gufo 0.40.0 (128 GB) | 1,048,576 | `--mtp-model MTP/…Q8_0 --draft-tokens 7` | 85.5 | 1,029.8 | r/StrixHalo log averages, N=29, not `gufo bench`. |
| `UD-Q8_K_XL` | Gufo 0.40.0 (same box) | 1,048,576 | same | 51.1 | 556.3 | same poster; "MTP did not appear to be working effectively" with this quant. Baseline for Qwen3.8-Flash-Next `UD-Q4_K_XL`: 56.1 / 703.3. |
| `UD-Q6_K_XL` | Gufo 0.40.0, Minisforum 128 GB | 64K/round + 5K gen | (not stated) | 68.7 (1 stream) / 42.4 each at 2 streams (84.7 total) | 2,099 / 2,038 | r/StrixHalo metrics post, N=8 steady state; cold 2-stream round 1: 594–602 / 218–328 s TTFT. |
| `UD-Q8_K_XL` | llama.cpp Unsloth ROCm b12966, 262,144, `--parallel 2 --kv-unified`, FA, MTP depth 2 | 262,144 | on (2) | 30–42 (35–42 for a single stream) | ≈850–868 at 27.7K | smfworks recipe + docs/BENCHMARKS.md, one ROG Flow Z13. |
| `UD-Q8_K_XL` | llama.cpp mainline b13002 **Vulkan**, same box | 262,144 | on | 26–36 | 517 | same source; also ran hotter (81 vs 82 °C). |
| `UD-Q6_K_XL` | llama.cpp Vulkan build `a274a3948` | 131,072 | off | 41.2 (42.7 tg128 / 41.5 tg512) | 784 / 920 / 883 / 708 at 512/2K/8K/32K | blog.zakaria.lu — **96 GB** box, not 128 GB. |
| `UD-Q6_K_XL` | same, same box | 131,072 | on (2) | 56.3 (54.0/54.1/60.7) | — | same; +37% for one flag; best case (temperature-0 counting probe). |
| `Q4_K_M` | llama.cpp Vulkan | 131,072 | mtp-3 | 62 | 904.5 | TokenMark, "Verified (ran it)", source `sypherin/strix-halo-setup`. |
| `Q4_K_M` | llama.cpp Vulkan | 131,072 | off | 53.2 | 1,004.8 | same. |
| `Q3_K_M` … `Q8_0` (hoodllm) | llama.cpp Vulkan(?) `--spec-draft-n-max 2` | not stated | on (2) | 46.3 / 45.1 / 45.5 / 42.3 / 41.7 | 423 / 248–400 / 307 / 335 / 370 | hoodllm card; own quants, imatrix-less, engram lazy-loaded from NVMe, thinking mode, "indicative, not lab-grade". Acceptance 0.45/0.42/0.47/0.50/0.56. |
| `UD-Q4_K_XL` | llama.cpp master `1579b0254` Vulkan, `llama-bench -fa 1 -ub 2048` | not stated | off | 48.5 | pp2048 (value not separated) | huppiflupp list. Lab/fork rows (351 / 196 / 102 tok/s) are coding-duel metrics on patched builds — not comparable. |
| `Q4_K_M` (loom) | AMD `hrx-loom` 0.3.0 | not stated | MTP-3 | 92 | — | AMD launch blog, PRO 395. *Not measured by smfworks.* |
| `Q4_K_M` (loom) | loom-fun package | 1K / 2K / 32K | — | 71.5 / 80.7 / 66.8 | ≈2,100–2,370 | loom-fun card. |
| `EXL3 4.08 bpw` | crucible 0.41.5, `CRUCIBLE_PLE_HOST=1` | 4K / short | `--spec 7 --lookup 7` | 120.4 code, 139.7–149.0 at 4K | — | Different engine + format, not GGUF/Gufo. |
| `NVFP4` | SGLang | — | mtp-3 | 400.9 | — | RTX PRO 6000, not Strix Halo; included only as an upper bound. |
| `UD-Q4_K_XL` (35.5 GB, requantized trunk) | llama.cpp lab halo-box + lab patches, Vulkan, `ngram-simple` + MTP-Q8_0 depth 2 | 262,144 | on | 83 at temperature 1.0; 60.5 on llama-bench | pp2048 | huppiflupp; own requant (KLD 0.045), so both the weights and the build differ. |

## 7. Open questions / risks

**Confirmed, but worth stating twice for the task script:**

1. **kwisatz's Qwen3.8 defaults carry over badly in one place.** The flash recipe
   sets `GUFO_DRAFT_PATTERN="MTP/mtp-Qwen3.8-Flash-Next-shared-Q8_0*.gguf"` and
   `GUFO_SPEC_ARGS="--speculative mtp"`, and the serve wrapper appends the path
   flag itself. For Qwen4, `MTP/` contains exactly one file and Gufo says the
   built-in head is better; a Qwen4 recipe must ship `GUFO_DRAFT_REPO`/`PATTERN`
   empty while keeping `GUFO_SPEC_ARGS=--speculative mtp`. Otherwise the install
   spends 2 GB and loses ~7 tok/s.
2. **`hf download` takes one `--include` per pattern** (or so `aic0d3r`'s v2.9.0
   changelog asserts after hitting exactly this bug on this very model: "fetched
   only the projector and the MTP sidecar, then failed its integrity check on the
   two missing UD-Q4_K_XL shards"). kwisatz's `gufo-prepare.sh` already loops one
   pattern per call, so it does not have the bug — but it is the failure mode to
   look for if a Qwen4 gate ever reports a partial cache.
3. **The cached projector is `mmproj-F16.gguf`, not BF16.** kwisatz's
   `GUFO_MMPROJ_PATTERN="mmproj-BF16.gguf"` would call the cache incomplete and
   pull 0.9 GB. Either set the pattern to F16 for this box or accept the download.
4. **Gufo reserves per-session state up front** and refuses combinations that do
   not fit (gufo-org/gufo#715), and its automatic RAM cache (half of free, ≤32 GiB)
   has bitten co-resident-model setups (gufo-org/gufo#387) and cold-boot loads
   (#1198). With two engines or two stacks on this box, set `--cache-ram-bytes`
   explicitly instead of trusting `0`.

**What I could not confirm:**

* **No Gufo-side equivalent of `-ot per_layer_token_embd=CPU` / `--ple` is
  documented.** Gufo's Qwen4 page lists both shards as *needed for text*, and
  nothing on gufo.blog mentions the n-gram table's placement. So: does Gufo page
  the table, pin it in GTT, or take a `--ple`-style flag in 0.40+? Not answered.
  (One data point the other way: the 128 GiB field eval put 33.75 GiB of weights
  plus ~17 GiB of state in 51 GiB of peak GTT, which is consistent with the table
  being resident.)
* **Why the same model+quant reads ~850 tok/s prefill on llama.cpp/ROCm and
  ~2,650 tok/s on Gufo** at 27–31K prompts. Both sides' write-ups give their own
  numbers and no cross-engine method.
* **Whether `UD-Q8_K_XL`'s MTP head really is broken with Gufo** (the r/StrixHalo
  report is one user's log averages, self-flagged as undiagnosed). Gufo's own page
  says the built-in head is converted from Q5_K, while `UD-Q8_K_XL`'s is BF16
  per unsloth — a plausible mechanism nobody has confirmed.
* **Disk:** no source gives the Strix Halo Gufo runtime image's installed size,
  so the 25 GB figure is kwisatz's own `GUFO_IMAGE_GB`, and the omacom image for
  the same engine is 268.9 MB *compressed* — a 100× disagreement that is almost
  certainly "different thing" (a thin Caddy-fronted image vs the ROCm/HIP
  `gufo-runtime` kwisatz pins), but it means my "image 25 GB" budget line is
  kwisatz's number, not an upstream measurement.
* The `tokios` compat claim that Qwen4 vision needs no projector is contradicted by
  every recipe that passes `--mmproj`; the `hoodllm` claim that "the official GGUF
  ships Q4_K_M / Q6_K / Q8_0" is contradicted by `ggml-org`'s tree (Q2_K, Q4_K,
  Q4_K_M, Q8_0 — no Q6_K). Both are small, harmless inaccuracies, but they show
  the repo-level prose is not authoritative; the API file listings above are.
* A couple of quality numbers disagree between sources (unsloth's KLD vs Xylolabs'
  KL on the same files) because they are different eval sets; I have not tried to
  reconcile them.
