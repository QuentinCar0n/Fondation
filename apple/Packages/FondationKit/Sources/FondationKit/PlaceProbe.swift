import SwiftUI

/// Where every message is, at each layout pass that moves or resizes it (E2E bench, scenario ET1): a jump that
/// lasts one frame is on no picture, and the film of a Mac window has too few frames to show it. Mac Debug builds only,
/// and only when the environment sets `FONDATION_PLACE_PROBE=<file>`: one JSON line per change, read by
/// `scripts/e2e-user/checks/places.mjs`. `d` counts the drawings of the app: of two places with the same `d`, only the
/// last one was drawn.
extension View {
    @ViewBuilder func placeProbe(_ id: String) -> some View {
        #if DEBUG && os(macOS)
        if let probe = PlaceProbe.shared {
            onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { probe.write(id, $0) }
        } else {
            self
        }
        #else
        self
        #endif
    }
}

#if DEBUG && os(macOS)
@MainActor
final class PlaceProbe {
    static let shared: PlaceProbe? = {
        guard let path = ProcessInfo.processInfo.environment["FONDATION_PLACE_PROBE"] else { return nil }
        return PlaceProbe(path: path)
    }()

    private let file: FileHandle
    private var drawings = 0

    init?(path: String) {
        guard !path.isEmpty, FileManager.default.createFile(atPath: path, contents: nil),
              let file = FileHandle(forWritingAtPath: path) else { return nil }
        self.file = file
        // Core Animation draws when the main loop goes to rest (its observer has the order 2,000,000): this one comes after.
        let rest = CFRunLoopActivity([.beforeWaiting, .exit]).rawValue
        let drawn = CFRunLoopObserverCreateWithHandler(nil, rest, true, CFIndex.max) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.drawings += 1 }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), drawn, .commonModes)
    }

    func write(_ id: String, _ frame: CGRect) {
        let row: [String: Any] = ["t": Int(Date().timeIntervalSince1970 * 1000), "d": drawings, "id": id,
                                  "y": Double(frame.minY), "h": Double(frame.height)]
        guard var line = try? JSONSerialization.data(withJSONObject: row, options: .sortedKeys) else { return }
        line.append(0x0A)
        try? file.write(contentsOf: line)
    }
}
#endif
