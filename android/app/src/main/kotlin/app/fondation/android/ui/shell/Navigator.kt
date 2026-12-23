package app.fondation.android.ui.shell

import androidx.compose.runtime.staticCompositionLocalOf

/** What a screen may do to the navigation. Each stack and each sheet gives its own. */
interface Navigator {
    /** Pushes the route where this screen is, or shows it as the sheet or cover it is. */
    fun open(route: Route)
    /** Tablet: shows the page alone in the detail column. On a phone, the same as [open]. */
    fun openDetail(route: Route) = open(route)
    fun replace(route: Route)
    fun back()
    /** Opens a chat, wherever this screen is. */
    fun openThread(threadId: String)
    val shell: ShellModel
}

class StackNavigator(override val shell: ShellModel, private val stack: StackId, private val columns: Boolean = false) : Navigator {
    override fun open(route: Route) = shell.open(route, stack)
    override fun openDetail(route: Route) = if (columns) shell.openAlone(route, stack) else shell.open(route, stack)
    override fun replace(route: Route) = shell.replace(route, stack)
    override fun back() = shell.back(stack)
    override fun openThread(threadId: String) = shell.openThread(threadId)
}

/** In a sheet: pages stack inside it, Back closes it after the first one. */
class SheetNavigator(override val shell: ShellModel) : Navigator {
    override fun open(route: Route) = shell.openInSheet(route)
    override fun replace(route: Route) { shell.backInSheet(); shell.openInSheet(route) }
    override fun back() = shell.backInSheet()
    override fun openThread(threadId: String) = shell.openThread(threadId)
}

val LocalShell = staticCompositionLocalOf<ShellModel> { error("no ShellModel") }

/** True on tablets and unfolded foldables: lists and details sit side by side. */
val LocalTablet = staticCompositionLocalOf { false }
