import AppKit
import SwiftUI
import FondationKit

// T3 ProjectIconPickerDialog : « Choose project icon », onglets Icons / Emoji / Monogram, couleur,
// recherche d'icônes, emoji collé, lettres. Le choix est rangé par projet (pref.project.icon.<id>)
// et recopié par nom (pref.project.iconByName.<nom>) pour les badges, qui ne connaissent que le nom.

/// Choix d'icône d'un projet. Valeurs : `lucide:<nom>|<couleur>`, `emoji:<emoji>`, `mono:<lettres>|<couleur>`, `file:<chemin>`.
enum ProjectIconChoice: Equatable {
    case lucide(String, color: String)
    case emoji(String)
    case monogram(String, color: String)
    case file(String)

    init?(_ raw: String) {
        func split(_ s: Substring) -> (String, String) {
            let parts = s.split(separator: "|", maxSplits: 1).map(String.init)
            return (parts.first ?? "", parts.count > 1 ? parts[1] : "gray")
        }
        if raw.hasPrefix("lucide:") { let (n, c) = split(raw.dropFirst(7)); self = .lucide(n, color: c) }
        else if raw.hasPrefix("emoji:") { self = .emoji(String(raw.dropFirst(6))) }
        else if raw.hasPrefix("mono:") { let (t, c) = split(raw.dropFirst(5)); self = .monogram(t, color: c) }
        else if raw.hasPrefix("file:") { self = .file(String(raw.dropFirst(5))) }
        else { return nil }
    }

    var raw: String {
        switch self {
        case .lucide(let n, let c): return "lucide:\(n)|\(c)"
        case .emoji(let e): return "emoji:\(e)"
        case .monogram(let t, let c): return "mono:\(t)|\(c)"
        case .file(let p): return "file:\(p)"
        }
    }

    static func byNameKey(_ name: String) -> String { "pref.project.iconByName.\(name)" }
}

enum ProjectIconPalette {
    /// Couleurs T3 (projectIconColors.ts).
    static let colors: [(value: String, label: String, color: Color)] = [
        ("gray", "Gray", T3.hex(0x71717A)), ("red", "Red", T3.hex(0xEF4444)), ("orange", "Orange", T3.hex(0xF97316)),
        ("amber", "Amber", T3.hex(0xF59E0B)), ("yellow", "Yellow", T3.hex(0xEAB308)), ("lime", "Lime", T3.hex(0x84CC16)),
        ("green", "Green", T3.hex(0x22C55E)), ("teal", "Teal", T3.hex(0x14B8A6)), ("sky", "Sky", T3.hex(0x0EA5E9)),
        ("blue", "Blue", T3.hex(0x3B82F6)), ("violet", "Violet", T3.hex(0x8B5CF6)), ("pink", "Pink", T3.hex(0xEC4899)),
    ]
    static func color(_ v: String) -> Color { colors.first { $0.value == v }?.color ?? colors[0].color }

    /// Emoji proposés par T3 (projectIconOptions.ts), avec leur nom.
    static let emojis: [(section: String, items: [(String, String)])] = [
        ("Work and tech", [("💻", "Computer"), ("🖥️", "Desktop"), ("⌨️", "Keyboard"), ("📱", "Mobile"), ("🌐", "Web"), ("🤖", "Robot"),
                           ("🧠", "Brain"), ("⚙️", "Gear"), ("🛠️", "Tools"), ("🧪", "Test tube"), ("🗄️", "Database"), ("☁️", "Cloud"),
                           ("📦", "Package"), ("🔒", "Lock")]),
        ("Ideas and status", [("🚀", "Rocket"), ("✨", "Sparkles"), ("⚡", "Lightning"), ("🔥", "Fire"), ("💡", "Idea"), ("🧩", "Puzzle"),
                              ("📊", "Chart"), ("📚", "Books")]),
        ("Fun and life", [("🎮", "Game"), ("🎵", "Music"), ("🎬", "Movie"), ("🖼️", "Picture"), ("🛍️", "Shopping"), ("🦄", "Unicorn"),
                          ("🐙", "Octopus"), ("🌱", "Seedling")]),
    ]
}

/// Glyphe d'un projet : choix enregistré, sinon le monogramme teinté habituel.
struct ProjectIconGlyph: View {
    let name: String
    var size: CGFloat
    var choice: ProjectIconChoice?

    var body: some View {
        switch choice {
        case .lucide(let n, let c):
            LucideIcon(name: n, size: size * 0.72).foregroundStyle(ProjectIconPalette.color(c))
                .frame(width: size, height: size)
        case .emoji(let e):
            Text(e).font(.system(size: size * 0.72)).frame(width: size, height: size)
        case .monogram(let t, let c):
            let tint = ProjectIconPalette.color(c)
            Text(t).font(.system(size: size * (t.count > 1 ? 0.46 : 0.56), weight: .bold)).foregroundStyle(tint)
                .frame(width: size, height: size).background(tint.opacity(0.16))
                .clipShape(RoundedRectangle(cornerRadius: size * 0.25, style: .continuous))
        case .file(let p):
            if let img = NSImage(contentsOfFile: p) {
                Image(nsImage: img).resizable().scaledToFit().frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.25, style: .continuous))
            } else { fallback }
        case nil:
            fallback
        }
    }

    private var fallback: some View {
        ProjectIconView(name: name, size: size)
    }
}

/// Feuille « Choose project icon ».
struct ProjectIconPickerSheet: View {
    @Environment(\.colorScheme) private var scheme
    let projectName: String
    let current: ProjectIconChoice?
    let onSave: (ProjectIconChoice) -> Void
    let onClose: () -> Void

    @State private var tab = "icons"
    @State private var query = ""
    @State private var iconName: String?
    @State private var emoji: String?
    @State private var pasted = ""
    @State private var letters = ""
    @State private var color = "gray"

    private var draft: ProjectIconChoice? {
        switch tab {
        case "icons": return iconName.map { .lucide($0, color: color) }
        case "emoji":
            let p = pasted.trimmingCharacters(in: .whitespaces)
            if !p.isEmpty { return Self.isEmoji(p) ? .emoji(p) : nil }
            return emoji.map { .emoji($0) }
        default:
            let t = letters.trimmingCharacters(in: .whitespaces).uppercased()
            return Self.validLetters(t) ? .monogram(t, color: color) : nil
        }
    }

    /// Une ou deux lettres ou chiffres (T3 ProjectMonogramText).
    static func validLetters(_ t: String) -> Bool { (1...2).contains(t.count) && t.allSatisfy { $0.isLetter || $0.isNumber } }
    static func isEmoji(_ s: String) -> Bool { s.count == 1 && s.unicodeScalars.contains { $0.properties.isEmojiPresentation || $0.properties.isEmoji && $0.value > 0x238C } }

    private var icons: [String] {
        let all = Lucide.svg.keys.sorted()
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? all : all.filter { $0.contains(q) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Choose project icon").font(.system(size: 16, weight: .semibold))
                Text("Choose an icon, emoji, or monogram.").font(SFont.ui(13)).foregroundStyle(SettingsColors.muted(scheme))
            }
            preview
            Picker("Icon type", selection: $tab) {
                Text("Icons").tag("icons")
                Text("Emoji").tag("emoji")
                Text("Monogram").tag("monogram")
            }
            .pickerStyle(.segmented).labelsHidden()
            .accessibilityLabel("Icon type")
            if tab != "emoji" { colorRow }
            Group {
                switch tab {
                case "icons": iconsTab
                case "emoji": emojiTab
                default: monogramTab
                }
            }
            .frame(height: 256, alignment: .top)
            HStack {
                Spacer()
                SButton("Cancel") { onClose() }
                SButton("Save icon", prominent: true) {
                    if let d = draft { onSave(d); onClose() }
                }
                .disabled(draft == nil)
            }
        }
        .padding(20)
        .frame(width: 512)
        .onAppear(perform: seed)
    }

    private func seed() {
        switch current {
        case .lucide(let n, let c): tab = "icons"; iconName = n; color = c
        case .emoji(let e): tab = "emoji"; emoji = e
        case .monogram(let t, let c): tab = "monogram"; letters = t; color = c
        default: letters = T3.monogram(projectName)
        }
    }

    private var preview: some View {
        HStack(spacing: 12) {
            ProjectIconGlyph(name: projectName, size: 30, choice: draft ?? .monogram(T3.monogram(projectName), color: color))
                .frame(width: 44, height: 44)
                .background(RoundedRectangle(cornerRadius: 10).fill(T3.canvas(scheme)))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(SettingsColors.cardBorder(scheme), lineWidth: 1))
            VStack(alignment: .leading, spacing: 1) {
                Text(projectName).font(SFont.ui(13, .medium)).lineLimit(1)
                Text(tab == "icons" ? (iconName ?? "Icons") : tab == "emoji" ? "Emoji" : "Monogram")
                    .font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme)).lineLimit(1)
            }
            Spacer()
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(SettingsColors.card(scheme)))
    }

    private var colorRow: some View {
        HStack(spacing: 8) {
            Text("Color").font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.muted(scheme))
            HStack(spacing: 6) {
                ForEach(ProjectIconPalette.colors, id: \.value) { c in
                    Button { color = c.value } label: {
                        Circle().fill(c.color).frame(width: 16, height: 16)
                            .overlay(Circle().strokeBorder(SettingsColors.strong(scheme), lineWidth: color == c.value ? 2 : 0).padding(-3))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(c.label)
                    .accessibilityAddTraits(color == c.value ? .isSelected : [])
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Icon color")
        }
    }

    private var iconsTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("", text: $query, prompt: Text("Search all Lucide icons"))
                .textFieldStyle(.plain).font(SFont.ui(13)).padding(.horizontal, 8).frame(height: 28).sField()
                .accessibilityLabel("Search Lucide icons")
                .onExitCommand { query = "" }
            ScrollView {
                if icons.isEmpty {
                    Text("No icons found.").font(SFont.ui(13)).foregroundStyle(SettingsColors.muted(scheme))
                        .frame(maxWidth: .infinity).padding(.vertical, 40)
                } else {
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(34), spacing: 6), count: 12), spacing: 6) {
                        ForEach(icons, id: \.self) { n in
                            Button { iconName = n } label: {
                                LucideIcon(name: n, size: 16).foregroundStyle(ProjectIconPalette.color(color)).frame(width: 34, height: 34)
                                    .background(RoundedRectangle(cornerRadius: 7).fill(iconName == n ? Color.accentColor.opacity(0.22) : Color.primary.opacity(0.04)))
                            }
                            .buttonStyle(.plain).help(n).accessibilityLabel(n)
                        }
                    }
                }
            }
        }
    }

    private var emojiTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(ProjectIconPalette.emojis, id: \.section) { s in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(s.section).font(SFont.ui(11, .medium)).foregroundStyle(SettingsColors.muted(scheme))
                        LazyVGrid(columns: Array(repeating: GridItem(.fixed(34), spacing: 6), count: 12), spacing: 6) {
                            ForEach(s.items, id: \.0) { e in
                                Button { emoji = e.0; pasted = "" } label: {
                                    Text(e.0).font(.system(size: 18)).frame(width: 34, height: 34)
                                        .background(RoundedRectangle(cornerRadius: 7).fill(emoji == e.0 && pasted.isEmpty ? Color.accentColor.opacity(0.22) : Color.primary.opacity(0.04)))
                                }
                                .buttonStyle(.plain).help(e.1).accessibilityLabel(e.1)
                            }
                        }
                    }
                }
                Text("Or paste any emoji").font(SFont.ui(11, .medium)).foregroundStyle(SettingsColors.muted(scheme))
                TextField("", text: $pasted, prompt: Text("Paste an emoji"))
                    .textFieldStyle(.plain).font(SFont.ui(13)).padding(.horizontal, 8).frame(width: 140, height: 28).sField()
                    .accessibilityLabel("Custom emoji")
            }
        }
    }

    private var monogramTab: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Letters").font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.muted(scheme))
            TextField("", text: $letters)
                .textFieldStyle(.plain).font(SFont.ui(13)).padding(.horizontal, 8).frame(width: 120, height: 28).sField()
                .accessibilityLabel("Letters")
                .onChange(of: letters) { _, v in if v.count > 2 { letters = String(v.prefix(2)) } }
            Text("One or two letters or numbers.").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
        }
    }
}
