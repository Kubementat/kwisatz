"""ACE Music V1 Flash task wiring and its native, loopback-only contract."""

from __future__ import annotations

import subprocess

import yaml
from conftest import REPO_ROOT

TASK = REPO_ROOT / "tasks" / "setup-ace-music-flash.sh"
UNIT = REPO_ROOT / "templates" / "ace-music-flash" / "ace-music-flash.service"


def test_release_pin_and_disabled_example():
    versions = yaml.safe_load((REPO_ROOT / "versions.yml").read_text())
    pin = versions["ace-music-flash"]
    assert pin == {
        "datasource": "github-tags",
        "package": "ACE-Music/ACE-Music-V1-Flash",
        "version": "v0.4.1",
    }

    config = yaml.safe_load((REPO_ROOT / "machine-config.yml.example").read_text())
    block = config["scripts"]["setup-ace-music-flash"]
    assert block["enabled"] is False
    assert block["env"]["ACE_FLASH_PORT"] == "23765"
    assert block["env"]["ACE_FLASH_LM_BACKEND"] == "auto"


def test_native_install_and_loopback_service_contract():
    script = TASK.read_text()
    unit = UNIT.read_text()

    assert "kw_version ace-music-flash" in script
    assert "acemusic-linux-x86_64.tar.gz" in script
    assert "sha256sum" in script
    assert "build --release --locked" in script
    assert "ACE_FLASH_LM_BACKEND=nanovllm" in script
    assert "ps --json" in script
    assert "http://127.0.0.1:*" in script
    assert "0.0.0.0" not in script + unit
    assert "docker compose" not in script

    assert "ExecStart=${ACE_FLASH_BIN} serve ${ACE_FLASH_SERVE_ARGS}" in unit
    assert "Environment=HOME=${ACE_FLASH_HOME}/home" in unit
    assert "Environment=XDG_CONFIG_HOME=${ACE_FLASH_HOME}/config" in unit
    assert "EnvironmentFile=${ACE_FLASH_ENV_FILE}" in unit
    assert "UnsetEnvironment=ACEMUSIC_HOST" in unit
    assert "User=${ACE_FLASH_USER}" in unit
    assert "TimeoutStartSec=${ACE_FLASH_START_TIMEOUT}" in unit


def test_help_runs_without_installing():
    result = subprocess.run(
        ["bash", str(TASK), "--help"],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.returncode == 0, result.stderr
    assert "loopback-only" in result.stdout
    assert "--force" in result.stdout
    assert "ACE_FLASH_LM_BACKEND" in result.stdout
