package app.fondation.android.ui.approvals

import android.graphics.BitmapFactory
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.produceState
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.Spinner
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.Tone
import app.fondation.android.ui.components.color
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import kotlin.math.max
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext

/** Only the captures of the cards of the bots are read, never another path an item may carry. */
private val CapturePath = Regex("^/api/bots/[A-Za-z0-9_.-]+/cards/[A-Za-z0-9_.:-]+/preview$")

sealed interface Capture {
    data object Loading : Capture
    data class Shown(val image: ImageBitmap) : Capture
    /** The card is closed: nothing to say. */
    data object Gone : Capture
    data object Unavailable : Capture
}

/** Three tries at most; a refusal (4xx) stops at once. [read] answers the status and the bytes. */
suspend fun loadCapture(path: String, decode: (ByteArray) -> ImageBitmap?, read: suspend (String) -> Pair<Int, ByteArray?>): Capture {
    if (!CapturePath.matches(path)) return Capture.Gone
    var status = 0
    for (attempt in 0..2) {
        if (attempt > 0) delay(600L * attempt)
        val (code, data) = read(path)
        status = code
        if (code == 200) data?.let(decode)?.let { return Capture.Shown(it) }
        if (code in 1..499) break
    }
    return if (status == 0 || status >= 500 || status == 200) Capture.Unavailable else Capture.Gone
}

/** The screen the bot sees, with a ring around what it is about to touch. */
@Composable
fun BotCapture(path: String, target: List<Double>?, requests: ThreadRequests, maxHeight: Int = 200) {
    val c = Fondation.colors
    val capture by produceState<Capture>(Capture.Loading, path) {
        value = loadCapture(path, { BitmapFactory.decodeByteArray(it, 0, it.size)?.asImageBitmap() }) { withContext(Dispatchers.IO) { requests.bytes(it) } }
    }
    val shape = RoundedCornerShape(6.dp)
    when (val shown = capture) {
        Capture.Gone -> Unit
        Capture.Loading -> {
            val label = stringResource(R.string.loading_capture)
            Box(Modifier.heightIn(max = (maxHeight * 0.6f).dp).aspectRatio(1.6f, matchHeightConstraintsFirst = true).background(c.overlay.copy(alpha = 0.06f), shape).semantics { contentDescription = label }, Alignment.Center) { Spinner(size = 16) }
        }
        Capture.Unavailable -> Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
            Symbol(Sym.EyeOff, 11, tint = c.muted)
            Text(stringResource(R.string.capture_unavailable), style = Type.scaled(11), color = c.muted)
        }
        is Capture.Shown -> {
            val ring = Tone.NeedsYou.color()
            val image = shown.image
            Image(
                image, stringResource(R.string.capture_label),
                Modifier.heightIn(max = maxHeight.dp).aspectRatio(image.width.toFloat() / image.height, matchHeightConstraintsFirst = image.height > image.width).clip(shape)
                    .border(1.dp, c.overlay.copy(alpha = 0.12f), shape)
                    .drawWithContent {
                        drawContent()
                        val t = target?.takeIf { it.size == 4 } ?: return@drawWithContent
                        val least = 4.dp.toPx()
                        val w = max((t[2] * size.width).toFloat(), least)
                        val h = max((t[3] * size.height).toFloat(), least)
                        val x = ((t[0] + t[2] / 2) * size.width).toFloat() - w / 2
                        val y = ((t[1] + t[3] / 2) * size.height).toFloat() - h / 2
                        drawRoundRect(ring, Offset(x, y), Size(w, h), CornerRadius(3.dp.toPx()), Stroke(2.dp.toPx()))
                    },
            )
        }
    }
}
