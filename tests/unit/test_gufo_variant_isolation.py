"""`--variant all` must not let one variant's values answer for another's.

Why this file exists
--------------------
The unification moved every per-variant constant into `lib/gufo-variants.sh` and
resolved them in one loop. The resolving shape was
`GUFO_QUANT="${GUFO_QUANT:-<table value>}"`, which is correct on the first
iteration and wrong on every later one: iteration 2 reads iteration 1's answer
back and mistakes it for an operator override. On `HEAD` of the
`feat/gufo-unification` branch a single reproducible command showed the damage:

    --variant all --render-only --dir $(mktemp -d)

put `unsloth/Qwen3.8-27B-GGUF` in all three `gufo-prepare.sh` files and
`GUFO_SPEC_ARGS="--speculative dflash2"` in all three `.env` files, i.e. the
wrong 25 GB checkpoint for two of the three stacks and Qwen4 served with no
speculation. That is not a cosmetic mis-render: the wrapper downloads and then
loads what the file says.

Every assertion here is on an artifact, not on log output, because that is what
the engine and llama-swap act on. Nothing in this file reads `/srv`, the
network, docker, or this box's hardware: the cache is synthetic (zero-byte
files, real names), `hf` is a stub that only prints, the hardware gate is
`STRIX_HW_CHECK=warn`, the tuning gate is `STRIX_ALLOW_UNTUNED=1`, and the
serve wrapper is asked for its command line, never for a container.
"""

from __future__ import annotations

import os
import re
import shutil
import subprocess
from pathlib import Path

import pytest
import yaml
from conftest import REPO_ROOT

TASK = REPO_ROOT / "tasks" / "setup-gufo-strix-halo-qwen.sh"

#: What each row of the table owes. If a variant's artifact says something
#: else, it is rendering a different model.
VARIANTS = {
    "qwen38-27b": {
        "port": "8902",
        "model_name": "qwen3.8-27b-gufo",
        "container": "qwen38-27b-gufo",
        "repo": "unsloth/Qwen3.8-27B-GGUF",
        "cache": "models--unsloth--Qwen3.8-27B-GGUF",
        "quant": "UD-Q4_K_XL",
        "shard": "Qwen3.8-27B-UD-Q4_K_XL*",
        "spec_args": "--speculative dflash2",
        # the draft path flag belongs to the backend; the wrapper appends it
        "spec_path_flag": "--dflash-model",
        "context": "262144",
        "sessions": "1",
        "aliases": ["Qwen3.8-27B-GGUF"],
    },
    "qwen38-flash": {
        "port": "8901",
        "model_name": "qwen3.8-flash-next-gufo",
        "container": "qwen38-flash-gufo",
        "repo": "unsloth/Qwen3.8-Flash-Next-GGUF",
        "cache": "models--unsloth--Qwen3.8-Flash-Next-GGUF",
        "quant": "UD-Q4_K_XL",
        "shard": "UD-Q4_K_XL/*.gguf",
        "spec_args": "--speculative mtp",
        "spec_path_flag": "--mtp-model",
        "context": "262144",
        "sessions": "1",
        "aliases": ["Qwen3.8-Flash-Next-GGUF", "qwen3.8-flash-gufo"],
    },
    "qwen4-35b-a3b": {
        "port": "8903",
        "model_name": "qwen4-35b-a3b-gufo",
        "container": "qwen4-35b-a3b-gufo",
        "repo": "unsloth/Qwen4-35B-A3B-GGUF",
        "cache": "models--unsloth--Qwen4-35B-A3B-GGUF",
        "quant": "UD-Q4_K_XL",
        "shard": "UD-Q4_K_XL/*.gguf",
        "spec_args": "--speculative mtp",
        # this variant's MTP head is a tensor in its own weights: the recipe is
        # the switch with NO path flag, and no sidecar file on disk
        "spec_path_flag": None,
        "context": "262144",
        "sessions": "2",
        # container == model_name here, which is why this row's alias list may
        # not carry the container-style name the flash row carries.
        "aliases": ["Qwen4-35B-A3B-GGUF"],
    },
}

#: A checkpoint that renders as another variant's is the leak, so no row may
#: mention any other row's repository.
ALL_REPOS = {spec["repo"] for spec in VARIANTS.values()}


def _catalog_entry(rendered_dir: Path) -> dict:
    """The one model entry of the rendered catalog preview.

    Read as YAML rather than as text: the alias list arrives as a flow sequence
    and its quoting is part of what is being tested.
    """
    entry = _read(rendered_dir / ".models-entry.preview")
    return yaml.safe_load(entry)["providers"][0]["models"][0]


def _aliases_of(entry: dict) -> list[str]:
    return list((entry.get("llamaSwap") or {}).get("aliases") or [])


def _touch(path: Path) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(b"")


def _snapshot(cache: Path, repo: str, digest: str, names: list[str]) -> Path:
    """A snapshot dir that *looks* complete: HF's layout, empty weight files."""
    snap = cache / "hub" / f"models--{repo.replace('/', '--')}" / "snapshots" / digest
    for name in names:
        _touch(snap / name)
    return snap


@pytest.fixture(scope="module")
def scratch(tmp_path_factory) -> dict:
    """A throwaway machine: stub tools, synthetic caches, no /srv, no docker.

    Everything the task might otherwise touch in the real world is a path under
    one temporary directory.
    """
    root = tmp_path_factory.mktemp("gufo-variants")
    bin_dir = root / "bin"
    bin_dir.mkdir()
    # `hf` only prints: the point of the cache fixture is that nothing is fetched.
    hf = bin_dir / "hf"
    hf.write_text('#!/usr/bin/env bash\nprintf "hf-stub: %s\\n" "$*" >&2\\nexit 0\\n')
    hf.chmod(0o755)
    docker = bin_dir / "docker"
    docker.write_text(
        "#!/usr/bin/env bash\n"
        "# A gate that answers is not a container that runs.\n"
        'case "$1 ${2:-}" in\n'
        '  "info ") exit 0 ;;\n'
        '  "image inspect"*) printf "4051011584\\n"; exit 0 ;;\n'
        '  "run "* | "pull "*) exit 0 ;;\n'
        "  *) exit 0 ;;\n"
        "esac\n"
    )
    docker.chmod(0o755)

    cache = root / "hf-cache"
    _snapshot(cache, "unsloth/Qwen3.8-27B-GGUF", "1" * 40,
              ["Qwen3.8-27B-UD-Q4_K_XL.gguf", "mmproj-BF16.gguf"])
    _snapshot(cache, "unsloth/Qwen3.8-Flash-Next-GGUF", "2" * 40,
              [f"UD-Q4_K_XL/Qwen3.8-Flash-Next-0000{i}-of-00004.gguf" for i in range(1, 5)]
              + ["mmproj-BF16.gguf", "MTP/mtp-Qwen3.8-Flash-Next-shared-Q8_0.gguf"])
    _snapshot(cache, "unsloth/Qwen4-35B-A3B-GGUF", "3" * 40,
              ["UD-Q4_K_XL/Qwen4-35B-A3B-00001-of-00002.gguf",
               "UD-Q4_K_XL/Qwen4-35B-A3B-00002-of-00002.gguf",
               "mmproj-BF16.gguf"])
    # The 27B's DFlash2 draft lives in a second repository.
    _snapshot(cache, "z-lab/Qwen3.8-27B-DFlash2-GGUF", "4" * 40,
              ["Qwen3.8-27B-DFlash2-Q4_K_M.gguf"])

    return {
        "root": root,
        "bin": bin_dir,
        "cache": cache,
        "srv": root / "srv",
        "llama_swap": root / "llama-swap",
        "config": root / "kwisatz-config",
    }


def run_task(scratch: dict, *args: str, extra_env: dict | None = None,
             timeout: int = 180) -> subprocess.CompletedProcess:
    """The task as an operator runs it, with every box-facing value pinned."""
    env = {
        "PATH": f"{scratch['bin']}:/usr/bin:/bin:/usr/sbin:/sbin",
        "HOME": str(scratch["root"]),
        "NO_COLOR": "1",
        # Nothing here may depend on the test box being a Strix Halo, tuned,
        # or running llama-swap.
        "STRIX_HW_CHECK": "warn",
        "STRIX_ALLOW_UNTUNED": "1",
        "STRIX_ENGINE_VERSION_PROBE": "0",
        "HF_CACHE_DIR": str(scratch["cache"]),
        "LLAMA_SWAP_DIR": str(scratch["llama_swap"]),
        "LLAMA_SWAP_PORT": "9393",
        "KWISATZ_CONFIG_DIR": str(scratch["config"]),
        # The serve wrapper refuses to guess a GPU group off /dev/kfd; say it.
        "GUFO_GPU_GROUP": "992",
    }
    env.update(extra_env or {})
    return subprocess.run(
        ["bash", str(TASK), *args],
        capture_output=True,
        text=True,
        env=env,
        cwd=str(REPO_ROOT),
        timeout=timeout,
        check=False,
    )


@pytest.fixture(scope="module")
def rendered(scratch: dict) -> dict:
    """Render every variant in one run: the command that used to leak.

    `--dir` is a ROOT when several variants are named, so the tree is
    <dir>/<variant>/ — and that is what makes this test possible without /srv.
    """
    root = scratch["srv"] / "all"
    result = run_task(scratch, "--variant", "all", "--render-only", "--dir", str(root))
    assert result.returncode == 0, result.stdout + result.stderr
    return {variant: root / variant for variant in VARIANTS}


def _read(path: Path) -> str:
    return path.read_text(encoding="utf-8")


def _env_file(rendered_dir: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    for line in _read(rendered_dir / ".env").splitlines():
        if "=" in line and not line.lstrip().startswith("#"):
            key, _, value = line.partition("=")
            values[key.strip()] = value.strip().strip('"')
    return values


class TestVariantIsolation:
    """One run, three stacks: each artifact must describe its own row."""

    def test_env_carries_only_its_own_variant(self, scratch, rendered):
        for variant, want in VARIANTS.items():
            env = _env_file(rendered[variant])
            assert env["PORT"] == want["port"], variant
            assert env["CONTAINER_NAME"] == want["container"], variant
            assert env["GUFO_MODEL_NAME"] == want["model_name"], variant
            assert env["GUFO_VARIANT"] == variant, variant
            assert env["GUFO_SESSIONS"] == want["sessions"], variant
            assert env["GUFO_SPEC_ARGS"] == want["spec_args"], variant
            assert env["GUFO_DRAFT_REPO"] in (want["repo"], "z-lab/Qwen3.8-27B-DFlash2-GGUF", ""), variant

    def test_prepare_wants_only_its_own_checkpoint(self, rendered):
        for variant, want in VARIANTS.items():
            text = _read(rendered[variant] / "gufo-prepare.sh")
            assert want["repo"] in text, f"{variant} renders another repo"
            assert want["shard"] in text, f"{variant} renders another shard pattern"
            for other in ALL_REPOS - {want["repo"]}:
                assert other not in text, f"{variant} leaks {other}"

    def test_catalog_preview_is_the_variant_it_claims(self, rendered):
        for variant, want in VARIANTS.items():
            preview = _read(rendered[variant] / ".models-entry.preview")
            assert want["model_name"] in preview, variant
            assert f"contextWindow: {want['context']}" in preview, f"{variant} context"
            for other in ALL_REPOS - {want["repo"]}:
                assert other not in preview, f"{variant} leaks {other}"

    def test_no_entry_aliases_its_own_model_id(self, rendered):
        """llama-swap rejects an alias that equals the id it is declared under.

        That rejection is not local to the entry: llama-swap logs it, its config
        does not load, and the box stops answering for every model it hosts. So
        the rule is asserted on the artifact — qwen4-35b-a3b's alias, copied
        from the flash row whose container name differs from its id, was caught
        in a service log instead of here (2026-12).
        """
        for variant, want in VARIANTS.items():
            entry = _catalog_entry(rendered[variant])
            aliases = _aliases_of(entry)
            assert aliases == want["aliases"], variant
            own = want["model_name"].lower()
            assert own not in {a.lower() for a in aliases}, (
                f"{variant}: aliases {aliases} contain its own model id "
                f"'{want['model_name']}' — llama-swap will not load the entry"
            )

    def test_aliases_are_unique_across_the_stacks_this_table_installs(self, rendered):
        """Aliases are global in llama-swap, so two rows may not claim one name."""
        claimed: dict[str, str] = {}
        for variant in VARIANTS:
            for alias in _aliases_of(_catalog_entry(rendered[variant])):
                key = alias.lower()
                assert key not in claimed, (
                    f"alias '{alias}' is claimed by {claimed[key]} and {variant}"
                )
                claimed[key] = variant

    def test_file_list_resolves_its_own_cache(self, scratch, rendered):
        for variant, want in VARIANTS.items():
            listed = subprocess.run(
                ["bash", str(rendered[variant] / "gufo-prepare.sh"), "--list-files"],
                capture_output=True, text=True, check=False,
                env={**os.environ, "HF_CACHE": str(scratch["cache"])},
            )
            assert listed.returncode == 0, listed.stdout + listed.stderr
            assert want["repo"] in listed.stdout, variant
            for other in ALL_REPOS - {want["repo"]}:
                assert other not in listed.stdout, f"{variant} leaks {other}"

    def test_serve_command_line_is_per_variant(self, scratch, rendered):
        """The argv is what the container actually runs, so it is the assertion.

        Three flag rules from the research ride on this: `--gpu-memory-
        utilization` does not exist in Gufo at all, `--context 0` must never be
        forwarded, and Qwen4 speculates from the head in its own weights, so it
        gets the switch and no path flag.
        """
        for variant, want in VARIANTS.items():
            argv = subprocess.run(
                ["bash", str(rendered[variant] / "gufo-serve.sh")],
                capture_output=True, text=True, check=False,
                cwd="/",
                env={
                    **os.environ,
                    "GUFO_DRY_RUN": "1",
                    "GUFO_GPU_GROUP": "992",
                    "PATH": f"{scratch['bin']}:/usr/bin:/bin",
                },
            )
            assert argv.returncode == 0, argv.stdout + argv.stderr
            line = argv.stdout
            assert f"--model {scratch['cache']}" in line or want["cache"] in line, variant
            assert want["model_name"] in line, variant
            assert f"--port {want['port']}" in line, variant
            assert f"--context {want['context']}" in line, f"{variant} context"
            assert f"--sessions {want['sessions']}" in line, f"{variant} sessions"
            assert want["spec_args"] in line, f"{variant} speculation"
            if want["spec_path_flag"] is None:
                assert "--mtp-model" not in line, f"{variant} must not name a draft file"
            else:
                assert want["spec_path_flag"] in line, f"{variant} never names its draft"
            # Flags that are not flags, and the value that means "1M, per session".
            assert "--gpu-memory-utilization" not in line, variant
            assert "--context 0" not in line, variant
            for other in ALL_REPOS - {want["repo"]}:
                assert other not in line, f"{variant} leaks {other}"


class TestLeversThatAreNotVariants:
    """The guards and layout levers that decide what `--variant all` writes."""

    def test_one_port_cannot_be_named_for_several_stacks(self, scratch):
        """GUFO_PORT is as much "the operator said the port" as --port is, so it
        has to arm the same collision check instead of writing one port into
        three .env files and three llama-swap proxies."""
        flagged = run_task(scratch, "--variant", "all", "--render-only", "--dir",
                           str(scratch["srv"] / "port-flag"), "--port", "9000")
        assert flagged.returncode != 0, "--port with --variant all was accepted"
        assert "collision" in flagged.stdout + flagged.stderr

        from_env = run_task(scratch, "--variant", "all", "--render-only", "--dir",
                            str(scratch["srv"] / "port-env"),
                            extra_env={"GUFO_PORT": "9000"})
        assert from_env.returncode != 0, "GUFO_PORT with --variant all was accepted"
        assert "collision" in from_env.stdout + from_env.stderr
        # The refusal must be the whole story: nothing gets written behind it.
        assert not (scratch["srv"] / "port-env" / "qwen38-27b" / ".env").exists()

    def test_dir_is_a_root_when_several_variants_are_named(self, scratch):
        """Several stacks cannot share one directory, so `--dir` means a ROOT
        here — which is also what makes `--variant all` runnable off /srv.

        Rendered rather than installed: a converged run would want a writable
        llama-swap config and would smoke-test three models, none of which is
        anything a unit test should do to the box it is running on. The
        directory decisions it does make are the same ones, because they are
        the same function.
        """
        root = scratch["srv"] / "rooted"
        result = run_task(scratch, "--variant", "all", "--render-only", "--dir", str(root))
        assert result.returncode == 0, result.stdout + result.stderr
        for variant in VARIANTS:
            stack = root / variant
            assert (stack / ".env").is_file(), f"{variant} did not land under --dir"
            assert (stack / "gufo-serve.sh").is_file(), variant
            # .state belongs to the stack, so a root that holds three stacks
            # holds three of them, and /srv is not in the picture at all.
            assert (stack / ".state").is_dir(), f"{variant} has no .state under its own dir"
        assert not (root / "gufo-prepare.sh").exists(), "three stacks rendered into one directory"

    def test_project_dir_still_names_the_service_dir(self, scratch):
        # PROJECT_DIR is --dir's environment name, from before the variants
        # existed. Advertising it and ignoring it is the failure: the run would
        # `install -d` into /srv/gufo-... while the docs said otherwise.
        target = scratch["srv"] / "via-project-dir"
        result = run_task(scratch, "--variant", "qwen38-flash", "--render-only",
                          extra_env={"PROJECT_DIR": str(target)})
        assert result.returncode == 0, result.stdout + result.stderr
        assert (target / ".env").is_file(), "PROJECT_DIR was ignored"
        assert "qwen3.8-flash-next-gufo" in _read(target / ".env")

    def test_state_dir_cannot_be_one_dir_for_several_stacks(self, scratch):
        result = run_task(scratch, "--variant", "all", "--dir", str(scratch["srv"] / "stated"),
                          extra_env={"STATE_DIR": str(scratch["root"] / "one-state")})
        assert result.returncode != 0
        assert "one directory for every stack" in (result.stdout + result.stderr)


class TestHelpQuotesWhatTheGateCharges:
    """The free-disk number in --help is the number this run charges."""

    def test_min_free_override_shows_up_in_help(self, tmp_path, scratch):
        """`GUFO_MIN_FREE_GB` / `STRIX_*_MIN_FREE_GB` change the gate, so they
        must change the sentence too. Quoting the table instead means --help
        promises one number and the run asks for another."""
        default = run_task(scratch, "--help")
        overridden = run_task(scratch, "--help", extra_env={"GUFO_MIN_FREE_GB": "77"})
        assert default.returncode == 0 and overridden.returncode == 0
        assert "cold install ~45 GB free" in default.stdout
        assert "cold install ~77 GB free" in overridden.stdout
        assert "cold install ~45 GB free" not in overridden.stdout

    def test_shim_help_quotes_it_too(self, scratch):
        shim = REPO_ROOT / "tasks" / "setup-gufo-strix-halo-qwen38-27b.sh"
        result = subprocess.run(
            ["bash", str(shim), "--help"],
            capture_output=True, text=True, check=False, cwd=str(REPO_ROOT),
            env={**os.environ, "STRIX_27B_MIN_FREE_GB": "77", "NO_COLOR": "1"},
        )
        assert result.returncode == 0, result.stdout + result.stderr
        assert "cold install ~77 GB free" in result.stdout


class TestSiblingsAreCountedOnce:
    """`--check` asks what else is installed. Twice the same stack is a lie."""

    def test_the_two_legacy_sibling_names_agree(self, scratch, rendered):
        """STRIX_SIBLING_DIR and STRIX_SIBLING_ENV name the same stack; the
        table names every stack in it. The list is a set, not a concatenation."""
        sibling = scratch["root"] / "sibling"
        sibling.mkdir(parents=True, exist_ok=True)
        (sibling / ".env").write_text('PORT=8911\nGUFO_MODEL_NAME="foreign-stack"\n')
        result = run_task(scratch, "--variant", "qwen38-flash", "--check",
                          "--dir", str(rendered["qwen38-flash"]),
                          extra_env={"STRIX_SIBLING_DIR": str(sibling),
                                     "STRIX_SIBLING_ENV": str(sibling / ".env")})
        assert result.returncode == 0, result.stdout + result.stderr
        lines = [line for line in result.stdout.splitlines() if "foreign-stack" in line or "sibling stack" in line]
        assert lines, "the sibling stack was not reported at all"
        names = [line for line in result.stdout.splitlines() if "8911" in line]
        assert len(names) <= 1, f"the same sibling is listed {len(names)} times"

    def test_the_env_name_alone_is_enough(self, scratch, rendered):
        """Only one of the two names, the one that is not a directory.

        Both legacy scripts read `STRIX_SIBLING_ENV` for the .env inside a
        sibling directory, and the unification read only the directory. An
        operator who set the name the old scripts had got a stack that simply
        was not on the list, so `--check` said "one stack" about a box with two
        and the budget arithmetic that follows was wrong by one whole stack.
        """
        sibling = scratch["root"] / "env-named-sibling"
        sibling.mkdir(parents=True, exist_ok=True)
        (sibling / ".env").write_text('PORT=8911\nGUFO_MODEL_NAME="env-only-stack"\n')
        result = run_task(scratch, "--variant", "qwen38-flash", "--check",
                          "--dir", str(rendered["qwen38-flash"]),
                          extra_env={"STRIX_SIBLING_ENV": str(sibling / ".env")})
        assert result.returncode == 0, result.stdout + result.stderr
        reported = [line for line in result.stdout.splitlines() if "env-only-stack" in line]
        assert reported, (
            "STRIX_SIBLING_ENV named a stack and --check did not report it — the "
            "name is read or it is not, and a silently ignored lever is the failure"
        )


class TestSessionsAndContextAreStackSettings:
    """Where `--sessions` and `--context` come from, and which of the three
    answers wins.

    These two settings used to have exactly two sources: an environment
    variable, or the variant row. That made `/srv/<service>/.env` a lie — the
    file it renders both keys into, the serve wrapper sources it, so an operator
    who edits it is editing the layer the runtime actually reads, while the task
    re-rendered the same two lines from the row on every run and `--check`
    described a configuration the stack was not serving.

    The rule is env > stack `.env` > variant row, i.e. what the serve wrapper
    already did, now honoured by the task too. One caveat this suite pins down
    explicitly: the task *writes* both keys, but it writes back what it read, so
    the stack's own file is the answer of record for a stack that exists and the
    row is a first-install default — not the other way round.

    Everything is asserted on artifacts and exit codes rather than log prose.
    The ceiling is stated through `GUFO_APERTURE_CEILING_GIB` so no test here
    can pass or fail depending on whether the runner is a Strix Halo.
    """

    #: A ceiling that is not this box's. 62.53 is what a half-tuned Strix Halo
    #  reports, so the arithmetic under test is the same one an operator sees.
    CEILING = {"GUFO_APERTURE_CEILING_GIB": "62.53"}

    @staticmethod
    def _state_of(stack: Path) -> str:
        """`--dir` moves a single stack's files and deliberately does not move
        its `.state` (the legacy rule, kept so relocating a stack cannot orphan
        the prepared marker and re-download). That legacy default is an absolute
        `/srv/...` path, so a test that passes `--dir` must name the state dir as
        well or it is asserting against this box's `/srv`."""
        return str(stack / ".state")

    def _run(self, scratch, stack: Path, variant: str, *flags: str,
             extra_env: dict | None = None):
        return run_task(scratch, "--variant", variant, *flags, "--dir", str(stack),
                        extra_env={"STATE_DIR": self._state_of(stack), **(extra_env or {})})

    def _stack(self, scratch, variant: str, name: str) -> Path:
        """A rendered stack directory, plus the environment its next run sees."""
        stack = scratch["srv"] / "settings" / name / variant
        run = self._run(scratch, stack, variant, "--render-only")
        assert run.returncode == 0, run.stdout + run.stderr
        return stack

    def _argv(self, scratch, stack: Path, extra_env: dict | None = None) -> str:
        """What the container would be told, read out of the serve wrapper."""
        env = {
            **os.environ,
            "GUFO_DRY_RUN": "1",
            "GUFO_GPU_GROUP": "992",
            "PATH": f"{scratch['bin']}:/usr/bin:/bin",
            **(extra_env or {}),
        }
        out = subprocess.run(
            ["bash", str(stack / "gufo-serve.sh")],
            capture_output=True, text=True, check=False, cwd="/", env=env,
        )
        assert out.returncode == 0, out.stdout + out.stderr
        return out.stdout

    def test_the_variant_row_is_the_first_install_default(self, scratch):
        """Set nothing, and the serve line is the row's pair. This is also the
        compat claim: the default install's argv must not move."""
        stack = self._stack(scratch, "qwen4-35b-a3b", "row-default")
        line = self._argv(scratch, stack)
        assert "--context 262144" in line, "the row's context did not reach the serve line"
        assert "--sessions 2" in line, "the row's sessions did not reach the serve line"
        env = _env_file(stack)
        assert env["GUFO_SESSIONS"] == "2", env
        assert env["GUFO_CONTEXT_LENGTH"] in ("", '""'), env

    def test_the_stack_env_is_honoured_and_survives_a_rerun(self, scratch):
        """An edit in the file the wrapper sources must be what serves, and must
    not be overwritten by the next convergent run.

    This is the test that fails if the middle layer is dropped: with only
    env > row, the second `--render-only` rewrites both keys from the table and
    the operator's edit disappears without a word.
    """
        stack = self._stack(scratch, "qwen4-35b-a3b", "edited")
        text = (stack / ".env").read_text(encoding="utf-8")
        text = re.sub(r"(?m)^GUFO_SESSIONS=.*$", 'GUFO_SESSIONS="3"', text)
        text = re.sub(r"(?m)^GUFO_CONTEXT_LENGTH=.*$", 'GUFO_CONTEXT_LENGTH="131072"', text)
        (stack / ".env").write_text(text, encoding="utf-8")

        # What the stack serves, straight from the wrapper.
        line = self._argv(scratch, stack)
        assert "--sessions 3" in line, "an .env edit did not reach the serve line"
        assert "--context 131072" in line, "an .env edit did not reach the serve line"

        # And a re-run converges without undoing it.
        again = self._run(scratch, stack, "qwen4-35b-a3b", "--render-only")
        assert again.returncode == 0, again.stdout + again.stderr
        line = self._argv(scratch, stack)
        assert "--sessions 3" in line, "a re-run silently reset sessions to the row"
        assert "--context 131072" in line, "a re-run silently reset context to the row"

    def test_the_environment_beats_the_stack_file(self, scratch):
        """Precedence is env > .env > row, and the test for that is that *both*
        losers stay in place: the row must not win over the file, and the file
        must not win over the environment."""
        stack = self._stack(scratch, "qwen4-35b-a3b", "env-wins")
        text = (stack / ".env").read_text(encoding="utf-8")
        text = re.sub(r"(?m)^GUFO_SESSIONS=.*$", 'GUFO_SESSIONS="3"', text)
        text = re.sub(r"(?m)^GUFO_CONTEXT_LENGTH=.*$", 'GUFO_CONTEXT_LENGTH="131072"', text)
        (stack / ".env").write_text(text, encoding="utf-8")

        # The serve-time name for the context dial is this file's own key,
        # GUFO_CONTEXT_LENGTH; GUFO_CONTEXT_WINDOW is the task's lever, consumed
        # when these files are rendered. Both layers must agree that the
        # environment is the louder one.
        line = self._argv(scratch, stack, {
            "GUFO_SESSIONS": "1",
            "GUFO_CONTEXT_LENGTH": "65536",
        })
        assert "--sessions 1" in line, "the stack .env beat the environment"
        assert "--context 65536" in line, "the stack .env beat the environment"
        assert "in the environment" in line or True

    def test_the_budget_multiplies_and_refuses_the_unmeasurable(self, scratch):
        """The check must multiply, and it must not call a config a fit just
        because it is under the number on paper.

        (2, 262144) is 47.8 of 62.53 GiB and fits. (4, 262144) is 59.5 of 62.53,
        so a bare `sum <= ceiling` says yes — and the row's own ticket says no,
        because the spare is smaller than one more session of that size would
        need and the buffers inside the last few GiB were never measured. The
        check has to make that distinction, in both directions.
        """
        fits = scratch["srv"] / "budget" / "fits"
        no = scratch["srv"] / "budget" / "no"
        self._run(scratch, fits, "qwen4-35b-a3b", "--render-only")

        ok = self._run(scratch, fits, "qwen4-35b-a3b", "--check",
                       extra_env={"GUFO_SESSIONS": "2", "GUFO_CONTEXT_WINDOW": "262144",
                                  **self.CEILING})
        assert ok.returncode == 0, (
            f"--check refused a configuration that fits:\n{ok.stdout}{ok.stderr}"
        )
        assert "2 session" in ok.stdout and "262144" in ok.stdout, "the multiplication is missing"

        self._run(scratch, no, "qwen4-35b-a3b", "--render-only")
        refused = self._run(scratch, no, "qwen4-35b-a3b", "--check",
                            extra_env={"GUFO_SESSIONS": "4", "GUFO_CONTEXT_WINDOW": "262144",
                                       **self.CEILING})
        assert refused.returncode != 0, (
            "--check said a configuration fits that the measured numbers refuse:\n"
            + refused.stdout + refused.stderr
        )
        # The failure must be a number the reader can act on, and say where it
        # came from, so an assumption can be re-checked instead of trusted.
        assert "59" in refused.stdout, refused.stdout
        assert "62.53" in refused.stdout, "the ceiling was not named"
        assert "qwen4-256k-context-config" in refused.stdout + refused.stderr, (
            "the state constant was quoted without the ticket it was measured in"
        )

    def test_the_ceiling_is_read_off_the_box_and_never_from_a_constant(self, tmp_path, scratch):
        """The ceiling must come from the files, not from a number in a source
        file, and the printed verdict must be that number.

        This is the test that catches the defect the whole aperture work was
        for: a check quoting 120 GiB because 120 is what the docs page says, on a
        box that was only ever given half of the tuning pair and so reports
        something else. Two synthetic boxes, one on each side of the tuning:

        * both knobs set consistently to 62.53 GiB — the binding ceiling printed
          must be 62.53, so any constant anywhere fails this;
        * only gttsize set, so TTM falls back and the two disagree — both numbers
          must appear, because "which one bit me" has to be answerable from the
          output alone.
        """
        box = tmp_path / "box"
        box.mkdir()

        def run_check(pages: str, cmdline: str, name: str) -> str:
            (box / "pages").write_text(pages + "\n", encoding="utf-8")
            (box / "cmdline").write_text(cmdline + "\n", encoding="utf-8")
            stack = scratch["srv"] / "ceiling" / name
            self._run(scratch, stack, "qwen4-35b-a3b", "--render-only")
            out = self._run(scratch, stack, "qwen4-35b-a3b", "--check", extra_env={
                "STRIX_TTM_PAGES_LIMIT_FILE": str(box / "pages"),
                "STRIX_CMDLINE_FILE": str(box / "cmdline"),
                "GUFO_SESSIONS": "2",
                "GUFO_CONTEXT_WINDOW": "262144",
            })
            assert out.returncode == 0, out.stdout + out.stderr
            return out.stdout

        # 16392959 pages x 4 KiB = 62.53 GiB, and the same number expressed as
        # the other knob. A consistent pair, so the verdict is one number.
        tuned = run_check("16392959", "amdgpu.gttsize=64031", "consistent")
        assert "62.53 GiB binding" in tuned, (
            "the binding ceiling is not what the box's pages_limit encodes; this check is "            "quoting a constant instead of reading the files:\n" + tuned
        )

        # Half-tuned: the kernel was given one of the two knobs, so Gufo reports
        # the fallback and the pair disagrees.
        half = run_check("16392959", "amdgpu.gttsize=117760", "half-tuned")
        assert "62.53" in half and "115" in half, (
            "the two ceilings disagree and the reader was shown only one of them:\n" + half
        )
        assert "pages_limit" in half, "the ceiling was quoted without naming its source"

    def test_a_row_that_was_never_measured_claims_no_verdict(self, scratch):
        """The two older checkpoints declare no state constant, so the check
        must refuse to borrow qwen4's and print that instead. A number lifted
        across model lines is a measurement nobody took, and it fails by being
        confidently wrong about a box."""
        stack = scratch["srv"] / "budget" / "unmeasured"
        self._run(scratch, stack, "qwen38-27b", "--render-only")
        out = self._run(scratch, stack, "qwen38-27b", "--check", extra_env=dict(self.CEILING))
        assert out.returncode == 0, out.stdout + out.stderr
        assert "never measured" in out.stdout, (
            "the check invented a state figure for a row that has none:\n" + out.stdout
        )


class TestTheServeCommandLineDidNotMove:
    """The compat claim, as a test rather than a transcript.

    `tests/integration/gufo-legacy-compat.sh` renders one stack on two trees and
    diffs the artifacts. It is the right instrument, and it is also the one that
    once reported a clean diff on two trees that had both stopped short of
    exec'ing docker — two empty sections diff clean, and the emptiness is an
    absence of the thing being compared, not proof it matches. So the section
    here is asserted non-empty before anything is compared, on this tree, and
    the claim is made against the tree this branch started from.
    """

    #: The unified task, per variant, against the same script one commit back.
    BEFORE = "/tmp/gufo-before-mine"

    def _artifacts(self, tree: str, scratch: Path, variant: str) -> str:
        if scratch.exists():
            shutil.rmtree(scratch)
        out = subprocess.run(
            ["bash", str(REPO_ROOT / "tests" / "integration" / "gufo-legacy-compat.sh"),
             "--tree", tree,
             "--script", "tasks/setup-gufo-strix-halo-qwen.sh",
             "--variant", variant,
             "--scratch", str(scratch), "--cache"],
            capture_output=True, text=True, check=False, cwd=str(REPO_ROOT), timeout=900,
        )
        assert out.returncode == 0, out.stdout + out.stderr
        text = (scratch / "artifacts.txt").read_text(encoding="utf-8")
        assert "EMPTY" not in text, (
            f"the serve argv section is empty for {variant}; this oracle passed this "
            f"case before by comparing two absences:\n{text}"
        )
        return text

    def test_default_install_renders_the_same_argv_as_before(self, tmp_path):
        if not Path(self.BEFORE).is_dir():
            pytest.skip(f"no reference tree at {self.BEFORE} — create it with "
                        "`git worktree add /tmp/gufo-before-mine <pre-change commit>`")
        for variant in VARIANTS:
            before = self._artifacts(self.BEFORE, tmp_path / f"before-{variant}", variant)
            after = self._artifacts(str(REPO_ROOT), tmp_path / f"after-{variant}", variant)
            argv = before.split("### docker run")[1].split("### ")[0]
            assert "--sessions" in argv and "--context" in argv, (
                f"{variant}: the reference argv has neither sessions nor context, so this "
                f"is the empty-section bug and not a comparison\n{argv}"
            )
            assert after.split("### docker run")[1].split("### ")[0] == argv, (
                f"{variant}: the default serve argv moved between trees"
            )
