#!/usr/bin/env python3
"""Assemble manifest.json (+ optional cumulative history.json) for a manifest release.

Usage:
  assemble-manifest.py --out manifest.json --release vX.Y.Z --artifacts DIR \
      --changed "open-driver vibe-skills" [--prev-manifest prev.json] \
      [--history-out history.json [--prev-history prev-history.json]]

For every pack in --changed, reads DIR/<name>.meta.json ({version, description, asset,
sha256}) written by packs/<name>/scripts/release.sh. For every other pack discovered under
packs/*/pack.conf, carries the entry over from --prev-manifest (unchanged packs keep their
previous version + asset, which the workflow re-uploads from the previous release so every
release is self-contained). Without --prev-manifest, only the changed packs are listed.

Output schema:
  {"schema": 1, "release": "<tag>", "packs": {"<name>": {"asset", "description", "sha256",
   "version"}}}

With --history-out, also writes a cumulative history.json mapping pack versions to the
release tag that introduced them:
  {"schema": 1, "packs": {"<name>": {"<version>": "<tag>"}}}
Loaded from --prev-history when present; a missing previous history starts fresh (only the
changed packs' new entries). Entries are never removed, so retired packs keep resolving.
"""
import argparse
import json
import os
import sys


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True)
    ap.add_argument("--release", required=True)
    ap.add_argument("--artifacts", required=True, help="dir with <pack>.meta.json + packs/<pack>.tar.gz")
    ap.add_argument("--changed", default="", help="space-separated changed pack names")
    ap.add_argument("--prev-manifest", default=None)
    ap.add_argument("--history-out", default=None, help="also write cumulative history.json here")
    ap.add_argument("--prev-history", default=None, help="previous release's history.json (absent = fresh start)")
    ap.add_argument("--repo-root", default=".")
    args = ap.parse_args()

    changed = args.changed.split()
    packs = {}

    prev = {}
    if args.prev_manifest:
        with open(args.prev_manifest, encoding="utf-8") as f:
            prev = json.load(f).get("packs", {})

    # every pack known to the repo
    all_packs = sorted(
        d for d in os.listdir(os.path.join(args.repo_root, "packs"))
        if os.path.isfile(os.path.join(args.repo_root, "packs", d, "pack.conf"))
    )

    for name in all_packs:
        if name in changed:
            frag = os.path.join(args.artifacts, f"{name}.meta.json")
            if not os.path.isfile(frag):
                print(f"FAIL: changed pack {name!r} has no meta fragment {frag}", file=sys.stderr)
                return 1
            with open(frag, encoding="utf-8") as f:
                packs[name] = json.load(f)
        elif name in prev:
            packs[name] = prev[name]
        # else: no previous entry and not changed -> not in this release

    for name in changed:
        if name not in packs:
            print(f"FAIL: changed pack {name!r} is not a known pack", file=sys.stderr)
            return 1

    for name, e in packs.items():
        asset = e.get("asset", "")
        # GitHub release upload keeps only the basename of each uploaded file, so the
        # manifest's asset must be a bare filename — "packs/x.tar.gz" would 404.
        if "/" in asset or asset != f"{name}.tar.gz":
            print(f"FAIL: {name}: asset must be the bare filename {name}.tar.gz, got {asset!r}",
                  file=sys.stderr)
            return 1

    manifest = {"schema": 1, "release": args.release, "packs": packs}
    with open(args.out, "w", encoding="utf-8") as f:
        # ensure_ascii=False keeps descriptions readable (the installer's awk parser
        # prints raw field values, so escaped \uXXXX would show up in --list)
        json.dump(manifest, f, indent=2, sort_keys=True, ensure_ascii=False)
        f.write("\n")
    print(f"manifest: release {args.release}, packs: {', '.join(sorted(packs)) or '(none)'}")

    if args.history_out:
        history = {"schema": 1, "packs": {}}
        prev_hist_present = bool(args.prev_history and os.path.isfile(args.prev_history))
        if prev_hist_present:
            with open(args.prev_history, encoding="utf-8") as f:
                history = json.load(f)
            history.setdefault("schema", 1)
            history.setdefault("packs", {})
        hp = history["packs"]
        for name in changed:
            # setdefault: a version maps to the tag of the release that introduced it
            hp.setdefault(name, {}).setdefault(packs[name]["version"], args.release)
        with open(args.history_out, "w", encoding="utf-8") as f:
            json.dump(history, f, indent=2, sort_keys=True, ensure_ascii=False)
            f.write("\n")
        n = sum(len(v) for v in hp.values())
        print(f"history: {args.history_out}, {n} pack-version entries (fresh start: {not prev_hist_present})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
