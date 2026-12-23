package app.fondation.android.data

import java.nio.file.Files
import uniffi.fondation_client_core.DeviceState

/** The real settings of the core, in a folder of their own. */
fun testSettings(): SettingsStore = SettingsStore(DeviceState.open(Files.createTempDirectory("settings").toString()))
