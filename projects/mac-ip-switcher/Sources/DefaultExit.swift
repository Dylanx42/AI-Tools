import Darwin
import Foundation
import SystemConfiguration

enum DefaultExit: Equatable {
    case interface(String, wifi: Bool), absent, unknown

    var label: String {
        switch self {
        case let .interface(device, wifi): return wifi ? "Wi-Fi（\(device)）" : "接口 \(device)"
        case .absent: return "无默认路由"
        case .unknown: return "未知"
        }
    }

    func comparison(to after: Self) -> String {
        if self == .unknown || after == .unknown {
            return "\(label) → \(after.label)（无法判断是否变化）"
        }
        if case let .interface(a, _) = self, case let .interface(b, _) = after, a == b {
            return "\(after.label)（未变化）"
        }
        return self == after ? "\(label)（未变化）" : "\(label) → \(after.label)（已变化）"
    }

    static func read() -> Self {
        // Query the kernel's actual IPv4 table. The global preferences' primary
        // service may differ, particularly for VPNs or scoped default routes.
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_DUMP, 0]
        for _ in 0..<2 {
            var size = 0
            guard sysctl(&mib, 6, nil, &size, nil, 0) == 0 else { return .unknown }
            if size == 0 { return .absent }
            var data = Data(count: size)
            let result = data.withUnsafeMutableBytes { sysctl(&mib, 6, $0.baseAddress, &size, nil, 0) }
            if result != 0 && errno == ENOMEM { continue }
            guard result == 0, size <= data.count else { return .unknown }
            data.count = size
            return parse(data) { index in
                var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
                guard if_indextoname(UInt32(index), &name) != nil else { return .unknown }
                let device = String(cString: name)
                let interfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []
                let wifi = interfaces.contains {
                    SCNetworkInterfaceGetBSDName($0) as String? == device &&
                    SCNetworkInterfaceGetInterfaceType($0) == kSCNetworkInterfaceTypeIEEE80211
                }
                return .interface(device, wifi: wifi)
            }
        }
        return .unknown
    }

    static func parse(_ data: Data, resolve: (UInt16) -> Self) -> Self {
        let headerSize = MemoryLayout<rt_msghdr>.size
        var candidate: UInt16?
        var offset = 0
        while offset < data.count {
            guard data.count - offset >= headerSize else { return .unknown }
            let header = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: rt_msghdr.self) }
            let end = offset + Int(header.rtm_msglen)
            guard header.rtm_version == RTM_VERSION, end >= offset + headerSize, end <= data.count else { return .unknown }
            var cursor = offset + headerSize
            offset = end
            let flags = header.rtm_flags
            guard flags & RTF_UP != 0, flags & (RTF_IFSCOPE | RTF_HOST) == 0 else { continue }

            guard header.rtm_addrs & (1 << RTAX_DST) != 0 else { return .unknown }
            var zeroDestination = false
            var zeroMask = false
            for slot in 0..<Int(RTAX_MAX) where header.rtm_addrs & (1 << slot) != 0 {
                guard cursor + 2 <= end else { return .unknown }
                let length = Int(data[cursor])
                // Darwin's routing socket ABI aligns sockaddrs to 32 bits.
                let next = cursor + max(4, (length + 3) & ~3)
                guard next <= end else { return .unknown }
                if slot == RTAX_DST {
                    guard length >= 8, data[cursor + 1] == AF_INET else { return .unknown }
                    zeroDestination = data[cursor + 4..<cursor + 8].allSatisfy { $0 == 0 }
                } else if slot == RTAX_NETMASK {
                    // Compact masks omit trailing zero octets, including all of /0.
                    zeroMask = length <= 4 || data[cursor + 4..<cursor + min(length, 8)].allSatisfy { $0 == 0 }
                }
                cursor = next
            }
            guard zeroDestination else { continue }
            guard header.rtm_addrs & (1 << RTAX_NETMASK) != 0 else { return .unknown }
            guard zeroMask else { continue }
            guard flags & (RTF_REJECT | RTF_BLACKHOLE) == 0, header.rtm_index != 0,
                  candidate == nil || candidate == header.rtm_index else { return .unknown }
            candidate = header.rtm_index
        }
        return candidate.map(resolve) ?? .absent
    }
}
