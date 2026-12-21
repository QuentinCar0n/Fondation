package app.fondation.android

import android.Manifest
import android.content.Intent
import android.os.Bundle
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.runtime.mutableStateOf
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.material3.SnackbarDuration
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.SnackbarResult
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import app.fondation.android.ui.thread.THREAD_ID_KEY
import kotlinx.coroutines.launch
import androidx.compose.material3.Surface
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.navigation.NavType
import androidx.navigation.compose.NavHost
import androidx.navigation.compose.composable
import androidx.navigation.compose.rememberNavController
import androidx.navigation.navArgument
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.viewmodel.compose.viewModel
import app.fondation.android.ui.Routes
import app.fondation.android.ui.machine.MachineScreen
import app.fondation.android.ui.machine.MachineViewModel
import app.fondation.android.ui.pairingMessage
import app.fondation.android.ui.routeFor
import app.fondation.android.ui.startRoute
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.produceState
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.ui.chats.ChatsScreen
import app.fondation.android.ui.chats.ChatsViewModel
import app.fondation.android.ui.home.HomeScreen
import app.fondation.android.ui.home.HomeViewModel
import app.fondation.android.ui.pairing.PairingScreen
import app.fondation.android.ui.pairing.PairingViewModel
import app.fondation.android.ui.theme.FondationTheme
import app.fondation.android.ui.thread.ThreadScreen
import app.fondation.android.ui.thread.ThreadViewModel

class MainActivity : ComponentActivity() {
    /** Thread to open, from our own PendingIntent ("threadId") or a system tray tap ("thread_id"). */
    private val pendingThread = mutableStateOf<PendingThread?>(null)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        if (savedInstanceState == null) readThreadExtra(intent)
        setContent {
            FondationTheme {
                Surface(modifier = Modifier.fillMaxSize()) {
                    FondationNavHost(pendingThread.value, onThreadHandled = { pendingThread.value = null })
                }
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        readThreadExtra(intent)
    }

    private fun readThreadExtra(intent: Intent?) {
        val id = intent?.getStringExtra(EXTRA_THREAD_ID) ?: intent?.getStringExtra(EXTRA_THREAD_ID_FCM)
        val host = intent?.getStringExtra(EXTRA_HOST_ID)?.takeIf { it.isNotBlank() }
        if (!id.isNullOrBlank()) pendingThread.value = PendingThread(id, host)
    }

    companion object {
        const val EXTRA_THREAD_ID = "threadId"
        const val EXTRA_THREAD_ID_FCM = "thread_id"
        /** Account host id of the machine that sent the push (same key in both intents). */
        const val EXTRA_HOST_ID = "host_id"
    }
}

/** A thread to open from a notification, and the machine (account host id) it belongs to. */
data class PendingThread(val threadId: String, val hostId: String?)

@Composable
private fun FondationNavHost(pendingThread: PendingThread?, onThreadHandled: () -> Unit) {
    val navController = rememberNavController()
    val repo = (LocalContext.current.applicationContext as FondationApp).graph.repository
    // Resolved off the main thread (secure store read); blank frame until then.
    val startDestination by produceState<String?>(null) { value = startRoute(repo.hasRegisteredMachine()) }
    val start = startDestination ?: return
    val connection by repo.connection.collectAsStateWithLifecycle()
    val attached by repo.attached.collectAsStateWithLifecycle()
    val snackbar = remember { SnackbarHostState() }
    val lifecycle = LocalLifecycleOwner.current.lifecycle

    // Core notices (a failed start, a device that needs approval, failed refreshes), once each.
    LaunchedEffect(repo, lifecycle) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) { repo.notices.collect { snackbar.showSnackbar(it) } }
    }
    // An approval on another thread than the one on screen: offer to open it.
    LaunchedEffect(repo, lifecycle) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
            repo.approvals.collect { (threadId, _) ->
                if (navController.currentBackStackEntry?.arguments?.getString(THREAD_ID_KEY) == threadId) return@collect
                launch {
                    val r = snackbar.showSnackbar("A thread needs your approval", "Open", duration = SnackbarDuration.Long)
                    if (r == SnackbarResult.ActionPerformed) navController.navigate(Routes.thread(threadId)) { launchSingleTop = true }
                }
            }
        }
    }

    // Final states (revoked, sign-in required, ...) send the user back to pairing.
    LaunchedEffect(connection, start) {
        val route = routeFor(connection) ?: return@LaunchedEffect
        if (navController.currentDestination?.route != route) {
            navController.navigate(route) { popUpTo(navController.graph.id) { inclusive = true } }
        }
    }

    // Opens the thread from a notification once the graph is up and we are not on pairing. A push
    // names its machine: wait for the attach, and do not open a thread of another machine.
    LaunchedEffect(pendingThread, start, connection, attached) {
        val pending = pendingThread ?: return@LaunchedEffect
        if (start == Routes.PAIRING || routeFor(connection) != null) { onThreadHandled(); return@LaunchedEffect }
        if (pending.hostId != null) {
            val machine = attached ?: return@LaunchedEffect
            val connectMachine = repo.attachedConnectMachine()
            if (machine.startsWith("connect:") && connectMachine != pending.hostId) {
                onThreadHandled()
                snackbar.showSnackbar("This notification is from another computer.")
                return@LaunchedEffect
            }
        }
        navController.navigate(Routes.thread(pending.threadId)) { launchSingleTop = true }
        onThreadHandled()
    }

    val notificationPermission = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestPermission(),
    ) { }

    Box(Modifier.fillMaxSize()) {
        NavHost(navController = navController, startDestination = start) {
            composable(Routes.HOME) {
                val graph = (LocalContext.current.applicationContext as FondationApp).graph
                val vm: HomeViewModel = viewModel(factory = graph.homeViewModelFactory())
                HomeScreen(
                    vm,
                    onOpenThread = { navController.navigate(Routes.thread(it)) },
                    onOpenChats = { navController.navigate(Routes.CHATS) },
                    onOpenMachine = { navController.navigate(Routes.MACHINE) },
                )
            }
            composable(Routes.CHATS) {
                val graph = (LocalContext.current.applicationContext as FondationApp).graph
                val vm: ChatsViewModel = viewModel(factory = graph.chatsViewModelFactory())
                ChatsScreen(vm, onOpenThread = { navController.navigate(Routes.thread(it)) { launchSingleTop = true } })
            }
            composable(
                Routes.THREAD,
                arguments = listOf(navArgument("threadId") { type = NavType.StringType }),
            ) {
                val graph = (LocalContext.current.applicationContext as FondationApp).graph
                val vm: ThreadViewModel = viewModel(factory = graph.threadViewModelFactory())
                ThreadScreen(vm, onBack = { navController.popBackStack() })
            }
            composable(Routes.PAIRING) {
                val graph = (LocalContext.current.applicationContext as FondationApp).graph
                val vm: PairingViewModel = viewModel(factory = graph.pairingViewModelFactory())
                PairingScreen(vm, notice = pairingMessage(connection), onDone = {
                    notificationPermission.launch(Manifest.permission.POST_NOTIFICATIONS)
                    navController.navigate(Routes.HOME) { popUpTo(navController.graph.id) { inclusive = true } }
                })
            }
            composable(Routes.MACHINE) {
                val graph = (LocalContext.current.applicationContext as FondationApp).graph
                val vm: MachineViewModel = viewModel(factory = graph.machineViewModelFactory())
                MachineScreen(
                    vm,
                    onBack = { navController.popBackStack() },
                    onNavigate = { route ->
                        navController.navigate(route) { popUpTo(navController.graph.id) { inclusive = true } }
                    },
                )
            }
        }
        SnackbarHost(snackbar, Modifier.align(Alignment.BottomCenter).safeDrawingPadding())
    }
}
