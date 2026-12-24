package app.fondation.android.data

import app.fondation.android.ConnectFollower
import app.fondation.android.ui.environments.orphans
import app.fondation.android.ui.shell.Gate
import app.fondation.android.ui.shell.MachineGate
import java.nio.file.Files
import java.util.concurrent.ConcurrentHashMap
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import uniffi.fondation_client_core.AccountBlock
import uniffi.fondation_client_core.AccountException
import uniffi.fondation_client_core.ClientEvent
import uniffi.fondation_client_core.ClientException
import uniffi.fondation_client_core.ClientObserver
import uniffi.fondation_client_core.ConnectionLevel
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.PairedMachine
import uniffi.fondation_client_core.SecureStore

private const val MAC = "http://192.0.2.7:7433"
private const val BOX = "http://192.0.2.8:7433"

/** Several machines on one phone, the account beside them, and what the connection says. */
class MachinesTest {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val secrets = ConcurrentHashMap<String, String>()
    private val store = object : SecureStore {
        override fun get(key: String) = secrets[key]
        override fun set(key: String, value: String) { secrets[key] = value }
        override fun remove(key: String) { secrets.remove(key) }
    }
    private val fake = FakeCoreClient().apply { onUse = { secrets["current_endpoint"] = it } }
    private lateinit var observer: ClientObserver
    private val repo = FondationRepository({ observer = it; fake }, scope, store)
    private val settings = testSettings()

    @AfterTest fun tearDown() { scope.cancel() }

    private fun check(test: suspend () -> Unit) = runBlocking { withTimeout(10_000) { test() } }
    private fun book() = MachineBook(repo, CompletableDeferred(settings), scope)
    private fun online() { fake.state = ConnectionState.ONLINE; observer.onEvent(ClientEvent.ConnectionStateChanged(ConnectionState.ONLINE)) }
    private fun paired(vararg endpoints: String) { endpoints.forEachIndexed { i, e -> fake.paired.add(PairedMachine("env$i", e)) } }

    @Test fun theMachineInUseIsInTheListUnderItsOwnNameOnlyWhileItAnswers() = check {
        paired(MAC, BOX); secrets["current_endpoint"] = MAC
        fake.shellValue = SampleData.shell
        repo.ensureStarted()
        val book = book()
        book.state.first { it.saved.size == 2 && it.current != null }
        assertEquals("192.0.2.7", book.state.value.current?.label)
        online()
        assertEquals("Studio", book.state.first { it.connected && it.current?.label == "Studio" }.current?.label)
        // The next launch finds the same list.
        assertEquals(listOf("Studio", "192.0.2.8"), book().state.first { it.saved.size == 2 }.saved.map { it.label })
    }

    @Test fun anotherMachineIsUsedOnlyWhenThePhoneIsPairedThere() = check {
        paired(MAC, BOX); secrets["current_endpoint"] = MAC
        repo.ensureStarted()
        repo.attached.first { it == "lan:$MAC" }
        assertTrue(repo.use("lan:$BOX"))
        repo.attached.first { it == "lan:$BOX" }
        assertEquals(listOf(MAC, BOX), fake.attaches.toList())
        assertFalse(repo.use("lan:http://192.0.2.9:1"))
        assertEquals("lan:$BOX", repo.chosen.value)
        assertTrue(repo.use("connect:h1"))
        repo.attached.first { it == "connect:h1" }
        // The next launch goes to the same machine.
        assertEquals("h1", secrets["app_connect_machine"])
        repo.use("lan:$BOX")
        assertNull(secrets["app_connect_machine"])
    }

    @Test fun aNewAddressKeepsTheMachineAndItsPairing() = check {
        paired(MAC, BOX); secrets["current_endpoint"] = MAC
        repo.ensureStarted()
        val book = book()
        val m = book.state.first { it.saved.size == 2 && it.current != null }.current!!
        assertFalse(book.move(m, BOX), "another machine is there")
        assertTrue(book.move(m, "http://192.0.2.70:7433"))
        assertEquals("http://192.0.2.70:7433", book.state.first { it.current?.url?.contains("2.70") == true }.current?.url)
        assertEquals(2, book.state.value.saved.size)
    }

    @Test fun removingAMachineForgetsItsToken() = check {
        paired(MAC, BOX); secrets["current_endpoint"] = MAC
        repo.ensureStarted()
        val book = book()
        val m = book.state.first { it.saved.size == 2 && it.current != null }.current!!
        book.remove(m)
        assertEquals(listOf(BOX), fake.paired.map { it.endpoint })
        assertNull(repo.chosen.value)
        assertEquals(listOf(BOX), book.state.first { it.saved.size == 1 }.saved.map { it.url })
    }

    @Test fun aRemovedPhoneKeepsTheAppOpenWhenItKnowsOtherMachines() = check {
        for ((others, expected) in listOf(true to Gate.Open, false to Gate.Pairing(ConnectionState.REVOKED))) {
            secrets["current_endpoint"] = MAC
            val gate = MachineGate(repo, scope) { others }
            gate.state.first { it == Gate.Open }
            repo.call { }
            observer.onEvent(ClientEvent.ConnectionStateChanged(ConnectionState.REVOKED))
            kotlinx.coroutines.delay(200)
            assertEquals(expected, gate.state.value)
            observer.onEvent(ClientEvent.ConnectionStateChanged(ConnectionState.OFFLINE))
        }
    }

    @Test fun aMachineOfTheAccountOpensByItself() {
        val home = SampleAccount.host("h2", "Studio")
        val account = AccountState(loaded = true, signedIn = true, overview = SampleAccount.overview(hosts = listOf(SampleAccount.host("h1", "Box", online = false), home)))
        assertEquals(home, ConnectFollower.next(account, null, null, false))
        assertNull(ConnectFollower.next(account, "lan:$MAC", "Studio", away = false), "it answers")
        assertEquals(home, ConnectFollower.next(account, "lan:$MAC", "Studio", away = true), "the same machine, away from home")
        assertNull(ConnectFollower.next(account, "lan:$MAC", "Other", away = true))
        assertNull(ConnectFollower.next(account, "connect:h1", "Box", away = true))
        assertEquals("h1", ConnectFollower.next(account, null, null, false, removed = setOf("h2"))?.id)
        assertNull(ConnectFollower.next(account.copy(overview = SampleAccount.overview(approved = false)), null, null, false))
    }

    @Test fun aSavedMachineThatLeftTheAccountIsAnOrphan() {
        val book = MachineBookState(listOf(SavedMachine("1", "Gone", "connect:h9"), SavedMachine("2", "Studio", "connect:h1"), SavedMachine("3", "Lan", MAC)))
        val account = AccountState(loaded = true, signedIn = true, overview = SampleAccount.overview())
        assertEquals(listOf("Gone"), orphans(book, account).map { it.label })
        assertTrue(orphans(book, AccountState(loaded = true)).isEmpty())
        assertTrue(orphans(book, account.copy(overview = SampleAccount.overview().copy(hostsError = "No"))).isEmpty(), "the list is not known")
    }

    @Test fun aDropShowsAfterThreeSecondsAndTheReturnForAMoment() = check {
        secrets["current_endpoint"] = MAC
        repo.ensureStarted()
        repo.attached.first { it != null }
        val network = MutableStateFlow(true)
        val names = MutableStateFlow(MachineBookState(listOf(SavedMachine("1", "Studio", MAC)), "lan:$MAC"))
        val shift = java.util.concurrent.atomic.AtomicLong()
        val presence = Presence(repo, names, network, "phone", scope) { System.currentTimeMillis() + shift.get() }
        online()
        presence.state.first { it.connected }
        observer.onEvent(ClientEvent.ConnectionStateChanged(ConnectionState.OFFLINE))
        assertEquals(ConnectionLevel.CALM, presence.state.first { !it.connected }.level)
        assertEquals("Reconnecting to Studio", presence.state.first { it.level == ConnectionLevel.RECONNECTING }.title)
        // No network at all: offline without the wait of twenty seconds.
        network.value = false
        assertEquals("This phone is offline", presence.state.first { it.level == ConnectionLevel.OFFLINE }.title)
        network.value = true
        online()
        assertTrue(presence.state.first { it.connected }.backOnline)
        presence.state.first { !it.backOnline }
    }

    private fun account(vault: AccountVault? = null) =
        AccountRepository(repo, CompletableDeferred(settings), scope, "https://account.test", Files.createTempDirectory("avatars").toFile(), vault, "Pixel")

    @Test fun aSignInWithACodeLoadsTheAccount() = check {
        val a = account()
        fake.overviewImpl = { SampleAccount.overview() }
        a.sendCode(" sam@example.com ")
        assertEquals("sam@example.com", a.state.value.codeSentTo)
        a.signInWithCode("12345678")
        assertTrue(a.state.value.approved)
        assertNull(a.state.value.codeSentTo)
        // The first look at the devices only learns them; a new one is announced.
        assertNull(a.state.value.newDevices)
        fake.overviewImpl = { SampleAccount.overview().let { it.copy(devices = it.devices + SampleAccount.device("d7", "New laptop", "macos")) } }
        a.reload()
        assertTrue(a.state.value.newDevices!!.message.contains("New laptop"))
        a.newDevicesSeen()
        a.signOut()
        assertFalse(a.state.value.signedIn)
        assertNull(a.state.value.overview)
    }

    @Test fun anApprovalSendsTheCodeOnScreen() = check {
        val a = account()
        fake.signedIn = true
        fake.overviewImpl = { SampleAccount.overview() }
        a.reload()
        a.approve(SampleAccount.device("d2", "Travel tablet", status = "pending"))
        assertTrue("${AccountChange.ApproveDevice("d2", "4821-7730")}" in fake.accountCalls)
        fake.changeImpl = { throw AccountException.Refused(409u, "taken", "Already added", "tr-1") }
        a.addRequested(SampleAccount.host("h5", "Mini"))
        assertEquals(AccountFailure("Could not add machine", "Already added\n\nTrace ID: tr-1"), a.state.value.failure)
        assertTrue(a.state.value.awaiting.isEmpty())
    }

    @Test fun anUnansweredServiceKeepsTheSignIn() = check {
        val a = account()
        fake.signedIn = true
        fake.snapshot = SampleAccount.overview()
        fake.overviewImpl = { throw AccountException.Unreachable() }
        a.reload()
        assertTrue(a.state.value.signedIn && a.state.value.approved)
        assertEquals("The account service is unreachable.", a.state.value.error)
        // Only the service ends a session.
        fake.overviewImpl = { fake.signedIn = false; throw AccountException.SignedOut() }
        a.reload()
        assertFalse(a.state.value.signedIn)
    }

    @Test fun aLinkNobodyAskedForIsIgnored() = check {
        val a = account()
        a.handleLink("fondation://auth/email?token=stolen")
        assertFalse(a.state.value.signedIn)
        a.sendCode("sam@example.com")
        fake.overviewImpl = { SampleAccount.overview() }
        a.handleLink("fondation://auth/email?token=mine")
        assertTrue("link:mine" in fake.accountCalls && a.state.value.signedIn)
    }

    @Test fun anUnreadableIdentityIsKeptUntilTheUserStartsOver() = check {
        var block: AccountBlock? = AccountBlock.UnreadableIdentity
        var over = 0
        val a = account(object : AccountVault { override fun accountBlock() = block; override fun startOver() { over++; block = null } })
        a.reload()
        assertTrue(a.state.value.block!!.allowsStartOver)
        a.sendCode("sam@example.com")
        assertTrue(fake.accountCalls.isEmpty(), "no new identity over the old one")
        a.startOver()
        a.open()
        assertEquals(1, over)
        assertNull(a.state.value.block)
        block = AccountBlock.Other("KeyStoreException")
        val other = account(object : AccountVault { override fun accountBlock() = block; override fun startOver() { over++ } })
        other.reload()
        other.startOver()
        assertEquals(1, over, "it may come back by itself")
    }
}
