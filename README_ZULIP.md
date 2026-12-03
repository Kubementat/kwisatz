# Zulip team chat (`setup-zulip.sh`)

A self-hosted [Zulip](https://zulip.com) chat server deployed the way Zulip's
own maintainers deploy it in Docker: the **official multi-container stack** —
the Zulip application image (`ghcr.io/zulip/zulip-server`, Zulip + PostgreSQL
+ RabbitMQ + Redis + memcached) re-expressed as one kwisatz
`docker-compose.yml`, images pinned in `versions.yml`, everything bind-mounted
under `/srv/zulip` so borg can archive it directly.

Implementation plan and the reasoning behind every default:
[docs/plans/zulip-setup-plan.md](docs/plans/zulip-setup-plan.md). Upstream
reference: <https://zulip.readthedocs.io/projects/docker/en/latest/> and
<https://github.com/zulip/docker-zulip>.

## 1. Before the first run

**Pick the public host name — it is baked into every link.** Zulip answers
HTTP **400** for any request whose `Host` header does not match
`EXTERNAL_HOST`, and it builds all outgoing links (invitations, notifications)
from it. The task derives it:

| Mode | `EXTERNAL_HOST` becomes |
|---|---|
| `ZULIP_TRAEFIK=true` (TLS ends at Traefik) | `ZULIP_DOMAIN` (port 443 implicit) |
| direct mode with `ZULIP_DOMAIN` | `ZULIP_DOMAIN:ZULIP_HTTP_PORT` |
| direct mode without | `localhost:ZULIP_HTTP_PORT` |

Override with `ZULIP_EXTERNAL_HOST` for anything unusual (reverse proxy on a
non-443 port, several names → serve one, others need a rewrite).

**Prerequisites:** `kwisatz apply docker`. For Traefik mode also
`kwisatz apply traefik` and DNS for `ZULIP_DOMAIN` pointing here. Direct mode
works without DNS if you accept `localhost:<port>` (loopback access only).

**Sizing:** ~2 GB RAM free for the stack, ~10 minutes for the first boot — the
image's health check start-period alone is 300 s, so the script waits with a
600 s budget (`WAIT_TIMEOUT`).

## 2. Install

```bash
# machine-config.yml
setup-zulip:
  enabled: true
  env:
    ZULIP_TRAEFIK: 'true'                # optional: route through Traefik
    ZULIP_DOMAIN: chat.example.com       # required with ZULIP_TRAEFIK=true
kwisatz apply zulip

# or directly
ZULIP_TRAEFIK=true ZULIP_DOMAIN=chat.example.com ./tasks/setup-zulip.sh
./tasks/setup-zulip.sh --help            # every option
```

**First boot (fresh install only):** after the stack goes healthy the script
runs Zulip's documented admin bootstrap and prints a **one-time realm
creation link**. Open it in a browser to create the organisation (name,
creator account, settings). Regenerate it any time with:

```bash
sudo docker compose -f /srv/zulip/docker-compose.yml --env-file /srv/zulip/.env \
  exec zulip /sbin/entrypoint.sh app:managepy generate_realm_creation_link
```

Re-runs **converge**: the compose file is re-rendered (stored secrets reused,
never rotated), `docker compose up -d` reconciles, and database migrations run
inside the container on start. Bind-mounted data is never deleted.

### Configuration reference

| Variable | Default | Meaning |
|---|---|---|
| `ZULIP_HOME` | `/srv/zulip` | data root: `data/` (uploads, backups, logs), `postgres/`, `rabbitmq/`, `redis/`, `secrets/`, `.env` |
| `ZULIP_TRAEFIK` | `false` | route through Traefik (requires `ZULIP_DOMAIN`) |
| `ZULIP_DOMAIN` | — | public host name (required behind Traefik) |
| `ZULIP_EXTERNAL_HOST` | derived | the host[:port] clients hit — must equal the `Host` header |
| `ZULIP_HTTP_PORT` | `8473` | published HTTP port in direct mode |
| `ZULIP_HTTP_BIND` | `127.0.0.1` | published-port bind address; `0.0.0.0` only makes sense when `EXTERNAL_HOST` names this machine for clients |
| `PROXY_NETWORK` | `proxy` | Traefik's external network |
| `WAIT_TIMEOUT` | `600` | health-gate / readiness budget |
| `ZULIP_IMAGE`, `ZULIP_POSTGRES_IMAGE`, `ZULIP_RABBITMQ_IMAGE`, `ZULIP_REDIS_IMAGE`, `ZULIP_MEMCACHED_IMAGE` | `versions.yml` | pinned images; set only to deviate here |
| `ZULIP_SECRET_KEY`, `ZULIP_POSTGRES_PASSWORD`, `ZULIP_RABBITMQ_PASSWORD`, `ZULIP_REDIS_PASSWORD`, `ZULIP_MEMCACHED_PASSWORD` | generated | first run only; the values in `.env` win afterwards (never rotated) |

## 3. What the stack looks like

```
/srv/zulip
├── .env                 secrets (mode 600) — broker passwords for compose
├── docker-compose.yml   rendered from templates/zulip/
├── secrets/             zulip__* files the Zulip entrypoint reads (mode 600)
├── data/                → /data in the app container (uploads, backups, certs)
├── postgres/            postgres 14 datadir (zulip/zulip-postgresql)
├── rabbitmq/  redis/    broker data (uid 999)
```

The Zulip container itself serves **plain HTTP on port 80** (`CERTIFICATES`
unset — the mode for running behind a TLS-terminating proxy). Behind Traefik
the task sets `TRUST_GATEWAY_IP=True` so client IPs are read from
`X-Forwarded-For`; in direct mode the port mapping is all there is.

Daily auto-backups of the *app container's own* internal dump directory run
by default (`AUTO_BACKUP_ENABLED=true`, `entrypoint.sh app:backup` into
`data/backups/`) — kwisatz's borg layer (§4) is what moves them off-box.

## 4. Backups and restore

```bash
setup-backup-client.sh --services ...,zulip   # or BACKUP_SERVICES=...
```

Per run, the borg wrapper:

1. runs `app:backup` inside the Zulip container (`pg_dump -Fc` of db `zulip`
   into `data/backups/backup-*.sql`) and copies the **newest** dump created by
   that invocation into the staging dir as `zulip-<ts>.dump` — the dump is the
   consistent restore point; the bind-mounted `postgres/` dir is archived too
   but is not safe to restore a live database from, and
2. archives the server identity (`.env` + `secrets/`) as
   `zulip-<ts>.identity.tar` (both are root-owned mode 600, borg alone would
   skip them).

Restore (DB only — **destructive**, the running Zulip drops its schema and
re-creates it):

```bash
sudo /usr/local/bin/borg-backup-<client> restore-db zulip
# or stage-free by hand:
sudo cp zulip-<ts>.dump /srv/zulip/data/backups/manual.sql
sudo docker compose -f /srv/zulip/docker-compose.yml --env-file /srv/zulip/.env \
  exec zulip /sbin/entrypoint.sh app:restore manual.sql
```

For an out-of-place restore (stack stopped), copy the dump into
`/srv/zulip/data/backups/` and run `docker compose run --rm zulip
/sbin/entrypoint.sh app:restore <file>`; on a NEW host, first extract the
identity tar, run `setup-zulip.sh` (it reuses the restored `.env`), then
restore.

## 5. Upgrades

- **Routine (minor) bumps:** Renovate updates `versions.yml` (the stack moves
  as a group); re-run `setup-zulip.sh` (or `docker compose ... pull &&
  up -d`) — the container runs pending migrations at start. Back up first.
- **Zulip major versions:** read the release's changelog/upgrade notes; the
  docker image supports stepping one major at a time. `zulip-postgres` is
  **HELD at major 14** — a postgres major is never an image bump; move it by
  dumping (`app:backup`), re-creating with the new image and `app:restore`
  (or a fresh stack + restore).
- Anything odd: `docker compose ... logs -f zulip` and
  `docker compose ... exec zulip less /var/log/zulip/errors.log`.

## 6. Troubleshooting

| Symptom | Cause / fix |
|---|---|
| HTTP **400** on every request | `Host` header ≠ `EXTERNAL_HOST`. Set `ZULIP_DOMAIN`/`ZULIP_EXTERNAL_HOST` and re-run, or browse via the exact name (with port when not 443) |
| Redirects jump to `localhost:8473` | `EXTERNAL_HOST` is still the direct-mode default; set the real name |
| Stack "starting" for many minutes | first boot migrates the database; the 300 s start-period is expected — watch `logs zulip` |
| `pg_dump`/migrations fail after a restore | postgres major mismatch — stay on 14 or do the documented major upgrade (§5) |
| Broker containers refuse auth | the secrets in `.env` and `secrets/` must match; re-run `setup-zulip.sh` (it re-materialises the files; it never rotates) |

## 7. Useful commands

```bash
# logs
sudo docker compose -f /srv/zulip/docker-compose.yml logs -f zulip
# manage.py (users, settings, debug)
sudo docker compose -f /srv/zulip/docker-compose.yml exec zulip \
  /sbin/entrypoint.sh app:managepy shell
# manual backup / restore
sudo docker compose -f /srv/zulip/docker-compose.yml exec zulip /sbin/entrypoint.sh app:backup
sudo docker compose -f /srv/zulip/docker-compose.yml exec zulip /sbin/entrypoint.sh app:restore <file>.sql
```
