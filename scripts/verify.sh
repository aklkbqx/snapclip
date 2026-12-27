#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

if [ -d .github ]; then
    echo "error: .github directory is disallowed" >&2
    exit 1
fi

swift test
make build

python3 - <<'PY'
import json
import os
import pathlib
import re
import subprocess
import sys

root = pathlib.Path.cwd()
errors = []

def cli(*args, status=0):
    result = subprocess.run(["./dist/snapclip", *args], capture_output=True, text=True)
    if result.returncode != status:
        raise SystemExit(f"Unexpected exit {result.returncode} from {args}")
    return result

version = cli("version").stdout.strip()
assert re.fullmatch(r"snapclip \d+\.\d+\.\d+", version)
assert cli("--help").stdout.startswith("SnapClip " + version.split()[1])
assert isinstance(json.loads(cli("config", "show").stdout)["keepFile"], bool)
donation = json.loads(cli("donate", "--json").stdout)
assert donation["opened"] is False and donation["url"] == donation["github_sponsors"]
assert cli("unknown", status=2).stderr.startswith("Unknown command 'unknown'.")
assert cli("clean", "--bad", status=1).stderr.strip() == "snapclip error: Unknown option for clean: --bad"
assert cli("install", "--migrate-agent", status=1).stderr.startswith("snapclip error:")
print("CLI smoke checks passed")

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
