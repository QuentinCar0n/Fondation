package app.fondation.android.ui

import uniffi.fondation_client_core.ConnectionState
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull

class AppNavigatorTest {
    @Test fun terminalStatesRouteToPairing() {
        val terminal = listOf(
            ConnectionState.REVOKED,
            ConnectionState.SIGN_IN_REQUIRED,
            ConnectionState.ACCOUNT_ROOT_CHANGED,
            ConnectionState.INCOMPATIBLE,
        )
        for (s in terminal) {
            assertEquals(Routes.PAIRING, routeFor(s), s.name)
            assertNotNull(pairingMessage(s), s.name)
        }
        assertEquals(terminal.size, terminal.mapNotNull { pairingMessage(it) }.toSet().size)
    }

    @Test fun onlineAndOfflineStay() {
        for (s in listOf(ConnectionState.ONLINE, ConnectionState.OFFLINE, ConnectionState.CONNECTING)) {
            assertNull(routeFor(s), s.name)
            assertNull(pairingMessage(s), s.name)
        }
    }

    @Test fun noEndpointStartsOnPairing() {
        assertEquals(Routes.PAIRING, startRoute(false))
        assertEquals(Routes.HOME, startRoute(true))
    }
}
