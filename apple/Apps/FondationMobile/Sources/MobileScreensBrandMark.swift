import FondationKit
import SwiftUI
import UIKit

// [ios-screens] T3 iOS components/BrandMark.tsx : icône de l'app (rayon 10 compact, 14 sinon), nom en gras,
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

    private static let appIcon: UIImage? = {
        guard let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
              let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
              let files = primary["CFBundleIconFiles"] as? [String], let name = files.last else { return nil }
        return UIImage(named: name)
    }()

    var body: some View {
        let size: CGFloat = compact ? 40 : 52
        HStack(spacing: 12) {
            Group {
                if let icon = Self.appIcon {
                    Image(uiImage: icon).resizable().scaledToFill()
                } else {
                    Image(systemName: "building.columns.fill").font(.system(size: size * 0.45)).foregroundStyle(.white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity).background(T3M.primary)
                }
            }
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: compact ? 10 : 14, style: .continuous))
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("Fondation").font(.system(size: 18, weight: .bold)).tracking(-0.4).foregroundStyle(T3M.fg)
                    if let stageLabel {
                        Text(stageLabel.uppercased()).font(.system(size: 9, weight: .bold)).tracking(1.1)
                            .foregroundStyle(T3M.muted)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(T3M.fg.opacity(0.08), in: Capsule())
                    }
                }
                if !compact {
                    Text("Mobile control surface for your live coding environments")
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(T3M.muted)
                }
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

/// Fondation mark drawn as vectors, same geometry as FondationMark.svg (viewBox 100 x 100):
/// two blades with vertical gradients and a light facet on the left blade.
struct MobileFondationMark: View {
    var size: CGFloat
    /// Position of the light sweep, 0 (before the mark) to 1 (past it). nil hides it.
    var shimmer: CGFloat? = nil

    private struct Blade: Shape {
        let points: [CGPoint]
        func path(in rect: CGRect) -> Path {
            let s = min(rect.width, rect.height) / 100
            var p = Path()
            p.addLines(points.map { CGPoint(x: rect.minX + $0.x * s, y: rect.minY + $0.y * s) })
            p.closeSubpath()
            return p
        }
    }

    private static let left = Blade(points: [.init(x: 48.4, y: 9), .init(x: 35.5, y: 65), .init(x: 36.6, y: 72.5), .init(x: 48.4, y: 91)])
    private static let right = Blade(points: [.init(x: 51.6, y: 9), .init(x: 64.5, y: 65), .init(x: 63.4, y: 72.5), .init(x: 51.6, y: 91)])
    private static let facet = Blade(points: [.init(x: 48.4, y: 9), .init(x: 44.5, y: 26), .init(x: 48.4, y: 30)])

    var body: some View {
        ZStack {
            Self.left.fill(LinearGradient(colors: [T3.hex(0x9AA6FF), T3.hex(0x3A3FD0)], startPoint: .top, endPoint: .bottom))
            Self.right.fill(LinearGradient(colors: [T3.hex(0xE3E7FF), T3.hex(0x7D82F5)], startPoint: .top, endPoint: .bottom))
            Self.facet.fill(Color.white.opacity(0.55))
            if let shimmer {
                // Diagonal light band masked by both blades.
                LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .white.opacity(0.75), location: 0.5),
                                       .init(color: .clear, location: 1)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                    .frame(width: size * 0.5, height: size * 1.6)
                    .rotationEffect(.degrees(18))
                    .offset(x: (shimmer * 2 - 1) * size * 0.9)
                    .blendMode(.plusLighter)
                    .mask { ZStack { Self.left.fill(.white); Self.right.fill(.white) } }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var breathe = false
    @State private var shimmer: CGFloat = 0
    @State private var appeared = false
    @State private var keyboardUp = false
    @State private var greeting = MobileGreeting.text()
    @State private var account = AccountStore.shared

    var body: some View {
        VStack(spacing: keyboardUp ? 8 : 14) {
            ZStack {
                // Soft halo, no tile.
                Circle()
                    .fill(RadialGradient(colors: [T3.hex(0x7D82F5, 0.26), .clear], center: .center, startRadius: 2, endRadius: 40))
                    .frame(width: 88, height: 88)
                    .scaleEffect(breathe ? 1.08 : 0.94)
                    .opacity(keyboardUp ? 0 : 1)
                MobileFondationMark(size: 46, shimmer: reduceMotion ? nil : shimmer)
                    .scaleEffect(breathe ? 1.035 : 0.985)
                    .rotationEffect(.degrees(breathe ? 2.5 : -2.5))
            }
            .frame(width: 88, height: keyboardUp ? 46 : 64)
            .scaleEffect(keyboardUp ? 0.7 : 1)
            Text(greeting)
                .font(.system(size: keyboardUp ? 22 : 27, weight: .regular, design: .serif))
                .kerning(-0.4)
                .foregroundStyle(T3M.fg.opacity(0.92))
                .multilineTextAlignment(.center)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .contentTransition(.opacity)
                .padding(.horizontal, 28)
                .accessibilityAddTraits(.isHeader)
        }
        // Optical centre: a touch above the geometric middle of the free space.
        .padding(.bottom, keyboardUp ? 0 : 28)
        .opacity(appeared ? 1 : 0)
        .offset(y: appeared ? 0 : 8)
        .onAppear {
            greeting = MobileGreeting.text()
            if reduceMotion { appeared = true; return }
            withAnimation(.easeOut(duration: 0.5)) { appeared = true }
            shimmer = 0
            withAnimation(.easeInOut(duration: 1.4).delay(0.25)) { shimmer = 1 }
            withAnimation(.easeInOut(duration: 3.6).repeatForever(autoreverses: true)) { breathe = true }
        }
        .onChange(of: account.profile?.displayName) { _, _ in greeting = MobileGreeting.text() }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            withAnimation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.9)) { keyboardUp = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            withAnimation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.9)) { keyboardUp = false }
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
                    Label(p.name, systemImage: "folder").tag(Optional(p.id))
                }
            }
        } label: {
            HStack(spacing: 7) {
                if let p = project {
                    ProjectIconView(projectId: p.id, name: p.name, size: 18)
                } else {
                    Image(systemName: "sparkle")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(T3M.indigo)
                        .frame(width: 18, height: 18)
                }
                Text(project?.name ?? "Just chat")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(T3M.fg.opacity(0.9))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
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
    }
}
