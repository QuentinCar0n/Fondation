package app.fondation.android

import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.layout.Box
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
    NavHost(navController = navController, startDestination = Routes.HOME) {
        composable(Routes.HOME) {
            val graph = (LocalContext.current.applicationContext as FondationApp).graph
            val vm: HomeViewModel = viewModel(factory = graph.homeViewModelFactory())
            HomeScreen(
                vm,
                onOpenThread = { navController.navigate(Routes.thread(it)) },
                onOpenChats = { navController.navigate(Routes.CHATS) },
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
            PairingScreen(vm, onDone = {
                navController.navigate(Routes.HOME) { popUpTo(Routes.HOME) { inclusive = true } }
            })
        }
        composable(Routes.MACHINE) { EmptyScreen() }
    }
}

@Composable
private fun EmptyScreen() {
    Box(Modifier.fillMaxSize())
}
