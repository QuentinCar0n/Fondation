package app.fondation.android.ui.message.web

import android.content.Intent
import android.net.Uri
import android.view.ViewGroup
import android.webkit.JavascriptInterface
import android.webkit.WebView
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import app.fondation.android.R
import app.fondation.android.ui.components.FullScreenCover
import app.fondation.android.ui.components.LinkButton
import app.fondation.android.ui.components.SymbolButton
import app.fondation.android.ui.message.media.shareFiles
import app.fondation.android.ui.message.media.sharedFile
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.DataType
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import kotlinx.coroutines.launch

private enum class AppPhase { Shown, Closed, Failed, Left }

/** One running app: its page keeps its state when it moves to the full screen and back. */
@Stable
private class RunningApp {
    var phase by mutableStateOf(AppPhase.Shown)
    var fullScreen by mutableStateOf(false)
    var height by mutableFloatStateOf(320f)
    var ask by mutableStateOf<Pair<McpAsk, (Boolean) -> Unit>?>(null)
    var page by mutableStateOf<WebView?>(null)
}

/** The page of an MCP tool, in the message. [onSend] sends a message of the user in the thread. */
@Composable
fun McpAppFrame(server: String, html: String, modifier: Modifier = Modifier, fill: Boolean = false, onSend: (String) -> Unit) {
    val c = Fondation.colors
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val app = remember(html) { RunningApp() }
    val send by rememberUpdatedState(onSend)
    if (html.isBlank()) { StateText(stringResource(R.string.mcp_app_too_new, server), modifier); return }
    val page = remember(html, app.phase == AppPhase.Shown) {
        if (app.phase != AppPhase.Shown) null else {
            lateinit var view: WebView
            val host = object : McpHost {
                override fun ask(ask: McpAsk, answer: (Boolean) -> Unit) { app.ask?.second?.invoke(false); app.ask = ask to answer }
                override fun send(text: String) = send(text)
                override fun openLink(url: String) { runCatching { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) } }
                override fun saveFiles(files: List<McpFile>) { scope.launch { shareFiles(context, files.mapNotNull { f -> f.data?.let { d -> sharedFile(context, f.name) { it.writeBytes(d) } } }) } }
                override fun display(fullScreen: Boolean) { app.fullScreen = fullScreen }
                override fun teardown() { if (app.fullScreen) app.fullScreen = false else app.phase = AppPhase.Closed }
                override fun height(dp: Float) { app.height = dp.coerceIn(80f, 900f) }
            }
            val bridge = McpBridge(host) { json -> view.evaluateJavascript("window.__mcpHostReply($json)", null) }
            val events = object : PageEvents {
                override fun failed() { app.phase = AppPhase.Failed }
                override fun left(url: String, byUser: Boolean): Boolean { app.phase = AppPhase.Left; return true }
            }
            view = isolatedPage(context) { events }
            // The page speaks on a thread of the web view.
            view.addJavascriptInterface(object { @JavascriptInterface fun postMessage(text: String) { view.post { bridge.fullScreen = app.fullScreen; bridge.receive(text) } } }, "mcpHost")
            view.show(McpBridge.withShim(html))
            view
        }
    }
    DisposableEffect(page) { onDispose { page?.let { (it.parent as? ViewGroup)?.removeView(it); it.destroy() } } }
    val shape = RoundedCornerShape(8.dp)
    val label = stringResource(R.string.mcp_app, server)
    when (app.phase) {
        AppPhase.Left -> StateText(stringResource(R.string.mcp_app_left, server), modifier)
        AppPhase.Failed -> StateText(stringResource(R.string.mcp_app_failed, server), modifier)
        AppPhase.Closed -> Row(modifier.fillMaxWidth().border(1.dp, c.panel.hairline, shape).padding(horizontal = 12.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(stringResource(R.string.mcp_app_closed, server), Modifier.weight(1f), style = Type.scaled(11), color = c.muted)
            LinkButton(stringResource(R.string.show_app), { app.phase = AppPhase.Shown }, size = 11)
        }
        AppPhase.Shown ->
            if (app.fullScreen) Text(stringResource(R.string.mcp_app_full_screen, server), modifier.padding(vertical = 4.dp), style = Type.scaled(11), color = c.muted)
            else if (page != null) Page(page, modifier.fillMaxWidth().then(if (fill) Modifier.fillMaxSize() else Modifier.height(app.height.dp)).clip(shape).border(1.dp, c.panel.hairline, shape).semantics { contentDescription = label })
    }
    if (app.fullScreen && page != null) FullScreenCover({ app.fullScreen = false }) {
        Column(Modifier.fillMaxSize().safeDrawingPadding()) {
            Row(Modifier.fillMaxWidth().padding(horizontal = 12.dp), verticalAlignment = Alignment.CenterVertically) {
                Text(server, Modifier.weight(1f), style = Type.scaled(13), color = c.fg, maxLines = 1, overflow = TextOverflow.Ellipsis)
                SymbolButton(Sym.Close, stringResource(R.string.exit_full_screen), { app.fullScreen = false }, size = 12, box = 40, tint = c.fg)
            }
            HorizontalDivider(color = c.border)
            Page(page, Modifier.fillMaxSize())
        }
    }
    app.ask?.let { (ask, answer) -> AskAlert(server, ask) { ok -> app.ask = null; answer(ok) } }
}

/** The same view moves between the message and the full screen. */
@Composable
private fun Page(page: WebView, modifier: Modifier) = AndroidView({ page.also { (it.parent as? ViewGroup)?.removeView(it) } }, modifier)

@Composable
private fun AskAlert(server: String, ask: McpAsk, onAnswer: (Boolean) -> Unit) {
    val (title, detail, action, cancel) = when (ask) {
        is McpAsk.Tool -> listOf(stringResource(R.string.mcp_run_tool, server, ask.name), ask.arguments, stringResource(R.string.allow), stringResource(R.string.dont_allow))
        is McpAsk.Message -> listOf(stringResource(R.string.mcp_send_message, server), ask.text, stringResource(R.string.allow), stringResource(R.string.dont_allow))
        is McpAsk.Link -> listOf(stringResource(R.string.mcp_open_link, server), ask.url, stringResource(R.string.open), stringResource(R.string.cancel))
        is McpAsk.Files -> listOf(stringResource(R.string.mcp_save_file, server), ask.files.joinToString(", ") { it.name }, stringResource(R.string.save), stringResource(R.string.cancel))
    }
    val c = Fondation.colors
    AlertDialog(
        onDismissRequest = { onAnswer(false) },
        title = { Text(title, style = DataType.headline) },
        text = { Text(detail.take(4_000), Modifier.heightIn(max = 320.dp).verticalScroll(rememberScrollState()), style = DataType.subheadline, color = c.muted) },
        containerColor = c.popover, titleContentColor = c.fg,
        confirmButton = { TextButton({ onAnswer(true) }) { Text(action, color = c.primary) } },
        dismissButton = { TextButton({ onAnswer(false) }) { Text(cancel, color = c.primary) } },
    )
}

@Composable
private fun StateText(text: String, modifier: Modifier) {
    Box(modifier.fillMaxWidth().heightIn(min = 120.dp).border(1.dp, Fondation.colors.panel.hairline, RoundedCornerShape(8.dp)).padding(horizontal = 16.dp), Alignment.Center) {
        Text(text, style = Type.scaled(13), color = Fondation.colors.muted, textAlign = TextAlign.Center)
    }
}
