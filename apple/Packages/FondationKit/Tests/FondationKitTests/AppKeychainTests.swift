#if os(macOS)
import Foundation
import Security
import Testing
@testable import FondationHTTP
@testable import FondationKit

/// The passwords of the Mac app in the login Keychain: `AppKeychain`. All of it runs in memory.
struct AppKeychainTests {
    /// What the installed app has in the Keychain, service then account. Another name here and an update finds nothing:
    /// the person would have to pair and type the keys again.
    static let installed = [
        "com.ultra.fondation.speech deepgram",
        "com.ultra.fondation.speech elevenlabs",
        "com.ultra.fondation.speech groq",
        "com.ultra.fondation.speech openai",
        "com.ultra.fondation.speech openrouter",
        "com.ultra.fondation.speech xai",
        "com.ultra.fondation.vault client_token_http://127.0.0.1:7433",
        "com.ultra.fondation.vault readAloud.openai.apiKey",
        "com.ultra.fondation.vault sc.token.github.github.com",
    ]

    /// Saves one password of each kind the way the app does.
    static func saveAll(_ passwords: AppPasswords) throws {
        for provider in CloudSpeechProvider.allCases { #expect(CloudSpeechKeychain.setKey("k", for: provider, in: passwords)) }
        PairedClientTokens(storage: KeychainClientTokenStorage(passwords: passwords))
            .save(.init(token: "fct_1", clientId: "c", label: "l", scopes: []), for: try #require(URL(string: "http://127.0.0.1:7433")))
        KeychainVault.save(key: HostedSpeech.keychainKey, value: "k", in: passwords)
        KeychainVault.save(key: "sc.token.github.github.com", value: "k", in: passwords)
    }

    @Test func theInstalledAppKeepsEveryName() throws {
        let store = MemoryPasswordStore()
        try Self.saveAll(AppPasswords(store: store, bundleId: "com.ultra.fondation.mac"))
        #expect(store.names == Self.installed)
    }

    @Test(arguments: ["com.ultra.fondation.mac.e2e", nil]) func everyOtherBuildHasItsOwnPasswords(_ bundleId: String?) throws {
        let store = MemoryPasswordStore()
        let installed = AppPasswords(store: store, bundleId: "com.ultra.fondation.mac"), other = AppPasswords(store: store, bundleId: bundleId)
        try Self.saveAll(other)
        #expect(Set(store.names).isDisjoint(with: Self.installed))
        #expect(store.names.count == Self.installed.count)
        // What one build saves or removes is not seen by the other.
        #expect(KeychainVault.load(key: HostedSpeech.keychainKey, in: installed) == nil)
        try Self.saveAll(installed)
        for provider in CloudSpeechProvider.allCases { CloudSpeechKeychain.setKey(nil, for: provider, in: other) }
        KeychainClientTokenStorage(passwords: other).delete("client_token_http://127.0.0.1:7433")
        #expect(Set(store.names).isSuperset(of: Self.installed))
        #expect(CloudSpeechKeychain.key(.openai, in: other) == nil)
        #expect(CloudSpeechKeychain.key(.openai, in: installed) == "k")
    }

    /// The installed app finds an item by these three attributes and no other.
    @Test func anItemIsFoundByItsClassServiceAndAccount() {
        let query = SystemPasswordStore.query(service: AppKeychain.vault.service(bundleId: "com.ultra.fondation.mac"), account: "a")
        #expect(query as? [String: String] == [
            kSecClass as String: kSecClassGenericPassword as String,
            kSecAttrService as String: "com.ultra.fondation.vault",
            kSecAttrAccount as String: "a",
        ])
        #expect(AppKeychain.vault.accessible == nil)
        #expect(AppKeychain.speech.accessible == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
    }

    @Test func theInstalledAppUsesTheKeychainAndTheTestsDoNot() {
        #expect(AppPasswords.usesKeychain(bundleId: "com.ultra.fondation.mac", path: "/Applications/Fondation"))
        #expect(AppPasswords.usesKeychain(bundleId: "com.ultra.fondation.mac.e2e", path: "/tmp/Fondation.app"))
        #expect(!AppPasswords.usesKeychain(bundleId: nil, path: "/usr/bin"))
        #expect(AppPasswords.app.store is MemoryPasswordStore)
    }

    /// These files call the Keychain themselves.
    static let own: Set<String> = [
        "AppKeychain.swift",
        // The Fondation account: a build without a team signature keeps it in memory.
        "AccountKeychain.swift",
        // The data protection Keychain: each app has its own.
        "PresenceKey.swift",
        // Reads the key of another browser, when the person imports its cookies.
        "BrowserCookieReader.swift",
    ]

    @Test func noOtherSourceCallsTheKeychain() throws {
        var apple = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { apple.deleteLastPathComponent() }
        var found: Set<String> = []
        for folder in ["Apps/FondationMac/Sources", "Packages/FondationKit/Sources"] {
            let files = try #require(FileManager.default.enumerator(at: apple.appendingPathComponent(folder), includingPropertiesForKeys: nil))
            for case let file as URL in files where file.pathExtension == "swift" {
                let text = try String(contentsOf: file, encoding: .utf8)
                if text.contains("SecItem") { found.insert(file.lastPathComponent) }
                // The name of a source control token is made in the Mac app, which this package does not see.
                if file.lastPathComponent == "SourceHostDetails.swift" { #expect(text.contains(#""sc.token.\(host.id).\(tokenHost)""#)) }
            }
        }
        #expect(found == Self.own)
    }
}
#endif
