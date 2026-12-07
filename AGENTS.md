# kwisatz

Automation scripts for installing and configuring a server or developer machine for LLM workflows and software development.

## Getting help

**ALWAYS** read `skills/kwisatz-assistant/SKILL.md` and follow its instructions when the user:
- asks for help, usage instructions, or how to use the repo
- asks to understand, explain, or describe the repository
- asks what services are available or which to install
- asks how to configure or set up a machine
- asks about the orchestrator, the `kwisatz` CLI, `deploy.py`, or `machine-config.yml`
- says anything like "help me", "what does this do", "show me", "guide me"

For any request about using, understanding, explaining, configuring, or setting up this repo — including the `kwisatz` CLI, `machine-config.yml`, or which services exist — read and follow `skills/kwisatz-assistant/SKILL.md`. Do not answer from your own knowledge.

## Core Facts

- entry point: the `kwisatz` CLI (`./kwisatz apply [target]`, `status`, `list`, `info`, `doctor`, `config`, `services`, `logs`, `run`, `commands --json`); it executes its targets **through** the pyinfra deploy `deploy.py` (`uv run pyinfra @local deploy.py -y -vvv [--data select=<name>]`), so there is one engine, not two. Running `tasks/<name>.sh` by hand stays the manual fallback
- installed mode: `uvx kwisatz` / `uv tool install kwisatz` run from the wheel's bundled payload with user files in `~/.config/kwisatz/` (`$KWISATZ_HOME`) and state in `~/.local/state/kwisatz/`; a sparse user `versions.yml` there overrides pins (`kwisatz versions`); tasks address user files with `kw_config_file`
- every upstream version a task installs is pinned in `versions.yml` and read with `kw_image` / `kw_version` / `kw_pin` (`lib/helpers.sh`) — never hard-code a version in `tasks/`; Renovate (`renovate.json`, `tasks/setup-renovate.sh`) proposes bumps, `utilities/check-versions.sh` lists what is outdated
- use `./kwisatz <cmd> --json` rather than scraping human output; the exit codes are a contract (`specification/features/kwisatz-cli/behaviors.md` §7)
- systemd-based unix deployments and docker-based deployments; setup scripts generate `docker-compose.yml` for each service
- `ufw` is the firewall on the target ubuntu server; `traefik` is the reverse proxy — integration examples: [setup-forgejo.sh](tasks/setup-forgejo.sh) and [setup-openwebui.sh](tasks/setup-openwebui.sh)
- service data directory: `/srv/<service-name>` (e.g. `/srv/forgejo`)
- terminology: `CONTEXT.md`; specifications: `specification/project` (project-wide) and `specification/features` (per feature)
- write implementation plans to `./docs/plans`, research to `./docs/research`, tickets to `./.tickets`
- prefer the `codegraph_explore` tool for searching the codebase
- keep `./AUTOMATIONS.md` up to date
- __this is a publicly hosted Open Source project, so keep local network/machine/environment specific details out of the commited codebase!__

## Implementation Instructions

### Development Workflow

- features/bugfixes are developed in feature branches using `git worktree`
- finished branches are merged to `develop`; `develop` -> `main` is merged manually by the user when cutting a release (tag mechanics below)

### Releases (tag-based)

A release is an **annotated tag `vX.Y.Z` on the tip of `main`**, pushed to both remotes
(`forgejo`, `github`). Two things record it and they must move together: the tag, and the
`VERSION` file at the repo root (`X.Y.Z`, no `v`, trailing newline — the same value the tag
carries). The tag is what the release *means*; `VERSION` is the human-readable copy that
survives a tarball, so the release commit writes both. Nothing at runtime reads it
(`kwisatz --version` prints `src/kwisatz/__init__.py`, not this file), and `VERSION` inside `tasks/*.sh` still pins *upstream*
component versions, not this repo — do not confuse the two. If the two ever disagree, the
tag wins and the `VERSION` line is the bug.

Semver for this repo: **MAJOR** = breaking `machine-config.yml` keys, removed/renamed
`tasks/` scripts, or a breaking change to the `kwisatz` CLI (commands, flags, `--json` envelope, exit codes); **MINOR** = new `tasks/` script or new config
option (backwards compatible); **PATCH** = fixes to existing scripts.

Semantics of the tag are the contract, not the number: `main` always points at what is
deployable, the tag names it.

Before releasing, `git fetch --all` and confirm `develop` contains what both remotes call
`main`:

```bash
git merge-base --is-ancestor forgejo/main develop && git merge-base --is-ancestor github/main develop
```

If that fails, `main` has commits `develop` does not — merge or rebase first instead of
pushing. A stale local `main` ref is the usual reason a release push is rejected; never use
`--force` to get around it.

Release checklist:

1. Green tree: lint everything touched (`shellcheck`, `yamllint`, `jq`, `hadolint`, `ruff`)
   and run the VM-based automation tests from `./tests/README.md` for the tasks you changed.
2. Release notes into `docs/releases/vX.Y.Z.md` (there is no `CHANGELOG.md`; these files *are*
   the changelog): `git log --no-merges --pretty='- %s (%ad)' --date=short <prev-tag>..develop > docs/releases/vX.Y.Z.md`,
   then hand-edit: lead with user-visible changes and config-key changes, drop noise.
   Write `X.Y.Z` to `VERSION` in the same commit, so the tagged tree carries both.
3. Move `main` to the release commit — `git branch -f main develop` (avoids churning the
   checked-out worktree) — then push: `git push forgejo main && git push github main`.
4. Tag and push it: `git tag -a vX.Y.Z -m "release vX.Y.Z"`, then
   `git push forgejo vX.Y.Z && git push github vX.Y.Z`. Annotated only, and never move a tag
   that is already on a remote — cut a new tag instead.
5. Optional, manual, user-run: `uv build && uv publish` from the tagged tree publishes the wheel
   (with the bundled payload) for `uvx kwisatz` / `uv tool install kwisatz`. The package version
   comes from `src/kwisatz/__init__.py`, so bump it together with `VERSION`.

kwisatz has released **v1.0.0**; `docs/releases/` starts there, and for the history before it
`git log` on `main` is the only record.

### Important skills

- always load the `karpathy-guidelines` skill when planning or implementing changes
- when the request concerns NetBird (the mesh VPN, the `netbird` CLI, routing peers,
  setup keys, self-hosting the server, or a peer that is connected but cannot reach a
  subnet), read `skills/netbird/SKILL.md` first and its `references/` for CLI and API
  details

### Linting

Lint every created or modified file: `.sh` -> `shellcheck`, `.yml` -> `yamllint`, `.json`/`.js` -> `jq`, `Dockerfile` -> `docker run --rm -i hadolint/hadolint < Dockerfile`, `.py` -> `ruff check` (fallback `python3 -m py_compile`).

### Testing

- automation tests run via the VM-based approach in ./tests/README.md
- never commit backwards-compatibility tests (e.g. diffing rendered output between two git versions): the suite asserts current behaviour only

### Common logic

- before writing or changing a script in `tasks/`, inspect `lib/` first and reuse what is already there

### bash Script Specifications

The detailed version of every rule below lives in `specification/project/conventions.md` — read it when touching that area.

#### Script Execution User

Non-root users run the scripts; the scripts use `sudo` for privileged operations.

#### Idempotency

Scripts must be re-runnable without destroying existing component data or configuration.

#### Configuration

Main options are environment variables with sensible defaults.

#### Help / Usage parameter

Keep the `--help` output of a modified script current with its implementation, parameters, and environment variables.

#### Re-run policy (converge by default)

Re-running a task script against an existing stack must converge it (re-render templates, reuse secrets, `docker compose up -d`, verify health) — see *Re-run policy: converge by default* in `specification/project/conventions.md`.

#### Configuration Paths

- services run as daemon/server or in docker containers: `/srv/<service-name>`
- host-side tools for the user: the tool's default directory under `$HOME`

#### Stack health verification

A script that starts a docker stack must prove it is up before reporting success: `wait_for_healthy` (from `lib/helpers.sh`) or an existing HTTP readiness poll after every `docker compose up -d`, bounded timeout, non-zero exit on failure — see *Stack health verification* in `specification/project/conventions.md`.

#### Templating

Put template files in the `templates/<component-name>` directory. Do NOT put inline templates into bash scripts unless explicitly required.

#### Secrets and templating

Secrets are never substituted into generated files: keep `${VAR}` literal in `templates/<component>/*` and resolve it at runtime from `/srv/<service>/.env` (mode 600) via `docker compose --env-file` or `env_file:`. Read every secret back from that `.env` before generating a new value, so re-runs never rotate credentials a persisted volume depends on. Non-secret layout values (ports, paths, host names, network names) may be `envsubst`ed. Render as the invoking user into a `mktemp` file and install with `sudo install -m 600`, never `sudo envsubst`. Full rule with examples: *Secrets and templating* in `specification/project/conventions.md`; shared helpers `env_file_get` / `env_file_write` in `lib/helpers.sh`.
