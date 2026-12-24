import FondationKit
import SwiftUI

/// The content of the window. The App owns the store and the voice controller and passes them in. This is
/// a view, and not the closure of the WindowGroup, because it reads the store. Crash reports show that
/// closure evaluated again on SwiftUI's render thread, where its main-actor check ends the app; the likely
/// trigger is a change of the store during a transition.
struct MobileAppRoot: View {
    let store: FondationStoreViewModel
    let voice: VoiceController
    /// Settings > Appearance > Text size: the agent's replies in every thread.
    @AppStorage(MobilePref.baseFontSize.key) private var baseFontSize = MobilePref.defaultBaseFontSize

    var body: some View {
        // Coque (voir MobileShell.swift). L'ancienne vue reste disponible avec FONDATION_LEGACY_UI=1.
        Group {
            if ProcessInfo.processInfo.environment["FONDATION_LEGACY_UI"] == "1" {
                FondationMobileRootView(store: store, voice: voice)
            } else if UserDefaults.standard.string(forKey: "FONDATION_WEB_SHELL") == "1" {
                MobileShellView(store: store, voice: voice)
            } else if PadShell.enabled {
                // iPad : onglets adaptables en barre latérale (Pad/PadRoot.swift).
                PadRoot(store: store, voice: voice)
            } else {
                // Référence : app iOS native (onglets + pile), voir MobileNativeRoot.swift.
                MobileNativeRoot(store: store, voice: voice)
            }
        }
        // [notices] One place for requests: banner at the top, inbox sheet (FondationKit).
        .overlay { NoticeSurfaceHost() }
        .protocolCompatibilityBanner(store) // other device too old or too new (FondationKit WireCompatibility.swift)
        .benchReduceMotion() // -FONDATION_REDUCE_MOTION 1, Debug only (FondationKit Motion.swift)
        .task { ChatPerfProbe.startIfRequested(store: store) } // perf bench, inert without FONDATION_PERF_PROBE
        .environment(\.providerMarks, ProviderMarks(store.providers)) // badge des comptes (lignes de fil)
        .environment(\.timelineReplyScale, CGFloat(MobilePref.replyScale(baseFontSize: baseFontSize)))
        .mobileTextStyle() // Font, Monospace font, Code font size, Render math (MobileTextStyle.swift)
        // Logo des lignes "Context handoff" (TimelineHandoffRow, FondationKit).
        .environment(\.timelineProviderLogo, TimelineProviderLogo { _, driver, size in
            AnyView(MobileProviderLogo(provider: driver, size: size))
        })
        .mobileAccountRoot(store: store) // [account] deep links, tunnel restore, device approval alert
        .onChange(of: store.baseURL) { _, url in MobileActiveEnvironment.save(url) } // [connect]
        .deviceConnectorsHost(baseURL: store.baseURL) // [connectors] canal fondation-device et invites d'approbation
        .msDebugDeepLinks(store: store) // [ios-settings] liens de test, Debug seulement
        .msDictationLive(store: store) // [voice] Live Activity de dictée, alertes micro, dictées enregistrées
        .mobileWidgetPublisher(store: store) // [ios-parity2] widgets Agents et Usage, raccourcis de l'icône
        .mobileWhatsNew(store: store) // release notes, once per edition (MobileWhatsNew.swift)
        .mobilePairingHost(store: store) // pairing links, -FONDATION_SCREEN pair, "pair again" (MobilePairing.swift)
        .task {
            // iOS navigates by pushed routes: the store must never pick a thread on its own.
            // Without this, the first shell after launch selected the latest thread and the
            // "New chat" opening screen turned into that chat.
            store.draftRequested = true
            store.startSync()
            MobileDictation.shared.bind(store) // [voice] moteurs Mac et cloud via l'environnement connecté
            // A dictation goes first: what waits for it says so.
            MediaPlayback.onRefused = { MobileToastCenter.shared.info($0) }
            VoiceController.onError = { MobileToastCenter.shared.info($0) }
            MSNotifier.shared.start(store)
            // [notices] Device approvals, pairing requests, connection: one notice center.
            AppNoticeSources.start(store: store) { [store] in store.shell?.environment.name ?? "your Mac" }
            MSTurnActivity.shared.start(store) // [connect] Live Activity locale du tour en cours
            MobileBotActivity.shared.start(store) // [bots] Live Activity of a bot at work, Stop = global stop
            // [browser] "Prendre la main" ouvre l'écran Browser sur l'onglet ; notification d'intervention.
            PreviewStreamRouter.open = { tab in MobileScreens.push(.browser(tabId: tab)) }
            BrowserInterventionNotifier.shared.start(store)
            MobileThreadA11yDump.startIfRequested() // [ios-threads] test hook, off unless -FONDATION_A11Y_HINT_DUMP 1
        }
    }
}
