import Foundation

/// iOS "Tool calls in chat" (Settings > Appearance, `MobilePref.toolCalls`): which tool rows the thread
/// timeline keeps. Approvals, questions, errors and every other standalone row always show. The shared
/// filter is `TimelineToolCallFilter` (the Mac setting); iOS adds "Hide all".
public enum MobileToolCalls {
    public static let defaultValue = "show-all"

    public static let options: [(id: String, label: String)] = [
        ("show-all", "Show all"), ("hide-successful", "Hide successful"), ("hide-all", "Hide all"), ("zen", "Zen"),
    ]

    /// Timeline items shown for the stored value.
    public static func visible(_ items: [TurnItem], stored: String?, workingRunId: String?) -> [TurnItem] {
        switch stored ?? defaultValue {
        case "hide-successful": TimelineToolCallFilter.visible(items, mode: .hideSuccessful, workingRunId: workingRunId)
        case "hide-all": items.filter { !TimelineToolCallFilter.isToolCall($0) }
        case "zen": TimelineToolCallFilter.visible(items, mode: .zen, workingRunId: workingRunId)
        default: items
        }
    }
}
