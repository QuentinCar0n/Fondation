package app.fondation.android.ui.home

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.data.AccountState
import app.fondation.android.ui.chats.MenuItem
import app.fondation.android.ui.chats.PagedMenu
import app.fondation.android.ui.components.NO_PROJECT_ID
import app.fondation.android.ui.components.ProjectIcon
import app.fondation.android.ui.components.RoundBarButton
import app.fondation.android.ui.components.Spinner
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.Wordmark
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.pairing.ProfileAvatar
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Dimens
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.tabular
import kotlinx.coroutines.delay
import uniffi.fondation_client_core.CloneBanner
import uniffi.fondation_client_core.ClonePhase
import uniffi.fondation_client_core.HomeChat
import uniffi.fondation_client_core.ProjectView
import uniffi.fondation_client_core.elapsedShortBetween

/** The way to the list: who is signed in, the name of the app, "Chats". Without the name with very large text. */
@Composable
fun LandingButton(account: AccountState, onOpen: () -> Unit) {
    val c = Fondation.colors
    val chats = stringResource(R.string.tab_chats)
    val opens = stringResource(R.string.home_opens_chats)
    val large = LocalDensity.current.fontScale >= 1.6f
    Row(
        Modifier.pressable(onOpen, label = opens).clearAndSetSemantics { contentDescription = chats; onClick(opens) { onOpen(); true } }.heightIn(min = 44.dp),
        Arrangement.spacedBy(8.dp), Alignment.CenterVertically,
    ) {
        AccountPicture(account, 34)
        if (!large) Wordmark(size = 22, ultra = false, decorative = true)
        Row(horizontalArrangement = Arrangement.spacedBy(4.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(chats, style = Type.scaled(16, FontWeight.Medium), color = c.fg.copy(alpha = 0.75f), maxLines = 1)
            Symbol(Sym.Forward, 12, tint = c.fg.copy(alpha = 0.75f))
        }
    }
}

/** The photo or the initials of the account; a person when nobody is signed in. */
@Composable
fun AccountPicture(account: AccountState, size: Int) {
    val c = Fondation.colors
    val ring = Modifier.border(0.5.dp, c.fg.copy(alpha = 0.08f), CircleShape)
    if (account.signedIn && account.overview != null) ProfileAvatar(account, size, ring)
    else Box(Modifier.size(size.dp).background(c.fg.copy(alpha = 0.08f), CircleShape).then(ring), Alignment.Center) { Symbol(Sym.PersonFilled, size * 0.42f, tint = c.fg) }
}

/** Who is signed in, in the header of the list. A person when nobody is: it opens the sign-in. */
@Composable
fun ListAccountButton(account: AccountState, onOpen: () -> Unit) {
    val out = account.loaded && !account.signedIn
    val spoken = if (out) stringResource(R.string.home_signed_out) else stringResource(R.string.home_account, account.name ?: stringResource(R.string.product))
    val hint = stringResource(if (out) R.string.home_opens_sign_in else R.string.home_opens_account)
    if (out || account.overview == null) RoundBarButton(Sym.Account, spoken, onOpen, size = 19)
    else Box(Modifier.size(Dimens.roundButton).pressable(onOpen, label = hint).semantics(mergeDescendants = true) { contentDescription = spoken }, Alignment.Center) { AccountPicture(account, 40) }
}

/** The latest chats over the composer, one line each. */
@Composable
fun RecentChats(chats: List<HomeChat>, onOpen: (String) -> Unit, modifier: Modifier = Modifier) {
    val c = Fondation.colors
    val group = stringResource(R.string.home_recents)
    val needs = stringResource(R.string.home_needs_you)
    val working = stringResource(R.string.home_working)
    val opens = stringResource(R.string.home_opens_chat)
    Column(modifier.fillMaxWidth().semantics { contentDescription = group }) {
        chats.forEach { t ->
            Row(
                Modifier.fillMaxWidth().pressable({ onOpen(t.threadId) }, label = opens)
                    .semantics(mergeDescendants = true) { if (t.needsYou) stateDescription = needs else if (t.working) stateDescription = working }
                    .heightIn(min = 44.dp).padding(horizontal = 26.dp),
                Arrangement.spacedBy(14.dp), Alignment.CenterVertically,
            ) {
                Box(Modifier.size(18.dp), Alignment.Center) {
                    if (t.needsYou || t.working) Box(Modifier.size(8.dp).background(if (t.needsYou) c.warning else c.primary, CircleShape))
                    else Symbol(Sym.Bubble, 14, tint = c.fg.copy(alpha = 0.55f))
                }
                Text(t.title, style = Type.scaled(17), color = c.fg, maxLines = 2, overflow = TextOverflow.Ellipsis)
            }
        }
    }
}

/** One quiet line to the chat that waits for the user, or works. */
@Composable
fun ContinueLine(chat: HomeChat, onOpen: () -> Unit, modifier: Modifier = Modifier) {
    val c = Fondation.colors
    val state = stringResource(if (chat.needsYou) R.string.home_needs_you else R.string.home_working)
    val spoken = stringResource(R.string.home_continue, chat.title)
    var now by remember { mutableLongStateOf(System.currentTimeMillis()) }
    LaunchedEffect(chat.threadId) { while (true) { now = System.currentTimeMillis(); delay(30_000) } }
    Row(
        modifier.fillMaxWidth().pressable(onOpen).clearAndSetSemantics { contentDescription = spoken; stateDescription = state; onClick { onOpen(); true } }
            .heightIn(min = 44.dp).padding(start = 20.dp, end = 28.dp),
        Arrangement.spacedBy(8.dp), Alignment.CenterVertically,
    ) {
        Box(Modifier.size(16.dp), Alignment.Center) { if (chat.needsYou) Box(Modifier.size(7.dp).background(c.warning, CircleShape)) else Spinner(size = 12) }
        Text(chat.title, Modifier.weight(1f, fill = false), style = Type.scaled(15, FontWeight.Medium), color = c.fg, maxLines = 2, overflow = TextOverflow.Ellipsis)
        if (chat.needsYou) Text(state, style = Type.scaled(13), color = c.warning, maxLines = 1)
        else chat.startedAtMs?.let { Text(elapsedShortBetween(it, now), style = Type.scaled(13).tabular(), color = c.muted, maxLines = 1) }
        Spacer(Modifier.weight(0.01f))
        Symbol(Sym.Forward, 12, tint = c.tertiary)
    }
}

/** The projects to choose from: "No project", then each one. */
@Composable
fun projectItems(projects: List<ProjectView>, onPick: (String?) -> Unit): List<MenuItem> {
    val none = stringResource(R.string.no_project)
    return listOf(MenuItem(none, Sym.Tray) { onPick(null) }) + projects.filter { it.id != NO_PROJECT_ID }.map { p -> MenuItem(p.name, Sym.Folder) { onPick(p.id) } }
}

/** The project of the new chat, a round icon in the header of a phone. */
@Composable
fun ProjectButton(project: ProjectView?, projects: List<ProjectView>, onPick: (String?) -> Unit) {
    val c = Fondation.colors
    var open by remember { mutableStateOf(false) }
    val spoken = stringResource(R.string.home_project_named, project?.name ?: stringResource(R.string.no_project))
    val opens = stringResource(R.string.home_opens_projects)
    Box {
        Box(Modifier.size(44.dp).pressable({ open = true }, label = opens).semantics(mergeDescendants = true) { contentDescription = spoken }, Alignment.Center) {
            Box(Modifier.size(36.dp).background(c.fg.copy(alpha = 0.06f), CircleShape), Alignment.Center) {
                if (project == null) Symbol(Sym.Folder, 15, tint = c.fg) else ProjectIcon(project.name, 24.dp, Modifier.clearAndSetSemantics { }, projectId = project.id)
            }
        }
        val items = projectItems(projects, onPick)
        PagedMenu(open, { open = false }) { items }
    }
}

/** The project is being cloned, or that failed: what can be done about it. */
@Composable
fun CloneCard(banner: CloneBanner, onAct: (CloneAct) -> Unit, modifier: Modifier = Modifier) {
    val c = Fondation.colors
    val tint = when (banner.phase) { ClonePhase.CLONING -> null; ClonePhase.FAILED -> c.danger; ClonePhase.CANCELLED -> c.warning }
    val shape = RoundedCornerShape(16.dp)
    Column(
        modifier.fillMaxWidth().background(tint?.copy(alpha = 0.10f) ?: c.card, shape).border(1.dp, tint?.copy(alpha = 0.35f) ?: c.border, shape)
            .semantics { liveRegion = LiveRegionMode.Polite }.padding(horizontal = 14.dp, vertical = 12.dp),
        Arrangement.spacedBy(8.dp),
    ) {
        Row(horizontalArrangement = Arrangement.spacedBy(10.dp), verticalAlignment = Alignment.CenterVertically) {
            if (tint == null) Spinner(size = 16)
            Column(Modifier.weight(1f), Arrangement.spacedBy(2.dp)) {
                Text(banner.title, style = Type.scaled(14, FontWeight.Medium), color = tint ?: c.fg)
                banner.detail?.let { Text(it, style = Type.scaled(12), color = if (tint == null) c.muted else c.danger, maxLines = 3, overflow = TextOverflow.Ellipsis) }
            }
            if (tint == null) SmallCapsule(stringResource(R.string.cancel)) { onAct(CloneAct.Cancel) }
        }
        if (tint != null) Row(Modifier.fillMaxWidth(), Arrangement.spacedBy(8.dp, Alignment.End)) {
            SmallCapsule(stringResource(R.string.home_remove_project)) { onAct(CloneAct.Remove) }
            SmallCapsule(stringResource(R.string.retry)) { onAct(CloneAct.Retry) }
        }
    }
}

@Composable
internal fun SmallCapsule(text: String, enabled: Boolean = true, color: Color = Fondation.colors.fg, onClick: () -> Unit) =
    Box(Modifier.pressable(onClick, enabled = enabled).background(Fondation.colors.fg.copy(alpha = 0.08f), CircleShape).heightIn(min = 32.dp).padding(horizontal = 14.dp), Alignment.Center) {
        Text(text, style = Type.scaled(14, FontWeight.Medium), color = if (enabled) color else Fondation.colors.muted, maxLines = 1)
    }
