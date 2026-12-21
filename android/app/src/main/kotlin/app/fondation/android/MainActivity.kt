package app.fondation.android

import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.layout.fillMaxSize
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
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        setContent {
            FondationTheme {
                Surface(modifier = Modifier.fillMaxSize()) { FondationNavHost() }
            }
        }
    }
}

@Composable
private fun FondationNavHost() {
    val navController = rememberNavController()
    val repo = (LocalContext.current.applicationContext as FondationApp).graph.repository
    // Resolved off the main thread (secure store read); blank frame until then.
    val startDestination by produceState<String?>(null) { value = startRoute(repo.hasRegisteredEndpoint()) }
    val start = startDestination ?: return
    val connection by repo.connection.collectAsStateWithLifecycle()

    // Final states (revoked, sign-in required, ...) send the user back to pairing.
    LaunchedEffect(connection, start) {
        val route = routeFor(connection) ?: return@LaunchedEffect
        if (navController.currentDestination?.route != route) {
            navController.navigate(route) { popUpTo(navController.graph.id) { inclusive = true } }
        }
    }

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
            ChatsScreen(vm, onOpenThread = { navController.navigate(Routes.thread(it)) })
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
}
