# mistral-usage pack

Ships the [**opencode-mistral-usage**](https://github.com/GoncaloJoaoCorreia/opencode-mistral-usage)
plugin — an [OpenCode](https://opencode.ai) TUI plugin that shows your **Mistral VIBE budget
usage** in the sidebar, in the footer statusline, or both:

```
▼ MISTRAL ◐                VIBE 27%   ← statusline chip (prompt/home footer)
  VIBE █████░░░░░░░░░░░ 27%
  11 days to reset
```

The plugin lives in this repo at
[`plugins/opencode-mistral-usage/`](plugins/opencode-mistral-usage/) (source of truth since
the migration from the standalone repo) and can be installed two ways — **pick one**:

## Install via this repo's installer (copy into `<config>/plugins/`)

```sh
curl -fsSL https://raw.githubusercontent.com/GoncaloJoaoCorreia/agent-packs/main/install.sh | sh
# pick "mistral-usage" in the picker, or non-interactively:
sh -s -- mistral-usage
```

This copies the plugin to `~/.config/opencode/plugins/opencode-mistral-usage/`, which OpenCode
**auto-discovers** — no `cli.json` edit needed. Re-running the installer updates it in place
(per-pack `agent-packs.mistral-usage.manifest` drives stale-file cleanup);
`--no-plugin` skips it.

## Install via `opencode plugin add` (managed package store + `cli.json`)

OpenCode's `plugin add` supports npm-style `::path:` subdirectory selectors on git sources,
so the plugin directory inside this repo is a valid target directly:

```sh
opencode plugin add 'github:GoncaloJoaoCorreia/agent-packs#main::path:packs/mistral-usage/plugins/opencode-mistral-usage'
# pin a release tag instead of main:
opencode plugin add 'github:GoncaloJoaoCorreia/agent-packs#v1.2.3::path:packs/mistral-usage/plugins/opencode-mistral-usage'
```

This clones the repo into OpenCode's managed package store and adds the entry to your global
`cli.json` automatically; afterwards `opencode plugin list` shows it (source + commit),
`opencode plugin update` pulls updates, and
`opencode plugin remove 'github:GoncaloJoaoCorreia/agent-packs#main::path:packs/mistral-usage/plugins/opencode-mistral-usage'`
uninstalls it. The plugin id stays `opencode-mistral-usage`, so state (e.g. the collapsed
sidebar section) carries over from the standalone-repo install.

> Don't use both paths for the same machine — the plugin would register twice. If you
> previously copied/symlinked a clone of the old standalone repo into
> `~/.config/opencode/plugins/opencode-mistral-usage/`, remove that copy first (`rm -rf`).

## Sign in to Mistral once

The plugin reads the key from exactly one of these (read-only; it never stores or writes a
key anywhere itself):

- **Vibe sign-in** (recommended if you connect to Mistral through Vibe/vibe-acp): run
  `vibe --setup` in a terminal once. The key is saved in your OS keyring (service
  `ai.mistral.vibe`) and the plugin reads it from there — zero config.
- **OpenCode `/connect`**: run `/connect` → Mistral → API key once; the plugin reads the
  stored credential via OpenCode's local API.

Then start `opencode` (or `/reload` in a running TUI). The MISTRAL section appears at the top
of the sidebar. If no key is found, a one-time dialog explains the two sign-in paths (reopen
it with `/mistral-usage-connect` or by clicking the hint line).

## Using it

- **Click the section header** to collapse/expand it — the state persists across restarts.
  Keyboard fallback: slash command `/mistral-toggle`.
- **Refresh on demand**: palette command **“Mistral: refresh usage”** (`Ctrl+P`) or slash
  `/mistral-usage`. The section also polls every 60 s on its own.
- **Bar**: `█`/`░` show the share of the current billing-period VIBE budget already used —
  green under 80 %, yellow under 95 %, red at 95 %+. Below the bar, one line shows the
  time until reset.
- **Where the usage shows up** — switchable at runtime with **“Mistral: choose usage
  display”** (`Ctrl+P`) or slash `/mistral-usage-display` (persisted across restarts):
  - **Sidebar only** (default): the section above.
  - **Statusline only**: a numerical `VIBE 42%` chip in the prompt footer (and the home
    footer), colored like the bar — no bar, no reset line.
  - **Both**: sidebar section + statusline chip.

  If you installed via `opencode plugin add`, you can also pin the mode statically through
  plugin options in `cli.json` (the dialog still overrides it later):

  ```json
  {
    "$schema": "https://opencode.ai/v2/cli.json",
    "plugins": [{ "package": "opencode-mistral-usage", "options": { "display": "statusline" } }]
  }
  ```

  Valid values are `"sidebar"` (default), `"statusline"`, `"both"`; anything else is
  ignored. This is the only plugin option the plugin reads — API keys are never taken from
  options or env vars.

## Under the hood

The plugin calls only `GET /v1/billing/subscription`, `GET /v1/billing/budget` and
`GET /v1/users/me/workspaces` on `https://api.mistral.ai` (standard key as `x-api-key` +
Bearer, 10 s timeout, all failures degrade to typed states). No admin endpoints are called.
The API key is never taken from environment variables or config files.

## Development

The plugin is plain TypeScript with no build step; its package dir is self-contained (all
non-relative imports are `node:` builtins or host-resolved packages), which is what makes
the `::path:` install above work. `scripts/validate.sh` in this pack checks that layout,
and runs the unit suite when node ≥ 22.18 is on PATH:

```sh
cd packs/mistral-usage/plugins/opencode-mistral-usage
npm ci               # dev-only: typescript for the typecheck (package-lock.json is committed)
npm run typecheck    # tsc --noEmit
npm test             # node --test test/ (node >= 22.18 runs the .ts directly; tests mock fetch)
```

The `test/` dir is repo-only: the release tarball strips `plugins/*/test/`, so it never
lands in installed config dirs from release-mode installs.

## License

Released into the public domain under the [Unlicense](https://unlicense.org/) — see
the `LICENSE` inside the plugin directory. No rights reserved.
