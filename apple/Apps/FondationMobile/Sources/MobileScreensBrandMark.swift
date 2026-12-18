import FondationKit
import SwiftUI
import UIKit

// [ios-screens] T3 iOS components/BrandMark.tsx : wordmark « Fondation Ultra » (pas l'icône de l'app),
// pastille d'étape (ex. BETA), et en mode non compact la ligne "Mobile control surface for your live coding
// environments". T3 l'affiche compact sur l'écran de chargement (LoadingScreen.tsx) et en entier dans son
// catalogue de composants (ComponentCatalogScreen) ; Fondation montre la forme entière sur la route
// FONDATION_SCREEN=brandmark (MobileScreensRouter.swift).

struct MobileScreensBrandMark: View {
    var compact = false
    var stageLabel: String? = MobileScreensBrandMark.defaultStage

    /// T3 : libellé d'étape tiré du canal de l'app (Debug = "Dev").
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
                    Text(stageLabel.uppercased()).font(.scaled(9, weight: .bold)).tracking(1.1)
                        .foregroundStyle(T3M.muted)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(T3M.fg.opacity(0.08), in: Capsule())
                }
            }
            if !compact {
                Text("Mobile control surface for your live coding environments")
                    .font(.scaled(12, weight: .medium)).foregroundStyle(T3M.muted)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Catalogue (T3 ComponentCatalogScreen, section BrandMark) : formes entière et compacte.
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
        .background(T3M.screen.ignoresSafeArea())
        .navigationTitle("Brand mark")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - New chat hero

/// Greeting of the new chat screen: "Good morning, Quentin".
enum MobileGreeting {
    static func phrase(hour: Int) -> String {
        switch hour {
        case 5..<12: "Good morning"
        case 12..<18: "Good afternoon"
        default: "Good evening"
        }
    }

    /// First name from the Fondation account, else from the device name ("Quentin's iPhone"), else nil.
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

    /// Short form without a name, Claude style: "Evening, how are things?".
    static func casual(hour: Int) -> String {
        switch hour {
        case 5..<12: "Morning, how are things?"
        case 12..<18: "Afternoon, how are things?"
        default: "Evening, how are things?"
        }
    }

    @MainActor static func text(now: Date = .now) -> String {
        let hour = Calendar.current.component(.hour, from: now)
        return firstName.map { "\(phrase(hour: hour)), \($0)" } ?? casual(hour: hour)
    }
}

/// Hero of the home (new chat) screen, Claude style: small floating mark that breathes, a light sweep
/// when the screen appears, and the greeting as one calm serif line. It shrinks while the keyboard is up.
struct MobileNewChatHero: View {
    /// Shows the hero at rest, without the entrance (still renders).
    var still = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @State private var breathe = false
    @State private var appeared = false
    @State private var keyboardUp = false
    @State private var greeting = MobileGreeting.text()
    @State private var account = AccountStore.shared

    var body: some View {
        VStack(spacing: keyboardUp ? 8 : 14) {
            // Marque actuelle (wordmark deux tons), petite comme le logo de Claude, qui respire.
            MobileWordmarkImage(size: 22)
                .scaleEffect(keyboardUp ? 0.8 : (breathe ? 1.02 : 0.99))
                .frame(height: keyboardUp ? 22 : 30)
                // Decoration: the greeting below is the screen's text. Exposed, the breathing scale drew
                // the name past its element, which the XCUITest audit reports as clipped text (E2E G3).
                .accessibilityHidden(true)
            Text(greeting)
                .font(.scaled(keyboardUp ? 22 : 27, weight: .regular, design: .serif))
                .kerning(-0.4)
                .foregroundStyle(T3M.fg.opacity(0.92))
                .multilineTextAlignment(.center)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .contentTransition(.opacity)
                .padding(.horizontal, 28)
                .accessibilityAddTraits(.isHeader)
        }
        .background { glow }
        // One element, the greeting: the breathing wordmark stayed in the tree now and then even
        // hidden (decorative), and the XCUITest audit read it as clipped text (E2E G3).
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(greeting)
        .accessibilityAddTraits(.isHeader)
        // Optical centre: a touch above the geometric middle of the free space.
        .padding(.bottom, keyboardUp ? 0 : 28)
        .opacity(appeared || still ? 1 : 0)
        .offset(y: appeared || still ? 0 : 8)
        .onAppear {
            greeting = MobileGreeting.text()
            if reduceMotion { appeared = true; return }
            withAnimation(.easeOut(duration: 0.5)) { appeared = true }
            withAnimation(MobileMotion.looping(.easeInOut(duration: 4).repeatForever(autoreverses: true))) { breathe = true }
        }
        .onChange(of: account.profile?.displayName) { _, _ in greeting = MobileGreeting.text() }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            withAnimation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.9)) { keyboardUp = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            withAnimation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.9)) { keyboardUp = false }
        }
    }

    /// Accent of the active theme (Claude coral, Codex, custom), very low and heavily blurred: a warm
    /// light behind the name, not a shape. Hidden with the keyboard.
    private var glow: some View {
        Ellipse()
            .fill(T3.accent(scheme).opacity(breathe ? 0.11 : 0.08))
            .frame(width: 280, height: 140)
            .blur(radius: 56)
            .opacity(keyboardUp ? 0 : 1)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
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
            HStack(spacing: 7) {
                if let p = project {
                    ProjectIconView(projectId: p.id, name: p.name, size: 18)
                } else {
                    Image(systemName: "sparkle")
                        .font(.scaled(12, weight: .semibold))
                        .foregroundStyle(T3M.indigo)
                        .frame(width: 18, height: 18)
                }
                Text(project?.name ?? "Just chat")
                    .font(.scaled(14, weight: .medium))
                    .foregroundStyle(T3M.fg.opacity(0.9))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.scaled(9, weight: .bold))
                    .foregroundStyle(T3M.muted)
            }
            .padding(.leading, 9).padding(.trailing, 12)
            .frame(height: 34)
            .background(T3M.fg.opacity(0.06), in: Capsule())
            .overlay(Capsule().strokeBorder(T3M.fg.opacity(0.09), lineWidth: 0.5))
            .contentShape(Capsule())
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
        let key = "\(size)-\(scheme)-\(scale)-\(T3.accent(scheme))-\(T3.textStrong(scheme))"
        if let hit = cache[key] { return hit }
        let renderer = ImageRenderer(content: FondationWordmark(size: size).environment(\.colorScheme, scheme))
        renderer.scale = scale
        guard let cg = renderer.cgImage else { return nil }
        cache[key] = cg
        return cg
    }
}
