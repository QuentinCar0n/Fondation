package app.fondation.android.ui.issues

import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.Placeholder
import app.fondation.android.ui.shell.Route

/** Issues (ISS). */
val IssuesArea = Area("issues") {
    screen<Route.IssueList> { Placeholder(stringResource(R.string.title_issues), it) }
    screen<Route.Issue> { Placeholder(stringResource(R.string.title_issue), it) }
    screen<Route.IssueEdit> { Placeholder(stringResource(R.string.title_edit_issue), it) }
    screen<Route.IssueFilter> { Placeholder(stringResource(R.string.title_filter), it) }
}
