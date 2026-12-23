package app.fondation.android.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type

/** Height of the header line, under the status bar. */
val HeaderHeight: Dp = 56.dp

/** How far below the header the page color reaches fully clear. */
private val FadeTail = 36.dp

/**
 * Buttons the frame adds to the header of the page on screen: the sidebar button of the two column
 * pages, after Back. Empty on a phone.
 */
val LocalHeaderExtras = staticCompositionLocalOf<@Composable RowScope.() -> Unit> { {} }

/**
 * A page with the header every phone screen shares: no bar and no band. The page scrolls under the
 * title and the round buttons and fades into the page color. Pass the given padding to the content
 * of the scroll view, so its first row starts under the header and its last one above the system
 * bar and the keyboard. [bottom] floats over the end of the page (a search field, a composer) and
 * its height is part of the padding. [underHeader] is drawn over the fade, right under the title:
 * the content leaves room for it.
 */
@Composable
fun FondationPage(
    modifier: Modifier = Modifier,
    title: (@Composable RowScope.() -> Unit)? = null,
    onBack: (() -> Unit)? = null,
    leading: @Composable RowScope.() -> Unit = {},
    actions: @Composable RowScope.() -> Unit = {},
    underHeader: @Composable () -> Unit = {},
    bottom: (@Composable BoxScope.() -> Unit)? = null,
    content: @Composable BoxScope.(PaddingValues) -> Unit,
) {
    val insets = WindowInsets.safeDrawing.asPaddingValues()
    val top = insets.calculateTopPadding()
    androidx.compose.ui.layout.SubcomposeLayout(modifier.fillMaxSize().background(Fondation.colors.screen)) { constraints ->
        val loose = constraints.copy(minHeight = 0)
        val dock = bottom?.let {
            subcompose("bottom") {
                Box(Modifier.fillMaxWidth().windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Bottom + WindowInsetsSides.Horizontal)), content = it)
            }.map { m -> m.measure(loose) }
        }.orEmpty()
        val dockHeight = dock.maxOfOrNull { it.height } ?: 0
        val padding = PaddingValues(
            start = insets.calculateLeftPadding(layoutDirection), end = insets.calculateRightPadding(layoutDirection),
            top = top + HeaderHeight,
            bottom = if (dock.isEmpty()) insets.calculateBottomPadding() else dockHeight.toDp(),
        )
        val body = subcompose("body") { Box(Modifier.fillMaxSize()) { content(padding) } }.map { it.measure(constraints) }
        val header = subcompose("header") {
            HeaderFade(top + HeaderHeight)
            Row(
                Modifier.fillMaxWidth().windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Top + WindowInsetsSides.Horizontal))
                    .heightIn(min = HeaderHeight).padding(horizontal = 12.dp, vertical = 6.dp),
                horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically,
            ) {
                onBack?.let { RoundBarButton(Sym.Back, stringResource(R.string.back), it) }
                LocalHeaderExtras.current(this)
                leading()
                Row(Modifier.weight(1f), verticalAlignment = Alignment.CenterVertically) { title?.invoke(this) }
                actions()
            }
            Box(Modifier.fillMaxWidth().padding(top = top + HeaderHeight)) { underHeader() }
        }.map { it.measure(loose) }
        layout(constraints.maxWidth, constraints.maxHeight) {
            body.forEach { it.place(0, 0) }
            header.forEach { it.place(0, 0) }
            dock.forEach { it.place(0, constraints.maxHeight - it.height) }
        }
    }
}

/** The gradient of the page color under the header. Not touchable, silent for TalkBack. */
@Composable
fun HeaderFade(barBottom: Dp, modifier: Modifier = Modifier) {
    val page = Fondation.colors.screen
    val height = barBottom + FadeTail
    val end = barBottom / height
    Box(
        modifier.fillMaxWidth().height(height).clearAndSetSemantics {}.background(
            Brush.verticalGradient(
                0f to page,
                end * 0.55f to page.copy(alpha = 0.94f),
                end to page.copy(alpha = 0.78f),
                end + (1 - end) * 0.5f to page.copy(alpha = 0.3f),
                // Clear a little before the edge: the last row of pixels must not draw a line.
                0.97f to page.copy(alpha = 0f),
            ),
        ),
    )
}

/** Title of a page: one line, a heading for TalkBack. */
@Composable
fun PageTitle(text: String, modifier: Modifier = Modifier, size: Number = 17, weight: FontWeight = FontWeight.SemiBold) {
    Text(
        text, modifier.semantics { heading() }, style = Type.heading(size, weight), color = Fondation.colors.fg,
        maxLines = 1, overflow = TextOverflow.Ellipsis,
    )
}
