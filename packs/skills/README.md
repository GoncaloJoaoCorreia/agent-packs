# skills

[![skills](https://img.shields.io/badge/dynamic/json?url=https://github.com/GoncaloJoaoCorreia/agent-packs/releases/latest/download/manifest.json&query=%24%5B%27packs%27%5D%5B%27skills%27%5D%5B%27version%27%5D&label=skills)](https://github.com/GoncaloJoaoCorreia/agent-packs/releases/latest)

Agent Skills (`SKILL.md`, [agentskills.io](https://agentskills.io) format) kept in one
place so the same skills work on **Mistral Vibe**, **OpenCode**, and **cloud Vibe** (Vibe
Work at chat.mistral.ai and cloud sessions).

## Included skills

| Skill | What it does | How to use |
|---|---|---|
| `init-agents-md` | Creates or refreshes a repo's root `AGENTS.md`: it inspects the repo, shows you the full draft for approval before writing anything, then writes the file. Ships with preloaded standing conventions — comments, commits & PRs (incl. no AI attribution), branch naming with issue key, SemVer 2.0.0, Keep a Changelog 1.1.0, value-based tests, safety rules — so you don't have to re-explain them in every repo. | Run `/init-agents-md` from the repo root. Pass tweaks in the prompt, e.g. `/init-agents-md drop the commits rule`. |

## Install

From a checkout of this repo:

```sh
./install.sh skills
```

Or without a checkout (downloads the latest release):

```sh
curl -fsSL https://raw.githubusercontent.com/GoncaloJoaoCorreia/agent-packs/main/install.sh | sh -s -- skills
```

The installer auto-detects which harnesses you have — the `vibe`/`vibe-acp` CLI or a
`${VIBE_HOME:-~/.vibe}` home, the `opencode` CLI or a
`${XDG_CONFIG_HOME:-~/.config}/opencode` config dir — and copies `skills/` into **every
detected harness home** (`~/.vibe/skills/`, `~/.config/opencode/skills/`), each with its
own install manifest for clean reinstalls/updates. To install into exactly one target,
override the dest:

```sh
./install.sh skills --dest "${XDG_CONFIG_HOME:-$HOME/.config}/opencode"   # OpenCode only
./install.sh skills --dest "${VIBE_HOME:-$HOME/.vibe}"                    # Vibe only
```

If no harness is detected the installer warns and falls back to the Vibe home, so the
files are in place before you install a CLI.

Afterwards:

- **Vibe**: run `/reload` — the skills show up in `/skills` as user-level skills and as
  slash commands (e.g. `/init-agents-md`). Use `/skills` to toggle individual skills.
- **OpenCode**: no restart needed, config reloads automatically — the skills are available
  as `/init-agents-md` (user-level skills in the opencode config dir).

No installer? Point the harness straight at the skills in this checkout — Vibe via
`~/.vibe/config.toml`:

```toml
skill_paths = ["/absolute/path/to/agent-packs/packs/skills/skills"]
```

or OpenCode via a symlink/copy of `packs/skills/skills` into
`${XDG_CONFIG_HOME:-~/.config}/opencode/skills/` (project-level
`.opencode/skills/` works per repo too).

## Use in cloud Vibe

Every release publishes these skills to the Mistral registry automatically, so they
are available in Vibe Work and cloud sessions: invoke them with `@init-agents-md`
in chat.mistral.ai. In the local Vibe CLI you can also pull the shared registry copies
via `experimental_enable_registry_skills = true` in `~/.vibe/config.toml` and the
**Shared** tab of `/skills` — local files win on name collisions, so this repo stays
the source of truth.

## For maintainers

Add a skill as `skills/<name>/SKILL.md` (Agent Skills format, one directory per
skill — the files are portable across harnesses; Vibe-only frontmatter keys such as
`user-invocable` are ignored by OpenCode). CI validates every skill on each PR; every
release of this pack publishes them to the cloud registry. See
[docs/local-and-cloud.md](docs/local-and-cloud.md) for how the local (Vibe + OpenCode)
and cloud installs work under the hood.
