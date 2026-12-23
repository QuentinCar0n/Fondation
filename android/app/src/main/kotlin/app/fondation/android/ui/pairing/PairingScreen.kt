package app.fondation.android.ui.pairing

import android.Manifest
import android.content.pm.PackageManager
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.data.UiError
import app.fondation.android.ui.components.ButtonKind
import app.fondation.android.ui.components.CapsuleButton
import app.fondation.android.ui.components.FondationPage
import app.fondation.android.ui.components.FormField
import app.fondation.android.ui.components.Spinner
import app.fondation.android.ui.components.Wordmark
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Shapes
import app.fondation.android.ui.theme.Type

/** [link]: a pairing link that opened the app. It fills the field: only the Pair button uses it. */
@Composable
fun PairingScreen(
    viewModel: PairingViewModel,
    onDone: () -> Unit,
    modifier: Modifier = Modifier,
    notice: String? = null,
    link: String? = null,
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    LaunchedEffect(state) { if (state == PairingState.Done) onDone() }

    val context = LocalContext.current
    var cameraGranted by remember {
        mutableStateOf(
            ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED,
        )
    }
    val askCamera = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { cameraGranted = it }
    LaunchedEffect(Unit) { if (!cameraGranted) askCamera.launch(Manifest.permission.CAMERA) }

    var pasted by rememberSaveable(link) { mutableStateOf(link.orEmpty()) }
    val busy = state is PairingState.Working || state is PairingState.WaitingApproval ||
        state is PairingState.WaitingDeviceApproval

    val c = Fondation.colors
    val body = Type.dynamic(15)
    FondationPage(modifier, title = { Wordmark() }) { padding ->
        Box(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(padding), Alignment.TopCenter) {
            Column(Modifier.widthIn(max = 560.dp).fillMaxWidth().padding(16.dp), Arrangement.spacedBy(16.dp)) {
                Text("Pair with your computer", style = Type.heading(28, FontWeight.Bold), color = c.fg)
                notice?.let { Text(it, style = body, color = c.danger) }
                Text("Scan the pairing code shown by Fondation on your computer.", style = body, color = c.muted)
                if (cameraGranted) {
                    QrScanner(
                        onLink = { if (!busy && state !is PairingState.Done) viewModel.onLink(it) },
                        modifier = Modifier.fillMaxWidth().height(280.dp).clip(Shapes.card),
                    )
                } else {
                    Text("Allow camera access to scan the code, or paste the link below.", style = body, color = c.muted)
                    CapsuleButton("Allow camera", { askCamera.launch(Manifest.permission.CAMERA) }, kind = ButtonKind.Secondary)
                }
                FormField(pasted, { pasted = it }, "Or paste the pairing link", placeholder = "fondation://pair?...")
                CapsuleButton("Pair", { viewModel.onCode(pasted) }, enabled = !busy && pasted.isNotBlank(), readable = true)

                when (val s = state) {
                    PairingState.Working -> Spinner()
                    is PairingState.WaitingApproval -> {
                        Text("Approve this device on your computer. It shows the code:", style = body, color = c.fg)
                        Text(s.verificationCode, style = Type.dynamic(34, FontWeight.Bold), color = c.fg)
                    }
                    is PairingState.WaitingDeviceApproval -> {
                        Text("Approve this device in Fondation on a device already signed in to your account.", style = body, color = c.fg)
                        s.approvalCode?.let {
                            Text("It shows the code:", style = body, color = c.fg)
                            Text(it, style = Type.dynamic(34, FontWeight.Bold), color = c.fg)
                        }
                        Spinner()
                        CapsuleButton("I approved it, continue", viewModel::onCheckApproval, kind = ButtonKind.Secondary)
                    }
                    is PairingState.Failed -> Text(message(s.error), style = body, color = c.danger)
                    is PairingState.ChooseMachine -> s.error?.let { Text(message(it), style = body, color = c.danger) }
                    else -> {}
                }
                if (state !is PairingState.WaitingDeviceApproval) {
                    ConnectSignIn(state, !busy, viewModel::onEmail, viewModel::onEmailCode, viewModel::onMachine)
                }
                Text(
                    "Notifications on this phone need Fondation Connect. A device paired on the local network only gets no push.",
                    style = Type.dynamic(13), color = c.muted,
                )
            }
        }
    }
}

private fun message(error: UiError): String = when (error) {
    UiError.Network -> "Could not reach the server. Check your connection and try again."
    UiError.Unauthorized -> "The code or link was refused."
    UiError.Revoked -> "This device was removed. Pair it again."
    is UiError.Other -> if (error.detail == "timeout") "Nobody approved this device in time. Try again." else error.detail
    is UiError.Server -> "The server answered an error (${error.code}). ${error.detail}"
    is UiError.Trust -> "Could not verify the server identity. ${error.detail}"
    else -> "Something went wrong. Try again."
}
