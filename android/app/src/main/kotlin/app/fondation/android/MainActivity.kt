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
import app.fondation.android.ui.pairing.PairingScreen
import app.fondation.android.ui.pairing.PairingViewModel
import app.fondation.android.ui.theme.FondationTheme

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
        composable(Routes.HOME) { EmptyScreen() }
        composable(Routes.CHATS) { EmptyScreen() }
        composable(
            Routes.THREAD,
            arguments = listOf(navArgument("threadId") { type = NavType.StringType }),
        ) { EmptyScreen() }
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
