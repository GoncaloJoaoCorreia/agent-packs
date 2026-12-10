# AGENTS.md — mistral-usage pack

The **mistral-usage** pack of [agent-packs](../../README.md) — ships the
**opencode-mistral-usage** TUI-only OpenCode v2 plugin (Mistral VIBE budget usage bar in
the sidebar). Migrated from the standalone `opencode-mistral-usage` repo: this pack is now
the source of truth. No build step.

## Layout

```
pack.conf                       # pack metadata (contract: ../README.md)
install.sh                      # pack-owned installer — PACK_PAYLOAD_DIRS="plugins"
plugins/opencode-mistral-usage/ # THE plugin payload — also the `opencode plugin add` target:
  package.json                  #   name + Plugin.define id stay "opencode-mistral-usage";
                                #   exports "./tui" -> ./src/tui.tsx; deps host-resolved
  package-lock.json             #   committed (npm ci for the local typecheck)
  tsconfig.json                 #   typecheck config (noEmit)
  LICENSE                       #   Unlicense
  src/tui.tsx                   #   sidebar section UI (slot claim, polling, collapse, commands)
  src/lib/mistral.ts            #   typed Mistral API client — never throws, degrades to UsageError
  src/lib/format.ts             #   pure helpers (renderBar, barLevel, formatResetIn, ...)
  test/*.test.ts + index.js     #   node:test, mocked fetch — never hit the live API
scripts/release.sh              # pack-owned release builder (ap_release_pack wrapper)
scripts/validate.sh             # layout + package contract + self-containment + node --test (+tsc)
README.md                       # user-facing doc (both install paths) — NOT shipped
```

## Install / verify

- Repo-root `./install.sh` installs this pack (source mode inside the checkout copies from
  source; release mode downloads `mistral-usage.tar.gz`). Payload lands at
  `<config>/plugins/opencode-mistral-usage/`, which OpenCode auto-discovers. `--no-plugin`
  skips the `plugins/` dir (this pack's only payload). Meta files:
  `agent-packs.mistral-usage.version` / `.manifest` in the config dir.
- **Second install path (stretch goal, keep working)**: the plugin dir is a valid
  `opencode plugin add` target via the git `::path:` subdirectory selector —
  `opencode plugin add 'github:GoncaloJoaoCorreia/agent-packs#main::path:packs/mistral-usage/plugins/opencode-mistral-usage'`.
  Therefore the plugin dir must stay **self-contained**: every non-relative import is a
  `node:` builtin or a host-resolved package (`@opencode/plugin`, `@opentui/*`, `solid-js`);
  `scripts/validate.sh` enforces exactly that. Don't add repo-relative imports or files the
  plugin needs at runtime outside its dir.
- `test/` under `plugins/` is stripped from the release tarball (`ap_release_pack`), same
  rule as driver-viz — keep heavy test harnesses out of the payload.
- Sanity check after changes: `sh scripts/validate.sh` (root) must pass — it runs this
  pack's `scripts/validate.sh` plus a smoke install of every pack — and
  `XDG_CONFIG_HOME=$(mktemp -d) ./install.sh --source --dest <tmp> mistral-usage` must
  produce `<tmp>/plugins/opencode-mistral-usage/package.json`.
- Releases are cut automatically on pushes to `main` touching `packs/**` (per-pack version
  from conventional commits, in the release `manifest.json`).

## Commands (plugin dir)

```sh
npm ci               # dev-only deps (typescript); lockfile is committed
npm run typecheck    # tsc --noEmit
npm test             # node --test test/
```

Verify in this order: `npm run typecheck && npm test`. CI runs `node --test` via this pack's
`scripts/validate.sh` (test.yml installs node 22).

## Toolchain quirks (hard-earned — do not rediscover)

- **Node ≥ 22.18 required** for the tests — they run as raw `.ts` via type stripping. Use
  **erasable TS only** (no enums / namespaces / parameter properties).
- tsconfig has no `allowImportingTsExtensions`, so relative imports need the explicit `.ts`
  extension **plus a `// @ts-ignore` line** (TS5097) to satisfy both `tsc` and Node type
  stripping. Pattern is already in `src/tui.tsx` / `test/*.ts`.
- `src/tui.tsx` needs a per-file `/** @jsxImportSource @opentui/solid */` pragma — tsconfig
  pins `jsxImportSource: solid-js`, which lacks OpenTUI JSX intrinsics.
- `npm install` prints an `EBADENGINE` warning (`@opentui/core` wants node ≥ 26) — harmless
  on v22; install/tsc/tests all pass.
- `node --test test/` only works because of `test/index.js` (Node 22 treats a bare directory
  arg as a glob/script). Bare `node --test` discovers the tests directly.

## OpenCode plugin API gotchas (verified against @opencode/plugin 2.3.2)

- V2 shape: `export default Plugin.define({ id, setup(context) })` imported from
  `@opencode/plugin/tui`.
- Slots: `context.ui.slot({ prepend | append | before | after | replace: "sidebar.content", render })`
  — exactly one placement key; same-anchor claims coexist in **plugin enable order**. This
  plugin uses `prepend` (top of sidebar); `append` puts it at the bottom.
- **Mouse handlers go on `<text>` elements (`onMouseDown`), never on `<span>`** — span
  handlers are silently dropped by the reconciler.
- `context.client.credential.list()` resolves to `CredentialEntry[]` **directly** — do NOT
  read `.data` off the result.
- The `sidebar.content` slot input exposes only `{ sessionID }` — no width → bars are a
  fixed 20 cells.
- Discovery-dir install (`<config>/plugins/<name>/`): OpenCode resolves `@opencode/plugin`,
  `@opentui/*` and `solid-js` at runtime — no `node_modules` needed. `plugin add` from git
  installs into the managed store instead. Don't run both paths at once (same plugin id
  would register twice).

## Keys / API

- Base `https://api.mistral.ai`. Only billing/users endpoints are called
  (`/v1/billing/subscription`, `/v1/billing/budget`, `/v1/users/me/workspaces`) with the
  standard key as `x-api-key` **and** `Authorization: Bearer`. No `/v1/admin/*` requests.
- Key resolution per refresh — exactly two READ-ONLY sources, in order: (1) stored
  `mistral` **key** credential via `credential.list()` (the ACTIVE key entry wins, any
  key-type entry is the fallback) — for `/connect` users; (2) the **OS keyring** entry of
  a Vibe sign-in, service `ai.mistral.vibe` / account `MISTRAL_API_KEY` (`security
  find-generic-password -w` on macOS, `secret-tool lookup` on Linux — the secret never
  appears in argv). **Env vars and plugin options are deliberately NOT read.** **Never log
  keys; the plugin never WRITES any credential anywhere.** If neither source has a key, the
  TUI shows a one-time setup dialog (`shouldShowSetup`); reopen via `/mistral-usage-connect`.
  Credential-store changes (`credential.updated` / `credential.switched`) trigger an
  immediate refresh.

## UI conventions (deliberate — don't "fix" them)

- One bar row (VIBE only): label padded to 5 cells; then bar + `42%`. No plan name, no
  currency amounts.
- One reset line below the bar: `formatResetIn()` → `x days to reset` from the VIBE
  budget's `reset_at`.
- Collapse state persisted via `context.storage.store`; poll every 60 s; palette/slash
  commands `/mistral-usage` (refresh), `/mistral-toggle` (collapse fallback),
  `/mistral-usage-connect` (setup help dialog).
- The render path must never crash the host TUI — wrap host calls in try/catch.

## Repo hygiene

- Conventional commits `feat(mistral-usage): …` / `fix(mistral-usage): …` — they drive this
  pack's per-release version bump.
- The standalone `opencode-mistral-usage` repo is left as-is (archived/redirect handled
  separately); do not edit it from here.
- `packs/mistral-usage/plugins/opencode-mistral-usage/README.md` intentionally does not
  exist — user-facing docs live in this pack's README.md (repo-only, stripped from the
  release tarball), so the `::path:` target stays a clean package dir.
