package app.fondation.android.ui.environments

import androidx.compose.runtime.Composable
import app.fondation.android.ui.areaViewModel
import app.fondation.android.ui.pairing.pairedHere
import app.fondation.android.ui.pairing.pairing
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.ScreenScope
import app.fondation.android.ui.shell.LocalTablet
import app.fondation.android.ui.shell.Route

/** Computers: list, adding one, detail (ENV). */
val EnvironmentsArea = Area("environments") {
    screen<Route.Environments> { ComputersRoute() }
    screen<Route.Machine> { ComputersRoute() }
    screen<Route.AddComputer> { AddComputerSheet(graph, pairing(), navigator, it.name, it.address, navigator::back, ::pairedHere) }
    screen<Route.HostActions> { HostActionsSheet(graph, navigator::back) }
    screen<Route.EnvironmentPicker> { EnvironmentPicker(graph, navigator) }
    screen<Route.Environment> { ComputerDetail(graph, areaViewModel { ComputerDetailViewModel(it.repository, it.daemon) }, navigator) }
}

@Composable
fun ScreenScope.ComputersRoute(root: Boolean = false) = ComputersScreen(
    graph, areaViewModel { ComputersViewModel(it.repository, it.machines, it.daemon, it.presence.state, it.host) }, navigator, if (root && LocalTablet.current) null else navigator::back,
)
