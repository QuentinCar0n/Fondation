package app.fondation.android.ui.message

import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.Placeholder
import app.fondation.android.ui.shell.Route

/** Content of the messages: text, code, pictures, diagrams (MSG). */
val MessageArea = Area("message") {
    screen<Route.ImageViewer> { Placeholder(stringResource(R.string.title_image), it) }
    screen<Route.DiagramViewer> { Placeholder(stringResource(R.string.title_diagram), it) }
    screen<Route.HtmlViewer> { Placeholder(stringResource(R.string.title_visual), it) }
    screen<Route.VideoPlayer> { Placeholder(stringResource(R.string.title_video), it) }
    screen<Route.Quote> { Placeholder(stringResource(R.string.title_quote), it) }
    screen<Route.QuoteSource> { Placeholder(stringResource(R.string.title_choose_quote_source), it) }
}
