import FondationKit
import MessageUI
import SwiftUI
import UIKit

// Help and support in iOS settings (launch work): where the Mac stands, pairing, help topics
// (FondationKit HelpTopics, the same as the Mac's Help window), "Report a problem" (mail with a
// redacted diagnostics file) and "Contact support". Addresses: FondationKit `FondationSupport`.

/// "Help & support" group of Settings > About, and the "Help" page reached by search.
struct MobileHelpSection: View {
    @Bindable var store: FondationStoreViewModel
    var body: some View {
        MSSection("Help & support") {
            MSLinkRow(icon: "questionmark.circle", label: "Help") { MobileHelpPage(store: store) }
                .accessibilityIdentifier("fd.help.open")
        }
    }
}

struct MobileHelpPage: View {
    @Bindable var store: FondationStoreViewModel
    @State private var pairing = false
    @State private var composing: MobileSupportMail?
    @State private var sharing: URL?
    @State private var preparing = false
    @State private var failure: String?
    @Environment(\.openURL) private var openURL

    var body: some View {
        MSPage(spacing: 21) {
            MSSection("Your Mac") { macStatus }
            MSSection("Topics") {
                ForEach(Array(HelpTopics.all.enumerated()), id: \.element.id) { i, t in
                    MSLinkRow(icon: t.symbol, label: t.title, separated: i > 0) { MobileHelpTopicPage(topic: t) }
                        .accessibilityIdentifier("fd.help.topic.\(t.id)")
                }
            }
            MSSection("Support", footer: "Nothing is sent until you send it.",
                      info: "The report is the Export diagnostics zip: app versions, the connection state, your Mac's health summary and recent errors. Tokens, keys, passwords, email addresses and names are removed. Nothing is sent until you send it.") {
                MSActionRow(icon: "exclamationmark.bubble", label: preparing ? "Preparing report…" : "Report a problem",
                            disabled: preparing, chevron: false) { Task { await report() } }
                    .accessibilityIdentifier("fd.help.report")
                MSActionRow(icon: "envelope", label: "Contact support", separated: true, chevron: false) { contact() }
                if FondationSupport.isHelpURLConfigured {
                    MSActionRow(icon: "safari", label: "Online help", separated: true, chevron: false) { openURL(FondationSupport.helpURL) }
                }
            }
            if let failure {
                FInlineError("Couldn't prepare the report", detail: failure, retry: { Task { await report() } })
                    .padding(.horizontal, 4)
            }
        }
        .msPageChrome("Help")
        .accessibilityIdentifier("fd.help.page")
        .sheet(isPresented: $pairing) { MobilePairingIntro(store: store) }
        .sheet(item: $composing) { mail in MobileMailComposer(mail: mail).ignoresSafeArea() }
        .sheet(item: Binding(get: { sharing.map(SharedFile.init) }, set: { if $0 == nil { sharing = nil } })) { f in
            MobileSupportShareSheet(items: [FondationSupport.reportBodyTemplate, f.url])
        }
    }

    /// No Mac paired, paired but unreachable, or connected: one clear line and the next action.
    @ViewBuilder private var macStatus: some View {
        let saved = MobileEnvironmentStore.shared.saved
        if store.isConnected {
            MSRowLayout(icon: "checkmark.circle", label: store.shell?.environment.name ?? "Mac", detail: "Connected")
                .accessibilityElement(children: .combine)
            MSActionRow(icon: "qrcode.viewfinder", label: "Pair another Mac", separated: true) { pairing = true }
        } else if saved.isEmpty && !AccountStore.shared.isSignedIn {
            MSRowLayout(icon: "desktopcomputer.trianglebadge.exclamationmark", label: "No Mac paired",
                        description: "Pair this iPhone with Fondation on your Mac to see your chats.")
                .accessibilityElement(children: .combine)
            MSActionRow(icon: "qrcode.viewfinder", label: "Pair with your Mac", separated: true) { pairing = true }
        } else {
            MSRowLayout(icon: "wifi.exclamationmark", label: "Can't reach your Mac",
                        description: "Check that the Mac is awake with Fondation open, and on the same network or Fondation Connect.")
                .accessibilityElement(children: .combine)
            MSLinkRow(icon: "wrench.and.screwdriver", label: "Connection problems", separated: true) {
                MobileHelpTopicPage(topic: HelpTopics.connection)
            }
            MSActionRow(icon: "qrcode.viewfinder", label: "Pair again", separated: true) { pairing = true }
        }
    }

    private struct SharedFile: Identifiable {
        let url: URL
        var id: String { url.path }
    }

    private func report() async {
        preparing = true
        defer { preparing = false }
        failure = nil
        let file: URL
        do {
            // The same zip as Crash reports > Export diagnostics (DiagnosticsExport), plus the summary.
            var extra: [DiagnosticsExport.Attachment] = []
            if store.isConnected, let daemon = await DiagnosticsExport.daemonAttachment(baseURL: store.baseURL) { extra.append(daemon) }
            file = try await MobileDiagnostics.build(store: store).makeZip(extra: extra)
        } catch {
            failure = error.localizedDescription
            return
        }
        if FondationSupport.isEmailConfigured && MFMailComposeViewController.canSendMail() {
            composing = MobileSupportMail(subject: FondationSupport.reportSubject(platform: "iOS", version: MobileDiagnostics.version),
                                          body: FondationSupport.reportBodyTemplate, attachment: file)
        } else {
            // No Mail account or no support address yet: share the file (Mail, Messages, Files…).
            sharing = file
        }
    }

    private func contact() {
        let subject = "Fondation support (iOS \(MobileDiagnostics.version))"
        if FondationSupport.isEmailConfigured && MFMailComposeViewController.canSendMail() {
            composing = MobileSupportMail(subject: subject, body: "", attachment: nil)
        } else if let mailto = FondationSupport.mailtoURL(subject: subject, body: "") {
            openURL(mailto)
        } else if FondationSupport.isSupportURLConfigured {
            openURL(FondationSupport.supportURL)
        } else {
            failure = "The support contact is not set yet. Use Report a problem to share a diagnostics file."
        }
    }
}

struct MobileHelpTopicPage: View {
    let topic: HelpTopic
    @Environment(\.openURL) private var openURL
    var body: some View {
        MSPage(spacing: 14) {
            ForEach(Array(topic.paragraphs.enumerated()), id: \.offset) { _, p in
                Text((try? AttributedString(markdown: p, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(p))
                    .font(.body)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .padding(.horizontal, 4)
            }
            if FondationSupport.isHelpURLConfigured {
                Button("Read more online") { openURL(topic.onlineURL) }.padding(.horizontal, 4)
            }
        }
        .msPageChrome(topic.title)
    }
}

// MARK: - Diagnostics

/// The iPhone summary: versions, connection, the Mac's health summary when connected. Logs come
/// from DiagnosticsExport (the daemon's export when connected); the zip redacts everything.
@MainActor
enum MobileDiagnostics {
    static var version: String {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let b = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return b.map { "\(v) (\($0))" } ?? v
    }

    static func build(store: FondationStoreViewModel) async -> SupportDiagnosticsReport {
        if store.isConnected {
            await store.refreshAdminData()
            await store.refreshProviders()
        }
        var r = SupportDiagnosticsReport(platform: "iOS")
        let device = UIDevice.current
        r.add("App", pairs: [
            ("version", version),
            ("system", "\(device.systemName) \(device.systemVersion)"),
            ("device", device.userInterfaceIdiom == .pad ? "iPad" : "iPhone"),
            ("interface", UIMode.current.rawValue),
        ])
        r.add("Connection", pairs: [
            ("connected", store.isConnected ? "yes" : "no"),
            ("saved computers", "\(MobileEnvironmentStore.shared.saved.count)"),
            ("Fondation Connect", AccountStore.shared.isSignedIn ? "signed in" : "signed out"),
            ("pairing notice", store.pairingNotice),
        ])
        r.add("Mac service", SupportDiagnosticsReport.daemonLines(connected: store.isConnected, report: store.diagnostics,
                                                                 lastError: store.lastError))
        r.add("Agents on the Mac", SupportDiagnosticsReport.providerLines(store.providers))
        return r
    }
}

// MARK: - Mail and share sheets

struct MobileSupportMail: Identifiable {
    let id = UUID()
    let subject: String
    let body: String
    let attachment: URL?
}

struct MobileMailComposer: UIViewControllerRepresentable {
    let mail: MobileSupportMail
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator { Coordinator { dismiss() } }

    func makeUIViewController(context: Context) -> MFMailComposeViewController {
        let vc = MFMailComposeViewController()
        vc.mailComposeDelegate = context.coordinator
        vc.setToRecipients([FondationSupport.email])
        vc.setSubject(mail.subject)
        vc.setMessageBody(mail.body, isHTML: false)
        if let url = mail.attachment, let data = try? Data(contentsOf: url) {
            vc.addAttachmentData(data, mimeType: "application/zip", fileName: url.lastPathComponent)
        }
        return vc
    }

    func updateUIViewController(_ vc: MFMailComposeViewController, context: Context) {}

    final class Coordinator: NSObject, MFMailComposeViewControllerDelegate {
        let done: () -> Void
        init(done: @escaping () -> Void) { self.done = done }
        func mailComposeController(_ controller: MFMailComposeViewController, didFinishWith result: MFMailComposeResult, error: Error?) {
            done()
        }
    }
}

struct MobileSupportShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
