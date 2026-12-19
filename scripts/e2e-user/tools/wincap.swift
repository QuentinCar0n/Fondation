// Captures the largest on-screen window of the process whose executable path contains a given text
// (for the Mac shots of the E2E bench while `mac.mjs screenshot` returns blank 500x500 files, design
// system plan step 0.2). Matching the path, not the name, never picks the installed Fondation.app.
//
//   swift scripts/e2e-user/tools/wincap.swift fd-e2e-build out.png
//
// Exit 1 when no window of such a process larger than 600 x 400 is on screen.

import CoreGraphics
import Darwin
import Foundation

let args = CommandLine.arguments
guard args.count == 3 else {
    FileHandle.standardError.write("usage: wincap.swift <owner> <out.png>\n".data(using: .utf8)!)
    exit(64)
}
let owner = args[1]

func path(of pid: Int32) -> String {
    var buf = [CChar](repeating: 0, count: 4096)
    let n = proc_pidpath(pid, &buf, UInt32(buf.count))
    return n > 0 ? String(cString: buf) : ""
}
let out = args[2]
let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
let candidates = list.compactMap { w -> (Int, Double)? in
    guard let pid = w[kCGWindowOwnerPID as String] as? Int32, path(of: pid).contains(owner),
          (w[kCGWindowLayer as String] as? Int) == 0,
          let id = w[kCGWindowNumber as String] as? Int,
          let b = w[kCGWindowBounds as String] as? [String: Double],
          let width = b["Width"], let height = b["Height"], width > 600, height > 400 else { return nil }
    return (id, width * height)
}
guard let best = candidates.max(by: { $0.1 < $1.1 }) else {
    FileHandle.standardError.write("no window of \(owner) on screen\n".data(using: .utf8)!)
    exit(1)
}
try? FileManager.default.createDirectory(at: URL(fileURLWithPath: out).deletingLastPathComponent(), withIntermediateDirectories: true)
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
p.arguments = ["-x", "-o", "-l\(best.0)", out]
try p.run()
p.waitUntilExit()
exit(p.terminationStatus)
