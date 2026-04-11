"""Pure helpers for scripts/ghost-setup.sh :: apply_blog_theme.

Kept as a separate importable module so unit tests can exercise the
logic without shelling out. The shell function invokes the repack
helper via `python3 -m blog_theme_helpers repack <src> <dst>` (keeps the
shell heredoc small and the logic testable in one place).

No network, no subprocess, no global state. Everything is a pure
function — the CLI entry point is a thin argv switch.
"""

from __future__ import annotations

import hashlib
import sys
import zipfile
from pathlib import Path


# ---------------------------------------------------------------------------
# Catalogue parsing
# ---------------------------------------------------------------------------

def parse_catalogue(raw: str) -> list[dict[str, str]]:
    """Parse the BLOG_THEME_CATALOGUE shell string into structured rows.

    The shell format is a backslash-continued string of pipe-separated
    triples joined with no delimiter or whitespace separator:

        casper|5.10.1|<sha>\\
        other|1.2.3|<sha>\\

    We split on either newlines or whitespace, then on '|', and filter
    empty rows. Bad rows raise ValueError.

    Examples:
        >>> rows = parse_catalogue("casper|5.10.1|abc")
        >>> rows[0]['name'], rows[0]['version']
        ('casper', '5.10.1')
    """
    if not raw:
        return []
    rows: list[dict[str, str]] = []
    for chunk in raw.replace("\\\n", "\n").split():
        if not chunk:
            continue
        parts = chunk.split("|")
        if len(parts) != 3:
            raise ValueError(f"malformed catalogue row: {chunk!r}")
        name, version, sha256 = parts
        if not name or not version or not sha256:
            raise ValueError(f"empty field in catalogue row: {chunk!r}")
        if len(sha256) != 64 or not all(c in "0123456789abcdef" for c in sha256):
            raise ValueError(f"not a sha256 hex digest: {sha256!r}")
        rows.append({"name": name, "version": version, "sha256": sha256})
    return rows


def find_theme(rows: list[dict[str, str]], requested: str, fallback: str = "casper") -> dict[str, str] | None:
    """Return the catalogue row for `requested`, or the fallback row, or None.

    Examples:
        >>> rows = [{'name':'casper','version':'5.10.1','sha256':'a'*64}]
        >>> find_theme(rows, 'casper')['name']
        'casper'
        >>> find_theme(rows, 'unknown')['name']
        'casper'
    """
    by_name = {r["name"]: r for r in rows}
    return by_name.get(requested) or by_name.get(fallback)


# ---------------------------------------------------------------------------
# SHA256 verification
# ---------------------------------------------------------------------------

def sha256_of_file(path: str | Path) -> str:
    """Stream-hash a file and return the hex digest."""
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def verify_sha256(path: str | Path, expected: str) -> None:
    """Raise ValueError if the file's sha256 doesn't match expected."""
    actual = sha256_of_file(path)
    if actual != expected:
        raise ValueError(
            f"SHA256 mismatch for {path}: expected {expected}, got {actual}"
        )


# ---------------------------------------------------------------------------
# Zip repack: strip the top-level wrapper dir
# ---------------------------------------------------------------------------

def repack_strip_prefix(src: str | Path, dst: str | Path) -> dict[str, int | str]:
    """Re-zip `src` into `dst` stripping a single top-level wrapper dir.

    Ghost's gscan expects package.json at the archive root. GitHub tag
    source zips use a `<Repo>-<version>/` wrapper directory, so we
    strip that. If the input is already flat (no common prefix), we
    pass through unchanged.

    Returns a small summary dict for logging: {count, prefix}.

    Raises ValueError on empty / malformed input.
    """
    src = Path(src)
    dst = Path(dst)
    with zipfile.ZipFile(src, "r") as zin:
        names = zin.namelist()
        if not names:
            raise ValueError("empty zip")

        # Determine the single top-level prefix, if any.
        tops = {n.split("/", 1)[0] for n in names}
        if len(tops) == 1 and any("/" in n for n in names):
            prefix = next(iter(tops)) + "/"
        else:
            prefix = ""

        count = 0
        with zipfile.ZipFile(dst, "w", zipfile.ZIP_DEFLATED) as zout:
            for name in names:
                # Skip the bare wrapper dir entry itself
                if prefix and (name == prefix.rstrip("/") or name == prefix):
                    continue
                new_name = name[len(prefix):] if prefix else name
                if not new_name:
                    continue
                zout.writestr(new_name, zin.read(name))
                count += 1
    return {"count": count, "prefix": prefix or "(none)"}


# ---------------------------------------------------------------------------
# CLI entry point
# ---------------------------------------------------------------------------

def _main(argv: list[str]) -> int:
    if len(argv) < 2:
        print("usage: blog_theme_helpers.py repack SRC DST", file=sys.stderr)
        return 2
    cmd = argv[1]
    if cmd == "repack":
        if len(argv) != 4:
            print("usage: blog_theme_helpers.py repack SRC DST", file=sys.stderr)
            return 2
        summary = repack_strip_prefix(argv[2], argv[3])
        print(f"repacked {summary['count']} entries, prefix stripped: {summary['prefix']}")
        return 0
    print(f"unknown command: {cmd}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(_main(sys.argv))
