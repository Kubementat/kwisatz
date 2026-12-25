"""The vendored ACE Music skill keeps its metadata and reference links intact."""

from __future__ import annotations

import re
from pathlib import Path

import yaml

SKILL_DIR = Path(__file__).resolve().parents[2] / "skills" / "acemusic"
REFERENCE_NAMES = {"cli.md", "http-api.md", "service.md", "workflows.md"}
LINK = re.compile(r"(?<!!)\[[^\]]*\]\(([^)]+)\)")


def load_frontmatter(path: Path) -> dict:
    text = path.read_text()
    assert text.startswith("---\n")
    metadata, _ = text[4:].split("\n---\n", 1)
    return yaml.safe_load(metadata)


def test_acemusic_skill_has_official_metadata_and_references():
    metadata = load_frontmatter(SKILL_DIR / "SKILL.md")

    assert metadata["name"] == "acemusic"
    assert metadata["metadata"]["version"] == "0.4.1"
    assert metadata["metadata"]["repository"] == "https://github.com/ACE-Music/ACE-Music-V1-Flash"
    assert {path.name for path in (SKILL_DIR / "references").glob("*.md")} == REFERENCE_NAMES


def test_local_markdown_links_stay_inside_the_vendored_skill():
    missing = []
    paths = [SKILL_DIR / "SKILL.md", *(SKILL_DIR / "references").glob("*.md")]
    for path in paths:
        for target in LINK.findall(path.read_text()):
            target = target.split(maxsplit=1)[0]
            if target.startswith(("http://", "https://", "mailto:", "#")):
                continue
            target = target.split("#", 1)[0]
            if not target:
                continue
            candidate = (path.parent / target).resolve()
            try:
                candidate.relative_to(SKILL_DIR.resolve())
            except ValueError:
                missing.append(f"{path.name}: {target} leaves skills/acemusic")
                continue
            if not candidate.is_file():
                missing.append(f"{path.name}: {target}")

    assert not missing, "\n".join(missing)
