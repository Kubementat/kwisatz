"""Each supported Mistral variant renders independently.

The task accepts exactly one variant per machine: DGX Spark uses `spark-e32`,
while Strix Halo uses `strix-crucible`. These tests exercise the two choices
through `--render-only` and fake wrapper stubs; nothing here touches /srv, the
network, a real docker daemon, or the host hardware. `--variant all` is rejected.
"""

from __future__ import annotations

import shlex
import subprocess
from pathlib import Path
from textwrap import dedent

import yaml
from conftest import REPO_ROOT

TASK = REPO_ROOT / "tasks" / "setup-mistral5-nano.sh"
LIB = REPO_ROOT / "lib" / "mistral5-nano-variants.sh"

VARIANTS = ("spark-e32", "strix-crucible")


def _run(tmp: Path, *args: str) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["bash", str(TASK), *args, "--dir", str(tmp)],
        capture_output=True,
        text=True,
        check=False,
        cwd=str(REPO_ROOT),
        env={"PATH": "/usr/bin:/bin:/usr/local/bin", "HOME": str(tmp),
             "KW_VERSIONS_FILE": str(REPO_ROOT / "versions.yml"), "NO_COLOR": "1"},
    )


def _table(variant: str, key: str) -> str:
    out = subprocess.run(
        ["bash", "-c", f'source "{LIB}" && mistral5_nano_variant_get "{variant}" "{key}"'],
        capture_output=True, text=True, check=True)
    return out.stdout.strip()


def _rendered_catalog(result: subprocess.CompletedProcess) -> dict:
    text = result.stdout
    start = text.index("providers:")
    return yaml.safe_load(text[start:].split("\n\n", 1)[0])


def _write_script(path: Path, body: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(dedent(body).lstrip())
    path.chmod(0o755)


def test_default_dir_and_ports() -> None:
    for v in VARIANTS:
        assert _table(v, "dir") == "/srv/mistral5-nano", v
        assert _table(v, "port").isdigit(), v
    assert _table("spark-e32", "port") != _table("strix-crucible", "port"), \
        "the two engines use different default ports"


def test_render_only_writes_each_variants_own_files(tmp_path: Path) -> None:
    for v in VARIANTS:
        d = tmp_path / v
        d.mkdir()
        r = _run(d, "--variant", v, "--render-only")
        assert r.returncode == 0, f"{v}: {r.stderr}"


def test_public_id_and_empty_aliases_for_both_variants(tmp_path: Path) -> None:
    for variant in VARIANTS:
        assert _table(variant, "model_name") == "mistral5-nano"
        assert _table(variant, "aliases") == ""
        d = tmp_path / ("spark" if variant == "spark-e32" else "strix")
        d.mkdir()
        result = _run(d, "--variant", variant, "--render-only")
        assert result.returncode == 0, result.stderr
        entry = _rendered_catalog(result)["providers"][0]["models"][0]
        assert entry["name"] == "mistral5-nano"
        assert entry["llamaSwap"]["aliases"] == []
        catalog = result.stdout[result.stdout.index("providers:"):].split("\n\n", 1)[0].lower()
        assert "nemochonk" not in catalog
        assert "crucible" not in catalog


def test_default_context_is_256k_for_both_variants(tmp_path: Path) -> None:
    for v in VARIANTS:
        d = tmp_path / v
        d.mkdir()
        r = _run(d, "--variant", v, "--render-only")
        assert r.returncode == 0, f"{v}: {r.stderr}"
        assert _table(v, "context") == "262144", v
        key = "MAXLEN" if v == "spark-e32" else "MISTRAL5_NANO_STRIX_CONTEXT"
        assert f'{key}="262144"' in (d / ".env").read_text()
        assert "contextWindow: 262144" in r.stdout


def test_spark_e32_entry_names_the_engine_that_answers(tmp_path: Path) -> None:
    d = tmp_path / "e32"
    d.mkdir()
    _run(d, "--variant", "spark-e32", "--render-only")
    assert (d / "mistral5-nano-e32-serve.sh").exists()
    assert (d / "mistral5-nano-e32-stop.sh").exists(), "vLLM is a container, so cmdStop is required"
    assert (d / "mistral5-nano-e32-prepare.sh").exists()
    env = (d / ".env").read_text()
    assert "PORT=\"8951\"" in env, env
    assert _table("spark-e32", "container") in env, "cmdStop stops the container by name"
    # The variant row's own values, not the other row's.
    assert f'MAXLEN="{_table("spark-e32", "context")}"' in env
    serve = (d / "mistral5-nano-e32-serve.sh").read_text()
    assert 'SERVED_MODEL_NAME="mistral5-nano"' in serve
    assert '--served-model-name "$SERVED_MODEL_NAME"' in serve


def test_spark_e32_container_propagation(tmp_path: Path) -> None:
    d = tmp_path / "e32"
    d.mkdir()
    rendered = _run(d, "--variant", "spark-e32", "--render-only")
    assert rendered.returncode == 0, rendered.stderr
    container = _table("spark-e32", "container")
    entry = _rendered_catalog(rendered)["providers"][0]["models"][0]
    assert f"CONTAINER={container} bash" in entry["download"][0]
    assert (
        'STATE_DIR="$STATE_DIR" CONTAINER="$MISTRAL5_NANO_CONTAINER" bash'
        in TASK.read_text()
    )

    records = tmp_path / "records"
    records.mkdir()
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    _write_script(
        bin_dir / "docker",
        r"""
        #!/usr/bin/env bash
        if [[ "$1" == "exec" ]]; then
          printf '%s\n' "$*" >> "$RECORD_DIR/docker-exec"
          exit 1
        fi
        if [[ "$1" == "inspect" ]]; then
          printf '%s\n' "$*" >> "$RECORD_DIR/docker-inspect"
          if [[ "${DOCKER_STATE:-}" == "false" ]]; then
            printf 'false\n'
            exit 0
          fi
          exit "${DOCKER_INSPECT_RC:-1}"
        fi
        exit 1
        """,
    )
    for name in ("install", "start", "stop"):
        _write_script(
            d / f"recipe/scripts/{name}.sh",
            f"""
            #!/usr/bin/env bash
            printf '%s\\n' "$CONTAINER" > "$RECORD_DIR/{name}-container"
            """,
        )
    _write_script(
        d / "recipe/scripts/common.sh",
        r"""
        ensure_container() {
          printf '%s\n' "$CONTAINER" > "$RECORD_DIR/common-container"
        }
        """,
    )
    (d / "weights/params.json").write_text("{}")
    (d / "weights/model.safetensors").write_text("")
    _write_script(d / ".nemo/venv/bin/vllm", "#!/usr/bin/env bash\nexit 0\n")

    env_path = d / ".env"
    env_text = env_path.read_text()
    assert f'CONTAINER_NAME="{container}"' in env_text
    env_path.write_text(
        env_text.replace(
            f'CONTAINER_NAME="{container}"', 'CONTAINER_NAME="operator-e32"'
        )
    )
    env = {
        "PATH": f"{bin_dir}:/usr/bin:/bin:/usr/local/bin",
        "HOME": str(tmp_path),
        "RECORD_DIR": str(records),
        "NO_COLOR": "1",
    }

    def run_wrapper(name: str, **extra: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", str(d / name)],
            capture_output=True,
            text=True,
            env={**env, **extra},
            check=False,
        )

    prepared = run_wrapper("mistral5-nano-e32-prepare.sh", CONTAINER=container)
    assert prepared.returncode == 0, prepared.stdout + prepared.stderr
    for name in ("install", "common"):
        assert (records / f"{name}-container").read_text().strip() == "operator-e32"

    served = run_wrapper("mistral5-nano-e32-serve.sh", DOCKER_STATE="false")
    assert served.returncode == 0, served.stdout + served.stderr
    assert (records / "start-container").read_text().strip() == "operator-e32"

    stopped = run_wrapper("mistral5-nano-e32-stop.sh", DOCKER_INSPECT_RC="0")
    assert stopped.returncode == 0, stopped.stdout + stopped.stderr
    assert (records / "stop-container").read_text().strip() == "operator-e32"


def test_strix_crucible_entry_names_the_engine_that_answers(tmp_path: Path) -> None:
    d = tmp_path / "cr"
    d.mkdir()
    _run(d, "--variant", "strix-crucible", "--render-only")
    assert (d / "mistral5-nano-serve.sh").exists()
    prepare = (d / "mistral5-nano-prepare.sh").read_text()
    assert "MISTRAL5_NANO_STRIX_EXCLUDE_ARGS_DEFAULT" not in prepare
    assert "--exclude *.gguf*" in prepare
    env = (d / ".env").read_text()
    assert f'PORT="{_table("strix-crucible", "port")}"' in env
    assert "MISTRAL5_NANO_STRIX_MODEL_REVISION=" in env
    assert _table("strix-crucible", "revision_pin") in env, \
        "the loader refuses another checkpoint's config, so the revision is not a comment"
    serve = (d / "mistral5-nano-serve.sh").read_text()
    assert "${MISTRAL5_NANO_STRIX_TITLE}" not in serve
    assert "Mistral 5 Nano (Strix Halo)" in serve
    assert 'PUBLIC_MODEL_NAME="mistral5-nano"' in serve
    assert 'serve_args+=(--model-id "$PUBLIC_MODEL_NAME")' in serve
    assert serve.count('--model-id "$PUBLIC_MODEL_NAME"') == 1
    assert "--model-id" not in _table("strix-crucible", "crucible_flags")


def test_variant_all_is_rejected(tmp_path: Path) -> None:
    r = _run(tmp_path, "--variant", "all", "--render-only")
    assert r.returncode != 0
    assert "exactly one" in (r.stdout + r.stderr)


def test_port_is_allowed_for_one_variant(tmp_path: Path) -> None:
    d = tmp_path / "port"
    d.mkdir()
    r = _run(d, "--variant", "spark-e32", "--port", "9100", "--render-only")
    assert r.returncode == 0, r.stderr
    assert 'PORT="9100"' in (d / ".env").read_text()


def _run_tensorfold_retry(tmp_path: Path, body: str | None) -> tuple[str, str]:
    records = tmp_path / "records"
    records.mkdir(exist_ok=True)
    script = r'''
step() { :; }
info() { :; }
success() { :; }
error() { echo -e "$*"; }
err_msg() { printf '%s\n' "$*" >&2; }
source "$1/lib/tensorfold-helper.sh"
kw_llama_swap_smoke() {
  printf '%s' "${5:-}" > "$RECORD_DIR/smoke-body"
  KW_SMOKE_LOADED=0
  return 1
}
if [[ -n "${SMOKE_BODY:-}" ]]; then
  tensorfold_smoke_test "mistral5-nano" 9292 1 "mistral5-nano-e32" "" "$SMOKE_BODY"
else
  tensorfold_smoke_test "mistral5-nano" 9292 1 "mistral5-nano-e32" ""
fi
'''
    result = subprocess.run(
        ["bash", "-c", script, "bash", str(REPO_ROOT)],
        capture_output=True,
        text=True,
        env={
            "PATH": "/usr/bin:/bin:/usr/local/bin",
            "HOME": str(tmp_path),
            "RECORD_DIR": str(records),
            "SMOKE_BODY": body or "",
        },
        check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr
    return result.stdout, (records / "smoke-body").read_text()


def _retry_body(output: str) -> str:
    retry = next(
        line for line in output.splitlines() if line.strip().startswith("Retry:")
    )
    command = retry.split("Retry:", 1)[1]
    syntax = subprocess.run(
        ["bash", "-n", "-c", command], capture_output=True, text=True, check=False
    )
    assert syntax.returncode == 0, syntax.stderr
    args = shlex.split(command)
    return args[args.index("-d") + 1]


def test_tensorfold_smoke_retry_uses_custom_body(tmp_path: Path) -> None:
    custom = '{"model":"custom","max_tokens":512,"reasoning_effort":"low"}'
    output, sent = _run_tensorfold_retry(tmp_path, custom)
    assert sent == custom
    assert _retry_body(output) == custom
    assert "chat_template_kwargs" not in output

    apostrophe = (
        """{"model":"custom","messages":[{"role":"user","content":"don't"}]}"""
    )
    output, sent = _run_tensorfold_retry(tmp_path, apostrophe)
    assert sent == apostrophe
    assert _retry_body(output) == apostrophe

    escaped = '{"x":"line\\nnext"}'
    output, sent = _run_tensorfold_retry(tmp_path, escaped)
    assert sent == escaped
    assert _retry_body(output) == escaped

    output, sent = _run_tensorfold_retry(tmp_path, None)
    assert sent == ""
    assert (
        '-d \'{"model":"mistral5-nano","messages":[{"role":"user",'
        '"content":"Reply with OK."}],"max_tokens":32}\''
        in output
    )
