import FondationKit
import SwiftUI

// First launch on iPhone (launch work): explains that the phone drives a Mac, says where the code
// is on the Mac, then opens the scanner. Waiting, approval code, failure and success are said in
// the sheet itself, not in alerts. Opened by "Pair this iPhone" on the welcome screen and from
// Settings > About > Help & support.

struct MobilePairingIntro: View {
    @Bindable var store: FondationStoreViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var scanning = false
    @State private var byAddress = false
    @State private var phase: Phase = .intro

    enum Phase: Equatable {
        case intro
        case pairing
        case failed(String)
        case paired
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Image(systemName: "laptopcomputer.and.iphone")
                        .font(.system(size: 44, weight: .regular))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 8)
                        .accessibilityHidden(true)
                    Text("Your iPhone works with your Mac")
                        .font(.title2.weight(.bold))
                        .frame(maxWidth: .infinity)
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                        // On the title, not the sheet: an id on a container replaces the buttons' own ids.
                        .accessibilityIdentifier("fd.onboarding.pairIntro")
                    Text("Agents run on your Mac. This app lets you follow and answer them from anywhere.")
                        .font(.body).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                    steps
                    status
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
            }
            .safeAreaInset(edge: .bottom) { buttons }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }.accessibilityIdentifier("fd.onboarding.pairIntro.close")
                }
            }
        }
        .sheet(isPresented: $scanning) { QRScannerSheet { uri in pair(uri) } }
        .sheet(isPresented: $byAddress) { MobileAddEnvironmentSheet(store: store) }
        .onChange(of: store.isConnected) { _, connected in
            if connected && phase == .pairing { succeed() }
        }
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: 14) {
            step(1, "On your Mac, open Fondation", "No Mac app yet? Get it from the Fondation website first.")
            step(2, "Show the pairing code", "Settings > About > Mobile app > iPhone and iPad, or the Phone step of the welcome guide.")
            step(3, "Scan it with this iPhone", "If the Mac asks, check that both screens show the same code.")
        }
        .padding(16)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func step(_ n: Int, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(n)").font(.subheadline.weight(.semibold)).monospacedDigit()
                .frame(width: 26, height: 26)
                .background(.tint.opacity(0.18), in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.semibold))
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Step \(n), \(title). \(detail)")
    }

    @ViewBuilder private var status: some View {
        switch phase {
        case .intro:
            EmptyView()
        case .pairing:
            VStack(spacing: 10) {
                if let code = store.pairingApprovalCode {
                    Text("Approve on your Mac").font(.headline)
                    Text(code).font(.system(size: 34, weight: .semibold, design: .monospaced)).tracking(8)
                        .accessibilityLabel("Code \(code.map(String.init).joined(separator: " "))")
                        .accessibilityIdentifier("fd.pair.approvalCode")
                    Text("The same code shows on your Mac.").font(.subheadline).foregroundStyle(.secondary)
                }
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Connecting to your Mac…").font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        case .failed(let message):
            FInlineError("Pairing didn't work", detail: message, retry: { scanning = true })
        case .paired:
            Label("Paired", systemImage: "checkmark.circle.fill")
                .font(.headline).foregroundStyle(.green)
                .symbolEffect(.bounce, value: phase)
                .frame(maxWidth: .infinity)
        }
    }

    private var buttons: some View {
        VStack(spacing: 8) {
            Button {
                scanning = true
            } label: {
                Label(phase == .intro ? "Scan the code on your Mac" : "Scan again", systemImage: "qrcode.viewfinder")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 50)
            }
            .fAccentProminentButton(glass: false)
            .buttonBorderShape(.capsule)
            .disabled(phase == .pairing || phase == .paired)
            .accessibilityIdentifier("fd.pairIntro.scan")
            Button("Enter an address instead") { byAddress = true }
                .accessibilityIdentifier("fd.pairIntro.address")
                .font(.subheadline)
                .frame(minHeight: 44)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
        .background(.bar)
    }

    private func pair(_ uri: String) {
        guard let link = PairingLink.parse(uri) else {
            phase = .failed("This code is not a Fondation pairing code. Scan the code from Settings > About > Mobile app on your Mac.")
            return
        }
        phase = .pairing
        Task {
            if await store.pair(with: link) {
                MobileEnvironmentStore.shared.syncCurrent(url: link.endpoint, label: nil)
                await MobileThreadB2Scopes.shared.load(link.endpoint, force: true)
                succeed()
            } else {
                phase = .failed(store.pairingNotice ?? "Your Mac did not answer. Check that it is awake, Fondation is open, and both devices are on the same network.")
            }
        }
    }

    private func succeed() {
        phase = .paired
        Haptics.success()
        Task {
            try? await Task.sleep(for: .milliseconds(800))
            dismiss()
        }
    }
}
