#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

if [ -d .github ]; then
    echo "error: .github directory is disallowed" >&2
    exit 1
fi

swift test
make build

./dist/snapclip version >/dev/null
./dist/snapclip --help >/dev/null
./dist/snapclip config show >/dev/null
./dist/snapclip donate --json >/dev/null

python3 - <<'PY'
import os
import pathlib
import re
import subprocess
import sys

root = pathlib.Path.cwd()
errors = []

def git_paths(*flags):
    data = subprocess.check_output(["git", "ls-files", "-z", *flags])
    return [pathlib.Path(os.fsdecode(name)) for name in data.split(b"\0") if name]

if (root / ".git").exists():
    # Use only repository rules here, independent of each contributor's global ignores.
    for path in git_paths("--cached", "--ignored", "--exclude-per-directory=.gitignore"):
        errors.append(f"{path}: tracked despite .gitignore")
    files = git_paths("--cached", "--others", "--exclude-standard")
else:
    # Source archives do not contain a Git index.
    files = list(root.glob("*.md"))
    for folder in ("Sources", "Tests", "docs", "scripts"):
        files.extend((root / folder).rglob("*"))

private_home_re = re.compile(r"/(?:Users|Volumes)/[^/\s]+")
license_text = (root / "LICENSE").read_text(encoding="utf-8")
author = re.search(r"Copyright \(c\) \d{4} (\w+) (\w+) \(", license_text)
private_names = {author[1].lower(), "".join(author.groups()).lower()} if author else set()

for path in files:
    if path.suffix not in {".md", ".swift", ".sh"} or path.is_symlink() or not path.is_file():
        continue
    content = path.read_text(encoding="utf-8")
    if private_home_re.search(content):
        errors.append(f"{path}: contains a machine-specific path")
    if any(name in content.lower() for name in private_names):
        errors.append(f"{path}: contains personal identifier outside public handle")

if errors:
    for err in errors:
        print(f"hygiene error: {err}", file=sys.stderr)
    sys.exit(1)
print("hygiene checks passed")
PY

if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    git diff --check
fi
