/// The place that the sidebar of the Mac marks: one at a time.
public enum SidebarPlace {
    /// The chat whose row is marked: the open chat, or none while a page (Health, an automation, the
    /// issues...) takes its place. Usage is a window above the chat: the chat keeps its mark.
    public static func markedChat(_ chat: String?, page: String?) -> String? {
        page == nil || page == MainPageDescriptor.macUsage.id ? chat : nil
    }
}
