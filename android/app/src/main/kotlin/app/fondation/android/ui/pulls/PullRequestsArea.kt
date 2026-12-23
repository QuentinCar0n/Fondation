package app.fondation.android.ui.pulls

import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.PanelPlaceholder
import app.fondation.android.ui.registry.PanelSurface
import app.fondation.android.ui.registry.Placeholder
import app.fondation.android.ui.shell.Route

/** Pull requests (PR). */
val PullRequestsArea = Area("pulls") {
    screen<Route.PullRequestList> { Placeholder(stringResource(R.string.title_pull_requests), it) }
    screen<Route.PullRequest> { Placeholder(stringResource(R.string.title_pull_request), it) }
    screen<Route.PullRequestFiles> { Placeholder(stringResource(R.string.title_changes), it) }
    screen<Route.PullRequestGuide> { Placeholder(stringResource(R.string.title_review_guide), it) }
    screen<Route.PullRequestAction> { Placeholder(stringResource(R.string.title_pull_request), it) }
    screen<Route.PullRequestFilter> { Placeholder(stringResource(R.string.title_filter), it) }
    screen<Route.ServerBrowser> { Placeholder(stringResource(R.string.title_browser), it) }
    panel(PanelSurface.PullRequest) { PanelPlaceholder(PanelSurface.PullRequest) }
}
