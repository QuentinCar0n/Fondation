import AVFoundation
import FondationKit
import SwiftUI
import UIKit

/// Native iOS AVFoundation QR scanner for scanning `fondation://pair?...` shown by Fondation on the computer.
struct QRScannerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let onScanned: (String) -> Void
    @State private var manualURI = ""
    /// The pasted link is incomplete (a truncated copy): said under the field, the sheet stays.
    @State private var manualError: String?
    /// Camera refused (now or earlier): the preview would stay black, so say why instead.
    @State private var cameraDenied = [.denied, .restricted].contains(AVCaptureDevice.authorizationStatus(for: .video))

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    #if targetEnvironment(simulator)
                    FEmptyState("No camera in the simulator", systemImage: "qrcode.viewfinder")
                        .frame(maxWidth: .infinity, minHeight: 220)
                    #else
                    if cameraDenied {
                        FEmptyState(String(localized: "Camera access needed"), systemImage: "camera",
                                    message: "Allow the camera in Settings, or paste the link below.",
                                    action: (String(localized: "Open Settings"), {
                                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                                    }))
                            .frame(maxWidth: .infinity, minHeight: 300)
                    } else {
                        CameraQRPreview { code in
                            onScanned(code)
                            dismiss()
                        }
                        .frame(height: 300)
                        .clipShape(RoundedRectangle(cornerRadius: MSRadius.card, style: .continuous))
                        .task {
                            if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
                                cameraDenied = !(await AVCaptureDevice.requestAccess(for: .video))
                            }
                        }
                    }
                    #endif
                    manualEntry
                }
                .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .scrollBounceBehavior(.basedOnSize)
            .background(MStyle.screen.ignoresSafeArea())
            .navigationTitle("Scan pairing code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
    }

    private var manualEntry: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Or paste the pairing link")
                .textFont(13, weight: .semibold).foregroundStyle(MStyle.muted)
                .padding(.leading, 16)
            TextField("fondation://pair?...", text: $manualURI)
                .textFont(15, design: .monospaced)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .submitLabel(.go)
                .onSubmit(pairManually)
                .padding(.horizontal, 16).frame(minHeight: 50)
                // Same edge as the fields of the sign-in page: a field, not one more grey button.
                .background(MStyle.screen, in: Capsule())
                .overlay(Capsule().strokeBorder(MStyle.border, lineWidth: 1))
                .accessibilityLabel("Pairing link")
                .accessibilityIdentifier("fd.pair.manualField") // E2E contract
            if let manualError {
                Text(manualError)
                    .textFont(14).foregroundStyle(MStyle.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16)
                    .accessibilityIdentifier("fd.pair.error") // E2E contract
            }
            Button(action: pairManually) {
                Text("Pair now").textFont(17, weight: .semibold)
                    .frame(maxWidth: .infinity, minHeight: 36) // 50 pt with the padding of the style
            }
            .fAccentProminentButton(glass: false)
            .buttonBorderShape(.capsule)
            .disabled(manualLink.isEmpty)
            .accessibilityIdentifier("fd.pair.manualSubmit") // E2E contract
            .padding(.top, 8)
        }
    }

    private var manualLink: String { manualURI.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func pairManually() {
        guard !manualLink.isEmpty else { return }
        guard PairingLink.parse(manualLink) != nil else {
            manualError = "This link is incomplete. Copy the whole link from your computer, or scan its code."
            return
        }
        manualError = nil
        onScanned(manualLink)
        dismiss()
    }
}

#if !targetEnvironment(simulator)
private struct CameraQRPreview: UIViewControllerRepresentable {
    let onFound: (String) -> Void

    func makeUIViewController(context: Context) -> QRViewController {
        let vc = QRViewController()
        vc.onFound = onFound
        return vc
    }

    func updateUIViewController(_ uiViewController: QRViewController, context: Context) {}

    final class QRViewController: UIViewController, @preconcurrency AVCaptureMetadataOutputObjectsDelegate {
        var onFound: ((String) -> Void)?
        private let session = AVCaptureSession()
        private var delivered = false

        override func viewDidLoad() {
            super.viewDidLoad()
            guard let device = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device),
                  session.canAddInput(input) else { return }
            session.addInput(input)
            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else { return }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
            let preview = AVCaptureVideoPreviewLayer(session: session)
            preview.frame = view.bounds
            preview.videoGravity = .resizeAspectFill
            view.layer.addSublayer(preview)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.session.startRunning()
            }
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            if session.isRunning { session.stopRunning() }
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard !delivered,
                  let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
                  let str = obj.stringValue else { return }
            delivered = true
            session.stopRunning()
            Haptics.confirm()
            onFound?(str)
        }
    }
}
#endif
