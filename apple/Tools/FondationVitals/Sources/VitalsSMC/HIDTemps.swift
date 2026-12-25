// Left out of Vitals Lite (APPSTORE): SMC and IOHIDEventSystemClient are private APIs (guideline 2.5.1).
#if !APPSTORE

import Foundation
import VitalsCore

/// Temperature fallback through the private IOHIDEventSystemClient API, resolved with dlsym.
/// Read only. Names are HID product names (e.g. "PMU tdie1"), not SMC keys.
final class HIDTemps {
    // Only touched on the engine queue.
    private typealias CreateFn = @convention(c) (CFAllocator?) -> UnsafeMutableRawPointer?
    private typealias SetMatchingFn = @convention(c) (UnsafeMutableRawPointer, CFDictionary) -> Void
    private typealias CopyServicesFn = @convention(c) (UnsafeMutableRawPointer) -> Unmanaged<CFArray>?
    private typealias CopyPropertyFn = @convention(c) (UnsafeRawPointer, CFString) -> Unmanaged<CFTypeRef>?
    private typealias CopyEventFn = @convention(c) (UnsafeRawPointer, Int64, Int32, Int64) -> UnsafeMutableRawPointer?
    private typealias GetFloatFn = @convention(c) (UnsafeMutableRawPointer, Int32) -> Double

    private static let eventTypeTemperature: Int64 = 15
    private static let fieldTemperature: Int32 = 15 << 16

    private let copyEvent: CopyEventFn
    private let getFloat: GetFloatFn
    private let client: UnsafeMutableRawPointer
    private let services: CFArray
    private let names: [String]

    init() throws {
        guard let lib = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW),
              let create = dlsym(lib, "IOHIDEventSystemClientCreate"),
              let setMatching = dlsym(lib, "IOHIDEventSystemClientSetMatching"),
              let copyServices = dlsym(lib, "IOHIDEventSystemClientCopyServices"),
              let copyProperty = dlsym(lib, "IOHIDServiceClientCopyProperty"),
              let copyEvent = dlsym(lib, "IOHIDServiceClientCopyEvent"),
              let getFloat = dlsym(lib, "IOHIDEventGetFloatValue")
        else { throw SamplerError.unsupported }

        self.copyEvent = unsafeBitCast(copyEvent, to: CopyEventFn.self)
        self.getFloat = unsafeBitCast(getFloat, to: GetFloatFn.self)
        guard let client = unsafeBitCast(create, to: CreateFn.self)(kCFAllocatorDefault) else {
            throw SamplerError.unsupported
        }
        self.client = client
        let matching = ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary
        unsafeBitCast(setMatching, to: SetMatchingFn.self)(client, matching)
        guard let services = unsafeBitCast(copyServices, to: CopyServicesFn.self)(client)?
            .takeRetainedValue(), CFArrayGetCount(services) > 0 else {
            Unmanaged<AnyObject>.fromOpaque(client).release()
            throw SamplerError.unsupported
        }
        self.services = services
        let property = unsafeBitCast(copyProperty, to: CopyPropertyFn.self)
        names = Self.uniqueNames((0..<CFArrayGetCount(services)).map { i in
            guard let service = CFArrayGetValueAtIndex(services, i),
                  let name = property(service, "Product" as CFString)?.takeRetainedValue() as? String
            else { return "HID \(i)" }
            return name
        })
    }

    /// Several services share a product name; later ones get "#2", "#3", ... so keys are unique.
    static func uniqueNames(_ names: [String]) -> [String] {
        var seen: [String: Int] = [:]
        return names.map { name in
            let n = (seen[name] ?? 0) + 1
            seen[name] = n
            return n == 1 ? name : "\(name)#\(n)"
        }
    }

    deinit {
        Unmanaged<AnyObject>.fromOpaque(client).release()
    }

    func read() -> [(key: String, celsius: Double)] {
        var out: [(key: String, celsius: Double)] = []
        for (i, name) in names.enumerated() {
            guard let service = CFArrayGetValueAtIndex(services, i),
                  let event = copyEvent(service, Self.eventTypeTemperature, 0, 0) else { continue }
            out.append((name, getFloat(event, Self.fieldTemperature)))
            Unmanaged<AnyObject>.fromOpaque(event).release()
        }
        return out
    }
}

#endif // !APPSTORE
