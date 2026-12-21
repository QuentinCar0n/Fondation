package app.fondation.android

import android.content.Context
import app.fondation.android.data.KeystoreSecureStore

/** Hand-wired dependencies, created once in [FondationApp.onCreate]. The repository arrives in Task 3. */
class AppGraph(context: Context) {
    val appContext: Context = context.applicationContext
    val secureStore: KeystoreSecureStore = KeystoreSecureStore(appContext)
}
