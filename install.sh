#!/bin/sh
# agent-packs installer — ORCHESTRATOR. Each pack owns its install logic in
# packs/<name>/install.sh (shared mechanics in scripts/install-lib.sh); this script
# handles mode detection, pack discovery/selection, and dispatch to the pack
# installers, ending with a per-pack OK/FAILED summary.
#
#   source  (default inside a local checkout): the script sits next to .git/ and packs/,
#           so it installs by COPYING from the checkout. Nothing is built or compiled.
#
#   release (standalone, e.g. `curl -fsSL <raw-url>/install.sh | sh`): fetches the latest
#           release's manifest.json from releases/latest/download/ (0 API calls), then per
#           selected pack downloads its <name>.tar.gz from the release, verifies the
#           sha256 against the manifest entry, extracts, and dispatches to the pack's
#           vendored install.sh. PACK@<version> pins a PACK VERSION (semver, the version
#           shown by --list and the picker) — resolved via the latest release's
#           history.json (pack@version -> release tag, 0 API calls), falling back to an
#           exact release-tag match and a manifest scan. Release tags are internal CalVer
#           cursors and are never shown to users.
#
# Usage: install.sh [PACK[@VERSION] ...] [--source|--release] [--dest DIR] [--no-plugin] [--list] [-h|--help]
#
#   PACK ...    packs to install, by name, optionally pinned as PACK@<pack version> (release
#               mode only), or "all". Given on the command line, never prompts.
#               With no PACK args and a TTY, an interactive picker TUI opens (reads
#               /dev/tty, so it works with `curl ... | sh`; modern terminal: UTF-8,
#               256 colors, alternate screen); --plain forces the numbered prompt.
#               No TTY + no PACK args -> exit 2 (no silent default pack).
#   --list      list the available packs (with versions in release mode) and exit
#   --plain     force the numbered multi-select prompt instead of the TUI
#   --source    install from the local checkout this script lives in (auto-detected when
#               .git/ and packs/ sit next to the script)
#   --release   install from the latest GitHub release (default when run standalone, e.g.
#               via curl | sh)
#   --dest DIR  install target — only allowed with a single pack; every pack otherwise
#               installs into its own PACK_DEFAULT_DEST
#   --no-plugin skip every pack's plugins/ payload dir
#
# Release payload: each GitHub release carries manifest.json ({schema, release, packs:
# {<name>: {version, description, asset, sha256}}}) plus one <name>.tar.gz per pack
# (top-level <name>/ with payload + pack.conf + install.sh + vendored install-lib.sh).
# Each pack is described by packs/<name>/pack.conf (metadata) and installed by
# packs/<name>/install.sh — see packs/README.md for the contract.
#
# Dispatch: for each selected pack this script runs, with AGENT_PACKS_ROOT=<payload root>:
#   sh <payload-root>/<name>/install.sh check                          # prereqs + warnings,
#                                                                      # before any dest is touched
#   sh <payload-root>/<name>/install.sh install <dest> <version> [--no-plugin]
# The pack installer writes <PACK_META_PREFIX>.version + <PACK_META_PREFIX>.manifest into
# the dest; the manifest drives stale-file cleanup on reinstall and also processes the
# legacy PACK_LEGACY_MANIFEST once, then removes it.
set -eu
unset CDPATH  # keep `cd` output clean when resolving SCRIPT_DIR below

REPO="GoncaloJoaoCorreia/agent-packs"
# overridable for the offline self-tests in scripts/validate.sh (file:// bases)
RELEASE_BASE="${AGENT_PACKS_RELEASE_BASE:-https://github.com/${REPO}/releases}"
API_BASE="${AGENT_PACKS_API:-https://api.github.com/repos/${REPO}}"

MODE="auto"
DEST=""            # empty = per-pack PACK_DEFAULT_DEST
INSTALL_PLUGIN=1
DO_LIST=0
DO_PLAIN=0         # --plain forces the numbered prompt instead of the TUI
PACKS=""           # selected pack names, space-separated

usage() {
  cat <<EOF
agent-packs installer — installs harness packs (see packs/README.md)

Usage: install.sh [PACK[@VERSION] ...] [--source|--release] [--dest DIR] [--no-plugin] [--plain] [--list] [-h|--help]

  PACK ...    pack names to install, optionally pinned as PACK@<version> (release mode
              only), or "all". Given on the command line, never prompts. With no PACK
              args and a TTY, an interactive picker TUI opens (reads /dev/tty, so it
              works with \`curl ... | sh\`; modern terminal: UTF-8 + 256 colors).
              No TTY + no PACK args -> exit 2.
  --list      list available packs (with versions in release mode) and exit
  --plain     force the numbered multi-select prompt instead of the TUI
  --source    install from the local checkout this script lives in (auto-detected
              when .git/ and packs/ sit next to the script)
  --release   install from the latest GitHub release (default when run standalone, e.g.
              via curl | sh)
  --dest DIR  install target (single pack only; default: the pack's PACK_DEFAULT_DEST)
  --no-plugin skip each pack's plugins/ payload dir

Release payload: manifest.json + <name>.tar.gz per pack from releases/latest/download/
(or releases/download/<tag>/ for a resolved PACK@<pack version> pin — the tag comes from
history.json and stays internal).
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --source)    MODE="source" ;;
    --release)   MODE="release" ;;
    --dest)      DEST="${2:?install.sh: --dest needs a DIR}"; shift ;;
    --no-plugin) INSTALL_PLUGIN=0 ;;
    --plain)     DO_PLAIN=1 ;;
    --list)      DO_LIST=1 ;;
    -h|--help)   usage; exit 0 ;;
    -*) echo "install.sh: unknown argument: $1" >&2; usage >&2; exit 2 ;;
    *)  PACKS="${PACKS:+$PACKS }$1" ;;
  esac
  shift
done

# tui_leave — restore the terminal (cursor visible + main screen + original stty)
tui_leave() {
  printf '\033[?25h\033[?1049l' > /dev/tty 2>/dev/null || true
  if [ -n "${TUI_OLD:-}" ]; then
    stty "$TUI_OLD" < /dev/tty 2>/dev/null || true
    TUI_OLD=""
  fi
}

# single exit trap: restore the TTY if the TUI put it in raw mode / alt screen, clean the release tmpdir
cleanup() {
  if [ -n "${TUI_OLD:-}" ]; then
    tui_leave
  fi
  if [ -n "${TMP:-}" ]; then
    rm -rf "$TMP"
  fi
}
trap cleanup EXIT INT TERM

# When piped (`curl ... | sh`), $0 is "sh" — not a file — so auto-detect falls to release mode.
SCRIPT_DIR=""
if [ -f "$0" ]; then
  SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
fi
if [ "$MODE" = "auto" ]; then
  if [ -n "$SCRIPT_DIR" ] && [ -d "$SCRIPT_DIR/.git" ] && [ -d "$SCRIPT_DIR/packs" ]; then
    MODE="source"
  else
    MODE="release"
  fi
fi

# release mode needs curl + a sha256 tool before any download (fail fast)
if [ "$MODE" = "release" ]; then
  command -v curl >/dev/null 2>&1 || { echo "install.sh: curl is required in release mode" >&2; exit 1; }
fi
if command -v shasum >/dev/null 2>&1; then
  SHA_CHECK="shasum -a 256 -c"     # macOS
elif command -v sha256sum >/dev/null 2>&1; then
  SHA_CHECK="sha256sum -c"          # Linux
else
  echo "install.sh: need shasum (macOS) or sha256sum (Linux) for checksum verification" >&2
  exit 1
fi

# ---- manifest.json helpers (release mode) --------------------------------------
# The manifest layout is fixed (python json.dump indent=2, sort_keys=True — see
# scripts/assemble-manifest.py), so plain awk can parse it:
#   { "schema": 1, "release": "vX.Y.Z", "packs": { "<name>": { "asset": ..., ... } } }

# mf_packs <manifest.json> — print pack names, one per line
mf_packs() {
  awk '
    /"packs": *\{/ { inp=1; next }
    inp && /^  \}/ { inp=0; next }
    inp && match($0, /^    "[^"]+": *\{/) {
      s = substr($0, RSTART, RLENGTH); sub(/^    "/, "", s); sub(/": *\{$/, "", s)
      print s
    }' "$1"
}

# mf_get <manifest.json> <pack> <field> — print the field value ("" when absent)
mf_get() {
  awk -v want="$2" -v field="$3" '
    /"packs": *\{/ { inp=1; next }
    inp && /^  \}/ { inp=0; next }
    inp && match($0, /^    "[^"]+": *\{/) {
      cur = substr($0, RSTART, RLENGTH); sub(/^    "/, "", cur); sub(/": *\{$/, "", cur)
      next
    }
    inp && cur == want && match($0, /^      "[^"]+": *"/) {
      line = $0
      match(line, /"[^"]+"/)
      key = substr(line, RSTART + 1, RLENGTH - 2)
      if (key != field) next
      rest = substr(line, RSTART + RLENGTH)
      sub(/^ *: */, "", rest); sub(/^"/, "", rest); sub(/",? *$/, "", rest)
      print rest
      exit
    }' "$1"
}

# hist_get <history.json> <pack> <version> — print the release tag mapped to pack@version
# ("" when absent). Same fixed layout as manifest.json: {"schema": 1, "packs": {<name>:
# {<version>: <tag>}}} written with indent=2, sort_keys=True.
hist_get() {
  awk -v want="$2" -v ver="$3" '
    /"packs": *\{/ { inp=1; next }
    inp && /^  \}/ { inp=0; next }
    inp && match($0, /^    "[^"]+": *\{/) {
      cur = substr($0, RSTART, RLENGTH); sub(/^    "/, "", cur); sub(/": *\{$/, "", cur)
      next
    }
    inp && cur == want && match($0, /^      "[^"]+": *"[^"]*"/) {
      line = $0
      match(line, /"[^"]+"/)
      key = substr(line, RSTART + 1, RLENGTH - 2)
      if (key != ver) next
      rest = substr(line, RSTART + RLENGTH)
      sub(/^ *: */, "", rest); sub(/^"/, "", rest); sub(/",? *$/, "", rest)
      print rest
      exit
    }' "$1"
  return 0
}

# hist_versions <history.json> <pack> — print the pack's versions, one per line
hist_versions() {
  awk -v want="$2" '
    /"packs": *\{/ { inp=1; next }
    inp && /^  \}/ { inp=0; next }
    inp && match($0, /^    "[^"]+": *\{/) {
      cur = substr($0, RSTART, RLENGTH); sub(/^    "/, "", cur); sub(/": *\{$/, "", cur)
      next
    }
    inp && cur == want && match($0, /^      "[^"]+": *"[^"]*"/) {
      line = $0
      match(line, /"[^"]+"/)
      print substr(line, RSTART + 1, RLENGTH - 2)
    }' "$1"
  return 0
}

# api_list_releases <page> — raw JSON array of releases (paginated list-releases API call)
api_list_releases() {
  url="$API_BASE/releases?per_page=100&page=$1"
  case "$url" in file://*) url="${url%%\?*}" ;; esac  # file:// test bases carry no query string
  curl -fsSL "$url" 2>/dev/null
}

# resolve_tag <version> — print the release tag matching a PACK@<version> pin (v optional).
# Tries the direct per-tag endpoint first: the list-releases endpoint is cached and can lag
# a just-published release by a minute, while releases/tags/<tag> answers immediately.
resolve_tag() {
  case "$1" in v*) want="$1" ;; *) want="v$1" ;; esac
  case "$API_BASE" in
    file://*) ;;  # offline test bases carry no per-tag files — list only
    *)
      json=$(curl -fsSL "$API_BASE/releases/tags/$want" 2>/dev/null) || json=""
      tag=$(printf '%s' "$json" | sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' | grep -Fx "$want" | head -n 1)
      if [ -n "$tag" ]; then
        echo "$tag"
        return 0
      fi
      ;;
  esac
  page=1
  while [ "$page" -le 50 ]; do
    json=$(api_list_releases "$page") || return 1
    [ -n "$json" ] || return 1
    tag=$(printf '%s' "$json" | sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' | grep -Fx "$want" | head -n 1)
    if [ -n "$tag" ]; then
      echo "$tag"
      return 0
    fi
    n=$(printf '%s' "$json" | sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' | wc -l | tr -d ' ')
    if [ "$n" -lt 100 ]; then return 1; fi
    page=$((page + 1))
  done
  return 1
}

# resolve_pin <name> <version> — print the release tag that carries pack <name> at pack
# version <version> (v optional). Chain: the latest release's history.json (0 API calls,
# pack@version -> tag) -> exact release-tag match (internal CalVer cursor) -> scan release
# manifests newest-first (covers versions predating history.json). Users pin pack versions;
# release tags never surface in the UI.
resolve_pin() {
  _rp_name=$1; _rp_ver=$2
  case "$_rp_ver" in v*) _rp_v=$_rp_ver ;; *) _rp_v="v$_rp_ver" ;; esac
  if [ -n "${HIST_JSON:-}" ] && [ -f "$HIST_JSON" ]; then
    _rp_t=$(hist_get "$HIST_JSON" "$_rp_name" "$_rp_v")
    if [ -n "$_rp_t" ]; then
      echo "$_rp_t"
      return 0
    fi
  fi
  if _rp_t=$(resolve_tag "$_rp_ver"); then
    echo "$_rp_t"
    return 0
  fi
  # scan manifests newest-first; pack versions are monotonic per pack
  _rp_tags=$(list_release_tags) || return 1
  # shellcheck disable=SC2086  # $_rp_tags is an intentional word list
  for _rp_tag in $_rp_tags; do
    _rp_mf="$TMP/manifest.scan.$_rp_tag.json"
    curl -fsSL "$RELEASE_BASE/download/$_rp_tag/manifest.json" -o "$_rp_mf" 2>/dev/null || continue
    if [ "$(mf_get "$_rp_mf" "$_rp_name" version)" = "$_rp_v" ]; then
      echo "$_rp_tag"
      return 0
    fi
  done
  return 1
}

if [ "$MODE" = "release" ]; then
  TMP=$(mktemp -d)
  # Public repo: the plain download URLs work unauthenticated — no gh/token needed.
  # The latest release's manifest.json drives everything (0 API calls for the latest flow).
  # history.json (same surface) maps pack versions -> release tags for PACK@<version> pins.
  LATEST_MANIFEST="$TMP/manifest.latest.json"
  if ! curl -fsSL "$RELEASE_BASE/latest/download/manifest.json" -o "$LATEST_MANIFEST" 2>/dev/null; then
    echo "install.sh: the latest release has no manifest.json (pre-manifest release, or a network problem)" >&2
    echo "  use PACK@<version> from a manifest release, or --source from a checkout — see https://github.com/$REPO/releases" >&2
    exit 1
  fi
  # history.json (same download surface, 0 API calls) maps pack versions -> release tags;
  # absent on pre-history releases — pins then fall back to tag match + manifest scan
  HIST_JSON=""
  if curl -fsSL "$RELEASE_BASE/latest/download/history.json" -o "$TMP/history.json" 2>/dev/null; then
    HIST_JSON="$TMP/history.json"
  fi
  XROOT="$TMP/x"   # extracted per-pack tarballs land here as $XROOT/<name>/
  mkdir -p "$XROOT" "$TMP/dl" "$TMP/sel"
else
  if [ -z "$SCRIPT_DIR" ] || [ ! -d "$SCRIPT_DIR/packs" ]; then
    echo "install.sh: --source but no packs/ next to $0" >&2
    exit 1
  fi
  ROOT="$SCRIPT_DIR"
  version="unknown"
  if [ -d "$ROOT/.git" ] && command -v git >/dev/null 2>&1; then
    version=$(git -C "$ROOT" describe --tags --always --dirty 2>/dev/null || echo unknown)
  fi
  # payload root for the pack installers (they source $AGENT_PACKS_ROOT/scripts/install-lib.sh
  # unless AGENT_PACKS_INSTALL_LIB overrides it)
  export AGENT_PACKS_ROOT="$ROOT"
fi

# ---- pack discovery + selection ----------------------------------------------

list_pack_names() {
  for conf in "$ROOT"/packs/*/pack.conf; do
    [ -f "$conf" ] || continue
    basename "$(dirname "$conf")"
  done | LC_ALL=C sort
}

# pack_conf_value <pack> <var> — read one metadata key from a pack.conf in a subshell
# (so nothing leaks into this shell; PACK_DEFAULT_DEST expands with the current env).
# Release mode reads the pack.conf from the extracted tarball ($XROOT/<pack>/pack.conf).
pack_conf_value() {
  if [ "$MODE" = "release" ]; then
    conf="$XROOT/$1/pack.conf"
  else
    conf="$ROOT/packs/$1/pack.conf"
  fi
  (
    unset PACK_NAME PACK_DESCRIPTION PACK_DEFAULT_DEST PACK_META_PREFIX PACK_PREREQS \
          PACK_LEGACY_MANIFEST PACK_LEGACY_CLEANUP
    # shellcheck disable=SC1090
    . "$conf" 2>/dev/null || true
    eval "printf '%s' \"\${$2:-}\""
  )
}

pack_description() {
  if [ "$MODE" = "release" ]; then
    mf_get "$LATEST_MANIFEST" "$1" description
  else
    pack_conf_value "$1" PACK_DESCRIPTION
  fi
}
pack_default_dest() { pack_conf_value "$1" PACK_DEFAULT_DEST; }

# space-separated word list (a newline-separated list breaks the " $ALL_PACKS " membership
# test below once more than one pack exists)
if [ "$MODE" = "release" ]; then
  ALL_PACKS=$(mf_packs "$LATEST_MANIFEST" | tr '\n' ' ')
else
  ALL_PACKS=$(list_pack_names | tr '\n' ' ')
fi
if [ -z "$ALL_PACKS" ]; then
  if [ "$MODE" = "release" ]; then
    echo "install.sh: the latest release manifest lists no packs" >&2
  else
    echo "install.sh: no packs found (no packs/*/pack.conf under $ROOT)" >&2
  fi
  exit 1
fi

# shellcheck disable=SC2086  # $ALL_PACKS is an intentional word list
DEFAULT_PACK=$(printf '%s\n' $ALL_PACKS | head -n 1)
# shellcheck disable=SC2086
if printf '%s\n' $ALL_PACKS | grep -qx open-driver; then
  DEFAULT_PACK="open-driver"
fi

if [ "$DO_LIST" = "1" ]; then
  echo "Available packs:"
  for p in $ALL_PACKS; do
    if [ "$MODE" = "release" ]; then
      printf '  %s %s — %s\n' "$p" "$(mf_get "$LATEST_MANIFEST" "$p" version)" "$(pack_description "$p")"
    else
      printf '  %s — %s\n' "$p" "$(pack_description "$p")"
    fi
  done
  exit 0
fi

select_packs_interactive() {
  echo "Available packs:"
  i=0
  for p in $ALL_PACKS; do
    i=$((i + 1))
    printf '  %d) %s — %s\n' "$i" "$p" "$(pack_description "$p")"
  done
  tries=0
  while :; do
    printf 'Select packs to install (numbers separated by spaces, or "all") [default: %s]: ' "$DEFAULT_PACK" > /dev/tty
    if ! IFS= read -r answer < /dev/tty; then
      echo > /dev/tty
      PACKS="$DEFAULT_PACK"
      return
    fi
    if [ -z "$answer" ]; then
      PACKS="$DEFAULT_PACK"
      return
    fi
    sel=""
    ok=1
    for tok in $(printf '%s' "$answer" | tr ',' ' '); do
      case "$tok" in
        all) sel="$ALL_PACKS" ;;
        ''|*[!0-9]*) ok=0 ;;
        *)
          if [ "$tok" -ge 1 ] && [ "$tok" -le "$i" ]; then
            # shellcheck disable=SC2086  # $ALL_PACKS is an intentional word list
            p=$(printf '%s\n' $ALL_PACKS | awk -v n="$tok" 'NR==n')
            sel="$sel $p"
          else
            ok=0
          fi
          ;;
      esac
    done
    if [ "$ok" = "1" ] && [ -n "$sel" ]; then
      # shellcheck disable=SC2086  # $sel is an intentional word list
      PACKS=$(printf '%s\n' $sel | LC_ALL=C sort -u | tr '\n' ' ')
      return
    fi
    tries=$((tries + 1))
    if [ "$tries" -ge 3 ]; then
      echo "install.sh: invalid selection — pass pack names explicitly (see --list)" >&2
      exit 2
    fi
    echo "invalid selection: $answer" > /dev/tty
  done
}

# ---- interactive selection ------------------------------------------------------
# Non-interactive contract: PACK args never prompt. No args + no TTY -> exit 2.
# With a TTY: interactive picker TUI (unless --plain or stty is broken -> numbered prompt).

# list_release_tags — release tags, newest first, one paginated API call (cap 100)
list_release_tags() {
  json=$(api_list_releases 1) || return 1
  [ -n "$json" ] || return 1
  printf '%s' "$json" | sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' | head -n 100 | tr '\n' ' '
}

# pver_of <name> — pending version tag for a pack ("" = latest)
pver_of() {
  # shellcheck disable=SC2086  # $PVER is an intentional word list
  for t in $PVER; do
    case "$t" in "$1@"*) printf '%s' "${t#*@}"; return ;; esac
  done
  printf ''
}

# set_pver <name> <tag> — set (or clear, when tag is empty) the pending version tag
set_pver() {
  _sp_new=""
  _sp_found=0
  # shellcheck disable=SC2086  # $PVER is an intentional word list
  for t in $PVER; do
    case "$t" in
      "$1@"*)
        _sp_found=1
        if [ -n "$2" ]; then _sp_new="$_sp_new $1@$2"; fi
        ;;
      *) _sp_new="$_sp_new $t" ;;
    esac
  done
  if [ "$_sp_found" = "0" ] && [ -n "$2" ]; then _sp_new="$_sp_new $1@$2"; fi
  PVER=$_sp_new
}

# sel_has <name> / sel_toggle <name>
sel_has() {
  case " $SEL " in *" $1 "*) return 0 ;; *) return 1 ;; esac
}
sel_toggle() {
  if sel_has "$1"; then
    _st_new=""
    # shellcheck disable=SC2086  # $SEL is an intentional word list
    for s in $SEL; do [ "$s" = "$1" ] || _st_new="$_st_new $s"; done
    SEL=$_st_new
  else
    SEL="$SEL $1"
  fi
}

# ver_label <name> — display label for the pack's pending version. Users only ever see the
# pack's semantic version; the internal CalVer release tag is never displayed.
ver_label() {
  if [ "$MODE" != "release" ]; then
    printf ''
    return
  fi
  _vl=$(pver_of "$1")
  if [ -z "$_vl" ]; then
    printf '@latest'
    return
  fi
  if [ -n "${HIST_JSON:-}" ]; then
    printf '@%s' "$_vl"   # pending item is a pack version (history mode)
    return
  fi
  # no history.json (pre-history latest release): the pending item is a tag — resolve and
  # show the pack version from that tag's manifest instead
  _vl_mf="$TMP/manifest.$_vl.json"
  if [ ! -f "$_vl_mf" ]; then
    curl -fsSL "$RELEASE_BASE/download/$_vl/manifest.json" -o "$_vl_mf" 2>/dev/null || {
      printf '@%s' "$_vl"
      return
    }
  fi
  _vl_v=$(mf_get "$_vl_mf" "$1" version)
  if [ -n "$_vl_v" ]; then
    printf '@%s' "$_vl_v"
  else
    printf '@%s' "$_vl"
  fi
}

# tui_trunc <text> <cols> — truncate to <cols> display columns without splitting a
# UTF-8 glyph. LC_ALL=C awk is byte-wise; every multibyte glyph is counted as 2
# columns (conservative for terminals that render ambiguous-width chars wide), so
# the result never exceeds <cols> even there. Appends an ellipsis (2 cols) when cut.
tui_trunc() {
  printf '%s' "$1" | LC_ALL=C awk -v w="$2" '{
    s = $0; out = ""; cols = 0
    for (i = 1; i <= length(s); i++) {
      c = substr(s, i, 1)
      if (c ~ /^[\200-\277]$/) { out = out c; continue }
      gw = (c >= "\200") ? 2 : 1
      if (cols + gw > w - 2) break
      out = out c; cols += gw
    }
    if (i <= length(s)) out = out "\342\200\246"
    printf "%s", out
  }'
}

# tui_render — redraw the pack picker to /dev/tty. Only width-safe ANSI is used for
# layout: every structural glyph is ASCII (so it is exactly 1 cell in every terminal)
# and every printed line is truncated to the terminal width (tui_trunc counts multibyte
# glyphs as 2 cols, conservative for ambiguous-wide terminals) — so rows can never
# wrap and columns can never misalign. 256-color/bold is used purely for styling.
# Redraw is flicker-free: home + EL per line + ED below, no full-screen clear.
# Lines end in CRLF explicitly: the picker runs with the tty in raw mode, where
# OPOST/ONLCR may be off (BSD stty) and a bare LF would not return to column 0.
tui_render() {
  _tr_sz=$(stty size < /dev/tty 2>/dev/null) || _tr_sz=""
  _tr_cols=${_tr_sz#* }
  case $_tr_cols in ''|*[!0-9]*|0) _tr_cols=80 ;; esac
  [ "$_tr_cols" -lt 40 ] && _tr_cols=40
  # pass 1: per-pack version labels + column widths, so every row lines up
  _tr_labels=""
  _tr_nw=0
  _tr_vw=0
  # shellcheck disable=SC2086  # $ALL_PACKS is an intentional word list
  for p in $ALL_PACKS; do
    _tr_l=$(ver_label "$p")
    _tr_labels="$_tr_labels$_tr_l
"
    _tr_n=${#p};  [ "$_tr_n" -gt "$_tr_nw" ] && _tr_nw=$_tr_n
    _tr_v=${#_tr_l}; [ "$_tr_v" -gt "$_tr_vw" ] && _tr_vw=$_tr_v
  done
  _tr_nsel=0
  # shellcheck disable=SC2086  # $SEL is an intentional word list
  for s in $SEL; do _tr_nsel=$((_tr_nsel + 1)); done
  # description budget: "  " + ">" + " " + "[x]" + " " + name + " " + version + " - "
  if [ "$_tr_vw" -gt 0 ]; then _tr_pre=$(( _tr_nw + _tr_vw + 12 )); else _tr_pre=$(( _tr_nw + 11 )); fi
  _tr_dw=$(( _tr_cols - _tr_pre - 1 ))
  [ "$_tr_dw" -lt 12 ] && _tr_dw=12
  {
    printf '\033[H'
    printf '  \033[1m\033[38;5;81magent-packs\033[0m \033[1minstaller\033[0m \033[2m- select packs to install\033[0m\033[K\r\n'
    printf '  \033[2m%s\033[0m\033[K\r\n' "$(LC_ALL=C awk -v w=$((_tr_cols - 3)) 'BEGIN{ for (i = 0; i < w; i++) printf "-" }')"
    if [ -n "${TAGS:-}" ]; then
      _tr_help='up/down: move   space: toggle   left/right: version   enter: install   q: quit'
    else
      _tr_help='up/down: move   space: toggle   enter: install   q: quit'
    fi
    printf '  \033[2m%s\033[0m\033[K\r\n\033[K\r\n' "$(tui_trunc "$_tr_help" $((_tr_cols - 3)))"
    _tr_i=0
    # shellcheck disable=SC2086  # $ALL_PACKS is an intentional word list
    for p in $ALL_PACKS; do
      _tr_i=$((_tr_i + 1))
      _tr_l=$(printf '%s\n' "$_tr_labels" | awk -v n="$_tr_i" 'NR==n')
      if [ "$_tr_i" = "$CURSOR" ]; then
        _tr_cur=$(printf '\033[1m\033[38;5;204m>\033[0m')
      else
        _tr_cur=' '
      fi
      if sel_has "$p"; then
        _tr_box=$(printf '\033[38;5;42m[x]\033[0m')
      else
        _tr_box=$(printf '\033[38;5;245m[ ]\033[0m')
      fi
      _tr_desc=$(tui_trunc "$(pack_description "$p")" "$_tr_dw")
      if [ "$_tr_vw" -gt 0 ]; then
        printf '  %s %s \033[1m%-*s\033[0m \033[38;5;229m%-*s\033[0m - %s\033[K\r\n' \
          "$_tr_cur" "$_tr_box" "$_tr_nw" "$p" "$_tr_vw" "$_tr_l" "$_tr_desc"
      else
        printf '  %s %s \033[1m%-*s\033[0m - %s\033[K\r\n' \
          "$_tr_cur" "$_tr_box" "$_tr_nw" "$p" "$_tr_desc"
      fi
    done
    printf '\033[K\r\n'
    if [ -n "${TUI_ERR:-}" ]; then
      printf '  \033[1m\033[38;5;203m%s\033[0m\033[K\r\n' "$TUI_ERR"
    else
      printf '  \033[2m%d selected - enter to install\033[0m\033[K\r\n' "$_tr_nsel"
    fi
    printf '\033[J'
  } > /dev/tty
}

# read_key — one keypress from /dev/tty as hex (dd+od: robust in raw mode)
read_key() {
  dd bs=1 count=1 < /dev/tty 2>/dev/null | od -An -tx1 | tr -d ' \n'
}

# tui_picker — pure-sh picker TUI over /dev/tty (zero external deps; modern-terminal
# ANSI: UTF-8 glyphs, 256 colors, alternate screen + hidden cursor while active).
# Sets PACKS to the confirmed "name[@version] ..." selection and returns 0. In release mode
# left/right cycles the pack's distinct versions from history.json (newest first); without
# history.json (pre-history latest release) it falls back to cycling release tags, but the
# label still shows only the pack version.
tui_picker() {
  TUI_OLD=$(stty -g < /dev/tty 2>/dev/null) || return 1
  if ! stty raw -echo < /dev/tty 2>/dev/null; then
    stty "$TUI_OLD" < /dev/tty 2>/dev/null || true
    TUI_OLD=""
    return 1
  fi
  printf '\033[?1049h\033[?25l' > /dev/tty 2>/dev/null || true
  if [ "$MODE" = "release" ]; then
    TAGS=$(list_release_tags) || TAGS=""   # tag fallback when the latest release has no history.json
  else
    TAGS=""
  fi
  # shellcheck disable=SC2034
  # shellcheck disable=SC2086  # $ALL_PACKS is an intentional word list
  NPACKS=$(printf '%s\n' $ALL_PACKS | wc -l | tr -d ' ')
  CURSOR=1
  SEL=""
  PVER=""
  TUI_ERR=""
  tui_render
  while :; do
    hex=$(read_key)
    if [ -z "$hex" ]; then
      tui_leave
      echo "install.sh: TTY closed — aborting" >&2
      exit 2
    fi
    case "$hex" in
      03) tui_leave; echo "install.sh: aborted (Ctrl-C)" >&2; exit 2 ;;
      71) tui_leave; echo "install.sh: aborted" >&2; exit 2 ;;          # q
      0d|0a)                                                    # enter
        if [ -z "$SEL" ]; then
          TUI_ERR="no packs selected - space toggles a pack"
          tui_render
          continue
        fi
        PACKS=""
        # shellcheck disable=SC2086  # $SEL is an intentional word list
        for p in $SEL; do
          _tp_item=$(pver_of "$p")
          if [ -n "$_tp_item" ]; then PACKS="$PACKS $p@$_tp_item"; else PACKS="$PACKS $p"; fi
        done
        tui_leave
        return 0
        ;;
      20)                                                       # space
        # shellcheck disable=SC2086
        p=$(printf '%s\n' $ALL_PACKS | awk -v n="$CURSOR" 'NR==n')
        sel_toggle "$p"
        TUI_ERR=""
        ;;
      1b)                                                       # ESC sequence (arrows)
        h2=$(read_key); h3=$(read_key)
        case "$h2$h3" in
          5b41|4f41) CURSOR=$(( CURSOR - 1 )); [ "$CURSOR" -lt 1 ] && CURSOR=$NPACKS; _tc=0 ;;  # up
          5b42|4f42) CURSOR=$(( CURSOR + 1 )); [ "$CURSOR" -gt "$NPACKS" ] && CURSOR=1; _tc=0 ;; # down
          5b43|4f43) _tc=1 ;;                                                                   # right
          5b44|4f44) _tc=-1 ;;                                                                  # left
          *) _tc=0 ;;
        esac
        if [ "${_tc:-0}" != "0" ]; then
          # shellcheck disable=SC2086  # $ALL_PACKS is an intentional word list
          p=$(printf '%s\n' $ALL_PACKS | awk -v n="$CURSOR" 'NR==n')
          if [ -n "${HIST_JSON:-}" ]; then
            # cycle the pack's distinct versions (newest first) — an unchanged pack's
            # version appears once, not once per release tag
            items_nl=$(hist_versions "$HIST_JSON" "$p" | LC_ALL=C sort -rV)
          else
            # shellcheck disable=SC2086  # $TAGS is an intentional word list
            items_nl=$(printf '%s\n' $TAGS)
          fi
          if [ -n "$items_nl" ]; then
            _tc_item=$(pver_of "$p")
            _tc_n=$(printf '%s\n' "$items_nl" | wc -l | tr -d ' ')
            _tc_i=0
            if [ -n "$_tc_item" ]; then
              _tc_i=$(printf '%s\n' "$items_nl" | grep -nFx "$_tc_item" | cut -d: -f1)
              [ -z "$_tc_i" ] && _tc_i=0
            fi
            _tc_i=$(( _tc_i + _tc ))
            if [ "$_tc_i" -lt 0 ]; then _tc_i=$(( _tc_n - 1 )); fi
            if [ "$_tc_i" -ge "$_tc_n" ]; then _tc_i=0; fi
            if [ "$_tc_i" = "0" ]; then
              set_pver "$p" ""
            else
              set_pver "$p" "$(printf '%s\n' "$items_nl" | awk -v n="$((_tc_i + 1))" 'NR==n')"
            fi
            TUI_ERR=""
          fi
        fi
        ;;
    esac
    tui_render
  done
}

if [ -z "$PACKS" ]; then
  if [ -r /dev/tty ] && [ -t 1 ]; then
    if [ "$DO_PLAIN" = "1" ] || ! stty -g < /dev/tty >/dev/null 2>&1; then
      select_packs_interactive
    else
      tui_picker || exit 2
    fi
  else
    echo "install.sh: no TTY and no pack arguments — pass PACK[@version] ... or 'all' (--list shows the packs); refusing to pick a default silently" >&2
    exit 2
  fi
fi

# expand "all", dedupe, validate names (PACK@VERSION pins are release-mode only)
newpacks=""
for p in $PACKS; do
  if [ "$p" = "all" ]; then
    newpacks="$newpacks $ALL_PACKS"
  else
    newpacks="$newpacks $p"
  fi
done
# shellcheck disable=SC2086  # $newpacks is an intentional word list
PACKS=$(printf '%s\n' $newpacks | LC_ALL=C sort -u | tr '\n' ' ')
for p in $PACKS; do
  name=$p
  case "$p" in *@*) name=${p%@*} ;; esac
  if [ "$MODE" != "release" ]; then
    case "$p" in
      *@*) echo "install.sh: PACK@VERSION ('$p') only works in --release mode" >&2; exit 2 ;;
    esac
  fi
  case " $ALL_PACKS " in
    *" $name "*) ;;
    *) echo "install.sh: unknown pack '$name' — available: $ALL_PACKS" >&2; exit 2 ;;
  esac
done

# --dest is only meaningful for a single pack
# shellcheck disable=SC2086  # $PACKS is an intentional word list
set -- $PACKS
if [ -n "$DEST" ] && [ $# -gt 1 ]; then
  echo "install.sh: --dest DIR can only be used with a single pack (each pack otherwise uses its PACK_DEFAULT_DEST)" >&2
  exit 2
fi

if [ "$MODE" = "release" ]; then
  # ---- release mode: resolve + download + verify + extract every selected pack,
  # then run each pack's `check` — all before any dest is touched
  for tok in $PACKS; do
    name=$tok; ver=""
    case "$tok" in *@*) name=${tok%@*}; ver=${tok#*@} ;; esac
    mf="$LATEST_MANIFEST"; tag=""
    if [ -n "$ver" ] && [ "$ver" != "latest" ]; then
      if ! tag=$(resolve_pin "$name" "$ver"); then
        echo "install.sh: no release found with $name version '$ver' (run with --list for the latest; older versions pin by pack version)" >&2
        exit 2
      fi
      mf="$TMP/manifest.$tag.json"
      if ! curl -fsSL "$RELEASE_BASE/download/$tag/manifest.json" -o "$mf" 2>/dev/null; then
        echo "install.sh: release $tag has no manifest.json" >&2
        exit 1
      fi
    fi
    asset=$(mf_get "$mf" "$name" asset)
    if [ -z "$asset" ]; then
      echo "install.sh: pack '$name' is not in the release manifest — available: $(mf_packs "$mf" | tr '\n' ' ')" >&2
      exit 2
    fi
    sha=$(mf_get "$mf" "$name" sha256)
    pver=$(mf_get "$mf" "$name" version)
    if [ -z "$sha" ] || [ -z "$pver" ]; then
      echo "install.sh: manifest entry for '$name' lacks sha256/version" >&2
      exit 1
    fi
    if [ -n "$tag" ]; then url="$RELEASE_BASE/download/$tag/$asset"; else url="$RELEASE_BASE/latest/download/$asset"; fi
    echo "downloading $name $pver ($asset)"
    if ! curl -fsSL "$url" -o "$TMP/dl/$name.tar.gz" 2>/dev/null; then
      echo "install.sh: could not download $url" >&2
      exit 1
    fi
    printf '%s  %s\n' "$sha" "$name.tar.gz" > "$TMP/dl/$name.sha256"
    # shellcheck disable=SC2086  # SHA_CHECK intentionally unquoted (two words)
    if ! (cd "$TMP/dl" && $SHA_CHECK "$name.sha256"); then
      echo "install.sh: checksum verification FAILED for $name — refusing to install" >&2
      exit 1
    fi
    if ! tar -xzf "$TMP/dl/$name.tar.gz" -C "$XROOT"; then
      echo "install.sh: could not extract $name.tar.gz" >&2
      exit 1
    fi
    if [ ! -f "$XROOT/$name/install.sh" ]; then
      echo "install.sh: $asset does not contain $name/install.sh" >&2
      exit 1
    fi
    printf '%s\n' "$pver" > "$TMP/sel/$name.version"
  done
  # preflight: prereqs + payload checks + warnings before any dest is touched
  for tok in $PACKS; do
    name=$tok; case "$tok" in *@*) name=${tok%@*} ;; esac
    AGENT_PACKS_ROOT="$XROOT/$name" sh "$XROOT/$name/install.sh" check
  done
  # install: dispatch to each pack's own (vendored) installer
  rc=0
  SUMMARY=""
  for tok in $PACKS; do
    name=$tok; case "$tok" in *@*) name=${tok%@*} ;; esac
    pver=$(cat "$TMP/sel/$name.version")
    pdest="${DEST:-$(pack_default_dest "$name")}"
    np=""
    if [ "$INSTALL_PLUGIN" = "0" ]; then np="--no-plugin"; fi
    # shellcheck disable=SC2086  # $np is an intentional word list (empty or --no-plugin)
    if AGENT_PACKS_ROOT="$XROOT/$name" sh "$XROOT/$name/install.sh" install "$pdest" "$pver" $np; then
      SUMMARY="$SUMMARY
  OK     $name $pver -> $pdest"
    else
      SUMMARY="$SUMMARY
  FAILED $name -> $pdest"
      rc=1
    fi
  done
  echo
  echo "Done — per-pack summary:$SUMMARY"
  if [ "$rc" -ne 0 ]; then
    echo "install.sh: at least one pack failed to install" >&2
    exit 1
  fi
  exit 0
fi

# ---- source mode: preflight + install -------------------------------------------

# preflight: every selected pack's `check` (prereqs, payload dirs, warnings) before any
# dest is touched
for p in $PACKS; do
  sh "$ROOT/packs/$p/install.sh" check
done

# install: dispatch to each pack's own installer
rc=0
SUMMARY=""
for p in $PACKS; do
  pdest="${DEST:-$(pack_default_dest "$p")}"
  np=""
  if [ "$INSTALL_PLUGIN" = "0" ]; then np="--no-plugin"; fi
  # shellcheck disable=SC2086  # $np is an intentional word list (empty or --no-plugin)
  if sh "$ROOT/packs/$p/install.sh" install "$pdest" "$version" $np; then
    SUMMARY="$SUMMARY
  OK     $p $version -> $pdest"
  else
    SUMMARY="$SUMMARY
  FAILED $p -> $pdest"
    rc=1
  fi
done

echo
echo "Done — per-pack summary:$SUMMARY"
if [ "$rc" -ne 0 ]; then
  echo "install.sh: at least one pack failed to install" >&2
  exit 1
fi
