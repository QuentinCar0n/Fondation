# Claude "Health": what it is and does

Research notes for the Fondation Health section (December 2026). Sources at the end.

## What it is

Anthropic launched "Claude for Healthcare" in January 2026. The consumer half is a set of
health integrations in the Claude apps, in beta for Pro and Max subscribers in the US:

- **Apple Health** (iOS app) and **Android Health Connect** (Android app): Claude reads the
  user's fitness and health metrics from the phone's health store.
- **Health records** through connectors (HealthEx, Function): lab results, conditions,
  medications and visit history from providers' patient portals.

The desktop app later grouped these under a **Health** item in the sidebar's primary nav
(between Plugins and More, see the reference screenshot). The Health page has pill tabs
**Home, Chats, Records, Accounts**:

- **Home**: a carousel of prompt cards ("Health history: Summarize my health history",
  "Fitness plan: Create a realistic weekly fitness plan based on my health data",
  "Metabolic health: ..."), each starting a chat that already has the health context, then
  metric section cards such as "Body Measurements" (body fat %, lean body mass, waist,
  weight; value, unit, month, small dotted sparkline).
- **Chats**: the conversations started from Health.
- **Records**: medical records pulled from connected providers.
- **Accounts**: the connected sources (Apple Health, Health Connect, record connectors) and
  their permissions.

## Features

- Summarize medical history; explain test results in plain language.
- Detect patterns across fitness and health metrics (sleep vs. activity, resting heart rate
  trends, weight trends).
- Prepare questions for a doctor's appointment.
- Plan fitness and nutrition from the user's own data.

## Data sources

- HealthKit on the iPhone (the Mac has no HealthKit store): activity (steps, distance,
  exercise minutes, active energy), heart (resting, walking, HRV), sleep, body measurements,
  workouts, mindfulness.
- Record connectors: FHIR-based providers through HealthEx / Function.

## Privacy model

- Off by default; explicit opt-in per integration.
- **Read only**: Claude cannot write or modify Apple Health entries.
- Access goes through the iOS HealthKit permission sheet, per data type; the user can change
  or revoke it in iOS Settings and in the app.
- Health data is **not used to train models**, and health conversations are kept out of
  chat memory.
- Users can disconnect sources and edit permissions at any time.

## UI takeaways for Fondation

1. Primary-nav "Health" row in the sidebar, same row style as the other nav items.
2. Same four tabs. "Records" maps to what Fondation stores (synced daily summaries per
   category with coverage), since Fondation has no medical-record connector.
3. Prompt carousel that starts a chat with the health summary attached.
4. Metric section cards, with much better charts than the reference's dotted sparklines
   (the user asked for this explicitly): real line and area charts, range selector, deltas,
   min / max / average, goal lines, scrubbing, a detail page per metric.
5. Fondation differs on purpose: the data never leaves the user's own devices (iPhone to the
   user's own Mac daemon over Fondation Connect), and every agent read is logged.

## Sources

- MacRumors, "Claude AI iPhone App Can Now Connect to Apple Health in the US" (2026-01-22):
  https://www.macrumors.com/2026/01/22/claude-ai-adds-apple-health-connectivity/
- NBC News, "Anthropic joins OpenAI's push into health care with new Claude tools":
  https://www.nbcnews.com/tech/tech-news/anthropic-health-care-rcna252872
- Bloomberg, "Anthropic Adds Features for Doctors, Patients in Health Care Push" (2026-01-11):
  https://www.bloomberg.com/news/articles/2026-01-11/anthropic-adds-features-for-doctors-patients-in-health-care-push
- Tom's Guide, "Anthropic brings Claude into healthcare":
  https://www.tomsguide.com/ai/anthropic-brings-claude-into-healthcare-skip-the-chatgpt-health-waitlist
- The Register, "Claude joins the ward as Anthropic eyes US healthcare data" (2026-01-12):
  https://www.theregister.com/2026/01/12/claude_anthropic_healthcare/
- Claude connector page, HealthEx: https://claude.com/connectors/healthex
- Claude Help Center, "Use Claude with iOS apps": https://support.claude.com/en/articles/11869619
