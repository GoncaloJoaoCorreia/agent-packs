/** @jsxImportSource @opentui/solid */
// opencode-mistral-usage — TUI-only OpenCode plugin.
//
// Shows the billing-period VIBE budget usage (/v1/billing/budget vibe_budget) either as a
// "MISTRAL" section in the sidebar (slot: sidebar.content, prepended above the built-in
// content, with a graphical bar and a relative "x days to reset" hint) or as a numerical
// "VIBE 42%" chip in the footer statusline (slots: prompt.footer.status +
// home.footer.status) — or both. The display mode is persisted
// (context.storage.store "display.mode"), seeded from the plugin option `display`
// (cli.json options), and switchable at runtime via /mistral-usage-display.
//
// - Header row is a <text> element with onMouseDown (a <text> is a scene Renderable, so the
//   handler attaches and hit-testing reaches it; handlers on <span> children are silently
//   dropped by the @opentui/solid reconciler — never put onMouse* on a <span>). Clicking
//   toggles collapse, persisted via context.storage.store so it survives restarts.
// - Keyboard/palette fallback: "Mistral: refresh usage", "Mistral: collapse/expand section"
//   and "Mistral: choose usage display" commands in a global keymap layer (palette + slash).
// - Usage is polled every 60 s and refreshed immediately on load and on command; both
//   surfaces read the same snapshot signal, so one fetch feeds both.
// - Graceful states: no key → clickable hint line plus a one-time setup dialog pointing
//   at the two sign-in paths (Vibe's `vibe --setup`, whose key lives in the OS keyring
//   under "ai.mistral.vibe" and is read read-only; or /connect → Mistral in OpenCode,
//   read via credential.list()); /mistral-usage-connect reopens the dialog.
//   401/403/network/parse → typed error lines; per-section errors render as small muted
//   notes. The render path never throws — every host call is wrapped defensively so API
//   drift cannot crash the TUI.
import { createSignal, Show } from "solid-js"
import { Plugin } from "@opencode/plugin/tui"
// @ts-ignore -- the host loader and node type stripping use the explicit .ts extension (TS5097 without allowImportingTsExtensions)
import { fetchUsage, readKeyringMistralKey, resolveStoredKey, shouldShowSetup, type CredentialClient, type ExecFile, type UsageError, type UsageSnapshot } from "./lib/mistral.ts"
// @ts-ignore -- see above
import { barLevel, formatResetIn, formatStatusPct, parseDisplayMode, renderBar, type BudgetDetailInfo, type DisplayMode } from "./lib/format.ts"

const POLL_MS = 60_000
const BAR_WIDTH = 20 // fixed bar cells; the sidebar.content slot input exposes no width (Q4), so we try a defensive read and fall back to this

// ---- defensive theme tokens (custom themes may omit entries; dig with hex fallbacks) ----

type ThemeLike = Record<string, unknown>

function dig(obj: unknown, path: string): unknown {
  let cur: unknown = obj
  for (const key of path.split(".")) {
    if (cur == null || typeof cur !== "object") return undefined
    cur = (cur as Record<string, unknown>)[key]
  }
  return cur
}

function color(theme: ThemeLike, paths: string[], fallback: string): unknown {
  for (const p of paths) {
    const v = dig(theme, p)
    if (v != null) return v
  }
  return fallback
}

function palette(theme: ThemeLike) {
  return {
    base: color(theme, ["text.base", "text.default"], "#e6edf3"),
    muted: color(theme, ["text.muted", "text.subdued", "text.faint"], "#8b949e"),
    accent: color(theme, ["text.action.primary.base", "text.action.primary.default", "accent", "primary"], "#58a6ff"),
    success: color(theme, ["text.feedback.success.base", "text.feedback.success.default", "success"], "#3fb950"),
    warning: color(theme, ["text.feedback.warning.base", "text.feedback.warning.default", "warning"], "#d29922"),
    error: color(theme, ["text.feedback.error.base", "text.feedback.error.default", "error"], "#f85149"),
  }
}

type Palette = ReturnType<typeof palette>

// ---- small pure helpers ---------------------------------------------------------------

/** Short human label for a typed UsageError (401/403/network/… states). */
function errorText(e: UsageError): string {
  const status = e.status != null ? ` ${e.status}` : ""
  switch (e.kind) {
    case "no-key":
      return "no API key"
    case "unauthorized":
      return `unauthorized${status} — check the Vibe keyring / stored Mistral credential`
    case "forbidden":
      return `forbidden${status} — missing permission`
    case "http":
      return `HTTP${status}`
    case "network":
      return "network error"
    case "parse":
      return "unparseable response"
  }
}

/** Defensive bar width: use the slot input's width when it exposes one, else 20 cells. */
function barWidth(input: unknown): number {
  try {
    const w = (input as { width?: unknown } | null | undefined)?.width
    if (typeof w === "number" && Number.isFinite(w)) {
      const cells = Math.floor(w) - 26 // reserve label + pct + amounts
      if (cells >= 8 && cells <= 40) return cells
    }
  } catch {
    /* input shape drift — fall through */
  }
  return BAR_WIDTH
}

// ---- the plugin -----------------------------------------------------------------------

export default Plugin.define({
  id: "opencode-mistral-usage",
  setup(context) {
    const [snapshot, setSnapshot] = createSignal<UsageSnapshot | null>(null)
    const [loading, setLoading] = createSignal(true)

    // Persisted collapse state (survives restarts; storage.store is durable JSON).
    // Wrapped so a storage API change degrades to an ephemeral signal instead of
    // failing plugin setup.
    let collapsed: () => boolean
    let toggleCollapsed: () => void
    try {
      const [store, update] = context.storage.store("sidebar.collapsed", { initial: { value: false } })
      collapsed = () => store.value === true
      toggleCollapsed = () => {
        void update((draft: { value: boolean }) => {
          draft.value = !(draft.value === true)
        }).catch(() => {})
      }
    } catch {
      const [c, setC] = createSignal(false)
      collapsed = () => c()
      toggleCollapsed = () => setC(!c())
    }

    // Persisted display mode: "sidebar" (default) | "statusline" | "both". Seeded from the
    // plugin option `display` (cli.json plugin options) so a static config can pick it;
    // the /mistral-usage-display dialog writes the same store. The only plugin option the
    // TUI reads — keys are deliberately never taken from options/env (see refresh()).
    const seedMode = parseDisplayMode(context.options?.display)
    let displayMode: () => DisplayMode
    let setDisplayMode: (mode: DisplayMode) => void
    try {
      const [store, update] = context.storage.store("display.mode", { initial: { value: seedMode } })
      displayMode = () => parseDisplayMode(store.value)
      setDisplayMode = (mode) => {
        void update((draft: { value: DisplayMode }) => {
          draft.value = mode
        }).catch(() => {})
      }
    } catch {
      const [m, setM] = createSignal<DisplayMode>(seedMode)
      displayMode = () => m()
      setDisplayMode = (mode) => setM(mode)
    }

    // Persisted "setup dialog already shown" flag — a dismissed dialog never nags again.
    let setupAsked: () => boolean
    let markSetupAsked: () => void
    try {
      const [store, update] = context.storage.store("setup.asked", { initial: { value: false } })
      setupAsked = () => store.value === true
      markSetupAsked = () => {
        void update((draft: { value: boolean }) => {
          draft.value = true
        }).catch(() => {})
      }
    } catch {
      const [a, setA] = createSignal(false)
      setupAsked = () => a()
      markSetupAsked = () => setA(true)
    }

    // Lazily-loaded execFile for the keyring lookup (node:child_process in the TUI host).
    let execFilePromise: Promise<ExecFile | undefined> | undefined
    function getExecFile(): Promise<ExecFile | undefined> {
      execFilePromise ??= (async () => {
        try {
          const cp = await import("node:child_process")
          const exec: ExecFile = (file, args) =>
            new Promise((resolve, reject) => {
              cp.execFile(file, args, (err, stdout) => {
                if (err) reject(err)
                else resolve({ stdout: String(stdout) })
              })
            })
          return exec
        } catch {
          return undefined
        }
      })()
      return execFilePromise
    }

    // One-time setup guidance when no key resolves. The plugin never captures or stores
    // a key itself — it points at the two sign-in paths and re-checks on the next refresh.
    let showingSetup = false
    async function showSetupDialog(): Promise<void> {
      if (showingSetup) return
      showingSetup = true
      try {
        markSetupAsked()
        try {
          await context.ui.dialog.alert({
            title: "Mistral usage",
            message:
              "No Mistral API key found. Sign in with Vibe (`vibe --setup` in a terminal — the key is read from your OS keyring), or run /connect → Mistral → API key here in OpenCode. Then run /mistral-usage to refresh.",
          })
        } catch {
          /* dialog API drift — the sidebar hint remains */
        }
        await refresh()
      } finally {
        showingSetup = false
      }
    }

    let refreshing = false
    async function refresh(): Promise<void> {
      if (refreshing) return
      refreshing = true
      setLoading(true)
      try {
        // Key resolution per refresh, two read-only sources: the stored mistral key
        // credential via the local OpenCode API (context.client.credential.list()),
        // then the OS keyring entry of a Vibe sign-in (service "ai.mistral.vibe").
        // Env vars / plugin options are deliberately not read; the plugin never writes
        // credentials anywhere. The key is in-memory only, never logged.
        let apiKey = await resolveStoredKey(context.client as unknown as CredentialClient)
        if (!apiKey) {
          apiKey = await readKeyringMistralKey(await getExecFile(), process.platform)
        }
        if (!apiKey && shouldShowSetup(setupAsked())) {
          void showSetupDialog()
        }
        setSnapshot(await fetchUsage({ apiKey }))
      } catch (err) {
        // fetchUsage never throws; this is the absolute last resort.
        setSnapshot({
          fetchedAt: new Date().toISOString(),
          error: { kind: "network", message: err instanceof Error ? err.message : String(err) },
        })
      } finally {
        refreshing = false
        setLoading(false)
      }
    }

    // The VIBE budget bar row. Colored by barLevel: ok < 80, warn < 95, error >= 95.
    function BarRow(props: { label: string; detail: BudgetDetailInfo | undefined; width: number; c: Palette }) {
      const bar = () => renderBar(props.detail?.usagePercentage, props.width)
      const color = () => {
        const level = barLevel(props.detail?.usagePercentage)
        return level === "error" ? props.c.error : level === "warn" ? props.c.warning : props.c.success
      }
      const pctText = () => {
        const pct = bar().pct
        if (pct === null) return "  —"
        return ` ${pct.toFixed(0)}%`
      }
      return (
        <text>
          {/* Fixed-width label column so the bars of all rows start at the same column. */}
          <span style={{ fg: props.c.muted }}>{`  ${props.label.padEnd(5)}`}</span>
          <span style={{ fg: color() }}>{bar().filled}</span>
          <span style={{ fg: props.c.muted }}>{bar().empty}</span>
          <span style={{ fg: props.c.base }}>{pctText()}</span>
        </text>
      )
    }

    function Section(props: { input: unknown }) {
      const c = () => palette(((context as { theme?: unknown }).theme ?? {}) as ThemeLike)
      const snap = () => snapshot()
      const width = () => barWidth(props.input)
      // One reset line below the bar, from the VIBE budget's reset date.
      const resetText = () => formatResetIn(snap()?.budget?.vibeBudget?.resetAt)
      return (
        // Statusline-only mode hides the sidebar section; the slot claim stays registered
        // so switching modes via the dialog takes effect without re-registering.
        <Show when={displayMode() !== "statusline"}>
        <box flexDirection="column" marginTop={1}>
          {/* Click target: onMouseDown on the <text> element itself — never on a <span>. */}
          <text onMouseDown={() => toggleCollapsed()}>
            <span style={{ fg: c().accent, bold: true }}>{collapsed() ? "▶" : "▼"}{" MISTRAL"}</span>
            <Show when={loading()}>
              <span style={{ fg: c().muted }}>{" ◐"}</span>
            </Show>
          </text>
          <Show when={!collapsed()}>
            <Show when={!snap()}>
              <text>
                <span style={{ fg: c().muted }}>{"  loading…"}</span>
              </text>
            </Show>
            <Show when={snap()?.error?.kind === "no-key"}>
              {/* Click target on the <text> — reopens the setup guidance dialog. */}
              <text onMouseDown={() => void showSetupDialog()}>
                <span style={{ fg: c().muted }}>{"  no key: run /mistral-usage-connect for setup help"}</span>
              </text>
            </Show>
            <Show when={snap() != null && snap()?.error?.kind !== "no-key"}>
              <Show when={snap()?.error != null}>
                <text>
                  <span style={{ fg: c().warning }}>{"  ⚠ "}{snap()?.error ? errorText(snap()!.error!) : ""}</span>
                </text>
              </Show>
              <Show when={snap()?.plan != null && snap()?.plan?.error != null}>
                <text>
                  <span style={{ fg: c().warning }}>{"  plan: "}{snap()?.plan?.error ? errorText(snap()!.plan!.error!) : ""}</span>
                </text>
              </Show>
              <Show when={snap()?.budget?.vibeBudget != null}>
                <BarRow label="VIBE" detail={snap()?.budget?.vibeBudget} width={width()} c={c()} />
              </Show>
              {/* One reset hint below the bar. */}
              <Show when={resetText() != null}>
                <text>
                  <span style={{ fg: c().muted }}>{`  ${resetText()}`}</span>
                </text>
              </Show>
              <Show when={snap()?.budget?.error != null}>
                <text>
                  <span style={{ fg: c().muted }}>{"  budget unavailable: "}{snap()?.budget?.error ? errorText(snap()!.budget!.error!) : ""}</span>
                </text>
              </Show>
            </Show>
          </Show>
        </box>
        </Show>
      )
    }

    // Statusline chip: a single numerical "VIBE 42%" text in the footer status row,
    // colored like the bar (ok < 80, warn < 95, error >= 95). Rendered only when the
    // display mode includes the statusline; the slot inputs expose no width, so the
    // chip is fixed-size text — no bar.
    function StatusChip() {
      const c = () => palette(((context as { theme?: unknown }).theme ?? {}) as ThemeLike)
      const pct = () => snapshot()?.budget?.vibeBudget?.usagePercentage
      const fg = () => {
        const level = barLevel(pct())
        return level === "error" ? c().error : level === "warn" ? c().warning : c().success
      }
      return (
        <Show when={displayMode() !== "sidebar"}>
          {/* palette() returns unknown (defensive theme dig) — the fallbacks are hex strings */}
          <text fg={fg() as string}>{formatStatusPct(pct())}</text>
        </Show>
      )
    }

    // Sidebar slot. The whole render is guarded: the sidebar must never crash the TUI.
    let unregisterSlot: (() => void) | undefined
    try {
      unregisterSlot = context.ui.slot({
        prepend: "sidebar.content",
        render: (input) => {
          try {
            return <Section input={input} />
          } catch {
            return <text>{"MISTRAL"}</text>
          }
        },
      })
    } catch {
      unregisterSlot = undefined // slot API drift — commands/polling still work
    }

    // Statusline slots: the session prompt footer and the home footer status row.
    // Additive (append) claims coexist with other plugins' contributions; guarded the
    // same way — a host without these slots just leaves the sidebar mode in charge.
    const renderStatusChip = () => {
      try {
        return <StatusChip />
      } catch {
        return <text>{"VIBE"}</text>
      }
    }
    let unregisterStatusPrompt: (() => void) | undefined
    let unregisterStatusHome: (() => void) | undefined
    try {
      unregisterStatusPrompt = context.ui.slot({ append: "prompt.footer.status", render: renderStatusChip })
    } catch {
      unregisterStatusPrompt = undefined
    }
    try {
      unregisterStatusHome = context.ui.slot({ append: "home.footer.status", render: renderStatusChip })
    } catch {
      unregisterStatusHome = undefined
    }

    // Keyboard/palette fallback commands (mouse click is the primary collapse affordance).
    try {
      context.keymap.layer(() => ({
        mode: "global",
        priority: 10,
        commands: [
          {
            id: "mistral-usage.refresh",
            title: "Mistral: refresh usage",
            group: "Mistral",
            palette: true,
            slash: { name: "mistral-usage", aliases: ["mistral"] },
            run: () => {
              void refresh()
            },
          },
          {
            id: "mistral-usage.toggle",
            title: "Mistral: collapse/expand section",
            group: "Mistral",
            palette: true,
            slash: { name: "mistral-toggle" },
            run: () => toggleCollapsed(),
          },
          {
            id: "mistral-usage.connect",
            title: "Mistral: setup / connect help",
            group: "Mistral",
            palette: true,
            slash: { name: "mistral-usage-connect" },
            run: () => {
              void showSetupDialog()
            },
          },
          {
            id: "mistral-usage.display",
            title: "Mistral: choose usage display",
            group: "Mistral",
            palette: true,
            slash: { name: "mistral-usage-display" },
            run: async () => {
              try {
                const picked = await context.ui.dialog.select<DisplayMode>({
                  title: "Mistral usage display",
                  current: displayMode(),
                  options: [
                    { title: "Sidebar only", value: "sidebar" as DisplayMode, description: "Usage bar in the sidebar (default)" },
                    { title: "Statusline only", value: "statusline" as DisplayMode, description: "VIBE 42% chip in the prompt/home footer" },
                    { title: "Both", value: "both" as DisplayMode, description: "Sidebar section and statusline chip" },
                  ],
                })
                if (picked !== undefined) setDisplayMode(picked) // Escape resolves undefined — keep the mode
              } catch {
                /* dialog API drift — the current mode stays */
              }
            },
          },
        ],
        bindings: ["mistral-usage.refresh", "mistral-usage.toggle", "mistral-usage.connect", "mistral-usage.display"],
      }))
    } catch {
      /* keymap API drift — the slot still renders */
    }

    // Refresh when the credential store changes (manual /connect, stored key, …).
    const offCredentialEvents: Array<() => void> = []
    try {
      offCredentialEvents.push(context.data.on("credential.updated", () => void refresh()))
      offCredentialEvents.push(context.data.on("credential.switched", () => void refresh()))
    } catch {
      /* event API drift — polling still covers it */
    }

    void refresh()
    const poll = setInterval(() => {
      void refresh()
    }, POLL_MS)

    return () => {
      try {
        unregisterSlot?.()
      } catch {
        /* already gone */
      }
      try {
        unregisterStatusPrompt?.()
      } catch {
        /* already gone */
      }
      try {
        unregisterStatusHome?.()
      } catch {
        /* already gone */
      }
      for (const off of offCredentialEvents) {
        try {
          off()
        } catch {
          /* already unsubscribed */
        }
      }
      clearInterval(poll)
    }
  },
})
