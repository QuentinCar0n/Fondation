import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// Pieces of every error the apps show ([THR-2]): Retry as a small prominent button, "Details" as a
// borderless toggle, the raw text in a monospaced box with Copy. Used by FInlineError and
// TimelineFailureRow so both read the same on the Mac and iOS.

/// "Retry": small prominent button, always readable against the page (`AccentMath.controlFill`).
public struct FErrorRetryButton: View {
    let title: String
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme

    public init(_ title: String = "Retry", action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    public var body: some View {
        let fill = AccentMath.controlFill(FStyle.accentHex(scheme), on: AccentMath.pageBackground(dark: scheme == .dark))
        Button(title, action: action)
            .fProminentButton(fill: fill, glass: false)
            .controlSize(.small)
            .fixedSize()
    }
}

/// "Details" with a chevron that turns when open.
public struct FErrorDetailsToggle: View {
    @Binding var open: Bool
    @Environment(\.colorScheme) private var scheme

    public init(open: Binding<Bool>) {
        _open = open
    }

    public var body: some View {
        Button {
            withAnimation(.snappy(duration: 0.2)) { open.toggle() }
        } label: {
            HStack(spacing: 3) {
                Text("Details")
                Image(systemName: "chevron.right")
                    .imageScale(.small)
                    .font(.caption.weight(.semibold))
                    .rotationEffect(.degrees(open ? 90 : 0))
            }
            .foregroundStyle(FStyle.hex(AccentMath.readableOn(AccentMath.pageBackground(dark: scheme == .dark), preferred: FStyle.accentHex(scheme))))
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .controlText()
        .controlSize(.small)
        .fixedSize()
        .accessibilityLabel(open ? "Hide details" : "Show details")
    }
}

/// The raw text of an error: monospaced 12 pt on a secondary fill, selectable, with Copy.
public struct FErrorDetailsBox: View {
    let text: String
    @State private var copied = false

    public init(_ text: String) {
        self.text = text
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(text)
                .textFont(12, design: .monospaced)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(copied ? "Copied" : "Copy") { copy() }
                .buttonStyle(.borderless)
                .controlText()
                .controlSize(.small)
                .accessibilityLabel(copied ? "Copied" : "Copy details")
        }
        .padding(10)
        .background(.fill.secondary, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func copy() {
        FErrorClipboard.copy(text)
        copied = true
        Task { try? await Task.sleep(for: .seconds(1.6)); copied = false }
    }
}

enum FErrorClipboard {
    @MainActor static func copy(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        Haptics.tap()
        #endif
    }
}

/// Full error block: warning mark, title, one-line cause, then Retry and Details.
struct FErrorBlock: View {
    let title: String
    let cause: String
    let details: String?
    let retry: (() -> Void)?
    @State private var open = false

    #if os(iOS)
    @TextSize private var titleSize: CGFloat = 15
    #else
    @TextSize private var titleSize: CGFloat = 14
    #endif

    private var hasDetails: Bool { !(details ?? "").isEmpty }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(FTone.danger.color)
                .imageScale(.small)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.system(size: titleSize, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(cause)
                    .foregroundStyle(.secondary)
                    .lineLimit(open ? nil : 1)
                    .truncationMode(.tail)
                if retry != nil || hasDetails {
                    HStack(spacing: 12) {
                        if let retry {
                            FErrorRetryButton(action: retry).accessibilityLabel("Retry now")
                        }
                        if hasDetails { FErrorDetailsToggle(open: $open) }
                    }
                }
                if open, let details { FErrorDetailsBox(details).transition(.opacity) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.callout)
        .accessibilityElement(children: .contain)
    }
}
