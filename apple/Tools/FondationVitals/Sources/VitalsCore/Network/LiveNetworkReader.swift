import CoreWLAN
import Darwin
import Foundation
import SystemConfiguration

public struct LiveNetworkReader: NetworkReader {
    public init() {}

    public func counters() throws -> [InterfaceCounters] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var len = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &len, nil, 0) == 0 else {
            throw SamplerError.readFailed("sysctl NET_RT_IFLIST2 size")
        }
        var buf = [UInt8](repeating: 0, count: len)
        guard sysctl(&mib, UInt32(mib.count), &buf, &len, nil, 0) == 0 else {
            throw SamplerError.readFailed("sysctl NET_RT_IFLIST2")
        }

        // One name table per sample: if_indextoname walks getifaddrs (a sysctl) on every call.
        var names: [UInt16: String] = [:]
        if let table = if_nameindex() {
            var p = table
            while p.pointee.if_index != 0, let name = p.pointee.if_name {
                names[UInt16(truncatingIfNeeded: p.pointee.if_index)] = String(cString: name)
                p += 1
            }
            if_freenameindex(table)
        }

        var result: [InterfaceCounters] = []
        buf.withUnsafeBytes { raw in
            var offset = 0
            while offset + MemoryLayout<if_msghdr>.size <= len {
                let hdr = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr.self)
                let size = Int(hdr.ifm_msglen)
                if size <= 0 || offset + size > len { break }
                if Int32(hdr.ifm_type) == RTM_IFINFO2, size >= MemoryLayout<if_msghdr2>.size {
                    let m = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                    if let name = names[m.ifm_index] {
                        result.append(InterfaceCounters(
                            name: name,
                            inBytes: m.ifm_data.ifi_ibytes, outBytes: m.ifm_data.ifi_obytes,
                            width: 64, isUp: (Int32(m.ifm_flags) & IFF_UP) != 0))
                    }
                }
                offset += size
            }
        }
        return result
    }

    public func primaryInterface() -> String? {
        guard let store = SCDynamicStoreCreate(nil, "me.somalabs.vitals" as CFString, nil, nil),
              let dict = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
        else { return nil }
        return dict["PrimaryInterface"] as? String
    }

    public func localIP(for name: String) -> String? {
        address(for: name, family: AF_INET)
    }

    public func localIPv6(for name: String) -> String? {
        address(for: name, family: AF_INET6)
    }

    /// First numeric address of `family` on interface `name`; IPv6 skips link-local fe80::/10.
    private func address(for name: String, family: Int32) -> String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let p = cursor {
            defer { cursor = p.pointee.ifa_next }
            guard let addr = p.pointee.ifa_addr, addr.pointee.sa_family == UInt8(family),
                  String(cString: p.pointee.ifa_name) == name else { continue }
            if family == AF_INET6 {
                let linkLocal = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { a6 in
                    let b = a6.pointee.sin6_addr.__u6_addr.__u6_addr8
                    return b.0 == 0xfe && (b.1 & 0xc0) == 0x80
                }
                if linkLocal { continue }
            }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                return String(cString: host)
            }
        }
        return nil
    }

    public func wifi() -> WiFiInfo? {
        guard let iface = CWWiFiClient.shared().interface() else { return nil }
        // ssid() is nil without Location permission; a zero rssi means not associated.
        let rssi = iface.rssiValue()
        guard rssi != 0 else { return nil }
        // Every detail is optional: CoreWLAN reports 0 (or nil) for what it does not know.
        let channel = iface.wlanChannel()
        let rate = iface.transmitRate()
        let noise = iface.noiseMeasurement()
        return WiFiInfo(ssid: iface.ssid(), rssi: rssi,
                        channel: channel.map(\.channelNumber).flatMap { $0 > 0 ? $0 : nil },
                        band: channel.flatMap { WiFiBand(channelBand: $0.channelBand.rawValue) },
                        channelWidthMHz: channel.flatMap { WiFiInfo.widthMHz(channelWidth: $0.channelWidth.rawValue) },
                        txRateMbps: rate > 0 ? rate : nil, noise: noise != 0 ? noise : nil,
                        phyMode: WiFiInfo.phyName(iface.activePHYMode().rawValue))
    }
}
