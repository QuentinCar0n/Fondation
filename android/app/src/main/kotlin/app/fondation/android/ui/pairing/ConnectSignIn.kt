package app.fondation.android.ui.pairing

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import app.fondation.android.ui.components.CapsuleButton
import app.fondation.android.ui.components.FormField
import app.fondation.android.ui.components.ListRow
import app.fondation.android.ui.components.RowGroup
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type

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
    val c = Fondation.colors
    Column(modifier, verticalArrangement = Arrangement.spacedBy(12.dp)) {
        when (state) {
            is PairingState.EmailCodeSent -> {
                Text("We sent a code to ${state.email}.", style = Type.dynamic(15), color = c.fg)
                FormField(code, { code = it }, "Code", keyboard = KeyboardOptions(keyboardType = KeyboardType.Number))
                CapsuleButton("Sign in", { onEmailCode(code) }, enabled = enabled && code.isNotBlank(), readable = true)
            }
            is PairingState.ChooseMachine -> {
                Text("Choose a machine", style = Type.scaled(18, FontWeight.Bold), color = c.fg)
                if (state.machines.isEmpty()) Text("No machine is linked to this account yet.", style = Type.dynamic(15), color = c.muted)
                else RowGroup(rows = state.machines.map { m ->
                    { ListRow(m.name, symbol = Sym.Computer, value = if (m.online) null else "offline", chevron = m.online, enabled = enabled && m.online, onClick = { onMachine(m.id) }) }
                })
            }
            else -> {
                Text("Or sign in with Fondation Connect", style = Type.scaled(16, FontWeight.SemiBold), color = c.fg)
                FormField(email, { email = it }, "Email", keyboard = KeyboardOptions(keyboardType = KeyboardType.Email))
                CapsuleButton("Send a code", { onEmail(email) }, enabled = enabled && email.contains('@'), readable = true)
            }
        }
    }
}
