# Collect Pi Pocket sessions into AgentsView

Status: plan only, nothing implemented.
Owner need: one full session log of every agent, including sessions run through the
Pi Pocket web UI.

## 1. Goal and definition of done

A background collector turns each Pi Pocket conversation into one pi-format JSONL
session, discovered by AgentsView with no manual step. Done means:

1. A session started in the web UI appears in AgentsView within one collector interval.
2. Project, timestamps, message order, tool calls, and token usage are correct.
3. Re-running the collector changes nothing (no duplicates, no rewrites of closed sessions).
4. Pi Pocket and the terminal `pi` keep working exactly as before.
5. The collector is a read-only neighbour: it never takes a write lock on `pocket.sqlite`.

## 2. Verified facts

Read this before re-doing the research. Each line was checked on this machine.

| Fact | Evidence |
| --- | --- |
| Pi Pocket stores its transcript in SQLite, not JSONL. | `~/.pi-pocket/pocket.sqlite`, table `entries`, one row per commit; `record` holds `{"model":[...],"kind":"pi.user","id":N,"conversationId":N}`. |
| Message kinds present: `pi.user`, `pi.assistant`, `pi.tool-result`, `pi.system`. | `select distinct json_extract(record,'$.kind') from entries` |
| Assistant messages already carry `provider`, `model`, `usage`, `stopReason`, `durationMs`. | row dump of a `pi.assistant` record |
| The server never reads or writes `~/.pi/agent/sessions`. It only *reads* that folder, so a terminal session can be continued in the web UI. | `src/server/pi-sessions.ts:1-7`, `docs/index.md:14` |
| AgentsView has no Pi Pocket reader. | `strings` of the binary: no `pocket.sqlite`; 74 known `session_providers`, none is Pi Pocket |
| Pi session folder name is `--<cwd minus leading /> with / \ : replaced by ->--`. | `session-manager.js:294` |
| Pi session file name is `<timestamp with : and . replaced by ->_<uuid>.jsonl`. | `session-manager.js:713` |
| Pi JSONL schema (`CURRENT_SESSION_VERSION = 3`): `session` header, then `message`, `model_change`, `thinking_level_change`, `usage`, `compaction`, ... entries with `id`/`parentId`/`timestamp`. | `pi-coding-agent/dist/core/session-manager.d.ts` |
| Pi discovery can be retargeted. | `agents.pi.dirs` in `~/.agentsview/config.toml`, env `PI_DIR` (wins) then `PI_CODING_AGENT_SESSION_DIR`. **A configured `agents.pi.dirs` replaces the home-derived default**, so the real `~/.pi/agent/sessions` must be listed too. |
| `agentsview serve status` says the real port here is 7777, not 8081. | `agentsview serve status` → pid 5536, v0.46.1 |
| Session metadata (`cwd`, `title`, `createdAt`) is in the `pocket.sessions` document, stored as replayable deltas, not as a table. | `document_revisions` for doc 12: `{"items":{"3":{"cwd":"...","createdAt":...}}}` then `[["s",["items","3","title"],"..."]]` |
| `agent_dirs` and `session_providers` appear in `GET /api/v1/settings`, but `PUT /api/v1/settings` accepts only `agent_homes`, `auth_token`, `chart_palette`, `disabled_agents`, `require_auth`, `terminal`, `tool_result_images`, `zoom_level`. | `agentsview openapi` → `SettingsUpdateRequest` |

The delta format is simple enough to replay: an operation `["s", <path>, <value>]` sets, a
plain JSON object is a full snapshot. Do not build this parser before step 2 of section 4.

## 3. Chosen shape

Poll `pocket.sqlite` from a systemd **user** timer. Write pi-format JSONL into a directory
of our own. Point Pi discovery at both directories.

Why this shape: it touches neither codebase, survives an upgrade of Pi Pocket or
AgentsView, and one interval of lag is fine because nothing here is time critical.

An in-process Pi Pocket extension was rejected: the documented `host` surface starts
sessions and lists them, but exposes no read of a conversation's messages, so it would
depend on undocumented internals.

Layout:

```
~/.agentsview/pi-pocket-sessions/
  --home-verfeinerer-dev-kwisatz--/
    2026-11-09T13-13-06-352Z_7c9f...a1.jsonl     # one file per Pi Pocket conversation
~/.pi-pocket-collector/state.json                # per conversation: last exported commit_seq
```

`~/.pi-pocket-collector/` also holds its log. The mirror dir is the collector's output;
nothing else writes there.

One file per conversation, append-only. A conversation that is forked or continued gets
its own file, keyed by the Pi Pocket conversation id.

## 4. Build order

Each step is independently useful and testable. Stop and report after any step.

**Step 1 — reader spike (no output yet).**
Open the database read-only (`file:...?mode=ro&immutable=0` or `PRAGMA query_only=ON`) and
print, per conversation: id, `cwd`, `title`, entry count, highest `commit_seq`. Decide then
whether replaying the `pocket.sessions` deltas is needed, or whether a cheaper source of
`cwd` turns up. Time-box 30 min; if the deltas fight back, the fallback is to read `cwd`
from the first tool call's working directory, or ask for it in the collector config.

**Step 2 — converter.**
Write `<conv>.jsonl` as Pi expects:

```
{"type":"session","version":3,"id":"<stable uuid>","timestamp":"<iso8601>","cwd":"<cwd>"}
{"type":"message","id":"<entry id>","parentId":"<prev>","timestamp":"<iso8601>","message":<the model message>}
```

`pi.user`, `pi.assistant`, `pi.tool-result` map straight onto `message` entries: the stored
payload is already a pi-ai message, so copy it through. `pi.system` is the system prompt:
leave it out. `id` must be stable across runs — derive from `commit_seq`, never a new
random id per run. Order strictly by `commit_seq`.

**Step 3 — idempotent collector.**
State file keeps the highest exported `commit_seq` per conversation. Per run: read new
entries only, append, flush with `fsync`, then commit state. A crash mid-append is safe
because the file only ever grows and state is written after the data. Atomic write of the
header only for the first block. Never truncate. If an entry disappears from the database
(pruned), log and continue.

**Step 4 — service.**
`~/.config/systemd/user/pi-pocket-collector.service` + `.timer`, `OnBootSec=2min`,
`OnUnitActiveSec=2min`. Runs as the normal user, no `sudo`. `systemctl --user enable
--now pi-pocket-collector.timer`. Check `journalctl --user -u pi-pocket-collector -n 50`.

**Step 5 — discovery.**
Add to `~/.agentsview/config.toml`:

```toml
[agents]
  [agents.pi]
    dirs = ["/home/verfeinerer/.pi/agent/sessions", "/home/verfeinerer/.agentsview/pi-pocket-sessions"]
```

Order does not matter; both must be present or the terminal sessions vanish from the
archive. Restart the daemon and sync.

**Step 6 — verification, see section 6.**

**Step 7 — the agent label, see section 5.** Only after the collector is trusted.

## 5. The `pi-pocket` label

The agent name comes from which source parser found the file, so an honest answer is: a
real `pi-pocket` label is not reachable from config alone. Three ways to get there:

**5a. One label now, `Pi`.** Register the mirror under provider `pi` (section 3, step 5).
Zero risk, one line of config, works today. Web and terminal sessions share a label and
can only be told apart by opening them.

**5b. A distinct label today, wrong name.** Mirror into the directory of a *known but
unused* pi-family source and set its `dirs`. `omo` (`~/.omo/agent/sessions`, "Pi-family
JSONL per session") and `omp` (OhMyPi, `~/.omp/agent/sessions`) both take the same file
format. The sessions then carry their own label in `/api/v1/agents`, but that label is
`OhMyPi`, not `pi-pocket`. Before using this, confirm the id is idle here:
`curl -s -H "Authorization: Bearer <token>" http://127.0.0.1:7777/api/v1/agents`.

**5c. The correct fix, upstream.** Give AgentsView a `pi-pocket` source id. Two shapes, in
order of what I would want:

1. A `pi-pocket` source id that reads `pocket.sqlite` directly, no mirror. Best outcome,
   and it helps every Pi Pocket install, but it means a PR to a codebase not owned here.
2. A `pi-pocket` source id that parses a mirrored directory, i.e. 5b with a name we choose.
   Smaller PR, still upstream.

Start with 5a so nothing is blocked, open the upstream issue with the table in section 2
as evidence, and move to 5c when it exists. If a distinct label is needed before that,
5b is the only honest stop-gap. Say which of these you want and do not mix them.

## 6. Verification

```bash
# 1. Collector ran and produced a file
ls -l ~/.agentsview/pi-pocket-sessions/*-home-verfeinerer-dev-kwisatz--/

# 2. A real pi run agrees with the schema
head -2 <newest terminal session>.jsonl   # compare header shape

# 3. AgentsView accepted it
agentsview session list --project kwisatz --json | jq '.[] | {id, agent, updated_at}'
curl -s -H "Authorization: Bearer $TOK" "http://127.0.0.1:7777/api/v1/agents" | jq .

# 4. Nothing lost
agentsview session messages <pi-pocket session id> --json | jq length
```

Acceptance: the newest web conversation shows up, its message count matches the entry
count in `pocket.sqlite`, tokens look plausible, and running the collector twice does not
double the count.

## 7. Edge cases to handle

- **WAL.** Readers do not block the writer in WAL mode, but open the connection read-only
  and with a short busy timeout. Never `VACUUM`, never a write lock.
- **A conversation that is still running.** Append only committed entries. Never assume a
  conversation is closed.
- **Compaction and context edits.** Both exist in Pi's format. Copying only `message`
  entries loses the compaction marker, which AgentsView uses for its `is_compact_boundary`
  signal. Decide: lose the marker, or map `compaction` too. Recommend mapping, cheap.
- **Subagents and linked sessions.** Pi Pocket starts sessions of its own. Without a
  parent link they land as unrelated sessions; that is acceptable, but note it.
- **PiP conversations.** They are excluded from every normal session list. Skip them by
  default and say so in `--help`.
- **Archived conversations.** Keep exporting; do not treat archive as delete.
- **Forks.** A fork is a new conversation id. Export each fork once, do not merge.
- **Secrets.** Tool results in this archive contain credentials from bash runs. The mirror
  copies them into a second directory. Set the mirror to mode 700, and do not send the
  mirror to any shared source without a redaction pass. `agentsview secrets scan` covers
  this after import.
- **Disk growth.** The mirror duplicates text that is already in the database. Cap by
  nothing for now; the archive is already the bigger store.

## 8. Open questions

1. Is `pocket.sessions` replay reliable across Pi Pocket versions, or do we pin a version
   and fail loudly? This decides how the reader fails when the format moves.
2. Which label: 5a, 5b, or do we open the upstream issue first?
3. Do we want machine attribution to be this host only, or tag mirrored sessions with a
   machine name, since AgentsView already reports per-machine counts?
