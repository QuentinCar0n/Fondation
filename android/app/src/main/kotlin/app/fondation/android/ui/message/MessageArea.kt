package app.fondation.android.ui.message

import app.fondation.android.ui.message.web.McpAppScreen
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.shell.Route

/** Content of the messages: text, code, pictures, diagrams, pages (MSG). The viewers open over their message, without a route. */
val MessageArea = Area("message") {
    screen<Route.McpApp> { McpAppScreen(it) }
}
