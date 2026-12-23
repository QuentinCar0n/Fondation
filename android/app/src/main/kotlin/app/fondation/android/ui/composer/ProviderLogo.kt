package app.fondation.android.ui.composer

import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ColorFilter
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.FontDesign
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rgb
import kotlin.math.max
import uniffi.fondation_client_core.ProviderBrand
import uniffi.fondation_client_core.ProviderBrands
import uniffi.fondation_client_core.providerColor
import uniffi.fondation_client_core.providerForeground
import uniffi.fondation_client_core.providerMarkInitials

/** How the user marked an account, to tell it from the others of the same provider. */
data class AccountMark(val instanceId: String, val label: String, val driver: String, val accent: String? = null, val badge: String? = null, val design: String? = null, val bold: Boolean = false) {
    val fontDesign: FontDesign get() = when (design) { "rounded" -> FontDesign.Rounded; "serif" -> FontDesign.Serif; "monospaced" -> FontDesign.Monospaced; else -> FontDesign.Default }
}

/** The brands of the accounts of the machine, so that a renamed account keeps its logo. */
val KnownBrands: ProviderBrands by lazy { ProviderBrands() }

/** The mark of a provider: its own drawing, that of ACP, else its initials. Never read aloud: a name stands beside it. */
@Composable
fun ProviderLogo(provider: String, size: Number, hint: String? = null) {
    val c = Fondation.colors
    val brand = remember(provider, hint) { KnownBrands.resolve(listOf(provider, hint)) ?: ProviderBrand.CODEX.takeIf { "gpt" in provider.lowercase() } }
    val side = Modifier.size(size.toFloat().dp).clearAndSetSemantics {}
    val (drawing, tint) = when (brand) {
        ProviderBrand.CLAUDE -> R.drawable.brand_claude to null
        ProviderBrand.CODEX -> R.drawable.brand_openai to c.fg
        ProviderBrand.ANTIGRAVITY -> R.drawable.brand_antigravity to null
        ProviderBrand.OPENCODE -> R.drawable.brand_opencode to c.fg
        ProviderBrand.GEMINI -> R.drawable.brand_gemini to null
        ProviderBrand.KIRO -> R.drawable.brand_kiro to null
        ProviderBrand.PI -> R.drawable.brand_pi to null
        else -> provider.lowercase().let { if ("acp" in it || "replay" in it) R.drawable.brand_acp to (if (c.dark) rgb(0xE5E5E5) else rgb(0x171717)) else 0 to null }
    }
    if (drawing != 0) Image(painterResource(drawing), null, side, colorFilter = tint?.let { ColorFilter.tint(it) }) else Initials(hint ?: provider, size.toFloat(), side)
}

@Composable
private fun Initials(label: String, size: Float, modifier: Modifier) {
    val c = Fondation.colors
    val text = remember(label) { providerMarkInitials(label) }.let { if (size < 14) it.take(1) else it }
    val shape = RoundedCornerShape((size * 0.26f).dp)
    Box(modifier.background(c.overlay.copy(alpha = 0.08f), shape).border(0.5.dp, c.overlay.copy(alpha = 0.14f), shape), Alignment.Center) {
        Text(text, style = Type.scaled(size * if (text.length > 1) 0.42f else 0.56f, FontWeight.SemiBold, FontDesign.Rounded), color = c.fg.copy(alpha = 0.7f), maxLines = 1)
    }
}

/** The logo with the colored badge of its account, when the account has a color. */
@Composable
fun AccountLogo(provider: String, mark: AccountMark?, size: Number, modifier: Modifier = Modifier) = Box(modifier) {
    ProviderLogo(provider, size, mark?.instanceId)
    val color = mark?.accent?.let { providerColor(it) }
    if (mark != null && color != null) {
        val side = max(9f, size.toFloat() * 0.62f)
        val text = mark.badge?.ifBlank { null }?.take(3) ?: providerMarkInitials(mark.label)
        Box(
            Modifier.align(Alignment.BottomEnd).offset((side * 0.3f).dp, (side * 0.3f).dp).height(side.dp).defaultMinSize(side.dp).background(rgb(color), CircleShape)
                .border(0.5.dp, Color.Black.copy(alpha = 0.18f), CircleShape).padding(horizontal = (side * 0.22f).dp).clearAndSetSemantics {},
            Alignment.Center,
        ) { Text(text, style = Type.scaled(side * 0.62f, if (mark.bold) FontWeight.ExtraBold else FontWeight.SemiBold, mark.fontDesign), color = rgb(providerForeground(mark.accent)), maxLines = 1) }
    }
}

/** The logo of the account of a thread or of a sub-agent, from its id. */
@Composable
fun InstanceLogo(instanceId: String, marks: Map<String, AccountMark>, size: Number = 16) {
    val mark = marks[instanceId]
    AccountLogo(if (mark?.driver == "claude") "claude" else mark?.label ?: instanceId, mark, size)
}
