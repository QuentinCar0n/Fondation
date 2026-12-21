package app.fondation.android.ui

object Routes {
    const val HOME = "home"
    const val CHATS = "chats"
    const val THREAD = "thread/{threadId}"
    const val PAIRING = "pairing"
    const val MACHINE = "machine"

    fun thread(id: String): String = "thread/$id"
}
