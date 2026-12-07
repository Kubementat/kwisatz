# Task: Podman Support — Run All Containerized Tasks Against Docker **or** Podman

**Audience:** an agent (or engineer) picking this up from scratch.
**Goal:** Make the repo's containerized setups work with either container runtime
(docker today, podman as an alternative) with **no changes to the compose
templates** and no behaviour drift between runtimes.

Read `AGENTS.md` at the repo root first — it defines binding conventions
(idempotency, re-run policy, templating, secrets, `wait_for_healthy` after every
`docker compose up -d`, linting). Load and follow the `karpathy-guidelines`
skill (surgical changes, no speculative features).

---

## 1. Research summary (what we know — verified 2026-07)

Repo scan + web research (podman docs, podman-compose issues, NVIDIA CDI docs,
cAdvisor docs). Key findings:

### 1.1 Already portable — do NOT touch

- **All compose templates (`templates/*/docker-compose*.yml`) are standard
  Compose Spec**: `services`, `ports`, bind/named volumes, `env_file`,
  `healthcheck`, `depends_on` + `condition: service_healthy`, `networks`,
  `devices:`, `ipc: host`, `privileged:`, `security_opt`. No `deploy:` keys,
  no swarm, no `include:`, no `--scale`. Both compose providers
  (see 1.2) handle all of it.
- **GPU passthrough is CDI-based** (`tasks/setup-nvidia-container.sh` writes
  `/etc/cdi/nvidia.yaml`; vllm-omni templates use `devices:` with CDI names,
  deliberately *not* `deploy.resources.reservations.devices`). NVIDIA Container
  Toolkit docs confirm CDI works with **both** Docker and Podman. No rework.
- **`docker buildx` appears only in comments** ("Update deliberately: …")
  across ~10 task scripts — documentation hints, not runtime dependencies.
- The 2 real `docker build` calls are plain Dockerfiles → `podman build`
  (buildah) is a drop-in.

### 1.2 How compose works under podman (critical for the design)

- `podman compose` is a **thin wrapper** that shells out to an external
  provider: `docker-compose` (v2) or `podman-compose` (community, Python).
  One of these must be installed; plain podman has no compose engine.
- Two viable provider options:
  - **(A) `podman-compose` (community)** — pure podman backend, but has CLI
    gaps: **no `ps -q`**, no `ps <service>`, limited `--format`
    (containers/podman-compose#1309).
  - **(B) `docker-compose` v2 + podman's Docker-compatible API**
    (`podman system service`, socket at `/run/podman/podman.sock`, podman ≥
    4.7 speaks API v1.44). Full `docker compose` CLI incl. `ps -q`.
- **Recommended: (B)** — zero script changes for compose invocations, full CLI
  parity. Cost: `docker-compose` binary installed even on podman hosts, and
  compose talks to podman via API (slightly more moving parts). Keep (A)
  documented as the fallback in the plan/spec, but implement (B).
- **Naming-parity consequence (resolved, see §5.4):** the known
  hyphen/underscore naming divergences are a *podman-compose v1* property.
  With (B) all project/network/container naming is done by docker-compose
  itself → byte-identical to the docker case. No divergence, nothing to fix.

### 1.3 Runtime-specific differences that DO need code changes

| Area | Detail |
|---|---|
| CLI entry point | Scripts hardcode `docker` / `docker compose` (~20 task scripts, `lib/helpers.sh`, `lib/docker-backup.sh`) |
| `wait_for_healthy` | `lib/helpers.sh` uses `docker compose ps -q` + `docker inspect --format '{{.State.Status}} …'`. Works with option (B); under (A) `ps -q` is unavailable → design `wait_for_healthy` to not depend on provider-specific flags (see §3.4) |
| Install | `tasks/setup-docker.sh` installs docker-ce + buildx + compose plugin, manages the `docker` group. Podman needs its own install task |
| Socket path | Rootful podman socket: `/run/podman/podman.sock` (docker: `/var/run/docker.sock`). **12 scripts/templates mount the socket** (dagu, kestra ×2, n8n, monitoring ×4, …) and `setup-traefik.sh` / `setup-monitoring.sh` reference the path/GID |
| Monitoring | `templates/monitoring/prometheus.yml` uses `docker_sd_config` + cAdvisor; both support podman (`prometheus` has `podman_sd_config`; cAdvisor has `--podman=unix://…`) — see §4.4 |
| Container name separator | podman-compose (A) separates project/service with `_` instead of `-` (option B uses docker naming). The repo mostly matches exact names (`traefik`) or goes through compose → low impact, but **must be covered by tests** |
| Group/socket perms | Rootful docker: `root:docker` socket + group membership. Rootful podman: `root:root` socket (perms via file mode). `setup-monitoring.sh` detects the docker group GID — needs a podman path |

### 1.4 What is explicitly OUT of scope

- **Rootless podman** — the whole repo is rootful (sudo, /srv, ports).
  Rootful podman is the closest docker equivalent; do not add rootless
  support, just document that we assume rootful.
- Migrating existing docker deployments to podman (no conversion tooling).
- Mac/Windows, systemd podman socket *for rootless user services*.
- Swarm / buildx multi-arch build pipelines (not used).

---

## 2. Design decisions (agreed direction)

1. **Runtime is a host-level choice, selected once.** New task
   `setup-podman.sh` is the podman analogue of `setup-docker.sh`.
   A host has docker OR podman (not both). All downstream scripts auto-detect.
2. **Compose provider = `docker-compose` v2 against the podman socket**
   (option B above). So every existing `docker compose …` call site can
   literally become `<compose-cmd> compose …` without flag changes.
3. **One abstraction, not a fork of the codebase.** A small
   `lib/container.sh` sourced alongside `lib/helpers.sh` exports:
   - `CT` — container CLI (`docker` | `podman`)
   - `COMPOSE` — compose command (array: `docker compose` | `podman compose`)
   - detection + preflight functions
   Every hardcoded `docker` in scripts/`lib/` is replaced with `$CT` /
   `${COMPOSE[@]}`. **No per-service `if podman` branches** in task scripts.
4. **Socket paths are a templated value** (`${DOCKER_SOCKET}` /
   `${CT_SOCKET}` env var, default `/var/run/docker.sock`, podman default
   `/run/podman/podman.sock`). Compose templates keep literal
   `/var/run/docker.sock` **only** where envsubst is already used, otherwise
   install `podman-docker` (ships the `/run/docker.sock` → podman symlink) so
   socket-mounting templates stay byte-identical. **Decided: use the
   `podman-docker` symlink** — research confirmed the symlink is stable
   (regenerated by systemd-tmpfiles, `podman.socket` only manages
   `/run/podman/podman.sock`), works for cAdvisor (google/cadvisor#3554), and
   is transparent to docker-socket-proxy (plain unix-socket client). Keep a
   VM spot-check in §4 as insurance, not a decision gate. Fallback (only if
   the spot-check fails): envsubst the socket path in the 12 mounting files.
5. **`wait_for_healthy` must keep working under both providers.** Rewrite the
   container-id acquisition to not rely on `compose ps -q` alone (see §3.4).

---

## 3. Implementation plan

### 3.1 `lib/container.sh` (new file)

- `detect_container_runtime` → sets `CT` + `COMPOSE`:
  - `docker info` works → `CT=docker`, `COMPOSE=(docker compose)`
  - else `podman info` + a compose provider present
    (`podman compose version` or `docker-compose version` with
    `DOCKER_HOST=unix:///run/podman/podman.sock`) → podman path
  - else → clear error "run tasks/setup-docker.sh or tasks/setup-podman.sh"
- `run_preflight_checks` (moved/updated from helpers, or thin wrapper): same
  checks (CLI present, daemon/service answering, compose provider, openssl,
  curl) but runtime-agnostic. Keep the function **name** stable (called from
  many tasks) — update the body, not the call sites.
- `ensure_proxy_network` / `ensure_traefik_running`: switch `docker` → `$CT`
  (these use `network ls --format '{{.Name}}'` and `ps --format
  '{{.Names}}'` — identical in podman).
- Env overrides: `CT_OVERRIDE=docker|podman` for testing / mixed machines.

### 3.2 `tasks/setup-podman.sh` (new file, mirrors `setup-docker.sh`)

- Install (all apt, idempotent): `podman`, `podman-docker`
  (symlink + compose wrapper), `docker-compose-v2` — the standalone v2 binary
  packaged in Ubuntu 24.04 *universe* (2.40.3+ds1-0ubuntu1~24.04.x, provides
  the `docker-compose` binary + the `docker-compose` virtual package; no
  docker apt repo needed). Do NOT use Docker's `docker-compose-plugin` — it
  only works as a plugin of the docker CLI. (`podman-dnsname` is only needed
  for the old CNI backend; Ubuntu 24.04+ defaults to netavark, skip.)
- **Socket group access (the podman equivalent of the `docker` group):**
  rootful `podman.socket` defaults to `SocketMode=0660` owned `root:root`
  (containers/podman#24074, LP#1958827 — with no group, unprivileged
  `docker-compose`/socket clients are locked out). Install a systemd drop-in
  `/etc/systemd/system/podman.socket.d/override.conf` with
  `[Socket]\nSocketGroup=podman`, create the `podman` group, add the invoking
  user, then `systemctl daemon-reload && systemctl restart podman.socket`.
  Verify `stat -c %G /run/podman/podman.sock` == podman GID. (Survives
  reboots/restarts — this is the documented fix.)
- Enable `podman.socket` (rootful, `systemctl enable --now podman.socket`),
  verify `podman info` + `podman compose version` via socket as the
  *unprivileged* user (proves the group setup).
- `--force` + `--help` parameters, idempotent re-run, same step/logging style
  as `setup-docker.sh`.
- Smoke test: `podman run --rm hello-world` (or `docker compose` hello-world
  via the socket — better: proves the compose path end to end).
- Update `machine-config.yml.example` with a `setup-podman` task entry
  (mutually exclusive with `setup-docker` — document that in the entry).

### 3.3 `lib/helpers.sh`

- Source/use `lib/container.sh`; replace all `docker` call sites
  (preflight, `ensure_proxy_network`, `ensure_traefik_running`,
  `wait_for_healthy`, `env_file*` comments).
- Keep `sudo docker …` fallbacks working (there are tasks driving compose via
  sudo) → fallback becomes `sudo $CT …` (mind: if `CT` contains a path,
  `sudo $CT` is fine for `docker`/`podman`).

### 3.4 `wait_for_healthy` robustness (the one real compatibility risk)

Current: `mapfile -t _ids < <(docker compose -f "$f" ps -q)` then `docker
inspect --format '{{.State.Status}} {{.State.Health.Status}} {{.Name}}'`.

- Option B (docker-compose v2 via socket): works **unchanged**.
- Still, make it provider-independent cheaply: instead of trusting only
  `ps -q`, also accept a service-name list: `compose ps --format json` is
  available in compose v2 for both — OR (simplest, zero new surface) keep
  `ps -q` and add a documented fallback path that lists container names from
  the compose file's `service_name` fields when `ps -q` fails (covers
  podman-compose provider A hosts). Implement the fallback only if the VM
  test shows a provider that breaks it — karpathy: don't add what we can't
  trigger.
- `docker inspect` Go-template format: verified compatible with `podman
  inspect --format` (same fields). Swap to `$CT`.

### 3.5 Task scripts (mechanical `docker` → `$CT` / `${COMPOSE[@]}` swap)

~20 scripts, all in `tasks/`. Each: source `lib/container.sh` (usually
indirectly via helpers — check), replace literals, keep `--help` text in sync.
Notable non-mechanical bits:

| Script | Extra work |
|---|---|
| `setup-traefik.sh` | `groups \| grep -qw docker` check → runtime-aware (docker group vs rootful podman socket perms); socket endpoint `unix:///var/run/docker.sock` → `$CT_SOCKET`; docker-socket-proxy stays (speaks docker API, works against podman socket) |
| `setup-monitoring.sh` | docker-group GID detection → runtime-aware: docker hosts keep current logic; podman hosts use the `podman` group GID (from the §3.2 socket drop-in) — the existing "Prometheus joins group <GID>" mechanism works unchanged. Socket path: `/run/podman/podman.sock` (or `/run/docker.sock` symlink — same file) |
| `setup-monitoring.sh` + `templates/monitoring/prometheus.yml` | if `podman-docker` symlink is **not** used: add `podman_sd_config` job variant + cAdvisor `--podman` flag via template env. With the symlink: cAdvisor keeps `--store docker://unix:///var/run/docker.sock` and works (cAdvisor issue #3554 confirms podman-docker makes both endpoints usable) — verify in test |
| `setup-n8n.sh`, `setup-dagu.sh`, `setup-kestra.sh` (×2 templates), `setup-colqwen.sh`? | socket mounts — symlink approach: no change; templating approach: envsubst `${CT_SOCKET}` |
| `setup-excalidraw.sh` | bare `docker run -dit` + create-time arg reconciliation → `$CT run`; `docker rm -f` hints in warnings → `$CT` |
| `setup-vllm.sh` | `docker login nvcr.io` hint/execution → `$CT login` |
| `setup-nvidia-container.sh` | smoke test `sudo docker run --rm --device $CDI …` → `$CT`; nvidia-container-toolkit works with podman (CDI) — verify CDI spec picked up by podman in test |
| `setup-agent-docker-runner.sh`, `setup-agent-sandbox.sh` | check socket usage (runner passes a docker endpoint into the agent) → `$CT_SOCKET` |
| `setup-forgejo.sh`, `setup-openwebui.sh`, `setup-nextcloud.sh`, `setup-postiz.sh`, `setup-planka.sh`, `setup-concourse.sh`, `setup-ollaya.sh`, `setup-laya.sh`, `setup-whispering.sh`, `setup-omnivoice.sh`, `setup-omnigent.sh`, `setup-brave.sh`, `setup-hermes.sh`, `setup-opencode.sh`, `setup-llama-swap.sh`, `setup-vllm-omni.sh`, `setup-netbird.sh`, … | mechanical swap only |

Also: comments mentioning `docker buildx imagetools inspect` — keep as-is
(documentation only), or note "docker-only hint, images are OCI".

### 3.6 `lib/docker-backup.sh`

- `bk_docker_available`: accept podman (`$CT info`), update error hints.
- `docker exec`/`ps`/`logs` inside dump functions → `$CT`.
- The **installed** copy (`/usr/local/lib/borg-backup/docker-backup.sh`) is
  self-contained (no helpers dependency) → it must do its own minimal
  runtime detection inline. Update `setup-backup-client.sh` to render/install
  accordingly.

### 3.7 Naming / docs

- `AUTOMATIONS.md`: add `setup-podman.sh` entry; note runtime selection.
- `specification/project/conventions.md`: add a short *Container runtime*
  section (runtime = host-level choice, `lib/container.sh` is the single
  abstraction, no per-task runtime branches, compose provider choice + why).
- `CONTEXT.md`: add `podman` terminology entry if conventions require.
- `machine-config.yml.example`: task entry for `setup-podman`.
- Do **not** rename compose template files (`docker-compose*.yml` is the
  established spec-file name; renaming 30+ files + all references is churn
  with zero functional gain).

---

## 4. Verification (VM-based testing, per `tests/README.md`)

Prove equivalence, don't assume it. Minimum matrix on a **podman** VM
(plus one docker regression VM):

1. `setup-podman.sh` fresh + re-run (idempotency).
2. `setup-traefik.sh` + one reverse-proxied service (e.g. `setup-openwebui.sh`
   or `setup-forgejo.sh`) — end-to-end HTTP via traefik, docker-socket-proxy
   dashboard path.
3. `setup-monitoring.sh` — Prometheus targets up (cadvisor container metrics
   visible!), i.e. socket + sd_config path proven.
4. One stateful compose service with `healthcheck` + `depends_on:
   condition: service_healthy` (postiz or nextcloud) — proves
   `wait_for_healthy` + health propagation.
5. One GPU service (`setup-vllm-omni.sh` CDI path, or the nvidia smoke
   container) on a GPU VM if available; otherwise at least
   `setup-nvidia-container.sh` smoke (CDI spec + `nvidia-smi -L`).
6. One bare-`run` service: `setup-excalidraw.sh` re-run convergence.
7. `setup-backup-client.sh` + one dump service (`lib/docker-backup.sh` path)
   — unattended systemd wrapper runs podman.
8. Container-name-separator spot check: `ps` output naming matches what
   `ensure_traefik_running` / health polling expect.
9. Docker VM regression: full `run-setup.sh` default path unchanged.

Shellcheck every touched script; yamllint every touched template.

---

## 5. Open questions — resolved (researched 2026-07, sources linked)

1. **`docker-compose` v2 on Ubuntu 24.04 → apt `docker-compose-v2`.**
   Packaged in noble *universe*: `docker-compose-v2` 2.40.3+ds1-0ubuntu1~24.04.x
   (current as of the research date), providing the standalone `docker-compose`
   binary and the `docker-compose` virtual package. `apt-get install -y
   docker-compose-v2` is the clean, idempotent path — no docker apt repo
   required. Upstream GitHub release binaries (`docker/compose` releases) are
   only the fallback for pinning a newer version. Docker's own docs recommend
   `docker-compose-plugin` from the docker repo — rejected: it is a plugin of
   the *docker* CLI, useless on podman hosts.
   Sources: [docker/compose releases](https://github.com/docker/compose/releases),
   [Launchpad noble changelog](https://launchpad.net/ubuntu/noble/+source/docker-compose-v2/+changelog),
   [packages.ubuntu.com/docker-compose](https://packages.ubuntu.com/docker-compose).
2. **`podman-docker` symlink: stable and honoured — decision §2.4 confirmed.**
   The package ships `/etc/tmpfiles.d/podman-docker.conf`
   (`L+ /run/docker.sock → /run/podman/podman.sock`); systemd-tmpfiles
   regenerates it at boot, and the `podman.socket` unit only manages
   `/run/podman/podman.sock`, so a socket restart does not clobber it (the
   historical clobber was containers/podman#9644, fixed; modern podman-docker
   also disables the old `docker.sock` unit). cAdvisor: confirmed working with
   the symlink — with podman-docker installed it registers the docker endpoint
   and collects metrics (google/cadvisor#3554; a native
   `--podman=unix://…` flag also exists if we ever want the podman factory
   instead). docker-socket-proxy is a plain unix-socket API client — the
   symlink is transparent. The §4 VM spot-check stays as insurance, not as a
   decision gate.
   Sources: [containers/podman#9644](https://github.com/containers/podman/issues/9644),
   [cadvisor#3554](https://github.com/google/cadvisor/issues/3554),
   [cadvisor#3021](https://github.com/google/cadvisor/pull/3021).
3. **`podman network ls --format '{{.Name}}'`: supported, works unchanged.**
   `podman network ls` supports Go templates with a `.Name` placeholder
   (identical semantics to docker) and lists networks created via the API /
   compose like any other netavark network. `ensure_proxy_network` needs only
   the `docker` → `$CT` swap.
   Source: [podman-network-ls(1)](https://docs.podman.io/en/stable/markdown/podman-network-ls.1.html).
4. **Hyphenated project naming: no divergence under option B.**
   The documented divergences (docker-compose strips hyphens from project
   names in default network names; podman-compose uses `_` as the
   container-name separator) are properties of the community **podman-compose
   v1** provider only, and are individually switchable there
   (`x-podman: default_net_name_compat: true`, `name_separator_compat: true`,
   or the `docker_compose_compat` meta — also settable via env vars).
   With option B (docker-compose v2 talking to the podman API), *docker-compose
   itself* performs all naming → output is byte-identical to plain docker.
   Nothing to change in templates; if a host ever uses provider A as a
   fallback, add the `x-podman` compat keys then.
   Sources: [podman-compose Extensions.md](https://github.com/containers/podman-compose/blob/main/docs/Extensions.md),
   [podman-compose#1230](https://github.com/containers/podman-compose/issues/1230),
   [PR #1236](https://github.com/containers/podman-compose/pull/1236).
5. **Socket perms / `sudo` usage: create a `podman` group via a `SocketGroup`
   drop-in (mirrors the docker-group model).** Rootful `podman.socket`
   defaults to `SocketMode=0660` owned `root:root`, and podman deliberately has
   **no** distro group ("users are supposed to run their own rootless
   containers" — containers/podman#24074; LP#1958827 documents that this
   breaks unprivileged docker-socket clients incl. docker-compose). The
   established fix: `sudo groupadd podman && sudo usermod -aG podman <user>`
   plus the drop-in `/etc/systemd/system/podman.socket.d/override.conf`
   (`[Socket]\nSocketGroup=podman`) + daemon-reload + socket restart. This is
   exactly what `setup-podman.sh` does in §3.2, so tasks keep their
   unprivileged `compose …` calls and `sudo $CT` fallbacks without any other
   change. The `/run/docker.sock` symlink inherits the target's
   `root:podman 0660` perms, so socket-mounting containers that run as root
   (cAdvisor, docker-socket-proxy) work as-is, and group-based access
   (prometheus) reuses the existing monitoring GID mechanism with the `podman`
   group's GID.
   Sources: [containers/podman#24074](https://github.com/podman-container-tools/podman/discussions/24074),
   [LP#1958827](https://bugs.launchpad.net/bugs/1958827),
   [SO 75800661 (SocketGroup override)](https://stackoverflow.com/questions/75800661/users-cant-connect-to-podman-sock-after-reboot),
   [podman.socket unit (SocketMode=0660)](https://github.com/containers/podman/blob/main/contrib/systemd/system/podman.socket).
