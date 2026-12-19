import Foundation

// [bots] Design v4 "Always allow": after the user taps Go twice for the same app on the same bot,
// the thread offers once to add that app to the bot's allowed apps. The count stays on this
// device (UserDefaults), one key per bot and bundle id. No hidden gesture: the offer is a line.

public struct BotGoCounter: @unchecked Sendable {
    /// Go taps on the same app before the offer shows.
    public static let threshold = 2

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public static func countKey(botId: String, bundleId: String) -> String {
        "fondation.bot.go.\(botId).\(bundleId.lowercased())"
    }

    public static func offerKey(botId: String, bundleId: String) -> String {
        "fondation.bot.alwaysAllow.\(botId).\(bundleId.lowercased())"
    }

    public func count(botId: String, bundleId: String) -> Int {
        defaults.integer(forKey: Self.countKey(botId: botId, bundleId: bundleId))
    }

    /// Records a Go on a card acting in `bundleId`. Returns true when this Go reaches the
    /// threshold: the card `requestId` then carries the "Always allow" offer. An app already
    /// allowed is not counted.
    @discardableResult
    public func recordGo(botId: String, bundleId: String, requestId: String, alreadyAllowed: Bool) -> Bool {
        guard !alreadyAllowed, !botId.isEmpty, !bundleId.isEmpty else { return false }
        let key = Self.countKey(botId: botId, bundleId: bundleId)
        let n = defaults.integer(forKey: key) + 1
        defaults.set(n, forKey: key)
        guard n >= Self.threshold else { return false }
        defaults.set(requestId, forKey: Self.offerKey(botId: botId, bundleId: bundleId))
        return true
    }

    /// The card under which the offer shows, while it stands.
    public func offerRequestId(botId: String, bundleId: String) -> String? {
        defaults.string(forKey: Self.offerKey(botId: botId, bundleId: bundleId))
    }

    /// True when the resolved card `requestId` shows the "Always allow" line.
    public func offers(botId: String, bundleId: String, requestId: String, alreadyAllowed: Bool) -> Bool {
        !alreadyAllowed && offerRequestId(botId: botId, bundleId: bundleId) == requestId
    }

    /// The app was added to the allowed apps (or the user said no): no more count, no more offer.
    public func reset(botId: String, bundleId: String) {
        defaults.removeObject(forKey: Self.countKey(botId: botId, bundleId: bundleId))
        defaults.removeObject(forKey: Self.offerKey(botId: botId, bundleId: bundleId))
    }

    /// Line shown under the card: "TextEdit approved twice." (the link "Always allow" follows).
    public static func offerText(appName: String) -> String {
        "\(appName) approved twice."
    }
}
