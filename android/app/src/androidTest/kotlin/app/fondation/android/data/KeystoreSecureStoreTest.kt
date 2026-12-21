package app.fondation.android.data

import android.content.Context
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Before
import org.junit.Test

class KeystoreSecureStoreTest {
    private val context: Context = InstrumentationRegistry.getInstrumentation().targetContext
    private val prefs get() = context.getSharedPreferences("fondation_secure", Context.MODE_PRIVATE)

    @Before
    fun clean() {
        prefs.edit().clear().commit()
    }

    @After
    fun cleanAfter() {
        prefs.edit().clear().commit()
    }

    @Test
    fun setThenGetReturnsValue() {
        val store = KeystoreSecureStore(context)
        store.set("token", "s3cret-value")
        assertEquals("s3cret-value", store.get("token"))
        assertNull(store.get("missing"))
    }

    @Test
    fun removeThenGetReturnsNull() {
        val store = KeystoreSecureStore(context)
        store.set("token", "abc")
        store.remove("token")
        assertNull(store.get("token"))
    }

    @Test
    fun valueIsNotStoredInClear() {
        val store = KeystoreSecureStore(context)
        val secret = "plain-text-marker-12345"
        store.set("token", secret)
        val raw = prefs.all.values.joinToString("|") + prefs.all.keys.joinToString("|")
        assertNotNull(prefs.all["token"])
        assertFalse(raw.contains(secret))
    }

    @Test
    fun survivesNewInstance() {
        KeystoreSecureStore(context).set("token", "persisted")
        assertEquals("persisted", KeystoreSecureStore(context).get("token"))
    }
}
