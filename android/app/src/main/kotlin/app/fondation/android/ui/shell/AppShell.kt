package app.fondation.android.ui.shell

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.consumeWindowInsets
import androidx.compose.foundation.layout.statusBars
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.AppGraph
import app.fondation.android.R
import app.fondation.android.data.LocalSettings
import app.fondation.android.ui.components.CompatibilityBar
import app.fondation.android.ui.components.LocalToasts
import app.fondation.android.ui.components.ToastCenter
import app.fondation.android.ui.components.ToastHost
import app.fondation.android.ui.components.rememberCopy
import app.fondation.android.ui.palette.CommandPalette
import app.fondation.android.ui.palette.PaletteAction
import app.fondation.android.ui.palette.PaletteThreadCommand
import app.fondation.android.ui.palette.PaletteViewModel
import app.fondation.android.ui.palette.isPaletteShortcut
import app.fondation.android.ui.registry.AreaRegistry
import app.fondation.android.ui.registry.LocalAreas
import app.fondation.android.ui.registry.ScreenScope
import app.fondation.android.ui.theme.Fondation

/** Smallest window of the two column layout: a tablet or an unfolded foldable, not a phone on its side. */
private const val TABLET_WIDTH_DP = 600
private const val TABLET_HEIGHT_DP = 480

fun isTabletWindow(widthDp: Int, heightDp: Int): Boolean = widthDp >= TABLET_WIDTH_DP && heightDp >= TABLET_HEIGHT_DP

/** A daemon and an app that cannot work together. Null when they can. */
data class Incompatibility(val title: String, val message: String)

val LocalIncompatibility = staticCompositionLocalOf<Incompatibility?> { null }

/**
 * The whole app: the frame of the device, then over it the sheets, what the areas add over
 * everything, the palette and the toasts.
 */
@Composable
fun AppShell(shell: ShellModel, graph: AppGraph, areas: AreaRegistry, toasts: ToastCenter) {
    val window = LocalConfiguration.current
    val tablet = isTabletWindow(window.screenWidthDp, window.screenHeightDp)
    LaunchedEffect(tablet) { shell.setTablet(tablet) }
    val state by shell.state.collectAsStateWithLifecycle()
    val overlayScope = remember(shell, graph) { ScreenScope(StackNavigator(shell, StackId.Chats), graph) }
    val focus = remember { FocusRequester() }
    CompositionLocalProvider(
        LocalShell provides shell, LocalGraph provides graph, LocalAreas provides areas, LocalToasts provides toasts, LocalTablet provides tablet,
    ) {
        Column(
            Modifier.fillMaxSize().background(Fondation.colors.screen).focusRequester(focus).focusable()
                .onPreviewKeyEvent { if (isPaletteShortcut(it)) { shell.setPalette(!shell.state.value.palette); true } else false },
        ) {
            LaunchedEffect(Unit) { runCatching { focus.requestFocus() } }
            LocalIncompatibility.current?.let {
                CompatibilityBar(it.title, it.message, Modifier.background(Fondation.colors.popover).windowInsetsPadding(WindowInsets.statusBars))
            }
            Box(Modifier.weight(1f).then(if (LocalIncompatibility.current != null) Modifier.consumeWindowInsets(WindowInsets.statusBars) else Modifier)) {
                KeyboardRule(state)
                if (tablet) TabletFrame(shell, state) else PhoneFrame(shell, state)
                areas.shownOverlays.forEach { it.content(overlayScope) }
                SheetHost(shell, state.sheets)
                Palette(shell, state, graph)
                ToastHost()
            }
        }
    }
}

/** The keyboard of a page never follows to the next one. Only New chat asks for it. */
@Composable
private fun KeyboardRule(state: ShellState) {
    val keyboard = LocalSoftwareKeyboardController.current
    LaunchedEffect(state.chats, state.tab) { if (!state.focusHome) keyboard?.hide() }
}

@Composable
private fun Palette(shell: ShellModel, state: ShellState, graph: AppGraph) {
    val settings = LocalSettings.current
    val copied = rememberCopy()
    val untitled = stringResource(R.string.untitled_thread)
    val context = LocalContext.current
    CommandPalette(
        state.palette,
        viewModel = { PaletteViewModel(graph.repository, settings, graph.daemon, shell.state.value.openThread) },
        onAction = { action ->
            if (action == PaletteAction.Triage) graph.launch { triage.start(shell) } else runPalette(action, shell) { id ->
                val title = graph.repository.shell.value?.activeThreads?.firstOrNull { it.id == id }?.title.orEmpty().ifEmpty { untitled }
                copied(context.getString(R.string.thread_reference, title, id))
            }
        },
        onClose = { shell.setPalette(false) },
    )
}

/** Carries out a row of the palette. */
fun runPalette(action: PaletteAction, shell: ShellModel, copyReference: (threadId: String) -> Unit) {
    when (action) {
        PaletteAction.Compose -> shell.compose()
        is PaletteAction.NewThread -> shell.openDraft(action.projectId)
        PaletteAction.AddProject -> shell.openFromOutside(Route.AddProject)
        PaletteAction.Usage -> shell.select(Tab.Usage)
        is PaletteAction.Settings -> shell.openSettings(action.page)
        is PaletteAction.OpenThread -> shell.openThread(action.threadId)
        PaletteAction.Triage, PaletteAction.GroupByProject -> Unit // Triage needs the machine, its caller starts it; grouping is a setting.
        is PaletteAction.Thread -> {
            val id = shell.state.value.openThread ?: return
            when (action.command) {
                PaletteThreadCommand.Files -> shell.send(ThreadCommand.Files)
                PaletteThreadCommand.Terminal -> shell.send(ThreadCommand.Terminal)
                PaletteThreadCommand.Review -> shell.send(ThreadCommand.Review)
                PaletteThreadCommand.Agents -> shell.openInSheet(Route.ThreadAgents(id))
                PaletteThreadCommand.ShareWithGuest -> shell.openInSheet(Route.GuestShare(id))
                PaletteThreadCommand.ContinueElsewhere -> shell.openInSheet(Route.Handoff(id))
                PaletteThreadCommand.CopyReference -> copyReference(id)
            }
        }
    }
}

/** Back on a tab other than Chats goes to Chats, as Android expects of a start screen. */
@Composable
internal fun BackToChats(shell: ShellModel, tab: Tab, stackEmpty: Boolean) =
    BackHandler(enabled = tab != Tab.Chats && stackEmpty) { shell.select(Tab.Chats) }
