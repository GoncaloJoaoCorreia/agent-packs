#!/bin/sh
# Repo-wide validation dispatcher for agent-packs.
# Runs: installer + release-pipeline script syntax (root install.sh,
# scripts/install-lib.sh, scripts/release-lib.sh, scripts/release-detect.sh, every
# packs/*/install.sh, every packs/*/scripts/release.sh), the pack contract (pack.conf
# metadata keys + pack-owned install.sh), a source-mode smoke install of every pack into
# a mktemp dest, release-lib unit tests, an assemble-manifest.py unit test, an OFFLINE
# release-mode installer E2E against a file:// fake release base, the open-driver pack's
# agent-scripts test suite, then every pack's own scripts/validate*.sh (e.g. the open-driver
# pack's validate.sh + validate-driver-viz.sh).
# Used by .github/workflows/test.yml and release.yml; also runnable locally:
#   ./scripts/validate.sh
# Requires: sh, python3, git (agent-scripts tests), ruby for the pack validators.
# The shellcheck pass is optional (skipped when the tool is absent).
set -eu
cd "$(dirname "$0")/.."

echo "== installer + release-pipeline syntax =="
sh -n install.sh
sh -n scripts/install-lib.sh
sh -n scripts/validate.sh
sh -n scripts/release-lib.sh
sh -n scripts/release-detect.sh
for s in packs/*/install.sh packs/*/scripts/release.sh; do
  [ -f "$s" ] || continue
  sh -n "$s"
done
python3 -m py_compile scripts/assemble-manifest.py
echo "ok: sh -n install.sh scripts/*.sh packs/*/install.sh packs/*/scripts/release.sh + py_compile assemble-manifest.py"
if command -v shellcheck >/dev/null 2>&1; then
  shellcheck install.sh scripts/install-lib.sh scripts/validate.sh scripts/release-lib.sh \
    scripts/release-detect.sh packs/*/install.sh packs/*/scripts/release.sh
  echo "ok: shellcheck on all installer + release scripts"
else
  echo "skip: shellcheck not installed"
fi

echo "== pack contract: pack.conf metadata-only + pack-owned install.sh =="
fail=0
for conf in packs/*/pack.conf; do
  [ -f "$conf" ] || continue
  pack=$(basename "$(dirname "$conf")")
  if ! (
    unset PACK_NAME PACK_DESCRIPTION PACK_DEFAULT_DEST PACK_META_PREFIX PACK_PREREQS \
          PACK_LEGACY_MANIFEST PACK_LEGACY_CLEANUP PACK_PAYLOAD PACK_SHIP_ONLY PACK_COMPOSE
    # shellcheck disable=SC1090
    . "$conf"
    for v in PACK_NAME PACK_DESCRIPTION PACK_DEFAULT_DEST PACK_META_PREFIX; do
      eval "val=\${$v:-}"
      [ -n "$val" ] || { echo "FAIL: $conf: missing required key $v" >&2; exit 1; }
    done
    [ "$PACK_NAME" = "$pack" ] || { echo "FAIL: $conf: PACK_NAME '$PACK_NAME' != pack dir '$pack'" >&2; exit 1; }
    for v in PACK_PAYLOAD PACK_SHIP_ONLY PACK_COMPOSE; do
      eval "val=\${$v:-}"
      [ -z "$val" ] || { echo "FAIL: $conf: removed key $v is still set — payload dirs live in packs/$pack/install.sh (PACK_PAYLOAD_DIRS)" >&2; exit 1; }
    done
  ); then
    fail=1
  fi
  if [ ! -f "packs/$pack/install.sh" ]; then
    echo "FAIL: packs/$pack/install.sh missing (the pack-owned installer)" >&2
    fail=1
    continue
  fi
  grep -q '^PACK_PAYLOAD_DIRS=' "packs/$pack/install.sh" \
    || { echo "FAIL: packs/$pack/install.sh: no PACK_PAYLOAD_DIRS declaration" >&2; fail=1; }
done
[ "$fail" = "0" ] || { echo "FAIL: pack contract" >&2; exit 1; }
echo "ok: all packs/*/pack.conf metadata-only, every pack has install.sh + PACK_PAYLOAD_DIRS"

echo "== source-mode smoke install of every pack into a mktemp dest =="
smoke_tmp=$(mktemp -d)
trap 'rm -rf "$smoke_tmp"' EXIT
for conf in packs/*/pack.conf; do
  [ -f "$conf" ] || continue
  pack=$(basename "$(dirname "$conf")")
  dest="$smoke_tmp/$pack"
  sh install.sh --source --dest "$dest" "$pack" >/dev/null
  prefix=$(
    (
      unset PACK_META_PREFIX
      # shellcheck disable=SC1090
      . "$conf"
      printf '%s' "${PACK_META_PREFIX:-}"
    )
  )
  [ -n "$prefix" ] || { echo "FAIL: $conf: no PACK_META_PREFIX" >&2; exit 1; }
  [ -f "$dest/$prefix.manifest" ] || { echo "FAIL: $pack: $dest/$prefix.manifest missing after smoke install" >&2; exit 1; }
  [ -s "$dest/$prefix.manifest" ] || { echo "FAIL: $pack: $dest/$prefix.manifest is empty" >&2; exit 1; }
  [ -f "$dest/$prefix.version" ] || { echo "FAIL: $pack: $dest/$prefix.version missing after smoke install" >&2; exit 1; }
  echo "ok: $pack -> $dest ($prefix.manifest + $prefix.version written)"
done

echo "== non-interactive contract: no TTY + no pack args -> exit 2 (no silent default) =="
# stdout redirected to /dev/null so [ -t 1 ] is false even on an interactive terminal
if sh install.sh --source </dev/null >/dev/null 2>"$smoke_tmp/notty.err"; then
  echo "FAIL: no-TTY no-args install.sh --source should exit non-zero" >&2
  exit 1
fi
grep -q 'no TTY and no pack arguments' "$smoke_tmp/notty.err" \
  || { echo "FAIL: missing the clear no-TTY message:" >&2; cat "$smoke_tmp/notty.err" >&2; exit 1; }
echo "ok: no-TTY no-args exits 2 with a clear message"
if sh install.sh --source --plain </dev/null >/dev/null 2>&1; then
  echo "FAIL: no-TTY no-args --plain should exit non-zero" >&2
  exit 1
fi
echo "ok: --plain with no TTY + no args also exits 2"
sh install.sh --source --plain --dest "$smoke_tmp/plain-cfg" open-driver >/dev/null 2>&1 \
  || { echo "FAIL: --plain with explicit pack args must install non-interactively" >&2; exit 1; }
[ -f "$smoke_tmp/plain-cfg/agent-packs.open-driver.manifest" ] \
  || { echo "FAIL: --plain args install missing meta files" >&2; exit 1; }
echo "ok: --plain with pack args installs non-interactively"

echo "== TUI picker smoke (pty via script(1), skipped when unavailable) =="
if command -v script >/dev/null 2>&1; then
  # the TUI starts its cursor on the first pack (packs/*/pack.conf in LC_ALL=C sort order)
  tui_first=$(for c in packs/*/pack.conf; do basename "$(dirname "$c")"; done | LC_ALL=C sort | head -n 1)
  tui_first_prefix=$(
    (
      unset PACK_META_PREFIX
      # shellcheck disable=SC1090
      . "packs/$tui_first/pack.conf"
      printf '%s' "${PACK_META_PREFIX:-}"
    )
  )
  printf ' \r' | script -qec "sh install.sh --source --dest \"$smoke_tmp/tui-cfg\"" /dev/null >/dev/null 2>&1
  [ -f "$smoke_tmp/tui-cfg/$tui_first_prefix.manifest" ] \
    || { echo "FAIL: TUI space+enter did not install the selected (first) pack ($tui_first)" >&2; exit 1; }
  echo "ok: TUI toggle+confirm installs the selected pack ($tui_first)"
  rc=0
  printf 'q' | script -qec "sh install.sh --source --dest \"$smoke_tmp/tui-abort\"" /dev/null >/dev/null 2>&1 || rc=$?
  [ "$rc" = "2" ] || { echo "FAIL: TUI q-abort should exit 2 (got $rc)" >&2; exit 1; }
  [ ! -e "$smoke_tmp/tui-abort/$tui_first_prefix.manifest" ] \
    || { echo "FAIL: TUI q-abort must not install anything" >&2; exit 1; }
  echo "ok: TUI q aborts with exit 2 and installs nothing"
else
  echo "skip: script(1) not available"
fi

echo "== release-lib unit tests (path classification + conventional-commit bumps) =="
# shellcheck disable=SC1091
. scripts/release-lib.sh
rl_fail=0
rl_check() { # <desc> <got> <want>
  if [ "$2" = "$3" ]; then
    echo "ok: $1"
  else
    echo "FAIL: $1: got [$2] want [$3]" >&2
    rl_fail=1
  fi
}
rl_check "classify payload path"   "$(ap_classify_path packs/open-driver/agents/driver.md open-driver)" pack
rl_check "classify pack scripts/"  "$(ap_classify_path packs/open-driver/scripts/validate.sh open-driver)" docs
rl_check "classify pack docs/"     "$(ap_classify_path packs/open-driver/docs/x.md open-driver)" docs
rl_check "classify pack README"    "$(ap_classify_path packs/open-driver/README.md open-driver)" docs
rl_check "classify other pack"     "$(ap_classify_path packs/skills/skills/x.md open-driver)" other
rl_check "classify infra install"  "$(ap_classify_path install.sh open-driver)" infra
rl_check "classify infra scripts"  "$(ap_classify_path scripts/validate.sh open-driver)" infra
rl_check "classify infra workflow" "$(ap_classify_path .github/workflows/test.yml open-driver)" infra
rl_check "classify packs/README"   "$(ap_classify_path packs/README.md open-driver)" infra
rl_check "classify root docs"      "$(ap_classify_path README.md open-driver)" docs
rl_check "bump feat"               "$(ap_bump_of_message 'feat(open-driver): add x')" minor
rl_check "bump feat bare"          "$(ap_bump_of_message 'feat: add x')" minor
rl_check "bump fix"                "$(ap_bump_of_message 'fix(skills): repair y')" patch
rl_check "bump bang"               "$(ap_bump_of_message 'feat!: drop z')" major
rl_check "bump scope bang"         "$(ap_bump_of_message 'fix(core)!: drop z')" major
rl_check "bump BREAKING footer"    "$(ap_bump_of_message 'refactor: x

BREAKING CHANGE: y')" major
rl_check "bump chore"              "$(ap_bump_of_message 'chore: tidy')" none
rl_check "highest minor>patch"     "$(ap_highest_bump minor patch)" minor
rl_check "highest major>minor"     "$(ap_highest_bump major minor)" major
rl_check "highest none"            "$(ap_highest_bump none none)" none
rl_check "semver patch"            "$(ap_semver_bump v2.1.1 patch)" v2.1.2
rl_check "semver minor"            "$(ap_semver_bump v2.1.1 minor)" v2.2.0
rl_check "semver major"            "$(ap_semver_bump 2.1.1 major)" v3.0.0
[ "$rl_fail" = "0" ] || { echo "FAIL: release-lib unit tests" >&2; exit 1; }
echo "ok: release-lib classification + bumps"

echo "== release-detect.sh output contract (packs= is cleanly word-separated) =="
# regression: a trailing space in packs= broke the workflow's [ "$packs" = "all" ] check,
# so "all" was never expanded and the build loop ran `packs/all/scripts/release.sh`
rd_tmp="$smoke_tmp/release-detect"
git init -q "$rd_tmp"
mkdir -p "$rd_tmp/packs/alpha" "$rd_tmp/scripts"
: > "$rd_tmp/packs/alpha/pack.conf"; : > "$rd_tmp/scripts/a.sh"
git -C "$rd_tmp" add -A
git -C "$rd_tmp" -c commit.gpgsign=false -c user.email=validate@local -c user.name=validate commit -qm base
: > "$rd_tmp/scripts/b.sh"   # infra path -> every pack
git -C "$rd_tmp" add -A
git -C "$rd_tmp" -c commit.gpgsign=false -c user.email=validate@local -c user.name=validate commit -qm infra
det=$(REPO_ROOT="$rd_tmp" BASELINE="HEAD~1" sh "$PWD/scripts/release-detect.sh")
det_release=$(printf '%s\n' "$det" | sed -n 's/^release=//p')
det_packs=$(printf '%s\n' "$det" | sed -n 's/^packs=//p')
[ "$det_release" = "1" ] || { echo "FAIL: release-detect: release='$det_release' want 1" >&2; exit 1; }
[ "$det_packs" = "all" ] || { echo "FAIL: release-detect: packs=[$det_packs] want exactly 'all' (no leading/trailing space)" >&2; exit 1; }
echo "ok: infra diff -> release=1 packs=all (exact)"
: > "$rd_tmp/packs/alpha/payload.txt"   # pack payload path -> just that pack
git -C "$rd_tmp" add -A
git -C "$rd_tmp" -c commit.gpgsign=false -c user.email=validate@local -c user.name=validate commit -qm payload
det2=$(REPO_ROOT="$rd_tmp" BASELINE="HEAD~1" sh "$PWD/scripts/release-detect.sh")
det2_packs=$(printf '%s\n' "$det2" | sed -n 's/^packs=//p')
[ "$det2_packs" = "alpha" ] || { echo "FAIL: release-detect: packs=[$det2_packs] want 'alpha'" >&2; exit 1; }
echo "ok: payload diff -> packs=alpha (exact)"
rm -rf "$rd_tmp"

echo "== ap_release_pack version seeding (first release v1.0.0 / PACK_PREV_VERSION seed) =="
ap_tmp="$smoke_tmp/release-pack"
git init -q "$ap_tmp"
mkdir -p "$ap_tmp/packs/alpha" "$ap_tmp/scripts"
: > "$ap_tmp/packs/alpha/pack.conf"; echo x > "$ap_tmp/packs/alpha/payload.txt"; : > "$ap_tmp/scripts/install-lib.sh"
git -C "$ap_tmp" add -A
git -C "$ap_tmp" -c commit.gpgsign=false -c user.email=validate@local -c user.name=validate commit -qm 'chore: base'
git -C "$ap_tmp" tag v2026.12.9   # CalVer repo cursor — must NOT seed the pack version
echo y > "$ap_tmp/packs/alpha/payload.txt"
git -C "$ap_tmp" add -A
git -C "$ap_tmp" -c commit.gpgsign=false -c user.email=validate@local -c user.name=validate commit -qm 'feat(alpha): x'
ap_meta_version() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$1"; }
# first release: PACK_PREV_VERSION unset -> exactly v1.0.0, regardless of repo tag / feat commit
( unset PACK_PREV_VERSION; ap_release_pack alpha "$ap_tmp" "$ap_tmp/out1" >/dev/null )
v=$(ap_meta_version "$ap_tmp/out1/alpha.meta.json")
[ "$v" = "v1.0.0" ] || { echo "FAIL: ap_release_pack first release: got $v want v1.0.0" >&2; exit 1; }
echo "ok: first release (PACK_PREV_VERSION unset) is v1.0.0 even with a CalVer tag + feat commit"
# seeded: PACK_PREV_VERSION=v2.2.0 + feat since the tag -> minor -> v2.3.0
( PACK_PREV_VERSION=v2.2.0 ap_release_pack alpha "$ap_tmp" "$ap_tmp/out2" >/dev/null )
v=$(ap_meta_version "$ap_tmp/out2/alpha.meta.json")
[ "$v" = "v2.3.0" ] || { echo "FAIL: ap_release_pack seeded feat: got $v want v2.3.0" >&2; exit 1; }
echo "ok: PACK_PREV_VERSION=v2.2.0 + feat -> v2.3.0 (repo tag not used as seed)"
git -C "$ap_tmp" tag v2026.12.10
echo z > "$ap_tmp/packs/alpha/payload.txt"
git -C "$ap_tmp" add -A
git -C "$ap_tmp" -c commit.gpgsign=false -c user.email=validate@local -c user.name=validate commit -qm 'fix(alpha): y'
( PACK_PREV_VERSION=v2.2.0 ap_release_pack alpha "$ap_tmp" "$ap_tmp/out3" >/dev/null )
v=$(ap_meta_version "$ap_tmp/out3/alpha.meta.json")
[ "$v" = "v2.2.1" ] || { echo "FAIL: ap_release_pack seeded fix: got $v want v2.2.1" >&2; exit 1; }
echo "ok: PACK_PREV_VERSION=v2.2.0 + fix -> v2.2.1"
# invalid seed -> hard fail
if ( PACK_PREV_VERSION=banana ap_release_pack alpha "$ap_tmp" "$ap_tmp/out4" ) 2>/dev/null; then
  echo "FAIL: ap_release_pack accepted PACK_PREV_VERSION=banana" >&2; exit 1
fi
echo "ok: invalid PACK_PREV_VERSION fails cleanly"
rm -rf "$ap_tmp"

echo "== assemble-manifest.py unit test (changed + carried-over entries) =="
am_tmp="$smoke_tmp/assemble"
mkdir -p "$am_tmp/artifacts/packs" "$am_tmp/repo/packs/alpha" "$am_tmp/repo/packs/beta"
touch "$am_tmp/repo/packs/alpha/pack.conf" "$am_tmp/repo/packs/beta/pack.conf"
printf '%s\n' '{"version":"1.2.3","description":"alpha pack","asset":"alpha.tar.gz","sha256":"deadbeef"}' > "$am_tmp/artifacts/alpha.meta.json"
printf '%s\n' '{"schema":1,"release":"v9.9.8","packs":{"beta":{"version":"0.1.0","description":"beta pack","asset":"beta.tar.gz","sha256":"cafe"}}}' > "$am_tmp/prev.json"
python3 scripts/assemble-manifest.py --out "$am_tmp/manifest.json" --release v9.9.9 \
  --artifacts "$am_tmp/artifacts" --changed alpha --repo-root "$am_tmp/repo" \
  --prev-manifest "$am_tmp/prev.json" >/dev/null
python3 - "$am_tmp/manifest.json" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
assert m["schema"] == 1 and m["release"] == "v9.9.9", m
assert set(m) == {"schema", "release", "packs"}, m
assert m["packs"]["alpha"]["version"] == "1.2.3", m
assert m["packs"]["beta"]["version"] == "0.1.0", m  # carried over from the previous release
for name, e in m["packs"].items():
    assert set(e) == {"asset", "description", "sha256", "version"}, (name, e)
    assert e["asset"] == f"{name}.tar.gz" and "/" not in e["asset"], (name, e)
print("ok: manifest schema (schema/release/packs + entry keys) and changed + carried-over entries")
PY

echo "== assemble-manifest.py history.json (cumulative + fresh start) =="
# carried-over history: beta's old entry is preserved, alpha's new version maps to the new tag
printf '%s\n' '{"schema":1,"packs":{"beta":{"0.1.0":"v9.9.8"}}}' > "$am_tmp/history.prev.json"
python3 scripts/assemble-manifest.py --out "$am_tmp/manifest.json" --release v9.9.9 \
  --artifacts "$am_tmp/artifacts" --changed alpha --repo-root "$am_tmp/repo" \
  --prev-manifest "$am_tmp/prev.json" \
  --history-out "$am_tmp/history.json" --prev-history "$am_tmp/history.prev.json" >/dev/null
python3 - "$am_tmp/history.json" <<'PY'
import json, sys
h = json.load(open(sys.argv[1]))
assert h["schema"] == 1 and set(h) == {"schema", "packs"}, h
assert h["packs"]["alpha"] == {"1.2.3": "v9.9.9"}, h   # new entry at the new tag
assert h["packs"]["beta"] == {"0.1.0": "v9.9.8"}, h     # carried over untouched
print("ok: history.json accumulates pack@version -> tag across releases")
PY
# fresh start: no previous history -> only the changed packs' entries
python3 scripts/assemble-manifest.py --out "$am_tmp/manifest.json" --release v9.9.9 \
  --artifacts "$am_tmp/artifacts" --changed alpha --repo-root "$am_tmp/repo" \
  --prev-manifest "$am_tmp/prev.json" --history-out "$am_tmp/history-fresh.json" >/dev/null
python3 - "$am_tmp/history-fresh.json" <<'PY'
import json, sys
h = json.load(open(sys.argv[1]))
assert h == {"schema": 1, "packs": {"alpha": {"1.2.3": "v9.9.9"}}}, h
print("ok: history.json starts fresh when there is no previous history")
PY

echo "== docs: no stale references to the pre-manifest release flow =="
# .plan/ is gitignored scratch from old driver runs — excluded
if grep -rnE '\bPACK_COMPOSE\b|\bPACK_PAYLOAD\b|\bPACK_SHIP_ONLY\b|agent-packs\.tar\.gz|opencode-agents\.tar\.gz|SHA256SUMS|packs/opencode/|packs/vibe-acp/|packs/vibe-skills/' \
   --include='*.md' README.md AGENTS.md packs/ | grep -v '/\.plan/'; then
  echo "FAIL: stale references to agent-packs.tar.gz / PACK_COMPOSE / PACK_PAYLOAD / PACK_SHIP_ONLY / legacy assets / renamed pack paths in docs" >&2
  exit 1
fi
echo "ok: no stale release-flow references in README/AGENTS/pack docs"

echo "== release-mode installer E2E (offline, file:// fake release base) =="
e2e="$smoke_tmp/release-e2e"
mkdir -p "$e2e"
# build the open-driver pack tarball + meta fragment with the REAL pack release script
# (PACK_PREV_VERSION set -> bump-from-prev path; without it the pack builds as v1.0.0)
REPO_ROOT="$PWD" OUT_DIR="$e2e/artifacts" PACK_PREV_VERSION="v2.1.1" sh packs/open-driver/scripts/release.sh
# first-release path: no PACK_PREV_VERSION -> meta version is exactly v1.0.0
env -u PACK_PREV_VERSION REPO_ROOT="$PWD" OUT_DIR="$e2e/artifacts-first" sh packs/open-driver/scripts/release.sh >/dev/null
first_v=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$e2e/artifacts-first/open-driver.meta.json")
[ "$first_v" = "v1.0.0" ] || { echo "FAIL: first-release build version '$first_v' != v1.0.0" >&2; exit 1; }
echo "ok: pack release.sh without PACK_PREV_VERSION builds as v1.0.0 (first release)"
python3 scripts/assemble-manifest.py --out "$e2e/artifacts/manifest.json" --release v9.9.9 \
  --artifacts "$e2e/artifacts" --changed open-driver --repo-root "$PWD" \
  --history-out "$e2e/artifacts/history.json" >/dev/null
# lay out the fake release base (latest/download + download/<tag>) and fake releases API
mkdir -p "$e2e/rel/latest/download" "$e2e/rel/download/v9.9.9" "$e2e/api"
cp "$e2e/artifacts/manifest.json" "$e2e/rel/latest/download/manifest.json"
cp "$e2e/artifacts/manifest.json" "$e2e/rel/download/v9.9.9/manifest.json"
# fake cumulative history.json: the built version lives at v9.9.9, v2.1.1 at v9.9.8
python3 - "$e2e/artifacts/manifest.json" "$e2e/artifacts/history.json" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
nv = m["packs"]["open-driver"]["version"]
h = json.load(open(sys.argv[2]))
h["packs"]["open-driver"]["v2.1.1"] = "v9.9.8"
json.dump(h, open(sys.argv[2], "w"), indent=2, sort_keys=True, ensure_ascii=False)
PY
cp "$e2e/artifacts/history.json" "$e2e/rel/latest/download/history.json"
cp "$e2e/artifacts/history.json" "$e2e/rel/download/v9.9.9/history.json"
# release assets are bare filenames (gh upload keeps only the basename)
cp "$e2e/artifacts/packs/open-driver.tar.gz" "$e2e/rel/latest/download/"
cp "$e2e/artifacts/packs/open-driver.tar.gz" "$e2e/rel/download/v9.9.9/"
# an older release tag (v9.9.8) with the same tarball but an older pack version — used by
# the pinned and TUI version-cycling tests
mkdir -p "$e2e/rel/download/v9.9.8"
sha_old=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["packs"]["open-driver"]["sha256"])' "$e2e/artifacts/manifest.json")
python3 - "$e2e/rel/download/v9.9.8/manifest.json" "$sha_old" <<'PY'
import json, sys
out, sha = sys.argv[1], sys.argv[2]
entry = {"asset": "open-driver.tar.gz", "description": "open-driver pack",
         "sha256": sha, "version": "v2.1.1"}
json.dump({"schema": 1, "release": "v9.9.8", "packs": {"open-driver": entry}},
          open(out, "w"), indent=2, sort_keys=True, ensure_ascii=False)
PY
cp "$e2e/artifacts/packs/open-driver.tar.gz" "$e2e/rel/download/v9.9.8/"
# pretty-printed like the real GitHub API (one "tag_name" per line — resolve_tag parses per line)
printf '%s\n' '[' '  {' '    "tag_name": "v9.9.9"' '  },' '  {' '    "tag_name": "v9.9.8"' '  }' ']' > "$e2e/api/releases"
# tarball hygiene: pack installer + vendored lib ship, repo-only scripts/ stripped
tar -tzf "$e2e/artifacts/packs/open-driver.tar.gz" | grep -qxF open-driver/install.sh \
  || { echo "FAIL: pack tarball missing open-driver/install.sh" >&2; exit 1; }
tar -tzf "$e2e/artifacts/packs/open-driver.tar.gz" | grep -qxF open-driver/install-lib.sh \
  || { echo "FAIL: pack tarball missing vendored open-driver/install-lib.sh" >&2; exit 1; }
tar -tzf "$e2e/artifacts/packs/open-driver.tar.gz" | grep -qxF open-driver/pack.conf \
  || { echo "FAIL: pack tarball missing open-driver/pack.conf" >&2; exit 1; }
if tar -tzf "$e2e/artifacts/packs/open-driver.tar.gz" | grep -Eq '(^|/)open-driver/(scripts|docs)/|(^|/)open-driver/(README|AGENTS)\.md|(^|/)plugins/[^/]+/test/|node_modules|(^|/)(\.agent|__pycache__)/'; then
  echo "FAIL: pack tarball carries repo-only paths" >&2
  exit 1
fi
echo "ok: pack tarball is payload-only with vendored install-lib.sh"
AGENT_PACKS_RELEASE_BASE="file://$e2e/rel" AGENT_PACKS_API="file://$e2e/api" \
  sh install.sh --release --dest "$e2e/cfg" open-driver >/dev/null
want=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["packs"]["open-driver"]["version"])' "$e2e/rel/latest/download/manifest.json")
got=$(cat "$e2e/cfg/agent-packs.open-driver.version")
[ "$got" = "$want" ] || { echo "FAIL: release-mode install version '$got' != manifest '$want'" >&2; exit 1; }
[ -f "$e2e/cfg/agents/driver.md" ] || { echo "FAIL: release-mode install missing agents/driver.md" >&2; exit 1; }
[ -f "$e2e/cfg/agent-packs.open-driver.manifest" ] || { echo "FAIL: release-mode install missing manifest" >&2; exit 1; }
echo "ok: install.sh --release installs open-driver $want from the fake latest release"
AGENT_PACKS_RELEASE_BASE="file://$e2e/rel" AGENT_PACKS_API="file://$e2e/api" \
  sh install.sh --release --list | grep -q "open-driver $want" \
  || { echo "FAIL: --release --list does not show open-driver $want" >&2; exit 1; }
echo "ok: --release --list shows packs with versions"
AGENT_PACKS_RELEASE_BASE="file://$e2e/rel" AGENT_PACKS_API="file://$e2e/api" \
  sh install.sh --release --dest "$e2e/cfg2" open-driver@v9.9.9 >/dev/null
[ "$(cat "$e2e/cfg2/agent-packs.open-driver.version")" = "$want" ] \
  || { echo "FAIL: open-driver@v9.9.9 pinned install version mismatch" >&2; exit 1; }
echo "ok: pack@version pinned install resolves via the releases API + tag manifest"
# pack-version pins resolve through history.json (0 API calls): old version -> v9.9.8, latest -> v9.9.9
AGENT_PACKS_RELEASE_BASE="file://$e2e/rel" AGENT_PACKS_API="file://$e2e/api" \
  sh install.sh --release --dest "$e2e/cfg-hist" open-driver@v2.1.1 >/dev/null
[ "$(cat "$e2e/cfg-hist/agent-packs.open-driver.version")" = "v2.1.1" ] \
  || { echo "FAIL: open-driver@v2.1.1 history pin version mismatch" >&2; exit 1; }
echo "ok: pack-version pin @v2.1.1 resolves via history.json to the v9.9.8 release"
AGENT_PACKS_RELEASE_BASE="file://$e2e/rel" AGENT_PACKS_API="file://$e2e/api" \
  sh install.sh --release --dest "$e2e/cfg-hist2" "open-driver@$want" >/dev/null
[ "$(cat "$e2e/cfg-hist2/agent-packs.open-driver.version")" = "$want" ] \
  || { echo "FAIL: open-driver@$want history pin (latest) mismatch" >&2; exit 1; }
echo "ok: pack-version pin @$want resolves via history.json to the v9.9.9 release"
if AGENT_PACKS_RELEASE_BASE="file://$e2e/rel" AGENT_PACKS_API="file://$e2e/api" \
   sh install.sh --release --dest "$e2e/cfg3" open-driver@v0.0.1 >/dev/null 2>&1; then
  echo "FAIL: open-driver@v0.0.1 (unknown version) should have failed" >&2
  exit 1
fi
echo "ok: unknown pack@version fails cleanly"
if sh install.sh --source --dest "$e2e/cfg4" open-driver@1.0.0 >/dev/null 2>&1; then
  echo "FAIL: pack@version in --source mode should have failed" >&2
  exit 1
fi
echo "ok: pack@version rejected in --source mode"
if command -v script >/dev/null 2>&1; then
  # TUI in release mode: left-arrow cycles open-driver @latest -> @v9.9.8, space toggles, enter
  printf '\033[D \r' | script -qec "env AGENT_PACKS_RELEASE_BASE=\"file://$e2e/rel\" AGENT_PACKS_API=\"file://$e2e/api\" sh install.sh --release --dest \"$e2e/cfg-tui\"" /dev/null >/dev/null 2>&1 || true
  [ "$(cat "$e2e/cfg-tui/agent-packs.open-driver.version" 2>/dev/null)" = "v2.1.1" ] \
    || { echo "FAIL: TUI version cycling did not pin open-driver to the v9.9.8 release (version file: $(cat "$e2e/cfg-tui/agent-packs.open-driver.version" 2>/dev/null))" >&2; exit 1; }
  echo "ok: TUI left/right cycles the pack version across manifest history (installed v2.1.1 from v9.9.8)"
else
  echo "skip: script(1) not available — TUI release-mode cycling not smoke-tested"
fi

echo "== open-driver pack agent-scripts tests =="
sh packs/open-driver/agent-scripts/tests/run-tests.sh

echo "== per-pack validators =="
for v in packs/*/scripts/validate*.sh; do
  [ -f "$v" ] || continue
  pack=$(basename "$(dirname "$(dirname "$v")")")
  echo "-- pack '$pack': $v"
  sh "$v"
done

echo "== all validations passed =="
