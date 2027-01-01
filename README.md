# Runway

<p align="center">
  <img src="docs/assets/app-icon.png" width="144" alt="Runway app icon" />
</p>

[View the software showcase](https://italian-seasoning.github.io/CodexUsageMonitor/)

**Runway — Codex usage at a glance**

A native macOS app and WidgetKit extension for local Codex usage, model-aware
API-equivalent cost estimates, Headroom savings, and configurable desktop widgets.

Previously named **Codex Usage Monitor**. The local project, Xcode targets, installed
app, and data folders are named **Runway**. The old project and app paths remain
compatibility aliases for older documents. Historical bundle identifiers, settings
keys, widget kinds, and published download URLs remain compatible with existing
installs. The Homebrew cask is `runway`.

**Created by [Italian-seasoning](https://github.com/Italian-seasoning).**
Original project: [Italian-seasoning/CodexUsageMonitor](https://github.com/Italian-seasoning/CodexUsageMonitor).

## Quick install

```sh
brew install --cask italian-seasoning/tap/runway
```

Current preview: **4.2.3**. [Download the DMG](https://github.com/Italian-seasoning/CodexUsageMonitor/releases/download/v4.2.3/Runway-macOS.dmg).

Requires macOS 14 or newer on Apple silicon or Intel.

These previews use an anonymous ad-hoc signature and are not Apple-notarized. Homebrew verifies the archive checksum and leaves Gatekeeper enabled. If macOS blocks the first launch, review the app in **System Settings → Privacy & Security**. Sparkle verifies subsequent in-app updates with its signed feed.

## See the app

![Runway appearance and monitoring settings in Runway Glass](docs/screenshots/runway-settings.png)

![Runway appearance and monitoring settings in the Graphite theme](docs/screenshots/runway-dark-settings.png)

Screenshots show local preview builds and may include retired controls. Empty queues and standby states are shown where applicable.


## Forks and attribution

If you fork, redesign, redistribute, or build on this project, please keep the
original creator credit visible in your README and app credits, with a link to
this repository. Identify your changes and your own maintainers separately;
please do not present a derivative as the original project or imply endorsement.

Copy this into your README and adapt the final sentence:

> Based on **Runway**, created by
> [Italian-seasoning](https://github.com/Italian-seasoning).
> Original source: [Italian-seasoning/CodexUsageMonitor](https://github.com/Italian-seasoning/CodexUsageMonitor).
> This fork is independently maintained; its changes are described below.

See [CREDITS.md](CREDITS.md) for attribution guidance. These credit requests do
not replace a software license or third-party license notices.

## v4 source preview

- Overview compares today with the last 7 or 30 calendar days across Codex, Claude Code and OpenCode. It counts each agent’s local history once. Codex account totals stay in Trends.
- **Overview** has a shared source menu when T3 Code is connected. Choose **All activity** or **T3 Code** for usage and token forecasts. Allowance readings always cover all activity.
- **Overview → Forecast** estimates tokens per agent using the median of the previous three or four complete seven-day periods, excluding today. Each allowance applies across all clients of that account. A projected run-out time assumes the recent pace continues until reset.
- An allowance forecast needs at least three readings spanning ten minutes within the same reset window. Runway uses up to 30 minutes of recent activity and starts over after a gap longer than ten minutes. A reading expires after five minutes. Flat readings can still show how many percentage points per day or hour would last until reset.
- Move the pointer outward through the left edge or swipe left there to pull out the floating sidebar. Pause over an icon to switch pages, or click it to switch immediately. Use ⌥⌘N to toggle the sidebar, ⌘0 for Overview and ⌘1 through ⌘6 for the other pages.
- Inspect a day to see the exact total and the breakdown by agent. Click a graph and use the arrow keys to move between readings.
- Choose Clear or Frosted window glass in Settings. Cursor glow follows the left edge and floating sidebar and can be turned off separately. Liquid Glass is available on macOS 26 and later, with native material on older systems. Runway follows Reduce Motion and Reduce Transparency.
- Remaining allowance and estimated percentage-point consumption per 15 minutes
- Account-window accuracy fixes, archived-session history, and improved widget synchronization

The source on `main` is the v4 preview. WidgetKit controls when desktop widgets redraw;
rate estimates appear only when enough recent observations are available.

> [!WARNING]
> **Preview software.** The package uses an anonymous ad-hoc signature and is not
> notarized by Apple. If macOS blocks the first launch, review the app in
> **System Settings → Privacy & Security**. Use it as a test build.

[Download the Mac preview](https://github.com/Italian-seasoning/CodexUsageMonitor/releases/latest/download/Runway-macOS.dmg)
· [View the website](https://italian-seasoning.github.io/CodexUsageMonitor/)
· [Report an issue](https://github.com/Italian-seasoning/CodexUsageMonitor/issues)

## What it tracks

**Windows and Linux:** [Simple Windows desktop and Linux ASCII clients](portable/README.md)
are available in the release downloads. The native macOS app retains the full widget and glass experience.

- Local session and model breakdowns; account daily and lifetime token totals for Trends and token widgets when the Codex CLI is available
- Input, cached input, output, and reasoning tokens
- Requests, sessions, streaks, context use, and visible chart peaks
- Recorded models and API-equivalent cost estimates by model
- Top model today, seven days, this month, and lifetime
- Headroom tokens saved, savings rate, and estimated cost avoided
- Live account five-hour and weekly Codex limits, reset times, pace, and local seven-day history
- A native menu bar meter with percentage, meter, and reset-time modes
- Event-driven local usage updates while Runway is open, including CLI activity; cached widgets remain readable after you quit
- Independent settings for small, medium, and large widgets

Local writes coalesce for 15 seconds for Codex and T3, or 30 seconds for
Claude Code and OpenCode. Unchanged agent sources reuse their saved snapshots;
SQLite shared-memory activity does not trigger a read. Account checks run on
launch, foreground and wake with a 15-minute budget, or immediately on manual
refresh. There is no periodic account polling. Closing the workspace leaves the menu bar active. Quitting Runway
stops collection. Use the menu bar refresh button for an immediate check. Widgets retain their last observation
until Runway publishes a changed snapshot. Optional desktop and iPhone reset alerts
depend on a refresh confirming the reset; automatic alerts require Runway to be
open alongside ChatGPT, Codex or T3 Code.

App updates are checked manually with **Runway → Check for Updates…**; there are
no scheduled update checks.

### OpenAI API tokens

Runway automatically detects supported local Codex CLI, Claude Code, OpenCode and
enabled T3 usage without requiring Codex desktop to be open. Local updates use
filesystem events, not recurring helper launches or history scans. Tracking and
folder access permissions still apply.

For a separate API app or script that keeps no supported local history, connect
OpenAI's organization reporting below. No exports, SDK changes, proxy or base URL
changes are required. OpenAI does not provide a system-wide usage feed for an
ordinary project API key, and Runway cannot infer arbitrary encrypted requests.

Open **Overview → OpenAI API**, or connect in **Settings → OpenAI API**, using an
organization [Admin API key](https://developers.openai.com/api/docs/guides/admin-apis).
Runway stores the key in macOS Keychain and reads organization usage directly
from OpenAI, across all projects, API keys, models and apps. A project API key
cannot access this report. No credentials are discovered or imported from other apps.

The first connection reads all daily history returned by OpenAI from January 2020
onward. Later refreshes replace the latest eight UTC days and keep older history;
**Recheck all history** also picks up older corrections. The view shows all reported
history, the last 30 UTC days, and today. Completions, embeddings and moderations
are included. Cached input and modality subtotals are already part of input/output
tokens and are never added a second time. Services reporting images, characters,
seconds or storage have no token count in this report.

These are OpenAI's reported aggregates, subject to its coverage and reporting delay.
They stay separate from local coding usage to avoid overlap. An incomplete page or
failed endpoint keeps the last complete report. Automatic API reads run every 15 minutes while connected and Runway is open, plus
launch, activation and opening the API view when due. Manual refresh is available.
These are read-only HTTP queries, with no model calls or Codex helper launches.

## Privacy

Runway reads local Codex logs and the local Headroom database. Optional Claude Code
and OpenCode tracking uses local agent history. Claude allowance forecasts need
readings from the optional status line in `~/.claude/runway-usage/`. Runway
leaves your agent configuration alone.

**Read T3 Code usage** in Settings controls a read-only connection to
`~/.t3/userdata/statev2.sqlite`. Runway matches T3 sessions to enabled agents
using provider IDs. When a native session is missing, it can use complete
main-agent token counts from T3 for the last 30 days. These count
toward combined usage only where the agent’s totals can be reconciled with its
session records. T3 attribution stays in memory. Runway skips T3’s overlapping
usage cache and never reads conversation text from its database.

When the Codex CLI or ChatGPT desktop app is installed, Runway also asks Codex's
app-server for account daily usage, lifetime totals, and current limits. The app-server may
contact OpenAI using your existing sign-in. Local session history is never uploaded.
Runway never proxies or changes API requests from other apps. GitHub is
used only for optional Sparkle updates. See the full [privacy policy](docs/privacy.html).

If you connect OpenAI API usage, Runway sends the saved Admin key only to
`https://api.openai.com/v1/organization/usage/` and stores daily aggregate counts in
Application Support. It sends no local logs or conversation content. Disconnecting
removes Runway's saved key and API usage cache.

## Requirements

- macOS 14 or later
- Apple silicon or Intel Mac
- Codex local session logs in `~/.codex/sessions`
- ChatGPT desktop app or Codex CLI signed in to the same account for profile lifetime totals and live limits; otherwise local estimates are shown
- Headroom is optional: it is a local proxy that compresses context before requests reach a model; Runway reads its local savings records

## Build

Open `Runway.xcodeproj` in Xcode and run the
`Runway` scheme. Sparkle resolves through Swift Package Manager.

Release packaging and GitHub publishing are documented in
[`DISTRIBUTION.md`](DISTRIBUTION.md).

## Version

Latest published Mac preview: **4.2.3**. Windows and Linux clients: **4.0.1**.

4.2.3 adds two-finger horizontal swipes between agents in Overview, Activity, Trends,
Sessions and Models. Start away from the left edge, which opens navigation.
The menu bar has a new Runway icon, an icon-only mode and per-agent usage and limits.

4.2.2 lets widgets fetch updates directly and retry missed reloads. Select Christmas
in Settings → Appearance → App theme, or choose it separately for each size in Widgets.
Choose **Use theme background** to reveal the palette when a custom image is active.

4.2.1 adds an optional Christmas theme for the workspace and widgets, clearer charts,
a shared source filter for Usage and Forecast, and a fix for leaving custom dates in Trends.
Switch between lines and stacked bars for the last 7 or 30 days in Overview.

4.2.0 adds a redesigned workspace, allowance forecasts, T3 Code attribution,
updated desktop widgets and menu bar refresh feedback. API estimates now include
GPT-6.3 Astra and GPT-5.3 Codex.

Runway is independent software and is not affiliated with OpenAI.

## License and attribution

[MIT](LICENSE) — Copyright © 2026 [Italian-seasoning](https://github.com/Italian-seasoning). Forks and redistribution are allowed; retain the copyright and license notice. Please identify independently maintained forks and link back to this project. Third-party components retain their own licenses.
