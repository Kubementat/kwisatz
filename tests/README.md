# Tests

| Layer | Command | Cost | What it proves |
|---|---|---|---|
| Static analysis | `shellcheck <file>` · `uv run ruff check src tests deploy.py` | seconds | the script parses and has no lint findings |
| Repo guards | `tests/lint.sh` | ~1 s | template hardening + the orchestrator's config contract |
| Unit / CLI / conformance | `uv run pytest` | ~12 s | the CLI: planning, `--json`, exit codes, and that `kwisatz apply` and `deploy.py` agree |
| Coverage (opt-in) | `bash tests/coverage.sh` | ~40 s | which module the suite cannot reach — including the CLI's own `cli.py`, which a normal `pytest --cov` reports as 0 % |
| Integration + idempotency | `tests/run-vm-tests.sh` | 15–30 min | every enabled script really provisions a clean Ubuntu VM, and re-running it converges |

New here? The same content as a 20-slide walkthrough (Reveal.js, no build step):
[`docs/presentations/running-the-test-suite.html`](../docs/presentations/running-the-test-suite.html)
— open it directly, or `python3 -m http.server -d docs/presentations 8000`.

## Run everything, in order

```console
tests/install-git-hooks.sh                       # once per clone: lint on every commit
shellcheck tasks/<changed>.sh                     # the file you touched
uv run ruff check src tests deploy.py             # the python side
tests/lint.sh                                     # repo guards (~1 s)
uv run pytest                                     # unit + CLI + conformance (~12 s)
tests/run-vm-tests.sh                             # the full default suite (15–30 min)
tests/run-vm-tests.sh --scripts setup-docker,setup-traefik   # just what you changed
```

## Coverage (opt-in, not a gate)

```console
bash tests/coverage.sh                    # unit suite, then the per-module report
bash tests/coverage.sh --fail-under 80    # the same, failing below the bar
bash tests/coverage.sh tests/unit/test_plan.py
```

Every CLI test spawns a subprocess, so `pytest --cov` on its own reports `cli.py 0 %`: the parent
process never executes it, and the number tells you nothing. This script layers `coverage` on the
project venv with `uv run --with coverage` (nothing is added to `pyproject.toml`/`uv.lock`, and
lint never needs PyPI), and `tests/coverage/sitecustomize.py` starts it inside every child
python. `run_cli()` forwards `COVERAGE_PROCESS_START` for that, and `KWISATZ_COVERAGE_SITE` keeps
the trigger directory out of the task scripts' `PYTHONPATH` — `test_conformance.py` asserts a task
environment with none in it, so the leak is caught rather than assumed.

It is not wired into `tests/lint.sh` on purpose: the run needs `coverage` fetched at run time, and
the pre-commit gate must not depend on the network. What the report is good for is spotting an
unreachable module; the exit codes and documents are proved by the subprocess tests, and no line
count substitutes for those. The measured numbers and the verdict are in
[`docs/research/2026-10-23-kwisatz-cli-coverage.md`](../docs/research/2026-10-23-kwisatz-cli-coverage.md).

## Integration helpers

### `tests/integration/gufo-legacy-compat.sh`

The **compatibility oracle** for the Gufo unification. A refactor that claims
"the legacy stacks render exactly what they rendered before" has to answer that
without `/srv`, without the network, and without trusting its own new code to
agree with itself. This renders one stack into a scratch layout and collects the
three artifacts the claim is made of:

1. `bash <dir>/gufo-prepare.sh --list-files` — the weight file list
2. the complete `docker run … serve llm …` argv, read out of the `docker` stub
   the wrapper is forced to exec (`GUFO_DRY_RUN` is a feature of the *newer*
   wrapper only, so using it would not be like-for-like)
3. the merged `models.yml` entry, with the scratch root normalised out

Everything else is pinned off, by the harness and not by the task: the cache is a
stub tree (`gufo-cache-stub.sh`), Hugging Face is a local `http.server` on
127.0.0.1, `/srv/llama-swap` is told to live elsewhere, the smoke call answers
200 and records its path, and `STRIX_ALLOW_UNTUNED=1` skips only the
box-dependent hardware probe — nothing about a stack's own gate is relaxed, and
the stub records which env it saw so that stays checkable. Both trees are
arguments; the legacy side is a worktree of a tag, created once.

```console
git worktree add /tmp/gufo-legacy v2.0.0
bash tests/integration/gufo-legacy-compat.sh --tree /tmp/gufo-legacy \
  --script tasks/setup-gufo-strix-halo-qwen38-27b.sh --scratch /tmp/gufo-27b-old --cache
bash tests/integration/gufo-legacy-compat.sh --tree . \
  --script tasks/setup-gufo-strix-halo-qwen38-27b.sh --scratch /tmp/gufo-27b-new --cache
diff -u /tmp/gufo-27b-old/artifacts.txt /tmp/gufo-27b-new/artifacts.txt
```

The output states what it did **not** run — no downloads, no llama-swap sync, no
health probe, no smoke — because that list is part of what the comparison
licenses.

## Pre-commit lint gate

Install it once per clone (it is versioned in the repo, not in `.git/hooks`):

```console
$ tests/install-git-hooks.sh          # sets core.hooksPath = tests/git-hooks
tests/install-git-hooks.sh --status    # what git currently uses
tests/install-git-hooks.sh --uninstall
```

[`git-hooks/pre-commit`](git-hooks/pre-commit) blocks a commit unless the linting
above passes for the **staged** content — `.sh`/bash-shebang files via shellcheck,
`.yml`/`.yaml` via `yamllint -d relaxed`, `.json` via `jq`, `.js` via `node --check`,
`.py` via ruff, `Dockerfile*` via hadolint ([`../.hadolint.yaml`](../.hadolint.yaml),
docker image when there is no binary) — plus `tests/lint.sh` on every commit.
A file with further unstaged edits is linted from `git show :<path>`, so fixing a
file without staging the fix does not get it through. A missing linter fails the
commit (a gate that skips when `shellcheck` is absent is no gate); hadolint only warns,
because its image is a network pull. Bypass deliberately and say so in review:
`KWISATZ_PRECOMMIT_SKIP=1 git commit …`.

---

# VM-Based Integration Test Suite

One-command, VM-based integration and idempotency tests for the setup
scripts in [`tasks/`](../tasks/). This implements the integration-test plan
from
[`specification/project/test-strategy.md`](../specification/project/test-strategy.md):
a fresh Ubuntu VM is spun up with
[virt-runner](https://github.com/Kubementat/virt-runner), the repository is
copied to it, every enabled script from the test config is run **twice**
(first run = integration, second run = idempotency), the VM is destroyed,
and a Markdown test report is produced.

```console
$ tests/run-vm-tests.sh
...
==============================================
VM TEST SUITE: PASS (21/21 test cases)
Report:  tests/reports/vmtest-20260827-143219/report.md
==============================================
```

## What Is Tested

For **every enabled script** in the test config
([`machine-config.test.yml`](machine-config.test.yml)):

| Phase | Meaning | Pass condition |
|---|---|---|
| **precheck** | `./kwisatz status --config <test-config>` — the entry point must be able to read the config on the VM | exit 0 |
| **integration** | First run of the target on a **clean** VM (with its configured env vars and args, in config order) | exit 0 |
| **idempotency** | Second run of the same target on the **same** (now provisioned) VM | exit 0 |

### Ways to run a case (`--mode`)

| Mode | What one test case is | Use it for |
|---|---|---|
| `cli` (default) | `./kwisatz apply <target>`, which starts a pyinfra deploy of the copied checkout (`deploy.py -y -vvv --data select=<target>`) | the command an operator or an agent uses — the entry point, the target resolution, the config `env:`/`args:`, `INTERACTIVE=false` and `/dev/null` stdin are all under test |
| `script` | `sudo -u <vm-user> env … ./tasks/<name>.sh <args>`, i.e. the script directly | bisecting: when a case fails in `cli` mode, re-run it with `--mode script` to tell a script bug from a dispatch bug |
| `uvx` | `uvx --from <wheel> kwisatz apply <target>` — the host builds the wheel and copies **only the wheel**, no checkout; the precheck is `kwisatz init` + `status` | installed mode as a `uvx` user meets it |
| `tool` | the precheck runs `uv tool install <wheel>`, `kwisatz init`, `status`; each case is `~/.local/bin/kwisatz apply <target>` | installed mode as a `uv tool install` user meets it |

In `script` mode the runner resolves the entry point and the config's env/args itself (yq +
jq), which is exactly why it is the fallback and not the default: that code path is a
re-implementation of `deploy.py`'s, not `deploy.py`.

So a suite of N scripts produces 2·N + 1 test cases. Scripts run in the
order they appear in the test config (order matters: `setup-basics` first,
`setup-docker` before `setup-traefik`, …). A failing script does **not**
stop the run — every configured script is tested and the report lists all
failures.

### Default script set

The default test config enables a fast, safe, non-interactive subset:

| Script | Why it is in the default set |
|---|---|
| `setup-basics` | Needed first (git, yq, jq, nvm/node, …); fast enough |
| `setup-agent-sandbox` | bwrap prerequisites, fast |
| `configure-firewall` | UFW on a fresh VM (with `SSHD_PORT: "22"`, see below) |
| `setup-docker` | Core dependency for docker-based services |
| `setup-sshd` | sshd hardening (with `SSHD_PORT: "22"`) |
| `setup-fail2ban` | systemd service, fast (with `SSHD_PORT: "22"`) |
| `setup-pi` | npm-based (needs node from `setup-basics`) |
| `setup-ai-agent-skills` | skills + agent profiles clone, fast |
| `setup-traefik` | docker-based, needs `setup-docker`; skips cleanly on re-run |

Heavy build/GPU/container-farm scripts (`setup-llama-cpp`, `setup-vllm`,
`setup-monitoring`, `setup-nextcloud`, …) are **not** in the default set.
They can be tested ad hoc with `--scripts` (see below) and usually need a
bigger VM (`--ram`, `--disk`) and a larger `--timeout`.

### Installed mode (`--mode uvx` / `--mode tool`)

`tests/run-vm-tests.sh --mode uvx` and `--mode tool` run the same default set, twice each, from a wheel built
on the host — the VM never sees a checkout, so a task that still reaches for repo-relative state fails here.
Run both before a release that touches packaging, `src/kwisatz/repo.py` or `lib/helpers.sh`. The no-VM part
(wheel contents, init, status, versions, doctor in a tmp HOME) is covered by `tests/unit/test_payload.py` and
`tests/unit/test_installed_mode.py`.

## Setting Up the Test Prerequisites

The test suite requires the [virt-runner](https://github.com/Kubementat/virt-runner) CLI tool
and its host prerequisites (KVM, libvirt, storage pools). You can set everything up
automatically with the `setup-virt-runner.sh` task:

```console
# Automated setup (clones virt-runner, installs prerequisites, installs the CLI tool)
./tasks/setup-virt-runner.sh
```

This script:
1. Clones the virt-runner repository (default: https://github.com/Kubementat/virt-runner.git)
2. Runs `install-prerequisites.sh` to set up KVM, libvirt, storage pools, and user permissions
3. Installs virt-runner as a uv tool
4. Verifies the installation

### Manual Setup (Alternative)

If you prefer to set up the prerequisites manually:

```console
# Clone the virt-runner repository
git clone https://github.com/Kubementat/virt-runner.git ~/dev/os_projects/virt-runner
cd ~/dev/os_projects/virt-runner

# Install host prerequisites (KVM, libvirt, pools, user permissions)
./install-prerequisites.sh

# Install virt-runner as a uv tool
uv tool install .

# Verify the installation
virt-runner list
```

### Prerequisites (host)

- Ubuntu host with **KVM** (`/dev/kvm`) and **libvirt**, where the user can
  run `virsh` **without sudo**.
- An **active `vm-pool`** storage pool and the **active `default` NAT
  network** (dnsmasq, `192.168.122.0/24`) — the same prerequisites as
  virt-runner.
- The **`virt-runner` CLI** (e.g. installed via `uv tool install .` in the
  virt-runner repo, or run through a wrapper), so that the configured command
  resolves on `PATH` — see the virt-runner README. The single `virt-runner`
  entrypoint (`create` / `destroy` / `list`, all with `--json`) replaces the
  former `vm-create` / `vm-destroy` scripts. Override the command with
  `VIRT_RUNNER`.
- A public SSH key to inject into the VM
  (default `~/.ssh/id_ed25519.pub`, override with `VM_SSH_KEY`).
- `scp`, `virsh` in `PATH`.
- `yq` and `jq` in the host `PATH` (needed for `--scripts` config
  generation and for ordering the report; without them the report falls
  back to alphabetical order).

> **yq note:** the pipeline works with both mikefarah `yq` and the Python
> `yq` (jq wrapper) that Ubuntu ships — all queries are plain
> jq-compatible filters, so no special yq flavor is required on the host
> **or** on the VM.

### Quick start

```console
# Full default suite (10 scripts × 2 phases + precheck, ~15-30 min):
tests/run-vm-tests.sh

# Only a subset of scripts (comma-separated list):
tests/run-vm-tests.sh --scripts setup-docker,setup-traefik

# Installed mode from a freshly built wheel, no checkout on the VM:
tests/run-vm-tests.sh --mode uvx
tests/run-vm-tests.sh --mode tool

# The same cases without the CLI in the loop, to tell a script bug from a dispatch bug:
tests/run-vm-tests.sh --scripts setup-docker,setup-traefik --mode script

# Keep the VM afterwards for debugging:
tests/run-vm-tests.sh --keep-vm

# Bigger VM for heavier scripts, longer per-script timeout:
tests/run-vm-tests.sh --scripts setup-llama-cpp --ram 8 --disk 60 --timeout 120

# Different Ubuntu release / VM user:
tests/run-vm-tests.sh --release noble --user ubuntu

# A custom test config:
tests/run-vm-tests.sh --config /path/to/my-test-config.yml
```

Typical wall-clock time: VM creation 1–3 min (the ~820 MiB cloud image is
cached by virt-runner after the first download), then the test phase
dominates. The full default suite takes roughly 15–30 minutes on the
default 4 GiB / 2 vCPU VM.

### CLI reference

```
tests/run-vm-tests.sh [OPTIONS]

  --name NAME        VM name (default: mas-vmtest-<YYYYmmdd-HHMMSS>)
  --scripts A,B,C    Test only these scripts (comma-separated; overrides
                     the enabled set in the test config, env/args for each
                     script are still taken from the test config)
  --mode MODE        cli (default) = ./kwisatz apply <target>; script = run the
                     task script directly; uvx | tool = installed mode from a
                     freshly built wheel (see "Ways to run a case")
  --config FILE      Test config file (default: tests/machine-config.test.yml)
  --release REL      Ubuntu release codename (default: resolute)
  --ram GB           VM RAM in GiB (default: 4)
  --vcpu N           VM vCPU count (default: 2)
  --disk GB          VM disk in GiB (default: 30)
  --user USER        VM user name (default: ubuntu)
  --timeout MIN      Per-script timeout on the VM (default: 30)
  --keep-vm          Do not destroy the VM after the run (debugging)
  -h, --help         Show help
```

| Environment variable | Meaning | Default |
|---|---|---|
| `VIRT_RUNNER` | Command to invoke virt-runner (must resolve on `PATH`) | `virt-runner` |
| `VM_SSH_KEY` | Public SSH key injected into the VM | `$HOME/.ssh/id_ed25519.pub` |

### Exit codes

| Code | Meaning |
|---|---|
| 0 | All test cases passed (precheck + both phases for every script) |
| 1 | One or more test cases failed, **or** the pipeline itself failed (VM creation, copy, …) |
| 2 | Usage error (unknown option) |

## Workflow: How the Tests Are Run

```mermaid
flowchart TD
    A(["tests/run-vm-tests.sh"]) --> B{"Preflight<br/>virt-runner CLI + jq exist ·<br/>libvirt reachable ·<br/>test config exists ·<br/>SSH key exists"}
    B -- "fail" --> XF["exit 1 (no VM created)"]
    B -- "ok" --> C{"--scripts given?"}
    C -- "yes" --> C1["Generate modified config:<br/>disable all, re-enable listed scripts<br/>(env/args preserved from test config)"]
    C -- "no" --> D
    C1 --> D["1 · virt-runner create --json: fresh Ubuntu VM<br/>(mas-vmtest-&lt;ts&gt;, cached cloud image,<br/>isolated SSH known_hosts)"]
    D -- "create failed" --> D1{"domain exists + IP assigned?"}
    D1 -- "no" --> D4["remove half-created VM (if any)"]
    D1 -- "yes" --> D2["Recovery: wait up to 5 min<br/>more for SSH (slow boot)"]
    D2 -- "SSH up" --> E
    D2 -- "still down" --> D4
    D4 --> X1["exit 1 + create.json kept in report dir"]
    D -- "IP acquired + SSH verified" --> E["2 · scp: repo → VM:<br/>/home/&lt;user&gt;/kwisatz<br/>+ test config → /tmp/test-config.yml"]
    E -- "scp/ssh failed" --> XC["trap: virt-runner destroy · exit 1"]
    E --> F["3 · Bootstrap on VM:<br/>sudo apt install yq jq<br/>+ install uv"]
    F --> G["4 · Remote runner (single SSH session):<br/>tests/remote/run-tests.sh"]
    G --> G1["Precheck:<br/>./kwisatz status --config ..."]
    G1 --> G2["Phase 1 — integration:<br/>each script once, clean VM,<br/>with configured env + args,<br/>config order, per-script timeout"]
    G2 --> G3["Phase 2 — idempotency:<br/>each script a second time<br/>(must not error)"]
    G3 --> G4["results.jsonl + per-script logs + meta.json<br/>(failures do NOT stop the run)"]
    G4 --> H["5 · Fetch artifacts:<br/>/tmp/vmtest → report dir"]
    H --> I["6 · Render report.md<br/>(table: script × phase, PASS/FAIL/TIMEOUT,<br/>durations, verdict, artifact links)"]
    I --> J{"--keep-vm?"}
    J -- "no" --> K["7 · virt-runner destroy: destroy + undefine<br/>+ delete disk volume<br/>(also runs from EXIT trap on early failure)"]
    J -- "yes" --> L["Keep VM; print ssh command<br/>+ manual teardown command"]
    K --> M{"all test cases rc=0?"}
    L --> M
    M -- "yes" --> OK(["exit 0 · SUITE: PASS"])
    M -- "no" --> NO(["exit 1 · SUITE: FAIL + failed cases listed"])
```

Step by step:

1. **Preflight.** Fails fast if the `virt-runner` command or `jq` is missing,
   libvirt is unreachable, the test config or the SSH key cannot be found.
   No VM is created on failure.
   If `--scripts` was given, a modified config is generated in the report
   directory (all scripts disabled, the listed ones enabled again; env/args
   for scripts that already exist in the test config are preserved, unknown
   scripts are added with empty env/args).
2. **VM creation.** `virt-runner create --json` downloads (once, then
   cached) the Ubuntu cloud image, creates the domain in `vm-pool` on the
   `default` NAT network, boots it with cloud-init (SSH key + cloud user
   injected), waits for the DHCP lease and **verifies a real SSH
   round-trip** before reporting success. stdout is a single JSON document
   (also on failure, where `error.code`/`error.message` explain the abort
   and already-created resources are still reported); the harness parses
   the IP from `.vm.ip`. If virt-runner's own 90 s SSH window expires
   (slow first boot), the harness retries SSH for up to 5 more minutes
   before giving up.
3. **Copy.** The whole repository is copied with `scp -r` to
   `/home/<user>/kwisatz` on the VM (including `tasks/`, `lib/`, `templates/`,
   `src/kwisatz/`, `kwisatz`, `deploy.py`), plus the active test config to
   `/tmp/test-config.yml` (also covers generated/custom configs outside the
   repo).
4. **Bootstrap.** `sudo apt-get install -y yq jq curl` on the VM (idempotent, a
   few seconds) — the remote runner needs `yq`/`jq` to read the config in `script` mode — and
   `uv` installed to `/usr/local/bin` (`./kwisatz` needs it on the `PATH` of a non-login ssh
   session; the first `uv run` builds the checkout's `.venv` and pulls pyinfra into it).
5. **Remote test run.** The in-VM runner
   ([`remote/run-tests.sh`](remote/run-tests.sh)) executes, in **config
   order**:
   1. the **precheck** (`./kwisatz status --config <config>`, in both modes — the CLI is the
      only entry point, and script mode differs only in what it runs afterwards),
   2. **phase `integration`** — every enabled target once,
   3. **phase `idempotency`** — every enabled target a second time.

   Each case runs as the VM user (which has passwordless sudo; the task
   scripts use `sudo` internally) under `sudo -u <vm-user> timeout
   --kill-after=60 <N>m` — in `cli` mode that is `./kwisatz apply <target> --config <config>
   --timeout <N*60>`, so the env, the args and the entry point come from the test config and
   `deploy.py` and are not spelled out again here. The `sudo -u` wrapper re-initializes the user's
   supplementary groups from the group database for every test case: the
   runner is a single long-lived SSH session, so group changes made by
   earlier cases (setup-docker's `usermod -aG docker`) would otherwise stay
   invisible until the next login and break every later unprivileged docker
   call. The runner's `SSH_CONNECTION`/`SSH_CLIENT` are passed through so
   the session-port guards (configure-firewall, setup-sshd) keep working. Each test
   case produces:
   - a log file: `/tmp/vmtest/logs/<phase>-<script>.log`
     (plus the precheck's own `precheck-<mode>-status.log`),
   - one JSON line in `/tmp/vmtest/results.jsonl`:
     `{"script": ..., "phase": ..., "rc": ..., "duration_s": ..., "log": ...}`.

   A failing script never stops the run — the loop continues so the report
   shows the full matrix. `meta.json` records the guest hostname/OS/kernel.
   Result codes: `0` = pass, `124` = per-script timeout, `125` = script
   missing on disk, anything else = the script's own exit code.

   Each enabled key resolves the way `deploy.py` does: `tasks/<name>.sh` first, then
   `tasks/<name>.py` (run with the project venv's python, the one the precheck's
   `uv run` created). So a Python task such as `sync-models` is covered by this suite
   exactly like a shell task — same two phases, same env/args, same timeout.
6. **Fetch + report.** `/tmp/vmtest` is fetched back and rendered into
   `report.md` (see below).
7. **Teardown.** `virt-runner destroy` destroys the domain, undefines it
   and deletes its `<name>_vda.qcow2` volume from `vm-pool`. This runs both
   at the end of a normal run **and** from an `EXIT` trap, so early failures
   (scp, bootstrap, …) never leak a VM. `--keep-vm` skips destruction and
   prints the SSH command plus the manual teardown command.

## Reports & Artifacts

Every run creates `tests/reports/vmtest-<timestamp>/` (git-ignored):

```
tests/reports/vmtest-<ts>/
├── report.md               ← the test report (start here)
├── create.json             ← virt-runner create output (single JSON document)
├── create-stderr.log       ← stderr of the create call
├── scp.log                 ← repo copy output
├── bootstrap.log           ← apt bootstrap output on the VM
├── runner.log              ← remote runner console output
├── destroy.json            ← virt-runner destroy output (single JSON document)
├── destroy-stderr.log      ← stderr of the destroy call
├── config.generated.yml    ← only when --scripts was used
├── ssh_config / ssh-known-hosts / vmhome-bin/   ← isolated SSH plumbing
└── vmtest/
    ├── results.jsonl       ← machine-readable results (one object per test case)
    ├── meta.json           ← guest hostname, OS, kernel, date
    └── logs/
        ├── precheck-<mode>-status.log
        ├── integration-<script>.log
        └── idempotency-<script>.log
```

`report.md` contains the run metadata (host, repo commit, VM name/IP/size,
guest OS, config, timeout), a **script × phase** result table
(`PASS (Ns)` / `FAIL (rc=N, Ns)` / `TIMEOUT (Mm)`), the precheck result,
the overall **PASS/FAIL verdict** with a list of failed cases, and links to
all artifacts. Failed scripts' logs live in `vmtest/logs/` — the last lines
of each failing script are also echoed to the console output.

For a failed script, check the corresponding log, e.g.:

```console
tests/reports/vmtest-<ts>/vmtest/logs/integration-setup-traefik.log
```

With `--keep-vm` you can additionally log into the VM directly
(`ssh <user>@<ip>`) and reproduce a script manually.

## Test Configuration

[`machine-config.test.yml`](machine-config.test.yml) follows the same
schema as `machine-config.yml` (`enabled`, `description`, `env`, `args` per
script). Only **fast, safe, non-interactive** scripts belong in the default
set. Two rules to keep in mind when editing:

1. **Keep `SSHD_PORT: "22"` on `configure-firewall`, `setup-sshd` and
   `setup-fail2ban`.** The harness reaches the VM on port 22. The scripts'
   default (`2224`) would move sshd / firewall the harness connection and
   lock the run out of the VM mid-suite. (If you ever change the port, the
   harness would have to follow it.)
2. **Order matters.** `setup-basics` first (git/yq/jq/node), `setup-docker`
   before any docker-based service (e.g. `setup-traefik`).

When adding a **new** script to the set: make sure it is non-interactive
without a TTY, safe to run on a clean VM with the default VM user, and — if
it ships containers — that its re-run (phase 2) either skips cleanly or is
genuinely idempotent (the default set only contains scripts that satisfy
this).

`--scripts a,b,c` does **not** edit the test config; it generates a
one-off modified config for that run. Scripts listed there keep the
env/args from the test config; scripts not present in the test config are
added with **empty** env/args — for SSH-port-related scripts that means
their defaults apply, so prefer adding such scripts to the test config
itself.

## Safety & Design Notes

- **Only the run's own VM is ever touched.** The VM is named
  `mas-vmtest-<timestamp>` (matches virt-runner's name regex, never collides
  with pre-existing domains such as `setup-test-vm`). Teardown only
  destroys/undefines that exact domain and deletes its
  `<name>_vda.qcow2` volume.
- **No VM leaks on failure.** `virt-runner destroy` runs from an `EXIT`
  trap whenever the VM was created. A half-created VM (create failed after
  domain creation) is removed explicitly.
- **Isolated SSH host keys.** The libvirt NAT network re-assigns
  `192.168.122.0/24` addresses, so the user's `~/.ssh/known_hosts`
  frequently contains **stale entries** for IPs that now belong to a fresh
  VM — and `StrictHostKeyChecking=accept-new` never overrides a conflicting
  entry. All harness SSH/SCP traffic therefore uses a per-run
  `UserKnownHostsFile` (via a per-run SSH config passed with `-F`), and
  `virt-runner create`'s *internal* SSH verification is wrapped with a one-shot
  `ssh` shim on `PATH` that pins the same isolated file (ssh(1) on this
  platform ignores `SSH_CONFIG` and the `$HOME` env var, so a wrapper is
  the reliable route). The user's `known_hosts` is never modified.
- **Non-interactive by design.** All SSH uses `BatchMode=yes` plus
  `ServerAliveInterval`, so a dead VM cannot hang the pipeline; a dead VM
  fails fast and is torn down.
- **Restarting sshd on the VM is safe.** Ubuntu's `ssh.service` uses
  `KillMode=process`, so `setup-sshd`'s `systemctl restart ssh` does not
  kill the harness' own session (session child processes survive).
- **Continuation on failure.** The remote runner never stops at a failing
  script; you get the complete pass/fail matrix in one run.
- **yq-flavor agnostic.** All config queries are plain jq-compatible
  filters, so the pipeline works with mikefarah `yq` *and* the Python `yq`
  (jq wrapper) that Ubuntu's apt provides — on the host and on the VM.

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `virt-runner create failed` + `no DHCP lease after 120s` | libvirt network or disk problem — check `virsh net-info default`, `virsh pool-info vm-pool`, and the report's `create.json` (`error.code`/`error.message`). |
| `virt-runner create timed out waiting for SSH` followed by failure | The guest needs more than 90 s + 5 min (very small VM / slow image). Increase `--ram`/`--vcpu`; inspect the console with `virsh console <name>` **before** the run tears down — use `--keep-vm` if you need the VM afterwards. |
| `could not parse VM IP` | virt-runner JSON contract changed — check `create.json` in the report dir. |
| Script `FAIL (rc=125)` | Neither `tasks/<name>.sh` nor `tasks/<name>.py` exists (typo in the config or `--scripts` list). |
| Script `TIMEOUT` | Raise `--timeout` for heavy scripts (e.g. `setup-llama-cpp` builds can take a long time). |
| `scp to VM failed` | VM crashed during copy — the trap destroyed it; re-run. |
| Harness seems to lose the VM mid-run | The guest OOM'd or a script crashed the box. Re-run with `--keep-vm` and a bigger `--ram`, then `ssh` in; check `dmesg`/`/var/log/syslog` on the VM. |
| `yq is required for --scripts` | Install `yq`/`jq` on the host (only needed for `--scripts` and report ordering). |
| A script locks the harness out of the VM | Almost always an SSH-port mismatch — see the `SSHD_PORT: "22"` rule above. Re-run; the trap destroys the orphaned VM automatically. |

## Relationship to the Rest of the Repo

- The test config is a regular `machine-config.yml`-schema file, so
  `./kwisatz status|apply --config tests/machine-config.test.yml` also works on
  the VM (the precheck exercises `status`), which is how the suite itself is reproducible by
  hand inside a kept VM.
- Static analysis (ShellCheck) remains the first quality gate and is
  independent of this suite — see
  [`specification/project/test-strategy.md`](../specification/project/test-strategy.md).
  So is [`lint.sh`](lint.sh): its guards cover templates **and** the orchestrator's config
  contract — both example configs must parse through the CLI (`./kwisatz apply --dry-run`), and
  every example key must name a real `tasks/<name>.sh`/`.py`. Those are the two things this suite structurally
  cannot see, because the harness feeds the precheck its own test config and reads
  env/args with jq's null-tolerant `// []`.
- The VM tooling itself (`virt-runner create/destroy/list`, image caching,
  cloud-init) lives in the separate virt-runner project; this suite is a
  consumer of its `--json` CLI contract.
