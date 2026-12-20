import SwiftUI

// Moved out of MobileMiscFiles.swift (file size budget): the glass container of the Files buttons.

/// Several glass controls side by side merge into one group (GlassEffectContainer on iOS 26).
struct FilesGlassGroup<Content: View>: View {
    var spacing: CGFloat = 8
    @ViewBuilder var content: Content
    var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) { HStack(spacing: spacing) { content } }
        } else {
            HStack(spacing: spacing) { content }
        }
    }
}
