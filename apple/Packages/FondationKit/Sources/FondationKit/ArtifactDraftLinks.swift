import Foundation
import Observation
import SwiftUI

/// The artifact a draft asks to change (#31), beside the words of the draft: the composer shows a chip,
/// never the line the agent reads. The line leaves the text when a message comes back to a composer
/// ("Edit from here", a queued or unsent message, a refused one) and returns to it when the draft is sent.
///
/// Same keys and same place on disk as `ComposerDraftStore`, which owns it. One artifact per draft: with two
/// messages in one field, the last one that came back.
@MainActor @Observable
public final class ArtifactDraftLinks {
    /// By draft, the line of the message: the format of the contract is the format on disk.
    private var lines: [String: String]
    @ObservationIgnored private let disk: DeviceStore
    private static let storageKey = "fondation.draftArtifacts.v1"

    public init(disk: DeviceStore = DeviceStore()) {
        self.disk = disk
        lines = disk.read(Self.storageKey) ?? [:]
    }

    public func reference(_ key: String) -> ArtifactReference? { lines[key].flatMap { ArtifactReference.extract($0).reference } }

    public func set(_ reference: ArtifactReference?, for key: String) {
        guard lines[key] != reference?.line else { return }
        lines[key] = reference?.line
        disk.write(Self.storageKey, lines)
    }

    /// A message comes back to the draft `key`: its words. A text without an artifact changes nothing here.
    public func take(_ text: String, for key: String) -> String {
        let (reference, words) = ArtifactReference.takeOut(text)
        if let reference { set(reference, for: key) }
        return words
    }

    /// The words of the draft `key` as a message, with the line of its artifact.
    public func message(_ words: String, for key: String) -> String {
        guard let reference = reference(key), ArtifactReference.extract(words).reference == nil else { return words }
        return words.isEmpty ? reference.line : reference.message(words)
    }
}

/// The artifact of the draft, over the text field: a tap opens it, the cross removes the link.
public struct ArtifactDraftChip: View {
    let draftKey: String
    let store: FondationStoreViewModel
    private let links = ComposerDraftStore.shared.artifacts
    @Environment(\.colorScheme) private var scheme
    #if os(iOS)
    private static let target: CGFloat = 44
    #else
    private static let target: CGFloat = 28
    #endif

    public init(draftKey: String, store: FondationStoreViewModel) {
        self.draftKey = draftKey
        self.store = store
    }

    public var body: some View {
        if let reference = links.reference(draftKey) {
            chip(reference)
                .frame(maxWidth: .infinity, alignment: .leading)
                #if os(iOS)
                .padding(.bottom, 8)
                #else
                .padding(.horizontal, 16)
                .padding(.top, 10)
                #endif
                .transition(.opacity)
        }
    }

    private func chip(_ reference: ArtifactReference) -> some View {
        HStack(spacing: 0) {
            ArtifactReferenceChip(reference: reference, store: store, filled: false)
            Button { withAnimation(FMotion.fade) { links.set(nil, for: draftKey) } } label: {
                Image(systemName: "xmark").glyphFont(11, weight: .semibold).foregroundStyle(.secondary)
                    .frame(width: Self.target, height: Self.target)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove artifact")
            .accessibilityIdentifier("fd.artifact.draft.remove")
        }
        #if os(iOS)
        // Over the conversation: glass, like the field under it.
        .fondationGlass(Capsule(), interactive: true)
        #else
        .background(Color.primary.opacity(0.08), in: Capsule())
        #endif
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.artifact.draft")
    }
}
