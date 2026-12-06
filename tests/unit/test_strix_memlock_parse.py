"""`strix_memlock_parse` — the field arithmetic that decides the memlock verdict.

Why this file exists
--------------------
The gate `strix_report_locked_memory` (and, until this fix, its duplicate in the
`--check` renderer) read `Max locked memory` out of `/proc/<dockerd>/limits` with
`awk '{print $(NF-2)}'` for the value and `$(NF-1)` for the unit. That line is

    Max locked memory      8388608      8388608      bytes

and the *name* is three words, so `NF` is 6: the hard limit is `$(NF-1)` and the
unit is `$NF`. Reading `$(NF-1)` as the unit therefore returns the hard limit — a
number — which matched none of the conversion arms, so the function warned
`Unknown locked-memory unit '8388608'` and returned 0. The "hard stop" had never
once looked at a limit, and `--check` printed the same misparse on its face as
`Memlock: 8388608 8388608`: two numbers and no unit.

That is the class of bug this is worth a test for: a check that silently returns
0 is the kind of thing nobody re-reads for a year. Everything asserted here is
either the literal line from the running kernel's `/proc/self/limits` or one of
the three shapes the parser can be handed — `unlimited`, a numeric with `bytes`,
a numeric with `KiB`/`MiB` — plus the shape that must *not* be accepted.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[2]

#: Sourced the way a task sources it: `lib/helpers.sh` for the message helpers,
#: then the library. `SCRIPT_DIR` is set because the library warns without it.
SNIPPET = (
    f'source "{REPO}/lib/helpers.sh"; '
    f'SCRIPT_DIR="{REPO}/lib" source "{REPO}/lib/strix-halo-helper.sh"; '
)


def parse(line: str) -> subprocess.CompletedProcess:
    """Ask the library to parse one `/proc/<pid>/limits` line, verbatim.

    The line goes in as a positional argument, not interpolated into the command
    string. Quoting a fixture that is deliberately whitespace-only is how this
    file would mangle the very shapes it exists to check.
    """
    return subprocess.run(
        ["bash", "-c", f'{SNIPPET}strix_memlock_parse "$1"', "_", line],
        capture_output=True,
        text=True,
        env={"PATH": "/usr/bin:/bin", "STRIX_HW_CHECK": "warn"},
        check=False,
    )


def parsed(line: str) -> tuple[str, str]:
    """The parser's two fields — "<bytes>\\t<human>" — as Python values.

    Raises on a line the parser refused, so a test that wants a verdict fails
    loudly instead of asserting against an empty string.
    """
    out = parse(line)
    assert out.returncode == 0, f"parser refused the line: {line!r} :: {out.stderr}"
    assert out.stdout, f"parser accepted the line but printed nothing: {line!r}"
    fields = out.stdout.rstrip("\n").split("\t")
    assert len(fields) == 2, f"want '<bytes>\\t<human>', got {out.stdout!r}"
    return fields[0], fields[1]


# ── the literal kernel output ────────────────────────────────────────────────


def literal_self_limits_line() -> str:
    """The line as the running kernel prints it — the fixture the bug missed.

    This is the proof that matters: not a fixture we chose, but the file the
    check actually reads. Its trailing padding is why `NF` is the only safe way
    to find the fields.
    """
    text = Path("/proc/self/limits").read_text()
    return next(line for line in text.splitlines() if line.startswith("Max locked memory"))


def test_the_literal_proc_limits_line_parses():
    line = literal_self_limits_line()
    # The real box is not unlimited, so this is the case that used to come back
    # as a number pretending to be a unit.
    assert "unlimited" not in line
    got_bytes, human = parsed(line)
    assert got_bytes.isdigit(), f"expected a byte count, got {got_bytes!r}"
    assert int(got_bytes) > 0
    assert human.split()[-1] in {"bytes", "KiB", "MiB", "GiB"}, f"no unit in {human!r}"


def test_the_hard_limit_is_the_value_read_not_the_soft_one():
    """A line whose two limits differ says which one the parser used.

    The ceiling is the hard limit: raising the soft limit is the container's own
    job, and `--ulimit memlock=-1` is measured against the hard one. A parser
    that read `$(NF-2)` (the old bug's field) would report 1 byte here.
    """
    assert parsed("Max locked memory  1  9223372036854771712  bytes")[0] == "9223372036854771712"


# ── the three shapes ─────────────────────────────────────────────────────────


def test_unlimited_is_unlimited_and_not_a_number():
    assert parsed("Max locked memory  unlimited  unlimited  bytes") == ("unlimited", "unlimited")


def test_a_numeric_with_bytes_is_reported_with_a_unit():
    """The exact shape that used to print `8388608 8388608` and no verdict."""
    assert parsed("Max locked memory      8388608      8388608      bytes")[:2] == (
        "8388608",
        "8 MiB",
    )


@pytest.mark.parametrize(
    ("line", "want_bytes", "want_human"),
    [
        ("Max locked memory      1048576      1048576      KiB", "1073741824", "1.0 GiB"),
        ("Max locked memory      8192         8192         MiB", "8589934592", "8.0 GiB"),
        ("Max locked memory      4            4            GiB", "4294967296", "4.0 GiB"),
        ("Max locked memory      1024         1024         K", "1048576", "1 MiB"),
    ],
)
def test_unit_conversion_is_per_unit_word(line: str, want_bytes: str, want_human: str):
    assert parsed(line) == (want_bytes, want_human)


def test_trailing_padding_does_not_shift_the_unit():
    """The kernel pads the line; a parser that counts from the name would drift.

    Every case above is padded on purpose too, but this one is padded on both
    sides and split across a wide gap, which is what `cat -A` shows on a box.
    """
    assert parsed("   Max locked memory     1048576     1048576     bytes     ") == (
        "1048576",
        "1 MiB",
    )


# ── what must be refused, and loudly ────────────────────────────────────────


@pytest.mark.parametrize(
    "line",
    [
        # A unit the kernel does not use: the old code warned and returned 0.
        "Max locked memory      8388608      8388608      bogus",
        "Max locked memory      eight        eight        bytes",
        "",
        "Max locked memory",
    ],
)
def test_an_unparseable_limit_refuses_rather_than_passing(line: str):
    """A check that silently returns 0 on text it could not read is the bug.

    Refusing is the whole point: the caller gets a non-zero exit and prints the
    line, so the verdict says "unreadable" instead of "looks fine".
    """
    assert parse(line).returncode != 0


def test_a_misparse_cannot_look_like_success():
    """The failure this test exists to keep dead.

    Under the old arithmetic `8388608 8388608 bytes` was read as value
    `8388608`, unit `8388608`. Asserting that the unit is never a number is what
    stops the same misparse coming back through a different door.
    """
    _, human = parsed("Max locked memory      8388608      8388608      bytes")
    assert human[-1].isalpha(), f"the unit resolved to a number again: {human!r}"


# ── and it must fail quietly, not loudly ────────────────────────────────────


@pytest.mark.parametrize("line", ["", "   ", "\t"])
def test_an_unreadable_line_refuses_without_printing_an_awk_fatal(line: str):
    """`--check` greps the limit with `|| true`, so no line arrives as `""`.

    With NF 0, `$(NF-1)` is `$-1`, and gawk treats that as a fatal — it wrote
    `attempt to access field -1` to stderr and exited 2. The verdict the
    operator saw was still correct ("unreadable line, so no verdict"), but a
    parser crash had arrived in the middle of `--check`'s own output, where it
    reads like the check is broken rather than like dockerd's limits file is.

    Refusing is right; printing is not. This asserts both halves, because the
    return code alone is what the existing refusal test already proves and
    never caught the crash. The shapes here are what a caller hands over when it
    read nothing: the empty string, the padding of a line that was never there,
    and a record that is only a tab.
    """
    out = parse(line)
    assert out.returncode != 0, f"the parser answered a line there are no fields in: {line!r}"
    assert not out.stdout, f"it printed something too: {out.stdout!r}"
    assert "fatal" not in out.stderr.lower(), (
        f"the parser crashed instead of refusing: {out.stderr!r}"
    )
    assert "awk" not in out.stderr.lower(), f"an awk diagnostic leaked: {out.stderr!r}"
