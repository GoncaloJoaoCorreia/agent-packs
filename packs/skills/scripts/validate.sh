#!/bin/sh
# Validation for the skills pack (packs/skills).
# Run by the root scripts/validate.sh dispatcher (CI on every PR); also directly:
#   sh packs/skills/scripts/validate.sh
# Requires: sh + python3 (stdlib only). No ruby/node needed.
set -eu
PACK_DIR=$(cd "$(dirname "$0")/.." && pwd)
REPO=$(cd "$PACK_DIR/../.." && pwd)
cd "$PACK_DIR"

command -v python3 >/dev/null 2>&1 || { echo "FAIL: python3 is required but not found" >&2; exit 1; }

# run the root installer (source mode) in a hermetic env: fake harness CLIs live in
# $1/bin, HOME/XDG_CONFIG_HOME/VIBE_HOME point into $1 — extra args are passed through
run_src() {
  _t=$1; shift
  env -i PATH="$_t/bin:/usr/bin:/bin" HOME="$_t/h" XDG_CONFIG_HOME="$_t/xdg" VIBE_HOME="$_t/vibe" \
    sh "$REPO/install.sh" --source "$@"
}
fake_cli() { printf '#!/bin/sh\nexit 0\n' > "$1/bin/$2"; chmod +x "$1/bin/$2"; }

echo "== installer smoke test: --dest installs into exactly one target =="
tmp=$(mktemp -d)
mkdir -p "$tmp/bin" "$tmp/h"
fake_cli "$tmp" opencode   # opencode present, but --dest must bypass detection
run_src "$tmp" --dest "$tmp/custom" skills >/dev/null
for f in skills/init-agents-md/SKILL.md agent-packs.skills.manifest agent-packs.skills.version; do
  [ -e "$tmp/custom/$f" ] || { echo "FAIL: installed dest is missing $f" >&2; exit 1; }
done
# scripts/ and docs/ are repo-only: they must NOT be installed
[ ! -e "$tmp/custom/scripts" ] || { echo "FAIL: scripts/ must not be installed" >&2; exit 1; }
[ ! -e "$tmp/custom/docs" ] || { echo "FAIL: docs/ must not be installed" >&2; exit 1; }
# --dest is single-target: the detected opencode harness must NOT be touched
[ ! -e "$tmp/xdg/opencode/skills" ] || { echo "FAIL: --dest install leaked into the opencode config dir" >&2; exit 1; }
echo "ok: --dest installs skills/ + meta files only, into that dest only (detection bypassed)"

echo "== harness auto-detection (default dest): opencode only =="
t1=$(mktemp -d)
mkdir -p "$t1/bin" "$t1/h"
fake_cli "$t1" opencode
run_src "$t1" skills >/dev/null
[ -f "$t1/xdg/opencode/skills/init-agents-md/SKILL.md" ] || { echo "FAIL: opencode-only run did not install into \$XDG_CONFIG_HOME/opencode" >&2; exit 1; }
[ -f "$t1/xdg/opencode/agent-packs.skills.manifest" ] || { echo "FAIL: opencode dest missing meta manifest" >&2; exit 1; }
[ ! -e "$t1/vibe" ] || { echo "FAIL: opencode-only run must not touch the Vibe home" >&2; exit 1; }
echo "ok: opencode detected -> skills land in \$XDG_CONFIG_HOME/opencode only"

echo "== harness auto-detection (default dest): vibe + opencode =="
fake_cli "$t1" vibe
run_src "$t1" skills >/dev/null
[ -f "$t1/vibe/skills/init-agents-md/SKILL.md" ] || { echo "FAIL: vibe not installed into \$VIBE_HOME" >&2; exit 1; }
[ -f "$t1/xdg/opencode/skills/init-agents-md/SKILL.md" ] || { echo "FAIL: opencode install missing on the second run" >&2; exit 1; }
[ -f "$t1/vibe/agent-packs.skills.version" ] || { echo "FAIL: vibe home missing meta version" >&2; exit 1; }
echo "ok: both harnesses detected -> skills land in both homes, each with meta files"

echo "== harness auto-detection (default dest): none detected -> fallback to default dest =="
t2=$(mktemp -d)
mkdir -p "$t2/bin" "$t2/h"
out=$(run_src "$t2" skills 2>&1) || { echo "FAIL: no-harness install exited non-zero" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'no harness detected' || { echo "FAIL: missing no-harness warning; got: $out" >&2; exit 1; }
[ -f "$t2/vibe/skills/init-agents-md/SKILL.md" ] || { echo "FAIL: fallback install did not land in \$VIBE_HOME (default dest)" >&2; exit 1; }
[ ! -e "$t2/xdg" ] || { echo "FAIL: no-harness run must not create the opencode config dir" >&2; exit 1; }
echo "ok: no harness detected -> warning + fallback to the default dest"

echo "== --list shows the pack =="
if ! sh "$REPO/install.sh" --source --list | grep -q 'skills'; then
  echo "FAIL: install.sh --list does not list the skills pack" >&2
  exit 1
fi
echo "ok: --list shows skills"

echo "== skill frontmatter (skills/*/SKILL.md) =="
python3 - skills <<'PY'
import re
import sys
from pathlib import Path

skills_root = Path(sys.argv[1])
failures = []
seen = {}
dirs = sorted(d for d in skills_root.iterdir() if d.is_dir())
if not dirs:
    failures.append(f"{skills_root}: no skill directories")
for d in dirs:
    skill_md = d / "SKILL.md"
    if not skill_md.is_file():
        failures.append(f"{d.name}: missing SKILL.md")
        continue
    text = skill_md.read_text(encoding="utf-8")
    m = re.match(r"^---\n(.*?)\n---\n", text, re.S)
    if not m:
        failures.append(f"{d.name}/SKILL.md: no YAML frontmatter block")
        continue
    fm = {}
    for line in m.group(1).splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        kv = re.match(r"^([A-Za-z0-9_-]+):\s*(.*)$", line)
        if not kv:
            failures.append(f"{d.name}/SKILL.md: unparsable frontmatter line: {line!r}")
            continue
        fm[kv.group(1)] = kv.group(2).strip().strip('"').strip("'")
    name = fm.get("name", "")
    desc = fm.get("description", "")
    if not re.fullmatch(r"[a-z0-9]+(-[a-z0-9]+)*", name) or len(name) > 64:
        failures.append(f"{d.name}/SKILL.md: invalid name {name!r} (want ^[a-z0-9]+(-[a-z0-9]+)*$, <=64 chars)")
    if name != d.name:
        failures.append(f"{d.name}/SKILL.md: frontmatter name {name!r} != directory name {d.name!r}")
    if not desc or len(desc) > 1024:
        failures.append(f"{d.name}/SKILL.md: description is required and must be <=1024 chars")
    if name in seen:
        failures.append(f"{d.name}/SKILL.md: duplicate skill name {name!r} (also in {seen[name]})")
    seen[name] = d.name
for f in failures:
    print("FAIL:", f, file=sys.stderr)
sys.exit(1 if failures else 0)
PY
echo "ok: all skills/*/SKILL.md valid"

echo "== publish-to-cloud.py compiles and plans (dry-run, no network) =="
python3 -m py_compile scripts/publish-to-cloud.py
python3 scripts/publish-to-cloud.py >/dev/null 2>&1
echo "ok: publish-to-cloud.py compiles and dry-runs (no network, no API key)"

echo "== skills validation passed =="
