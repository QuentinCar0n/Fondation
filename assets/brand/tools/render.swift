// Renders SVG files to square PNGs with the system SVG renderer (CoreSVG via NSImage).
//   swift render.swift IN.svg OUT.png SIZE [IN.svg OUT.png SIZE ...]
import AppKit

let args = Array(CommandLine.arguments.dropFirst())
guard args.count % 3 == 0, !args.isEmpty else {
    FileHandle.standardError.write("usage: render.swift IN.svg OUT.png SIZE ...\n".data(using: .utf8)!)
    exit(2)
}
for i in stride(from: 0, to: args.count, by: 3) {
    let input = URL(fileURLWithPath: args[i]), output = URL(fileURLWithPath: args[i + 1])
    guard let size = Int(args[i + 2]), let image = NSImage(contentsOf: input) else {
        FileHandle.standardError.write("cannot read \(input.path)\n".data(using: .utf8)!)
        exit(1)
    }
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: size, height: size)
    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    ctx.imageInterpolation = .high
    NSGraphicsContext.current = ctx
    NSColor.clear.set()
    NSRect(x: 0, y: 0, width: size, height: size).fill()
    image.draw(in: NSRect(x: 0, y: 0, width: size, height: size), from: .zero, operation: .sourceOver, fraction: 1)
    ctx.flushGraphics()
    NSGraphicsContext.restoreGraphicsState()
    let srgb = rep.converting(to: .sRGB, renderingIntent: .default) ?? rep
    try! srgb.representation(using: .png, properties: [:])!.write(to: output)
}
