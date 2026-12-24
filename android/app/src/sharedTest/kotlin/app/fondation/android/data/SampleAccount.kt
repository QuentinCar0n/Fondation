package app.fondation.android.data

import uniffi.fondation_client_core.AccountDevice
import uniffi.fondation_client_core.AccountHost
import uniffi.fondation_client_core.AccountIdentity
import uniffi.fondation_client_core.AccountOverview
import uniffi.fondation_client_core.AccountProfile

/** An account of the tests: invented people and machines. */
object SampleAccount {
    private const val MARCH = 1_772_000_000_000L

    fun host(id: String, name: String, online: Boolean = true, os: String = "macos", code: String = "ABCD-EFGH") =
        AccountHost(id, name, os, "arm64", "1.4.0", code, online, "192.0.2.4", MARCH, MARCH, null)

    fun device(id: String, name: String, platform: String = "ios", status: String = "approved", current: Boolean = false) =
        AccountDevice(id, name, platform, status, "4821-7730", MARCH, MARCH, null, current)

    fun overview(approved: Boolean = true, hosts: List<AccountHost> = listOf(host("h1", "Studio"), host("h2", "Build box", online = false, os = "linux")), requests: List<AccountHost> = emptyList()) = AccountOverview(
        AccountProfile(
            "acc1", "Sam Rivers", "sam@example.com", "d9", "9F2C-41AA-7E03",
            listOf(AccountIdentity("i1", "email", "sam@example.com", "sam@example.com"), AccountIdentity("i2", "github", "samrivers", null)), "d1", approved, "7730-4821", null, null,
        ),
        listOf(device("d1", "Pixel", "android", current = true), device("d2", "Travel tablet", status = "pending")), hosts, 5u, hosts.size.toUInt(), null, requests,
    )
}
