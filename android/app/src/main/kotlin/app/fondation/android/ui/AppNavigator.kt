package app.fondation.android.ui

import uniffi.fondation_client_core.ConnectionState

/** First destination: the home screen (shell from the cache) when a machine was chosen (paired or Connect). */
fun startRoute(hasMachine: Boolean): String = if (hasMachine) Routes.HOME else Routes.PAIRING

/** Final connection states send the user back to pairing; every other state stays where it is. */
fun routeFor(state: ConnectionState): String? = when (state) {
    ConnectionState.REVOKED,
    ConnectionState.SIGN_IN_REQUIRED,
    ConnectionState.ACCOUNT_ROOT_CHANGED,
    ConnectionState.INCOMPATIBLE -> Routes.PAIRING
    ConnectionState.OFFLINE,
    ConnectionState.CONNECTING,
    ConnectionState.ONLINE -> null
}

/** Why the user lands on pairing, one text per final state. */
fun pairingMessage(state: ConnectionState): String? = when (state) {
    ConnectionState.REVOKED -> "This device was removed from your computer. Pair it again."
    ConnectionState.SIGN_IN_REQUIRED -> "Your session expired. Sign in again."
    ConnectionState.ACCOUNT_ROOT_CHANGED -> "The account of this computer changed. Pair it again."
    ConnectionState.INCOMPATIBLE -> "This app version is not compatible with your computer. Update the app or Fondation."
    ConnectionState.OFFLINE,
    ConnectionState.CONNECTING,
    ConnectionState.ONLINE -> null
}
