package app.fondation.android.ui.components

import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import app.fondation.android.BuildConfig
import app.fondation.android.R
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.FontDesign
import app.fondation.android.ui.theme.LocalMotion
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rgb
import uniffi.fondation_client_core.projectIconStyle

/** "Fondation Ultra" in two tones, where the app presents itself. */
@Composable
fun Wordmark(modifier: Modifier = Modifier, size: Number = 22, ultra: Boolean = true, decorative: Boolean = false) {
    val c = Fondation.colors
    val product = stringResource(R.string.product)
    val suffix = stringResource(R.string.ultra)
    val label = if (ultra) "$product $suffix" else product
    // -0.3 pt at 14 pt, in proportion above.
    val tracking = (-0.3f * maxOf(1f, size.toFloat() / 14f) / size.toFloat()).em
    Text(
        buildAnnotatedString {
            withStyle(SpanStyle(c.panel.textStrong)) { append(product) }
            if (ultra) withStyle(SpanStyle(c.primary)) { append(" $suffix") }
        },
        modifier.clearAndSetSemantics { if (!decorative) contentDescription = label },
        style = Type.scaled(size, FontWeight.SemiBold, tracking = tracking), maxLines = 1, softWrap = false,
    )
}

/** Wordmark with the stage of the build and, in full, the line that says what the app is. */
@Composable
fun BrandMark(modifier: Modifier = Modifier, compact: Boolean = false, stage: String? = if (BuildConfig.DEBUG) "Dev" else null) {
    val c = Fondation.colors
    Column(modifier, Arrangement.spacedBy(6.dp)) {
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
            Wordmark(size = if (compact) 18 else 22)
            stage?.let {
                Text(
                    it.uppercase(), Modifier.background(c.fg.copy(alpha = 0.08f), CircleShape).padding(horizontal = 8.dp, vertical = 4.dp),
                    style = Type.scaled(9, FontWeight.Bold, tracking = (1.1f / 9f).em), color = c.muted,
                )
            }
        }
        if (!compact) Text(stringResource(R.string.brand_line), style = Type.scaled(12, FontWeight.Medium), color = c.muted)
    }
}

/** Title of the chats screens: "Fondation" and "Ultra". It reads as "Fondation, [tab]". */
@Composable
fun BrandTitle(tab: String = stringResource(R.string.threads), modifier: Modifier = Modifier) {
    val c = Fondation.colors
    val product = stringResource(R.string.product)
    Row(
        modifier.clearAndSetSemantics { contentDescription = "$product, $tab"; heading() },
        Arrangement.spacedBy(5.dp), Alignment.CenterVertically,
    ) {
        Text(product, style = Type.scaled(20, FontWeight.Black, tracking = (-0.03f).em), color = c.fg, maxLines = 1, softWrap = false)
        Text(stringResource(R.string.ultra), style = Type.scaled(21, FontWeight.Medium, tracking = (-0.024f).em), color = c.muted, maxLines = 1, softWrap = false)
    }
}

/** The line of the new chat screen. It shrinks while the keyboard is up. The text comes from the core. */
@Composable
fun Greeting(text: String, keyboardUp: Boolean, modifier: Modifier = Modifier) {
    val motion = LocalMotion.current
    val shown = remember { Animatable(if (motion.reduced) 1f else 0f) }
    LaunchedEffect(Unit) { shown.animateTo(1f, tween(500)) }
    val scale by animateFloatAsState(if (keyboardUp) 22f / 34f else 1f, motion.spring(), label = "greeting")
    Text(
        text,
        modifier.fillMaxWidth().padding(horizontal = 32.dp)
            .graphicsLayer {
                alpha = shown.value
                translationY = (1f - shown.value) * 8.dp.toPx()
                scaleX = scale
                scaleY = scale
            }
            .clearAndSetSemantics { contentDescription = text; heading() },
        style = Type.dynamic(34, FontWeight.Light).copy(letterSpacing = (-0.5f / 34f).em),
        color = Fondation.colors.fg, textAlign = TextAlign.Center, maxLines = 2,
    )
}

/** Account in a header: its photo, else its initials, else a person. */
@Composable
fun AccountBubble(modifier: Modifier = Modifier, photo: ImageBitmap? = null, initials: String = "") {
    val c = Fondation.colors
    Box(modifier.size(28.dp).clip(CircleShape), Alignment.Center) {
        when {
            photo != null -> androidx.compose.foundation.Image(photo, null, Modifier.size(28.dp), contentScale = ContentScale.Crop)
            initials.isEmpty() -> Symbol(Sym.Account, 19, tint = c.fg)
            else -> Box(Modifier.size(28.dp).background(c.primary.copy(alpha = 0.9f)), Alignment.Center) {
                Text(initials, style = Type.scaled(12, FontWeight.SemiBold), color = c.onPrimary, maxLines = 1)
            }
        }
    }
}

/** Profile picture of an account, or its initials on a tint of its own. */
@Composable
fun AccountAvatar(initials: String, seed: String, size: Dp, modifier: Modifier = Modifier, photo: ImageBitmap? = null) {
    val label = if (photo == null) stringResource(R.string.profile_initials, initials) else stringResource(R.string.profile_photo)
    val tint = remember(seed) { Color.hsv(seedHash(seed).rem(360u).toFloat(), 0.45f, 0.62f) }
    Box(modifier.size(size).clip(CircleShape).background(tint).clearAndSetSemantics { contentDescription = label }, Alignment.Center) {
        if (photo != null) androidx.compose.foundation.Image(photo, null, Modifier.size(size), contentScale = ContentScale.Crop)
        else Text(initials, style = Type.scaled(maxOf(8f, size.value * 0.38f), FontWeight.SemiBold, FontDesign.Rounded), color = Color.White, maxLines = 1)
    }
}

/** FNV-1a, 32 bits. */
private fun seedHash(seed: String): UInt = seed.encodeToByteArray().fold(2166136261u) { h, b -> (h xor b.toUByte().toUInt()) * 16777619u }

/** Letters of a name on a neutral tile (rows of the palette). */
@Composable
fun MonogramTile(letters: String, modifier: Modifier = Modifier) {
    val c = Fondation.colors
    Box(modifier.size(20.dp).background(c.overlay.copy(alpha = 0.08f), RoundedCornerShape(5.dp)), Alignment.Center) {
        Text(letters, style = Type.scaled(10, FontWeight.Bold), color = c.fg, maxLines = 1)
    }
}

/** Id the daemon gives to the project of the chats without a project. */
const val NO_PROJECT_ID = "prj_no_project"

/**
 * Icon of a project: [image] when the machine found one, else the tile generated from the name, the
 * same on every device. The project of the chats without a project is a dashed square.
 */
@Composable
fun ProjectIcon(name: String, size: Dp, modifier: Modifier = Modifier, projectId: String? = null, image: ImageBitmap? = null) {
    when {
        projectId == NO_PROJECT_ID -> {
            val ink = Fondation.colors.muted
            Box(
                modifier.size(size).drawBehind {
                    val side = this.size.width
                    val inset = side * 0.12f
                    val dash = maxOf(1.5.dp.toPx(), side * 0.13f)
                    drawRoundRect(
                        ink, Offset(inset, inset), Size(side - 2 * inset, side - 2 * inset), CornerRadius(side * 0.2f),
                        Stroke(maxOf(1.dp.toPx(), side * 0.08f), pathEffect = PathEffect.dashPathEffect(floatArrayOf(dash, dash))),
                    )
                },
            )
        }
        image != null -> androidx.compose.foundation.Image(
            image, stringResource(R.string.project_icon, name),
            modifier.size(size).clip(RoundedCornerShape(size * 0.22f)), contentScale = ContentScale.Fit,
        )
        else -> {
            val style = remember(name) { projectIconStyle(name) }
            Box(
                modifier.size(size).clip(RoundedCornerShape(size * 0.24f))
                    .background(Brush.verticalGradient(listOf(rgb(style.top), rgb(style.bottom))))
                    .drawBehind {
                        val w = 1.dp.toPx()
                        drawRoundRect(
                            Color.White.copy(alpha = 0.16f), Offset(w / 2, w / 2), Size(this.size.width - w, this.size.height - w),
                            CornerRadius(this.size.width * 0.24f), Stroke(w),
                        )
                    },
                Alignment.Center,
            ) {
                androidx.compose.material3.Icon(
                    androidx.compose.ui.res.painterResource((Sym.ofSf(style.symbol) ?: Sym.IconCube).res), null,
                    Modifier.size(size * 0.66f), Color.White,
                )
            }
        }
    }
}
