package app.fondation.android.ui.shell

import androidx.annotation.StringRes
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.NavigationBarItemDefaults
import androidx.compose.material3.NavigationRail
import androidx.compose.material3.NavigationRailItem
import androidx.compose.material3.NavigationRailItemDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.VerticalDivider
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.HapticMoment
import app.fondation.android.ui.theme.LocalMotion
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rememberHaptics

private data class TabLook(@param:StringRes val label: Int, val symbol: Sym, val filled: Sym = symbol)

private val Looks = mapOf(
    Tab.Chats to TabLook(R.string.tab_chats, Sym.Chats, Sym.Chats),
    Tab.PullRequests to TabLook(R.string.tab_pull_requests, Sym.PullRequest),
    Tab.Usage to TabLook(R.string.tab_usage, Sym.Usage),
    Tab.Settings to TabLook(R.string.settings, Sym.Settings),
)

/** Content over the tab bar of the phone. The bar slides away while the content scrolls down. */
@Composable
fun WithTabBar(tabs: List<Tab>, selected: Tab, onSelect: (Tab) -> Unit, modifier: Modifier = Modifier, content: @Composable () -> Unit) {
    var hidden by remember { mutableStateOf(false) }
    var height by remember { mutableStateOf(0) }
    val scroll = remember {
        object : NestedScrollConnection {
            override fun onPostScroll(consumed: Offset, available: Offset, source: NestedScrollSource): Offset {
                if (consumed.y < -8) hidden = true else if (consumed.y > 8 || available.y > 0) hidden = false
                return Offset.Zero
            }
        }
    }
    val away by animateFloatAsState(if (hidden) 1f else 0f, LocalMotion.current.panel(), label = "tab bar")
    // One tab left: a bar with a single choice says nothing.
    val shown = tabs.size > 1
    Box(modifier.fillMaxSize().nestedScroll(scroll)) {
        androidx.compose.runtime.CompositionLocalProvider(LocalTabBarHeight provides if (shown) 80.dp else 0.dp) { content() }
        if (shown) Column(Modifier.align(Alignment.BottomCenter).onSizeChanged { height = it.height }.graphicsLayer { translationY = away * height }) {
            val c = Fondation.colors
            val haptics = rememberHaptics()
            HorizontalDivider(thickness = 0.5.dp, color = c.border)
            NavigationBar(containerColor = c.screen.copy(alpha = 0.97f), tonalElevation = 0.dp) {
                tabs.forEach { tab ->
                    val look = Looks.getValue(tab)
                    NavigationBarItem(
                        tab == selected, { if (tab != selected) haptics.play(HapticMoment.SwitchChoice); onSelect(tab) },
                        icon = { Symbol(if (tab == selected) look.filled else look.symbol, 19) },
                        label = { Text(stringResource(look.label), style = Type.scaled(11, FontWeight.Medium), maxLines = 1) },
                        colors = NavigationBarItemDefaults.colors(
                            selectedIconColor = c.primary, selectedTextColor = c.primary, indicatorColor = c.primarySoft,
                            unselectedIconColor = c.muted, unselectedTextColor = c.muted,
                        ),
                    )
                }
            }
        }
    }
}

/** Room the last row of a page keeps for the tab bar of the phone. */
val LocalTabBarHeight = androidx.compose.runtime.compositionLocalOf { 0.dp }

/** The tabs of a tablet, at the left. Settings stays at the bottom. */
@Composable
fun TabletRail(tabs: List<Tab>, selected: Tab, onSelect: (Tab) -> Unit, modifier: Modifier = Modifier) {
    val c = Fondation.colors
    val haptics = rememberHaptics()
    androidx.compose.foundation.layout.Row(modifier.fillMaxHeight().background(c.panel.sidebar)) {
        NavigationRail(containerColor = c.panel.sidebar) {
            tabs.forEach { tab ->
                if (tab == Tab.Settings) Spacer(Modifier.weight(1f))
                val look = Looks.getValue(tab)
                NavigationRailItem(
                    tab == selected, { if (tab != selected) haptics.play(HapticMoment.SwitchChoice); onSelect(tab) },
                    icon = { Symbol(if (tab == Tab.Chats) Sym.ChatsTab else look.symbol, 19) },
                    label = { Text(stringResource(look.label), Modifier.width(76.dp), style = Type.scaled(11, FontWeight.Medium), textAlign = androidx.compose.ui.text.style.TextAlign.Center) },
                    modifier = Modifier.padding(vertical = 4.dp),
                    colors = NavigationRailItemDefaults.colors(
                        selectedIconColor = c.primary, selectedTextColor = c.primary, indicatorColor = c.primarySoft,
                        unselectedIconColor = c.muted, unselectedTextColor = c.muted,
                    ),
                )
            }
        }
        VerticalDivider(thickness = 0.5.dp, color = c.border)
    }
}
