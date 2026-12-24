package app.fondation.android.ui.pairing

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.R
import app.fondation.android.data.UiError
import app.fondation.android.ui.components.CapsuleButton
import app.fondation.android.ui.components.ErrorBlock
import app.fondation.android.ui.components.LinkButton
import app.fondation.android.ui.components.SheetHeader
import app.fondation.android.ui.components.Spinner
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.FontDesign
import app.fondation.android.ui.theme.HapticLevel
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rememberHaptics
import app.fondation.android.ui.theme.tabular
import kotlinx.coroutines.delay
import uniffi.fondation_client_core.pairingTexts
import uniffi.fondation_client_core.parsePairingLink

/** Words for a pairing that failed. Null: the machine did not answer. */
internal fun pairingFailure(e: UiError): String? = when (e) {
    UiError.Unauthorized, UiError.Revoked -> pairingTexts().linkRefused
    is UiError.Server -> e.detail.ifBlank { if (e.code == 401 || e.code == 403) pairingTexts().linkRefused else null }
    is UiError.Other -> if (e.detail == "timeout") pairingTexts().noAnswer else e.detail
    is UiError.Trust -> e.detail
    else -> null
}

/** "Your phone works with your computer": where the code is, then the scanner, then how it goes. [onPaired] runs once, after a moment on "Paired". */
@Composable
fun PairingIntro(viewModel: PairingViewModel, onClose: () -> Unit, onAddress: () -> Unit, onPaired: () -> Unit) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val haptics = rememberHaptics()
    val c = Fondation.colors
    var scanning by remember { mutableStateOf(false) }
    var notACode by remember { mutableStateOf(false) }
    LaunchedEffect(state) { if (state == PairingState.Done) { haptics.play(HapticLevel.Success); delay(800); onPaired() } }
    if (scanning) return ScanSheet({ scanning = false }) { code ->
        scanning = false
        if (parsePairingLink(code) == null) notACode = true else { notACode = false; viewModel.onLink(code) }
    }
    val working = state is PairingState.Working || state is PairingState.WaitingApproval
    Column(Modifier.fillMaxSize()) {
        SheetHeader("", leading = { LinkButton(stringResource(R.string.close), onClose, weight = FontWeight.Normal) })
        Column(Modifier.weight(1f).fillMaxWidth().verticalScroll(rememberScrollState()), horizontalAlignment = Alignment.CenterHorizontally) {
            Column(Modifier.widthIn(max = 520.dp).fillMaxWidth().padding(start = 24.dp, end = 24.dp, top = 8.dp, bottom = 24.dp), Arrangement.spacedBy(20.dp), Alignment.CenterHorizontally) {
                Symbol(Sym.Device, 44, tint = c.muted)
                Text(stringResource(R.string.title_your_phone_works_with_your_mac), Modifier.semantics { heading() }, style = Type.dynamic(22, FontWeight.Bold), color = c.fg, textAlign = TextAlign.Center)
                Text(stringResource(R.string.pair_intro), style = Type.dynamic(17), color = c.muted, textAlign = TextAlign.Center)
                Column(Modifier.fillMaxWidth().background(c.fg.copy(alpha = 0.05f), RoundedCornerShape(18.dp)).padding(16.dp), Arrangement.spacedBy(14.dp)) {
                    Step(1, R.string.pair_step1, R.string.pair_step1_detail)
                    Step(2, R.string.pair_step2, R.string.pair_step2_detail)
                    Step(3, R.string.pair_step3, R.string.pair_step3_detail)
                }
                when (val s = state) {
                    is PairingState.WaitingApproval -> { ApprovalCode(s.verificationCode); Connecting() }
                    PairingState.Working -> Connecting()
                    PairingState.Done -> Row(Modifier.semantics(mergeDescendants = true) { liveRegion = LiveRegionMode.Polite }, Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
                        Symbol(Sym.CheckCircleFilled, 18, tint = c.emerald)
                        Text(stringResource(R.string.pair_done), style = Type.dynamic(17, FontWeight.SemiBold), color = c.emerald)
                    }
                    else -> {
                        val failure = if (notACode) stringResource(R.string.pair_not_a_code) else (s as? PairingState.Failed)?.let { pairingFailure(it.error) ?: stringResource(R.string.pair_no_answer) }
                        failure?.let { ErrorBlock(stringResource(R.string.pair_didnt_work), cause = it, onRetry = { scanning = true }) }
                    }
                }
            }
        }
        Column(Modifier.widthIn(max = 520.dp).fillMaxWidth().align(Alignment.CenterHorizontally).padding(horizontal = 24.dp, vertical = 12.dp), Arrangement.spacedBy(8.dp), Alignment.CenterHorizontally) {
            CapsuleButton(
                stringResource(if (state == PairingState.Idle && !notACode) R.string.pair_scan else R.string.pair_scan_again), { scanning = true }, Modifier.fillMaxWidth(), symbol = Sym.QrCode,
                enabled = !working && state != PairingState.Done, readable = true,
            )
            LinkButton(stringResource(R.string.pair_by_address), onAddress, weight = FontWeight.Normal)
        }
    }
}

@Composable
private fun Step(n: Int, title: Int, detail: Int) {
    val c = Fondation.colors
    val t = stringResource(title)
    val d = stringResource(detail)
    val spoken = stringResource(R.string.pair_step_spoken, n, t, d)
    Row(Modifier.clearAndSetSemantics { contentDescription = spoken }, Arrangement.spacedBy(12.dp)) {
        Box(Modifier.size(26.dp).background(c.primary.copy(alpha = 0.18f), CircleShape), Alignment.Center) { Text("$n", style = Type.scaled(15, FontWeight.SemiBold).tabular(), color = c.fg) }
        Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(t, style = Type.dynamic(17, FontWeight.SemiBold), color = c.fg)
            Text(d, style = Type.dynamic(15), color = c.muted)
        }
    }
}

@Composable
private fun Connecting() = Row(Modifier.semantics(mergeDescendants = true) { liveRegion = LiveRegionMode.Polite }, Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
    Spinner()
    Text(stringResource(R.string.pair_connecting), style = Type.dynamic(15), color = Fondation.colors.muted)
}

/** The code both screens show while the machine asks its user. */
@Composable
fun ApprovalCode(code: String) = Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(10.dp)) {
    val c = Fondation.colors
    val spoken = stringResource(R.string.pair_code_spoken, code.toList().joinToString(" "))
    Text(stringResource(R.string.pair_approve), style = Type.dynamic(17, FontWeight.SemiBold), color = c.fg)
    Text(code, Modifier.semantics { contentDescription = spoken; liveRegion = LiveRegionMode.Assertive }, style = Type.dynamic(34, FontWeight.SemiBold, FontDesign.Monospaced).copy(letterSpacing = 8.sp), color = c.fg)
    Text(stringResource(R.string.pair_same_code), style = Type.dynamic(15), color = c.muted)
}
