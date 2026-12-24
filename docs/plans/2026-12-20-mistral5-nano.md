# Mistral 5 Nano on kwisatz — design note

Date 2026-12-20 · task `tasks/setup-mistral5-nano.sh`

The model is `mistralai/NemoChonk-Nano-95B-A7B-Preview`, published as
**Mistral 5 Nano**: a 95B MoE with 7B active, native multimodal (Pixtral
vision tower), 8 MTP draft tokens, and a 1,048,576-token context. The name is
the interesting constraint — 95B of weights and one 128 GB unified-memory box.
Everything below follows from that.

## Two boxes, one task, two engines

| variant | box | engine | id | port | verified |
|---|---|---|---|---|---|
| `spark-e32` | DGX Spark (GB10, sm_121) | vLLM-omni via the pinned E32 recipe | `mistral5-nano` | 8951 | 71.5 tok/s C1, 1M needle PASS, 294/300 GSM8K |
| `strix-crucible` | Strix Halo (gfx1151) | `jaedync/crucible-strix-halo` v0.50.0 | `mistral5-nano` | 8790 | 78.2 tok/s C1, native vision, 1M ctx (YaRN above 262144) |

Both variants default to 262144 tokens; the 1M results in the table are measured
engine capabilities, not the configured default.

The table lives in `lib/mistral5-nano-variants.sh` for the same reason Gufo's does:
a second task that also knows what a variant is will eventually disagree with
the first one about something, and the disagreement shows up as a bad port or a
stale checkpoint rather than as a failing test.

## Decision: no llama.cpp path, anywhere

llama.cpp supports this model. PRs #35028 (base) and #35052 (built-in MTP head)
merged 2026-12-17/18, minimum tag `b13448`, and `ggml-org` publishes an
official MXFP4 GGUF with a separate MTP file and mmproj. Ollama added it the
same week (engine PR #20649, v0.40.25) and ships a `mistral-5-nano` library
model. Gufo still has no official support (issue #2132) beyond one community
extension.

None of that is installed, and it is not an oversight. Three things were
weighed:

1. **A second engine is a second set of failure modes.** llama.cpp means its
   own quant ladder (MXFP4/Q3_K_M/Q4_K_M/Q6_K/Q8_0 from two upstream repos),
   its own MTP flag spelling, and its own mmproj file to get right. The numbers
   in the variant table were measured with one engine, so a second engine's
   numbers would be estimates in a file that claims to be a record.
2. **One of the two routes is redundant on both boxes.** On Strix Halo,
   Crucible is measured faster at the same context and reads the native
   checkpoint, so GGUF buys nothing. On Spark, the E32 recipe already serves
   the full 1M where upstream vLLM's verified ceiling is 262,144.
3. **The alternative that would not be redundant is documented, not installed.**
   Upstream vLLM serves this checkpoint natively on GB10 since PR #75682
   (2026-12-19) with no fork and no patches. It is a strictly simpler install
   that caps at 262,144 context and wants a driver ≥ 620.73.04. That is a real
   option for anyone who does not need the 1M, and if a box shows up where it
   is the right call the way to add it is a third row in the table with
   `engine: "vllm-native"` — not a fork of this script.

The honest admission: this decision makes kwisatz's coverage narrower than the
model's published support matrix, and it trades that coverage for a single
verified number per box. If the maintainer position is "we should support
whatever runs", the cheapest counter-proposal is `--variant strix-llamacpp`
using the `ggml-org` MXFP4 GGUF and the `strix-halo-helper` gates this task
already calls, which would be about as much code as the E32 flow and no new
infrastructure.

## Decision: pinned checkout + upstream scripts, not kwisatz-owned serving

Both engines follow the repo's existing "TensorFold shape": clone something
pinned, let its own scripts install and serve, and put a kwisatz wrapper in
between so llama-swap owns the lifecycle. Three consequences are worth stating
because they are where the code got interesting:

**The E32 wrapper has to become the model.** Upstream's `start.sh` creates a
long-lived container idling on `sleep infinity`, starts vLLM inside it with
`docker exec -d`, polls `/v1/models` for ten minutes and then *exits*. A
`cmd: start.sh` hands llama-swap a process that returns after a successful
load, which is indistinguishable from a crash: llama-swap would unload a model
that is serving traffic. So `mistral5-nano-e32-serve.sh` starts it upstream's way and then
watches the vLLM process inside the container. Deliberately not a rebuilt
`docker run`: upstream owns the container's flags (host network, memlock, three
mounts, the pinned image), and duplicating them is how a container drifts away
from what `install.sh` produced.

**Crucible's install must not run `crucible setup`.** The installer's default
command fetches the engine *and* runs `./crucible setup`, which downloads a
model pack and asks a question — a download the task's gate cannot see and a
prompt on a path that is supposed to be unattended. `install.sh engine` is the
subcommand that exists for exactly this shape ("fetch the release engine of the
checked out tag"), so kwisatz pins the tag with git and runs only that. The
weights are then kwisatz's business: `hf download`, revision recorded, and
every sidecar family excluded, because the same repo carries roughly 1.6 TB of
GGUF re-uploads this engine never opens.

**The HIP runtime is installed, not installed-by-setup.** crucible needs a
ROCm 10.2+ HIP runtime. `install.sh engine` neither installs one nor refuses
to run without one (`hip_runtime_note` is informational and ROCm libraries are
excluded from its missing-package list), which is why a fresh Strix Halo box
with no ROCm gets an engine that loads and fails on the first request. The
upstream answer is `./crucible setup --private-runtime yes`, and that is the
same subcommand excluded above. So the task calls crucible's own two files as
a library — `tools/crucible_cli/rocm.py` to say what runtime is here, and
`runtime.py` to fetch the private one, which is pinned inside the checkout and
sha256-checked member by member against AMD's index. The folder is upstream's
own (`<checkout>/.crucible/rocm-runtime`, removed with the install by
`./crucible uninstall`) and the step runs after the converger's
`git clean -ffd`, so `--force` re-fetches it instead of deleting it. What the
serve wrapper passes as `LD_LIBRARY_PATH` is rendered into `.env` as
`MISTRAL5_NANO_STRIX_RUNTIME_LIB` rather than decided in the wrapper: a release binary
looks for the private runtime only in the tree it was compiled inside
(`version::root()` is a build-machine path there), so it has to be handed in,
and writing the line down is what lets `--check` say which runtime a stack
loads and lets a later `apt install` of ROCm 10.2 take over on the next re-run
instead of being shadowed.

**A serve script's exit code is part of the contract.** There is no `|| true`
anywhere in the templates. The wrapper that exits 0 after a failed start is how
llama-swap ends up advertising a model that is not there, so failure paths exit
nonzero and print which log to read.

## What is served, and what the catalog may promise

`checkEndpoint` is `/v1/models` on both variants, never `/health`. Both engines
open their socket before the weights are resident — Crucible logs "Crucible is
ready" and vLLM answers on the port — so a "port answers" check reports ready
during a load that takes minutes and would be counted against the health check.

Both variants expose the same public id, `mistral5-nano`, with no aliases.
The E32 wrapper passes `--served-model-name mistral5-nano` after the recipe's
arguments; the Strix wrapper passes `--model-id mistral5-nano`. This keeps the
catalog name, the engine's advertised id, and the API response id aligned.

The catalog advertises what the engine's own modality column claims.
`reasoning_effort: none` is rejected with HTTP 400 by vLLM's mistral reasoning
parser (only `low|high|max`), so the entry says `reasoning: true` and the
plan note records the constraint where someone would go looking for it.

`ttl: 0` everywhere. A box that can hold exactly one model resident does not
benefit from a background eviction: the eviction is a multi-minute pause for
whoever asks next.

## Coexistence

Ports 8951 and 8790. Gufo holds 8901–8903, the TensorFold line 8888/8889,
llama-swap 9292. Nothing in this repo binds either. Both variants want the
whole 128 GiB and target different hardware. The task accepts exactly one
variant per invocation; `--variant all` is rejected because this machine is
either a DGX Spark or a Strix Halo, not both.

## Known gaps

- `spark-e32` still gates its whole install with the variant's `min_free_gb`,
  because its missing pieces (recipe checkout, venv, fork, image) have no
  measured sizes of their own. `strix-crucible` gates per piece instead: the
  weights on the checkpoint dir, 1 GB on the checkout for the engine and the
  private runtime. The asymmetry is a measurement gap, not a design choice.
- The E32 recipe is pinned to the branch head's commit, and the recipe pins its
  image, fork and wheel internally. That is the whole reason the image and
  commit entries exist separately in `versions.yml` too: a bump that only moves
  the clone digest changes the engine, and a reader should be able to see that
  in one diff.
- `install.sh engine` verifies SHA256 against the release `SHA256SUMS`. If that
  ever changes shape, the failure is loud at install time and the fix is in
  `crucible_checkout_pinned`, one function.
- `crucible serve` takes the checkpoint by path, so a relocated
  `MISTRAL5_NANO_STRIX_MODEL_PATH` is a re-run rather than a migration.
- Both libraries define `require_free_space` with **different argument orders**
  (`(path, GB, what)` on the Strix side, `(GB, path, what)` on the TensorFold
  side) and both guard on `declare -F`, so the library sourced first owns the
  name. This task sources the Strix library first and calls sites in that order.
  The trap is real and one reordering away, which is why it is commented in the
  source and here.
- The E32 flow reuses `lib/tensorfold-helper.sh`. The helpers are about a
  pinned recipe checkout driven by llama-swap on a DGX Spark, which is what
  this variant is; only the file is named after TensorFold. If that bothers a
  future reader the fix is a rename, not a third copy.
- Nothing here is benchmarked by kwisatz. The numbers in the table are upstream
  self-reports and the recipe README's, measured at the pinned tags.
