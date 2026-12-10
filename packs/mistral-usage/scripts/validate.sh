#!/bin/sh
# packs/mistral-usage/scripts/validate.sh — repo-only validation for the mistral-usage pack.
# Run by the root scripts/validate.sh dispatcher (cwd = repo root) as:
#   sh packs/mistral-usage/scripts/validate.sh
# Checks the plugin payload layout + package.json contract (name, ./tui export, plugin id)
# and that plugins/opencode-mistral-usage/ is self-contained — it doubles as the target of
#   opencode plugin add 'github:<owner>/agent-packs#<ref>::path:packs/mistral-usage/plugins/opencode-mistral-usage'
# so every non-relative import must be a node: builtin or a host-resolved package.
# With node >= 22.18 on PATH it also runs the dep-free `node --test` suite; with
# node_modules installed (npm ci) it runs `tsc --noEmit`. Never needs the network.
set -eu
PACK_DIR=$(cd "$(dirname "$0")/.." && pwd)
PLUGIN="$PACK_DIR/plugins/opencode-mistral-usage"

echo "-- mistral-usage: payload layout + package contract"
for f in package.json package-lock.json tsconfig.json LICENSE \
         src/tui.tsx src/lib/mistral.ts src/lib/format.ts \
         test/index.js test/format.test.ts test/mistral.test.ts; do
  [ -f "$PLUGIN/$f" ] || { echo "FAIL: missing plugins/opencode-mistral-usage/$f" >&2; exit 1; }
done
python3 - "$PLUGIN" <<'PY'
import json, os, sys
root = sys.argv[1]
p = json.load(open(os.path.join(root, "package.json"), encoding="utf-8"))
assert p["name"] == "opencode-mistral-usage", f"package name: {p['name']}"
tui = p["exports"]["./tui"]
assert os.path.isfile(os.path.join(root, tui)), f"exports['./tui'] -> {tui} missing"
src = open(os.path.join(root, tui), encoding="utf-8").read()
assert 'id: "opencode-mistral-usage"' in src, "Plugin.define id does not match the package name"
print("ok: package.json name + exports['./tui'] + Plugin.define id all agree")
PY

echo "-- mistral-usage: plugin dir is self-contained (the ::path: plugin-add target)"
python3 - "$PLUGIN" <<'PY'
import os, re, sys
root = sys.argv[1]
# host-resolved at runtime by OpenCode (same set driver-viz relies on)
allowed = ("@opencode/plugin", "@opentui/core", "@opentui/solid", "solid-js")
bad = []
for sub in ("src", "test"):
    for dirpath, _, files in os.walk(os.path.join(root, sub)):
        for fn in files:
            if not fn.endswith((".ts", ".tsx", ".js")):
                continue
            path = os.path.join(dirpath, fn)
            text = open(path, encoding="utf-8").read()
            specs = re.findall(r'(?:from|import)\s+"([^"]+)"', text)
            for spec in specs:
                if spec.startswith("."):
                    target = os.path.normpath(os.path.join(dirpath, spec))
                    if not any(os.path.isfile(target + ext) for ext in ("", ".ts", ".tsx", ".js")):
                        bad.append(f"{os.path.relpath(path, root)}: unresolved relative import {spec}")
                elif spec.startswith("node:"):
                    continue
                elif not any(spec == a or spec.startswith(a + "/") for a in allowed):
                    bad.append(f"{os.path.relpath(path, root)}: import is not a node: builtin or host-resolved package: {spec}")
if bad:
    for b in bad:
        print("FAIL: " + b, file=sys.stderr)
    sys.exit(1)
print("ok: all imports are relative, node: builtins, or host-resolved packages")
PY

if command -v node >/dev/null 2>&1; then
  node_major=$(node -p 'process.versions.node.split(".")[0]')
  node_minor=$(node -p 'process.versions.node.split(".")[1]')
  if [ "$node_major" -gt 22 ] || { [ "$node_major" = "22" ] && [ "$node_minor" -ge 18 ]; }; then
    (cd "$PLUGIN" && node --test test/)
    echo "ok: node --test test/ (node $(node --version), dep-free)"
  else
    echo "skip: node >= 22.18 required for TS type stripping (have $(node --version))"
  fi
  if [ -x "$PLUGIN/node_modules/.bin/tsc" ]; then
    (cd "$PLUGIN" && npm run typecheck)
    echo "ok: tsc --noEmit"
  else
    echo "skip: tsc --noEmit (run 'npm ci' in plugins/opencode-mistral-usage/ first)"
  fi
else
  echo "skip: node not on PATH — unit tests + typecheck not run"
fi
echo "-- mistral-usage: ok"
