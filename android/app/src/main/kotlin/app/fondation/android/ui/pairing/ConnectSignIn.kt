package app.fondation.android.ui.pairing

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.Button
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import uniffi.fondation_client_core.MachineView

/** Fondation Connect: email, then the emailed code, then the machine to attach to. */
@Composable
fun ConnectSignIn(
    state: PairingState,
    enabled: Boolean,
    onEmail: (String) -> Unit,
    onEmailCode: (String) -> Unit,
    onMachine: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    var email by rememberSaveable { mutableStateOf("") }
    var code by rememberSaveable { mutableStateOf("") }
    Column(modifier, verticalArrangement = Arrangement.spacedBy(12.dp)) {
        when (state) {
            is PairingState.EmailCodeSent -> {
                Text("We sent a code to ${state.email}.")
                OutlinedTextField(
                    value = code, onValueChange = { code = it }, label = { Text("Code") },
                    singleLine = true, modifier = Modifier.fillMaxWidth(),
                )
                Button(onClick = { onEmailCode(code) }, enabled = enabled && code.isNotBlank()) { Text("Sign in") }
            }
            is PairingState.ChooseMachine -> {
                Text("Choose a machine")
                if (state.machines.isEmpty()) Text("No machine is linked to this account yet.")
                state.machines.forEach { MachineRow(it, enabled, onMachine) }
            }
            else -> {
                Text("Or sign in with Fondation Connect")
                OutlinedTextField(
                    value = email, onValueChange = { email = it }, label = { Text("Email") },
                    singleLine = true, modifier = Modifier.fillMaxWidth(),
                )
                Button(onClick = { onEmail(email) }, enabled = enabled && email.contains('@')) { Text("Send a code") }
            }
        }
    }
}

@Composable
private fun MachineRow(machine: MachineView, enabled: Boolean, onMachine: (String) -> Unit) {
    Button(
        onClick = { onMachine(machine.id) },
        enabled = enabled && machine.online,
        modifier = Modifier.fillMaxWidth(),
    ) { Text(if (machine.online) machine.name else "${machine.name} (offline)") }
}
