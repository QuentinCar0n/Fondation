package app.fondation.android.ui.machine

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.R
import app.fondation.android.data.UiError
import app.fondation.android.ui.components.FondationPage
import app.fondation.android.ui.components.ListRow
import app.fondation.android.ui.components.PageTitle
import app.fondation.android.ui.components.RowGroup
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Dimens
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import uniffi.fondation_client_core.ConnectionState

@Composable
fun MachineScreen(viewModel: MachineViewModel, onBack: (() -> Unit)?, onSignedOut: () -> Unit, modifier: Modifier = Modifier) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    LaunchedEffect(viewModel) { viewModel.navigate.collect { onSignedOut() } }
    FondationPage(modifier, title = { PageTitle(stringResource(R.string.title_computers)) }, onBack = onBack) { padding ->
        Column(
            Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(padding).padding(16.dp), Arrangement.spacedBy(Dimens.groupGap),
        ) {
            RowGroup(
                footer = if (state.signedIn) "Notifications come through Fondation Connect." else "Sign in with Fondation Connect to get notifications on this phone.",
                rows = listOf(
                    { ListRow(state.machineName ?: "Unknown computer", symbol = Sym.Computer, value = connectionText(state.connection)) },
                    { ListRow(if (state.signedIn) "Signed in with Fondation Connect" else "Paired locally, no account", symbol = Sym.Account) },
                ),
            )
            state.error?.let { Text(errorText(it), style = Type.scaled(14), color = Fondation.colors.danger) }
            if (state.signedIn) RowGroup(rows = listOf { ListRow("Sign out", symbol = Sym.ContinueElsewhere, destructive = true, onClick = viewModel::signOut) })
        }
    }
}

private fun connectionText(c: ConnectionState): String = when (c) {
    ConnectionState.ONLINE -> "Connected"
    ConnectionState.CONNECTING -> "Connecting..."
    ConnectionState.OFFLINE -> "Offline"
    ConnectionState.REVOKED -> "Device removed"
    ConnectionState.INCOMPATIBLE -> "Incompatible version"
    ConnectionState.SIGN_IN_REQUIRED -> "Sign-in required"
    ConnectionState.ACCOUNT_ROOT_CHANGED -> "Account changed"
}

private fun errorText(e: UiError): String = when (e) {
    UiError.Network -> "Could not reach the service. Try again."
    is UiError.Other -> e.detail
    else -> "Could not sign out. Try again."
}
