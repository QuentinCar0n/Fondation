package app.fondation.android.data

import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.update
import uniffi.fondation_client_core.DeviceState
import uniffi.fondation_client_core.SettingValue
import uniffi.fondation_client_core.SettingsListener
import uniffi.fondation_client_core.StateException

/**
 * The settings of this phone, in the core's [DeviceState]. The core's registry knows every key,
 * its type and its default: a key that is not in it cannot be read or written here.
 */
class SettingsStore(val state: DeviceState, private val log: (String) -> Unit = {}) {
    private val _revision = MutableStateFlow(0)

    /** Grows with each change, whoever made it. */
    val revision: StateFlow<Int> = _revision.asStateFlow()

    private val _failures = MutableSharedFlow<String>(extraBufferCapacity = 4, onBufferOverflow = BufferOverflow.DROP_OLDEST)

    /** Keys whose value could not be saved: the shell tells the user. */
    val failures: SharedFlow<String> = _failures.asSharedFlow()

    init {
        state.setSettingsListener(object : SettingsListener {
            override fun onSettingChanged(key: String) = _revision.update { it + 1 }
        })
    }

    fun bool(key: String): Boolean = (state.setting(key) as? SettingValue.Bool)?.value ?: false
    fun text(key: String): String = (state.setting(key) as? SettingValue.Text)?.value.orEmpty()
    fun int(key: String): Int = (state.setting(key) as? SettingValue.Int)?.value?.toInt() ?: 0
    fun double(key: String): Double = when (val v = state.setting(key)) {
        is SettingValue.Double -> v.value
        is SettingValue.Int -> v.value.toDouble()
        else -> 0.0
    }

    fun set(key: String, value: Boolean) = save(key) { state.setSetting(key, SettingValue.Bool(value)) }
    fun set(key: String, value: String) = save(key) { state.setSetting(key, SettingValue.Text(value)) }
    fun set(key: String, value: Int) = save(key) { state.setSetting(key, SettingValue.Int(value.toLong())) }

    /** Runs a write of the core. False when the device refused it; [failures] then holds [what]. */
    fun save(what: String, write: () -> Unit): Boolean = try {
        write()
        true
    } catch (e: StateException) {
        log("could not save $what: ${e.message}")
        _failures.tryEmit(what)
        false
    }

    /** What [read] gives now and after each change that moves it. */
    fun <T> flow(read: SettingsStore.() -> T): Flow<T> = revision.map { read() }.distinctUntilChanged()
}

/** Keys the shell itself reads; an area keeps its own next to its screens. */
object SettingKeys {
    const val COLOR_SCHEME = "fondation.mobile.colorScheme"
    const val BASE_FONT_SIZE = "fondation.mobile.baseFontSize"
    const val HAPTICS = "fondation.mobile.haptics"
    const val HIDDEN_TABS = "fondation.mobile.hiddenTabs"
    const val REVIEW_SECTION = "FondationMobile.reviewSection"
    const val SIDEBAR_VISIBLE = "fondation.ipad.sidebarVisible"
    const val INSPECTOR_WIDTH = "fondation.ipad.inspectorWidth"
    const val GROUP_BY_PROJECT = "fondation.mobile.boringSidebar"
    const val UI_MODE = "fondation.ui.mode"
}

val LocalSettings = staticCompositionLocalOf<SettingsStore> { error("no SettingsStore: wrap the content in FondationTheme") }

/** A value of the settings that follows every change. */
@Composable
fun <T> rememberSetting(read: SettingsStore.() -> T): T {
    val store = LocalSettings.current
    // Read once: the core is asked again when a setting changes, not each time the caller is drawn.
    val first = remember(store) { store.read() }
    val value by remember(store) { store.flow(read) }.collectAsStateWithLifecycle(initialValue = first)
    return value
}
