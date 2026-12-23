package app.fondation.android.ui.attachments

import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.Placeholder
import app.fondation.android.ui.shell.Route

/** Files and pictures of a message (ATT). */
val AttachmentsArea = Area("attachments") {
    screen<Route.AttachmentTray> { Placeholder(stringResource(R.string.title_add_to_message), it) }
    screen<Route.AttachmentPreview> { Placeholder(stringResource(R.string.title_attachment), it) }
    screen<Route.AttachmentDocument> { Placeholder(stringResource(R.string.title_attachment), it) }
    screen<Route.ThreadContext> { Placeholder(stringResource(R.string.title_context), it) }
}
