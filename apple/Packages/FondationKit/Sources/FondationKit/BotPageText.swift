import Foundation

// [bots] Words and rules shared by the bot page on iPhone and on the Mac: the gray status line under
// the bot's name, the open approval cards its bottom panel answers, and the readable name of an app
// named by its bundle ID.

/// The gray line under a bot's name: "Asleep until 08:00", "Next check in 12 min", "Working", or
/// "Needs you" (the only case drawn with a small amber dot). Status words come from FStatus.
public enum BotStatusLine {
    public static func text(bot: Bot, feed: BotTodayFeed?, waiting: Bool, allStopped: Bool, now: Date) -> (text: String, waiting: Bool) {
        if allStopped || bot.status == .stopped { return (FStatus.stopped.label, false) }
        switch bot.status {
        case .waitingApproval, .blocked: return (FStatus.needsYou.label, true)
        case .paused: return (FStatus.paused.label, false)
        default: break
        }
        if waiting { return (FStatus.needsYou.label, true) }
        if bot.status == .working { return (FStatus.working.label, false) }
        guard let feed, feed.proactive.enabled, let at = feed.proactive.nextCheckAt else { return (FStatus.idle.label, false) }
        if feed.proactive.quietNow { return ("Asleep until \(BotProactiveText.clock(at))", false) }
        let mins = Int(((Double(at) / 1000 - now.timeIntervalSince1970) / 60).rounded(.up))
        if mins <= 0 { return ("Checking now", false) }
        if mins < 60 { return ("Next check in \(mins) min", false) }
        return ("Next check at \(BotProactiveText.clock(at))", false)
    }
}

/// The approval cards a bot's page answers in its bottom panel.
public enum BotApprovalQueue {
    /// Open cards of the bot's home thread, oldest first: no decision yet, and the thread still
    /// waits on them (its run awaits input, the bot says it waits for an OK, or no turn asked).
    public static func openCards(_ bot: Bot, page: TimelinePage?) -> [TurnItem] {
        guard let page, page.thread.id == bot.homeThreadId else { return [] }
        let waits = page.thread.runState.isAwaitingInput || bot.status == .waitingApproval
        return page.items.filter {
            $0.kind.type == "approval_request" && $0.kind.requestId != nil && $0.kind.decision == nil
                && (waits || $0.runId == PendingRequest.standaloneRunId)
        }
    }
}

/// Readable name of an app named by its bundle ID, when the app itself cannot be asked.
public enum BotAppName {
    /// Apple apps by exact bundle ID, lowercased.
    public static let known: [String: String] = [
        "com.apple.textedit": "TextEdit", "com.apple.notes": "Notes", "com.apple.safari": "Safari",
        "com.apple.mail": "Mail", "com.apple.ical": "Calendar", "com.apple.reminders": "Reminders",
        "com.apple.mobilesms": "Messages", "com.apple.finder": "Finder", "com.apple.terminal": "Terminal",
        "com.apple.dt.xcode": "Xcode", "com.apple.preview": "Preview", "com.apple.music": "Music",
        "com.apple.photos": "Photos", "com.apple.addressbook": "Contacts", "com.apple.iwork.numbers": "Numbers",
        "com.apple.iwork.pages": "Pages", "com.apple.iwork.keynote": "Keynote",
        "com.apple.systempreferences": "System Settings", "com.apple.facetime": "FaceTime",
        "com.apple.maps": "Maps", "com.apple.shortcuts": "Shortcuts",
        "com.apple.iphonesimulator": "Simulator", "com.apple.activitymonitor": "Activity Monitor",
        "com.apple.console": "Console", "com.apple.keychainaccess": "Keychain Access",
        "com.apple.passwords": "Passwords", "com.1password.1password": "1Password",
        "com.agilebits.onepassword7": "1Password 7", "com.bitwarden.desktop": "Bitwarden",
    ]

    /// "com.apple.TextEdit" gives "TextEdit", "com.example.my-app" gives "My app".
    public static func displayName(_ bundleId: String) -> String {
        if let k = known[bundleId.lowercased()] { return k }
        guard let last = bundleId.split(separator: ".").last, !last.isEmpty else { return bundleId }
        var name = last.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
        if let first = name.first, first.isLowercase { name = first.uppercased() + name.dropFirst() }
        return name
    }

    /// The bundle ID an approval's action names, if any ("Open com.apple.TextEdit").
    public static func bundleId(inAction text: String) -> String? {
        let words = text.split(whereSeparator: { $0 == " " || $0 == "\"" || $0 == "'" || $0 == "(" || $0 == ")" || $0 == "," })
            .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: ".:;")) }
        for w in words {
            let parts = w.split(separator: ".", omittingEmptySubsequences: false)
            if parts.count >= 3, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" } }) {
                return w
            }
        }
        for (id, name) in known where words.contains(name) { return id }
        return nil
    }
}
