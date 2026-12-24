import SwiftUI

/// The output of an opened command on the Mac (issue #9): a panel of limited height that stays at its
/// end while lines arrive, as on the iPhone and iPad.
struct CommandOutputPanel: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.timelineCommandOutputCut) private var outputCut
    let item: TurnItem
    let output: String?

    static let maxHeight: CGFloat = 320

    private var text: String { output.flatMap { $0.isEmpty ? nil : $0 } ?? CommandOutputWords.empty(item) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if item.kind.commandId.map(outputCut) == true {
                Text(CommandOutputWords.cut).textFont(11).foregroundStyle(.secondary)
            }
            ScrollView([.horizontal, .vertical]) {
                Text(text)
                    .textFont(11.5, design: .monospaced)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize()
                    .padding(10)
            }
            .defaultScrollAnchor(.bottomLeading)
            .frame(maxHeight: Self.maxHeight)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(FondationPalette.codeBlock(scheme))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }
}
