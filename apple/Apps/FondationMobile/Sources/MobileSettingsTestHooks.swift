import Foundation
import FondationKit
import SwiftUI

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

// Lien profond de test, Debug seulement : fondation://debug/scheduled-task-picker ouvre le sélecteur
// de fil d'une tâche planifiée sans formulaire (état « Open a scheduled task form first. »).
// En Release, le modificateur ne fait rien et le lien est ignoré.
struct MSDebugDeepLinks: ViewModifier {
    @Bindable var store: FondationStoreViewModel
    @State private var missingDraftPicker = false
    @State private var about = false

    func body(content: Content) -> some View {
        #if DEBUG
        content
            .onOpenURL { url in
                guard url.scheme == "fondation", url.host == "debug" else { return }
                switch url.path {
                case "/scheduled-task-picker": missingDraftPicker = true
                // [notices] fondation://debug/notices posts sample requests; /inbox opens the inbox.
                case "/notices": AppNoticeSources.postSamples()
                case "/inbox": NoticeCenter.shared.inboxPresented = true
                // Both at once: a second link relaunches the app and the samples live in memory (NT1).
                case "/notices-inbox":
                    AppNoticeSources.postSamples()
                    NoticeCenter.shared.inboxPresented = true
                // [ui-mode] fondation://debug/about opens About (simple / advanced toggle).
                case "/about": about = true
                default: break
                }
            }
            .sheet(isPresented: $about) {
                NavigationStack { MobileAboutSettings(store: store) }
            }
            .sheet(isPresented: $missingDraftPicker) {
                NavigationStack {
                    MobileSettingsTaskThreadPicker(store: store, projectId: nil, selected: nil) { _ in }
                }
            }
        #else
        content
        #endif
    }
}

extension View {
    func msDebugDeepLinks(store: FondationStoreViewModel) -> some View { modifier(MSDebugDeepLinks(store: store)) }
}
