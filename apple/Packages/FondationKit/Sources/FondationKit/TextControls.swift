import SwiftUI

// The buttons, menus and pickers the Mac draws itself keep their text at 9, 11 or 13 points and
// ignore a font set around them. A font set on the label is drawn: this file puts it there, so
// "Add account", the size picker or Cancel follow Settings > Appearance > Text size like the text
// beside them. At the default Text size nothing is set and the system draws them as it always did.
// The iPhone and iPad scale their own controls: there these modifiers change nothing.
//
// A button with no style takes it from `appTextSize`, set once at the root of the window. A button
// with a style, a menu or a picker asks for it with `fBorderedButton`, `fGlassButton` or
// `controlText`. The segments of `.pickerStyle(.segmented)` take no font at all and stay at 13
// points: use `FSegmentedPicker`.

/// Sizes of the text in the controls of the Mac.
enum ControlTextSize {
    /// What the system draws, the same at every setting.
    static func points(_ size: ControlSize) -> CGFloat {
        switch size {
        case .mini: 9
        case .small: 11
        default: 13
        }
    }

    /// Size at this Text size. Nil at the default one: the system keeps its own font.
    static func points(_ size: ControlSize, scale: CGFloat) -> CGFloat? {
        scale == 1 ? nil : TextGrowth.points(points(size), macScale: scale)
    }
}

#if os(macOS)
private struct ControlText: ViewModifier {
    @Environment(\.appFonts) private var appFonts
    @Environment(\.controlSize) private var size

    func body(content: Content) -> some View {
        let points = ControlTextSize.points(size, scale: appFonts.textScale)
        content.transformEnvironment(\.font) { font in
            if let points { font = .system(size: points) }
        }
    }
}

/// A style of the system, with the label at the size of the app's text.
private struct ScaledButtonStyle<Native: PrimitiveButtonStyle>: PrimitiveButtonStyle {
    let native: Native

    func makeBody(configuration: Configuration) -> some View {
        Button(role: configuration.role, action: configuration.trigger) {
            configuration.label.controlText()
        }
        .buttonStyle(native)
    }
}
#endif

/// Title of a menu, at the size of the app's text. The borderless menu of the Mac takes the font of
/// the `Text` itself and no other, so `controlText` around it is not enough.
public struct ControlTitle: View {
    private let title: Text
    @Environment(\.appFonts) private var appFonts
    @Environment(\.controlSize) private var size

    public init(_ title: LocalizedStringKey) { self.title = Text(title) }

    @_disfavoredOverload
    public init(_ title: String) { self.title = Text(title) }

    public var body: some View {
        #if os(macOS)
        title.font(ControlTextSize.points(size, scale: appFonts.textScale).map { .system(size: $0) })
        #else
        title
        #endif
    }
}

public extension View {
    /// Text of a native control: goes on its label, or on the options of a picker.
    @ViewBuilder
    func controlText() -> some View {
        #if os(macOS)
        modifier(ControlText())
        #else
        self
        #endif
    }

    /// `.bordered`, the label following the text size.
    @ViewBuilder
    func fBorderedButton() -> some View {
        #if os(macOS)
        buttonStyle(ScaledButtonStyle(native: .bordered))
        #else
        buttonStyle(.bordered)
        #endif
    }

    /// `.glass`, the label following the text size.
    @available(macOS 26.0, iOS 26.0, *)
    @ViewBuilder
    func fGlassButton() -> some View {
        #if os(macOS)
        buttonStyle(ScaledButtonStyle(native: .glass))
        #else
        buttonStyle(.glass)
        #endif
    }

    #if os(macOS)
    /// The Text size and Typography settings for everything below: the root of a window, or a view
    /// hosted outside of it.
    func appTextSize(_ fonts: AppFonts) -> some View {
        environment(\.appFonts, fonts)
            .environment(\.markdownTextStyle, fonts.markdownStyle)
            // A text, a field or a switch with no font of its own, in the sheets and popovers too.
            .transformEnvironment(\.font) { font in
                if font == nil { font = ControlTextSize.points(.regular, scale: fonts.textScale).map { .system(size: $0) } }
            }
            .buttonStyle(ScaledButtonStyle(native: .automatic))
    }
    #endif
}

#if os(macOS)
/// The entries of an open menu at the size of the app's text. The Mac draws them at 13 points unless
/// the menu has a font, and SwiftUI gives it none: it is set when the menu opens, for every menu of
/// the app at once. The menu bar keeps the size of the system, as in the other apps.
@MainActor
public enum MenuTextSize {
    /// Size each menu came with, to go back to it with the setting.
    private static let sizes = NSMapTable<NSMenu, NSNumber>.weakToStrongObjects()
    private static var observer: NSObjectProtocol?

    public static func start() {
        guard observer == nil else { return }
        // On no queue: the font has to be there before the menu takes its size.
        observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
            nonisolated(unsafe) let menu = note.object as? NSMenu
            MainActor.assumeIsolated {
                guard let menu, menu !== NSApp.mainMenu else { return }
                apply(to: menu, scale: AppFonts.load().textScale)
            }
        }
    }

    static func apply(to menu: NSMenu, scale: CGFloat) {
        let usual = sizes.object(forKey: menu).map { CGFloat($0.doubleValue) } ?? menu.font.pointSize
        let size = TextGrowth.points(usual, macScale: scale)
        guard menu.font.pointSize != size else { return }
        sizes.setObject(NSNumber(value: Double(usual)), forKey: menu)
        menu.font = .menuFont(ofSize: size)
    }
}
#endif
