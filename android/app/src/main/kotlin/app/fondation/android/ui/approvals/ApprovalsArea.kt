package app.fondation.android.ui.approvals

import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.Placeholder
import app.fondation.android.ui.shell.Route

/** Approvals, questions, plans, sign-in requests (APPR). */
val ApprovalsArea = Area("approvals") {
    screen<Route.McpSignIn> { Placeholder(stringResource(R.string.title_sign_in), it) }
    screen<Route.LinkRequest> { Placeholder(stringResource(R.string.title_link_request), it) }
}
