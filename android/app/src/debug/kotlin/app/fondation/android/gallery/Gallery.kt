package app.fondation.android.gallery

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import app.fondation.android.ui.components.AccountAvatar
import app.fondation.android.ui.components.AccountBubble
import app.fondation.android.ui.components.BrandMark
import app.fondation.android.ui.components.BrandTitle
import app.fondation.android.ui.components.ButtonKind
import app.fondation.android.ui.components.CapsuleButton
import app.fondation.android.ui.components.CapsuleTone
import app.fondation.android.ui.components.Chip
import app.fondation.android.ui.components.ChoiceRow
import app.fondation.android.ui.components.CompatibilityBar
import app.fondation.android.ui.components.DataSkeleton
import app.fondation.android.ui.components.ErrorBanner
import app.fondation.android.ui.components.ErrorBlock
import app.fondation.android.ui.components.FondationMark
import app.fondation.android.ui.components.FondationPage
import app.fondation.android.ui.components.FormField
import app.fondation.android.ui.components.FreshSessionBanner
import app.fondation.android.ui.components.Greeting
import app.fondation.android.ui.components.InlineNotice
import app.fondation.android.ui.components.LimitAction
import app.fondation.android.ui.components.LinkButton
import app.fondation.android.ui.components.ListRow
import app.fondation.android.ui.components.LoadingCard
import app.fondation.android.ui.components.MonogramTile
import app.fondation.android.ui.components.NO_PROJECT_ID
import app.fondation.android.ui.components.NewChatButton
import app.fondation.android.ui.components.NotificationsButton
import app.fondation.android.ui.components.PageTitle
import app.fondation.android.ui.components.Pill
import app.fondation.android.ui.components.ProjectIcon
import app.fondation.android.ui.components.ProjectRow
import app.fondation.android.ui.components.RoundBarButton
import app.fondation.android.ui.components.RowGroup
import app.fondation.android.ui.components.RowSkeleton
import app.fondation.android.ui.components.SearchField
import app.fondation.android.ui.components.Segments
import app.fondation.android.ui.components.Status
import app.fondation.android.ui.components.StatusCapsule
import app.fondation.android.ui.components.StatusLabel
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.SymbolButton
import app.fondation.android.ui.components.Toast
import app.fondation.android.ui.components.ToastAction
import app.fondation.android.ui.components.ToastKind
import app.fondation.android.ui.components.ToastView
import app.fondation.android.ui.components.ToggleRow
import app.fondation.android.ui.components.Tone
import app.fondation.android.ui.components.UsageLimitCard
import app.fondation.android.ui.components.WorkingIndicator
import app.fondation.android.ui.components.Wordmark
import app.fondation.android.ui.data.Comparison
import app.fondation.android.ui.data.DataCard
import app.fondation.android.ui.data.DataEmptyState
import app.fondation.android.ui.data.DataErrorState
import app.fondation.android.ui.data.DaySpan
import app.fondation.android.ui.data.DayTimeline
import app.fondation.android.ui.data.HighlightCard
import app.fondation.android.ui.data.LabeledRing
import app.fondation.android.ui.data.MetricSize
import app.fondation.android.ui.data.MetricTile
import app.fondation.android.ui.data.ProgressArc
import app.fondation.android.ui.data.Ring
import app.fondation.android.ui.data.RingGauge
import app.fondation.android.ui.data.SectionHeader
import app.fondation.android.ui.data.Sparkline
import app.fondation.android.ui.data.TimelineEvent
import app.fondation.android.ui.data.TrendChart
import app.fondation.android.ui.data.chartLocale
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.DataHue
import app.fondation.android.ui.theme.DataType
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.FontDesign
import app.fondation.android.ui.theme.Type
import uniffi.fondation_client_core.ChartTrendPoint
import uniffi.fondation_client_core.accentPalettes
import uniffi.fondation_client_core.chartDelta
import uniffi.fondation_client_core.chartMinutesParts
import uniffi.fondation_client_core.chartValueParts

/** The pages of the gallery, by the name their screenshots have. */
val gallerySections: List<Pair<String, @Composable () -> Unit>> = listOf(
    "colors" to { Colors() }, "type" to { TypeScale() }, "buttons" to { Buttons() }, "chips" to { Chips() }, "rows" to { Rows() },
    "controls" to { Controls() }, "banners" to { Banners() }, "toasts" to { Toasts() }, "states" to { States() }, "brand" to { Brand() },
    "indicators" to { Indicators() }, "symbols" to { Symbols() }, "data-cards" to { DataCards() }, "charts" to { ChartsPage() },
)

@Composable
fun Gallery() {
    FondationPage(title = { PageTitle("Gallery") }) { padding ->
        LazyColumn(Modifier.fillMaxSize(), contentPadding = padding, verticalArrangement = Arrangement.spacedBy(32.dp)) {
            items(gallerySections, key = { it.first }) { (name, content) -> GallerySection(name, content) }
        }
    }
}

@Composable
fun GallerySection(name: String, content: @Composable () -> Unit) {
    Column(Modifier.fillMaxWidth().background(Fondation.colors.screen).padding(16.dp), Arrangement.spacedBy(12.dp)) {
        Text(name, style = Type.scaled(22, FontWeight.Bold), color = Fondation.colors.fg)
        content()
    }
}

@Composable
private fun Label(text: String) = Text(text, style = Type.scaled(12), color = Fondation.colors.tertiary)

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun Flow(content: @Composable () -> Unit) =
    FlowRow(Modifier.fillMaxWidth(), Arrangement.spacedBy(10.dp), Arrangement.spacedBy(10.dp)) { content() }

@Composable
private fun Swatch(name: String, color: Color) {
    val c = Fondation.colors
    Column(Modifier.width(76.dp)) {
        Box(Modifier.fillMaxWidth().height(36.dp).background(color, app.fondation.android.ui.theme.Shapes.inner).then(Modifier))
        Text(name, style = Type.scaled(10), color = c.muted, maxLines = 1)
    }
}

@Composable
private fun Colors() {
    val c = Fondation.colors
    val p = c.panel
    val d = Fondation.data
    Label("Screens")
    Flow {
        listOf(
            "screen" to c.screen, "card" to c.card, "groupedCard" to c.groupedCard, "fg" to c.fg, "muted" to c.muted, "mutedDecor" to c.mutedDecor, "tertiary" to c.tertiary,
            "border" to c.border, "chevron" to c.chevron, "primary" to c.primary, "onPrimary" to c.onPrimary, "primarySoft" to c.primarySoft, "chip" to c.chip,
            "chipStrong" to c.chipStrong, "control" to c.control, "popover" to c.popover, "dangerSoft" to c.dangerSoft, "sky" to c.sky, "emerald" to c.emerald,
            "indigo" to c.indigo, "warning" to c.warning, "danger" to c.danger,
        ).forEach { (n, v) -> Swatch(n, v) }
    }
    Label("Panels")
    Flow {
        listOf(
            "canvas" to p.canvas, "sidebar" to p.sidebar, "border" to p.border, "divider" to p.divider, "selectedRow" to p.selectedRow, "pill" to p.pill, "composer" to p.composer,
            "card" to p.card, "cardBorder" to p.cardBorder, "bubble" to p.bubble, "code" to p.code, "text" to p.text, "textMuted" to p.textMuted, "textDim" to p.textDim,
            "field" to p.field, "sendFill" to p.sendFill,
        ).forEach { (n, v) -> Swatch(n, v) }
    }
    Label("Data hues: mark, ink, wash, track")
    DataHue.entries.forEach { hue ->
        val h = d.hue(hue)
        Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
            listOf(h.mark, h.ink, h.wash, h.track).forEach { Box(Modifier.size(44.dp, 20.dp).background(it)) }
            Text(hue.name, style = Type.scaled(12), color = c.muted)
        }
    }
    Label("Palette previews")
    Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
        accentPalettes().take(3).forEach { a -> app.fondation.android.ui.components.PalettePreview(a, Modifier.weight(1f)) }
    }
    Label("Accents, light and dark")
    Flow {
        accentPalettes().forEach { a ->
            Column {
                Row { listOf(a.light, a.dark).forEach { Box(Modifier.size(38.dp, 28.dp).background(app.fondation.android.ui.theme.rgb(it))) } }
                Text(a.name, style = Type.scaled(10), color = c.muted)
            }
        }
    }
}

@Composable
private fun TypeScale() {
    val c = Fondation.colors
    listOf(34, 30, 20, 17, 16, 15, 14, 13, 12).forEach { Text("$it pt, the quick brown fox", style = Type.scaled(it), color = c.fg) }
    Text("Heading of the theme", style = Type.heading(20), color = c.fg)
    Text("Status 12.5", style = Type.status(12.5), color = c.muted)
    Text("Monospaced 13", style = Type.scaled(13, design = FontDesign.Monospaced), color = c.fg)
    Text("Serif 17", style = Type.scaled(17, design = FontDesign.Serif), color = c.fg)
    listOf("hero" to DataType.hero, "number" to DataType.number, "smallNumber" to DataType.smallNumber, "unit" to DataType.unit, "cardTitle" to DataType.cardTitle, "sentence" to DataType.sentence, "section" to DataType.section, "caption" to DataType.caption)
        .forEach { (n, s) -> Text("8,412 $n", style = s, color = c.fg) }
}

@Composable
private fun Buttons() {
    Label("Capsules")
    Flow {
        CapsuleButton("New chat", {})
        CapsuleButton("Add computer", {}, symbol = Sym.Add, vertical = 14)
        CapsuleButton("Allow", {}, readable = true)
        CapsuleButton("Not now", {}, kind = ButtonKind.Secondary)
        CapsuleButton("Delete", {}, kind = ButtonKind.Destructive)
        CapsuleButton("Learn more", {}, kind = ButtonKind.Link)
        CapsuleButton("Disabled", {}, enabled = false)
        CapsuleButton("Working", {}, busy = true)
    }
    Label("Links")
    Flow { LinkButton("Try again", {}); LinkButton("Disabled", {}, enabled = false) }
    Label("Round header buttons")
    Flow {
        RoundBarButton(Sym.Back, "Back", {}); RoundBarButton(Sym.More, "More", {}); NewChatButton({})
        RoundBarButton(Sym.Search, "Search", {}, selected = true); RoundBarButton(Sym.Close, "Close", {}, enabled = false)
        NotificationsButton(0, {}); NotificationsButton(3, {}); NotificationsButton(120, {})
    }
    Label("Symbol buttons")
    Flow { SymbolButton(Sym.Maximize, "Maximize", {}); SymbolButton(Sym.PanelList, "Details", {}, active = true); SymbolButton(Sym.PanelBottom, "Drawer", {}, enabled = false) }
}

@Composable
private fun Chips() {
    Flow {
        Chip("Open", {}); Chip("Open", {}, selected = true); Chip("Filters", {}, symbol = Sym.FilterLines); Chip("Labels", {}, menu = true); Chip("Off", {}, enabled = false)
    }
    Label("Pills")
    Flow { Tone.entries.forEach { Pill(it.name, tone = it) }; Pill("Beta", symbol = Sym.Labs) }
    Label("Statuses")
    Flow { Status.entries.forEach { StatusLabel(it) }; StatusLabel(Status.NeedsYou, dot = true) }
}

@Composable
private fun Rows() {
    var on by remember { mutableStateOf(true) }
    RowGroup(
        title = "Group", footer = "A line under the group.",
        rows = listOf(
            { ListRow("General", symbol = Sym.Settings, chevron = true, onClick = {}) },
            { ListRow("Computers", symbol = Sym.Computer, value = "Offline", chevron = true, onClick = {}) },
            { ListRow("With a detail", detail = "What this row does, on as many lines as it needs to say it all.", symbol = Sym.Info) },
            { ToggleRow("Haptics", on, { on = it }, symbol = Sym.Waveform) },
            { ToggleRow("Cannot change", false, {}, enabled = false) },
            { ChoiceRow("New chat", true, {}, detail = "Start on a new chat, your recent chats above it.") },
            { ChoiceRow("Last chat", false, {}) },
            { ListRow("Selected", selected = true, onClick = {}) },
            { ListRow("Sign out", symbol = Sym.Delete, destructive = true, onClick = {}) },
            { ProjectRow("fondation", "/Users/dev/src/a-very-long-path/that-needs/the-middle/cut/fondation", {}) { ProjectIcon("fondation", 20.dp) } },
        ),
    )
    Label("Loading")
    RowSkeleton()
}

@Composable
private fun Controls() {
    var kind by remember { mutableStateOf(false) }
    var query by remember { mutableStateOf("theme") }
    Segments(listOf(false to "Pull requests", true to "Issues"), kind, { kind = it }, Modifier.width(236.dp), size = 13, height = 36)
    Segments(listOf(0 to "Cost", 1 to "Tokens", 2 to "Limits"), 2, {})
    SearchField("", {}, "Search projects")
    SearchField(query, { query = it }, "Search settings")
    FormField("", {}, "Name", placeholder = "A name")
    FormField("wrong", {}, "Address", error = "This address is not a machine.")
}

@Composable
private fun Banners() {
    ErrorBanner("The daemon did not answer in time. Check that the computer is awake.", {}, onRetry = {})
    FreshSessionBanner({})
    UsageLimitCard(
        "Usage limit reached. Resets Dec 24, 09:00.", accounts = listOf(LimitAction("Continue with Work") {}),
        recovery = listOf(LimitAction("Resume at reset") {}, LimitAction("Snooze until reset", enabled = false) {}), error = "Could not change limit recovery.",
    )
    CompatibilityBar("Update Fondation on Studio", "Studio runs Fondation 0.1.0, too old for this app. Update Fondation on Studio, then reconnect.")
    InlineNotice("Settings are saved on this phone.")
    InlineNotice("The disk is almost full.", warning = true, title = "Storage")
}

@Composable
private fun Toasts() {
    listOf(
        Toast(1, ToastKind.Success, "Copied"), Toast(2, ToastKind.Success, "Archived 3 chats", action = ToastAction("Undo") {}),
        Toast(3, ToastKind.Info, "Studio is back online", "The queue starts again."), Toast(4, ToastKind.Failure, "Couldn't archive", "The computer did not answer."),
        Toast(5, ToastKind.Failure, "Couldn't send the message", "Check the connection.", ToastAction("Try again") {}),
    ).forEach { ToastView(it, {}, {}) }
}

@Composable
private fun States() {
    LoadingCard("Loading environments", "Checking saved environments on this device.")
    ErrorBlock("Couldn't load the chats", cause = "The computer did not answer.", details = "HTTP 504 gateway timeout", onRetry = {})
    DataCard { DataSkeleton() }
    DataEmptyState(Sym.HeartFilled, "Nothing yet", "Data shows here after the first night.", hue = DataHue.Red, action = "Set up", onAction = {})
    DataErrorState("Couldn't read the data of today.", onRetry = {})
}

@Composable
private fun Brand() {
    Wordmark(size = 28)
    BrandMark(stage = "Dev"); BrandMark(compact = true, stage = null); BrandTitle()
    Greeting("Good morning, Alex", keyboardUp = false)
    Flow { AccountBubble(); AccountBubble(initials = "AM"); AccountAvatar("AM", "acc_1", 44.dp); AccountAvatar("B", "acc_2", 44.dp); MonogramTile("DA"); FondationMark(40) }
    Label("Project icons")
    Flow {
        listOf("iphone app", "FondationMac", "website", "api", "health", "docs", "game", "database", "agent", "cli", "design", "home", "music", "photos", "chat", "lab", "cloud", "bank", "vault", "core", "zebra", "quokka", "yak", "walrus")
            .forEach { ProjectIcon(it, 36.dp) }
        ProjectIcon("No project", 36.dp, projectId = NO_PROJECT_ID)
    }
}

@Composable
private fun Indicators() {
    val start = remember { System.currentTimeMillis() - 72_000 }
    listOf("fondation", "claude", "codex", "conductor", "minimal").forEach { WorkingIndicator("", start, style = it, tokens = 1_240, seed = "a") }
    FondationMark(48, working = true)
    StatusCapsule(CapsuleTone.Progress, "Reconnecting to Studio", detail = "0:12", action = "Retry")
    StatusCapsule(CapsuleTone.Failure, "Can't connect to Studio", detail = "Connection refused", action = "Retry")
    StatusCapsule(CapsuleTone.Success, "Connected to Studio")
}

@Composable
private fun Symbols() = Flow { Sym.entries.forEach { Symbol(it, 17, tint = Fondation.colors.fg) } }

@Composable
private fun DataCards() {
    val locale = remember { chartLocale() }
    val integer = { unit: String -> { v: Double -> chartValueParts(v, 0u, unit, locale) } }
    SectionHeader("Highlights", subtitle = "Compared with your usual", action = "Show All")
    HighlightCard(
        "Steps", "You walked more than usual today.", symbol = Sym.TrendUp, hue = DataHue.Orange, onClick = {},
        comparison = Comparison(8412.0, "8,412 steps", "Today", 6100.0, "6,100 steps", "Usual"),
    )
    HighlightCard("Heart rate", "Your resting heart rate is steady.", symbol = Sym.HeartFilled, hue = DataHue.Red, trend = listOf(58.0, 60.0, 57.0, 59.0, 61.0, 58.0, 57.0))
    DataCard(title = "Runs", symbol = Sym.Bolt, hue = DataHue.Blue, timestamp = "09:41") {
        MetricTile(8412.0, integer("steps"), label = "Today", size = MetricSize.Hero, delta = chartDelta(8412.0, 7500.0, true, 0.01, "vs usual"))
        Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            MetricTile(452.0, { chartMinutesParts(it) }, Modifier.weight(1f), label = "Sleep", caption = "Last night")
            MetricTile(null, integer("bpm"), Modifier.weight(1f), label = "Pulse")
            MetricTile(12.0, integer("runs"), Modifier.weight(1f), size = MetricSize.Compact, delta = chartDelta(12.0, 12.0, null, 0.01, null))
        }
    }
}

@Composable
private fun ChartsPage() {
    Row(horizontalArrangement = Arrangement.spacedBy(16.dp), verticalAlignment = Alignment.CenterVertically) {
        RingGauge(listOf(Ring("Move", 420.0, 500.0, DataHue.Red), Ring("Exercise", 34.0, 30.0, DataHue.Green), Ring("Stand", 7.0, 12.0, DataHue.Teal)))
        LabeledRing(Ring("Budget", 64.0, 100.0, DataHue.Accent), "64%", caption = "used")
        ProgressArc(0.72, "Budget used", Modifier.size(96.dp), ticks = listOf(0.5, 0.8)) { Text("72%", style = DataType.smallNumber, color = Fondation.data.primary) }
    }
    val week = listOf(6200.0, 7400.0, 3100.0, 9800.0, 8412.0, 5000.0, 7100.0)
    Row(horizontalArrangement = Arrangement.spacedBy(16.dp)) {
        Sparkline(week, Modifier.weight(1f).height(44.dp), DataHue.Purple)
        Sparkline(week, Modifier.weight(1f).height(44.dp), DataHue.Mint, bars = true)
    }
    val day = 86_400_000L
    val start = 1_766_000_000_000L
    DataCard(title = "Steps", hue = DataHue.Orange) {
        TrendChart(List(14) { ChartTrendPoint(start + it * day, week[it % 7] + it * 90, null, null) }, "Steps", Modifier.fillMaxWidth().height(190.dp), DataHue.Orange, goal = 9000.0)
    }
    DataCard(title = "Resting heart rate", hue = DataHue.Red) {
        TrendChart(List(14) { ChartTrendPoint(start + it * day, 56.0 + (it * 7 % 9), 50.0 + it % 4, 66.0 + it % 5) }, "Resting heart rate", Modifier.fillMaxWidth().height(170.dp), DataHue.Red, line = true)
    }
    DataCard {
        Column {
        TimelineEvent("9:02", "Morning brief sent", detail = "3 items, 1 needs you", hue = DataHue.Accent, first = true)
        TimelineEvent("11:40", "Watched the deploy", hue = DataHue.Mint, symbol = Sym.Check)
        TimelineEvent("14:15", "Run failed", detail = "Timeout after 2 min", hue = DataHue.Red, symbol = Sym.Close, last = true)
        }
    }
    DataCard {
        val night = start - start % day + 23 * 3_600_000L
        fun at(m: Int) = night + m * 60_000L
        DayTimeline(
            listOf(DaySpan(at(10), at(70), "Core", DataHue.Teal, 1), DaySpan(at(70), at(130), "Deep", DataHue.Purple, 2), DaySpan(at(130), at(200), "REM", DataHue.Blue, 0)),
            night, at(480), lanes = listOf("REM", "Core", "Deep"),
        )
    }
}
