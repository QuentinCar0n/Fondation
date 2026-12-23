package app.fondation.android.ui.message.media

import android.media.MediaPlayer
import android.text.format.Formatter
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.data.MediaException
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.message.markdown.MessageColors
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.tabular
import java.io.File
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import uniffi.fondation_client_core.MarkdownMediaCandidate

/** The player of one sound. It stops when its card leaves the screen. */
@Stable
private class SoundPlayer(private val scope: CoroutineScope, private val file: suspend () -> File) {
    var playing by mutableStateOf(false)
    var busy by mutableStateOf(false)
    var failed by mutableStateOf(false)
    var at by mutableIntStateOf(0)
    var total by mutableStateOf<Int?>(null)
    private var player: MediaPlayer? = null

    fun toggle() {
        val p = player
        when {
            playing -> { p?.pause(); playing = false }
            p != null && !failed -> { p.start(); playing = true }
            !busy -> start()
        }
    }

    private fun start() {
        release()
        failed = false
        busy = true
        scope.launch {
            // Twenty seconds to be ready, as on the iPhone.
            val sound = withTimeoutOrNull(20_000) { try { file() } catch (_: MediaException) { null } }
            val made = sound?.let { runCatching { MediaPlayer().apply { setDataSource(it.path); prepare() } }.getOrNull() }
            busy = false
            if (made == null) { failed = true; return@launch }
            player = made
            total = made.duration.takeIf { it > 0 }
            made.setOnCompletionListener { playing = false; at = 0; it.seekTo(0) }
            made.start()
            playing = true
        }
    }

    fun tick() { player?.takeIf { playing }?.let { at = it.currentPosition } }
    fun release() { playing = false; at = 0; player?.release(); player = null }
}

private fun stamp(ms: Int) = "%d:%02d".format(ms / 60_000, ms / 1_000 % 60)

@Composable
internal fun AudioPreview(url: String, candidate: MarkdownMediaCandidate, alt: String) {
    val c = Fondation.colors
    val ink = MessageColors.current.ink
    val file = rememberMediaFile(candidate.source)
    val scope = rememberCoroutineScope()
    val sound = remember(url) { SoundPlayer(scope, file) }
    DisposableEffect(sound) { onDispose { sound.release() } }
    LaunchedEffect(sound.playing) { while (sound.playing) { sound.tick(); delay(250) } }
    val word = stringResource(R.string.audio)
    val name = mediaName(url).ifEmpty { alt.ifEmpty { word } }
    val context = LocalContext.current
    val size by produceState<Long?>(null, url) { value = try { file().length() } catch (_: MediaException) { null } }
    val open = rememberMediaOpen(url, candidate.source)
    val shape = RoundedCornerShape(12.dp)
    val tile = RoundedCornerShape(8.dp)
    Column(Modifier.widthIn(max = MediaWidth).fillMaxWidth().background(ink.copy(alpha = 0.03f), shape).border(1.dp, ink.copy(alpha = 0.1f), shape)) {
        val label = stringResource(R.string.open_named, name)
        Row(
            Modifier.fillMaxWidth().heightIn(min = 72.dp).pressable({ sound.release(); open() }).semantics { contentDescription = label }.padding(12.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
        ) {
            Box(Modifier.size(40.dp, 48.dp).background(ink.copy(alpha = 0.06f), tile), Alignment.Center) { Symbol(Sym.Waveform, 18, tint = c.muted) }
            Column(Modifier.weight(1f), Arrangement.spacedBy(4.dp)) {
                Text(name, style = Type.scaled(14, FontWeight.Medium), color = c.fg, maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text(size?.let { "$word · ${Formatter.formatShortFileSize(context, it)}" } ?: word, style = Type.scaled(12), color = c.muted, maxLines = 1)
            }
            Symbol(Sym.Forward, 12, tint = c.muted)
        }
        Row(Modifier.fillMaxWidth().padding(start = 12.dp, end = 12.dp, bottom = 8.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
            val action = stringResource(if (sound.playing) R.string.pause_audio else if (sound.failed) R.string.retry_audio else R.string.play_audio)
            Box(Modifier.size(44.dp).pressable(sound::toggle).background(ink.copy(alpha = 0.06f), tile).semantics { contentDescription = action }, Alignment.Center) {
                Symbol(if (sound.playing) Sym.Pause else Sym.Play, 18, tint = c.fg)
            }
            Column(Modifier.weight(1f), Arrangement.spacedBy(8.dp)) {
                val total = sound.total
                val spoken = stringResource(R.string.progress)
                val state = stringResource(R.string.seconds_of, sound.at / 1000, (total ?: 0) / 1000)
                Box(Modifier.fillMaxWidth().height(4.dp).background(ink.copy(alpha = 0.08f), CircleShape).semantics { contentDescription = spoken; stateDescription = state }) {
                    if (total != null) Box(Modifier.fillMaxWidth((sound.at.toFloat() / total).coerceIn(0f, 1f)).height(4.dp).background(c.muted, CircleShape))
                }
                Text(
                    when { sound.failed -> stringResource(R.string.audio_unavailable); sound.busy -> stringResource(R.string.loading_ellipsis); else -> "${stamp(sound.at)} / ${total?.let(::stamp) ?: "--:--"}" },
                    style = Type.scaled(12).tabular(), color = c.muted, maxLines = 1,
                )
            }
        }
    }
}
