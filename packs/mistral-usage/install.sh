#!/bin/sh
# packs/mistral-usage/install.sh — pack-owned installer for the mistral-usage pack.
#
# Invoked by the root install.sh (orchestrator) as:
#   AGENT_PACKS_ROOT=<payload root> sh packs/mistral-usage/install.sh check
#   AGENT_PACKS_ROOT=<payload root> sh packs/mistral-usage/install.sh install <dest> <version> [--no-plugin]
#
# Shared mechanics come from install-lib.sh, found via $AGENT_PACKS_INSTALL_LIB, else the
# copy vendored next to this script inside a release tarball ($AGENT_PACKS_ROOT/install-lib.sh),
# else the repo checkout's scripts/install-lib.sh. Pack metadata comes from pack.conf.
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
. "$PACK_DIR/pack.conf"  # metadata only: PACK_NAME PACK_DESCRIPTION PACK_DEFAULT_DEST PACK_META_PREFIX PACK_PREREQS PACK_LEGACY_*

# payload dirs copied to the dest root (copy-based on purpose; 'plugins' is skipped by
# --no-plugin). The payload is plugins/opencode-mistral-usage/ — OpenCode auto-discovers
# package directories under <config>/plugins/, so the plugin lands at
# <dest>/plugins/opencode-mistral-usage/ with no cli.json edit needed.
PACK_PAYLOAD_DIRS="plugins"

# optional warnings, printed by `check` before anything is installed (never fail)
pack_extra_checks() {
  if ! command -v opencode >/dev/null 2>&1; then
    echo "install: warning: no 'opencode' CLI on PATH — this pack installs into the OpenCode config dir; the plugin only activates inside the OpenCode TUI" >&2
  fi
}

# printed after a successful install of this pack
pack_next_steps() {
  cat <<'EOF'

Next steps:
  1. Start OpenCode (or /reload in a running TUI) — the MISTRAL section appears at the top
     of the sidebar once a Mistral key is available (run `vibe --setup` once, or
     /connect -> Mistral in OpenCode).
  2. Alternative install path — `opencode plugin add` from this repo's subdirectory
     (managed package store + cli.json entry instead of a copy under <config>/plugins/).
     Pick ONE of the two paths, not both:
       opencode plugin add 'github:GoncaloJoaoCorreia/agent-packs#main::path:packs/mistral-usage/plugins/opencode-mistral-usage'
     If you previously cloned opencode-mistral-usage into <config>/plugins/opencode-mistral-usage/
     by hand, remove that copy first (rm -rf) so the plugin is not loaded twice.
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
    # AP_* config for ap_install_pack (in install-lib.sh)
    # shellcheck disable=SC2034
    AP_DEST=$dest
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
    components=""
    # shellcheck disable=SC2086  # $inst is an intentional word list
    for d in $inst; do components="$components $d/"; done
    echo "Installed pack '$PACK_NAME' $version -> $dest"
    echo "  components:${components:- (none — --no-plugin)}"
    pack_next_steps
    ;;
  *)
    echo "pack install.sh: usage: install.sh check | install <dest> <version> [--no-plugin]" >&2
    exit 2
    ;;
esac
