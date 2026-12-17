# Fondation Health

The Health section brings the Claude apps' "Health" item to Fondation (research:
[analysis.md](analysis.md)). Apple Health data from the user's iPhone, summarized per day,
stored on the user's own Mac, shown with real charts, and readable by agents only for the
categories the user allows.

## Placement

- **Mac**: a "Health" row in the sidebar's primary nav, right under Search, styled like the
  Search row (16 pt icon, 14 pt label, 30 pt row, 8 pt rounded selection). It opens the Health
  page in the main pane, like Pull requests and Issues; clicking it again or pressing Escape
  returns to the thread. Also in the command palette ("Open Health") and the `health` app
  command. Why there: the reference puts Health in the primary nav of the sidebar. Fondation's
  sidebar has one primary row (Search), so Health sits directly under it, visible without
  scrolling and away from the thread list.
- **iPhone and iPad**: a heart button in the chats list header, next to Search. It opens Health
  full screen. Why: the iPhone dock has no free slot and Settings is reached from the account
  bubble; the header is where the other top-level destinations (search, environments) live,
  and the iPad sidebar uses the same header.

## Data flow

1. **iPhone** (`HealthCollector.swift`, iOS only): HealthKit, read only, one permission sheet
   for: steps, active energy, exercise minutes, resting heart rate, HRV, walking heart rate,
   heart rate, sleep, weight, body fat, lean body mass, waist, mindful minutes, workouts. The
   phone computes one summary per day and category (sum, or average with low and high; sleep
   per night with stages; workouts with minutes per activity). The first sync sends 13 months,
   later syncs the last 14 days.
2. **Transport**: `POST /api/health-data/sync` over the existing Fondation Connect tunnel to the
   user's Mac daemon. Nothing goes to Azure or any third party. Raw samples never leave the
   phone.
3. **Mac daemon** (`crates/fondation-remote/src/health/`): stores `health.json` in its data
   dir (400 days max per category), serves `/api/health-data*` (apart from `/api/health`, the liveness probe), and exposes the `fondation-health`
   MCP server to agent sessions.

## Health page (shared SwiftUI, `FondationKit/Health/`)

Structure of the reference, with better charts:

- Title "Health", "Sample data" badge in demo mode, "..." menu (Sync now, Agent access,
  Delete health data, Turn off Health).
- Pill tabs **Home, Chats, Records, Accounts**.
  - **Home**: prompt card carousel (Health summary, Fitness plan, Sleep check-in, Heart trends,
    Metabolic health, Doctor visit). Each card starts a chat titled "Health · ..." whose first
    message carries the summary of the allowed categories. Then section cards: Activity,
    Heart, Sleep, Body Measurements, Mindfulness, Workouts. Each row: headline value and unit,
    7-day average or latest reading, change against the previous week with an arrow, and a
    30-day area chart with smooth interpolation, goal line and the latest point marked.
  - **Chats**: the chats started from Health.
  - **Records**: what is stored, per category: days, first and last day.
  - **Accounts**: Apple Health source and last sync, per-category "agents may read" toggles,
    the agent read log (what and when, never values), Delete health data.
- **Metric detail** (tap a row): range selector 1W, 1M, 6M, 1Y (6M weekly, 1Y monthly
  buckets), headline average or total, change against the previous period, min, max,
  average, days with data, a large chart with axes, gridlines, goal line, low to high band
  for measurements, stacked sleep stages, scrubbing (hover on Mac, drag on iPhone) with date
  and value, and "Ask about this".
- Sparse data: points are connected by a line and marked, never lone dots. Empty ranges say
  so.
- Palette: the dataviz reference categorical palette, light and dark steps, one hue per
  metric; deltas use arrows and text ink, never color alone.

## Agents

`fondation-health` MCP server, read only, given to a session only while Health is on and at
least one category is allowed:

- `health_categories`: what is allowed and how many days exist.
- `health_summary(category, range)`: averages, low, high, totals, change against the previous
  period, buckets. Refused for categories the user has not allowed (the refusal is logged).

Every read (agent tool or chat context) is logged with time, thread, tool, categories and
range, never values, and shown on the Accounts tab.

## Privacy

- Off by default; an explicit opt-in screen lists what is read and lets the user pick the
  categories agents may read.
- Read only on the phone (nothing is written to Apple Health).
- Stored only on the user's Mac; "Delete health data" removes every synced day and the read
  log. Turning Health off keeps the data but refuses syncs and agent reads.
- Values are never written to logs, telemetry or error messages (bad input errors name the
  field, not the value).

## Screenshots

Synthetic data only (`HealthSampleData`, fixed seed); no real health value appears anywhere.
Rendered from the real SwiftUI views with ImageRenderer through the Mac Debug build:
`FONDATION_RENDER_HEALTH=<folder> FondationMac.app/Contents/MacOS/FondationMac`
(`HealthSnapshots.swift`). The iPhone captures use the same shared page with the phone layout
(393 pt, dark like the phone app); both simulators were held by other agents, so these are not
simulator screenshots.

- `mac-health-home-{dark,light}.png`: Home tab, prompt cards, section cards.
- `mac-health-steps-1m-*.png`: detail, 1M, scrubbed day, goal line.
- `mac-health-sleep-1m-*.png`: stacked sleep stages, average night by stage.
- `mac-health-resting-hr-6m-*.png`, `mac-health-weight-1y-*.png`: weekly and monthly buckets.
- `mac-health-accounts-*.png`: agent access toggles and read log.
- `mac-health-opt-in-*.png`: the opt-in screen (Health off).
- `mac-sidebar-health-row-*.png`: the sidebar row, idle and selected.
- `iphone-health-home-dark.png`, `iphone-health-resting-hr-1m-dark.png`,
  `iphone-health-sleep-1w-dark.png`, `iphone-health-opt-in-dark.png`.

On iPhone and iPad, launch arguments `-FONDATION_HEALTH_DEMO 1 -FONDATION_OPEN_HEALTH 1` open
Health on sample data directly.
