import SwiftUI
import UIKit
import UniformTypeIdentifiers

// [ios-screens] `ReviewCommentComposerSheet.tsx` (useNativePaste + convertPastedImagesToAttachments) :
// coller une image dans le champ du commentaire l'ajoute en pièce jointe ; une image illisible ou trop
// lourde ouvre l'alerte "Could not paste image" avec "Could not read a pasted image." ou
// "A pasted image exceeds the 10 MB attachment limit.".

enum MobilePastedImages {
    /// PROVIDER_SEND_TURN_MAX_IMAGE_BYTES.
    static let maxBytes = 10 * 1024 * 1024
    static let imageTypes: [UTType] = [.png, .jpeg, .heic, .gif, .tiff, .webP, .image]

    struct Result { var images: [Data] = []; var error: String? }

    static func hasImages(_ pb: UIPasteboard) -> Bool {
        pb.hasImages || pb.types.contains { t in UTType(t)?.conforms(to: .image) == true }
    }

    /// Lit les images du presse-papiers : une erreur par image refusée, les autres sont gardées.
    static func read(_ pb: UIPasteboard) -> Result {
        var out = Result()
        for item in pb.items {
            guard let (type, value) = item.first(where: { UTType($0.key)?.conforms(to: .image) == true }) else { continue }
            let data: Data?
            if let d = value as? Data {
                data = UIImage(data: d) != nil ? d : nil
            } else if let img = value as? UIImage {
                data = img.pngData()
            } else {
                data = nil
            }
            _ = type
            guard let data, !data.isEmpty else { out.error = "Could not read a pasted image."; continue }
            if data.count > maxBytes { out.error = "A pasted image exceeds the 10 MB attachment limit."; continue }
            out.images.append(data)
        }
        return out
    }
}

/// Champ multi-ligne qui accepte le collage d'images (UITextView natif, menu Coller du système).
struct MobilePasteTextField: UIViewRepresentable {
    @Binding var text: String
    let placeholder: String
    var focusOnAppear = true
    let onPasteImages: (MobilePastedImages.Result) -> Void

    func makeUIView(context: Context) -> PasteTextView {
        let v = PasteTextView()
        v.delegate = context.coordinator
        v.backgroundColor = .clear
        v.textContainerInset = .zero
        v.textContainer.lineFragmentPadding = 0
        v.isScrollEnabled = true
        v.placeholder = placeholder
        v.accessibilityLabel = placeholder
        v.onPasteImages = onPasteImages
        v.text = text
        if focusOnAppear { DispatchQueue.main.async { v.becomeFirstResponder() } }
        return v
    }

    func updateUIView(_ v: PasteTextView, context: Context) {
        if v.text != text { v.text = text }
        v.onPasteImages = onPasteImages
        v.refreshPlaceholder()
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, UITextViewDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }
        func textViewDidChange(_ tv: UITextView) {
            text.wrappedValue = tv.text
            (tv as? PasteTextView)?.refreshPlaceholder()
        }
    }

    final class PasteTextView: UITextView {
        var onPasteImages: ((MobilePastedImages.Result) -> Void)?
        private let placeholderLabel = UILabel()
        var placeholder: String = "" {
            didSet { placeholderLabel.text = placeholder }
        }

        override init(frame: CGRect, textContainer: NSTextContainer?) {
            super.init(frame: frame, textContainer: textContainer)
            font = .preferredFont(forTextStyle: .body)
            adjustsFontForContentSizeCategory = true
            placeholderLabel.textColor = .placeholderText
            placeholderLabel.font = font
            placeholderLabel.adjustsFontForContentSizeCategory = true
            placeholderLabel.numberOfLines = 0
            placeholderLabel.isAccessibilityElement = false
            placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
            addSubview(placeholderLabel)
            NSLayoutConstraint.activate([
                placeholderLabel.leadingAnchor.constraint(equalTo: frameLayoutGuide.leadingAnchor),
                placeholderLabel.trailingAnchor.constraint(equalTo: frameLayoutGuide.trailingAnchor),
                placeholderLabel.topAnchor.constraint(equalTo: frameLayoutGuide.topAnchor),
            ])
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func refreshPlaceholder() { placeholderLabel.isHidden = !text.isEmpty }

        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
            if action == #selector(paste(_:)), MobilePastedImages.hasImages(.general) { return true }
            return super.canPerformAction(action, withSender: sender)
        }

        override func paste(_ sender: Any?) {
            let pb = UIPasteboard.general
            if MobilePastedImages.hasImages(pb) {
                onPasteImages?(MobilePastedImages.read(pb))
                return
            }
            super.paste(sender)
        }

        /// Suggestion "Coller" du clavier : même chemin que le menu Coller.
        override func paste(itemProviders: [NSItemProvider]) {
            let pb = UIPasteboard.general
            if MobilePastedImages.hasImages(pb) {
                onPasteImages?(MobilePastedImages.read(pb))
                return
            }
            super.paste(itemProviders: itemProviders)
        }
    }
}

#if DEBUG
enum MobilePasteFixture {
    /// Preuve robot : `-FONDATION_PASTE_FIXTURE broken` met une image illisible dans le presse-papiers.
    static func installIfRequested() {
        guard let mode = UserDefaults.standard.string(forKey: "FONDATION_PASTE_FIXTURE") else { return }
        switch mode {
        case "broken":
            UIPasteboard.general.setItems([[UTType.png.identifier: Data("not a png".utf8)]])
        case "image":
            let img = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { c in
                UIColor.systemTeal.setFill(); c.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
            }
            UIPasteboard.general.image = img
        default: break
        }
    }
}
#endif
