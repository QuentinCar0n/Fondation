package app.fondation.android.ui.pairing

import android.Manifest
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.BuildConfig
import app.fondation.android.R
import app.fondation.android.ui.areaViewModel
import app.fondation.android.ui.machine.MachineScreen
import app.fondation.android.ui.machine.MachineViewModel
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.Placeholder
import app.fondation.android.ui.registry.ScreenScope
import app.fondation.android.ui.registry.SettingsGroup
import app.fondation.android.ui.registry.SettingsPageSpec
import app.fondation.android.ui.shell.Gate
import app.fondation.android.ui.shell.LocalTablet
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.shell.pairingMessage
import app.fondation.android.ui.symbols.Sym

/** Account, sign-in and pairing with a machine (CONN). */
val ConnectArea = Area("connect") {
    screen<Route.Pairing> { PairingRoute(it.link) }
    screen<Route.Machine> { MachineRoute() }
    screen<Route.Environments> { MachineRoute() }
    screen<Route.Account> { Placeholder(stringResource(R.string.title_fondation_account), it) }
    screen<Route.SignIn> { Placeholder(stringResource(R.string.title_sign_in), it) }
    screen<Route.DeviceApproval> { Placeholder(stringResource(R.string.title_approval), it) }
    screen<Route.Profile> { Placeholder(stringResource(R.string.title_profile), it) }
    screen<Route.ProfilePhoto> { Placeholder(stringResource(R.string.title_profile_photo), it) }
    screen<Route.LinkMachine> { Placeholder(stringResource(R.string.title_link_a_machine), it) }
    screen<Route.SetUpConnect> { Placeholder(stringResource(R.string.title_set_up_fondation_connect), it) }
    screen<Route.PairingIntro> { Placeholder(stringResource(R.string.title_your_phone_works_with_your_mac), it) }
    screen<Route.ScanCode> { Placeholder(stringResource(R.string.title_scan_qr_code), it) }
    settingsPage(
        SettingsPageSpec("Fondation Account", R.string.title_fondation_account, Sym.Account, SettingsGroup.Account, 10, row = R.string.title_manage_account) {
            Placeholder(stringResource(R.string.title_fondation_account))
        },
    )
    settingsPage(SettingsPageSpec("Environments", R.string.title_computers, Sym.Computer, SettingsGroup.Account, 40) { MachineRoute() })
}

/** Pairing, before the app or over it. Once done, the shell starts on Chats with this machine. */
@Composable
fun ScreenScope.PairingRoute(link: String?) {
    val vm = areaViewModel { PairingViewModel(it.repository, BuildConfig.ACCOUNT_URL) }
    val gate by graph.gate.state.collectAsStateWithLifecycle()
    val notifications = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { }
    PairingScreen(
        vm, notice = pairingMessage((gate as? Gate.Pairing)?.reason), link = link,
        onDone = {
            notifications.launch(Manifest.permission.POST_NOTIFICATIONS)
            graph.gate.paired()
            navigator.shell.paired()
        },
    )
}

@Composable
private fun ScreenScope.MachineRoute() = MachineScreen(
    areaViewModel { MachineViewModel(it.repository) }, onBack = if (LocalTablet.current) null else navigator::back, onSignedOut = graph.gate::pairAgain,
)
