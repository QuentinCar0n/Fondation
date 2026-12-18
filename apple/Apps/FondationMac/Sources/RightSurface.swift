import FondationKit
import SwiftUI

/// A surface of the right panel (tab kind), with its launcher letter, its ⌥⌘ shortcut and its icons.
enum RightSurface: String, CaseIterable, Identifiable {
    case browser = "Browser"
    case terminal = "Terminal"
    case files = "Files"
    case diff = "Diff"
    case pullRequest = "Pull request"
    case linkedItems = "Linked items"
    case device = "Device"
    case sideChat = "Side chat"
    case subagents = "Subagents"
    var id: String { rawValue }
    var title: String { rawValue }

    /// Letter of the surface's ⌥⌘ shortcut and of its key in the "+" launcher. Browser and Subagents
    /// do not use their first letter: ⌥⌘B (Right Panel: Toggle) and ⌥⌘A (Theme: Select) belong to the
    /// keybinding catalog, whose router takes them before any view shortcut.
    var shortcutLetter: String {
        switch self {
        case .browser: return "R"
        case .subagents: return "G"
        default: return String(key.prefix(1).uppercased())
        }
    }

    /// Identifiant court (lettre de raccourci T3 : B, T, F, D, P, L, M, S).
    var key: String {
        switch self {
        case .browser: return "browser"
        case .terminal: return "terminal"
        case .files: return "files"
        case .diff: return "diff"
        case .pullRequest: return "pr"
        case .linkedItems: return "linked"
        case .device: return "mdevice"
        case .sideChat: return "sidechat"
        case .subagents: return "agents"
        }
    }

    /// Icône lucide du menu "+" et des onglets T3.
    var t3Icon: T3IconName {
        switch self {
        case .diff: return .fileDiff
        case .files: return .files
        case .terminal: return .squareTerminal
        case .pullRequest: return .pullRequests
        case .linkedItems: return .link2
        case .browser: return .earth
        case .device: return .smartphone
        case .sideChat: return .messages
        case .subagents: return .bot
        }
    }

    var icon: String {
        switch self {
        case .diff: return "doc.text"
        case .files: return "doc.on.doc"
        case .terminal: return "terminal"
        case .pullRequest: return "arrow.triangle.pull"
        case .linkedItems: return "link"
        case .browser: return "globe"
        case .device: return "iphone"
        case .sideChat: return "bubble.left.and.bubble.right"
        case .subagents: return "person.2"
        }
    }
}
