# open-driver pack

[![test](https://github.com/GoncaloJoaoCorreia/agent-packs/actions/workflows/test.yml/badge.svg)](https://github.com/GoncaloJoaoCorreia/agent-packs/actions/workflows/test.yml)
[![build](https://github.com/GoncaloJoaoCorreia/agent-packs/actions/workflows/release.yml/badge.svg)](https://github.com/GoncaloJoaoCorreia/agent-packs/actions/workflows/release.yml)
[![open-driver](https://img.shields.io/badge/dynamic/json?url=https://github.com/GoncaloJoaoCorreia/agent-packs/releases/latest/download/manifest.json&query=%24%5B%27packs%27%5D%5B%27open-driver%27%5D%5B%27version%27%5D&label=open-driver)](https://github.com/GoncaloJoaoCorreia/agent-packs/releases/latest)
[![license](https://img.shields.io/badge/license-Unlicense-blue)](../../UNLICENSE)

The **open-driver** pack of [agent-packs](../../README.md) — a library of
[OpenCode v2](https://opencode.ai/v2/docs/) agents, commands, skills — and one TUI plugin.
Installed by the repo-root `install.sh` (see [`packs/README.md`](../README.md)).

It ships the **driver** — `/driver` runs an entire feature cycle for
you. Each phase runs as its own subagent with a fresh context window, coordinated through a
state file, so no single conversation ever has to hold the whole cycle. The `driver` agent
itself is declared `hidden: true` (it is only reached via `/driver`, which selects it
explicitly), so it does not show up in the agent picker — plus
**driver-viz**, a sidebar plugin that shows the live phase flow chart of the current run
(see [Driver sidebar](#driver-sidebar-driver-viz)).

## Contents

- [Quick start](#quick-start)
- [What a run does](#what-a-run-does)
- [Driver sidebar (driver-viz)](#driver-sidebar-driver-viz)
- [Usage](#usage)
- [What lands in your repo](#what-lands-in-your-repo)
- [Requirements & limitations](#requirements--limitations)
- [Hacking on this library](#hacking-on-this-library)

## Quick start

```sh
curl -fsSL https://raw.githubusercontent.com/GoncaloJoaoCorreia/agent-packs/main/install.sh | sh
```

> [!TIP]
> The final `pr` phase needs an authenticated forge CLI to push the branch and open the
> PR/MR for you — `gh` for GitHub, `glab` for GitLab, `forgejo-cli` for Forgejo — see step 4 below.

The installer fetches the latest release's `manifest.json`, lists the available packs with
their versions in a checkbox TUI (or `--plain` numbered prompt), and asks which to install
(multiple selectable; pass pack names / `all` explicitly to skip the prompt — see `--list`;
no TTY + no args exits with an error). It downloads this pack's `open-driver.tar.gz`,
verifies its sha256 against the manifest, and installs this pack's payload —
`agents/`, `commands/`, `plugins/`, `agent-scripts/`, `skills/` —
into `~/.config/opencode/` (or `$XDG_CONFIG_HOME/opencode`). OpenCode reloads config
automatically — no restart needed. Pass `--no-plugin` to skip the driver-viz sidebar
plugin. The installer requires `python3` and `git` (hard prerequisite — it fails with a
clear message otherwise; see [Requirements & limitations](#requirements--limitations)).

Working in a local checkout of this repo? Run `./install.sh` there instead — it detects the
checkout and installs straight from source (same copy-based install; nothing is built).
Re-run it after pulling changes.

<details>
<summary><b>Install details</b></summary>

- **Latest release only.** Each install stamps `agent-packs.open-driver.version` and writes
  `agent-packs.open-driver.manifest` into the config dir; the manifest lets reinstalls remove
  files that were deleted upstream (and cleans up the legacy pre-rename
  `opencode-agents.manifest` once). Installs only ever touch `agents/`, `commands/`,
  `skills/`, `agent-scripts/`, `plugins/` (unless `--no-plugin`) and those two meta files.
- **`.agent/` and `__pycache__/` are never installed.** OpenCode discovers
  `agents/**/*.md` recursively, so shipping a legacy `.agent/*.md` (old driver history)
  would register `.agent/history` / `.agent/decisions` as agents. The release tarball and
  the installer both strip them; re-running the installer also removes previously
  installed copies.
- **Driver helper scripts.** `agent-scripts/` installs to
  `${XDG_CONFIG_HOME:-$HOME/.config}/opencode/agent-scripts/` (shipped as this pack's
  payload, see `install.sh` `PACK_PAYLOAD_DIRS`) and holds the four scripts
  the driver agents call from there: `detect-forge.sh` (forge detection for the `pr` phase,
  mirroring `skills/driver-conventions/SKILL.md` §7.1), `driver-state.py`
  (atomic, merge-never-clobber access to `.plan/<slug>/state.json`),
  `save-linear-attachments.py` (eager download of a Linear issue's attachments at
  spec-fetch time — preplan/plan persist `.plan/<slug>/spec.md` with local links, G-23)
  and `qa-command.sh` (the repo-local QA-command cache `git config driver.qa`, §7.3 —
  G-24). See `agent-scripts/README.md` in this repo for their contracts.
  Likewise `skills/driver-conventions/` ships as this pack's payload.
- **Copy-based on purpose** (OpenCode's discovery skips symlinked agent files) — don't
  symlink the directories yourself; see [AGENTS.md](AGENTS.md) for details.
- Releases are cut with the manual **Release** workflow on GitHub (semver tag
  auto-incremented from the latest, validated repo, checksummed assets attached).
- **Public repo, no auth needed** — the one-liner above and the release downloads work
  unauthenticated.

</details>

Before your first run, in the repo you want to work on:

1. Configure the Linear MCP server in that repo's `opencode.jsonc` (the driver reads issues
   through it, read-only):

   ```jsonc
   { "mcp": { "linear-project": { "type": "remote", "url": "https://mcp.linear.app/mcp", "enabled": true } } }
   ```

2. Add `.plan/` to that repo's `.gitignore` (ready-made line in `snippets/gitignore.txt`).
3. Pick a model (and variant) with `/models` — all driver phases inherit your session model.
4. Authenticate the forge CLI for your remote — `gh auth login` (GitHub), `glab auth login`
   (GitLab), or `forgejo-cli auth login` (Forgejo). The `pr` phase needs it to push the
   branch and open/update the PR/MR. On the first run the driver detects the forge from the
   origin remote (probing the CLIs on self-hosted instances) and caches it repo-locally in
   `git config driver.forge`, so later runs skip detection — override anytime with
   `--forge github|gitlab|forgejo`. Without a recognized forge or an authenticated CLI,
   the `pr` phase skips with a note and you push/open the PR/MR yourself.

Then, from the repo root:

```text
/driver ABC-123        # full cycle for a Linear issue
```

## What a run does

```mermaid
flowchart TD
    DRV["/driver ABC-123"] --> PRE[preplan] --> PLAN["plan (you approve)"]
    PLAN --> FAN

    subgraph FAN["implement — one task per commit, gated before the next"]
        direction TB
        IMP["implement task"] --> AUDT["spec-audit · task"]
        AUDT --> QAT["quality-gate · task"]
        QAT --> NEXT["next task"]
        NEXT --> IMP
    end

    FAN --> AUDC["spec-audit · cycle"] --> REV[code-review] --> QAC["quality-gate (full QA)"]
    QAC --> PR["pr (push + open)"]

    style DRV fill:#e1f5fe,stroke:#01579b,stroke-width:2px
```

| Phase | Run standalone | What happens |
|---|---|---|
| preplan | `/phases/preplan` | Fetches the Linear issue (or takes a pasted/file spec), picks the QA command (cached per repo in `git config driver.qa` after the first confirmation), checks the repo setup, writes `.plan/<slug>/state.json` |
| plan | `/phases/plan` | Explores the code and writes `.plan/<slug>/plan.md` + `manifest.json` + `tasks/*.md` — you get asked to approve the plan before anything is built |
| implement | `/phases/implement` | One plan task per commit, in dependency order (`feat`/`fix`/… with module scope); each commit is then gated per task (below; skipped for a single-task manifest when the cycle-scope gates run) |
| spec-audit | `/phases/spec-audit` | Verifies acceptance criteria against the actual code/commits (runs the plan's verification commands) — once per task right after its commit (`scope=task`), and once over everything at the end (`scope=cycle`; criteria marked `scope: "cycle"` in the manifest are checked there). Per-task spawns are skipped for a single-task manifest when the cycle-scope gates run (verdict recorded as `skipped`) |
| code-review | `/phases/code-review` | Reviews the cycle's commits, findings prioritized blocker → nit |
| quality-gate | `/phases/quality-gate` | Runs QA and records the verdict — per task the task's scoped `qa.command` from the manifest (skipped when the task declares none; `--qa-scope full` runs the full command per task), and once at cycle end the full `state.qa.command`; failures feed back into repair rounds. Per-task runs are skipped for a single-task manifest when the cycle-scope gates run (verdict recorded as `skipped`) |
| pr | `/phases/pr` | Pushes the branch and opens/updates a PR/MR against the repo's default branch via the forge CLI (`gh` / `glab` / `forgejo-cli`), with a short, review-focused description that follows the repo's PR/MR template when one exists |

Per-task gating: right after each task's commit
the driver runs spec-audit (`scope=task`) and quality-gate (`scope=task`) for that task,
each with bounded repair rounds — so every commit on the branch is already audited and gated
before the next task builds on it, and a task counts as done only when its commit passed both
gates. For a single-task manifest where the cycle-scope spec-audit + quality-gate are in the
run set, the per-task gates are skipped entirely — the verdicts are recorded as `skipped`
without spawning, since the cycle-scope runs already cover the only task. After all tasks,
spec-audit and quality-gate run once more at cycle scope (quality-gate
then always runs the full QA command) to catch cross-task integration issues; code-review
always reviews the whole cycle.

Audit, review, and quality-gate never edit code — when they find something, the driver
sends `implement` back with just those findings/failures, in bounded repair rounds
(`--max-rounds`, default 2, per gate). A round's verdict fails only on blocker/major findings;
minor/nit findings are recorded as warnings. If anything still fails after the max rounds,
the driver asks you whether to continue anyway or abort; a phase that errors out prompts
retry/skip/abort. Re-running `/driver` resumes from `.plan/<slug>/state.json` instead of
starting over.

Pre-flight: you must be in a git repo (the session moves to the repo root if needed); a
dirty working tree pauses the run; on `main`/`master`/`develop`/`dev` the driver creates a
`feat/<slug>` branch for you.

## Driver sidebar (driver-viz)

The installer also drops a TUI-only plugin into `~/.config/opencode/plugins/driver-viz/`
(OpenCode auto-discovers it — no extra config; `--no-plugin` skips it). While a `/driver`
run is active in the repo you're in, the TUI sidebar shows an animated flow chart of the
run, read live from `.plan/<slug>/state.json`:

```text
◆ DRIVER ABC-123  feat/ABC-123  PR #42  1/2  ⏱ 12m34s
✓ Preplan
✓ Plan   [Open Plan]
┃ Implement  3/7    ← connector pulses while the phase above runs
  ●●◐○○○           ← per-task dots, colored by state, animated while implement runs
▸ Audit
○ Review
○ QA
○ PR
──────────
Total 1h02m03s · Tokens 128k · +412 -37 · [Open report]
```

<img src="docs/driver-viz-sidebar.png" width="420" alt="driver-viz sidebar flow chart in the OpenCode TUI">

`✓` done · `✗` failed · `⊘` skipped · `○` pending · spinner on the running phase (only one
phase shows as running at a time; the spinner is tinted a guaranteed non-white color).
The in-progress per-task dot animates through the circular set `◐◓◑◒` (the phase-level
running glyph keeps the braille spinner); when the implement phase has a single task,
neither the dots row nor the `n/total` counter is rendered.
Worktree runs (`--worktree`) show up automatically — the driver moves the session into
the worktree. While a phase runs, the header shows an elapsed-time counter (`⏱`, from the
earliest `phases.*.started_at`); once the plan phase is done, the Plan row offers a
clickable `[Open Plan]` (palette fallback: "Driver: open plan") that opens
`.plan/<slug>/plan.md` with the system default app. When the run completes (all phases
done/skipped), a completion block below the chart shows total time, token usage when the
session exposes it, lines changed (`+A -D` from `git diff --numstat` merge-base..HEAD), and
a clickable `[Open report]` (palette fallback: "Driver: open report") when the driver has
written `.plan/<slug>/report.md`.
During a **cycle-scope fix round** (a failed spec-audit / code-review / quality-gate round
whose repair is being committed by a fix-mode implement spawn), the failed gate phase keeps
the animated spinner — it is promoted to running while no other phase runs, so the `⏱`
header keeps ticking — and an extra plugin-only `↻ Fix rN` row appears directly under it:
braille spinner while the fix runs (static `◐` with `animate: false`), `✓` once the fix has
landed, hidden again once the gate phase is done. Detection uses the explicit
`implement.runs[]` marker (`commit: null` while the fix spawn is in progress) with a
fallback derivation from the `audit`/`review`/`qa` round + fix lists for runs recorded by
older drivers. Cycle-scope fix rounds only — during task-scope fixes the running Implement
phase and the failed task dot already show the progress.
The sidebar is session-scoped: it shows only runs whose `state.session_id` (recorded by
the driver at run start) matches the current session's ID, switches immediately to a newly
started run of this session, and `/driver-viz` (palette: "Driver: show next run") cycles
only this session's runs. The filter is strict — no fallback: when the current session ID
is unknown, no run matches, runs have `session_id: null` (older drivers), or a run's
state.json is unparseable, the list is empty and the section is hidden. The section also
hides itself in repos without a `.plan/` directory. To
disable the animation, register the plugin with options in `cli.json`:
`"plugins": [{ "package": "/abs/path/to/.config/opencode/plugins/driver-viz", "options": { "animate": false } }]`.

## Usage

```text
/driver ABC-123                                  # full cycle, fetches the Linear issue
/driver "add rate limiting to the API"           # raw spec — the driver asks for a slug (e.g. ABC-123)
/driver ABC-123 --phases plan,implement          # only some phases (progress is kept, so this resumes)
/driver ABC-123 --skip code-review,quality-gate # all phases except these (cannot be combined with --phases)
/driver ABC-123 --worktree                       # whole cycle inside a new git worktree named ABC-123
/driver ABC-123 --max-rounds 3 --qa "npm test"   # cap repair rounds, pin the QA command
/driver ABC-123 --force                          # re-run the requested phases even if already done
/driver ABC-123 --draft                          # open the PR/MR as a draft
/driver ABC-123 --forge gitlab                   # force the forge (auto-detected + cached otherwise)
/driver ABC-123 --plan-variant thorough          # use a variant implementation of a phase
/driver ABC-123 --qa-scope full                  # run the full QA command after every task too
/phases/spec-audit ABC-123                       # run a single phase standalone
```

| Flag | Effect |
|---|---|
| `--phases a,b,...` | Run only these phases (default: all) |
| `--skip a,b,...` | Skip these phases — marked `skipped`, never run (incl. their per-task gates). Mutually exclusive with `--phases`; on a fresh run `preplan`/`plan` cannot be skipped. Independently, a single-task manifest with the cycle-scope gates in the run set also skips the per-task gates |
| `--worktree` | Run the cycle in a new git worktree named after the slug |
| `--max-rounds N` | Max audit/review/qa repair rounds (default 2) |
| `--qa "cmd"` | QA command override (otherwise auto-detected and confirmed with you); the command is persisted per repo in `git config driver.qa` and reused on later runs — override with `git config driver.qa "..."` |
| `--qa-scope scoped\|full` | Per-task quality-gate source: the task's scoped `qa.command` (default) or the full QA command; the cycle-scope run always uses the full command |
| `--force` | Re-run the requested phases even if marked done |
| `--draft` | Open the PR/MR as a draft (`pr` phase) |
| `--forge auto\|github\|gitlab\|forgejo` | Forge used by the `pr` phase (default `auto`: detect from the origin remote, cached in `git config driver.forge`; a concrete value is persisted to that cache) |
| `--<phase>-variant <name>` | Swap in a variant implementation of a phase |

## What lands in your repo

- **`.plan/<slug>/`** — scratch, gitignored: `state.json` (cycle state), `spec.md` (raw
  spec — also written for Linear issues, with downloaded attachments rewritten to local
  links), `attachments/` (eagerly downloaded Linear issue attachments), `plan.md`,
  `manifest.json`, `tasks/*.md`, `qa.log`, `audit-round-<n>.md` (audit evidence),
  `pr-body.md` (PR description draft), plus per-task gate artifacts `audit-<task>-round-<n>.md` and `qa-<task>-round-<n>.log` (not written when the per-task gate is skipped for a single-task manifest — the verdicts are then recorded as `skipped` in `state.json`).
- **Commits** — one per plan task, conventional format with the module as scope
  (`feat(auth): ...`) plus `Driver-Task:` / `Refs:` trailers. No phase pushes — except the
final `pr` phase, which pushes the branch and opens the PR.
- **Branch** — `feat/<slug>`, created automatically on protected branches.

## Requirements & limitations

- **Install requires `python3` and `git`.** `install.sh` hard-fails with a clear message
  before installing (or downloading, in release mode) when `python3` cannot execute or
  `git` is missing — the installed `agent-scripts/` (`driver-state.py`, `detect-forge.sh`,
  `save-linear-attachments.py`) need both. A forge CLI (`gh` / `glab` / `forgejo-cli`) is optional: only the `pr` phase
  uses one, and it degrades gracefully (skips with a note) without it.
- **Interactive TUI only.** The driver asks questions along the way (slug, plan approval,
  QA command, retries), so headless `opencode run` is not supported.
- **Linear is used read-only** (`get_issue`, `list_comments`, …); the driver never comments
  on or updates issues.
- **The `pr` phase needs the forge CLI authenticated and the remote recognized** —
  `gh auth login` for GitHub, `glab auth login` for GitLab, `forgejo-cli auth login` for
  Forgejo. The forge is auto-detected from the origin remote and cached in
  `git config driver.forge` (`--forge` overrides); on an unrecognized remote or missing
  CLI the phase skips with a note and you push/open the PR/MR yourself.
- **Permissions are permissive by default**: shell commands run without allow/deny
  prompts in all driver agents. Safety comes from the hard `deny` rules (no `git push`
  outside `driver/pr`, no subagent spawning, edit scoped per phase, Linear writes denied).
- All phases inherit your session's model/variant (`/models`).
- Optional: OpenCode's built-in `/goal "<objective>"` can wrap a driver session — the
  driver is idempotent via `state.json`, so repeated goal rounds just resume. (`/goal` is a
  TUI command and isn't available in headless `opencode run`.)

## Hacking on this library

The repo layout, file-format contracts (`.plan/<slug>/state.json`, `manifest.json`, commit
message format — single source of truth in `skills/driver-conventions/SKILL.md` (this
pack's payload, installed as `<config>/skills/driver-conventions/SKILL.md`) with JSON
schemas beside it), extension points,
and hard-won gotchas are documented in [AGENTS.md](AGENTS.md) (pack-local) and the repo-root
[AGENTS.md](../../AGENTS.md).
