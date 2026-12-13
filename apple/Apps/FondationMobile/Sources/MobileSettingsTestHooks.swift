import Foundation

// Réglages de test des pages Settings (captures robot des états rares ou d'échec).
// Argument de lancement `-FONDATION_SETTINGS_TEST "jeton1,jeton2"` (ou variable d'environnement).
// Builds Debug seulement : en Release, aucun jeton n'est lu.
//
// Jetons :
//   providers-limited, providers-discovering, providers-fail, provider-email
//   crash-loading, crash-unavailable, crash-empty, crash-records
//   speech-models, speech-fail, speech-empty, speech-unmanaged
//   speech-download-fail, speech-select-fail, speech-cancel-fail
//   cloud-keys-fail, cloud-models-fail, cloud-key-unsupported, cloud-save-fail
//   tts-local, tts-word-timing, tts-key-missing
//   repos-fail, repos-max3, tracker-fail, scan-fail
//   env-update, env-action-fail, provider-update, storage-unavailable
//   notif-fail, notif-register-fail, project-fail, pair-fail, voice-error
//   test-keychain (stockage d'identifiants de test hors trousseau), docs-open-fail
enum MSTest {
    static let tokens: Set<String> = {
        #if DEBUG
        let raw = ProcessInfo.processInfo.environment["FONDATION_SETTINGS_TEST"]
            ?? UserDefaults.standard.string(forKey: "FONDATION_SETTINGS_TEST") ?? ""
        return Set(raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
        #else
        return []
        #endif
    }()

    static func on(_ token: String) -> Bool { tokens.contains(token) }
}
