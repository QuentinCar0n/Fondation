package app.fondation.android.data

import android.os.Build
import java.io.File
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import uniffi.fondation_client_core.AccountBlockTexts
import uniffi.fondation_client_core.AccountDevice
import uniffi.fondation_client_core.AccountException
import uniffi.fondation_client_core.AccountHost
import uniffi.fondation_client_core.AccountOverview
import uniffi.fondation_client_core.AccountProviders
import uniffi.fondation_client_core.AuthLinkAction
import uniffi.fondation_client_core.AvatarStep
import uniffi.fondation_client_core.AwaitingMachine
import uniffi.fondation_client_core.BytesOptions
import uniffi.fondation_client_core.ClientException
import uniffi.fondation_client_core.NewDeviceNotice
import uniffi.fondation_client_core.PendingSignInKind
import uniffi.fondation_client_core.QueryItem
import uniffi.fondation_client_core.RequestBody
import uniffi.fondation_client_core.RequestMethod
import uniffi.fondation_client_core.SettingValue
import uniffi.fondation_client_core.SignedInDevice
import uniffi.fondation_client_core.accountBlockRetryMs
import uniffi.fondation_client_core.accountBlockTexts
import uniffi.fondation_client_core.authLinkAction
import uniffi.fondation_client_core.avatarChangeFailure
import uniffi.fondation_client_core.avatarStep
import uniffi.fondation_client_core.awaitingAfterApproval
import uniffi.fondation_client_core.awaitingAfterLoad
import uniffi.fondation_client_core.beginPendingSignIn
import uniffi.fondation_client_core.clearPendingSignIn
import uniffi.fondation_client_core.currentPendingSignIn
import uniffi.fondation_client_core.githubSignInUrl
import uniffi.fondation_client_core.newDeviceNotice

/** A failed action on a machine, as an alert. */
data class AccountFailure(val title: String, val message: String)

data class AccountState(
    /** The secure store was read: before that nothing says "signed out". */
    val loaded: Boolean = false,
    val signedIn: Boolean = false,
    /** The secure store does not give the sign-in back. It is kept: nothing says "signed out". */
    val block: AccountBlockTexts? = null,
    /** What the service offers; this until it answers. */
    val providers: AccountProviders = AccountProviders(email = true, apple = true, github = false, passkey = true),
    val overview: AccountOverview? = null,
    /** The e-mail address the code went to. */
    val codeSentTo: String? = null,
    val busy: Boolean = false,
    val error: String? = null,
    /** Outcome of the last action on a machine, quiet. */
    val notice: String? = null,
    val failure: AccountFailure? = null,
    /** Machines added to the account that did not connect yet. */
    val awaiting: List<AwaitingMachine> = emptyList(),
    val newDevices: NewDeviceNotice? = null,
    val avatar: File? = null,
    val avatarBusy: Boolean = false,
    val avatarError: String? = null,
) {
    val approved: Boolean get() = overview?.profile?.approved == true
    val name: String? get() = overview?.profile?.displayName?.ifBlank { null }
}

/** The Fondation account (`AccountStore`): one for the app, read by every screen that shows it. */
class AccountRepository(
    private val repo: FondationRepository,
    private val settings: Deferred<SettingsStore>,
    private val scope: CoroutineScope,
    val serviceUrl: String,
    private val avatars: File,
    private val vault: AccountVault? = null,
    private val deviceName: String? = Build.MODEL,
    private val now: () -> Long = System::currentTimeMillis,
) {
    private val _state = MutableStateFlow(AccountState())
    val state: StateFlow<AccountState> = _state.asStateFlow()
    private val lock = Mutex()
    private var shownEtag: String? = null
    private var loop: Job? = null

    /** What is on the device, before the service answers. */
    suspend fun open() {
        if (_state.value.loaded && _state.value.block == null) return
        val block = vault?.let { withContext(Dispatchers.IO) { it.accountBlock() } }?.let { accountBlockTexts(it, "secure store") }
        if (block != null) {
            val kept = repo.call { accountSnapshot() }.getOrNull()
            return _state.update { it.copy(loaded = true, signedIn = false, block = block, overview = kept) }
        }
        _state.update { it.copy(block = null) }
        val (signedIn, kept) = repo.call { accountSignedIn() to accountSnapshot() }.getOrElse { return }
        _state.update { it.copy(loaded = true, signedIn = signedIn, overview = kept.takeIf { signedIn }) }
        kept?.takeIf { signedIn }?.let { syncAvatar(it) }
    }

    /** Follows the account while the app is in front: every 10 s, every 3 s while this device waits. */
    fun follow(): Job {
        loop?.let { if (it.isActive) return it }
        return scope.launch {
            open()
            var blocked = 0u
            while (true) {
                if (_state.value.block != null) {
                    delay(accountBlockRetryMs(blocked++).toLong())
                    open()
                    continue
                }
                blocked = 0u
                if (_state.value.signedIn) reload(quiet = true)
                delay(if (_state.value.approved || !_state.value.signedIn) 10_000 else 3_000)
            }
        }.also { loop = it }
    }

    /** A new identity and a new sign-in, only when the old one is lost for good. */
    suspend fun startOver() {
        if (_state.value.block?.allowsStartOver != true) return
        withContext(Dispatchers.IO) { vault?.startOver() }
        repo.forgetAccount()
        forget()
    }

    fun launch(block: suspend AccountRepository.() -> Unit) { scope.launch { block() } }

    /** Everything again. [quiet]: a failure of the background does not take the place of what is on screen. */
    suspend fun reload(quiet: Boolean = false) = lock.withLock {
        open()
        if (!quiet) _state.update { it.copy(busy = true, error = null) }
        repo.call { accountProviders(serviceUrl) }.onSuccess { p -> _state.update { it.copy(providers = p) } }
        if (_state.value.signedIn) load(quiet)
        _state.update { it.copy(busy = false) }
    }

    private suspend fun load(quiet: Boolean = false) {
        repo.call { accountOverview(deviceName) }.onSuccess { o ->
            _state.update { s ->
                s.copy(overview = o, error = if (quiet) s.error else null, awaiting = awaitingAfterLoad(s.awaiting, o.hosts.filter { it.online }.map { it.id }, o.requests.map { it.id }))
            }
            syncAvatar(o)
            lookForNewDevices(o)
        }.onFailure { e ->
            // The service ended the session: only then is the phone signed out.
            if (!repo.call { accountSignedIn() }.getOrDefault(true)) forget()
            else if (!quiet || e.cause is AccountException.RootChanged) _state.update { it.copy(error = e.accountText()) }
        }
    }

    // Sign-in

    suspend fun sendCode(email: String) = work {
        val address = email.trim()
        accountCall { accountRequestCode(serviceUrl, address) }
        beginPendingSignIn(settings.await().state, PendingSignInKind.EMAIL, now())
        _state.update { it.copy(codeSentTo = address) }
    }

    fun useAnotherAddress() = _state.update { it.copy(codeSentTo = null, error = null) }

    suspend fun signInWithCode(code: String) {
        val email = _state.value.codeSentTo ?: return
        work { accountCall { accountSignInWithCode(serviceUrl, email, code, deviceName) }; signedIn() }
    }

    /** The page to open in the browser. Its answer comes back as a link, see [handleLink]. */
    suspend fun githubPage(): String? = runCatching {
        githubSignInUrl(serviceUrl, beginPendingSignIn(settings.await().state, PendingSignInKind.GITHUB, now()))
    }.onFailure { _state.update { it.copy(error = "GitHub sign-in did not finish.") } }.getOrNull()

    /** A link `fondation://auth/...`: anyone can send one, only a sign-in started here counts. */
    suspend fun handleLink(raw: String) {
        open()
        val device = settings.await().state
        val action = authLinkAction(raw, currentPendingSignIn(device, now()), _state.value.signedIn, now())
        if (action is AuthLinkAction.NotAuth || action is AuthLinkAction.Ignore) return
        runCatching { clearPendingSignIn(device) }
        when (action) {
            is AuthLinkAction.VerifyEmail -> work { accountCall { accountSignInWithLink(serviceUrl, action.token, deviceName) }; signedIn() }
            is AuthLinkAction.ExchangeGithub -> work { accountCall { accountSignInWithGithub(serviceUrl, action.code, deviceName) }; signedIn() }
            is AuthLinkAction.GithubError -> _state.update { it.copy(error = action.message) }
            else -> reload()
        }
    }

    private suspend fun signedIn() {
        runCatching { clearPendingSignIn(settings.await().state) }
        _state.update { it.copy(signedIn = true, codeSentTo = null, loaded = true) }
        load()
    }

    suspend fun signOut() {
        _state.update { it.copy(busy = true, error = null) }
        repo.call { accountSignOut() }
        repo.forgetAccount()
        forget()
    }

    private suspend fun forget() {
        withContext(Dispatchers.IO) { avatars.deleteRecursively() }
        shownEtag = null
        _state.update { AccountState(loaded = true, providers = it.providers) }
    }

    // Devices and machines

    suspend fun approve(device: AccountDevice) = change(AccountChange.ApproveDevice(device.id, device.approvalCode))
    suspend fun deny(device: AccountDevice) = change(AccountChange.DenyDevice(device.id))
    suspend fun revoke(device: AccountDevice) = change(AccountChange.RevokeDevice(device.id))

    private suspend fun change(c: AccountChange) = work { accountCall { accountChange(c) }; load() }

    suspend fun addRequested(host: AccountHost) = attempt("Could not add machine", "Try again in a moment.", AccountChange.ApproveRequest(host.id, host.code)) {
        _state.update { it.copy(awaiting = awaitingAfterApproval(it.awaiting, AwaitingMachine(host.id, host.name))) }
    }

    suspend fun rejectRequested(host: AccountHost) = attempt("Could not reject machine", "Try again in a moment.", AccountChange.RejectRequest(host.id)) {}

    suspend fun deregister(host: AccountHost) = attempt("Could not deregister server", "Could not deregister the server.", AccountChange.Deregister(host.id)) {
        _state.update { it.copy(notice = "${host.name}: Fondation Connect access was revoked, any tunnel to it was closed, and a host space is now available.") }
    }

    private suspend fun attempt(title: String, fallback: String, c: AccountChange, done: () -> Unit) = lock.withLock {
        _state.update { it.copy(busy = true, notice = null) }
        repo.call { accountChange(c) }.onSuccess { done() }.onFailure { e ->
            val cause = e.cause
            val text = when (cause) {
                is AccountException.Refused -> cause.text.ifEmpty { fallback } + cause.traceId?.let { "\n\nTrace ID: $it" }.orEmpty()
                is AccountException.KeyMismatch -> cause.text
                else -> fallback
            }
            _state.update { it.copy(failure = AccountFailure(title, text)) }
        }
        load()
        _state.update { it.copy(busy = false) }
    }

    /** The machine that shows [code]; the reason when there is none. */
    suspend fun findLink(code: String): Result<AccountHost> = repo.call { accountFindLink(code) }.fold({ Result.success(it) }, { Result.failure(Exception(it.accountText())) })

    suspend fun link(host: AccountHost): Result<Unit> = repo.call { accountChange(AccountChange.LinkMachine(host.code)) }.fold(
        {
            _state.update { it.copy(notice = "${host.name} is linked. It connects to Fondation Connect within a few seconds.") }
            reload(quiet = true)
            Result.success(Unit)
        },
        { Result.failure(Exception(it.accountText())) },
    )

    fun noticeSeen() = _state.update { it.copy(notice = null) }
    fun failureSeen() = _state.update { it.copy(failure = null) }
    fun avatarErrorSeen() = _state.update { it.copy(avatarError = null) }

    private suspend fun lookForNewDevices(o: AccountOverview) {
        if (!o.profile.approved || o.hosts.isEmpty()) return
        val store = settings.await()
        val seen = (store.state.setting(SEEN_KEY) as? SettingValue.Json)?.let { runCatching { kotlinx.serialization.json.Json.decodeFromString<List<String>>(it.value) }.getOrNull() }
        val devices = o.devices.map { SignedInDevice(it.id, it.name, it.status, it.isCurrent) }
        // The first look only learns who is there.
        if (seen == null) keepSeen(devices.map { it.id }) else _state.update { it.copy(newDevices = newDeviceNotice(devices, seen, o.hosts.map { h -> h.name })) }
    }

    private suspend fun keepSeen(ids: List<String>) {
        val store = settings.await()
        store.save(SEEN_KEY) { store.state.setSetting(SEEN_KEY, SettingValue.Json(kotlinx.serialization.json.Json.encodeToString(kotlinx.serialization.builtins.ListSerializer(kotlinx.serialization.serializer<String>()), ids))) }
    }

    fun newDevicesSeen() {
        val o = _state.value.overview ?: return
        _state.update { it.copy(newDevices = null) }
        scope.launch { keepSeen(o.devices.map { it.id }) }
    }

    // Photo

    private suspend fun syncAvatar(o: AccountOverview, failed: Boolean = false) {
        val p = o.profile
        when (val step = avatarStep(p.id, p.avatarEtag, shownEtag, failed)) {
            AvatarStep.Keep -> Unit
            is AvatarStep.Clear -> { clearCache(step.cachePrefix, null); show(null, null) }
            is AvatarStep.ReadCache -> File(avatars, step.cacheFile).let { f -> if (withContext(Dispatchers.IO) { f.isFile }) show(f, p.avatarEtag) else if (!failed) syncAvatar(o, failed = true) }
            is AvatarStep.Download -> {
                val etag = p.avatarEtag ?: return
                val answer = repo.call { accountRequestBytes(RequestMethod.GET, "/v1/account/avatar", listOf(QueryItem("size", "512"), QueryItem("v", etag)), null, BytesOptions()) }.getOrNull()
                val bytes = answer?.data ?: return
                // The profile may have moved on while the photo came.
                if (_state.value.overview?.profile?.avatarEtag != etag) return
                val file = File(avatars, step.cacheFile)
                val kept = withContext(Dispatchers.IO) { runCatching { avatars.mkdirs(); file.writeBytes(bytes) }.isSuccess }
                if (kept) { clearCache(step.cachePrefix, file); show(file, etag) }
            }
        }
    }

    private fun show(file: File?, etag: String?) { shownEtag = etag; _state.update { it.copy(avatar = file) } }
    private suspend fun clearCache(prefix: String, keep: File?) = withContext(Dispatchers.IO) { avatars.listFiles()?.forEach { if (it.name.startsWith(prefix) && it != keep) it.delete() } }

    /** [jpeg]: a square, cut and sized. */
    suspend fun setPhoto(jpeg: ByteArray) = photo(removing = false) { accountRequestBytes(RequestMethod.PUT, "/v1/account/avatar", emptyList(), RequestBody.Bytes("image/jpeg", jpeg), BytesOptions()) }
    suspend fun removePhoto() = photo(removing = true) { accountRequestBytes(RequestMethod.DELETE, "/v1/account/avatar", emptyList(), null, BytesOptions()) }

    private suspend fun photo(removing: Boolean, call: suspend CoreClient.() -> Unit) {
        _state.update { it.copy(avatarBusy = true, avatarError = null) }
        val failure = repo.call(call).exceptionOrNull()
        if (failure == null) load(quiet = true)
        val said = (failure?.uiError as? UiError.Server)?.detail?.ifEmpty { null }
        _state.update { it.copy(avatarBusy = false, avatarError = failure?.let { avatarChangeFailure(removing, said) }) }
    }

    fun photoUnreadable() = _state.update { it.copy(avatarError = "This photo could not be opened.") }

    // Calls

    private suspend fun accountCall(block: suspend CoreClient.() -> Unit) { repo.call(block).getOrThrow() }

    private suspend fun work(block: suspend () -> Unit) = lock.withLock {
        open()
        // Without its identity this phone cannot sign: the reason is on the page.
        _state.value.block?.let { b -> return@withLock _state.update { it.copy(error = b.explanation) } }
        _state.update { it.copy(busy = true, error = null) }
        try {
            block()
        } catch (e: UiException) {
            _state.update { it.copy(error = e.accountText()) }
        } finally {
            _state.update { it.copy(busy = false) }
        }
    }

    private companion object { const val SEEN_KEY = "fondation.mobile.connectDevicesSeen" }
}

/** The words of the service, else that it does not answer. */
internal fun Throwable.accountText(): String = when (val c = cause ?: this) {
    is AccountException.Refused -> c.text
    is AccountException.KeyMismatch -> c.text
    is AccountException.Invalid -> c.text
    is AccountException.SignedOut -> "Sign in again."
    is AccountException.RootChanged, is ClientException.RootChanged -> "This account's root device changed. Sign out and check your devices."
    is ClientException.Server -> c.detail.ifEmpty { UNREACHABLE }
    is ClientException.Unauthorized -> "Sign in again."
    else -> UNREACHABLE
}

private const val UNREACHABLE = "The account service is unreachable."
