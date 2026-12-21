package app.fondation.android

import android.app.Application

class FondationApp : Application() {
    lateinit var graph: AppGraph
        private set

    override fun onCreate() {
        super.onCreate()
        graph = AppGraph(this)
        app.fondation.android.push.createNotificationChannels(this)
        // Reconnects to the registered machine, if any; the core client is created off the main thread.
        graph.repository.ensureStarted()
    }
}
