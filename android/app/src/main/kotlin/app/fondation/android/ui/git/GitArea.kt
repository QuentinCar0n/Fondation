package app.fondation.android.ui.git

import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.PanelPlaceholder
import app.fondation.android.ui.registry.PanelSurface
import app.fondation.android.ui.registry.Placeholder
import app.fondation.android.ui.shell.Route

/** Branches, commits, review, linked pull requests (GIT). */
val GitArea = Area("git") {
    screen<Route.GitOverview> { Placeholder(stringResource(R.string.title_git), it) }
    screen<Route.GitBranches> { Placeholder(stringResource(R.string.title_branches_and_worktrees), it) }
    screen<Route.GitCommit> { Placeholder(stringResource(R.string.title_commit), it) }
    screen<Route.GitConfirm> { Placeholder(stringResource(R.string.title_confirm), it) }
    screen<Route.GitConflict> { Placeholder(stringResource(R.string.title_conflict), it) }
    screen<Route.Review> { Placeholder(stringResource(R.string.title_review_changes), it) }
    screen<Route.ThreadPullRequests> { Placeholder(stringResource(R.string.title_linked_pull_requests), it) }
    panel(PanelSurface.Changes) { PanelPlaceholder(PanelSurface.Changes) }
}
