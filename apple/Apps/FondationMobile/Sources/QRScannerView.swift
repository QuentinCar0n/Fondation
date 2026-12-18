import AVFoundation
import FondationKit
import SwiftUI
import UIKit

/// Native iOS AVFoundation QR scanner for scanning `fondation://pair?...` directly from the Mac Settings window.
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
            VStack(spacing: 16) {
                #if targetEnvironment(simulator)
                ContentUnavailableView(
                    "Simulateur iOS",
                    systemImage: "qrcode.viewfinder",
                    description: Text("La caméra n'est pas disponible sur simulateur. Collez l'URI `fondation://pair?...` générée par `fondationd pair` ci-dessous.")
                )
                .frame(height: 220)
                #else
                if cameraDenied {
                    ContentUnavailableView {
                        Label("Camera access needed", systemImage: "camera.fill")
                    } description: {
                        Text("Allow camera access in Settings to scan the pairing code, or paste the link below.")
                    } actions: {
                        Button("Open Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                        }
                    }
                    .frame(height: 300)
                } else {
                    CameraQRPreview { code in
                        onScanned(code)
                        dismiss()
                    }
                    .frame(height: 300)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .task {
                        if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
                            cameraDenied = !(await AVCaptureDevice.requestAccess(for: .video))
                        }
                    }
                }
                #endif

                VStack(alignment: .leading, spacing: 8) {
                    Text("Ou coller l'URI d'appairage")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("fondation://pair?env=...#secret=...", text: $manualURI)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("fd.pair.manualField") // E2E contract
                    if let manualError {
                        Text(manualError)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("fd.pair.error") // E2E contract
                    }
                    Button("Appairer maintenant") {
                        guard PairingLink.parse(manualURI) != nil else {
                            manualError = "This pairing link is incomplete. Copy the whole link from the Mac, or scan its QR code."
                            return
                        }
                        manualError = nil
                        onScanned(manualURI)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity)
                    .disabled(!manualURI.hasPrefix("fondation://pair?"))
                    .accessibilityIdentifier("fd.pair.manualSubmit") // E2E contract
                }
                .padding(.horizontal)

                Spacer()
            }
            .padding()
            .navigationTitle("Scanner QR Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Fermer") { dismiss() }
                }
            }
        }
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
