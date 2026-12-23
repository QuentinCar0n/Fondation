# Vitals Extension Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Show the state of the Mac live in Fondation on the Mac, iPhone and iPad, through the first real out-of-process (tier B) extension.

**Architecture:** A Swift helper (`fondation-vitals`) measures the Mac with code copied from the Vitals app and answers `ui.render` over JSON-RPC on stdio. The daemon hosts it with the existing `ProcessExtension`. The apps build the entry from the manifest and draw the declarative tree with `DataVisuals`, refreshed every `refresh_s` seconds while visible.

**Tech Stack:** Rust (fondation-protocol, fondation-ext-api, fondation-remote), Swift 6 and SwiftUI (FondationKit, FondationMac, FondationMobile), Mach, IOKit, SMC.

**Spec:** `docs/superpowers/specs/2026-12-22-vitals-extension-design.md`

## Global Constraints

- Release 0.2.0 is frozen: the work targets 0.2.1 or later, and `feat/release-0.2.0` is not touched.
- Vitals source: commit `6b48c4e` read with `git show`; that repository is never modified.
- Manifest values are those of spec section 4 (`dev.fondation.vitals`, surface `vitals`, title "Mac vitals", `refresh_s = 2`, `idle_shutdown_s = 30`, `max_memory_mb = 100`).
- The wire schema stays additive. Colors travel as roles (`primary`, `secondary`, `warning`, `critical`).
- One answer is at most 16 KB. Only JSON goes to stdout. Process names are never logged.
- A missing measure removes its section. No invented zero.
- No Vitals-specific code in the views of the apps.
- macOS 15, iOS 18. English text on screen. No em dash. No Git worktree. Other agents share this checkout: no `git add -A`, and commits only when Quentin asks.

## Review Focus

- The person returns to the app after a pause: the screen refreshes at once, and does not wait for the back-off (Task 3).
- An action answers while a render is in flight: the older render must not overwrite the action's screen (Task 3).
- A selected tab disappears between two refreshes: the first tab is shown, not an empty screen (Task 2).
- A Mac without battery, fan or readable SMC: no empty Sensors tab, no zero values (Task 5).
- A process name with quotes, emoji or 200 characters: the JSON stays valid and the size budget holds (Task 5).

---

### Task 1: Wire schema (Rust and Swift decoding)

**Files:**
- Modify: `crates/fondation-protocol/src/ext_ui.rs`, `crates/fondation-ext-api/src/manifest.rs`
- Modify: `apple/Packages/FondationKit/Sources/FondationKit/Declarative/UINode.swift`, `Extensions/ExtensionAPI.swift`, `Extensions/SurfaceDescriptor.swift`
- Test: the Rust modules' own tests, `DeclarativeNodeTests.swift`, `Fixtures/ui_nodes.json`

**Interfaces (Produces):**
- Rust `Tone { Primary, Secondary, Warning, Critical, Unknown }`; `UINode::Tabs { items: Vec<TabItem { id, title, child: Box<UINode> }> }`; `Section { title, trailing: Option<String>, child: Box<UINode> }`; `StackedBars { series: Vec<BarSeries { name, tone }>, bars: Vec<Vec<f64>>, max: Option<f64>, max_label, period, summary: Option<String> }`; `MeterList { rows: Vec<MeterRow { label, value, fraction: Option<f64>, tone: Option<Tone> }> }`; `Gauge` gains `style`, `value_label: Option<String>`, `tone: Option<Tone>`.
- Rust `Contribution` gains `icon: Option<String>`, `refresh_s: Option<u32>`.
- Swift `UINodeTone`, `UINodeTab`, `UINodeBarSeries`, `UINodeMeterRow`, `UINodeBars`; cases `.tabs([UINodeTab])`, `.section(title:trailing:child:)`, `.stackedBars(UINodeBars)`, `.meterList([UINodeMeterRow])`; `.gauge(UINodeGauge)`.
- Swift `ExtensionContribution.icon`, `.refreshSeconds`.

- [x] Add the new nodes to `sample_nodes()` and tests `gauge_defaults`, `unknown_tone_decodes`, `contribution_icon_and_refresh_are_optional`; run `cargo test -p fondation-protocol -p fondation-ext-api`, expect failure.
- [x] Implement the Rust types; regenerate the fixture with `FONDATION_WRITE_FIXTURES=1`; expect PASS.
- [x] Extend `DeclarativeNodeTests.decodesEverySharedFixture` to the new nodes, plus: a tab with an unreadable child keeps its place with `.unknown`; expect failure, implement, expect PASS with `swift test --filter DeclarativeNodeTests`.

### Task 2: Native views of the new nodes

**Files:**
- Create: `apple/Packages/FondationKit/Sources/FondationKit/Declarative/DeclarativeData.swift`
- Modify: `Declarative/DeclarativeView.swift`
- Test: `apple/Packages/FondationKit/Tests/FondationKitTests/DeclarativeDataTests.swift`

**Interfaces (Produces):** `DeclarativeTabsView`, `DeclarativeSection` (on `DataCard`), `DeclarativeBars`, `DeclarativeMeters`, `DeclarativeRing`; pure helpers `DeclarativeTabChoice.resolve(_ chosen: String?, in: [UINodeTab]) -> String?` and `BarsLayout.stack(_ bar: [Double], max: Double) -> [ClosedRange<Double>]`.

- [x] Tests: `resolve` keeps a present id, returns the first id when the chosen one is gone, nil for no tab; `stack([0.2, 0.3], max: 1)` gives `0...0.2` and `0.2...0.5`; sums above `max` are clamped; negative and non-finite values count as 0.
- [x] Implement with `BotSegmentedTabs`, `DataCard`, `RingGaugeLabeled`, `DataHue` (`primary` accent, `secondary` graphite, `warning` orange, `critical` red). Bars are drawn in one `Canvas`, newest on the right, without animation between refreshes. VoiceOver reads `summary` once for a chart, and label plus value for a row.

### Task 3: Refresh

**Files:**
- Modify: `Declarative/DeclarativeSurface.swift`
- Test: `apple/Packages/FondationKit/Tests/FondationKitTests/DeclarativeRefreshTests.swift`

**Interfaces (Produces):**
- `DeclarativeSurface(store:extensionId:contributionId:refreshSeconds:)` (`refreshSeconds: Int? = nil`).
- `DeclarativeSurfaceModel.run(every: Int?, sleep: (Duration) async throws -> Void) async`, `.stale: String?`, `static func delay(base: Int, failures: Int) -> Duration` (base at least 1 s, doubled per failure, at most 30 s).

- [x] Tests: `nil` loads once; a second load starts only after the first answered and the sleep ended; a failure after content keeps `.ready` and sets `stale`; a success clears `stale`; delays are 2, 4, 8, 16, 30, 30 s; 404, 409 and 503 end the loop with their text; cancellation ends the loop; a load started before `invoke` is ignored when it answers after; `run` called again loads at once.
- [x] Implement. The view runs the loop in `.task(id:)` keyed on visibility and on the catalog entry (`enabled`, `state`): iOS needs `scenePhase == .active`, the Mac needs a window that is not occluded.

### Task 4: Entries created from the manifest

**Files:**
- Modify: `Extensions/ContributionRegistry.swift`, `Extensions/SurfaceDescriptor.swift`
- Modify: `apple/Apps/FondationMac/Sources/RightSurface.swift`, `MacChrome.swift` (icon)
- Modify: `apple/Apps/FondationMobile/Sources/MobileScreensRouter.swift`, `MobileChatsLanding.swift`, `MobileChatsList.swift`
- Create: `apple/Apps/FondationMobile/Sources/MobileExtensionSurfaces.swift`
- Test: `ContributionRegistryTests.swift`

**Interfaces (Produces):**
- `SurfaceDescriptor.refreshSeconds: Int?`; `SurfaceDescriptor.fromManifest(_ e: ExtensionInfo, _ c: ExtensionContribution, order: Int)`; `ExtensionIcon.symbol(_ name: String?) -> String`, generic `puzzlepiece.extension`.
- `ContributionRegistry.surfaces(_:catalog:)` also returns the surfaces of enabled `declarative` extensions; a registered surface wins over one with the same id. `manifestSurfaces(_:catalog:)` returns only those.
- `MobileScreensRoute.extensionSurface(SurfaceDescriptor)`.

- [x] Tests: listed when enabled, absent when disabled, absent on another platform, absent for `tier = "builtin"`, registered surface keeps priority, unknown icon gives the generic one, empty `platforms` means all.
- [x] Implement; iPhone rows after "Mac screen", iPad rows at the top of the sidebar list. Verify with Echo through `FONDATION_DEV_EXTENSIONS`.

### Task 5: `fondation-vitals`

**Files:**
- Create: `apple/Tools/FondationVitals/{Package.swift,UPSTREAM.md,LICENSE-Vitals,.gitignore}`, `Sources/{VitalsCore,VitalsSMC}` (copied), `Sources/VitalsScreen/{Node,Screen,Readings}.swift`, `Sources/fondation-vitals/{main,Monitor,Server}.swift`
- Create: `Tests/VitalsCoreTests`, `Tests/VitalsSMCTests` (copied), `Tests/VitalsScreenTests/{ScreenTests,ServerTests}.swift`
- Modify: `NOTICE`

**Interfaces (Produces):** `Readings` (value type holding the latest snapshots and 60-point histories), `VitalsScreen.build(_ r: Readings) -> Node`, `Server.answer(_ line: String) -> (reply: String?, stop: Bool)`.

- [x] Copy the files listed in the spec, run their tests.
- [x] Tests for the screen: complete Mac gives tabs `cpu, memory, disk, network, sensors`; no battery and no SMC gives no `sensors` tab; empty readings give one line "Measuring" and no zero; answer under 16 KB with 64 cores, 60 points and 200-character process names; names with quotes and emoji round-trip.
- [x] Tests for the server: `initialize`, `ui.render`, `state`, `event`, `shutdown`, unknown method gives an error with code -32601 and does not stop, unreadable line is ignored, end of stdin exits.
- [x] Implement; run against the real Mac and compare with `top` and `vm_stat`.

### Task 6: Registration in the daemon

**Files:**
- Create: `crates/fondation-remote/extensions/vitals.toml`
- Modify: `crates/fondation-remote/src/assembly.rs`
- Test: same file

**Interfaces (Produces):** `fn vitals(dir: &Path) -> Option<Arc<ProcessExtension>>`, called with the folder of the real `fondationd` binary.

- [x] Tests: absent binary gives `None`; present binary registers `dev.fondation.vitals` as built in, on by default, not removable; a `fondation-vitals` on `PATH` alone gives `None`; the manifest parses with the values of spec section 4.
- [x] Implement, run `cargo test -p fondation-remote assembly`.

### Task 7: Build, signature, CI

**Files:**
- Create: `scripts/release/build-vitals-helper.sh`
- Modify: `scripts/release/{build-mac-app,xcode-stamp-info,sign-mac-app,local-release}.sh`, `.github/workflows/{release,ci,compat-matrix}.yml`

- [x] `build-vitals-helper.sh [--host-arch]` prints the binary path; `build-mac-app.sh --vitals-helper PATH` embeds it as `Contents/Helpers/fondation-vitals` and fails without it; `sign-mac-app.sh` signs it with `--identifier com.ultra.fondation.vitals` before the app, and fails when it is missing.
- [x] Check: build, ad hoc signature, `codesign --verify --deep --strict`, start the helper from the signed app.

### Task 8: End to end

**Files:**
- Create: `scripts/e2e-user/scenarios/VT1.yaml`
- Modify: `CHANGELOG.md`

- [ ] Screens on Mac, iPhone, iPad: light, dark, large text, states of spec section 6. Mac and iPhone done; iPad not seen (no iPad simulator on this Mac).
- [ ] Run scenario VT1 on the bench.
- [x] CPU and memory of the helper with the screen open (under 2 % of a core, under 60 MB), stop within 35 s after closing.
- [x] Full test suites, `CHANGELOG.md`, charter lint.
