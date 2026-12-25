// mac-film OUT SECONDS: watches the window of the bench Mac app and writes each new frame as one JSON line,
// `{"t": ms, "rows": [...]}`: when it was on screen, and how many points of the chat column are drawn on in each slice of
// 4 points, from the top of the window. No picture is kept. Read by lib/places.mjs (scenario ET1).
// The film of `screencapture` has two frames per second when little changes: a short jump is in none of them.
import AppKit
import ScreenCaptureKit

let bundle = "com.ultra.fondation.mac.e2e", slice = 4
_ = NSApplication.shared

final class Film: NSObject, SCStreamOutput, SCStreamDelegate {
    private let file: FileHandle
    private(set) var ended = false

    init?(path: String) {
        guard FileManager.default.createFile(atPath: path, contents: nil), let file = FileHandle(forWritingAtPath: path) else { return nil }
        self.file = file
    }

    func begin() { ended = false }
    func stream(_ stream: SCStream, didStopWithError error: Error) { ended = true }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard let info = (CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              info[.status] as? Int == SCFrameStatus.complete.rawValue, let shown = info[.displayTime] as? UInt64,
              let picture = buffer.imageBuffer else { return }
        let age = Double(mach_absolute_time()) - Double(shown)
        var base = mach_timebase_info()
        mach_timebase_info(&base)
        let t = Date().timeIntervalSince1970 * 1000 - age * Double(base.numer) / Double(base.denom) / 1e6
        CVPixelBufferLockBaseAddress(picture, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(picture, .readOnly) }
        guard let bytes = CVPixelBufferGetBaseAddress(picture)?.assumingMemoryBound(to: UInt8.self) else { return }
        let width = CVPixelBufferGetWidth(picture), height = CVPixelBufferGetHeight(picture), stride = CVPixelBufferGetBytesPerRow(picture)
        var rows = [Int](repeating: 0, count: (height + slice - 1) / slice)
        for y in 0..<height {
            let line = bytes + y * stride
            let ground = Int(line[1]) // the green of the first point: the background of the chat, light or dark
            for x in 0..<width where abs(Int(line[x * 4 + 1]) - ground) > 60 { rows[y / slice] += 1 }
        }
        try? file.write(contentsOf: Data("{\"t\":\(Int(t)),\"rows\":\(rows)}\n".utf8))
    }
}

func window() async -> SCWindow? {
    let all = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    return all?.windows.filter { $0.owningApplication?.bundleIdentifier == bundle && $0.frame.width > 1000 }.max { $0.frame.width < $1.frame.width }
}

guard CommandLine.arguments.count == 3, let seconds = Double(CommandLine.arguments[2]), let film = Film(path: CommandLine.arguments[1]) else {
    print("usage: mac-film OUT SECONDS"); exit(2)
}
Task {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        guard let w = await window() else { try? await Task.sleep(for: .milliseconds(200)); continue }
        let set = SCStreamConfiguration()
        // The middle of the window: the chat, without the sidebar and the panel on the right.
        set.sourceRect = CGRect(x: w.frame.width * 0.3, y: 0, width: w.frame.width * 0.35, height: w.frame.height)
        set.width = Int(set.sourceRect.width); set.height = Int(set.sourceRect.height)
        set.minimumFrameInterval = CMTime(value: 1, timescale: 240)
        set.queueDepth = 8; set.showsCursor = false; set.pixelFormat = kCVPixelFormatType_32BGRA
        film.begin()
        let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: w), configuration: set, delegate: film)
        do {
            try stream.addStreamOutput(film, type: .screen, sampleHandlerQueue: DispatchQueue(label: "film"))
            try await stream.startCapture()
        } catch { print("no film: \(error.localizedDescription)"); exit(1) }
        while Date() < end, !film.ended, await window()?.windowID == w.windowID { try? await Task.sleep(for: .milliseconds(300)) }
        try? await stream.stopCapture()
    }
    exit(0)
}
RunLoop.main.run()
