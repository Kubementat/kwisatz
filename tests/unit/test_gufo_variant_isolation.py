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
import subprocess
from pathlib import Path

import pytest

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
        "context": "32768",
        "sessions": "2",
    },
}

#: A checkpoint that renders as another variant's is the leak, so no row may
#: mention any other row's repository.
ALL_REPOS = {spec["repo"] for spec in VARIANTS.values()}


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
