<p align="center">
  <img src="Resources/AppIcon.png" alt="TokSpeed logo" width="120" />
</p>

<h1 align="center">TokSpeed</h1>

<p align="center">
  <strong>Your AI's pace, at a glance.</strong><br>
  Native, lightweight macOS menu bar monitor for AI token generation speed and token usage across 15 local coding agents and local inference tools.
</p>

<p align="center">
  Reads local logs only — no API key, no uploads, no network requests, zero third-party dependencies.
</p>

<br>

---

<br>

## Installation & Releases

Requires macOS 13 (Ventura) or later. Release packages ship as a **Universal Binary** (`arm64` Apple Silicon + `x86_64` Intel).

### Homebrew Cask

Install TokSpeed (both `/Applications/TokSpeed.app` and the `tokspeed` CLI symlink) directly from this repository's built-in tap:

```sh
brew tap thinkofuture/tokspeed https://github.com/thinkofuture/TokSpeed
brew install --cask tokspeed
```

Upgrade to a newer release later:

```sh
brew upgrade --cask tokspeed
```

### GitHub Releases (`.dmg` / `.zip` & SHA256 Verification)

Download `TokSpeed-<version>-universal.dmg` (or `.zip`) and `SHA256SUMS.txt` from [GitHub Releases](https://github.com/thinkofuture/TokSpeed/releases), then verify integrity before opening:

```sh
shasum -a 256 -c SHA256SUMS.txt
```

Open the `.dmg` and drag **TokSpeed.app** to **Applications**.

### First Launch on Ad-hoc (Unnotarized) Builds

If a release is ad-hoc signed rather than notarized with an Apple Developer ID, macOS Gatekeeper may block first launch. Clear the quarantine attribute once after installing:

```sh
xattr -dr com.apple.quarantine /Applications/TokSpeed.app
```

### Build, Test & Package from Source

Requires macOS 13+ and Swift 5.9 or later (Xcode Command Line Tools only — no Homebrew or external runtime dependencies):

```sh
bash scripts/build.sh
open build/TokSpeed.app
```

Build a Universal Binary (`arm64` + `x86_64`) or run the full test suite:

```sh
UNIVERSAL=1 bash scripts/build.sh
bash scripts/test.sh
```

For Swift tests only, run `swift test`. To render light and dark AppKit previews as part of the full test, pass `--preview-directory PATH` to `scripts/test.sh`.

Build distributable `.dmg`, `.zip`, and `SHA256SUMS.txt` artifacts locally using only standard macOS system tools (`swift`, `lipo`, `sips`, `iconutil`, `plutil`, `codesign`, `ditto`, `hdiutil`, `shasum`, and optional `xcrun notarytool`/`stapler`):

```sh
bash scripts/package-release.sh --version 0.1.0 --output-dir dist
```

- Pass `--universal 0` for a single-architecture local test package or `--update-cask` (with `--universal 1`) to write the version and `.dmg` SHA256 into [`Casks/tokspeed.rb`](Casks/tokspeed.rb).
- Optional signing & notarization: set `SIGN_IDENTITY` (plus `APPLE_NOTARY_KEYCHAIN_PROFILE` or `APPLE_NOTARY_APPLE_ID` + `APPLE_NOTARY_TEAM_ID` + `APPLE_NOTARY_PASSWORD`). When unset, `scripts/package-release.sh` gracefully skips notarization and outputs ad-hoc signed artifacts.
- Tagged pushes (`v*`) run `.github/workflows/release.yml` on `macos-15` to test, package, verify checksums, and publish a GitHub Release automatically.

## Supported Platforms (15 Tools)

TokSpeed separates measurement bases strictly and never invents speed numbers when a tool's local logs do not contain verifiable per-call timing.

### Live Speed + Token Usage + Historical Speed Backfill (9 Platforms)

| Platform | Data Source (Read-Only Local) | Speed Measurement Basis | Notes |
| --- | --- | --- | --- |
| **Claude Code** | Local Claude session JSONL logs | End-to-end | Uncapped incremental scanning; usage + speed backfill |
| **Codex** | Local rollout JSONL logs | End-to-end (with TTFT when available) | Deduplicates replayed parent history in fork/sub-agent rollouts while keeping new sub-agent calls; `.jsonl.zst` read once plain `.jsonl` exists |
| **OpenCode** | Local OpenCode SQLite (V1 / V2) | Streaming (V2) / End-to-end fallback | Includes cache read/write tokens |
| **Antigravity** | Desktop, `agy` CLI & T3 Code ACP SQLite + WAL | Streaming / End-to-end fallback + TTFT | Fingerprints `.db` / `.db-wal` to skip unchanged sessions |
| **Hermes** | `logs/agent.log` or opt-in `tokspeed-metrics` plugin | End-to-end (log) / Streaming estimate + first-chunk time (plugin) | Works zero-setup via log; plugin installed only on explicit user action |
| **Cursor** | Opt-in `~/.cursor/hooks.json` + `tokspeed-cursor-hook` | Whole turn (prompt submit to loop stop) | Explicit opt-in only; never silently edits `~/.cursor/hooks.json` |
| **LM Studio** | `~/.lmstudio/conversations/*.json` | Streaming (with TTFT; E2E fallback) | Reads local recorded inference metrics (`tokensPerSecond` / TTFT); excluded from cloud API cost defaults |
| **Pi** | `~/.pi/agent/sessions/*/*.jsonl` | End-to-end | Zero-setup read-only session logs; usage + speed backfill |
| **Qwen Code** | `~/.qwen/` session logs | Streaming / End-to-end | Zero-setup read-only session logs; usage + speed backfill |

### Token Usage Only — Usage-Only (6 Platforms)

These tools record reliable local token counts without verifiable per-call timing, so TokSpeed imports their token usage without fabricating speed samples:

| Platform | Data Source (Read-Only Local) | Scope |
| --- | --- | --- |
| **Gemini CLI** | `~/.gemini/tmp/*/chats/` session `.jsonl` & legacy `session-*.json` | Input, output, cached, and thoughts/reasoning tokens |
| **Cline** | 9 VS Code-family editors' `globalStorage` task logs (`ui_messages.json`, `task_metadata.json`, `history_item.json`) | Per-call token usage, mid-task model switches, and workspace attribution with idempotent deduplication |
| **Roo Code** | 9 VS Code-family editors' `globalStorage` task logs (`ui_messages.json`, `task_metadata.json`, `history_item.json`) | Per-call token usage, cache read/write, and workspace attribution with idempotent deduplication |
| **Kilo Code** | 9 VS Code-family editors' `globalStorage` task logs (`ui_messages.json`, `task_metadata.json`, `history_item.json`) | Per-call token usage, cache read/write, and workspace attribution with idempotent deduplication |
| **GitHub Copilot CLI** | `~/.copilot/session-state/*/events.jsonl` & `workspace.yaml` | Per-call `assistant.usage` or fallback `session.shutdown` token usage; cache tokens treated as included in input by default |
| **Goose** | `~/.local/share/goose/sessions/sessions.db` (or `~/Library/Application Support/Block/goose/data/sessions/sessions.db`) + legacy `*.jsonl` | Session-level accumulated token usage (WAL-aware read-only SQLite, deduplicated against legacy JSONL) |

> **Accounting notes:** *Cline / Roo Code / Kilo Code* scan 9 macOS VS Code-family editors (`Code`, `Code - Insiders`, `Cursor`, `Windsurf`, `VSCodium`, `Positron`, `Trae`, `Trae CN`, `Antigravity`) and only read `api_conversation_history.json` as a fallback to extract the `<environment_details>` working directory (never storing prompts or replies). *GitHub Copilot CLI* logs can mix OpenAI-style (cache included in `inputTokens`) and Anthropic-style (cache separate from `inputTokens`) provider payloads; TokSpeed conservatively accounts Copilot cache tokens as included in input (falling back to additive denominator only when `cached > input`) so total tokens are never double-counted, which may slightly understate non-cached input on separate-cache Anthropic payloads.

> **Why Windsurf is not included:** Windsurf Cascade stores conversation history in encrypted `.pb` protobuf files and does not emit plaintext local per-call token or timing logs. Because TokSpeed strictly follows read-only local inspection and never decrypts or reverse-engineers private application stores, Windsurf is intentionally omitted unless plaintext local telemetry becomes available.

## Menu Bar, Adaptive Panel & Controls

- **Adaptive Multi-Row Card Grid**: When more than 5–6 tools are visible, `SpeedPanelView` automatically wraps tool cards into an aligned multi-row grid so speeds and labels never truncate. Cross-row drag-and-drop reordering and VoiceOver custom move actions remain fully supported.
- **Combined Trend Chart**: Considers up to 60 completed calls per visible tool on a shared speed scale with high-contrast light/dark palettes and minimal Y-axis bounds. Bright lines share a completion-time timeline covering up to six hours before the latest active completion; faint lines show up to six hours before each idle tool's own last completion. Isolated spikes at least four times faster than both nearby neighbors are omitted from the curve without altering underlying measurements. Hover near any point or over a tool card to inspect speeds, timestamps, models, and highlighted curves.
- **Detailed List & One-Click View Toggle**: Switch directly from the panel footer between the trend chart and the per-agent detailed list. When an agent has two or more concurrent active or recent sessions, indented sub-rows appear beneath it showing each session's title and speed.
- **Footer Today's Tokens & Shortcuts**: The panel footer displays a compact clickable **Today's total tokens** summary (jumping straight to **History → Token Usage → Today**), a quick chart/list toggle, and standard macOS shortcuts: **`⌘Y`** for **History**, **`⌘,`** for **Settings**, and **`⌘Q`** for **Quit**.
- **Menu Bar Idle & Concurrency Options**: By default the menu bar shows only the TokSpeed logo icon while idle for zero visual noise. Optional settings let you display today's token total while idle or inspect all concurrently active tools in the tooltip.
- **Pin, Reorder & Inspect**: Click a card to pin or unpin the menu bar source. Drag cards (or use VoiceOver custom actions) to reorder them. Hover for the measurement basis, median speed and, when recorded, token counts and first-token or first-chunk latency.
- **Dedicated Diagnostics Window**: A scrollable Diagnostics window (in addition to `tokspeed --diagnostics`) shows per-collector status and last scan time, `history.sqlite` path and size, stored speed/usage counts, plus **Show Database in Finder**, **Copy Diagnostics**, and **Rescan Now**.
- **Optional Long-Turn Local Notifications (Off by Default)**: Disabled by default; TokSpeed never requests notification permissions at startup. When explicitly enabled in **Settings**, TokSpeed requests `UNUserNotificationCenter` authorization and sends a local notification (tool name, duration, and speed) when a long turn genuinely completes above your chosen threshold (`30s` / `60s` / `120s` / `300s`), automatically filtering sleep/wake gaps and aborted runs.
- **Explicit Integrations**: Configure **Launch at login**, show/hide installed tools, reset tool order, and explicitly install/remove the **Cursor hook** and **Hermes plugin** from **Settings → Integrations** without silent config edits.

## History Analytics Dashboard (Native AppKit)

Open **History** (`⌘Y`) for a pure AppKit local analytics window backed asynchronously by `~/Library/Application Support/TokSpeed/history.sqlite` (SQL-side aggregations keep the main thread responsive even with tens of thousands of records):

- **Segmented Navigation & Filters**: Switch between **Token Usage** and **Token Speed**, pick time presets (**Today**, **7 Days**, **30 Days**, **All**), and filter by tool, model, project, or measurement basis.
- **KPI Summary Cards**: Monospace compact `K / M / B` figures (hover for exact values) covering total tokens, input/output, **Cache Hit Rate**, **Reasoning Share**, **API-Equivalent Cost**, median speed, P90 speed, and median TTFT.
- **Interactive CoreGraphics Charts**:
  - **Token Usage**: Stacked bar chart by tool or model (with Y-axis ticks, X-axis date labels, zero-filled missing days, and hover callouts) plus a **Daily Activity Heatmap**.
  - **Token Speed**: Strict per-basis trend chart (**Streaming**, **End to end**, **Whole turn** are never blended) populated both live and via **historical speed backfill** on first scan.
- **Multi-View Tables (Reverse Chronological, Uncapped)**:
  - **Call Details**: Reverse chronological, sortable column headers, full pagination without a 200-row cutoff.
  - **Model × Tool Comparison**: Side-by-side same-basis comparison of sample count, median speed, P90, and median TTFT across platforms.
  - **By Project / Repository**, **By Tool**, and **By Day** summaries. Project paths are extracted from local session metadata (e.g. Claude `projects/`, Codex `session_meta.cwd`, OpenCode `session.directory`), with unrecognized calls grouped honestly as **Unclassified**.
  - Missing fields in source logs always stay *missing* rather than turning into `0`.

## Offline API-Equivalent Cost Estimation (`pricing.json`)

TokSpeed includes a built-in **offline** public API reference rate table covering major cloud models (separating `input`, `cacheRead`, `cacheWrite`, `output`, and `reasoning` without double-counting cache or reasoning tokens). It never fetches prices from the internet.

To set your preferred display currency (`USD` or `CNY`), customize the local exchange rate, or add/override per-million-token USD rates, create `~/Library/Application Support/TokSpeed/pricing.json`:

```json
{
  "currency": "CNY",
  "rates": {
    "CNY": 7.2
  },
  "models": {
    "claude-sonnet-4-5": {
      "input": 3.0,
      "cacheRead": 0.3,
      "cacheWrite": 3.75,
      "output": 15.0
    },
    "my-internal-model": {
      "inputPerMillion": 1.2,
      "outputPerMillion": 4.8,
      "reasoningPerMillion": 4.8
    }
  }
}
```

- Both short keys (`input`, `cacheRead`, `cacheWrite`, `output`, `reasoning`) and full keys (`inputPerMillion`, `cacheReadPerMillion`, `cacheWritePerMillion`, `outputPerMillion`, `reasoningPerMillion`) are supported; all model rates are in **USD per 1,000,000 tokens**.
- **Honest accounting**: Costs are clearly labeled as **API-equivalent estimates**. Unknown models, local inference weights (such as LM Studio and quantized local builds), and `:free` routes are marked **Unpriced** — never silently counted as `$0` — and summaries report the unpriced share explicitly.

## Data Export & CLI Automation

### History Window Export

From the **History** window's **Export** menu, export the currently filtered dataset as:

- **CSV** (with RFC 4180 quoting and spreadsheet formula-injection protection)
- **JSON** (matching the CLI `--json` schema)
- **Markdown Summary** (copied straight to the clipboard for daily/weekly standups)

Toggle **Redact project paths** to export repository names only instead of full local filesystem paths.

### CLI Reference

If installed via Homebrew Cask, `tokspeed` is available on your `PATH`; when built from source, invoke `build/TokSpeed.app/Contents/MacOS/TokSpeed`.

```sh
# Analytics commands (read-only against history.sqlite)
tokspeed --usage   [--range today|7d|30d|all] [--source <tool[,tool]|all>] [--model <name>] [--project <path|unclassified>] [--json] [--redact-paths] [--db <path>] [--pricing <path>]
tokspeed --speed   [--range today|7d|30d|all] [--source <tool[,tool]|all>] [--model <name>] [--json] [--db <path>]
tokspeed --summary [--range today|7d|30d|all] [--source <tool[,tool]|all>] [--model <name>] [--project <path|unclassified>] [--json] [--redact-paths] [--db <path>] [--pricing <path>]

# Live snapshots, diagnostics & explicit integrations
tokspeed --once [--source <tool>] [--file <path> | --db <path> | --log <path>]
tokspeed --diagnostics
tokspeed --install-cursor-hook | --uninstall-cursor-hook
tokspeed --install-hermes-plugin [--force] | --uninstall-hermes-plugin
tokspeed --help
```

### Practical Scripting Examples

**Raycast Script Command** (today's summary with redacted project paths):

```sh
#!/bin/bash
# @raycast.schemaVersion 1
# @raycast.title TokSpeed Today
# @raycast.mode fullOutput
tokspeed --summary --range today --redact-paths
```

**SketchyBar item** (today's total tokens & estimated cost via `jq`):

```sh
DATA="$(tokspeed --usage --range today --json)"
LABEL="$(printf '%s' "$DATA" | jq -r '
  (.summary.totalTokens // 0) as $t |
  (.summary.costEstimate.estimatedCost) as $c |
  (.summary.costEstimate.currency // "USD") as $cur |
  (if $t >= 1000000 then "\(($t / 1000000 * 10 | round) / 10)M"
   elif $t >= 1000 then "\(($t / 1000 | round))K"
   else "\($t)" end) +
  (if $c != null then " · \($cur) \(($c * 100 | round) / 100)" else "" end)
')"
sketchybar --set tokspeed label="$LABEL"
```

**tmux `status-right`** (today's token total + streaming median tok/s):

```tmux
set -g status-right '#(tokspeed --summary --range today --json | jq -r "\"⚡\" + ((.summary.usage.totalTokens // 0) | tostring) + \" tok\" + (if .summary.speed.byBasisGroup.streaming.medianTps then \" · \" + ((.summary.speed.byBasisGroup.streaming.medianTps | round) | tostring) + \" t/s\" else \"\" end)")'
```

## Platform Speed Methodology Notes

### OpenCode speed

For each completed OpenCode V2 model call, TokSpeed divides output tokens by the time from first token to stream end, excluding both the initial wait and post-stream cleanup. The stream must be within the call's start and completion times, last at least 0.12 s, and yield at most 3,000 tok/s. If stream timing is missing or invalid, or the database uses the V1 schema, TokSpeed uses the call's start-to-completion time instead.

The history and `build/TokSpeed.app/Contents/MacOS/TokSpeed --once --source opencode` use the same per-call calculation. During a turn, speed is total output tokens divided by the sum of those measured durations for completed calls only. It does not count time between calls (such as tool execution) or estimate speed from a partial stream.

### Antigravity speed

TokSpeed reads local Antigravity desktop, `agy` CLI, and T3 Code Antigravity ACP conversation databases. The panel displays the most recently active conversation's speed and updates when Antigravity records usable model-call telemetry for that turn. Until then the menu bar shows elapsed seconds (with `s` even in **Number only** mode). History from another conversation is never used as the active speed. There is no per-token feed: the number only changes when the database provides new measurements.

Like the `antigravity-codex-theme` input indicator, TokSpeed uses output tokens divided by streaming time when the stream lasts at least 0.12 s and the result is greater than 0 and at most 3,000 tok/s. Otherwise it divides by time to first token (TTFT) plus streaming time. The trend only includes completed measurements. `build/TokSpeed.app/Contents/MacOS/TokSpeed --once --source antigravity` reports the measurement basis (including **E2E fallback**), end-to-end rate, total elapsed time and TTFT. The one-second refresh checks database and WAL changes without decoding unchanged files.

### Hermes speed

TokSpeed works without setup using completed calls from Hermes's `logs/agent.log`. Optional: install or update the bundled Hermes user plugin from **Settings → Integrations** or CLI for better timing and in-flight elapsed time on **new** calls:

```sh
TPS=build/TokSpeed.app/Contents/MacOS/TokSpeed
"$TPS" --install-hermes-plugin
hermes plugins enable tokspeed-metrics
# Upgrade an older TokSpeed plugin later:
"$TPS" --install-hermes-plugin --force
# After completing a Hermes reply:
"$TPS" --once --source hermes
```

The installer only copies the plugin files; it does not edit Hermes's configuration or reload a service. Hermes's own `plugins enable` command opts the plugin in and may reload a compatible running gateway. If it doesn't, start a new Hermes process, or reload/restart your gateway when convenient. Disable with `hermes plugins disable tokspeed-metrics` (and optionally remove files via Settings or `--uninstall-hermes-plugin`). Use the same `HERMES_HOME` for installation, Hermes, and TokSpeed (default `~/.hermes`).

For a completed call with reported usage and valid epoch-second timing, TokSpeed divides output tokens by the time from the first chunk to API completion. It accepts spans of at least 0.12 s and rates up to 3,000 tok/s. This is an estimate, not live decoding speed: the first chunk needn't contain visible text, reported output can include reasoning, and API completion can include trailing processing. Non-streaming and unsupported providers or Hermes builds fall back to full API time (hook, or rounded legacy log latency). Missing usage cannot yield a sample. The CLI labels the basis and shows time to first chunk when the estimate is used.

The plugin stores only timing, token counts, model/provider labels, and hashed session/request IDs in bounded local journals under `$HERMES_HOME/plugin-data/tokspeed-metrics/`. Requests with no completion or error expire from the active display after five minutes; TokSpeed does not estimate live token speed for Hermes. The plugin records no prompts, replies, tool arguments, URLs, or credentials and makes no network requests. Hook rows are deduplicated by session/request ID. Legacy log lines are replaced only on an unambiguous nearby match.

### Cursor speed

Cursor remains a whole-turn measurement: recorded output tokens divided by the time from prompt submit to loop stop, including thinking, tools and waiting. Its hook and database don't provide a verified first-chunk timestamp. The menu bar shows elapsed time during a turn.

TokSpeed never modifies `~/.cursor/hooks.json` without explicit user action: enable or remove the hook in **Settings → Integrations** or via `--install-cursor-hook` / `--uninstall-cursor-hook`. The hook invokes the lightweight `tokspeed-cursor-hook` helper binary (no AppKit UI dependencies) and rotates `events.jsonl` at 4 MB to `events.jsonl.1` so recent history is preserved.

### Collector provenance & Codex `.jsonl.zst`

Local parsing rules follow the Vibe Usage project; TokSpeed implements them in Swift and does not bundle its collectors, Node runtime, configuration or sync state. See [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md) for the MIT notice. Codex `fork`/sub-agent rollouts skip replayed parent usage while preserving new sub-agent calls with stable deduplication keys; Codex `.jsonl.zst` rollouts are read only after Codex restores their plain `.jsonl` sibling, because Apple's Compression framework has no Zstandard decoder and TokSpeed does not depend on a Homebrew binary.

## License

[MIT License](LICENSE). Third-party notices are in [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md).
