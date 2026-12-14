import Darwin
import Foundation
import Security

struct FieldError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct RouteReadbackError: LocalizedError {
    let errorDescription: String?
    init(_ reason: String) { errorDescription = reason + "。请重新核对受管路由记录。" }
}

struct Prefix: Codable, Equatable {
    let network: UInt32
    let bits: Int
    var mask: UInt32 { bits == 0 ? 0 : UInt32.max << (32 - bits) }
    var text: String { "\(Self.address(network))/\(bits)" }
    func contains(_ value: UInt32) -> Bool { value & mask == network }
    func overlaps(_ other: Self) -> Bool { contains(other.network) || other.contains(network) }

    static func number(_ text: String) -> UInt32? {
        var address = in_addr()
        guard validIP(text), inet_pton(AF_INET, text, &address) == 1 else { return nil }
        return UInt32(bigEndian: address.s_addr)
    }
    static func address(_ value: UInt32) -> String {
        [24, 16, 8, 0].map { String((value >> $0) & 255) }.joined(separator: ".")
    }
    init(_ text: String) throws {
        let p = text.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...2).contains(p.count), let ip = Self.number(String(p[0])),
              let n = Int(p.count == 1 ? "32" : String(p[1])), (1...32).contains(n)
        else { throw FieldError("请输入 IPv4 主机或 /1 至 /32 前缀；默认路由 /0 禁止操作。") }
        bits = n
        network = ip
        guard contains(ip) else { throw FieldError("目的包含主机位，请填写网络地址或使用 /32。") }
    }
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        network = try fields.decode(UInt32.self, forKey: .network)
        bits = try fields.decode(Int.self, forKey: .bits)
        guard (0...32).contains(bits), contains(network) else { throw FieldError("路由记录中的前缀无效。") }
    }
    init(network: UInt32, bits: Int) { self.network = network; self.bits = bits }
}

struct RouteIntent: Codable, Equatable {
    let prefix: Prefix
    let gateway: String
    let device: String
    init(_ destination: String, _ gateway: String, _ service: Service) throws {
        let prefix = try Prefix(destination)
        guard service.wired, let hop = Prefix.number(gateway), hop != 0, hop < 0xe0000000,
              hop >> 24 != 127, !prefix.contains(hop) else {
            throw FieldError("下一跳须是所选有线网卡的直连 IPv4 单播地址，并位于目的前缀之外。")
        }
        for reserved in ["0.0.0.0/8", "127.0.0.0/8", "169.254.0.0/16", "224.0.0.0/4", "240.0.0.0/4"] {
            if prefix.overlaps(try Prefix(reserved)) { throw FieldError("目的与保留网段重叠。") }
        }
        self.prefix = prefix; self.gateway = gateway; self.device = service.device
    }
    var summary: String { "\(prefix.text) → \(gateway) · \(device)" }
}

struct KernelEntry: Codable, Equatable {
    let prefix: Prefix
    let gateway: String?
    let device: String
    let index: UInt16
    let flags: Int32
    let marker: UInt32
    // Include mutable routing metrics in the ownership fingerprint. Traffic counters
    // change with ordinary use and do not identify a different route.
    var metrics: [UInt32] = []
    var isTunnel: Bool { ["utun", "tun", "tap", "ppp", "ipsec", "gif", "stf"].contains { device.hasPrefix($0) } }
}

enum KernelRoutes {
    static func snapshot() throws -> [KernelEntry] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_DUMP, 0]
        for _ in 0..<2 {
            var size = 0
            guard sysctl(&mib, 6, nil, &size, nil, 0) == 0 else { break }
            if size == 0 { return [] }
            var bytes = Data(count: size)
            let rc = bytes.withUnsafeMutableBytes { sysctl(&mib, 6, $0.baseAddress, &size, nil, 0) }
            if rc != 0 && errno == ENOMEM { continue }
            guard rc == 0, size <= bytes.count else { break }
            bytes.count = size
            return try parse(bytes)
        }
        throw FieldError("无法读取完整的内核 IPv4 路由表。")
    }

    static func parse(_ data: Data) throws -> [KernelEntry] {
        let bad = FieldError("路由表格式未知，已停止路由操作。")
        let length = MemoryLayout<rt_msghdr>.size
        var entries: [KernelEntry] = []
        var offset = 0
        while offset < data.count {
            guard data.count - offset >= length else { throw bad }
            let h = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: rt_msghdr.self) }
            let end = offset + Int(h.rtm_msglen)
            var cursor = offset + length
            guard h.rtm_version == RTM_VERSION, end >= cursor, end <= data.count else { throw bad }
            offset = end
            var destination: UInt32?, gateway: UInt32?, mask: UInt32?
            for slot in 0..<Int(RTAX_MAX) where h.rtm_addrs & (1 << slot) != 0 {
                guard cursor + 2 <= end else { throw bad }
                let n = Int(data[cursor]), family = data[cursor + 1]
                let next = cursor + max(4, (n + 3) & ~3)
                guard next <= end else { throw bad }
                if slot == RTAX_NETMASK || ((slot == RTAX_DST || slot == RTAX_GATEWAY) && family == AF_INET) {
                    if slot != RTAX_NETMASK && n < 8 { throw bad }
                    var ip: UInt32 = 0
                    for i in 0..<4 where i + 4 < n { ip |= UInt32(data[cursor + i + 4]) << (24 - i * 8) }
                    if slot == RTAX_NETMASK { mask = ip }
                    else if slot == RTAX_DST { destination = ip }
                    else { gateway = ip }
                }
                cursor = next
            }
            guard let ip = destination else { throw bad }
            let m = h.rtm_flags & RTF_HOST != 0 ? UInt32.max : mask
            guard let m, ((~m &+ 1) & ~m) == 0 else { throw bad }
            var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
            guard if_indextoname(UInt32(h.rtm_index), &name) != nil else { throw bad }
            let metrics = h.rtm_rmx
            entries.append(KernelEntry(prefix: Prefix(network: ip & m, bits: m.nonzeroBitCount),
                                       gateway: gateway.map(Prefix.address), device: String(cString: name),
                                       index: h.rtm_index, flags: h.rtm_flags, marker: metrics.rmx_hopcount,
                                       metrics: [metrics.rmx_locks, metrics.rmx_mtu, UInt32(truncatingIfNeeded: metrics.rmx_expire), metrics.rmx_recvpipe,
                                                 metrics.rmx_sendpipe, metrics.rmx_ssthresh, metrics.rmx_rtt, metrics.rmx_rttvar]))
        }
        return entries
    }
}

struct OwnedRoute: Codable, Equatable {
    let operation: UUID
    let serviceKey: String
    let mac: String
    let intent: RouteIntent
    let marker: UInt32
    var confirmed: KernelEntry?

    func matches(_ entry: KernelEntry) -> Bool {
        let mandatory = RTF_UP | RTF_STATIC | RTF_GATEWAY | RTF_PROTO2
        guard entry.prefix == intent.prefix, entry.gateway == intent.gateway, entry.device == intent.device,
              entry.marker == marker, entry.flags & mandatory == mandatory,
              entry.flags & (RTF_IFSCOPE | RTF_REJECT | RTF_BLACKHOLE) == 0 else { return false }
        return confirmed == nil || confirmed == entry
    }
}

enum RoutePolicy {
    static func validate(_ intent: RouteIntent, service: Service, target: IPv4Configuration,
                         entries: [KernelEntry], live: Bool) throws {
        // Re-parse persisted data as well as editor input before any privileged call.
        guard (1...32).contains(intent.prefix.bits),
              try RouteIntent(intent.prefix.text, intent.gateway, service) == intent,
              service.devicePresent, service.canConfigure, service.hardwareAddress != nil else {
            throw FieldError("无法核对有线设备身份。")
        }
        let local = target.isManual ? target : service.current
        guard let ip = Prefix.number(local.address), validMask(local.mask), let mask = Prefix.number(local.mask),
              let hop = Prefix.number(intent.gateway), ip != hop, ip & mask == hop & mask,
              mask >= 0xfffffffe || (hop & ~mask != 0 && hop & ~mask != ~mask),
              !intent.prefix.contains(ip) else { throw FieldError("下一跳不在所选网卡的直连子网，或使用了本机、网络或广播地址。") }
        for row in entries where row.prefix.overlaps(intent.prefix) {
            if row.isTunnel { throw FieldError("目的命中 VPN 路由 \(row.prefix.text)（\(row.device)）。") }
            if row.prefix == intent.prefix { throw FieldError("系统已有同前缀路由，已阻止覆盖。") }
            if row.prefix.bits > 0 && row.flags & RTF_IFSCOPE == 0 {
                throw FieldError("目的与现有路由 \(row.prefix.text)（\(row.device)）重叠。")
            }
        }
        // A future connected subnet cannot supersede a competing host or VPN route safely.
        if entries.contains(where: { $0.prefix.contains(hop) && $0.device != service.device &&
                $0.flags & RTF_UP != 0 && ($0.isTunnel || ($0.prefix.bits > 0 && $0.flags & RTF_IFSCOPE == 0)) }) {
            throw FieldError("下一跳已有其他接口或 VPN 路由，请改选直连下一跳。")
        }
        if live || !target.isManual || target == service.config {
            let candidates = entries.filter { $0.prefix.contains(hop) && $0.flags & RTF_IFSCOPE == 0 && $0.flags & RTF_UP != 0 }
            let longest = candidates.map(\.prefix.bits).max()
            let best = candidates.filter { $0.prefix.bits == longest }
            guard !best.isEmpty, best.allSatisfy({ $0.device == service.device && $0.flags & (RTF_GATEWAY | RTF_REJECT | RTF_BLACKHOLE) == 0 }) else {
                throw FieldError("运行路由未证明下一跳可从 \(service.device) 直接到达。请核对链路与地址。")
            }
        }
    }
}

// One outstanding managed route. The intent is durable before the kernel call;
// a crash between add and readback leaves enough information to reconcile it.
final class RouteLedger {
    let file: URL
    var read: () throws -> [KernelEntry] = KernelRoutes.snapshot
    init(file: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("\(RunningBuild.storageDirectory)/route-v1.json")) { self.file = file }

    func record() throws -> OwnedRoute? {
        do { return try JSONDecoder().decode(OwnedRoute.self, from: Data(contentsOf: file)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }
    private func save(_ record: OwnedRoute) throws {
        try JSONEncoder().encode(record).write(to: file, options: .atomic)
    }
    private func locked<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(file.path + ".lock", O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw FieldError("无法打开路由记录锁。") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw FieldError("另一操作正在核对路由。") }
        return try body()
    }
    func state(_ owned: OwnedRoute) throws -> String {
        let rows = try read().filter { $0.prefix == owned.intent.prefix }
        if rows.isEmpty { return "内核中已不存在" }
        guard owned.confirmed != nil else { return "新增后缺少完整回读，请人工核对；已阻止自动撤销" }
        return rows.count == 1 && owned.matches(rows[0]) ? "内核回读一致，可撤销" : "身份已变化，已阻止撤销"
    }
    typealias Mutation = (Bool, OwnedRoute) throws -> Void
    func add(_ intent: RouteIntent, operation: UUID, service: Service, target: IPv4Configuration, mutate: Mutation) throws {
        try locked {
            guard try record() == nil else { throw FieldError("已有受管路由记录，请先核对并撤销。") }
            try RoutePolicy.validate(intent, service: service, target: target, entries: read(), live: true)
            guard let mac = service.hardwareAddress else { throw FieldError("缺少设备身份。") }
            var owned = OwnedRoute(operation: operation, serviceKey: service.recoveryKey, mac: mac, intent: intent,
                                   marker: UInt32.random(in: 1...0x3fffffff))
            try save(owned)
            try mutate(true, owned)
            do {
                let rows = try read().filter { $0.prefix == intent.prefix }
                guard rows.count == 1, owned.matches(rows[0]) else { throw FieldError("新增路由回读未吻合") }
                owned.confirmed = rows[0]
                try save(owned)
            } catch { throw RouteReadbackError(error.localizedDescription) }
        }
    }
    func undo(_ owned: OwnedRoute, service: Service, mutate: Mutation) throws {
        try locked {
            guard try record() == owned, service.wired, owned.serviceKey == service.recoveryKey,
                  owned.mac == service.hardwareAddress, service.device == owned.intent.device,
                  (1...32).contains(owned.intent.prefix.bits),
                  try RouteIntent(owned.intent.prefix.text, owned.intent.gateway, service) == owned.intent else {
                throw FieldError("记录或设备身份已变化，已停止撤销。")
            }
            let rows = try read().filter { $0.prefix == owned.intent.prefix }
            if !rows.isEmpty {
                guard owned.confirmed != nil, rows.count == 1, owned.matches(rows[0]) else {
                    throw FieldError("缺少初次完整回读，或其他程序已改变路由，已停止撤销。")
                }
                try mutate(false, owned)
                do {
                    guard try !read().contains(where: { $0.prefix == owned.intent.prefix }) else { throw FieldError("撤销回读未吻合") }
                } catch { throw RouteReadbackError(error.localizedDescription) }
            }
            do { try FileManager.default.removeItem(at: file) }
            catch { throw RouteReadbackError("内核中已不存在，清理本机记录失败") }
        }
    }
}
