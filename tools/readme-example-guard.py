#!/usr/bin/env python3
"""readme-example-guard: a README code block that claims to be a file must be that file.

A block is claimed by a marker on the line above it (blank lines between are fine):

    <!-- example: examples/orders_server.py -->
    ```python
    ...
    ```

The path is relative to the README's own folder. CI runs or compiles the example files, so this is
what keeps the README's copy of them true. An iyi example imports its siblings as `endpoint`, while
someone who installed the pack writes `hop/endpoint`, so that `hop/` prefix is ignored for `.iyi`.

Usage:  tools/readme-example-guard.py [--root DIR]
"""

import argparse
import difflib
import re
import subprocess
import sys
from pathlib import Path

MARKER = re.compile(r"^\s*<!--\s*example:\s*(\S+)\s*-->\s*$")
FENCE = re.compile(r"^([ \t]*)(`{3,}|~{3,})(.*)$")
IYI_PACK = re.compile(r"^(\s*import\s+)hop/", re.MULTILINE)


def marked_blocks(text: str):
    """Yield (marker line number, path, block or None, problem) for each marker outside a fence."""
    lines = text.split("\n")
    pending = None  # (line number, path) waiting for its fence
    i = 0
    while i < len(lines):
        line = lines[i]
        fence = FENCE.match(line)
        if fence:
            indent, ticks = fence.group(1), fence.group(2)
            close = re.compile(rf"^[ \t]*{ticks[0]}{{{len(ticks)},}}[ \t]*$")
            end = i + 1
            while end < len(lines) and not close.match(lines[end]):
                end += 1
            if pending:
                if end == len(lines):
                    yield *pending, None, "its code block is never closed"
                else:
                    body = [l[len(indent):] if l.startswith(indent) else l for l in lines[i + 1 : end]]
                    yield *pending, "\n".join(body), None
                pending = None
            i = end + 1
            continue
        marker = MARKER.match(line)
        if pending and line.strip():
            yield *pending, None, "no code block follows the marker"
            pending = None
        if marker:
            pending = (i + 1, marker.group(1))
        i += 1
    if pending:
        yield *pending, None, "no code block follows the marker"


def normalize(path: str, text: str) -> str:
    if path.endswith(".iyi"):
        text = IYI_PACK.sub(r"\1", text)
    return text.rstrip("\n") + "\n"


def check(root: Path) -> tuple[list[str], int]:
    listed = subprocess.run(
        ["git", "-C", str(root), "ls-files", "-z", "--", "*README.md"],
        check=True,
        capture_output=True,
        text=True,
    ).stdout
    problems: list[str] = []
    count = 0
    for readme in filter(None, listed.split("\0")):
        folder = (root / readme).parent
        for number, path, block, problem in marked_blocks((root / readme).read_text(encoding="utf-8")):
            count += 1
            where = f"{readme}:{number}: {path}"
            example = folder / path
            if problem:
                problems.append(f"{where}: {problem}")
            elif not example.is_file():
                problems.append(f"{where}: no such file (paths are relative to the README's folder)")
            else:
                want = normalize(path, example.read_text(encoding="utf-8"))
                have = normalize(path, block)
                if want != have:
                    diff = difflib.unified_diff(
                        want.splitlines(), have.splitlines(), path, f"{readme} block", lineterm="", n=2
                    )
                    problems.append(f"{where}: the block differs from the file\n" + "\n".join(diff))
    return problems, count


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parent.parent)
    problems, count = check(parser.parse_args().root)
    if not count:
        # A guard that found nothing to compare has checked nothing.
        problems.append("no `<!-- example: path -->` marker in any tracked README.md")
    if problems:
        print("readme-example-guard: FAIL", file=sys.stderr)
        for problem in problems:
            print(f"  {problem}", file=sys.stderr)
        return 1
    print(f"readme-example-guard: OK ({count} README blocks match their files)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
