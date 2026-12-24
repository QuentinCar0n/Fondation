package app.fondation.android.ui.pairing

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.provider.Settings
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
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
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.LifecycleResumeEffect
import app.fondation.android.R
import app.fondation.android.ui.components.CapsuleButton
import app.fondation.android.ui.components.EmptyState
import app.fondation.android.ui.components.FormField
import app.fondation.android.ui.components.LinkButton
import app.fondation.android.ui.components.SheetHeader
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.HapticLevel
import app.fondation.android.ui.theme.rememberHaptics
import uniffi.fondation_client_core.pairingTexts
import uniffi.fondation_client_core.parsePairingLink

private fun cameraAllowed(context: Context) = ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED

/** The page of the app in the settings of the phone: a permission refused twice is only given there. */
fun openAppSettings(context: Context) {
    runCatching { context.startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", context.packageName, null)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }
}

/** "Scan computer QR code". [onCode] gets the first code read, or the link that was pasted, once. */
@Composable
fun ScanSheet(onClose: () -> Unit, onCode: (String) -> Unit) {
    val context = LocalContext.current
    val haptics = rememberHaptics()
    var allowed by remember { mutableStateOf(cameraAllowed(context)) }
    var refused by remember { mutableStateOf(false) }
    var read by remember { mutableStateOf(false) }
    var link by rememberSaveable { mutableStateOf("") }
    var error by remember { mutableStateOf<String?>(null) }
    val ask = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { allowed = it; refused = !it }
    LaunchedEffect(Unit) { if (!allowed) ask.launch(Manifest.permission.CAMERA) }
    // Back from the settings of the phone.
    LifecycleResumeEffect(Unit) { allowed = cameraAllowed(context); onPauseOrDispose { } }
    fun give(code: String) { if (!read) { read = true; haptics.play(HapticLevel.Confirm); onCode(code) } }
    Column(Modifier.fillMaxSize().imePadding()) {
        SheetHeader(stringResource(R.string.pair_scan_title), leading = { LinkButton(stringResource(R.string.close), onClose, weight = FontWeight.Normal) })
        Column(Modifier.widthIn(max = 560.dp).fillMaxWidth().align(Alignment.CenterHorizontally).verticalScroll(rememberScrollState()).padding(16.dp), Arrangement.spacedBy(16.dp)) {
            when {
                allowed -> QrScanner(::give, Modifier.fillMaxWidth().height(300.dp).clip(RoundedCornerShape(14.dp)), onlyPairing = false)
                refused -> Box(Modifier.fillMaxWidth().heightIn(min = 300.dp), Alignment.Center) {
                    EmptyState(stringResource(R.string.pair_camera_needed), symbol = Sym.CameraFilled, message = stringResource(R.string.pair_camera_detail), action = stringResource(R.string.pair_open_settings)) { openAppSettings(context) }
                }
                else -> Box(Modifier.fillMaxWidth().height(300.dp))
            }
            FormField(
                link, { link = it; error = null }, stringResource(R.string.pair_paste), placeholder = stringResource(R.string.pair_paste_hint), error = error,
                keyboard = KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Uri),
            )
            CapsuleButton(stringResource(R.string.pair_now), {
                if (parsePairingLink(link) == null) error = pairingTexts().linkIncomplete else give(link)
            }, Modifier.fillMaxWidth(), enabled = isPairLink(link), readable = true)
        }
    }
}
