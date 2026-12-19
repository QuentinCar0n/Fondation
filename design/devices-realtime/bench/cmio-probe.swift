// Lists the capture devices macOS exposes once screen capture devices are allowed
// (kCMIOHardwarePropertyAllowScreenCaptureDevices), as QuickTime does for a USB iPhone or iPad.
// Observes only: it never opens a capture session.
//   xcrun swiftc -O cmio-probe.swift -o cmio-probe && ./cmio-probe
import AVFoundation
import CoreMediaIO

var prop = CMIOObjectPropertyAddress(
    mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyAllowScreenCaptureDevices),
    mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
    mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
var allow: UInt32 = 1
let st = CMIOObjectSetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &prop, 0, nil,
                                   UInt32(MemoryLayout<UInt32>.size), &allow)
print("allow screen capture devices: status \(st)")
print("camera authorization: \(AVCaptureDevice.authorizationStatus(for: .video).rawValue) (0 not determined, 3 authorized)")
// The iOS screen device shows up a second or two after the property is set.
for i in 0..<8 {
    let s = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: nil, position: .unspecified)
    print("t=\(i)s", s.devices.map {
        "\($0.localizedName) model=\($0.modelID) muxed=\($0.hasMediaType(.muxed)) video=\($0.hasMediaType(.video))"
    })
    Thread.sleep(forTimeInterval: 1)
}
