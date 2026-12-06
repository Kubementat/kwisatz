# Gufo runtime support for Qwen4-35B-A3B on AMD Strix Halo (2026-12-06)

Research brief for `tasks/setup-gufo-strix-halo-qwen4-35b-a3b.sh` (not yet written).
Everything below was verified today against Gufo 0.40.0: the GitHub source at tag
`v0.40.0`, the `ghcr.io` registry, and **the pulled runtime image** (`docker run
... serve llm --help`, `gufo diagnose`, two real load attempts). Claims that are
*not* runtime-verified are labelled **[source]** or **[inferred]**, and what could
not be confirmed at all is in *Open questions / risks*.

## Verdict

Gufo **0.40.0** (tag without `v`, published 2026-12-04, registry digest
`sha256:5879bce86eafb25d8fcd2e60098461487b44084f5d31fd932ebf772038e7afec`) is the
first release that supports Qwen4-35B-A3B: it is the first tag containing
`src/models/qwen4_35b_a3b` (absent at `v0.39.0`), the runtime advertises provider
`qwen4-35b-a3b-q4`, and its probe claims the file. It works with
`gufo serve llm --model <first-shard> --speculative mtp --sessions 2 --context 32768`
plus `--mmproj mmproj-BF16.gguf` for images: **no MTP sidecar and no separate
n-gram/PLE table file** — Gufo takes the MTP head from `blk.40` of the weights and
binds the PLE table out of the GGUF's second shard, streaming it from disk with
`O_DIRECT` and a fixed 128 MiB row cache (so the table costs SSD bandwidth, not
RAM). Two corrections to the brief matter for the plan: **`--gpu-memory-utilization`
does not exist in any Gufo release we have** (checked in 0.35.0 and 0.40.0 help,
and nowhere in the 0.40.0 tree), and the **cached `UD-IQ4_XS` checkpoint on this
box will not load** — Gufo's probe rejects it before loading, so the pinned recipe
must download `UD-Q4_K_XL` (~34.6 GiB). The flag surface of `serve llm` is
identical to the currently pinned 0.35.0 apart from one default and a heading, so
the existing `templates/gufo-strix-halo-qwen38-*` wrappers survive a bump. What I
could not do is an actual load of the model: it needs the 23.0 GiB `UD-Q4_K_XL`
shard 1, which is not cached, and the coordinator said not to download.

## 1. Which Gufo release first supports it

| Fact | Value | Evidence |
| --- | --- | --- |
| First release with the model | **0.40.0**, 2026-12-04T13:18:05Z | `curl -s https://api.github.com/repos/gufo-org/gufo/releases?per_page=6` → `v0.40.0 2026-12-04T13:18:05Z`; its notes list `feat(qwen4-35b-a3b): add the Qwen4 35B-A3B model (#1614)` |
| Merge of the model | PR #1614, merged 2026-12-04T09:51:53Z, `base: main`, commit `f71fa46` | `curl -s https://api.github.com/repos/gufo-org/gufo/pulls/1614` |
| Absent one release earlier | `src/models/qwen4_35b_a3b` → `Not Found` at `v0.39.0`, present (48 entries) at `v0.40.0` | `curl -s https://api.github.com/repos/gufo-org/gufo/contents/src/models/qwen4_35b_a3b?ref=v0.39.0` / `?ref=v0.40.0` |
| Newest tag today | **0.40.0** (also aliased `0.40`, and `latest` points at the same digest) | `curl -s -H "Authorization: Bearer $TOKEN" https://ghcr.io/v2/gufo-org/toolboxes/gufo-runtime/tags/list` → `[…, "0.39.0","0.39","0.40.0","0.40"]`; `docker inspect --format '{{index .RepoDigests 0}}' …:0.40.0` → `ghcr.io/gufo-org/toolboxes/gufo-runtime@sha256:5879bce86ea…afec`, and `latest`/`0.40` return the same `docker-content-digest` |
| Registry probe of the tag | HTTP **200** for `manifests/0.40.0`, `docker-content-digest: sha256:5879bce86ea…afec`, image index 16,056 B, 99 layers ≈ 3.84 GB compressed | `curl -s -D- -o /dev/null -H "Authorization: Bearer $TOKEN" -H "Accept: application/vnd.oci.image.index.v1+json" https://ghcr.io/v2/gufo-org/toolboxes/gufo-runtime/manifests/0.40.0`; `docker pull ghcr.io/gufo-org/toolboxes/gufo-runtime:0.40.0` → `3.77GB` image, digest matches the manifest |
| Binary identifies itself as 0.40.0 | `gufo version 0.40.0 (37f2000)`, Extension API `0.3.67`, built extensions include `qwen4_35b_a3b 0.1.0`, `provider qwen4-35b-a3b-q4: available` | `docker run --rm --entrypoint gufo ghcr.io/gufo-org/toolboxes/gufo-runtime:0.40.0 --version` |
| Nothing in 0.40.0 breaks our flags | diff of `serve llm --help` 0.35.0 → 0.40.0 | `docker run --rm --entrypoint gufo …:0.35.0 serve llm --help` vs `…:0.40.0`; ignoring column width the only content changes are `General:` → `Options:` and `--cache-disk-staging-bytes` Flash-Next default `1 MiB` → `8 MiB` |

**Not confirmed:** no dated/`edge` tag was checked for the model; `edge` resolves to
digest `sha256:bf1b8592…d21`, which was not inspected. The conclusion that 0.40.0 is
the *first* release rests on the file-presence check above and the PR date, not on
`git log --follow` per tag.

## 2. The `serve llm` flag surface of 0.40.0 (real output)

From `docker run --rm --entrypoint gufo ghcr.io/gufo-org/toolboxes/gufo-runtime:0.40.0 serve llm --help`
(exit 0), trimmed to the groups that matter here:

```text
Model:
  -m, --model <PATH>            Path to GGUF model file (required)
      --mmproj <PATH>           Qwen BF16 vision sidecar (auto-discovered beside model)
      --served-model-name <ID>  Model identifier exposed by the OpenAI API (repeatable; the first is primary)
  -c, --context <N>             Context tokens per session (default: 0 = model native context)
      --enable-yarn             Flash-Next: YaRN for --context above the native 262144; each session stays native until it holds more than 262144 tokens
Reasoning Defaults:
      --think <MODE>              Default reasoning mode: on, off, or auto (default: model)
      --reasoning-effort <LEVEL>  Default effort: auto, minimal, low, medium, high, xhigh, or max
      --preserve-thinking <MODE>  Replay prior reasoning: on, off, or auto
      --reasoning-budget <N>      Reasoning tokens before </think> is forced: -1 unlimited, 0 none (default: -1)
Speculative:
      --speculative <MODE>     HTTP draft backend: dspark, dflash2, mtp, or off
      --dflash-model <PATH>    Path to Qwen DFlash2 GGUF file
      --mtp-model <PATH>       Path to the Qwen MTP draft GGUF (Qwen3.8-Flash-Next: the mtp-...-shared-*.gguf sidecar)
      --dspark-model <PATH>    Path to DeepSeek V4 Flash DSpark support GGUF file
  -d, --draft-tokens <N>       Deprecated and ignored: each model sets its draft length
      --min-draft-tokens <N>   Deprecated and ignored: each model sets its draft length
      --prefill-chunk <N>      Deprecated and ignored: prompts beside decoders are split by layers
      --max-pending <N>                Maximum queued generation requests; 0 rejects when every session is busy (default: 16)
      --max-pending-per-client <N>     Maximum queued requests per client IP (default: --max-pending)
      --request-timeout-ms <MS>        Queue plus generation timeout; 0 disables it (default: 0)
      --stall-timeout-ms <MS>          Exit as device_lost when generation makes no progress for this long; at least 60000, 0 disables it (default: 0)
      --max-output-bytes <N>           Maximum generated bytes per request (default: 1048576)
      --max-buffered-output-bytes <N>  Maximum queued stream bytes per request (default: 65536)
      --max-buffered-output-total <N>  Maximum queued stream bytes across requests (default: 262144)
Cache:
      --cache-ram-bytes <N|off>       Retained RAM-cache byte budget (default: 0 = auto: half of free RAM, at most 32 GiB; explicit values may use free RAM minus 4 GiB). off keeps no RAM checkpoints and commits no cache memory; sessions still reuse their own live state, and --cache-disk still works (Qwen and Flash-Next then use up to 512 MiB of backing for disk captures)
      --cache-disk <DIR>              Opt-in restart-safe continuation cache directory (Flash-Next: owned by one process)
      --cache-disk-bytes <N>          Retained disk-cache byte budget (default: 8589934592)
      --cache-disk-staging-bytes <N>  Flash-Next: pinned disk transfer buffer allocated at startup within the RAM ceiling, not a checkpoint size limit (default: 0 = 8 MiB). Other models: RAM limit for queued snapshots and each disk read (default: 0 = auto, at most the disk budget and 1/8 available RAM)
      --log-progress       Log live prefill and decode progress (needs --log-level=info or debug)
      --trace <PATH>       Append text request bodies, rendered prompts, generated text and replies to PATH as JSON Lines
Server:
  -i, --host <IP>              Bind address
  -p, --port <N>               Port to listen on
  -j, --sessions <N>           Preallocated GPU request sessions
      --max-connections <N>    Maximum simultaneous HTTP connections
      --max-request-bytes <N>  Maximum HTTP request body bytes
```

What the question asks for, point by point:

- **n-gram / PLE / Engram tables**: there is **no flag at all** — no `--ple`, no
  table path, no SSD-offload knob. The table is a GGUF tensor read by
  `NgramTable::Open` through `weight_source.cpp`
  ([src/models/qwen4_35b_a3b/weight_source.cpp:62-67],
  [src/models/qwen4_35b_a3b/weights.cpp:323-332]); the disk streaming is intrinsic,
  not optional **[source]**.
- **MTP / speculative backends**: `--speculative mtp|dflash2|dspark|off`; the model's
  own extension advertises only `"speculative": ["mtp"]`
  ([src/models/qwen4_35b_a3b/extension.json], `providers[0].speculative`), and
  `LoadQwen4Model` rejects any backend other than `mtp`/`dflash2`
  ([src/models/qwen4_35b_a3b/drivers.cpp:186-196]) — so `dflash2` for this model is
  code-present but not in the advertised set; treat `mtp` as the only supported draft.
- **mmproj / vision projector**: `--mmproj <PATH>`, help says "Qwen BF16 vision
  sidecar (auto-discovered beside model)". The auto-discovery looks for
  `mmproj-BF16.gguf` in the model's directory and then its parent (two levels)
  ([src/families/qwen/vision/encoder.hip:597-608]), validates `general.architecture
  = clip`, `general.type = mmproj`, `clip.projector_type = qwen3vl_merger`, 27 blocks,
  image_size 768, projection_dim ∈ {5120, 2560, 2048}
  ([src/families/qwen/vision/encoder.hip:415-460]), and **requires every projector
  weight to be BF16** ([src/families/qwen/vision/encoder.hip:494-507]).
- **`--gpu-memory-utilization`**: **does not exist** in 0.40.0 and not in 0.35.0
  either — `grep -rn "gpu.memory" /tmp/gufo-src` finds no CLI option (only an HTTP
  error code string in `src/serving/api/image_api.cpp:78`), and passing it gives
  `error: unexpected argument '--gpu-memory-utilization' found` with **exit 2**
  (`docker run --rm --entrypoint gufo …:0.40.0 serve llm --model /dev/null --gpu-memory-utilization 0.9`).
  The task brief's flag list is wrong on this point.
- **`--sessions`, `--context`, prompt-cache disk staging**: present with the
  spellings above (`-j`, `-c`, `--cache-disk`/`--cache-disk-bytes`/
  `--cache-disk-staging-bytes`), all confirmed by running the binary.
- **new MoE-specific or 1M-context-specific flags**: none. `--enable-yarn` is the
  only context-related addition and its own help text scopes it to Flash-Next's
  native 262144; Qwen4's native context is already 1,048,576 (see §4), so YaRN is
  not needed for 1M and should not be set. There is no MoE flag; expert routing is
  fixed by the checkpoint geometry.

The exit code contract holds: unknown flag → `exit=2`, message on stderr
(verified with the command above).

## 3. Upstream's validated recipe for this model

Yes — Gufo documents it twice, in the README table and in its own model page:

- `README.md` (tag v0.40.0), Models table:
  `| [Qwen4 35B-A3B](docs/models/qwen4-35b-a3b.md) | Text and images | Apache 2.0 |`
  (fetch `https://raw.githubusercontent.com/gufo-org/gufo/v0.40.0/README.md`).
  Note the modality column: **text and images** — Gufo does not claim video.
- `docs/models/qwen4-35b-a3b.md`, "Run" section, quoted verbatim:

  ```sh
  gufo chat --model qwen4-35b-a3b-q4
  gufo serve llm --model qwen4-35b-a3b-q4 --speculative mtp \
    --sessions 2 --context 32768
  ```

  with the sentence: *"The weights carry the model's multi-token prediction (MTP)
  head, so `--speculative mtp` needs no other file."*

**The flag pair upstream uses** is `--speculative mtp` with **no** sidecar
(the built-in `blk.40.nextn` head, recommended: 82.1 tok/s, 56% drafts kept) or, if
you want the separate file, `--speculative mtp --mtp-model <MTP/mtp-Qwen4-35b-a3b-Q8_0.gguf>`
(75.9 tok/s, 51%). `ResolveMtpPath`
([src/models/qwen4_35b_a3b/probe.cpp:67-81]) implements "no `--mtp-model` → look for
`blk.<N-1>.nextn.eh_proj.weight>` and use the model file itself", which is what makes
the sidecar optional. For `gufo bench`/`gufo prompt` the head comes from
`--mtp-model`, so pass the first shard there if you want the built-in one
(`docs/models/qwen4-35b-a3b.md`, "Run").

`--mmproj <…>/mmproj-BF16.gguf` is the image path; without it, image input throws
`image input requires a matching --mmproj BF16 sidecar`
([src/models/qwen4_35b_a3b/drivers.cpp:172-174], [runner.cpp:164]).

Gufo's own install of the recipe is `gufo model install qwen4-35b-a3b-q4`, driven by
`src/models/qwen4_35b_a3b/models.lock.json`: HF repo `unsloth/Qwen4-35B-A3B-GGUF`,
revision `85a51187d937d87d799be9a10fa30732ee31432c`, weights `UD-Q4_K_XL/*` (two
shards, sha256 `c70ce391…` and `419b9385…`), mmproj `mmproj-BF16.gguf`
(`db3ccef7…`), optional mtp `MTP/mtp-Qwen4-35B-A3B-Q8_0.gguf` (`397b01d2…`).

Measured numbers upstream reports (Strix Halo, Dec 4 2026, `gufo bench -p 2048 -n 128`,
PR #1614 and `docs/models/qwen4-35b-a3b.md`): pp2048 3,336 tok/s, tg128 58.2 tok/s AR,
82.1 tok/s with the built-in MTP; llama.cpp under the same conditions 1,282 / 42.5.
**Not reproduced by me** — no supported weights are cached here.

## 4. Does Gufo need the PLE / n-gram table as a separate file?

**No. It is a tensor inside the GGUF, and it must come with the weights.** The chain:

1. The table is `per_layer_token_embd.weight`, `[128, 160003584]` = 20.5B values.
   In the cached HF tree the second shard holds *only* this tensor
   (`python -m gguf` on `UD-IQ4_XS-…-00002-of-00002.gguf` → `tensors: 1`,
   `IQ4_NL`, `10.73 GiB`, dims `[128, 160003584]`), and
   `engram/README.md` in the same repo states it as a rule: *"Every quant in this
   repo is two files, and the second one (`-00002-of-00002.gguf`) holds only this
   table."* (`https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF/raw/main/engram/README.md`)
2. Gufo binds it by name out of the *mapped regions of the shard that contains it*
   (`weights.ple_table.shard/file_offset`) and opens a random-read handle on that
   file: `NgramTable::Open(reader_->GetMappedRegions()[t.shard].file_descriptor,
   t.file_offset, t.rows, config.ple_head_dim, t.type)`
   ([src/models/qwen4_35b_a3b/weight_source.cpp:62-67],
   [weights.cpp:323-332]).
3. Reads go through `platform::ReopenRandomReadFile(file, direct_)`, i.e. a second
   `O_DIRECT` descriptor, with 128 worker threads, a **fixed 128 MiB LRU row cache**
   (`constexpr std::size_t kCacheBytes = 128 * 1024 * 1024`) and a warmer thread
   ([src/models/qwen4_35b_a3b/ngram.cpp:31, 170-197, 312-342]). Accepted table
   types are IQ4_NL, Q8_0, BF16 — and the GGUF tensor list is validated against the
   same set ([weights.cpp:331-332]).
4. So the *mount* has to stay available for the process lifetime: if the second
   shard disappears, `NgramTable::Open` fails with `cannot open bound n-gram table`
   and the load fails. Nothing needs to be "enabled"; there is no flag.

**Files a working Gufo load needs** (from `models.lock.json` + the probe rules):

| File | Needed? | Size | Notes |
| --- | --- | --- | --- |
| `UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf` | yes (pass this path to `--model`) | 24,719,106,144 B = 23.0 GiB | all transformer tensors + `blk.40.nextn.*` MTP head |
| `UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00002-of-00002.gguf` | yes, must stay reachable | 11,520,258,240 B = 10.73 GiB | the PLE table only (IQ4_NL), streamed from disk |
| `mmproj-BF16.gguf` | only for image input | 903 MB | auto-discovered next to the model, else `--mmproj` |
| `MTP/mtp-Qwen4-35B-A3B-Q8_0.gguf` | no | 2 GB | slower than the built-in head (75.9 vs 82.1 tok/s) |

Total for a fresh install: **≈ 34.6 GiB** (weights + table + BF16 mmproj),
**+1.9 GiB** if you also want the separate MTP file. A cache-tree friendly detail:
`…-00002-of-00002.gguf` is *byte-identical* across the IQ4_XS / Q4_K_XL / … quants
(both list lfs_sha256 `419b93856e79a6f2…`; verified from the HF `trees/*.json` and
the local blob of 11,520,258,240 bytes) — so on this box only the **24.7 GB shard 1
is missing**, and a `hf download` restricted to `UD-Q4_K_XL/*` plus
`mmproj-BF16.gguf` would reuse the table blob already in the cache.

**The cached `UD-IQ4_XS` set does not work.** Two independent, verified reasons:

- The probe refuses it. `ProbeQwen4Gguf` returns false if any
  `blk.N.{ffn_gate_exps,ffn_up_exps,ffn_down_exps}.weight` in the trunk is not in
  `{Q4_K, Q5_K, Q6_K, Q5_1, Q8_0}` ([src/models/qwen4_35b_a3b/probe.cpp:31-60]), and
  this file stores `ffn_gate_exps`/`ffn_up_exps` as **IQ4_XS** (80 tensors, 10.6 GiB,
  read from the tensor-info table of the cached file). Its `token_embd.weight` is
  Q5_K, and `token_embd` accepts only {Q8_0, IQ4_NL, Q6_K, BF16, F16, F32}
  ([weights.cpp:311-312]).
- Observed live: `gufo serve llm --model /hub/…UD-IQ4_XS-00001-of-00002.gguf …`
  → `Error loading model '…': No text provider found for model architecture`
  (`event=load_failed`, 2026-12-06 00:47:31 UTC).

By contrast the pinned `UD-Q4_K_XL` checkpoint passes every rule: I pulled its first
64 MB by HTTP range request (`curl -r 0-67108863` on the resolve URL) and read its
tensor table — expert tensors are `Q4_K` (48) / `Q5_K` (51) / `Q6_K` (24),
`token_embd.weight` is IQ4_NL, `output.weight` is Q6_K, `per_layer_token_embd.weight`
is IQ4_NL, 41 blocks with `nextn_predict_layers = 1`, `qwen4exp.embedding_length =
2048` — i.e. inside all of the accepted lists **[source-derived, load not run]**.

Quants at 128 GiB, for a future config choice: the repo carries BF16 (105 GiB),
`UD-Q8_K_XL` (58 GiB), `Q8_0` (55.9), `UD-Q6_K_XL` (48.6), `UD-Q5_K_XL` (40.2),
`UD-Q4_K_XL` (33.8), `UD-Q4_K_M` (32.8), `UD-IQ4_NL` (30.8), `UD-IQ4_XS` (29.8) —
from the same `trees/*.json`. **Warning from the accepted-types rule:** the
`UD-Q5_K_*` quants bundle the table as **Q5_1** (`engram/README.md` table), which
Gufo's `NgramTable::Open` does **not** accept (IQ4_NL / Q8_0 / BF16 only), so a
`UD-Q5_K_*` checkpoint would need its table swapped to the IQ4_NL or Q8_0 engram
file. The other IQ-family quants below Q4 put gate/up experts in IQ types that the
probe rejects — same class of failure as IQ4_XS.

## 5. What changes the Strix Halo deployment contract

Measured on this box (Strix Halo, 125 GiB LPDDR5X, `gufo diagnose` inside 0.40.0):
`GPU Architecture: AMD Radeon 8060S Graphics [gfx1151, 40 CUs]`, `[PASS] gpu:
Detected AMD Strix Halo GPU (gfx1151)`, `[PASS] toolchain`, `[WARN] gtt: GTT limit
115.0 GiB is well below RAM less 4 GiB (121.1 GiB); boot with
amdgpu.gttsize=123973 ttm.pages_limit=31737088`.

- **HIP / gfx1151**: no `HSA_OVERRIDE_GFX_VERSION` is needed in the container —
  0.40.0's image carries ROCm via Nix (`ROCM_PATH=…-clr-10.1`, `HIP_PLATFORM=amd`)
  and reports gfx1151 natively (`docker inspect …:0.40.0` env, `gufo diagnose`).
  The existing wrappers still export `HSA_OVERRIDE_GFX_VERSION=11.5.1`; harmless, but
  it is now belt-and-braces rather than required. **Caveat:** 0.35.0's image env is
  identical (`ROCM_PATH=…clr-10.1`), so no HIP-stack change rode in with the bump.
- **The stack needs far less resident memory than the "56B total" claim.** Resident
  working set = shard 1's 23.0 GiB + 128 MiB of table cache + KV/session state;
  the 10.73 GiB table is disk-streamed and never resident (item 3 of §4). Plan the
  GPU-reserve/GTT numbers against ~23 GiB per model plus cache, not ~35 GiB.
- **SSD, not RAM, is the constraint for the table.** 128 worker threads issue
  page-aligned `O_DIRECT` reads of 72-byte rows (IQ4_NL: 128 values / 32-block ×
  18 B, `NgramTable::Open`'s block math). Per decoded token the table supplies
  `ple_heads = (ngram_size−1) × heads_per_ngram = (3−1)×8 = 16` rows
  (`ple.ngram_size=3`, `ple.heads_per_ngram=8` in the GGUF) ≈ 1.1 KiB of payload,
  so the *payload* rate is only ~67 KB/s at 58 tok/s — but that is ~930 separate
  aligned reads per second (16 rows × 58 tok/s), and the 128 MiB cache covers 1.9M of
  160M rows. Keep the
  weights on a real NVMe/ext4 mount; the box's `~/.cache/huggingface` is on
  `ext2/ext3` (`stat -f`), which supports `O_DIRECT`, so the container is fine. If
  the weights ever move to tmpfs or NFS, the code falls back to buffered reads
  through a duplicated descriptor ([ngram.cpp:184-190]), which puts the table back
  in the page cache and changes the RAM picture.
- **GTT formula differs from ours.** Gufo wants `gtt = MemTotal_MiB − 4096` and
  `ttm.pages_limit = gtt * 256` (`docs/install.md` at v0.40.0, PR #1563
  "compute the GTT size from MemTotal"); this box boots with `amdgpu.gttsize=117760`
  → 115 GiB, and `gufo diagnose` asks for 123,973 / 31,737,088. The repo's
  "120 GiB GPU-reserve variant" is close but not Gufo's formula. Not a blocker at
  23 GiB of weights, but say so in the plan instead of implying the tuning is exact.
- **memlock**: still `--ulimit memlock=-1` (docs/install.md step 3 and
  `docker run --ulimit memlock=-1`; docs/install.md's container block). The host's
  own `ulimit -l` here is **16,392,956 KiB (≈15.6 GiB), not unlimited** — the
  container flag is what covers that, so the flag stays mandatory.
- **Container user / GPU access**: the image is `User=1000:1000`, `WorkingDir=/home/gufo`,
  **`Entrypoint=[]`, `Cmd=["/bin/bash"]`** (`docker inspect …:0.40.0`) — so the
  wrappers must keep naming `--entrypoint gufo`, exactly as the 0.35.0 comment says.
  For **Docker** the recipe that worked on this box is
  `--device /dev/kfd --device /dev/dri --group-add video --ulimit memlock=-1`
  (`gufo diagnose` inside that container reported gpu/kernel_driver supported);
  rootless podman instead needs `--userns=keep-id:uid=1000,gid=1000 …
  --group-add keep-groups` with `crun` (docs/install.md container block).
  `--device /dev/accel/accel0` is only for `--npu`; on this box `gufo diagnose` says
  `XDNA NPU accel0 found, but XRT cannot open it`, so NPU is not usable inside the
  container and must not be requested.
- **shm / network**: the current templates use `--shm-size 16g` and
  `--network host`. Gufo's own docs use `-p 8080:8080` and never mention `/dev/shm`;
  I found nothing in 0.40.0 that requires a 16 GiB shm. Keep it (harmless) unless the
  plan wants to align with upstream; flagging it because it was part of the old contract.
- **mmproj loading changes the shape of the entry**: images are opt-in via a sidecar
  that is 0.9 GiB and BF16-only; a text-only entry can simply not mount/point at it
  and still serves text.
- **No "Engram offloads to SSD" flag exists** because the behaviour is default and
  unconditional (§4). If someone asks for a knob, there isn't one in 0.40.0.

### `serve llm --help` for 0.40.0, full text

(kept so the flag table can be diffed against a future bump)

```text
Start the OpenAI/Anthropic-compatible text LLM HTTP server.

Usage: gufo serve llm [OPTIONS]

Options:
  -h, --help  Print help

Model:
  -m, --model <PATH>            Path to GGUF model file (required)
      --mmproj <PATH>           Qwen BF16 vision sidecar (auto-discovered beside model)
      --served-model-name <ID>  Model identifier exposed by the OpenAI API (repeatable; the first is primary)
  -c, --context <N>             Context tokens per session (default: 0 = model native context)
      --enable-yarn             Flash-Next: YaRN for --context above the native 262144; each session stays native until it holds more than 262144 tokens

Sampling Defaults:
  -n, --max-tokens <N>         Default new-token limit (default: -1 = until EOS or context full)
  -t, --temperature <T>        Randomness scale; 0 selects greedy (default: model/thinking preset)
      --top-k <K>            Highest-logit token limit; 0 disables (default: model preset)
      --top-p <P>            Cumulative probability cutoff (default: model/thinking preset)
      --min-p <P>            Keep tokens with probability at least P times the best token (default: model preset, otherwise 0.0 = disabled)
      --min-keep <N>         Minimum candidates retained by enabled sampling filters (default: model preset, otherwise 0)
  -s, --seed <N>               RNG seed for reproducible generation (default: -1 = random)
      --repeat-penalty <N>     Multiplicative penalty for recently used tokens (default: model preset, otherwise 1.0 = disabled)
      --repeat-last-n <N>      Trailing token window used by repetition penalties (default: model preset, otherwise 64; 0 = disabled)
      --frequency-penalty <N>  Penalty multiplied by each token's generated occurrence count (default: model preset, otherwise 0.0 = disabled)
      --presence-penalty <N>   Generated-token presence penalty (default: model/thinking preset)

Reasoning Defaults:
      --think <MODE>              Default reasoning mode: on, off, or auto (default: model)
      --reasoning-effort <LEVEL>  Default effort: auto, minimal, low, medium, high, xhigh, or max
      --preserve-thinking <MODE>  Replay prior reasoning: on, off, or auto
      --reasoning-budget <N>      Reasoning tokens before </think> is forced: -1 unlimited, 0 none (default: -1)

Speculative:
      --speculative <MODE>     HTTP draft backend: dspark, dflash2, mtp, or off
      --dflash-model <PATH>    Path to Qwen DFlash2 GGUF file
      --draft-policy <POLICY>  Deprecated and ignored: each model sets its draft length
      --dspark-model <PATH>    Path to DeepSeek V4 Flash DSpark support GGUF file
      --mtp-model <PATH>       Path to the Qwen MTP draft GGUF (Qwen3.8-Flash-Next: the mtp-...-shared-*.gguf sidecar)
  -d, --draft-tokens <N>       Deprecated and ignored: each model sets its draft length
      --min-draft-tokens <N>   Deprecated and ignored: each model sets its draft length

Scheduling:
      --prefill-chunk <N>              Deprecated and ignored: prompts beside decoders are split by layers
      --max-pending <N>                Maximum queued generation requests; 0 rejects when every session is busy (default: 16)
      --max-pending-per-client <N>     Maximum queued requests per client IP (default: --max-pending)
      --request-timeout-ms <MS>        Queue plus generation timeout; 0 disables it (default: 0)
      --stall-timeout-ms <MS>          Exit as device_lost when generation makes no progress for this long; at least 60000, 0 disables it (default: 0)
      --max-output-bytes <N>           Maximum generated bytes per request (default: 1048576)
      --max-buffered-output-bytes <N>  Maximum queued stream bytes per request (default: 65536)
      --max-buffered-output-total <N>  Maximum queued stream bytes across requests (default: 262144)

Cache:
      --cache-ram-bytes <N|off>       Retained RAM-cache byte budget (default: 0 = auto: half of free RAM, at most 32 GiB; explicit values may use free RAM minus 4 GiB). off keeps no RAM checkpoints and commits no cache memory; sessions still reuse their own live state, and --cache-disk still works (Qwen and Flash-Next then use up to 512 MiB of backing for disk captures)
      --cache-disk <DIR>              Opt-in restart-safe continuation cache directory (Flash-Next: owned by one process)
      --cache-disk-bytes <N>          Retained disk-cache byte budget (default: 8589934592)
      --cache-disk-staging-bytes <N>  Flash-Next: pinned disk transfer buffer allocated at startup within the RAM ceiling, not a checkpoint size limit (default: 0 = 8 MiB). Other models: RAM limit for queued snapshots and each disk read (default: 0 = auto, at most the disk budget and 1/8 available RAM)

Logging:
      --log-progress       Log live prefill and decode progress (needs --log-level=info or debug)
      --trace <PATH>       Append text request bodies, rendered prompts, generated text and replies to PATH as JSON Lines; the file holds client content
      --log-level <LEVEL>  Log verbosity: error, warn, info or debug (default: info)
  -v, --verbose            Shorthand for --log-level=debug

Server:
  -i, --host <IP>              Bind address
  -p, --port <N>               Port to listen on
  -j, --sessions <N>           Preallocated GPU request sessions
      --max-connections <N>    Maximum simultaneous HTTP connections
      --max-request-bytes <N>  Maximum HTTP request body bytes
```

## Flag table

| Flag | Exact spelling | What it does | Source of the spelling |
| --- | --- | --- | --- |
| model | `--model`, `-m` | GGUF path; pass the **first** shard, siblings are found by name. Accepts a registered model id too | `serve llm --help` (0.40.0, run in container); `src/cli/dispatch/src/serve/text.rs:200` |
| vision sidecar | `--mmproj` | BF16 CLIP projector for image input; auto-discovered as `mmproj-BF16.gguf` beside/above the model | help (run in container); `text.rs:208`; `src/families/qwen/vision/encoder.hip:597-608` |
| served id | `--served-model-name` | model id clients send; repeatable | help (run in container); `text.rs:216` |
| context | `--context`, `-c` | tokens per request/session; default 0 = **model native**, which is 1,048,576 for Qwen4 | help (run in container); `text.rs:224`; GGUF `qwen4exp.context_length = 1048576` |
| YaRN | `--enable-yarn` | Flash-Next only, for `--context` above the native 262144 | help (run in container); `text.rs:232` |
| sessions | `--sessions`, `-j` | preallocated GPU sessions; each reserves memory for a full context | help (run in container); `src/cli/dispatch/src/serve/mod.rs:211-216` |
| speculation | `--speculative` | `off\|mtp\|dflash2\|dspark`; this model advertises `mtp` | help (run in container); `text.rs:282`; `extension.json` `speculative: ["mtp"]` |
| MTP file | `--mtp-model` | path to the Q8_0 MTP GGUF; **omit** to use the weights' own `blk.40.nextn` head | help (run in container); `text.rs:308`; `probe.cpp:67-81`; `docs/models/qwen4-35b-a3b.md` |
| DFlash2 / DSpark | `--dflash-model`, `--dspark-model` | other models' drafters; not applicable to Qwen4 | help (run in container); `text.rs:290,300` |
| draft knobs | `--draft-tokens`, `--min-draft-tokens`, `--draft-policy` | **deprecated and ignored** — do not set | help (run in container); `text.rs:297,316,318` |
| RAM cache | `--cache-ram-bytes N\|off` | budget for retained RAM checkpoints; default auto = half free RAM, max 32 GiB — set it explicitly on a box that already runs other models | help (run in container); `text.rs:387` |
| disk cache | `--cache-disk <DIR>` | restart-safe continuation cache dir | help (run in container); `text.rs:398` |
| disk budget | `--cache-disk-bytes N` | retained disk-cache bytes, default 8589934592 (8 GiB) | help (run in container); `text.rs:407` |
| staging buffer | `--cache-disk-staging-bytes N` | pinned disk transfer buffer (Flash-Next) / RAM limit for queued snapshots and each disk read (other models), default 0 = auto ≤ disk budget and 1/8 available RAM | help (run in container); `text.rs:415`; default changed 1 MiB → 8 MiB between 0.35.0 and 0.40.0 (help diff) |
| GPU fraction | — | **does not exist**: `--gpu-memory-utilization` is rejected with `unexpected argument`, exit 2 | `docker run … serve llm --model /dev/null --gpu-memory-utilization 0.9`; `grep -rn "gpu.memory"` over the v0.40.0 tree |
| n-gram / PLE / engram | — | **no flag**: table is bound from the GGUF tensor and streamed from disk with a fixed 128 MiB cache | `weight_source.cpp:62-67`; `ngram.cpp:31,170-197` |
| MoE / 1M extras | — | none in 0.40.0 | full option list from `serve llm --help`, run in container |

## Open questions / risks

1. **No end-to-end load was run.** Gufo 0.40.0's registration, probe order and bind
   rules all say `UD-Q4_K_XL` is the supported file set, and I verified that
   quant's tensor types satisfy every rule, but I never loaded the model because the
   only cached quant (`UD-IQ4_XS`) is provably unsupported and downloading the
   pinned shard 1 was out of scope. **Any speed number for this stack in the plan is
   upstream's, not ours.** The first run of the new task is the real test.
2. **24.7 GiB download is unavoidable** for the recipe as Gufo pins it, unless the
   task reuses the already-cached `-00002-of-00002.gguf` blob (same bytes). A plan
   that just `hf download`s `UD-Q4_K_XL/*` will fetch both shards, i.e. ~11.5 GB of
   redundant bytes on a box that has them. Decide deliberately.
3. **`mmproj-F16.gguf` is very likely rejected.** Every projector weight must be
   BF16 ([encoder.hip:494-507]), and the cached `mmproj-F16.gguf` is F32(222)+F16(112)
   with `general.file_type = 1`. I could not confirm this by running the loader —
   that needs a loadable text model, which we do not have here. Assume "must
   download `mmproj-BF16.gguf`", not "the cached F16 sidecar probably works".
4. **1M context is a foot-gun, not a feature.** `--context 0` means native, and
   native is 1,048,576; `--sessions N` reserves state per session. Upstream's own
   example caps at 32,768. No measurement of what `--context` costs in this build
   for this model (the sizing helper `Model::SessionBytes` is source-visible but I
   did not run it). Pick a number explicitly, never pass 0.
5. **SSD read behaviour is unmeasured.** The ~930 aligned reads per decoded second
   that the table implies (§5) is my arithmetic from the source constants, not a
   measurement, and the 128 MiB cache size is not configurable. If a benchmark
   shows decode well below upstream's 58 tok/s, look here first.
6. **The `dflash2` code path inside the Qwen4 engine is a trap.** It is in the
   copied engine but the extension advertises only `mtp`, and the model page says
   "Qwen4 has no DFlash2 drafter yet". Do not carry the 27B task's
   `--speculative dflash2 --dflash-model …` habit into a Qwen4 entry.
7. **Video is not supported by this engine**, whatever the model release claims: the
   README lists the model as "Text and images", and `grep -rn video` over
   `src/models/qwen4_35b_a3b/` returns nothing. If the plan's `models.yml` entry
   declares `video` in `input`, a client will hand it video and it will fail.
8. **Excluded suites upstream itself lists**: PR #1614 records that ~15 devlab
   suites fail on this model (tool-call prompts answered in prose with thinking off,
   "reply with only X" probes, `sampling-defaults`, reasoning-budget, and the
   `cache` suite's `disk-spacing-disk` step). Tool-calling and cache-heavy agents
   are therefore *known* weak spots of the model under Gufo 0.40.0 — worth a line in
   the entry's metadata rather than a surprise.
9. **Bumping the pin from 0.35.0 to 0.40.0 is a minor, not a patch** (new model →
   new `tasks/` script and new config option per the repo's semver rule), and the
   `versions.yml` entry needs the new digest `sha256:5879bce86ea…afec` (the *manifest*
   digest, as the file's own comment demands).
10. **Disk is now the binding constraint, not RAM.** I pulled two runtime images
    (0.40.0 3.77 GB, 0.35.0 3.57 GB — layers overlap, so about 7.5 GB of new
    blocks) and ran two containers that failed within a second of each other;
    nothing was loaded into the GPU and no model served. Free space on `/` went
    51 GB → **43 GB**, and `UD-Q4_K_XL` shard 1 (24.7 GB) + `mmproj-BF16.gguf`
    (0.9 GB) would leave roughly 17 GB. Re-check `df /` before downloading, and
    delete neither image without saying so: 0.35.0 is the pin `versions.yml` still
    carries, so dropping it costs nothing but the next `docker pull` would.
