import SwiftUI

/// Reading sizes of conversations and lists, in one place for the Mac, iPhone and iPad.
/// Every size here is the size at the default Text size: Settings > Appearance > Text size and
/// Dynamic Type (iPhone and iPad) still scale it.
public enum ReadingMetrics {
    /// Mac (and an iPad timeline in its desktop layout): message, reply and composer text.
    public static let macMessage: CGFloat = 15
    /// iPhone and iPad: message and reply text before Dynamic Type, the system body size.
    public static let mobileMessage: CGFloat = 17
    /// iPhone and iPad: chat title in every list (home, Chats, search), the size of a message.
    public static let mobileListTitle: CGFloat = 17
    /// Mac: thread title in the sidebar.
    public static let macListTitle: CGFloat = 14
    /// Space between two timeline rows (messages, tool groups, cards) on both platforms.
    public static let timelineGap: CGFloat = 24
    /// Space added between two lines of a message or a reply, as a part of its size.
    public static let lineSpacing: CGFloat = 0.5
    /// Space between a reply and its action bar.
    public static let replyActionsGap: (mobile: CGFloat, mac: CGFloat) = (12, 8)
    /// Height of the action bar of a reply, and of the live line that stands in its place while the turn runs (#23).
    public static let answerBar: (mobile: CGFloat, mac: CGFloat) = (32, 20)
}

/// Point size of message text in a timeline row: the Mac Text size setting on the Mac, Dynamic
/// Type and Settings > Appearance > Text size on the iPhone and iPad. User messages and replies
/// read it, so both always have the same size.
struct TimelineMessageSize: DynamicProperty {
    @Environment(\.appFonts) private var appFonts
    @Environment(\.timelineMobileActions) private var mobile
    #if os(iOS)
    @ScaledMetric(relativeTo: .body) private var mobileBase: CGFloat = ReadingMetrics.mobileMessage
    @Environment(\.timelineReplyScale) private var replyScale
    #endif

    var points: CGFloat {
        #if os(iOS)
        return mobile ? (mobileBase * replyScale).rounded() : ReadingMetrics.macMessage
        #else
        return (ReadingMetrics.macMessage * appFonts.textScale).rounded()
        #endif
    }

    func font(weight: Font.Weight = .regular) -> Font { .system(size: points, weight: weight) }
}
