package app.fondation.android.ui.components

import androidx.compose.foundation.layout.size
import androidx.compose.material3.Icon
import androidx.compose.material3.LocalContentColor
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.unit.dp
import app.fondation.android.ui.symbols.Sym

/**
 * A symbol beside text of [size] points. A Material Symbol keeps a margin inside its box, so the
 * box is a quarter larger than the point size of the SF Symbol it stands for. It grows with the
 * text like `Type.scaled`. Give [label] only when no text says the same.
 */
@Composable
fun Symbol(
    sym: Sym,
    size: Number,
    modifier: Modifier = Modifier,
    tint: Color = LocalContentColor.current,
    label: String? = null,
) {
    val scale = LocalDensity.current.fontScale.coerceIn(0.9f, 1.4f)
    Icon(painterResource(sym.res), label, modifier.size((size.toFloat() * 1.25f * scale).dp), tint)
}
