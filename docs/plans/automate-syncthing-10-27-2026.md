# Feature Plan: Vault Sync (`tasks/setup-vault-sync.sh`) — Syncthing hub + git ledger for Obsidian vaults

**Ticket:** `automate-syncthing-10-27-2026`
**Date:** 2026-10-27
**Audience:** an agent (or engineer) picking this up from scratch, in this repo.
**Goal:** Move Obsidian vault replication off `git` (which was never a transport) onto
Syncthing with **evobox as the only hub**, keep `git` as a **write-once history ledger**
that lives on the hub only, and make "write on my phone → visible at home in seconds"
true. Support multiple independent vaults ("islands") without letting any of them leak
into each other.

Read `AGENTS.md` at the repo root first — it defines binding conventions (idempotency,
converge-by-default re-runs, `templates/` + `envsubst` rendering, secrets in `/srv/<svc>/.env`
mode 600 reused on re-runs, `wait_for_healthy` after every `docker compose up -d`, lint).
Load and follow the `karpathy-guidelines` skill (surgical changes, no speculative features,
no new abstraction that this feature doesn't need).

> **Scope warning:** this plan touches the user's *notes*. Every phase below is gated by an
> explicit verification step. Do not collapse phases. Do not run Phase 4 (cutover) on a
> hunch.

---

## 0. Decisions already made — do not re-litigate

| # | Decision | Rationale (settled with the user) |
|---|---|---|
| D1 | Transport = **Syncthing**. Git is demoted to versioning/audit. | Git's own usage data proved the mismatch: 5 commits unpushed, 2 commits in 10 days, no hooks, no cron. Git has no write-triggered propagation and no conflict story a phone can resolve. |
| D2 | Topology = **hub-and-spoke, evobox only**. Phone talks to evobox; laptop talks to evobox. **Never** phone ↔ laptop. | Avoids half the conflict class, survives the phone being offline, and matches the network (see D3) without joining the laptop to the mesh. |
| D3 | Network = **netbird as VPN gateway** (already installed). Syncthing's **global discovery, global announce and relays are disabled**, listen addresses pinned. | A netbird peer reaches the whole `192.168.178.0/24` through evobox, so both `phone→hub` and `hub→laptop` hops work with zero Syncthing infrastructure. Nothing leaves the home lab. |
| D4 | History ledger = **one git repo per vault, on the hub only**, via `--git-dir` outside the synced tree. Devices never `pull`/`push`. | Structurally impossible to produce a merge conflict: there is one writer. |
| D5 | Backup = **unchanged**, kwisatz's existing Borg fleet. | Already installed, daily, three clients. Syncthing's job is *not* propagation of junk, not enabling backups. See §2. |
| D6 | **Nextcloud is explicitly not the transport.** It keeps owning sharing/PDF/attachments. | `files_lock` 34.0.1 enabled vs Obsidian's atomic-rename saves; conflict *copies* instead of conflict *resolution*; no continuous background sync engine on Android; `sync-exclude.lst` weaker than `.stignore` for the ignore list in §3.4. |
| D7 | Vault map (week one): `main_vault` → **hub + laptop + phone**; `vault_phone` → **hub + phone**. Agent vaults (hermes) are separate islands that **must not** be shared with the phone. | "Islands" chosen by the user. Cross-vault wikilinks don't exist in Obsidian, so islands are allowed to be islands. |
| D8 | `.worktrees/` and `.smart-env/` are **regenerable caches** (confirmed by user) → ignore, never sync, never commit. | 1.29 GB of the 1.5 GB tree is this; only 70 MB is real content. |

---

## 1. Problem statement (what is broken today)

The vault's `origin` is `ssh://git@192.168.178.57:2223/verfeinerer/vault.git` (Forgejo on
evobox), so a hub already exists. But the sync layer is a *habit*:

- 5 commits sitting unpushed on the laptop at the time of this plan, including one from
  the current day.
- 2 commits in the preceding 10 days. `.git/hooks` contains only `.sample` files. No
  sync cron (the only crontab entry is `quest-shift-report.sh`).
- `.obsidian/` is tracked: 121 files, 77 of them plugin payloads, including three
  `main.js` blobs of 4.8 / 4.7 / 4.2 MiB. The ledger records machine binaries, not thoughts.
- Three `...(conflict 2023-…).json` files still in `.obsidian/` — residue of an earlier
  sync fight.
- The vault working tree is 1.5 GB; `git ls-files` totals **70 MB** across 3,319 files
  (only 31 binary-extension). The difference is §2.3's junk, which git never sees.

The user's mental model was "sync when I close Obsidian on the phone." The correct trigger
is **on write** (inotify → Syncthing), so app-close and app-crash both stop mattering —
with the one honest Android caveat in §3.7.

---

## 2. Verified environment facts (2026-10-27)

Re-verify anything you intend to rely on; the command is given.

| Fact | Value | Re-verify |
|---|---|---|
| Hub | `evobox`, `192.168.178.57`, SSH port **2224**, user `verfeinerer`, amd64 Ubuntu 24.04 | `ssh evobox uname -a` |
| Forgejo | container `forgejo`, host port **2223** → 22, `forgejo.denkfabrik.space` | `docker ps --format '{{.Names}}\t{{.Ports}}'` |
| netbird | `netbird-server` (`:3478/udp`), `netbird-dashboard`, `netbird-client`; `wt0` = `100.75.106.148/16`; evobox advertises `192.168.178.0/24` to peers | `ip -br addr \| grep wt0` on hub **and** a netbird-joined phone |
| Laptop | `dudebook`, LAN `192.168.178.67` (wifi) / `.109` (eth); **not** netbird-joined (no `netbird` binary, no `wt0`) | `ip -br addr`, `which netbird` |
| Vault (laptop) | `/home/verfeinerer/main_vault`, 1.5 GB tree, 156 MB `.git` | `du -sh ~/main_vault` |
| Junk | `.worktrees/` **890 MB** (3 × ~297 MB, all stamped `2026-04-13`), `.smart-env/` **341 MB** — both gitignored | `du -sh ~/main_vault/.worktrees ~/main_vault/.smart-env` |
| Real content | 70 MB tracked; `Attachments/` 2.5 MB | `git ls-files -z \| du -cs --files0-from-` |
| Borg | `borg_backup.timer` daily ~03:51; repos `/media/backups/automatic/{dgx-main,dudebook-main,evobox-main}`; `borg` at `/usr/local/bin/borg`; wrapper **not** at `/usr/local/bin/borg-backup-*` | `systemctl list-timers \| grep borg`; `ls /media/backups/automatic/` |
| Backups mount | `/media/backups` 4.6 TB, 3.0 TB free | `df -h /media/backups` |
| Nextcloud | 34.0.4, `files_lock` **enabled**, `files_versions`, `dav`; data `/srv/nextcloud/data` 7.7 GB | `docker exec nextcloud php occ status` |
| Docker | present, many stacks, Traefik fronting 80/443 | `docker ps` |

### 2.1 The one Borg fact that needs live confirmation — RESOLVED 2026-11-19

**Resolved (live on evobox):** the wrapper *is* installed where
`tasks/setup-backup-client.sh` says (`/usr/local/bin/borg-backup-evobox-main` exists,
`borg-backup-evobox-main.timer` is active, daily). The earlier "not found" observation was
wrong. **But the evobox wrapper's actual scope is
`/srv /etc /home/verfeinerer/.pi /media/storage /home/verfeinerer/dev` — `~/main_vault` is
NOT inside it** (read from the wrapper's `BACKUP_PATHS_RAW` over SSH). So the hub does not
archive the vault (or its 1.29 GB of cache) at all; the ignore file is
**"stop propagating junk" territory, not "close a backup hole"**. The hub-side copy will
land under `/srv/vault-sync/data/…`, which *is* in scope. The `dudebook` (laptop) scope was
not re-checked and may still include `/home/<user>` wholesale.

*(original text kept for the record)* `tasks/setup-backup-client.sh` documents
auto-detected scope `/home/<user> /etc /srv` +
Docker DB dumps, so `~/main_vault` — **including the 1.29 GB of cache** — is very likely
archived nightly. The generated wrapper was not found where the script installs it, so
this is *unconfirmed*:

```bash
ssh evobox 'sudo -u verfeinerer borg list /media/backups/automatic/evobox-main | tail -3'
ssh evobox 'sudo -u verfeinerer borg list --verbose /media/backups/automatic/evobox-main <latest> | grep -m5 -E "main_vault|worktrees|smart-env"'
```

**Why it matters:** it decides whether the ignore file in §3.4 is "stop propagating junk"
(low stakes) or "close a real backup hole" (high stakes). Record the answer in this file
before Phase 4. If the caches *are* being archived, note it as a follow-up candidate
(daily dedup churn against 1.29 GB) but do **not** change backup scope in this ticket.

---

## 3. Design

### 3.1 Topology

```
                         ┌───────────────────────────────┐
   phone  ─── netbird ──>│  evobox  (hub, always on)     │
   (netbird route,       │  /srv/vault-sync/data/<vault> │
    or LAN at home)      │  syncthing container          │
                         │  vault-history timer ──> git  ├──> Forgejo (off-site copy)
                         └───────────┬───────────────────┘
                                     │  LAN 192.168.178.0/24
                                     v
                              laptop (dudebook)
```

Hop A (`phone → hub`): netbird route → `192.168.178.57:22000`, or plain LAN at home.
Fallback worth verifying first (2026-11-19): the hub's **netbird overlay IP**
`100.75.106.148:22000`. NetBird docs distinguish reaching a network *behind* a routing peer
from reaching the routing peer *itself* at its LAN IP — the latter can need extra
policy/forwarding configuration. The overlay address needs none of that, and
`network_mode: host` already makes Syncthing listen on `wt0`. Verify with
`nc -zv 100.75.106.148 22000` / `nc -zv 192.168.178.57 22000` from a netbird-joined device.
Hop B (`hub → laptop`): LAN. **Neither hop needs the laptop in the mesh, and neither hop
needs Syncthing to reach anything on the public internet.**

### 3.2 Layout on each machine

```
/srv/vault-sync/                       # service root (kwisatz convention)
  docker-compose.yml                   # rendered from templates/vault-sync/
  .env                                 # GUI creds, mode 600, never rotated
  config.xml.seed                      # first-run seed of Syncthing's config (see 3.5)
  history/<vault>.git                  # git ledger — OUTSIDE every synced folder
  data/<vault>/                        # hub-side canonical copy of an island
  peers.conf                           # name=<device-id> lines, re-applied on converge
```

The **container-side** folder path is identical everywhere (`/var/syncthing/vaults/<vault>`),
so the same folder definition renders the same on hub and endpoint; only the *host* path
differs and is passed through bind mounts. On the laptop the host path is the real vault
(`/home/verfeinerer/main_vault`); on the hub it is `/srv/vault-sync/data/<vault>`.

### 3.3 The git ledger (verified mechanics)

The ledger's git dir lives **outside** the synced tree, so no byte of `.git` ever crosses
a Syncthing hop:

```bash
G="git --git-dir=$HIST/$V.git --work-tree=$FOLDER/$V"
$G add -A          # deletions included, work-tree .gitignore honoured
$G commit -q -m "vault-sync $(date -u +%FT%TZ)"
$G push --all origin        # → Forgejo, off-site
```

Verified in a scratch repo (reproduce, don't trust the prose):

- `git init --bare` + `--work-tree` **works**; commits land on `main`, history intact.
- A `git clone --bare` bootstrap **preserves the full existing history** (2 commits before,
  1 after → `git log` shows both). Use this, never `git init` — a fresh ledger throws away
  the vault's past.
- **Gotcha:** a bare clone has **no index**. The first `status --porcelain` misreports every
  tracked file as `D` **and** `??`. Fix with one `$G add -A` immediately after bootstrap,
  after which status is clean and stays clean.
- `git commit` with nothing to do exits **1**. The wrapper must gate on status:
  `[ -z "$($G status --porcelain)" ] && exit 0` *before* calling `commit`, otherwise the
  systemd timer logs a permanent failure every hour.
- The work-tree's own `.gitignore` governs what enters the ledger: `junk/`, `.stfolder`,
  `.stversions`, `.stignore` were all correctly excluded from `git ls-tree -r HEAD`.

**Consequence:** with one writer there is no mechanism to produce a merge conflict. That is
the point of D4, and it is the reason the cutover in §5 Phase 4 must *remove* the laptop's
ability to `git pull`, not merely stop doing it.

### 3.4 Ignore policy (the real risk surface of this feature)

Two ignore systems must agree, and they have different syntax. Keep **one canonical list**
in this repo — `templates/vault-sync/excludes.stignore` — and render it into every folder.

Canonical content (derived from `main_vault/.gitignore`, which already exists):

```
// vault-sync excludes — rendered by tasks/setup-vault-sync.sh, do not edit per folder
/.worktrees
/.smart-env
/.copilot-index
/.copilot
/.copilot-conversations
/.taskplane-tasks
/.pi/batch-state.json
/.pi/batch-history.json
/.pi/lane-state-*
/.pi/merge-result-*
/.pi/merge-request-*
/.pi/worker-conversation-*
/.pi/orch-logs
/.pi/npm
/.obsidian/cache
/.obsidian/workspace*.json
(?d)/.stversions
(?d)/.stfolder
(?d).DS_Store
```

Hard rules, each grounded in the upstream docs:

1. **No trailing slash on directories you want fully ignored.** `dir/` matches the dir's
   *content*, not the dir. Use `/dir`.
2. **Never use a negated (`!`) pattern after an ignore-all.** Negations force Syncthing to
   *traverse and watch* otherwise-ignored directories — i.e. it would scan the 890 MB
   `.worktrees`. Anchor negations before the catch-all if one is ever needed.
3. `(?d)` means *"may delete this ignored item if it blocks removal of its parent
   directory"* — **not** *"this device may delete the other device's copy"*. Use it for
   OS/marker residue only. (Do not apply it to `.worktrees`; there is nothing to delete
   there and the prefix buys nothing.)
4. `.stignore` is **never synced** between devices, but it may `#include` a synced file —
   if the list ever needs to travel by itself, use that rather than hand-editing 4 machines.
5. **The vault's `.gitignore` must gain `.stfolder`, `.stversions`, `.stignore`.** It does
   not have them today, so Syncthing's folder marker (which it creates inside the vault
   root) would show up as an untracked file in the ledger work-tree and get committed into
   history. This is a required, separate edit (see §4.7).

*(Evidence note, 2026-11-19 — resolves open question 4:)* For **Syncthing itself** you never
need `.stignore` lines for its own markers: `.stfolder`, `.stignore`, `.stversions` are
*internal* files and are always ignored — `lib/fs/filesystem.go`:
`var internals = []string{".stfolder", ".stignore", ".stversions"}`, checked on every match.
The `(?d)` lines in the canonical list above are therefore belt-and-braces (their only real
job is to let the marker be removed when it would block deletion of the vault directory).
The **git**-side part of rule 5 above remains mandatory: that is what keeps markers out of
the ledger work-tree.

### 3.5 Config ownership (who owns `config.xml`)

Syncthing rewrites `config.xml` at runtime. A bind-mounted template is therefore a lie
after the first start. Split ownership explicitly:

- **First run:** the task renders `config.xml.seed` from
  `templates/vault-sync/config.xml.tmpl` and installs it into the config volume *before*
  `docker compose up -d`, so no restart-flapping. The seed carries exactly: GUI address,
  listen addresses, `globalAnnounceEnabled=false`, `globalAnnounceServer` empty,
  `relaysEnabled=false`, `localAnnounceEnabled=true`, `defaultFolderPath`, per-remote
  `autoAcceptFolders`.
- **Converge (every re-run):** folders, devices, and shares are applied with
  `syncthing cli` — idempotently, read-then-write.
- **Post-first-run changes to the seed** do not propagate. The task must either re-apply
  the deltas via `syncthing cli` or print a loud warning; silently leaving them unapplied
  is worse. Pick one and say so in `--help`.

⚠️ **Verify option paths live, do not trust this plan.** Community reports and the repo's
own notes agree the docs lag the binary, and some fields are addressed as `raw-…`
(`gui raw-address`, `options raw-listen-addresses`, `options global-ann-enabled` appear in
upstream issues). During Phase 1, enumerate what the installed version accepts:

```bash
docker exec syncthing syncthing cli config --help
docker exec syncthing syncthing cli config options --help
docker exec syncthing syncthing cli config gui --help
docker exec syncthing syncthing cli show system | jq -r .myID
```

Record the accepted spellings in `docs/plans/` or in the script's comments — a wrong flag
name makes the whole converge path a no-op that *looks* green.

From issue #8255 (the actual upstream discussion behind the `raw-…` forms): changing GUI
options (`gui raw-address`, user, password) **restarts Syncthing's internal API server** —
the very next CLI call can fail with `connection refused`/`EOF` for seconds. Apply the GUI
options first, then the rest, and retry CLI calls during converge. Confirmed spellings in
that issue's script: `gui raw-address`, `options global-ann-enabled` (protobuf field names;
the docs' camelCase lag behind — enumerate the binary's own help in Phase 1 as planned).

### 3.6 Versioning: what it protects, and what it does not

`staggered` versioning per folder, `maxAge = 30` days. Versions land in `.stversions`
inside the folder root.

⚠️ Unit trap: **`versioning.params.maxAge` is stored in SECONDS, not days** (verified
2026-11-19: `lib/versioner/staggered.go` parses `maxAge` raw and uses it as seconds,
default `31536000` ≈ 1 year; the GUI multiplies the days field by `86400` before saving —
`syncthingController.js` `folderCfg.versioning.params.maxAge = _guiVersioning.staggeredMaxAge * 86400`).
Setting `maxAge=30` verbatim keeps versions for **30 seconds**. Any `syncthing cli config …
versioning params maxAge set …` must write `VAULT_SYNC_VERSIONING_MAXAGE × 86400`.

Read this once and do not repeat the popular wrong claim: **Syncthing versioning only
archives changes *received from other devices*.** Upstream states it directly — "if Alice
changes a file locally on her own computer Syncthing will not and can not archive the old
version." So versioning is a defence against *remote* damage, not a local undo.

The **undo layer is the git ledger** (one commit/hour on the hub, pushed to Forgejo). The
`.stversions` layer is the fast, local "something agent-written just clobbered my note"
layer. Both are cheap; keep both, and document which is which in `--help` so the user does
not look for local undo in the wrong place.

### 3.7 The honest Android caveat

The user's model — "sync when I close Obsidian" — becomes "sync when I write". That is
strictly better, **but**: while the phone is asleep, Android can defer Syncthing regardless
of what the daemon wants. So the truthful promise is:

- **awake:** write → hub in seconds.
- **asleep/doze:** minutes, possibly the next wake.

Mitigations to include in the runbook: Syncthing-Fork (F-Droid), *Run on boot*, exclude the
app from battery optimization, and note that a sync can be forced from the app's "Resync".
Do not promise sub-minute sync while locked.

The other Android footgun, which will otherwise waste a whole afternoon: **scoped storage**.
Syncthing-Fork needs *All files access*, and the vault must live on the shared volume
(`Android/data/...` is not readable as an Obsidian vault). Verify this by hand before
believing any of this plan works.

### 3.8 Failure modes and required handling

| Situation | Required behaviour |
|---|---|
| Folder ID mismatch between hub and endpoint | Never invent per-machine IDs. Either the endpoint accepts the hub's pending offer, or `autoAcceptFolders=true` for the hub device with `defaultFolderPath` set. Mismatched IDs = two unrelated folders that silently never sync. |
| First connection with divergent state | Seeded with `rsync` **before** the folder is registered (§5 Phase 2), so the first exchange is index comparison, not a 1.5 GB scramble where mtime decides winners. |
| Two transports active on one folder | Forbidden. The laptop's `origin` is removed and the hub ledger replaces it. Nothing in the design requires a human to remember a habit. |
| `.stfolder` / `.stversions` appear in git status | Must be gitignored (§3.4 rule 5); otherwise the ledger commits marker files forever. |
| Hub destroyed | Rebuild from Borg (whole tree, caches included) + the ledger (history). Re-run the task; folders re-register from `peers.conf`. |
| Phone lost/stolen | Revoke the device ID on the hub (`syncthing cli config devices … remove`). Nothing else changes; other spokes unaffected. This is the payoff of D2. |
| Agent vault accidentally shared to the phone | Refuse: the task validates that a folder whose name matches `VAULT_SYNC_PROTECTED` (default `vault-hermes*`, `hermes*`) is never offered to the phone device ID. |

---

## 4. Files to add or change

### 4.1 `tasks/setup-vault-sync.sh` — the only entry point
New, following `tasks/setup-dagu.sh` exactly: `set -euo pipefail`, `source
"${SCRIPT_DIR}/../lib/helpers.sh"`, `usage()`, argument loop, `: "${VAR:=default}"`
defaults, `command -v` preflight, `warn_moving_image` on the pinned image, `step/…/success`
progress, `wait_for_healthy` after `docker compose up -d`, `mktempfile` + `envsubst`
rendering, `install -m 600` for secrets.

| Env var | Default | Meaning |
|---|---|---|
| `VAULT_SYNC_DIR` | `/srv/vault-sync` | service root |
| `VAULT_SYNC_ROLE` | `hub` | `hub` (installs ledger + timer) or `endpoint` (sync only) |
| `SYNCTHING_IMAGE` | `$(kw_image syncthing)` | pinned in `versions.yml` (new `syncthing:` entry, `package: syncthing/syncthing`, `version: "2.1.7"` — current as of 2026-11-19, same digest as `:latest`; re-pin with `docker buildx imagetools inspect syncthing/syncthing`) |
| `VAULT_SYNC_VAULTS` | `main_vault=/srv/vault-sync/data/main_vault` | space-separated `name=/host/path` pairs; drives bind mounts **and** folder registration |
| `VAULT_SYNC_GUI_ADDR` | `127.0.0.1:8384` | never bind non-loopback |
| `VAULT_SYNC_GUI_USER` | `admin` | |
| `VAULT_SYNC_GUI_PASSWORD` | auto-gen (openssl rand) | `/srv/vault-sync/.env`, reused, never rotated |
| `VAULT_SYNC_LISTEN_ADDRESSES` | `tcp://0.0.0.0:22000` | LAN + netbird via `network_mode: host` |
| `VAULT_SYNC_VERSIONING_MAXAGE` | `30` | days; the task converts to `days × 86400` when writing `params.maxAge` (the config value is **seconds**, §3.6); `0` disables versioning |
| `VAULT_SYNC_HISTORY_REMOTE` | `ssh://git@192.168.178.57:2223/verfeinerer/vault.git` | ledger `origin` |
| `VAULT_SYNC_HISTORY_PUSH` | `true` | `false` = ledger stays local to the hub |
| `VAULT_SYNC_PROTECTED` | `vault-hermes* hermes*` | folder-name globs that must never reach the phone |
| `WAIT_TIMEOUT` | `120` | |

Image pin convention (AGENTS.md: every upstream version lives in `versions.yml`, read via
`kw_image`/`kw_version` — never hard-coded in `tasks/`): add a `syncthing:` entry to
`versions.yml` (`datasource: docker`, `package: syncthing/syncthing`, `version: "2.1.7"`)
and default it exactly like `setup-dagu.sh`'s `DAGU_IMAGE`:
`SYNCTHING_IMAGE="${SYNCTHING_IMAGE:-$(kw_image syncthing)}"` followed by
`warn_moving_image "${SYNCTHING_IMAGE}" "SYNCTHING_IMAGE"` — i.e. a plain assignment, not
`: "${VAR:=$(…)}"`, so a missing key aborts under `set -e`.

| Flag | Effect |
|---|---|
| `-h`, `--help` | usage, exit 0, nothing touched |
| `--check` | read-only report, non-zero exit on problems (§7) |
| `--peer name=<ID>` | record + introduce a peer, persist to `peers.conf`, re-applied on converge |
| `--folder <name>` | operate on one folder of `VAULT_SYNC_VAULTS` |
| `--seed <name> <src-path>` | one-time `rsync -aHAX --delete` seeding of the hub copy **before** registering the folder; refuse if the destination is non-empty |
| `--bootstrap-ledger <name> <src-git-path>` | `git clone --bare` from an existing repo (the laptop's `.git`) into `history/<name>.git`, then the mandatory `add -A` index materialization |
| `--no-push` | skip the ledger `push` for this run |

Behaviour requirements:
- **Idempotent & converging.** Re-run = `docker compose up -d` reconcile + config deltas only.
  No teardown, no credential rotation, no folder re-creation, no re-seed.
- Secrets via `env_file:` in compose, literal `${VAR}` left in the rendered YAML (keystone
  convention; see `setup-dagu.sh`).
- Refuse to run as anything but root via `sudo` where `/srv` needs it, consistent with the
  other task scripts.
- Never delete anything under `/srv/vault-sync/data` without `--force`, and never delete a
  ledger.

### 4.2 `templates/vault-sync/docker-compose.yml`

(One template directory per component is the repo convention — `templates/dagu`,
`templates/netbird`, `templates/backup-client`, … every existing component has exactly
one. The original split across `templates/syncthing/` + `templates/vault-sync/` was
against that; everything lands under `templates/vault-sync/`, matching the service root
`/srv/vault-sync` and the task name. The `${VAULT_SYNC_BINDS}` rendering is
non-secret layout substitution, the sanctioned `envsubst` pattern — same as
`PI_POCKET_EXTRA_BINDS`.)

`network_mode: host` is load-bearing: it is what makes the LAN interface, `wt0`, and
loopback reachable simultaneously without any port juggling (and without letting Syncthing
announce itself on a Traefik router). GUI stays loopback; it is not a web service.

```yaml
# yamllint disable rule:line-length
name: vault-sync
services:
  syncthing:
    image: ${SYNCTHING_IMAGE}
    container_name: syncthing
    restart: unless-stopped
    network_mode: host
    environment:
      - PUID=${VAULT_SYNC_UID:-1000}
      - PGID=${VAULT_SYNC_GID:-1000}
      - STNOUPGRADE=1
    volumes:
      - ${VAULT_SYNC_DIR}/.config:/var/syncthing/config
      - ${VAULT_SYNC_DATA}:/var/syncthing/data
${VAULT_SYNC_BINDS}       # rendered "name=/host/path" pairs → - /host/path:/var/syncthing/vaults/name
    healthcheck:
      test: ["CMD", "syncthing", "cli", "show", "system"]
      interval: 30s
      timeout: 10s
      retries: 3
```

Two things to confirm in Phase 1 rather than assume: that this image honours `PUID`/`PGID`
(**upstream README confirms both** — "Syncthing runs as UID 1000 and GID 1000 by default.
These may be altered with the `PUID` and `PGID` environment variables") — re-confirm with
`docker exec syncthing id` and fall back to `user:` only if that contradicts, and the exact
in-container config path (`/var/syncthing/config/config.xml`). Confirm both with
`docker exec syncthing …` in T3 before writing further config logic on top.

Healthcheck status (checked 2026-11-19): `syncthing` is on the container PATH (`docker exec
syncthing syncthing cli …` is the form upstream itself uses), and `syncthing cli show
system`/`show pending` are real subcommands (`cmd/syncthing/cli/show.go`), so the CMD form
above is valid. The upstream image README's own alternative is
`curl -fkLsS -m 2 127.0.0.1:8384/rest/noauth/health` — pick either, but note the CLI form
needs the GUI/API up and authenticated (the CLI reads the API key from the local config).

### 4.3 `templates/vault-sync/config.xml.tmpl`
First-run seed per §3.5. Keep it minimal and let `syncthing cli` own everything else.

### 4.4 `templates/vault-sync/excludes.stignore`
Canonical list from §3.4. Rendered into every folder at `<folder>/.stignore`; re-rendered
only if it differs (diff-check, then write).

### 4.5 `templates/vault-sync/vault-history.sh` → `/usr/local/bin/vault-history`
Per-vault ledger run. Shape (verified above — keep the status gate, keep `add -A`):

```bash
G="git --git-dir=$HIST_DIR/$1.git --work-tree=$SYNC_ROOT/$1"
[ -d "$HIST_DIR/$1.git" ] || exit 1
$G add -A
if [ -n "$($G status --porcelain)" ]; then
  $G commit -q -m "vault-sync $(date -u +%FT%TZ)" || exit 1
  [ "$PUSH" = true ] && $G push --all origin || log "push failed for $1"
fi
```
Log per vault, never abort the run because one vault failed.

### 4.6 `templates/vault-sync/vault-history.{service,timer}` → `/etc/systemd/system/`
`oneshot` + `Persistent=true`, hourly with jitter, plus `.path` unit is *not* needed.
Installed **only when `VAULT_SYNC_ROLE=hub`**. Iterate the folders of `VAULT_SYNC_VAULTS`.

### 4.7 `.gitignore` addition to the synced vault(s)
Add to each vault's `.gitignore` (separate commit/PR, not this script's job to rewrite the
user's notes silently):

```
.stfolder
.stfolder-*
.stversions
.stignore
```

### 4.8 `machine-config.yml` + `machine-config.yml.example`
```yaml
  setup-vault-sync:
    enabled: false
    description: Syncthing hub for Obsidian vaults + hub-only git history ledger
    env:
      VAULT_SYNC_ROLE: hub
      VAULT_SYNC_VAULTS: main_vault=/srv/vault-sync/data/main_vault
    args: []
```
No registry change is needed: `src/kwisatz/services.py` discovers by convention
(`/srv/<name>/docker-compose.yml` + compose labels, and systemd units matching task names)
— **verified in the source 2026-11-19**. The `data/services.yml` override format is
`services: <name>: {unit: <name>.service}`. Beware before adding one for the timer: the
probe judges a unit by LoadState/ActiveState/SubState, so a `*.timer` reads `active/waiting`
→ **unknown**, and a triggered oneshot `*.service` reads **stopped** while idle — an entry
would be cosmetic at best. `vault-sync` (the docker stack) needs nothing.

### 4.9 `AUTOMATIONS.md`
New `#### setup-vault-sync.sh` entry under the existing `### Storage & File Sharing`
section (section headings there are `### <Category>`; each automation is a `####` subsection
titled with its script name — house style, 2026-11-19), in the house style: what it
does, the topology diagram, the ledger one-liner, the GUI-via-SSH one-liner, the password
location, and a pointer to this plan. Note explicitly that Nextcloud is *not* the transport.

---

## 5. Phases (strictly ordered — each one gates the next)

**Phase 0 — read-only recon.** Run §2's commands. Confirm §2.1. Record results here.
Nothing changes.

**Phase 1 — hub bring-up.** Container running, config seeded, GUI loopback with password,
discovery/announce/relays off, zero folders. `syncthing cli show system` returns a device
ID. Log shows no relay/discovery traffic.

**Phase 2 — folder + seeding.** Register `main_vault` on the hub (`--seed` from
`/home/verfeinerer/main_vault` via `rsync`). Install Syncthing on the laptop
(same compose, `VAULT_SYNC_ROLE=endpoint`, folder path = the real vault). Verify
**bidirectionally**: laptop edit → hub in <30 s; hub edit → laptop in <30 s. **This is the
gate.** Do not proceed until both directions pass.

**Phase 3 — ledger.** `--bootstrap-ledger main_vault /home/verfeinerer/main_vault/.git`,
index materialized, timer installed, forced-run once, pushed to Forgejo. Verify
`git log` on the hub contains the laptop's full prior history and that an empty re-run
produces no commit and exit 0.

**Phase 4 — cutover (the destructive one).** Bundle the laptop repo off-box first:
```bash
git -C ~/main_vault bundle create evobox:/media/backups/manual/main_vault-$(date +%F).bundle --all
git -C ~/main_vault push --all origin          # the 5 unpushed commits reach Forgejo first
```
Verify the bundle restores and Forgejo's log matches, **then** `git remote remove origin`
on the laptop and delete `~/main_vault/.git` (156 MB). History now lives on the hub +
Forgejo. Confirm notes still sync both ways before starting Phase 5.

**Phase 5 — the second island.** `vault_phone` folder on the hub, empty, versioning on,
shared to the phone only. Nothing is seeded; it is genuinely empty.

**Phase 6 — phone (manual, documented).** See §3.7. Introduce the phone's device ID with
`--peer phone=<ID>`, share `main_vault` + `vault_phone`, and confirm the protected-glob
guard is untouched. **Deliberately last**: it is the machine that cannot be scripted.

**Phase 7 — cleanup.** Delete the 3 stale `…(conflict …).json` files in `.obsidian/`; add
§4.7's `.gitignore` entries; prune the three April `.worktrees` (they are caches); confirm
the ledger does not contain `.stfolder`.

---

## 6. Idempotency / convergence contract

| Action | Second run |
|---|---|
| compose rendering | re-rendered, `up -d` reconciles |
| `config.xml.seed` | **not** reinstalled (Syncthing owns the live file) → warn on drift |
| GUI password | read back from `.env`, never rotated |
| device/folder/share | diffed and applied, no duplicates |
| `--seed` | refused unless `--force` (destination non-empty) |
| `--bootstrap-ledger` | refused if `history/<v>.git` already exists |
| ledger timer | unchanged |
| excludes | re-rendered only if content differs |

---

## 7. `--check` output (non-zero exit on problems)

1. container state + healthcheck result
2. device ID, and peers from `peers.conf` with connected/disconnected + last contact
3. folders: ID, label, host path, share list, state, #items, #receive-only, pending
   folders/devices (`syncthing cli show pending …`)
4. ignore coverage: does each folder's `.stignore` match the canonical template? (diff)
5. per vault: last ledger commit time, `status --porcelain` line count, last push result,
   `vault-history.timer` state and last exit
6. versioning: `maxAge`, `.stversions` present, and count
7. guard: no protected folder is shared to the phone device

## 8. Test plan (house style, `HOW_TO_TEST.md`)

**T0 — lint**
```bash
shellcheck tasks/setup-vault-sync.sh templates/vault-sync/vault-history.sh
yamllint templates/vault-sync/docker-compose.yml templates/vault-sync/*.service templates/vault-sync/*.timer
./tests/lint.sh
```
Expected: silent, `tests/lint.sh` ends without `FAIL`.

**T1 — help.** `./tasks/setup-vault-sync.sh --help` lists every `VAULT_SYNC_*` var, exit 0,
nothing created (`ls /srv/vault-sync` → absent).

**T2 — input validation.** Bad `VAULT_SYNC_VAULTS` syntax, unknown folder, a protected name
combined with the phone device ID → clean error, exit 1, nothing created.

**T3 — bring-up.** Run it. Expect the container healthy within `WAIT_TIMEOUT`, loopback GUI
with credentials, `config.xml` present at the path the plan assumed, and owner/uid correct
on the data dirs. Then assert: `syncthing cli show system | jq '.options'` reports
announce/relays disabled.

**T4 — two-node sync.** Seed + register + converge (Phase 2). Bidirectional edits pass
under 30 s, both directions. Then deliberately create a **conflict** by editing the same
file on both nodes while both are running: confirm the outcome is "newest wins + `.stversions`
entry", nothing lost, vault still opens.

**T5 — versioning claim check.** Prove the "local edits are not archived" rule from §3.6 on
the laptop (edit locally, confirm no `.stversions` entry there), and that the hub *does*
archive received changes. Do not document a capability nobody has confirmed.

**T6 — ledger.** Bootstrap from a scratch repo; assert history preserved, index
materialized, empty re-run produces no commit and exit 0, deletion + nested-dir edits land,
`.stfolder`/`.stversions`/`junk/` never enter `git ls-tree`.

**T7 — timer.** `systemctl start vault-history.service`, then confirm one commit. Force the
no-op case. Confirm the timer does not run on `endpoint` role.

**T8 — convergence.** Re-run `setup-vault-sync.sh` twice; assert no config churn, no secret
rotation, no folder re-creation, `--check` stays green.

**T9 — cutover rehearsal on a throwaway vault** (`--folder` on a temp island) before
Phase 4 on the real one, including the bundle restore.

## 9. Acceptance criteria

- [ ] Notes written on the laptop appear on the hub and on the phone without any human
      running a command.
- [ ] No device has a git `origin` pointing at the vault's working copy; the only ledger
      writer is the hub.
- [ ] `.worktrees`, `.smart-env`, `.stfolder`, `.stversions` appear on exactly one
      machine (their origin) and in no git history.
- [ ] `syncthing cli show system` proves discovery/announce/relays disabled.
- [ ] A vault destroyed on any device can be rebuilt from (a) Borg for files and (b) the
      ledger/Forgejo for history, and someone has rehearsed at least (b) on `main_vault`.
- [ ] Revoking the phone's device ID stops the phone for everything and touches nothing else.
- [ ] `kwisatz services` and `kwisatz status` know about `vault-sync` without code changes.

## 10. Out of scope (document, don't build)

- Any change to the Borg fleet, its scope, or its exclusions (§2.1).
- Nextcloud integration of any kind; the attachment tier, if attachments ever get large.
- LiveSync/CouchDB (more real-time, but another database and a mobile plugin, and it does
  not fix the ignore-file problem this feature actually hinges on).
- Obsidian Sync (breaks the lab's data-independence goal).
- Agent vaults beyond `vault_phone`, and any cross-vault link mechanism.
- Phone-side scripting (Android is manual by design here).

## 11. Open questions to resolve with live evidence, not reasoning

1. ~~§2.1 — is `~/main_vault` inside `evobox-main`'s Borg scope?~~ **RESOLVED 2026-11-19:
   NO** (see §2.1). The hub archives `/srv /etc /home/verfeinerer/.pi /media/storage
   /home/verfeinerer/dev`, the wrapper exists and the timer runs — the ignore file's stakes
   are low. The laptop-side scope was not re-checked and remains assumed.
2. `syncthing cli config …` flag spellings accepted by `2.1.7` (§3.5 — enumerate, then
   code). Still open by design, but upstream evidence says the `raw-…` protobuf forms seen
   in issue #8255's script (`gui raw-address`, `options global-ann-enabled`) are real.
3. ~~Does the image honour `PUID`/`PGID`?~~ **RESOLVED: yes** (upstream README: default
   UID/GID 1000, altered with `PUID`/`PGID`). Only the exact in-container config path stays
   open for T3.
4. ~~Is `.stversions` auto-ignored by the scanner?~~ **RESOLVED: yes** — `.stfolder`,
   `.stignore`, `.stversions` are internal files always ignored
   (`lib/fs/filesystem.go: var internals = [...]`). See the note in §3.4.
5. `ufw` default incoming policy on the hub — **attempted, unresolved**:
   `ssh evobox sudo -n ufw status verbose` needs a password (`sudo -n` is not allowed for
   `ufw`, only for some commands). Someone must run `sudo ufw status verbose` interactively
   on evobox; if default-deny, the explicit allows for `192.168.178.0/24` and the netbird
   range are a security decision to state, not to slip into the script.

## 12. Rollback

Per phase, cheap: Phase 1–3 are additive (stop the container, delete `/srv/vault-sync`).
Phase 4 is the only real one — the bundle from Phase 4 step 1 restores the laptop's repo;
`git remote set-url origin ssh://git@192.168.178.57:2223/verfeinerer/vault.git` restores
the old world, and the hub keeps syncing as a pure mirror. The notes themselves are never
the rollback target; they are on three machines plus Borg the entire time.

## 13. Sources

- https://github.com/syncthing/syncthing/blob/main/README-Docker.md (volumes, PUID/PGID)
- https://docs.syncthing.net/users/ignoring (pattern semantics, `(?d)`, negation traversal cost)
- https://docs.syncthing.net/users/versioning (staggered, `maxAge`, `.stversions`, "remote changes only")
- https://docs.syncthing.net/users/config.html (`autoAcceptFolders`, defaults, listen addresses)
- https://forum.syncthing.net/t/howto-programatically-set-up-syncthing-via-the-bulit-in-cli-command/23682 (`syncthing cli` device/folder/share flow)
- https://github.com/syncthing/syncthing/issues/8255 · https://unix.stackexchange.com/questions/722578 (`raw-…` option spellings, docs lag)
- Repo conventions: `AGENTS.md`, `tasks/setup-dagu.sh`, `tasks/setup-backup-client.sh`, `lib/helpers.sh`, `src/kwisatz/services.py`, `HOW_TO_TEST.md`

## Verification log (2026-11-19)

Every check below was done on 2026-11-19 by a verifying subagent: repo files read in full,
live commands run read-only (this machine + `ssh evobox`, which is reachable), upstream
docs/issues fetched. "Edited" = a surgical correction was applied to this plan.

| Check | Outcome | Change |
|---|---|---|
| `lib/helpers.sh` helpers (`step`, `success`, `warn_moving_image`, `mktempfile`, `wait_for_healthy`, `env_file_get`, `env_file_write`, `kw_version`, `kw_pin`, `kw_image`) | **All exist under exactly those names** (`mktempfile` is real — no rename needed) | none |
| "follow `setup-dagu.sh` exactly": `set -euo pipefail`, sourced lib, `usage()`, `: "${VAR:=}"`, preflight, `mktempfile`+`envsubst` with explicit var list, `sudo install -m 600`, `mapfile … ps -q` + `wait_for_healthy`, keystone-style literal `${VAR}` secrets in rendered compose (`templates/dagu/docker-compose.yml` + `env_file: .env`) | **Confirmed** | none |
| `versions.yml` convention | Plan's hard-coded `SYNCTHING_IMAGE=syncthing/syncthing:2.1.7` default violates AGENTS.md — every other task reads `*_IMAGE` defaults from `versions.yml` via `kw_image` (e.g. `DAGU_IMAGE="${DAGU_IMAGE:-$(kw_image dagu)}"`) | **Edited** §4.1: `syncthing:` entry added to `versions.yml` (package `syncthing/syncthing`, version `"2.1.7"`), default via `kw_image`, matching the dagu pattern |
| `machine-config.yml.example` structure | `version`/`scripts/<name>/{enabled,description,env,args}` — matches §4.8 | none |
| `src/kwisatz/services.py` | Discovery by convention confirmed verbatim (`srv_stacks()` on `/srv/<name>/docker-compose.yml`, compose labels, task-name-matching units, `data/services.yml` hints). No registry change needed for `vault-sync`. Format of hints file is `{name: {unit: x.service}}`; a timer unit reads `unknown`, a triggered oneshot reads `stopped` | Edited §4.8 (services.yml caveat) |
| `AUTOMATIONS.md` | `### Storage & File Sharing` exists (line ~494); house style is `#### \`setup-<name>.sh\`` subsections, not `### Vault sync` | Edited §4.9 heading |
| `setup-backup-client.sh` §2.1 claims | Documented scope `/home/<user> /etc /srv` + docker DB dumps — accurate; wrapper documented at `/usr/local/bin/borg-backup-<client>` — accurate | see live check below |
| **Live hub** (`ssh evobox` — reachable) | Wrapper **does exist** (`/usr/local/bin/borg-backup-evobox-main`, timer active daily) — the plan's "not found" was wrong. Wrapper's actual scope: `/srv /etc /home/verfeinerer/.pi /media/storage /home/verfeinerer/dev` → **`~/main_vault` NOT archived on the hub** | **Edited** §2.1 + open Q1 resolved |
| Hub `ufw` | `sudo -n ufw status verbose` via SSH: "password required" (`sudo -n` only allows some commands). Local `sudo -n ufw` likewise. **Not verified** — needs an interactive run on evobox | Q5 left open, honestly |
| `tests/README.md`, `HOW_TO_TEST.md` | `tests/lint.sh` exists; T0 commands valid | none |
| `templates/` organization | One directory per component; a split across `templates/syncthing/` **and** `templates/vault-sync/` matches no precedent | **Edited** — everything consolidated under `templates/vault-sync/` (matches `/srv/vault-sync` + task name; both naming styles exist upstream, e.g. `templates/netbird` vs `templates/backup-client`) |
| `network_mode: host` precedent | Exists (`templates/netbird/docker-compose.traefik.yml`); upstream README: "strongly recommended" for Syncthing | none |
| Compose `${VAULT_SYNC_BINDS}` via envsubst | Non-secret layout substitution — sanctioned (`templates/dagu` substitutes `DAGU_DATA_DIR`; `pi-pocket` renders `PI_POCKET_EXTRA_BINDS` the same way; secrets stay `${VAR}` + `env_file:`) | none |
| Healthcheck `["CMD","syncthing","cli","show","system"]` | Valid form: `syncthing` on container PATH (issue #8255's own script does `docker exec syncthing syncthing cli …`), `cli show system`/`show pending` real (`cmd/syncthing/cli/show.go`). Upstream README's own check: `curl -fkLsS … /rest/noauth/health` | note added in §4.2 |
| **Web**: image tag | `docker buildx imagetools inspect syncthing/syncthing:2.1.7` → exists, multi-arch; `:latest` digest identical; GitHub releases: **v2.1.7 released 2026-10-21 = latest** | none (pin is current) |
| **Web**: `PUID`/`PGID` | Upstream README-Docker.md: "runs as UID 1000/GID 1000 by default… altered with `PUID`/`PGID`" — plan's assumption correct | §4.2 text settled |
| **Web**: CLI `raw-…` spellings | Issue #8255's script uses `syncthing cli config gui raw-address set …` and `options global-ann-enabled set …` — the `raw-…` forms are real; the issue is mainly about GUI-option changes restarting the API server (CLI failures for seconds). Plan's warning is accurate, with the retry/ordering consequence | note added in §3.5 |
| **Web**: ignore syntax | Confirming §3.4 rules 1–4: `dir/` matches contents only ("make sure it does not have a `/` at the end"); negated patterns force traversal/watching below root; `(?d)` = "removal … if preventing directory removal"; `.stignore` never synced but can `#include` synced files (docs.syncthing.net/users/ignoring) | none needed |
| **Web**: `.stversions` auto-ignore (Q4) | Resolved: `.stfolder`/`.stignore`/`.stversions` are internal, always ignored — `lib/fs/filesystem.go: var internals = []string{".stfolder", ".stignore", ".stversions"}`; forum thread https://forum.syncthing.net/t/is-stversions-ignored-by-default-seems-not-for-me/25535 | note added in §3.4, Q4 closed |
| **Web**: versioning scope (Q from §3.6) | "Versioning applies to changes received *from other devices*… if Alice changes a file locally… will not and can not archive the old version" (docs.syncthing.net/users/versioning) — plan correct | none |
| **Web**: versioning unit | `versioning.params.maxAge` is **seconds**: `lib/versioner/staggered.go` uses it raw (default `31536000`), GUI JS stores `days * 86400` (`syncthingController.js`) | **Edited** §3.6 + §4.1 — `VAULT_SYNC_VERSIONING_MAXAGE=30` days must be written as `2592000` |
| **Web**: NetBird subnet routing | Docs (docs.netbird.io/manage/network-routes, /manage/networks) show peers reaching LAN TCP services *behind* a routing peer via advertised routes (curl/ssh examples) — D3 viable; docs also distinguish reaching the routing peer *itself* at its LAN IP. Fallback: dial the hub's `wt0` address directly | note added in §3.1 |
| **Web**: Syncthing-Fork Android | "All files access (`MANAGE_EXTERNAL_STORAGE`)" required (F-Droid/guide sources, e.g. techloverhd 2026 guide); vault on shared storage (not `Android/data/…`) is the documented layout; "start on boot" is the app's own setting and battery-optimization exclusion is the standard doze mitigation. Evidence is guide- or forum-grade, not one authoritative page — plan wording stays "verify by hand" | none |
| `git --git-dir` ledger precedent | None in the repo before this plan — acceptable (new mechanism), no convention conflict | none |

**Net effect on execution risk:** the plan stays executable as written, with two traps
neutralized: the `maxAge` unit (seconds, not days — an unnoticed 1000×-too-short
versioning window) and the image-pin convention. Hub-side Borg stakes were downgraded from
"possible hole" to "already out of scope", and open questions 1/3/4 are closed; only Q2
(by-design Phase 1 enumeration) and Q5 (hub `ufw`, needs a human) remain.
