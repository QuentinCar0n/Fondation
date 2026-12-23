package app.fondation.android.ui.registry

import androidx.annotation.StringRes
import androidx.compose.runtime.Composable
import androidx.compose.runtime.staticCompositionLocalOf
import app.fondation.android.AppGraph
import app.fondation.android.ui.shell.Navigator
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.thread.ThreadMenuEntry
import app.fondation.android.ui.thread.ThreadScope
import app.fondation.android.ui.thread.TimelineActions
import kotlin.reflect.KClass
import uniffi.fondation_client_core.TimelineItemView

/** What a screen receives: where it can go, and the dependencies for its view model. */
class ScreenScope(val navigator: Navigator, val graph: AppGraph)

/** Places of the thread screen an area can fill. Several contributions stack by their order. */
enum class ThreadSlot {
    /** Under the header, over the timeline (connection chip, conflict banner). */
    UnderHeader,
    /** After the last row of the timeline (working row, outbox). */
    TimelineEnd,
    /** Between the timeline and the composer (approval, queued messages, limit card, goal). */
    AboveComposer,
    /** First line in the composer box (attachment chips, quoted text). */
    ComposerTop,
    /** Bottom line of the composer, at the left (plus button, model chip). */
    ComposerLeading,
    /** Bottom line of the composer, before Send (microphone). */
    ComposerTrailing,
}

/** Sections of the "..." menu of a thread, in their order. */
enum class ThreadMenuSection { Top, Panels, Git, Bottom }

/** Surfaces of the work panel, in the order of its menu. The last three are for the advanced mode. */
enum class PanelSurface(val key: String, @param:StringRes val title: Int, val symbol: Sym, val advanced: Boolean = false) {
    Changes("diff", app.fondation.android.R.string.panel_changes, Sym.Changes),
    Files("files", app.fondation.android.R.string.panel_files, Sym.Folder),
    Terminal("terminal", app.fondation.android.R.string.panel_terminal, Sym.Terminal),
    Preview("browser", app.fondation.android.R.string.panel_preview, Sym.Browser),
    PullRequest("pr", app.fondation.android.R.string.panel_pull_request, Sym.PullRequest, advanced = true),
    Devices("devices", app.fondation.android.R.string.panel_devices, Sym.Device, advanced = true),
    SideChat("side-chat", app.fondation.android.R.string.panel_side_chat, Sym.SideChat, advanced = true),
}

/** An action a surface shows in the header of the panel, instead of a row of its own. */
data class PanelAction(val id: String, val symbol: Sym, val label: String, val selected: Boolean = false, val run: () -> Unit)

/** What a surface of the work panel receives. */
interface PanelScope {
    val thread: ThreadScope
    /** Replaces the actions and the quiet subtitle of the header while the surface is on screen. */
    @Composable fun Header(actions: List<PanelAction>, subtitle: String? = null)
    fun close()
}

/** The groups of the Settings home, in their order. */
enum class SettingsGroup(@param:StringRes val title: Int) {
    Account(app.fondation.android.R.string.settings_group_account),
    App(app.fondation.android.R.string.settings_group_app),
    More(app.fondation.android.R.string.settings_group_more),
}

/** A page of the settings: its row in the Settings home, and what it shows. */
data class SettingsPageSpec(
    /** Name used by links, the palette and the search of the core ("Scheduled tasks"). */
    val id: String,
    @param:StringRes val title: Int,
    val symbol: Sym,
    /** Group of its row in the Settings home. Null: reached from another page only. */
    val group: SettingsGroup? = null,
    val order: Int = 100,
    /** Marked "Advanced setting" in the search of the simple mode. */
    val advanced: Boolean = false,
    /** Title of its row, when it is not the title of the page. */
    @param:StringRes val row: Int = title,
    val content: @Composable ScreenScope.() -> Unit,
)

class RowSpec(val id: String, val order: Int, val matches: (TimelineItemView) -> Boolean, val content: @Composable (TimelineItemView, TimelineActions) -> Unit)
class SlotSpec(val id: String, val order: Int, val content: @Composable ThreadScope.() -> Unit)
class MenuSpec(val id: String, val order: Int, val entries: @Composable ThreadScope.() -> List<ThreadMenuEntry>)
class OverlaySpec(val id: String, val order: Int, val content: @Composable ScreenScope.() -> Unit)

/** One area of the app and what it adds. Each area package holds one, in `<Area>Area.kt`. */
class Area(val name: String, val register: AreaBuilder.() -> Unit)

/**
 * Collects what the areas add. An id or a route given twice is a mistake that stops the app at its
 * first start, and the unit test `AreaRegistryTest` before that.
 */
class AreaBuilder internal constructor(private val area: String, private val registry: AreaRegistry) {
    /** The content of a route. */
    inline fun <reified R : Route> screen(noinline content: @Composable ScreenScope.(R) -> Unit) = screen(R::class, content)

    fun <R : Route> screen(type: KClass<R>, content: @Composable ScreenScope.(R) -> Unit) {
        // The registry gives a screen the routes of its own type only.
        @Suppress("UNCHECKED_CAST")
        registry.screens.add(type, { route -> content(route as R) }, "screen")
    }

    fun threadSlot(slot: ThreadSlot, id: String, order: Int = 100, content: @Composable ThreadScope.() -> Unit) =
        registry.slots.getOrPut(slot) { mutableMapOf() }.add(id, SlotSpec(id, order, content), "slot $slot")

    fun threadMenu(section: ThreadMenuSection, id: String, order: Int = 100, entries: @Composable ThreadScope.() -> List<ThreadMenuEntry>) =
        registry.menus.getOrPut(section) { mutableMapOf() }.add(id, MenuSpec(id, order, entries), "menu $section")

    /**
     * A type of row of the timeline. The first match in ascending [order] draws the item; the plain
     * row of the timeline area comes last, at 1000.
     */
    fun timelineRow(
        id: String, order: Int = 100, matches: (TimelineItemView) -> Boolean,
        content: @Composable (TimelineItemView, TimelineActions) -> Unit,
    ) = registry.rows.add(id, RowSpec(id, order, matches, content), "timeline row")

    fun settingsPage(spec: SettingsPageSpec) = registry.pages.add(spec.id, spec, "settings page")

    fun panel(surface: PanelSurface, content: @Composable PanelScope.() -> Unit) = registry.panels.add(surface, content, "panel")

    /** Over the whole app, under the toasts (dictation pill, in-app banners). */
    fun overlay(id: String, order: Int = 100, content: @Composable ScreenScope.() -> Unit) =
        registry.overlays.add(id, OverlaySpec(id, order, content), "overlay")

    private fun <K, V> MutableMap<K, V>.add(key: K, value: V, what: String) {
        check(put(key, value) == null) { "$area registers the $what \"$key\" twice, or another area already did" }
    }
}

class AreaRegistry(areas: List<Area>) {
    internal val screens = mutableMapOf<KClass<out Route>, @Composable ScreenScope.(Route) -> Unit>()
    internal val slots = mutableMapOf<ThreadSlot, MutableMap<String, SlotSpec>>()
    internal val menus = mutableMapOf<ThreadMenuSection, MutableMap<String, MenuSpec>>()
    internal val rows = mutableMapOf<String, RowSpec>()
    internal val pages = mutableMapOf<String, SettingsPageSpec>()
    internal val panels = mutableMapOf<PanelSurface, @Composable PanelScope.() -> Unit>()
    internal val overlays = mutableMapOf<String, OverlaySpec>()

    init { areas.forEach { it.register(AreaBuilder(it.name, this)) } }

    private val orderedRows = rows.values.sortedBy { it.order }
    private val orderedSlots = slots.mapValues { (_, v) -> v.values.sortedBy { it.order } }
    private val orderedMenus = menus.mapValues { (_, v) -> v.values.sortedBy { it.order } }
    val shownOverlays: List<OverlaySpec> = overlays.values.sortedBy { it.order }

    fun screen(route: Route): (@Composable ScreenScope.(Route) -> Unit)? = screens[route::class]
    fun row(item: TimelineItemView): RowSpec? = orderedRows.firstOrNull { it.matches(item) }
    fun slot(slot: ThreadSlot): List<SlotSpec> = orderedSlots[slot].orEmpty()
    fun menu(section: ThreadMenuSection): List<MenuSpec> = orderedMenus[section].orEmpty()
    fun settingsPage(id: String): SettingsPageSpec? = pages[id]
    fun panel(surface: PanelSurface): (@Composable PanelScope.() -> Unit)? = panels[surface]

    /** The rows of the Settings home, by group. */
    fun settingsGroups(): Map<SettingsGroup, List<SettingsPageSpec>> =
        pages.values.filter { it.group != null }.sortedWith(compareBy({ it.group }, { it.order })).groupBy { it.group!! }

    fun settingsPages(): Collection<SettingsPageSpec> = pages.values

    /** The surfaces an area draws, in the order of the menu. */
    fun surfaces(advanced: Boolean): List<PanelSurface> = PanelSurface.entries.filter { it in panels && (advanced || !it.advanced) }
}

val LocalAreas = staticCompositionLocalOf<AreaRegistry> { error("no AreaRegistry") }
