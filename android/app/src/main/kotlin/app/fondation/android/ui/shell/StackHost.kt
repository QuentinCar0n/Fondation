package app.fondation.android.ui.shell

import androidx.compose.animation.EnterTransition
import androidx.compose.animation.ExitTransition
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.remember
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.viewmodel.navigation3.rememberViewModelStoreNavEntryDecorator
import androidx.navigation3.runtime.NavEntry
import androidx.navigation3.runtime.rememberSaveableStateHolderNavEntryDecorator
import androidx.navigation3.ui.NavDisplay
import app.fondation.android.AppGraph
import app.fondation.android.R
import app.fondation.android.ui.registry.LocalAreas
import app.fondation.android.ui.registry.ScreenScope
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.LocalMotion

val LocalNavigator = staticCompositionLocalOf<Navigator> { error("no Navigator") }
val LocalGraph = staticCompositionLocalOf<AppGraph> { error("no AppGraph") }

/** Draws a route with the screen its area registered, else the "Route not found" screen. */
@Composable
fun RouteContent(route: Route, navigator: Navigator) {
    val areas = LocalAreas.current
    val graph = LocalGraph.current
    val scope = remember(navigator, graph) { ScreenScope(navigator, graph) }
    CompositionLocalProvider(LocalNavigator provides navigator) {
        RenderGuard("screen", stringResource(R.string.screen_failed)) {
            Box(Modifier.fillMaxSize().background(Fondation.colors.screen)) {
                val screen = areas.screen(route)
                if (screen != null) screen(scope, route) else scope.NotFoundScreen()
            }
        }
    }
}

/**
 * A stack of routes: each page keeps its state and its view models while it is on the stack, and
 * Back (gesture, button, predictive) goes through [onBack]. [root] draws the first page.
 */
@Composable
fun StackHost(root: Route, stack: List<Route>, navigator: Navigator, onBack: () -> Unit, modifier: Modifier = Modifier, rootContent: (@Composable () -> Unit)? = null) {
    val motion = LocalMotion.current
    fun enter(fromEnd: Boolean): EnterTransition =
        if (motion.reduced) fadeIn(motion.fade()) else slideInHorizontally(motion.panel()) { if (fromEnd) it else -it / 4 } + fadeIn(tween(120))
    fun exit(toEnd: Boolean): ExitTransition =
        if (motion.reduced) fadeOut(motion.fade()) else slideOutHorizontally(motion.panel()) { if (toEnd) it else -it / 4 } + fadeOut(tween(160))
    NavDisplay(
        backStack = remember(root, stack) { numbered(listOf(root) + stack) },
        modifier = modifier,
        onBack = onBack,
        entryDecorators = listOf(rememberSaveableStateHolderNavEntryDecorator(), rememberViewModelStoreNavEntryDecorator()),
        transitionSpec = { enter(true) togetherWith exit(false) },
        popTransitionSpec = { enter(false) togetherWith exit(true) },
        predictivePopTransitionSpec = { enter(false) togetherWith exit(true) },
        entryProvider = { step ->
            NavEntry(step, contentKey = step.key) {
                if (rootContent != null && step.route == root) rootContent() else RouteContent(step.route, navigator)
            }
        },
    )
}

/** A route and its place among the equal ones of the stack: the same page twice has two states. */
private data class Step(val route: Route, val nth: Int) { val key = "$route#$nth" }

private fun numbered(routes: List<Route>): List<Step> {
    val seen = HashMap<Route, Int>()
    return routes.map { Step(it, seen.merge(it, 1, Int::plus)!!) }
}
