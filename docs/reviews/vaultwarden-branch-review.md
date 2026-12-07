# Code Review — feat/vaultwarden

Date: 2026-11-23
Branch: `feat/vaultwarden` (remote: `forgejo/feat/vaultwarden`)
Commit: `0e668ac` (single commit) · Merge base: `782f047` (current `develop`)
Scope: 6 files, +895 lines (`tasks/setup-vaultwarden.sh`, `templates/vaultwarden/{docker-compose.direct,docker-compose.traefik}.yml`, `versions.yml`, `machine-config.yml.example`, `AUTOMATIONS.md`)
Reviewer: reviewer role (static + live verification)

Notes on method: read the diff, then verified the runtime claims against the pinned image (`vaultwarden/server:1.37.5`, pulled by me): the `hash` subcommand invocation, an empty-`DOMAIN=` `.env` (the direct-mode default), the env_file single-quote handling, and the config-validation crash path. Unit suite and repo lint guards were run in an isolated worktree.

## Verdict

**Do not merge as-is.** The branch is a genuinely well-shaped addition — house layout (task + templates + pin + example entry), clean lint, byte-stable `.env`, private-file ownership, converge-by-default — but the two headline defaults are broken:

1. **Fresh direct-mode installs never come up.** The script writes `DOMAIN=` (empty) into the `.env`; Vaultwarden 1.37.5 rejects the empty string at config validation (`"DOMAIN variable needs to contain the protocol"`), crashes, and the wait gate exits 1.
2. **The argon2-hashing path can never succeed.** `hash_admin_token` invokes `docker run --rm [--entrypoint /vaultwarden] <image> hash <plaintext>` — but `vaultwarden hash` is an interactive two-prompt command that accepts no positional password. Both invocation forms fail with 100% probability, so the generated admin token is **never** hashed; a plaintext token is stored in `.env` on every fresh install, no plaintext is printed, and the recovery hint printed in the fallback uses the same broken command.

Both failures are loud (the default path exits 1 via the wait gate), but they mean the task's two advertised hardened defaults — "DOMAIN works out of the box" and "argon2 hash at rest" — do not exist in practice, and every fresh install ends with a non-functional stack. Fix these before merge. After the fixes, this is mergeable after re-verification of a fresh install (direct + Traefik) — ideally via the VM suite.

---

## Findings

### 1. Architecture & Architectural Impact

No architectural objections to the shape of the change: one task + one template dir + one `versions.yml` entry + an `example` block + an `AUTOMATIONS.md` entry, same pattern as `setup-planka`/`setup-postiz`/`setup-netbird`.

| # | Severity | Blast radius | File:line | Finding | Recommendation |
|---|---|---|---|---|---|
| A1 | **Major** | All fresh installs | `tasks/setup-vaultwarden.sh:464-470`, `:513` | `DOMAIN_VALUE` is rebuilt from env vars on every run and never read back from `.env`. In direct mode it is written as an empty string, which crashes the container (see B1); in Traefik mode a plain re-run with no env vars also *re-renders the compose file in direct mode* — the Traefik compose file is overwritten, the container re-created on `0.0.0.0:8087` with plain HTTP, and `vault.example.com` stops routing. The header/docs claim a plain re-run "reuses every stored value" — only `SIGNUPS_ALLOWED`/`INVITATIONS_ALLOWED`/`SHOW_PASSWORD_HINT`/`ADMIN_TOKEN`/`SMTP_*` are reused; layout values are not. | Persist the layout config (domain, mode, port, network) alongside the `.env` (or in the `.env` itself) and restore it on re-runs — otherwise a plain `./setup-vaultwarden.sh` silently converts a TLS stack into a plain-HTTP one. Also do not re-render the compose file when nothing changed (or write the layout into the file once and leave it alone). |
| A2 | Minor | Whole repo | `AUTOMATIONS.md:415-417` | The entry sits in the "Project Management & Collaboration" section, but Vaultwarden is a security/secrets service. `skills/kwisatz-assistant/SKILL.md:326` task table also has no vaultwarden entry. | Move the entry to a security/inventory section; add vaultwarden to the skill task table. |

### 2. Simplicity & Minimalism

| # | Severity | Blast radius | File:line | Finding | Recommendation |
|---|---|---|---|---|---|
| S1 | **Major** | Every fresh install | `tasks/setup-vaultwarden.sh:299-307` | `hash_admin_token` is dead code presented as the primary security path: both "invocation forms" contain a positional password that `vaultwarden hash` ignores, and rpassword's `/dev/tty` prompt fails in a container without a TTY. The comment (`:290-297`) documents the failure modes in detail ("do not simplify it") — the complexity is defensive theater around an invocation that cannot succeed. Total cost: a permanently-failing call-out plus misleading docs. | Delete the hash attempt (and the dead second invocation) and state plainly what happens: (a) store plaintext + print it once (honest), or (b) hash with the `argon2` CLI (the wiki's documented alternative — `apt-get install argon2`), or (c) interactive `docker run --rm -it … /vaultwarden hash` with the operator. Then make the summary print the plaintext in the hash-failed path too (see S1-related). |

### 3. Implementation Details & Functionality

| # | Severity | Blast radius | File:line | Finding | Recommendation |
|---|---|---|---|---|---|
| I1 | **Blocker** | All fresh direct-mode installs (the default) | `tasks/setup-vaultwarden.sh:464-470`, `:513`, `templates/vaultwarden/docker-compose.direct.yml` + `versions.yml` (pin `vaultwarden:1.37.5`) | **Direct mode writes `DOMAIN=` (empty).** Vaultwarden 1.37.5 validates every config var at startup and rejects empty `DOMAIN` ("DOMAIN variable needs to contain the protocol (http, https)"), crash-loops; `wait_for_healthy` fails and the task exits 1. Verified live: minimal compose + `.env` with `DOMAIN=` → container exits at startup; the same `.env` with the line removed → starts healthy (`/alive` 200). The direct-mode default is thus broken end-to-end; AUTOMATIONS.md oversells it. | Omit the `DOMAIN=` line in direct mode (let the config default `http://localhost` apply), or write a valid value (e.g. `http://localhost:${HOST_PORT}`). |
| I2 | **Blocker** | All fresh installs | `tasks/setup-vaultwarden.sh:299-307` | **The argon2-hash path can never succeed.** `vaultwarden hash` is interactive ("Password:" / "Confirm Password:", read via `rpassword`); it takes **no positional password argument**. Verified live: both documented forms fail with exit 101 (panic: `/dev/tty` unavailable) in a fresh `docker run`, in a `-i` pipe, and in this container without a TTY. The script therefore stores the generated token **in plaintext** in `.env` on every fresh install, contrary to the header comment (`:11-19`), `AUTOMATIONS.md` ("stored as an argon2 hash", "plaintext is printed once"), the usage text (`:150-154`) and the summary block (`:767-769`). Worse, the plaintext is never printed anywhere in the failure path (only the "plaintext in .env" note), so a fresh operator cannot recover the admin token without reading `.env` — and the recovery hint (`:498`) uses the same broken command. The dead second invocation is also asymmetric: `docker run --rm IMG /vaultwarden hash <pw>` overrides the CMD rather than the entrypoint, which is a different mechanism than the first — both fail. | Pick one route and implement it honestly: hash via the `argon2` CLI (wiki alternative), or run the interactive hash flow and accept it blocks (this is what upstream does), or store plaintext and (a) print the token once at summary time, (b) say so in the header/`AUTOMATIONS.md`. Delete the fictional two-form fallback. |
| I3 | Major | Fresh + re-runs | `tasks/setup-vaultwarden.sh:513-528` | **SMTP settings are written independently** — a user who sets `SMTP_HOST` without `SMTP_FROM` (or a partial group) produces an invalid vaultwarden config ("Both SMTP_HOST and SMTP_FROM need to be set" — verified), crash-looping the container with a non-obvious failure. | Validate the SMTP group before writing the `.env` (all-or-nothing), or write the group in one guard. |
| I4 | Minor | Re-runs | `tasks/setup-vaultwarden.sh:513-528` | `DOMAIN` is written empty in direct mode and never reused on re-runs (see A1) — the .env is documented as "the source of truth" but layout values are not in it. | Persist the layout (domain, mode, port, network, `VAULTWARDEN_TRAEFIK`) in the `.env` or sibling file. |
| I5 | Minor | Direct-mode deployments | `templates/vaultwarden/docker-compose.direct.yml:8-9` | Direct mode publishes `${HOST_PORT}:80` on all interfaces (`0.0.0.0`) with plain HTTP, then opens 8087 in UFW — the exact scenario the script's own header warns against. House style (`setup-planka` et al.) does the same, but for a password-manager admin plane a loopback bind or a loud runtime warning is warranted. | Bind `127.0.0.1:${HOST_PORT}:80` or emit a loud warning at deploy time. |
| I6 | Nit | All | `templates/vaultwarden/docker-compose.direct.yml:24` (+traefik variant) | The custom healthcheck pins `curl http://localhost:80/alive`, which ignores a `DOMAIN` with a base path; upstream's own `/healthcheck.sh` handles base path + TLS. Also replaces the image's HEALTHCHECK needlessly — the image's own is a reasonable gate. | Let the image's own HEALTHCHECK stand, or keep the custom one and document that `DOMAIN` cannot contain a path. |
| I7 | Nit | All | `tasks/setup-vaultwarden.sh:299-307` | The broken dead code in `hash_admin_token` also poisons maintenance: the fallback "plain form" form of `docker run IMG /vaultwarden hash <pw>` is documented as the same mechanism as `--entrypoint /vaultwarden IMG hash <pw>` but is not — it overrides the CMD (which is `/start.sh`) rather than the entrypoint. | Once the hash path is fixed (or removed), the comment can go. |

### 4. Test Coverage

| # | Severity | Blast radius | File:line | Finding | Recommendation |
|---|---|---|---|---|---|
| T1 | **Major** | Whole task | `tasks/setup-vaultwarden.sh` (no changes in `tests/` — no VM entry, no `machine-config.test.yml` fixture) | No test coverage for any of the three flows (fresh direct, fresh Traefik, re-run). The two blockers above are exactly what a VM test (`tests/run-vm-tests.sh --scripts setup-vaultwarden`) or even a `--check` dry-run would have caught on the first run. | Before merge: at minimum a VM run for direct + Traefik mode; add a `machine-config.test.yml` ad-hoc entry (like `setup-planka`, `setup-postiz`); add `vaultwarden` to `tests/README.md`'s suite table if appropriate. |
| T2 | Minor | Future maintenance | `AUTOMATIONS.md` / skills | The docs claim argon2 storage + plaintext printed once; no test pins that contract, so the mismatch can drift silently forever. | Assert the summary contract (prints plaintext or an honest "not stored" note) in whatever test is added. |

Positive note: shellcheck is clean, yamllint shows no new findings (the `machine-config.yml.example` line-length noise is pre-existing), `tests/lint.sh` passes, and the 253-test unit suite passes in an isolated worktree of `0e668ac`.

### 5. Credential Leakage

No findings. The `.env` is written mode 600 owned by the invoking user; the `.bak` backup preserves that mode; `docker-compose.yml` contains no secrets; no secrets appear in `git log -p` of the branch; no test fixtures/examples contain real tokens (the `'my-token'` examples are obviously fake); the admin token digest check hashes only (`sha256sum`, never prints). One *non-leakage* note: the plaintext admin token is deliberately stored in `.env` (mode 600) in the failure path — that's a design consequence of I2, not a repo leak, but it is the reason I2 is rated a blocker.

### 6. Generalization & Machine-Specific Assumptions

No findings of consequence. `/srv/vaultwarden` default, `sudo`-as-invoking-user model, GNU coreutils (`stat -c`, `sha256sum`, `mktemp`), and Traefik/Network preconditions are all the documented house assumptions — nothing vaultwarden-specific that would break on a different machine. `openssl rand -base64 32` is portable. One caveat: the subprocess probe `hash_admin_token` invokes an image-side CLI whose behavior is version-dependent (interactive vs. positional argument) — that is an upstream contract, not an assumption about this machine.

### 7. Risk & Blast Radius

| # | Severity | Blast radius | Finding |
|---|---|---|---|
| R1 | **Blocker** | Every fresh direct-mode install (the default path) + every `kwisatz apply` for this task | I1 — default path crashes at the health gate; nothing works; stack never appears. |
| R2 | **Blocker** | Every fresh install (security posture) | I2 — plaintext `ADMIN_TOKEN` stored at rest; documented argon2 storage never happens; plaintext never shown to the operator; docs/summary claim otherwise. |
| R3 | Major | Re-run of a live Traefik install | A1 — plain re-run re-renders the compose file in direct mode: TLS/routing lost, password manager re-exposed on plain HTTP on all interfaces. |
| R4 | Minor | Re-runs | I3 — partial SMTP group → container crash-loop with a non-obvious failure. |
| R5 | Nit | Direct-mode deployments | I5 — public unencrypted admin plane (house-style pattern, but questionable for a password manager). |

Irreversibility: none — no migrations/schema/wire format. `vw-data/` (if created) is preserved across re-runs, and the `.bak` file preserves the old `.env`. The one data-loss-adjacent hazard is the plain-re-run topology flip (R3), which does not destroy data but changes how the vault is served.

---

## Summary

**Do not merge as-is. Merge after fixes.**

Two blockers (empty `DOMAIN` crash; argon2-hash dead path) must be fixed and a fresh direct-mode install + a fresh Traefik install verified before merge. A test fixture/VM entry (T1) should land with the fix so both stay caught. Everything else (compose re-render semantics, skill/docs placement, SMTP group validation, healthcheck, loopback bind, `.bak` mode) is follow-up work.

The code is otherwise well-architected for the house style, the `.env` quoting/ownership model is correct and verified, and the lint/unit gates are green — it is a good task with two defaults that need to be made honest before it can ship.
