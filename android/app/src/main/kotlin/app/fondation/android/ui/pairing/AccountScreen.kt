package app.fondation.android.ui.pairing

import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.text.format.DateFormat
import android.text.format.DateUtils
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Text
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.R
import app.fondation.android.data.AccountRepository
import app.fondation.android.data.AccountState
import app.fondation.android.data.rememberSetting
import app.fondation.android.ui.chats.MenuItem
import app.fondation.android.ui.chats.PagedMenu
import app.fondation.android.ui.components.AlertButton
import app.fondation.android.ui.components.FondationAlert
import app.fondation.android.ui.components.FondationPage
import app.fondation.android.ui.components.FormField
import app.fondation.android.ui.components.GroupedCard
import app.fondation.android.ui.components.InlineNotice
import app.fondation.android.ui.components.LinkButton
import app.fondation.android.ui.components.ListRow
import app.fondation.android.ui.components.PageTitle
import app.fondation.android.ui.components.RowSeparator
import app.fondation.android.ui.components.Spinner
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.SymbolButton
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.shell.Navigator
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.FontDesign
import app.fondation.android.ui.theme.HapticLevel
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rememberHaptics
import app.fondation.android.ui.theme.tabular
import java.util.Date
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.AccountDevice
import uniffi.fondation_client_core.AccountHost
import uniffi.fondation_client_core.AccountIdentity
import uniffi.fondation_client_core.AccountMachine
import uniffi.fondation_client_core.AccountOverview
import uniffi.fondation_client_core.MachineDate
import uniffi.fondation_client_core.MachineKind
import uniffi.fondation_client_core.MachineLink
import uniffi.fondation_client_core.accountHostSpacesLeft
import uniffi.fondation_client_core.accountMachineList
import uniffi.fondation_client_core.isAdvancedMode

/** Sign-in, wait for approval or profile: the page follows the account. [onConnect] opens a machine of the account. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun AccountScreen(account: AccountRepository, navigator: Navigator, links: Map<String, MachineLink>, onBack: (() -> Unit)?, onConnect: (AccountHost) -> Unit) {
    val state by account.state.collectAsStateWithLifecycle()
    val scope = rememberCoroutineScope()
    var refreshing by remember { mutableStateOf(false) }
    LaunchedEffect(account) { account.reload() }
    FondationPage(onBack = onBack, title = { PageTitle(stringResource(R.string.title_fondation_account)) }) { padding ->
        PullToRefreshBox(refreshing, { scope.launch { refreshing = true; account.reload(); refreshing = false } }, Modifier.fillMaxSize()) {
            Box(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(padding), Alignment.TopCenter) {
                Column(Modifier.widthIn(max = 640.dp).fillMaxWidth().padding(start = 16.dp, end = 16.dp, top = 12.dp, bottom = 36.dp), Arrangement.spacedBy(20.dp)) {
                    val overview = state.overview
                    when {
                        !state.loaded -> Box(Modifier.fillMaxWidth().padding(48.dp), Alignment.Center) { Spinner() }
                        state.block != null -> UnavailablePage(state, account)
                        !state.signedIn -> SignInPage(state, account)
                        overview != null && overview.profile.approved -> ProfilePage(state, overview, account, navigator, links, onConnect)
                        else -> WaitingPage(state, account)
                    }
                }
            }
        }
    }
}

@Composable
private fun ErrorLine(state: AccountState) = state.error?.let {
    Text(it, Modifier.padding(horizontal = 16.dp).semantics { liveRegion = LiveRegionMode.Assertive }, style = Type.dynamic(13), color = Fondation.colors.danger)
}

/** A titled card, its footer, and something at the end of its title. */
@Composable
fun Section(title: String, footer: String? = null, trailing: @Composable () -> Unit = {}, content: @Composable ColumnScope.() -> Unit) = Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
    val c = Fondation.colors
    Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp), Arrangement.SpaceBetween, Alignment.CenterVertically) {
        Text(title, style = Type.scaled(15, FontWeight.SemiBold), color = c.muted)
        trailing()
    }
    GroupedCard(content = content)
    footer?.let { Text(it, Modifier.padding(horizontal = 16.dp), style = Type.dynamic(13), color = c.muted) }
}

/** Full width text button of a card. */
@Composable
internal fun TextRow(text: String, enabled: Boolean = true, onClick: () -> Unit) = LinkButton(text, onClick, Modifier.fillMaxWidth().heightIn(min = 48.dp), size = 16, weight = FontWeight.Medium, enabled = enabled)

/** The sign-in is there but the phone cannot read it: who it was, dimmed, and what to do. */
@Composable
private fun UnavailablePage(state: AccountState, account: AccountRepository) {
    val c = Fondation.colors
    val block = state.block ?: return
    val scope = rememberCoroutineScope()
    var checking by remember { mutableStateOf(false) }
    var asking by remember { mutableStateOf(false) }
    state.overview?.profile?.let { p ->
        Row(Modifier.padding(horizontal = 16.dp).alpha(0.5f).semantics(mergeDescendants = true) {}, Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
            ProfileAvatar(state, 44)
            Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(p.displayName.ifEmpty { p.email }, style = Type.scaled(17, FontWeight.SemiBold), color = c.fg)
                if (p.displayName.isNotEmpty() && p.email.isNotEmpty()) Text(p.email, style = Type.dynamic(13), color = c.muted)
            }
        }
    }
    Section(block.title, block.explanation) {
        TextRow(stringResource(if (checking) R.string.account_checking else R.string.try_again), !checking) { scope.launch { checking = true; account.reload(); checking = false } }
        if (block.allowsStartOver) {
            RowSeparator(inset = 0)
            TextRow(stringResource(R.string.account_start_over)) { asking = true }
        }
    }
    if (asking) FondationAlert(
        stringResource(R.string.account_start_over_title), stringResource(R.string.account_start_over_detail), { asking = false },
        listOf(AlertButton(stringResource(R.string.account_start_over), destructive = true) { account.launch { startOver() } }), stringResource(R.string.cancel),
    )
}

/** Also the content of the Sign in sheet. */
@Composable
fun SignInPage(state: AccountState, account: AccountRepository) {
    val c = Fondation.colors
    val context = LocalContext.current
    var email by rememberSaveable { mutableStateOf("") }
    var code by rememberSaveable { mutableStateOf("") }
    val digits = code.filter(Char::isDigit)
    Text(stringResource(R.string.account_headline), Modifier.padding(horizontal = 16.dp), style = Type.scaled(22, FontWeight.SemiBold), color = c.fg)
    ErrorLine(state)
    Section(stringResource(R.string.account_email), stringResource(R.string.account_email_footer)) {
        val sentTo = state.codeSentTo
        if (sentTo == null) {
            Box(Modifier.padding(horizontal = 16.dp, vertical = 12.dp)) {
                FormField(email, { email = it }, stringResource(R.string.account_email_address), placeholder = stringResource(R.string.account_email_hint), keyboard = KeyboardOptions(keyboardType = KeyboardType.Email, autoCorrectEnabled = false))
            }
            RowSeparator(inset = 0)
            TextRow(stringResource(R.string.account_continue_email), "@" in email && !state.busy) { account.launch { sendCode(email) } }
        } else {
            Column(Modifier.padding(horizontal = 16.dp, vertical = 12.dp), Arrangement.spacedBy(10.dp)) {
                Text(stringResource(R.string.account_code_sent, sentTo), style = Type.dynamic(13), color = c.muted)
                FormField(code, { t -> code = t.filter(Char::isDigit).take(8) }, stringResource(R.string.account_code), placeholder = stringResource(R.string.account_code_hint), keyboard = KeyboardOptions(keyboardType = KeyboardType.Number))
            }
            RowSeparator(inset = 0)
            TextRow(stringResource(R.string.account_sign_in), digits.length == 8 && !state.busy) { account.launch { signInWithCode(digits) }; code = "" }
            RowSeparator(inset = 0)
            TextRow(stringResource(R.string.account_another_address)) { account.useAnotherAddress(); code = "" }
        }
    }
    if (state.providers.github) Section(stringResource(R.string.account_other_methods), stringResource(R.string.account_keys_footer)) {
        ListRow(stringResource(R.string.account_github), symbol = Sym.Code, enabled = !state.busy, onClick = {
            account.launch { githubPage()?.let { url -> runCatching { context.startActivity(browserIntent(url)) } } }
        })
    }
    if (state.busy) Box(Modifier.fillMaxWidth(), Alignment.Center) { Spinner() }
}

/** The page over the app when the browser can (a custom tab), else in the browser. */
private fun browserIntent(url: String) = Intent(Intent.ACTION_VIEW, Uri.parse(url)).putExtras(Bundle().apply { putBinder("android.support.customtabs.extra.SESSION", null) }).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)

@Composable
private fun WaitingPage(state: AccountState, account: AccountRepository) {
    // The loop of the app does it every 3 s; this one is for the page opened before it starts.
    LaunchedEffect(Unit) { while (true) { delay(4_000); account.reload(quiet = true) } }
    ErrorLine(state)
    Section(stringResource(R.string.account_waiting), stringResource(R.string.account_waiting_footer)) {
        val code = state.overview?.profile?.approvalCode
        Box(Modifier.padding(horizontal = 16.dp, vertical = 12.dp)) {
            if (code == null) Spinner() else Text(code, Modifier.semantics { contentDescription = code.toList().joinToString(" ") }, style = Type.scaled(28, FontWeight.SemiBold, FontDesign.Monospaced), color = Fondation.colors.fg)
        }
        RowSeparator(inset = 0)
        TextRow(stringResource(R.string.account_check_again), !state.busy) { account.launch { reload() } }
        RowSeparator(inset = 0)
        TextRow(stringResource(R.string.account_sign_out)) { account.launch { signOut() } }
    }
    InlineNotice(stringResource(R.string.account_waiting_info))
}

@Composable
private fun ProfilePage(state: AccountState, o: AccountOverview, account: AccountRepository, navigator: Navigator, links: Map<String, MachineLink>, onConnect: (AccountHost) -> Unit) {
    val c = Fondation.colors
    var deregistering by remember { mutableStateOf<AccountHost?>(null) }
    var revoking by remember { mutableStateOf<AccountDevice?>(null) }
    val advanced = rememberSetting { isAdvancedMode(this.state) }
    val cancel = stringResource(R.string.cancel)
    ErrorLine(state)
    ProfileHeader(state, o, account)
    Section(stringResource(R.string.account_methods)) {
        o.profile.identities.forEachIndexed { i, id ->
            if (i > 0) RowSeparator(inset = 56)
            Method(id, o.profile.email)
        }
    }
    if (advanced && (o.requests.isNotEmpty() || state.awaiting.isNotEmpty())) Requests(state, o, account)
    state.notice?.let { Text(it, Modifier.pressable(account::noticeSeen).padding(horizontal = 16.dp), style = Type.dynamic(13), color = c.muted) }
    val used = o.hostsUsed?.toInt() ?: o.hosts.size
    val limit = o.hostLimit?.toInt()
    Section(stringResource(R.string.title_computers), trailing = {
        if (limit != null) {
            val spoken = stringResource(R.string.account_spaces_spoken, used, limit)
            Text(stringResource(R.string.account_spaces, used, limit), Modifier.semantics { contentDescription = spoken }, style = Type.dynamic(12).tabular(), color = if (used >= limit) c.warning else c.muted)
        }
    }) {
        o.hostsError?.let {
            ListRow(stringResource(R.string.account_machines_failed), detail = it, symbol = Sym.Warning, trailing = { LinkButton(stringResource(R.string.retry), { account.launch { reload() } }) })
            RowSeparator(inset = 56)
        }
        remember(o, links) { accountMachineList(o, links) }.forEach { m ->
            MachineRow(m, { account.launch { approve(it) } }, onConnect, { deregistering = it }, { revoking = it })
            RowSeparator(inset = 56)
        }
        ListRow(stringResource(R.string.account_link_machine), symbol = Sym.Add, enabled = accountHostSpacesLeft(o) != 0u, onClick = { navigator.open(Route.LinkMachine) })
    }
    LinkButton(stringResource(R.string.account_sign_out), { account.launch { signOut() } }, Modifier.fillMaxWidth(), weight = FontWeight.Medium, color = c.danger)
    deregistering?.let { h ->
        FondationAlert(
            stringResource(R.string.account_deregister_title), stringResource(R.string.account_deregister_detail, h.name), { deregistering = null },
            listOf(AlertButton(stringResource(R.string.account_deregister), destructive = true) { account.launch { deregister(h) } }), cancel,
        )
    }
    revoking?.let { d ->
        FondationAlert(
            stringResource(R.string.account_revoke_title), stringResource(R.string.account_revoke_detail, d.name), { revoking = null },
            listOf(AlertButton(stringResource(R.string.account_revoke), destructive = true) { account.launch { revoke(d) } }), cancel,
        )
    }
}

@Composable
private fun ProfileHeader(state: AccountState, o: AccountOverview, account: AccountRepository) {
    val c = Fondation.colors
    val p = o.profile
    Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp), Arrangement.spacedBy(10.dp), Alignment.CenterHorizontally) {
        ProfilePhotoButton(state, p, account)
        Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(3.dp)) {
            Text(
                p.displayName.ifEmpty { p.email }.ifEmpty { stringResource(R.string.account_signed_in) }, style = Type.scaled(22, FontWeight.SemiBold), color = c.fg, maxLines = 1,
                overflow = TextOverflow.MiddleEllipsis,
            )
            if (p.displayName.isNotEmpty() && p.email.isNotEmpty()) Text(p.email, style = Type.dynamic(13), color = c.muted, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
        }
        if (p.rootFingerprint.isNotEmpty()) RootKey(p.rootFingerprint)
    }
}

@Composable
private fun RootKey(fingerprint: String) {
    val c = Fondation.colors
    val haptics = rememberHaptics()
    @Suppress("DEPRECATION") val clipboard = androidx.compose.ui.platform.LocalClipboardManager.current
    var copied by remember { mutableStateOf(false) }
    LaunchedEffect(copied) { if (copied) { delay(1_500); copied = false } }
    val ink = if (copied) c.emerald else c.muted
    val spoken = stringResource(R.string.account_root_key, fingerprint)
    Box(
        Modifier.pressable({ clipboard.setText(androidx.compose.ui.text.AnnotatedString(fingerprint)); haptics.play(HapticLevel.Success); copied = true }, label = stringResource(R.string.account_copies_root_key))
            .semantics { contentDescription = spoken }.heightIn(min = 44.dp),
        Alignment.Center,
    ) {
        Row(Modifier.background(c.groupedCard, CircleShape).padding(horizontal = 10.dp, vertical = 5.dp), Arrangement.spacedBy(5.dp), Alignment.CenterVertically) {
            Symbol(if (copied) Sym.Check else Sym.Key, 10, tint = ink)
            Text(if (copied) stringResource(R.string.copied) else fingerprint, style = Type.scaled(12, design = FontDesign.Monospaced), color = ink)
        }
    }
}

@Composable
private fun Method(id: AccountIdentity, accountEmail: String) {
    val email = id.email.orEmpty()
    val label = id.label.ifEmpty { email }
    val (symbol, name) = when (id.provider) {
        "email" -> Sym.Mail to stringResource(R.string.account_email)
        "apple" -> Sym.Lock to stringResource(R.string.account_method_apple)
        "github" -> Sym.Code to stringResource(R.string.account_method_github)
        "passkey" -> Sym.Passkey to stringResource(R.string.account_method_passkey)
        else -> Sym.Mail to id.provider.replaceFirstChar(Char::uppercase)
    }
    val detail = when (id.provider) { "apple" -> email.ifEmpty { label }; "email" -> label.takeUnless { it.equals(accountEmail, ignoreCase = true) }; else -> label }?.ifEmpty { null }
    ListRow(name, symbol = symbol, value = detail, detail = stringResource(R.string.account_hide_my_email).takeIf { id.provider == "apple" && email.lowercase().endsWith("@privaterelay.appleid.com") })
}

internal fun MachineKind.symbol(): Sym = when (this) {
    MachineKind.PHONE -> Sym.Phone
    MachineKind.TABLET -> Sym.Tablet
    MachineKind.LAPTOP -> Sym.Laptop
    MachineKind.SERVER -> Sym.Server
    MachineKind.DESKTOP -> Sym.Computer
}

@Composable
private fun MachineRow(m: AccountMachine, onApprove: (AccountDevice) -> Unit, onConnect: (AccountHost) -> Unit, onDeregister: (AccountHost) -> Unit, onRevoke: (AccountDevice) -> Unit) {
    val c = Fondation.colors
    val context = LocalContext.current
    val day = { at: Long -> DateFormat.getMediumDateFormat(context).format(Date(at)) }
    val date = when (val d = m.date) {
        is MachineDate.Linked -> stringResource(R.string.account_linked, day(d.atMs))
        is MachineDate.Seen -> stringResource(R.string.account_seen, DateUtils.getRelativeTimeSpanString(d.atMs, System.currentTimeMillis(), DateUtils.MINUTE_IN_MILLIS, DateUtils.FORMAT_ABBREV_RELATIVE).toString())
        is MachineDate.Approved -> stringResource(R.string.account_approved, day(d.atMs))
        MachineDate.None -> null
    }
    val detail = listOfNotNull(m.state.ifEmpty { null }, date).joinToString(" · ")
    var menu by remember { mutableStateOf(false) }
    val connect = stringResource(R.string.account_connect)
    val deregister = stringResource(R.string.account_deregister_server)
    val revoke = stringResource(R.string.account_revoke_access)
    val items = buildList {
        m.host?.let { h ->
            add(MenuItem(connect, Sym.Bolt) { onConnect(h) })
            add(MenuItem(deregister, Sym.Delete, destructive = true) { onDeregister(h) })
        }
        m.device?.takeIf { m.canRevoke }?.let { d -> add(MenuItem(revoke, Sym.Shield, destructive = true) { onRevoke(d) }) }
    }
    Row(Modifier.fillMaxWidth().heightIn(min = 56.dp).padding(start = 16.dp, end = 8.dp, top = 9.dp, bottom = 9.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
        Box(Modifier.size(28.dp), Alignment.Center) { Symbol(m.kind.symbol(), 17, tint = c.fg) }
        Column(Modifier.weight(1f).semantics(mergeDescendants = true) {}, Arrangement.spacedBy(2.dp)) {
            Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
                Text(m.name, Modifier.weight(1f, fill = false), style = Type.scaled(16), color = c.fg, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
                if (m.isCurrent) Text(
                    stringResource(R.string.account_this_device), Modifier.background(c.fg.copy(alpha = 0.08f), CircleShape).padding(horizontal = 6.dp, vertical = 2.dp),
                    style = Type.scaled(11, FontWeight.Medium), color = c.muted, maxLines = 1,
                )
            }
            if (detail.isNotEmpty()) Text(detail, style = Type.dynamic(13), color = c.muted, maxLines = 2, overflow = TextOverflow.Ellipsis)
        }
        val device = m.device
        if (device != null && m.isPending) LinkButton(stringResource(R.string.account_allow), { onApprove(device) }, Modifier.padding(horizontal = 8.dp), weight = FontWeight.Medium)
        else if (items.isNotEmpty()) Box {
            SymbolButton(Sym.More, stringResource(R.string.account_actions_for, m.name), { menu = true }, size = 17, tint = c.muted)
            PagedMenu(menu, { menu = false }) { items }
        }
    }
}

/** Machines that ask to join, and the ones just added that did not connect yet. */
@Composable
private fun Requests(state: AccountState, o: AccountOverview, account: AccountRepository) = Section(stringResource(R.string.account_requests)) {
    val c = Fondation.colors
    state.awaiting.forEachIndexed { i, m ->
        if (i > 0) RowSeparator(inset = 0)
        ListRow(m.name, detail = stringResource(R.string.account_request_waits), trailing = { Spinner(size = 14) })
    }
    o.requests.forEachIndexed { i, r ->
        if (i > 0 || state.awaiting.isNotEmpty()) RowSeparator(inset = 0)
        Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 12.dp), Arrangement.spacedBy(4.dp)) {
            Text(r.name, style = Type.scaled(16, FontWeight.Medium), color = c.fg)
            val small = Type.dynamic(13)
            Text(stringResource(R.string.account_request_reported, "${r.os} ${r.arch}".trim(), r.version), style = small, color = c.muted)
            r.requestedIp?.let { Text(stringResource(R.string.account_request_ip, it), style = small, color = c.muted) }
            r.createdAtMs?.let { Text(stringResource(R.string.account_request_age, DateUtils.getRelativeTimeSpanString(it).toString()), style = small, color = c.muted) }
            Text(r.code, style = Type.scaled(22, FontWeight.SemiBold, FontDesign.Monospaced), color = c.fg)
            Text(stringResource(R.string.account_request_compare), style = small, color = c.muted)
            Row(horizontalArrangement = Arrangement.spacedBy(20.dp)) {
                LinkButton(stringResource(R.string.account_request_reject), { account.launch { rejectRequested(r) } }, color = c.danger, enabled = !state.busy)
                LinkButton(stringResource(R.string.account_request_add), { account.launch { addRequested(r) } }, enabled = !state.busy)
            }
        }
    }
}
