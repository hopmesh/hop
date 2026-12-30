#!/usr/bin/env bash
# Negative fixtures for tools/readme-example-guard.py: a README block that drifts from its file, or a
# marker that claims nothing, must fail; the iyi `hop/` import prefix must not.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
guard="$root/tools/readme-example-guard.py"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

die() {
  echo "readme-example-guard.test: FAIL: $1" >&2
  [ ! -f "$tmp/output" ] || cat "$tmp/output" >&2
  exit 1
}

repo="$tmp/repo"
mkdir -p "$repo/sdk/x/examples"
git -C "$repo" init -q
git -C "$repo" config maintenance.auto false
git -C "$repo" config gc.auto 0
printf 'print("desk")\n\nprint("open")\n' >"$repo/sdk/x/examples/desk.py"
printf 'module examples/desk\n\nimport endpoint::{Endpoint}\nimport tcp\n' >"$repo/sdk/x/examples/desk.iyi"

readme() { # <content>
  printf '%s\n' "$1" >"$repo/sdk/x/README.md"
  git -C "$repo" add -A
}

passes() { # <name>
  python3 "$guard" --root "$repo" >"$tmp/output" 2>&1 || die "$1 was rejected"
}

fails() { # <name> <message>
  if python3 "$guard" --root "$repo" >"$tmp/output" 2>&1; then die "$1 was accepted"; fi
  grep -q -- "$2" "$tmp/output" || die "$1 failed for another reason"
}

good='<!-- example: examples/desk.py -->

```python
print("desk")

print("open")
```'
readme "$good"
passes 'a block equal to its file'

readme "${good/open/shut}"
fails 'a changed block' 'the block differs from the file'

readme '<!-- example: examples/desk.py -->
```python
print("desk")
```'
fails 'a shortened block' 'the block differs from the file'

readme "${good/desk.py/gone.py}"
fails 'a marker naming a missing file' 'no such file'

# Relative to the README's folder, so a path from the repository root does not resolve.
readme "${good/examples\//sdk\/x\/examples\/}"
fails 'a marker with a repository-root path' 'no such file'

readme "<!-- example: examples/desk.py -->
Run it like this.
$good"
fails 'a marker with no block of its own' 'no code block follows the marker'

readme '<!-- example: examples/desk.py -->'
fails 'a marker at the end of a file' 'no code block follows the marker'

readme '<!-- example: examples/desk.py -->
```python
print("desk")'
fails 'an unclosed block' 'never closed'

readme 'No marked blocks here.'
fails 'a tree with no markers' 'no `<!-- example: path -->` marker'

readme "$good

\`\`\`\`markdown
<!-- example: examples/gone.py -->
\`\`\`\`"
passes 'a marker shown inside a code block'

readme '1. Step:

   <!-- example: examples/desk.py -->
   ```python
   print("desk")

   print("open")
   ```'
passes 'a block indented under a list item'

iyi='<!-- example: examples/desk.iyi -->
```iyi
module examples/desk

import hop/endpoint::{Endpoint}
import hop/tcp
```'
readme "$iyi"
passes 'an iyi block that imports the installed pack'

readme "${iyi/hop\/tcp/hop\/ws}"
fails 'an iyi block that imports something else' 'the block differs from the file'

printf 'import tcp\n' >"$repo/sdk/x/examples/desk.py"
readme '<!-- example: examples/desk.py -->
```python
import hop/tcp
```'
fails 'a hop/ prefix outside iyi' 'the block differs from the file'

echo 'readme-example-guard tests passed'
