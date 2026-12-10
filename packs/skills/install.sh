#!/bin/sh
# packs/skills/install.sh — pack-owned installer for the skills pack.
#
# Invoked by the root install.sh (orchestrator) as:
#   AGENT_PACKS_ROOT=<payload root> sh packs/skills/install.sh check
#   AGENT_PACKS_ROOT=<payload root> sh packs/skills/install.sh install <dest> <version> [--no-plugin]
#
# Shared mechanics come from install-lib.sh, found via $AGENT_PACKS_INSTALL_LIB, else the
# copy vendored next to this script inside a release tarball ($AGENT_PACKS_ROOT/install-lib.sh),
# else the repo checkout's scripts/install-lib.sh. Pack metadata comes from pack.conf.
#
# Install targets: an explicit dest (root --dest DIR) is used as-is; the default dest
# (PACK_DEFAULT_DEST) triggers harness auto-detection via PACK_HARNESS_TARGETS — the
# skills/ payload is installed into every detected harness home (Mistral Vibe,
# OpenCode), each dest getting its own <PACK_META_PREFIX>.manifest/.version.
set -eu
unset CDPATH

PACK_DIR=$(cd "$(dirname "$0")" && pwd)
if [ -z "${AGENT_PACKS_ROOT:-}" ]; then
  echo "pack install.sh: AGENT_PACKS_ROOT is unset — invoke via the root install.sh" >&2
  exit 1
fi
if [ -n "${AGENT_PACKS_INSTALL_LIB:-}" ]; then
  # shellcheck disable=SC1090,SC1091
  . "$AGENT_PACKS_INSTALL_LIB"
elif [ -f "$AGENT_PACKS_ROOT/install-lib.sh" ]; then
  # shellcheck disable=SC1090,SC1091
  . "$AGENT_PACKS_ROOT/install-lib.sh"
else
  # shellcheck disable=SC1090,SC1091
  . "$AGENT_PACKS_ROOT/scripts/install-lib.sh"
fi
# shellcheck disable=SC1090,SC1091
. "$PACK_DIR/pack.conf"  # metadata only: PACK_NAME PACK_DESCRIPTION PACK_DEFAULT_DEST PACK_META_PREFIX PACK_PREREQS PACK_LEGACY_* PACK_HARNESS_TARGETS

# payload dirs copied to each dest root (copy-based on purpose): skills/ lands at
# <dest>/skills/ — Vibe's user-level discovery path is ${VIBE_HOME:-$HOME/.vibe}/skills/,
# OpenCode's is ${XDG_CONFIG_HOME:-$HOME/.config}/opencode/skills/.
# scripts/ and docs/ are repo-only and never installed.
PACK_PAYLOAD_DIRS="skills"

# detect_harness_dests — print the dest of every harness in PACK_HARNESS_TARGETS that
# looks installed: any of its probe commands on PATH, or its dest dir already existing.
# Always returns 0 (callers use it in command substitutions under set -e).
detect_harness_dests() {
  # shellcheck disable=SC2086  # $PACK_HARNESS_TARGETS is an intentional word list
  for _t in $PACK_HARNESS_TARGETS; do
    _probes=${_t%%=*}
    _dest=${_t#*=}
    _hit=0
    # _probes is a comma-separated probe list
    for _c in $(printf '%s' "$_probes" | tr ',' ' '); do
      if command -v "$_c" >/dev/null 2>&1; then
        _hit=1
        break
      fi
    done
    if [ "$_hit" = "0" ] && [ -d "$_dest" ]; then
      _hit=1
    fi
    if [ "$_hit" = "1" ]; then
      printf '%s\n' "$_dest"
    fi
  done
  return 0
}

# optional warnings, printed by `check` before anything is installed (never fail)
pack_extra_checks() {
  _detected=$(detect_harness_dests)
  if [ -n "$_detected" ]; then
    echo "install: detected harnesses — the skills will be installed into:" >&2
    printf '%s\n' "$_detected" | sed 's/^/install:   - /' >&2
  else
    echo "install: warning: no harness detected (no vibe/vibe-acp/opencode on PATH, no ${VIBE_HOME:-$HOME/.vibe} or ${XDG_CONFIG_HOME:-$HOME/.config}/opencode) — the skills will land in the default dest $PACK_DEFAULT_DEST only" >&2
  fi
  if [ -z "${MISTRAL_API_KEY:-}" ]; then
    echo "install: note: MISTRAL_API_KEY is not set — cloud publishing (scripts/publish-to-cloud.py in this pack) will not work; the local install is unaffected" >&2
  fi
}

# printed after a successful install of this pack
pack_next_steps() {
  cat <<'EOF'

Next steps:
  1. Mistral Vibe: run /reload (or start a new session) — the skills show up in /skills
     as user-level skills and as slash commands (e.g. /init-agents-md)
  2. OpenCode: no restart needed, config reloads automatically — the skills are
     available as /<skill-name> (user-level skills in the opencode config dir)
  3. Cloud Vibe (Vibe Work / cloud sessions): the Release workflow publishes these skills
     to the Mistral registry automatically (MISTRAL_API_KEY secret); to publish by hand run
       MISTRAL_API_KEY=... python3 packs/skills/scripts/publish-to-cloud.py --apply
     then Share (workspace) + "Publish to Vibe" in Studio — see packs/skills/docs/local-and-cloud.md
EOF
}

mode=${1:-}
case "$mode" in
  check)
    # shellcheck disable=SC2086  # $PACK_PREREQS is an intentional word list
    ap_check_prereqs "$PACK_NAME" ${PACK_PREREQS:-}
    # shellcheck disable=SC2086  # $PACK_PAYLOAD_DIRS is an intentional word list
    ap_check_payload_dirs "$PACK_DIR" $PACK_PAYLOAD_DIRS
    pack_extra_checks
    ;;
  install)
    dest=${2:?pack install.sh: install needs <dest> <version> [--no-plugin]}
    version=${3:?pack install.sh: install needs <dest> <version> [--no-plugin]}
    no_plugin=0
    if [ "${4:-}" = "--no-plugin" ]; then no_plugin=1; fi
    inst=""
    # shellcheck disable=SC2086  # $PACK_PAYLOAD_DIRS is an intentional word list
    for d in $PACK_PAYLOAD_DIRS; do
      if [ "$d" = "plugins" ] && [ "$no_plugin" = "1" ]; then continue; fi
      inst="$inst $d"
    done
    # resolve the actual install targets: an explicit --dest is used as-is; the default
    # dest triggers harness auto-detection (install into every detected harness home)
    targets=$dest
    if [ "$dest" = "$PACK_DEFAULT_DEST" ]; then
      detected=$(detect_harness_dests)
      if [ -n "$detected" ]; then
        targets=$detected
      else
        echo "install: warning: no harness detected — installing to the default dest $dest only" >&2
      fi
    fi
    # shellcheck disable=SC2086  # $targets is an intentional word list (one dest per word)
    for t in $targets; do
      # AP_* config for ap_install_pack (in install-lib.sh)
      # shellcheck disable=SC2034
      AP_DEST=$t
      # shellcheck disable=SC2034
      AP_PREFIX=$PACK_META_PREFIX
      # shellcheck disable=SC2034
      AP_VERSION=$version
      # shellcheck disable=SC2034
      AP_MANAGED=$inst
      # shellcheck disable=SC2034
      AP_LEGACY_MANIFEST=${PACK_LEGACY_MANIFEST:-}
      # shellcheck disable=SC2034
      AP_LEGACY_CLEANUP=${PACK_LEGACY_CLEANUP:-}
      # shellcheck disable=SC2086  # $inst is an intentional word list
      ap_install_pack "$PACK_DIR" $inst
      echo "Installed pack '$PACK_NAME' $version -> $t"
    done
    components=""
    # shellcheck disable=SC2086  # $inst is an intentional word list
    for d in $inst; do components="$components $d/"; done
    echo "  components:$components"
    pack_next_steps
    ;;
  *)
    echo "pack install.sh: usage: install.sh check | install <dest> <version> [--no-plugin]" >&2
    exit 2
    ;;
esac
