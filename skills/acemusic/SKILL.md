---
name: acemusic
description: Generates full songs (48 kHz stereo, up to 10 minutes) on the local machine with ACE Music V1 Flash, from a text description and optional lyrics, through the `acemusic` command line. Also covers an existing song (keeps its melody and chords, changes style and voice), regenerates a song from a point, separates a song into stems (vocals, drums, bass and others), changes the singer's voice or clones a voice from a recording, draws cover art for a song, makes a music video (MP4) of a song, and manages the local song library (upload, list, show, export, edit). Use when the user asks to make, compose, generate or cover a song or instrumental, to make a music video, to change or clone the voice in a song, or to manage ACE Music songs. Not for editing existing audio files (mixing, trimming, effects), speech or text to speech.
metadata:
  version: "0.4.1"
  repository: https://github.com/ACE-Music/ACE-Music-V1-Flash
---

# ACE Music: make songs with the `acemusic` command

`acemusic` is a client of a local service that keeps the music models loaded, as `ollama` is. `service start` explicitly starts in the background and waits for ready models. `run` and `resume` can start the local service automatically; `ps`, `pause`, `stop` and `service stop` never start it. Built-in examples work offline. The first start loads the models (tens of seconds to minutes). Results go to standard output, progress to standard error, and `--json` prints one JSON result. Operational failures exit with 1 and print `Error: …` on standard error; argument errors exit with 2.

A song or a video takes from under a minute to several minutes: give the command a long timeout or run it in the background, and wait for its result. It talks to 127.0.0.1 and may start the service, so in a sandbox that blocks either, ask to run it outside. No screen or mouse control is needed.

## Before the first song

Python 3.12+. Apple silicon Mac (MLX), Linux with an NVIDIA or AMD GPU, Windows with an NVIDIA GPU (PyTorch and vLLM) or with an AMD GPU (the captured-graph runtime with ROCm PyTorch), the C++ backend, or the portable Transformers baseline (`--lm-backend transformers`) on any device Transformers supports. About 13 GB of model files. Covers also need SheetSage2, installed separately.

1. Check the command: `acemusic --version`. If it is missing, install the native CLI or desktop distribution; installing the Python package alone does not install the command. Developers can build it with `cargo build --release --locked`. See the repository README and [service setup](references/service.md).
2. Check the service and models: `acemusic ps --json`. `"readiness": "ready"` means songs can start; `"running": false` means the next generation will start the local service. If loading fails, read `~/.config/acemusic/service.log`.
3. Model and audio directories follow command-line options (`service start --models DIR --out DIR`, or foreground `serve`), saved settings, then defaults. A source checkout defaults to `models/` and `outputs/`; a package installation uses `~/.local/share/acemusic/`. Without weights the service cannot generate: `acemusic download` fetches the ones this computer loads (`--dry-run` shows what and how much). The one-line installer in the repository README runs `setup` and `download` itself.

For model selection, precision, ports, startup failures or memory use, read [Service guide](references/service.md). `serve` accepts individual `--target`, `--drafter`, `--dit` and `--decoder` paths; `run` uses the already running service's models. Check an existing service before starting another: separate services load separate model copies. Installing this skill supplies instructions, not the CLI or weights.

The installed `acemusic` executable and its `serve` command are Rust. Python remains responsible for models, hyperparameters and audio computation. The service stores records in JSON/JSONL files; it requires no database. Read [service setup](references/service.md) for model selection, interpreter discovery and recovery. Installing this skill supplies instructions; install the program separately, then run `acemusic setup` and `acemusic download`. Building the native program requires Rust; users of prebuilt clients do not need it. `acemusic setup` uses an existing compatible uv or installs a private copy, then prepares the shared Python environment without loading models. The desktop uses the same setup code. First setup needs network access. With an NVIDIA GPU it installs the CUDA environment, and on Linux with an AMD GPU the ROCm build of vLLM. On Windows with an AMD GPU it stops and names `ACEMUSIC_PYTHON`: that machine needs a ROCm environment made by hand (*AMD GPU on Windows* in the repository's `docs/INSTALL.md`).

## Make a song

```sh
acemusic run "warm indie folk, fingerpicked acoustic guitar, soft female vocal, 96 BPM" \
  --lyrics-file lyrics.txt --duration 180 -o folk.flac --json
```

- The description is style, instruments, mood, voice and tempo. Lyrics use section tags such as `[Verse]`, `[Chorus]`, `[Bridge]`; leave them out for an instrumental.
- `--duration` sets the target in seconds. Values over 600 use 600. Without it the model chooses. The model may end a song a little earlier than asked.
- `-o` sets the file and its format (`.flac`, `.mp3`, `.wav`, `.m4a` for AAC, `.opus`, `.ogg` for Vorbis). Without `-o`, a redirected standard output receives the audio itself (`acemusic run "…" > song.flac`); on a terminal the file is named after the song.
- Short of ideas, or the user wants a demo: `acemusic examples` lists 200 example prompts (`--language ja`, `--style jazz`), and `acemusic run --example 042 -o demo.flac` uses one; a description or lyrics given as well replace the example's.
- Prompts the user keeps: `acemusic prompt save "description" --lyrics-file words.txt --name "…"` saves one (the page's prompt library shows it too), `acemusic examples --mine` lists them, `acemusic run --example m1a2b3c` uses one, `acemusic prompt rm m1a2b3c` deletes it.
- `--seed N` sets the sampling seed. Reproduction also depends on model weights, backend, precision and concurrency; a concurrent group does not reproduce each song's standalone token sequence. `--abc` writes a musical score (ABC notation) before the music.
- When a song has a score, saving audio also saves a same-named `.abc` file. Use `--score-format midi` or `--score-format musicxml` for another format, or `--score-output FILE` for a separate path. These options select export format; keep `--abc` when requesting score generation. MIDI/MusicXML need optional converters; see [Score exports](references/workflows.md#score-exports).
- The `--json` result has `id`, `title`, `seconds`, `file`, `format`, `plan` (the tempo, key, metre and duration the model planned) and `seed`. Keep the `id` for follow-up commands; an id prefix of 8 characters or the song's exact title also works.
- To change the plan before the music: `acemusic plan "description" --lyrics-file words.txt --seed N -o song.plan.yaml` writes it (and leaves a library entry with no audio), the user edits it, and `acemusic run "description" --lyrics-file words.txt --seed N --plan song.plan.yaml` follows it. `--plan-caption "…"` replaces only the plan's description; add `--plan-caption-prompt` to have the score and music stages read it in place of the original description too.
- When a score file is saved, the result also has `score_file` and `score_format`. Give the user both paths. No score fields are added when the song has no score.

Generation time depends on the device, precision, score and rendering mode. Use the measured configurations in the repository's backend guide when estimating a wait.

## Make a song online

Without a suitable GPU, or for ACE Music V1 and V1.1 Preview, the service can use the ACE Music API. **Every song costs the user money**, so ask before switching to it and before making several songs, and never repeat an order to try again: `acemusic resume ID` fetches a song that was already ordered. A stopped song is still billed.

```sh
acemusic service stop
acemusic service start --model acemusic-api --api-model acemusic1.1-preview
```

The user enters the key in **Settings** › **Providers** or sets `ACE_API_KEY`; never ask for it in the conversation. Then use `acemusic run` as above, with these limits: length 30 to 360 seconds; tempo, key and meter go in the description; `--score` and `--cover` only with `acemusic1.1-preview`; no plan, retake, LoRA or seed.

## Cover a song

A cover keeps the melody and chords of a song and makes everything else new. It needs SheetSage2, which turns audio into a score. Check it with `acemusic sheetsage2`; when it is not installed the command prints the install steps. The user must request access to two Hugging Face models and accept their non-commercial licence, so leave that step to them.

```sh
acemusic run "jazz trio, upright bass, brushed drums, smoky male vocal" --cover original.mp3 -o jazz.flac --json
```

`--cover` takes an audio file (it is uploaded to the library first) or a library song. The cover is as long as the original and takes the original's lyrics when no lyrics are given. To follow a score you already have, use `--score song.abc` instead.

## Separate a song into stems

`acemusic separate ID -o stems/ --json` splits a library song (generated or uploaded) into stems with an audio.cpp separation model and keeps them with the song. Install a model first with the repository's `src/tools/audiocpp/install.py --backend metal --models MODELS --add htdemucs` (or `htdemucs-6s`, `bs-roformer-sw`, `bs-roformer`, `mel-roformer`, `dbs`, `deformer`, `deformer-s`); `acemusic separate ID --list` shows the installed ones with their licences. With one model installed, `--model` is not needed. A song separated before returns its stems at once; `--again` or another `--model` separates it again. `--cancel` stops a running separation and keeps the earlier stems.

The JSON has `stems` (`name`, `file` or `url`, `peak`, `rms`), `scale`, `sections` (`start` in seconds and a `label`; sections with the same letter sound alike), `seconds` and `model`. Stems are stored at `scale` so that none clips: multiplied by `1 / scale` they add up to the song. The web page's Studio plays, mutes and exports them.

The other Studio tasks are HTTP only (see [HTTP API](references/http-api.md#stems)): transcribing a track to MIDI (`POST …/stems/{name}/notes`, models `rosvot`, `muscriptor`, `dettato`), giving the vocal another voice (`…/convert`, `soulx-svc` or `seed-vc`), transcribing its lyrics (`…/lyrics`, `qwen3-asr` or `qwen3-asr-small`) and singing new words on its melody (`…/sing`, `soulx-svs` with `rosvot`). Install them with `install.py --backend metal --models MODELS --add NAME`. Each runs as a task of the song: poll `GET …/stems` until `job.status` is not `running`. `POST …/stems/save` makes a new library song from chosen tracks. Every model's license is in `tools` and applies to its output.

## Change or clone a voice

Gives the vocal of a library song the voice of a reference recording and keeps the melody, words and accompaniment. There is no command yet; use the service, which `acemusic service start` starts. Before cloning a voice, make sure the user has the right to use it. The models are installed once with the repository's `src/tools/audiocpp/install.py --backend metal --models MODELS --add htdemucs --add soulx-svc` (`--backend cuda` with an NVIDIA GPU; it builds the engine the first time); `tools.svc` in the last reply lists the installed ones with their licenses.

```sh
api=http://127.0.0.1:23765
acemusic separate ID --json
curl -fsS --data-binary @voice.wav $api/api/sessions/ID/stems/references
curl -fsS -H 'Content-Type: application/json' -d '{"model": "soulx-svc", "reference": {"upload": "ref-…"}, "pitch_shift": 0}' $api/api/sessions/ID/stems/vocals/convert
curl -fsS $api/api/sessions/ID/stems
```

`references` returns the `ref-…` for the next call; for the voice of another separated song pass `{"song": "ID2", "track": "vocals"}` instead. Repeat the last call until `job.status` is not `running`. `job.output` names the new track, here `vocals-soulx-singer`. Then save it with the other tracks, without `vocals`, as a new library song:

```sh
curl -fsS -H 'Content-Type: application/json' -d '{"tracks": [{"name": "vocals-soulx-singer", "volume": 1}, {"name": "drums", "volume": 1}, {"name": "bass", "volume": 1}, {"name": "other", "volume": 1}]}' $api/api/sessions/ID/stems/save
```

To sing new words on the same melody, post `{"model": "soulx-svs", "reference": …, "lyrics": "…"}` to `…/stems/vocals/sing` (install `soulx-svs` and `rosvot`). It sings Mandarin and vocables such as oh or la; an uploaded reference also needs `reference.lyrics`, the words it sings. The new track is `vocals-sung`. The routes are in [HTTP API](references/http-api.md#stems).

## Draw artwork for a song

`acemusic picture ID -o covers/ --use --json` draws four pictures with an image model on this computer, saves them and makes the first one the song's cover. `acemusic picture --list` shows some sixty image models, their licenses and the styles; `acemusic picture --install flux2-klein` downloads one (5.3 GB), so ask the user first. Style and scene are chosen from the song; to decide yourself, look at the lyrics and pass `--style` and `--scene "what to draw, in English"`. Describe one clear subject and leave out words to be written on the picture, which come out misspelled. `--shape wide` or `tall` is for music videos. Pictures wait while a song is made.

## Make a music video

```sh
acemusic video ID --themes aurora,rhythm --ratio 9:16 --length 30 -o video.mp4 --json
```

The picture is drawn from the song's own sound; it needs no model. `acemusic video --list` prints the themes. They appear in the order given and change where the song's sections do; choose two to five that suit the song. Without `--themes`, the cuts the user made on the page are used, or themes are chosen. `still`, `gallery` and `blocks` show the song's own pictures: draw some first with `acemusic picture ID --shape wide` (`tall` for 9:16).

For a film of generated scenes instead, a video model makes clips of five seconds: `acemusic picture ID --video --count 4 --scene "what to see and what moves, in English"`, then `acemusic video ID --clips`. `--from NAME` sets a picture of the song in motion. It needs a video model: `acemusic picture --install fastwan-5b` downloads 10.5 GB, so ask the user first. A model that `--list` shows as online needs the user's API key, entered in Settings › Providers, and charges their account for every clip: use one only when they agreed to that, and never ask them to paste a key into the chat. `--seconds N` sets the length of its clips. A clip takes about half a minute on a data-center GPU and many minutes on a small one.

- `--ratio` is `16:9`, `9:16` or `1:1`; `--length` 15, 30 or 60 takes the best part of the song, 0 the whole song; `--quality` is 720, 1080 or 2160 lines; `--fps` 30 or 60.
- Chrome, Edge, Chromium or Brave draws it without a window. When none is installed, the usual browser opens and has to stay open until the video is done.
- The JSON has `file` and `bytes`. The film also stays with the song in the library. To cut it by hand, the user opens the song's music video on the page.

Spin (new songs one after another) runs in the web page; there is no command for it.

## Change or reuse songs

| Task | Command |
| --- | --- |
| List the library | `acemusic list --json` (`--limit 0` for all) |
| Details, plan, lyrics, score | `acemusic show ID --json`, or `--lyrics`, `--score`, `--caption` |
| A song's score (transcribed when it has none) | `acemusic score ID -o song.abc` |
| Export MIDI or MusicXML | `acemusic score ID -o song.mid`, or `-o song.musicxml` |
| Keep the first 30 s, write the rest again | `acemusic retake ID --at 30 -o new.flac` |
| Write 28 to 33 s again, with changed words | `acemusic replace ID --from 28 --to 33 --lyrics-file words.txt -o new.flac` |
| Insert 8 s of music, or cut a part out | `acemusic replace ID --from 46 --to 46 --length 8`, `acemusic replace ID --from 30 --to 46 --length 0` |
| Save audio again, another format | `acemusic export ID -o song.mp3` |
| Add an audio file to the library | `acemusic upload song.mp3 --json` (title and lyrics come from its tags) |
| Write an uploaded song's description or lyrics | `acemusic edit ID --description "…" --lyrics-file words.txt` |
| Pause, continue, stop the current song | `acemusic pause`, `acemusic resume ID -o song.flac`, `acemusic stop` |
| What the service is doing | `acemusic ps --json` |
| Whether a newer release is published | `acemusic update --json` |
| Benchmark four songs on the selected backend | `acemusic profile --json -o report.json` |
| Compare precision, streaming and AR concurrency on the selected backend | `acemusic profile --full --json` |
| Retrieve or compare benchmark reports | `acemusic profile --list` or `acemusic profile --show latest --compare ID --json` |
| Read the measured M5 Max reference or export a full report | `acemusic profile --show reference` or `acemusic profile --show latest -o report.md` |
| Shut down the service and release its models | `acemusic service stop --json` |

Songs are generated one at a time unless they ask for `--concurrency N` (2–4): queued new songs with the same concurrency and sampling settings can then be generated together (on Apple silicon and with the vLLM language model on Linux GPUs). This option permits grouping with other requests; it does not create N songs. A `run` waits its turn otherwise. Give a song ID to pause or stop a specific concurrent song. Songs stay in the library, also shown by the web page at the service's address (default http://127.0.0.1:23765).

`stop` stops a song; it leaves the service and models loaded. Use `service stop` when the user wants to close the service or release model memory; it targets the service selected by `ACEMUSIC_HOST`. It requests graceful cleanup and waits for the service to stop answering. While `run` occupies a terminal, use `pause ID` / `stop ID` from another terminal or an agent/script. The web buttons use the same per-song HTTP endpoints. Ctrl-C during `run` exits the client with 130 and stops its song. Read [Service guide](references/service.md) for service shutdown and timeouts.

For scripted output, use an explicit audio path with `--json`; do not mix binary audio and JSON on stdout. Read [Workflows](references/workflows.md) for result handling, partial exports, resume and retake.

## When something fails

- `Error: could not reach the ACE Music service`: `ACEMUSIC_HOST` points at another machine that is not running `acemusic serve`.
- `The service could not load its models`: read `~/.config/acemusic/service.log`; usually a missing `models/` folder or not enough memory.
- `A cover needs SheetSage2`: follow the printed steps; the user installs it.
- A song paused by someone else ends `run` with exit code 1 and a `resume` hint. A stopped song ends it with an `export` hint for the partial audio.

## More

- Model selection, service lifecycle, settings and troubleshooting: [references/service.md](references/service.md)
- Generation, covers, control and script output contracts: [references/workflows.md](references/workflows.md)
- Every command and option: [references/cli.md](references/cli.md)
- The HTTP API the command uses, for programs that talk to the service directly: [references/http-api.md](references/http-api.md)
