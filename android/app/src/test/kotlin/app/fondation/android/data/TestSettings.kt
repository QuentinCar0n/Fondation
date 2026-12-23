package app.fondation.android.data

import java.nio.file.Files
import uniffi.fondation_client_core.DeviceState

/** The real settings of the core, in a folder of their own. */
fun testSettings(): SettingsStore {
    val folder = Files.createTempDirectory("settings").toFile()
    Runtime.getRuntime().addShutdownHook(Thread { folder.deleteRecursively() })
    return SettingsStore(DeviceState.open(folder.path))
}
