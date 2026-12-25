import FondationKit
import SwiftUI
import UIKit

// [ios-screens] iOS components/BrandMark.tsx : wordmark « Fondation Ultra » (pas l'icône de l'app),
// pastille d'étape (ex. BETA), et en mode non compact la ligne "Mobile control surface for your live coding
// environments". Fondation montre la forme entière sur la route
// FONDATION_SCREEN=brandmark (MobileScreensRouter.swift).

struct MobileScreensBrandMark: View {
    var compact = false
    var stageLabel: String? = MobileScreensBrandMark.defaultStage

    /// Libellé d'étape tiré du canal de l'app (Debug = "Dev").
    static var defaultStage: String? {
        #if DEBUG
        return "Dev"
        #else
        return nil
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                FondationWordmark(size: compact ? 18 : 22)
                if let stageLabel {
                    Text(stageLabel.uppercased()).textFont(9, weight: .bold).tracking(1.1)
                        .foregroundStyle(MStyle.muted)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(MStyle.fg.opacity(0.08), in: Capsule())
                }
            }
            if !compact {
                Text("Mobile control surface for your live coding environments")
                    .textFont(12, weight: .medium).foregroundStyle(MStyle.muted)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Catalogue : formes entière et compacte.
struct MobileScreensBrandMarkCatalog: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 32) {
                MobileScreensBrandMark()
                MobileScreensBrandMark(compact: true)
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(MStyle.screen.ignoresSafeArea())
        .navigationTitle("Brand mark")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - New chat hero

/// Greeting of the new chat screen: "Good morning, Alex".
enum MobileGreeting {
    static func phrase(hour: Int) -> String {
        switch hour {
        case 5..<12: "Good morning"
        case 12..<18: "Good afternoon"
        default: "Good evening"
        }
    }

    /// First name from the Fondation account, else from the device name ("Alex's iPhone"), else nil.
    @MainActor static var firstName: String? {
        if let forced = MobileThreadB1Test.value("FONDATION_TEST_FIRST_NAME") { return forced }
        if let name = AccountStore.shared.profile?.displayName, let first = firstWord(name) { return first }
        let device = UIDevice.current.name
        for marker in ["’s ", "'s "] {
            if let r = device.range(of: marker), let first = firstWord(String(device[..<r.lowerBound])) { return first }
        }
        return nil
    }

    static func firstWord(_ s: String) -> String? {
        let w = s.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ").first.map(String.init)
        return (w?.isEmpty ?? true) ? nil : w
    }

    /// Short lines for the new chat (owner review 2026-12-20): calm, five words at most, no
    /// exclamation, a few per part of the day. Lines that need a name only appear with one.
    static func lines(hour: Int) -> [String] {
        switch hour {
        case 5..<12: ["What shall we build?", "Where shall we begin?", "Fresh start, fresh branch"]
        case 12..<18: ["What are we making?", "Pick up where you left off", "What's next on the list?"]
        case 18..<22: ["Ready when you are", "What's on your mind?", "A calm evening to build"]
        default: ["Quiet night for shipping", "Still at it?", "One more thing?"]
        }
    }

    /// The line for now: steady within the hour (it never flickers between visits), varied over
    /// the day. With a first name, one visit in three greets by name ("Good evening, Alex").
    @MainActor static func text(now: Date = .now) -> String {
        let cal = Calendar.current
        let hour = cal.component(.hour, from: now)
        let day = cal.ordinality(of: .day, in: .year, for: now) ?? 0
        let seed = day * 24 + hour
        if let name = firstName, seed % 3 == 0 { return "\(phrase(hour: hour)), \(name)" }
        let pool = lines(hour: hour)
        return pool[seed % pool.count]
    }
}

/// Type of the greeting (owner review 2026-12-20, no serif): SF Pro Display at a light weight,
/// slightly tight, centred, or SF Pro Rounded at a regular weight for comparison
/// (`-FONDATION_GREETING_STYLE rounded`, DEBUG).
enum MobileGreetingStyle {
    case display, rounded

    @MainActor static var current: MobileGreetingStyle {
        #if DEBUG
        if UserDefaults.standard.string(forKey: "FONDATION_GREETING_STYLE") == "rounded" { return .rounded }
        #endif
        return .display
    }

    func font(keyboardUp: Bool) -> Font {
        let style: Font.TextStyle = keyboardUp ? .title2 : .largeTitle
        switch self {
        case .display: return .system(style, design: .default, weight: .light)
        case .rounded: return .system(style, design: .rounded, weight: .regular)
        }
    }

    var tracking: CGFloat { self == .display ? -0.5 : -0.3 }
}

/// Hero of the home (new chat) screen: the greeting as one calm line that fades in. It shrinks while the keyboard is up.
struct MobileNewChatHero: View {
    /// Shows the hero at rest, without the entrance (still renders).
    var still = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var appeared = false
    @State private var keyboardUp = MobileKeyboard.shared.visible
    @State private var greeting = MobileGreeting.text()
    @State private var account = AccountStore.shared

    /// Over the keyboard the greeting is the same text, smaller: a second font drew it twice while it
    /// moved. At the accessibility sizes it takes the smaller font instead, for the room it gives back.
    private var scale: CGFloat { keyboardUp && !typeSize.isAccessibilitySize ? 0.65 : 1 }

    var body: some View {
        // Greeting alone (minimal home, 2026-12-19): the wordmark and its glow made a third layer
        // above the composer. The brand stays on the welcome, pairing and settings screens.
        VStack(spacing: 0) {
            Text(greeting)
                .font(MobileGreetingStyle.current.font(keyboardUp: keyboardUp && typeSize.isAccessibilitySize))
                .tracking(MobileGreetingStyle.current.tracking)
                .foregroundStyle(MStyle.fg)
                .multilineTextAlignment(.center)
                .lineSpacing(4)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .contentTransition(.opacity)
                .padding(.horizontal, 32)
                // Scales with Dynamic Type up to AX3, where the layout still breathes.
                .dynamicTypeSize(...DynamicTypeSize.accessibility3)
                .accessibilityAddTraits(.isHeader)
        }
        // One element, the greeting: the breathing wordmark stayed in the tree now and then even
        // hidden (decorative), and the XCUITest audit read it as clipped text (E2E G3).
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(greeting)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("fd.home.greeting")
        .scaleEffect(scale)
        // Optical centre: a touch above the geometric middle of the free space.
        .padding(.bottom, keyboardUp ? 0 : 28)
        .opacity(appeared || still ? 1 : 0)
        .offset(y: appeared || still ? 0 : 8)
        // Its own animation only: as a `withAnimation`, this spring also drove the composer, which then
        // rose behind the keyboard instead of with it.
        .animation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.9), value: keyboardUp)
        .onAppear {
            greeting = MobileGreeting.text()
            if reduceMotion { appeared = true; return }
            withAnimation(.easeOut(duration: 0.5)) { appeared = true }
        }
        .onChange(of: account.profile?.displayName) { _, _ in greeting = MobileGreeting.text() }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            keyboardUp = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboardUp = false
        }
    }

}

/// Project chip of the new chat screen: project icon and name, or "Just chat" with a sparkle.
/// Opens the project picker.
struct MobileNewChatProjectChip: View {
    private let project: Project?
    private let projects: [Project]
    let onPick: (String?) -> Void

    /// The daemon's built-in "No project" project is "Just chat" here, not a second entry.
    init(project: Project?, projects: [Project], onPick: @escaping (String?) -> Void) {
        self.project = project?.isNoProject == true ? nil : project
        self.projects = projects.filter { !$0.isNoProject }
        self.onPick = onPick
    }

    var body: some View {
        Menu {
            Picker("Project", selection: Binding(get: { project?.id }, set: { onPick($0) })) {
                Label("Just chat", systemImage: "sparkle").tag(String?.none)
                ForEach(projects) { p in
                    // Same icon as the project lists (favicon, app icon or logo found by the host,
                    // else the generated tile), drawn as a bitmap: a native menu only shows images.
                    Label {
                        Text(p.name)
                    } icon: {
                        Image(uiImage: MobileProjectMenuIcon.image(projectId: p.id, name: p.name))
                            .renderingMode(.original)
                    }
                    .tag(Optional(p.id))
                }
            }
        } label: {
            // Plain text chip, same voice as the branch chip beside it (minimal home, 2026-12-19):
            // no capsule fill or stroke, so the row reads as one quiet line above the composer.
            HStack(spacing: 5) {
                if let p = project {
                    ProjectIconView(projectId: p.id, name: p.name, size: 16)
                } else {
                    Image(systemName: "sparkle")
                        .glyphFont(12, weight: .semibold)
                        .foregroundStyle(MStyle.indigo)
                        .frame(width: 16, height: 16)
                }
                Text(project?.name ?? "Just chat")
                    .textFont(13, weight: .medium)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .glyphFont(9, weight: .semibold)
            }
            .foregroundStyle(MStyle.fg.opacity(0.7))
            .padding(.horizontal, 8)
            .frame(minHeight: 30)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Project: \(project?.name ?? "Just chat")")
        .accessibilityHint("Opens the project picker")
        // Loads every project's icon (disk cache, then the host) before the menu opens.
        .task(id: projects.map(\.id)) {
            for p in projects { ProjectIconStore.shared.request(projectId: p.id, name: p.name) }
        }
    }
}

/// Project icon as a color bitmap for native menus (UIMenu shows images, not SwiftUI views): the
/// icon the host found for the project, else the same generated tile as `ProjectIconView`.
@MainActor
enum MobileProjectMenuIcon {
    /// Menu icon size, in points.
    static let size: CGFloat = 22
    private static var cache: [String: UIImage] = [:]

    static func image(projectId: String, name: String) -> UIImage {
        let detected = ProjectIconStore.shared.image(projectId: projectId, name: name)
        // A detected icon replaces the generated one as soon as it loads.
        let key = "\(projectId)|\(name)|\(detected.map { "\(ObjectIdentifier($0))" } ?? "generated")"
        if let hit = cache[key] { return hit }
        let scale = UIScreen.main.scale
        let image: UIImage
        if let detected {
            let format = UIGraphicsImageRendererFormat()
            format.scale = scale
            let rect = CGRect(x: 0, y: 0, width: size, height: size)
            image = UIGraphicsImageRenderer(size: rect.size, format: format).image { _ in
                UIBezierPath(roundedRect: rect, cornerRadius: size * 0.22).addClip()
                UIImage(cgImage: detected).draw(in: aspectFit(CGSize(width: detected.width, height: detected.height), in: rect))
            }
        } else {
            let renderer = ImageRenderer(content: GeneratedProjectIcon(name: name, size: size))
            renderer.scale = scale
            image = renderer.uiImage ?? UIImage()
        }
        let original = image.withRenderingMode(.alwaysOriginal)
        cache[key] = original
        return original
    }

    private static func aspectFit(_ s: CGSize, in r: CGRect) -> CGRect {
        guard s.width > 0, s.height > 0 else { return r }
        let k = min(r.width / s.width, r.height / s.height)
        let w = s.width * k, h = s.height * k
        return CGRect(x: r.midX - w / 2, y: r.midY - h / 2, width: w, height: h)
    }
}

/// The wordmark drawn once as a decorative image. As live text under the breathing scale, XCUITest
/// kept exposing it (even hidden, even inside an ignored element) and its audit read it as clipped
/// text (E2E G3). An image has no text to clip; the look is the same.
struct MobileWordmarkImage: View {
    let size: CGFloat
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        if let cg = Self.image(size: size, scheme: scheme, scale: displayScale) {
            Image(decorative: cg, scale: displayScale)
        } else {
            FondationWordmark(size: size, decorative: true)
        }
    }

    @MainActor private static var cache: [String: CGImage] = [:]

    @MainActor private static func image(size: CGFloat, scheme: ColorScheme, scale: CGFloat) -> CGImage? {
        // The accent follows the active theme: part of the key, so a theme change redraws.
        let key = "\(size)-\(scheme)-\(scale)-\(FStyle.accent(scheme))-\(FStyle.textStrong(scheme))"
        if let hit = cache[key] { return hit }
        let renderer = ImageRenderer(content: FondationWordmark(size: size).environment(\.colorScheme, scheme))
        renderer.scale = scale
        guard let cg = renderer.cgImage else { return nil }
        cache[key] = cg
        return cg
    }
}

/// The project of a new chat in its header (owner review 2026-12-20): only the project's icon, or a
/// quiet folder glyph without one. A tap opens the picker: "No project" first, alone, then every
/// project with its icon.
struct MobileNewChatProjectButton: View {
    private let project: Project?
    private let projects: [Project]
    let onPick: (String?) -> Void

    init(project: Project?, projects: [Project], onPick: @escaping (String?) -> Void) {
        self.project = project?.isNoProject == true ? nil : project
        // The daemon's built-in "No project" is the entry at the top, never a second one.
        self.projects = projects.filter { !$0.isNoProject }
        self.onPick = onPick
    }

    var body: some View {
        Menu {
            Picker("Project", selection: Binding(get: { project?.id }, set: { onPick($0) })) {
                Section {
                    Label("No project", systemImage: "tray").tag(String?.none)
                }
                Section {
                    ForEach(projects) { p in
                        Label {
                            Text(p.name)
                        } icon: {
                            Image(uiImage: MobileProjectMenuIcon.image(projectId: p.id, name: p.name))
                                .renderingMode(.original)
                        }
                        .tag(Optional(p.id))
                    }
                }
            }
        } label: {
            Group {
                if let p = project {
                    ProjectIconView(projectId: p.id, name: p.name, size: 24)
                } else {
                    Image(systemName: "folder")
                        .glyphFont(15, weight: .regular)
                        .foregroundStyle(MStyle.fg)
                }
            }
            .frame(width: 36, height: 36)
            .background(MStyle.fg.opacity(0.06), in: Circle())
            .frame(width: 44, height: 44)
            .contentShape(Circle())
        }
        .accessibilityLabel("Project: \(project?.name ?? "No project")")
        .accessibilityHint("Opens the project picker")
        .accessibilityIdentifier("fd.newchat.project")
        .task(id: projects.map(\.id)) {
            for p in projects { ProjectIconStore.shared.request(projectId: p.id, name: p.name) }
        }
    }
}
