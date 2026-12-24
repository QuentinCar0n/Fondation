import FondationKit
import Network
import Observation
import SwiftUI

// Offline-first thread screen (iMessage style). A thread never waits for its environment:
// - its cached transcript (FondationKit ThreadPageCache) shows at once, or a skeleton of the
//   timeline on a first open (MobileThreadSkeleton);
// - the connection shows in one place above the composer, from the app's one connection model
//   (MobileConnectionPresence.swift): nothing under 3 s, "Reconnecting to <Mac> 0:12" up to 20 s,
//   then a card "<Mac> is offline" with the cause, Retry and Computers;
// - messages typed meanwhile wait in the outbox ("Will send when connected", MobileThreadOutbox).

/// Network path of the device, for "This iPhone is offline".
@MainActor @Observable
final class MobileNetworkPath {
    static let shared = MobileNetworkPath()
    private(set) var available = true
    @ObservationIgnored private let monitor = NWPathMonitor()

    private init() {
        monitor.pathUpdateHandler = { path in
            let ok = path.status == .satisfied
            Task { @MainActor in
                if MobileNetworkPath.shared.available != ok { MobileNetworkPath.shared.available = ok }
            }
        }
        monitor.start(queue: DispatchQueue(label: "fondation.mobile.network-path"))
    }
}

/// The thread's connection status above the composer (MobileConnectionPresenceView).
struct MobileThreadConnectionStatus: View {
    let store: FondationStoreViewModel

    var body: some View {
        MobileConnectionPresenceView(store: store, context: .thread)
    }
}

/// First open of a thread with nothing cached: the shape of a
/// conversation over the whole timeline, anchored at the bottom like the real feed (newest turn
/// just above the composer), so the screen never looks half empty on any size.
///
/// Cheap by construction: every shape is static and drawn once as a mask whose alpha encodes its
/// tone (bubble, text line, code block). Two layers sit under that mask: a flat tint and one wide,
/// soft sweep moved by a single repeating offset animation (no per-frame body, no TimelineView).
/// Reduce Motion drops the sweep and keeps the shapes still.
struct MobileThreadSkeleton: View {
    /// Width of the reading column (the timeline's `colWidth`); the skeleton centers in the space it gets.
    var columnWidth: CGFloat? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sweep = false

    enum Block {
        case user([CGFloat])   // right-aligned bubble, line widths as a fraction of the bubble's max width
        case text([CGFloat])   // assistant paragraph, line widths as a fraction of the column
        case tool(CGFloat)     // tool-call row: glyph, label, trailing detail
        case code([CGFloat])   // code block: short indented lines in a tinted card
    }

    /// One stretch of conversation, oldest first. Repeated upward until the screen is full.
    static let script: [Block] = [
        .user([0.66]),
        .text([0.95, 0.89, 0.97, 0.48]),
        .tool(0.44),
        .tool(0.31),
        .text([0.92, 0.7]),
        .code([0.52, 0.78, 0.64, 0.36]),
        .user([0.82, 0.44]),
        .text([0.96, 0.85, 0.91, 0.94, 0.58]),
        .tool(0.38),
        .text([0.88, 0.4]),
    ]
    /// Rough height of one `script` pass at phone widths, used only to decide how many passes fill the screen.
    private static let scriptHeight: CGFloat = 640

    var body: some View {
        GeometryReader { geo in
            let col = min(columnWidth ?? geo.size.width, geo.size.width)
            let passes = max(1, Int((geo.size.height / Self.scriptHeight).rounded(.up)) + 1)
            ZStack {
                MStyle.fg.opacity(0.11)
                if !reduceMotion {
                    LinearGradient(stops: [.init(color: .clear, location: 0),
                                           .init(color: MStyle.fg.opacity(0.07), location: 0.35),
                                           .init(color: MStyle.fg.opacity(0.11), location: 0.5),
                                           .init(color: MStyle.fg.opacity(0.07), location: 0.65),
                                           .init(color: .clear, location: 1)],
                                   startPoint: .leading, endPoint: .trailing)
                        .frame(width: geo.size.width * 0.9)
                        .offset(x: (sweep ? 1 : -1) * geo.size.width)
                        // On this view alone. Started with `withAnimation`, the loop also took what appeared in the same
                        // update: the title of the chat faded in again and again, for as long as the chat was open.
                        .animation(.linear(duration: 2.2).repeatForever(autoreverses: false), value: sweep)
                }
            }
            .mask {
                VStack(alignment: .leading, spacing: 24) {
                    ForEach(0..<(passes * Self.script.count), id: \.self) { i in
                        block(Self.script[i % Self.script.count], width: col)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: col)
                .frame(width: geo.size.width, height: geo.size.height, alignment: .bottom)
                .mask(LinearGradient(stops: [.init(color: .clear, location: 0),
                                             .init(color: .black, location: 0.22),
                                             .init(color: .black, location: 1)],
                                     startPoint: .top, endPoint: .bottom))
            }
            .clipped()
        }
        .allowsHitTesting(false)
        .onAppear { sweep = true }
        .accessibilityElement()
        .accessibilityLabel("Opening chat")
        .accessibilityValue("Loading conversation")
    }

    private func bar(_ width: CGFloat, height: CGFloat = 10, alpha: Double = 1) -> some View {
        Capsule().fill(.black.opacity(alpha)).frame(width: max(24, width), height: height)
    }

    @ViewBuilder
    private func block(_ b: Block, width: CGFloat) -> some View {
        switch b {
        case .user(let lines):
            let maxLine = width * 0.62
            HStack(spacing: 0) {
                Spacer(minLength: width * 0.2)
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(lines.indices, id: \.self) { i in bar(maxLine * lines[i]) }
                }
                .padding(.horizontal, 16).padding(.vertical, 14)
                .background(.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            }
        case .text(let lines):
            VStack(alignment: .leading, spacing: 10) {
                ForEach(lines.indices, id: \.self) { i in bar(width * lines[i], alpha: 0.72) }
            }
        case .tool(let f):
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 4, style: .continuous).fill(.black.opacity(0.6)).frame(width: 14, height: 14)
                bar(width * f, height: 9, alpha: 0.6)
                bar(width * 0.12, height: 9, alpha: 0.35)
                Spacer(minLength: 0)
            }
        case .code(let lines):
            VStack(alignment: .leading, spacing: 10) {
                ForEach(lines.indices, id: \.self) { i in
                    bar((width - 32) * lines[i], height: 8, alpha: 0.7).padding(.leading, i == 1 || i == 2 ? 18 : 0)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }
}

/// Hosts `MobileThreadSkeleton` over the timeline while a thread's first page loads. It stays invisible
/// for the first 150 ms, so a fast load never flashes a skeleton, then fades in. The caller removes it
/// with an opacity transition when the page arrives: the real feed is already laid out underneath, so
/// the skeleton crossfades away with no layout jump (it never takes part in the timeline's layout).
struct MobileThreadSkeletonOverlay: View {
    var columnWidth: CGFloat
    @Environment(\.mobileFloatingBottomInset) private var bottomInset
    @State private var shown = false

    var body: some View {
        MobileThreadSkeleton(columnWidth: columnWidth)
            .padding(.top, 4)
            .padding(.bottom, bottomInset + 16)
            .opacity(shown ? 1 : 0)
            .task {
                try? await Task.sleep(for: .milliseconds(150))
                withAnimation(.easeOut(duration: 0.25)) { shown = true }
            }
    }
}
