import Darwin
import Foundation
import SystemConfiguration

enum NetValidationError: LocalizedError, Equatable {
    case emptyTarget
    case leadingDashNotAllowed(String)
    case invalidCharacters(String)
    case invalidHostOrIP(String)
    case disallowedAddress(String)
    case invalidInterface(String)
    case missingInterface(String)
    case invalidPortSpec(String)
    case tooManyPorts(count: Int, max: Int)
    case invalidCIDR(String)
    case cidrTooLarge(bits: Int)
    case tooManyTargets(count: Int, max: Int)

    var errorDescription: String? {
        switch self {
        case .emptyTarget:
            return "目标主机或 IP 不能为空。"
        case .leadingDashNotAllowed(let field):
            return "\(field)不能以 '-' 开头。"
        case .invalidCharacters(let field):
            return "\(field)包含非法或危险字符（空白、控制字符或特殊符号）。"
        case .invalidHostOrIP(let value):
            return "无效的 IPv4 地址或 RFC 1123 主机名：\(value)。"
        case .disallowedAddress(let value):
            return "不允许将 \(value) 作为探测目标。"
        case .invalidInterface(let reason):
            return reason
        case .missingInterface(let name):
            return "系统中不存在网络接口「\(name)」，请核对接口名（如 en0、en8）。"
        case .invalidPortSpec(let reason):
            return reason
        case .tooManyPorts(let count, let max):
            return "展开端口总数为 \(count)，超出安全上限（最多 \(max) 个端口）。"
        case .invalidCIDR(let reason):
            return reason
        case .cidrTooLarge:
            return "网段规模超出安全上限，最多支持 /22（1024 个地址）。"
        case .tooManyTargets(let count, let max):
            return "目标总数（\(count)）超出安全上限（最多 \(max) 个）。"
        }
    }
}

enum ToolLocator {
    static let whitelistDirectories = [
        "/opt/homebrew/bin",
        "/opt/homebrew/sbin",
        "/usr/local/bin",
        "/usr/local/sbin",
        "/usr/bin",
        "/usr/sbin",
        "/sbin"
    ]

    static func find(_ name: String) -> URL? {
        guard isSafeToolName(name) else { return nil }
        let fm = FileManager.default
        for directory in whitelistDirectories {
            let candidate = URL(fileURLWithPath: directory, isDirectory: true)
                .appendingPathComponent(name, isDirectory: false)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: candidate.path, isDirectory: &isDir),
                  !isDir.boolValue,
                  fm.isExecutableFile(atPath: candidate.path) else {
                continue
            }
            let resolved = candidate.resolvingSymlinksInPath()
            var resolvedIsDir: ObjCBool = false
            guard fm.fileExists(atPath: resolved.path, isDirectory: &resolvedIsDir),
                  !resolvedIsDir.boolValue else {
                continue
            }
            return candidate
        }
        return nil
    }

    private static func isSafeToolName(_ name: String) -> Bool {
        guard !name.isEmpty,
              name.count <= 64,
              !name.hasPrefix("-"),
              !name.hasPrefix(".") else { return false }
        return name.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || // 0-9
            (byte >= 0x41 && byte <= 0x5A) || // A-Z
            (byte >= 0x61 && byte <= 0x7A) || // a-z
            byte == 0x2E || byte == 0x5F || byte == 0x2D // . _ -
        }
    }
}

struct ToolInventory: Equatable, Sendable {
    let fping: URL?
    let mtr: URL?
    let nmap: URL?
    let gping: URL?
    let traceroute: URL?

    static func scan() -> ToolInventory {
        ToolInventory(
            fping: ToolLocator.find("fping"),
            mtr: ToolLocator.find("mtr"),
            nmap: ToolLocator.find("nmap"),
            gping: ToolLocator.find("gping"),
            traceroute: ToolLocator.find("traceroute")
        )
    }

    static var current: ToolInventory { scan() }

    var summaryLines: [String] {
        [
            ("fping", fping),
            ("mtr", mtr),
            ("nmap", nmap),
            ("gping", gping),
            ("traceroute", traceroute)
        ].map { name, url in
            if let url { return "\(name)：\(url.path)" }
            return "\(name)：未安装"
        }
    }
}

enum TargetValidator {
    static func validateHostOrIP(_ raw: String) throws -> String {
        guard !raw.utf8.contains(0) else {
            throw NetValidationError.invalidCharacters("目标")
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw NetValidationError.emptyTarget
        }
        guard !trimmed.hasPrefix("-") else {
            throw NetValidationError.leadingDashNotAllowed("目标主机或 IP")
        }
        let allowed = trimmed.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || // 0-9
            (byte >= 0x41 && byte <= 0x5A) || // A-Z
            (byte >= 0x61 && byte <= 0x7A) || // a-z
            byte == 0x2E || byte == 0x2D // . -
        }
        guard allowed else {
            throw NetValidationError.invalidCharacters("目标主机或 IP")
        }

        if validIP(trimmed) {
            guard trimmed != "0.0.0.0" else {
                throw NetValidationError.disallowedAddress("0.0.0.0")
            }
            return trimmed
        }

        guard trimmed.count <= 253 else {
            throw NetValidationError.invalidHostOrIP(trimmed)
        }
        let labels = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.isEmpty, labels.allSatisfy(isValidHostnameLabel) else {
            throw NetValidationError.invalidHostOrIP(trimmed)
        }
        // Reject numeric-only rightmost labels (e.g. 999.1.2.3 or 192.168.1).
        let lastHasLetter = labels.last!.utf8.contains { byte in
            (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
        }
        guard lastHasLetter else {
            throw NetValidationError.invalidHostOrIP(trimmed)
        }
        return trimmed
    }

    private static func isValidHostnameLabel(_ label: Substring) -> Bool {
        guard (1...63).contains(label.count),
              let first = label.utf8.first,
              let last = label.utf8.last,
              first != 0x2D, last != 0x2D else {
            return false
        }
        return label.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) ||
            (byte >= 0x41 && byte <= 0x5A) ||
            (byte >= 0x61 && byte <= 0x7A) ||
            byte == 0x2D
        }
    }

    static func validateInterface(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        guard !raw.utf8.contains(0) else {
            throw NetValidationError.invalidCharacters("网络接口名称")
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard !trimmed.hasPrefix("-") else {
            throw NetValidationError.leadingDashNotAllowed("网络接口名称")
        }
        guard (1...16).contains(trimmed.count),
              trimmed.utf8.allSatisfy({ byte in
                  (byte >= 0x30 && byte <= 0x39) ||
                  (byte >= 0x41 && byte <= 0x5A) ||
                  (byte >= 0x61 && byte <= 0x7A) ||
                  byte == 0x2E || byte == 0x5F || byte == 0x2D // . _ -
              }) else {
            throw NetValidationError.invalidInterface("网络接口名称格式无效（仅允许 1~16 位字母、数字、点、下划线或连字符）。")
        }
        return trimmed
    }

    @discardableResult
    static func verifyLiveInterface(_ name: String) throws -> UInt32 {
        guard let validated = try validateInterface(name) else {
            throw NetValidationError.invalidInterface("网络接口名称不能为空。")
        }
        let index = validated.withCString { if_nametoindex($0) }
        guard index != 0 else {
            throw NetValidationError.missingInterface(validated)
        }
        return index
    }

    static func validatePortSpec(_ raw: String, maxPorts: Int = 1024) throws -> String {
        try parsePorts(raw, maxPorts: maxPorts).normalized
    }

    static func expandPorts(_ raw: String, maxPorts: Int = 1024) throws -> [UInt16] {
        try parsePorts(raw, maxPorts: maxPorts).ports
    }

    private static func parsePorts(_ raw: String, maxPorts: Int) throws -> (normalized: String, ports: [UInt16]) {
        guard maxPorts >= 1 else {
            throw NetValidationError.invalidPortSpec("端口数量上限必须大于 0。")
        }
        guard !raw.utf8.contains(0) else {
            throw NetValidationError.invalidCharacters("端口规则")
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw NetValidationError.invalidPortSpec("端口列表不能为空。")
        }
        guard !trimmed.hasPrefix("-") else {
            throw NetValidationError.leadingDashNotAllowed("端口规则")
        }
        let validBytes = trimmed.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) ||
            byte == 0x2C || byte == 0x2D || // , -
            byte == 0x20 || byte == 0x09    // space tab
        }
        guard validBytes else {
            throw NetValidationError.invalidPortSpec("端口规则仅允许数字、逗号（,）、连字符（-）和分隔空白。")
        }

        let items = trimmed.split(separator: ",", omittingEmptySubsequences: false)
        var canonicalTokens: [String] = []
        var expanded: [UInt16] = []
        var seen = Set<UInt16>()
        var expandedTotal = 0

        for item in items {
            let token = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else {
                throw NetValidationError.invalidPortSpec("端口列表格式无效，存在空项。")
            }
            guard !token.hasPrefix("-"), !token.hasSuffix("-") else {
                throw NetValidationError.invalidPortSpec("端口项格式无效：\(token)。")
            }
            let bounds = token.split(separator: "-", omittingEmptySubsequences: false)
            switch bounds.count {
            case 1:
                let port = try parseSinglePort(String(bounds[0]))
                expandedTotal += 1
                guard expandedTotal <= maxPorts else {
                    throw NetValidationError.tooManyPorts(count: expandedTotal, max: maxPorts)
                }
                canonicalTokens.append(String(port))
                if seen.insert(port).inserted {
                    expanded.append(port)
                }
            case 2:
                let startText = bounds[0].trimmingCharacters(in: .whitespacesAndNewlines)
                let endText = bounds[1].trimmingCharacters(in: .whitespacesAndNewlines)
                let start = try parseSinglePort(startText)
                let end = try parseSinglePort(endText)
                guard start <= end else {
                    throw NetValidationError.invalidPortSpec("端口范围起始值大于结束值：\(start)-\(end)。")
                }
                let span = Int(end) - Int(start) + 1
                expandedTotal += span
                guard expandedTotal <= maxPorts else {
                    throw NetValidationError.tooManyPorts(count: expandedTotal, max: maxPorts)
                }
                canonicalTokens.append(start == end ? "\(start)" : "\(start)-\(end)")
                for p in start...end {
                    if seen.insert(p).inserted {
                        expanded.append(p)
                    }
                }
            default:
                throw NetValidationError.invalidPortSpec("端口范围格式无效：\(token)。")
            }
        }
        return (canonicalTokens.joined(separator: ","), expanded)
    }

    private static func parseSinglePort(_ text: String) throws -> UInt16 {
        guard !text.isEmpty, text.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
              let value = Int(text), (1...65535).contains(value) else {
            throw NetValidationError.invalidPortSpec("无效端口号「\(text)」，有效范围 1~65535。")
        }
        return UInt16(value)
    }

    static func resolveIPv4(_ hostOrIP: String) throws -> String {
        let validated = try validateHostOrIP(hostOrIP)
        if validIP(validated) { return validated }

        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        var result: UnsafeMutablePointer<addrinfo>?
        let status = validated.withCString { getaddrinfo($0, nil, &hints, &result) }
        guard status == 0, let head = result else {
            let detail = status != 0 ? String(cString: gai_strerror(status)) : "无 IPv4 记录"
            throw NetValidationError.invalidHostOrIP("\(validated)（DNS 解析失败：\(detail)）")
        }
        defer { freeaddrinfo(head) }

        var cursor: UnsafeMutablePointer<addrinfo>? = head
        while let current = cursor {
            if current.pointee.ai_family == AF_INET,
               let addrPtr = current.pointee.ai_addr {
                let sin = addrPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                var addrCopy = sin.sin_addr
                var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &addrCopy, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil {
                    let ip = String(cString: buffer)
                    if ip != "0.0.0.0" { return ip }
                }
            }
            cursor = current.pointee.ai_next
        }
        throw NetValidationError.invalidHostOrIP("\(validated)（未解析到有效 IPv4 地址）")
    }
}

enum CIDRExpander {
    static let maxExpandedTargets = 16384

    static func parseCIDR(_ raw: String) throws -> (prefix: Prefix, addresses: [String]) {
        guard !raw.utf8.contains(0) else {
            throw NetValidationError.invalidCharacters("CIDR 网段")
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw NetValidationError.invalidCIDR("CIDR 网段不能为空。")
        }
        guard !trimmed.hasPrefix("-") else {
            throw NetValidationError.leadingDashNotAllowed("CIDR 网段")
        }
        guard trimmed.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2E || $0 == 0x2F }) else {
            throw NetValidationError.invalidCIDR("CIDR 格式无效：\(trimmed)。")
        }

        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else {
            throw NetValidationError.invalidCIDR("请输入形如 a.b.c.d/bits 的 CIDR 网段：\(trimmed)。")
        }
        let ipStr = String(parts[0])
        let bitsStr = String(parts[1])
        guard !bitsStr.isEmpty, bitsStr.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
              let bits = Int(bitsStr), (0...32).contains(bits) else {
            throw NetValidationError.invalidCIDR("CIDR 前缀长度无效：\(trimmed)。")
        }
        guard bits >= 22 else {
            throw NetValidationError.cidrTooLarge(bits: bits)
        }
        guard validIP(ipStr), let ipNumber = Prefix.number(ipStr) else {
            throw NetValidationError.invalidCIDR("CIDR 中的 IPv4 地址无效：\(ipStr)。")
        }
        let mask = UInt32.max << (32 - bits)
        let network = ipNumber & mask
        guard network != 0 else {
            throw NetValidationError.disallowedAddress(trimmed)
        }

        let prefix = Prefix(network: network, bits: bits)
        let addresses: [String]
        switch bits {
        case 32:
            addresses = [Prefix.address(network)]
        case 31:
            addresses = [Prefix.address(network), Prefix.address(network &+ 1)]
        default:
            let total = 1 << (32 - bits)
            let firstHost = network &+ 1
            let lastHost = network &+ UInt32(total - 2)
            var result: [String] = []
            result.reserveCapacity(total - 2)
            for value in firstHost...lastHost {
                result.append(Prefix.address(value))
            }
            addresses = result
        }
        return (prefix, addresses)
    }

    static func parseTargetList(_ raw: String) throws -> (targets: [String], rejected: [(line: String, reason: String)]) {
        guard !raw.utf8.contains(0) else {
            throw NetValidationError.invalidCharacters("目标列表")
        }
        var targets: [String] = []
        var seen = Set<String>()
        var rejected: [(line: String, reason: String)] = []

        let lines = raw.components(separatedBy: CharacterSet.newlines)
        let separators = CharacterSet.whitespaces.union(CharacterSet(charactersIn: ",;"))

        for rawLine in lines {
            let trimmedLine = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedLine.isEmpty || trimmedLine.hasPrefix("#") {
                continue
            }
            let tokens = trimmedLine.components(separatedBy: separators).filter { !$0.isEmpty }
            for token in tokens {
                if token.contains("/") {
                    do {
                        let (_, addresses) = try parseCIDR(token)
                        for address in addresses {
                            if seen.insert(address).inserted {
                                guard targets.count < maxExpandedTargets else {
                                    throw NetValidationError.tooManyTargets(count: targets.count + 1, max: maxExpandedTargets)
                                }
                                targets.append(address)
                            }
                        }
                    } catch {
                        rejected.append((token, error.localizedDescription))
                    }
                } else {
                    do {
                        let valid = try TargetValidator.validateHostOrIP(token)
                        let dedupKey = valid.lowercased()
                        if seen.insert(dedupKey).inserted {
                            guard targets.count < maxExpandedTargets else {
                                throw NetValidationError.tooManyTargets(count: targets.count + 1, max: maxExpandedTargets)
                            }
                            targets.append(valid)
                        }
                    } catch {
                        rejected.append((token, error.localizedDescription))
                    }
                }
            }
        }
        return (targets, rejected)
    }
}

enum IPv4Scope {
    // Match the most specific exceptions first. A public address does not imply reachability.
    private static let ranges: [(Prefix, String)] = [
        ("10.0.0.0/8", "私网"), ("172.16.0.0/12", "私网"), ("192.168.0.0/16", "私网"),
        ("100.64.0.0/10", "共享地址"), ("169.254.0.0/16", "链路本地"), ("127.0.0.0/8", "环回"),
        ("198.18.0.0/15", "基准测试"), ("192.0.2.0/24", "文档示例"),
        ("198.51.100.0/24", "文档示例"), ("203.0.113.0/24", "文档示例"),
        ("192.0.0.9/32", "公网"), ("192.0.0.10/32", "公网"), ("192.0.0.0/24", "协议专用"),
        ("192.88.99.0/24", "特殊用途"), ("224.0.0.0/4", "组播"),
        ("255.255.255.255/32", "广播"), ("240.0.0.0/4", "保留"), ("0.0.0.0/8", "本网络")
    ].map { (try! Prefix($0.0), $0.1) }

    static func label(for ip: String) -> String {
        guard let number = Prefix.number(ip) else { return "未知" }
        return ranges.first { $0.0.contains(number) }?.1 ?? "公网"
    }
}

struct LocalInterfaceSnapshot: Codable, Equatable, Sendable {
    let serviceName: String
    let device: String
    let ipv4Address: String
    let subnetMask: String
    let router: String
    let isWiFi: Bool
    let isWired: Bool
    let linkActive: Bool?
}

struct LocalNetworkContext: Codable, Equatable, Sendable {
    let capturedAt: Date
    let defaultExitDescription: String
    let defaultExitDevice: String?
    let primaryIPv4: String?
    let interfaces: [LocalInterfaceSnapshot]

    // UDP connect selects a local source address without transmitting a datagram.
    func estimatedDevice(for target: String) -> String? {
        var remote = sockaddr_in()
        remote.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        remote.sin_family = sa_family_t(AF_INET)
        remote.sin_port = UInt16(33434).bigEndian
        guard inet_pton(AF_INET, target, &remote.sin_addr) == 1 else { return nil }
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        var local = sockaddr_in()
        let connected = withUnsafePointer(to: &remote) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, size) }
        }
        guard connected == 0 else { return nil }
        let status = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) }
        }
        guard status == 0 else { return nil }
        let address = Prefix.address(UInt32(bigEndian: local.sin_addr.s_addr))
        let candidates = interfaces.filter { $0.ipv4Address == address && $0.linkActive != false }
        return candidates.count == 1 ? candidates[0].device : nil
    }

    static func diagnosticInterfaces(_ list: [Service], defaultDevice: String?) -> [LocalInterfaceSnapshot] {
        let tunnels = liveIPv4Tunnels()
        var servicesByDevice: [String: Service] = [:]
        for service in list where service.devicePresent && service.enabled && service.ipv4Enabled {
            if isTunnelDevice(service.device) && tunnels[service.device] == nil { continue }
            if let previous = servicesByDevice[service.device] {
                let hasRuntimeAddress = validIP(service.current.address) && service.linkActive != false
                let previousHasRuntimeAddress = validIP(previous.current.address) && previous.linkActive != false
                guard hasRuntimeAddress && !previousHasRuntimeAddress else { continue }
            }
            servicesByDevice[service.device] = service
        }

        var snapshots = tunnels
        for (device, service) in servicesByDevice {
            let tunnel = tunnels[device]
            let config = service.current.address.isEmpty ? service.config : service.current
            snapshots[device] = LocalInterfaceSnapshot(
                serviceName: service.name, device: device,
                ipv4Address: tunnel?.ipv4Address ?? config.address, subnetMask: tunnel?.subnetMask ?? config.mask,
                router: tunnel?.router ?? config.router, isWiFi: service.isWiFi,
                isWired: service.wired, linkActive: tunnel?.linkActive ?? service.linkActive
            )
        }
        return snapshots.values.sorted { lhs, rhs in
            if lhs.device == defaultDevice, rhs.device != defaultDevice { return true }
            if rhs.device == defaultDevice, lhs.device != defaultDevice { return false }
            return lhs.device.localizedStandardCompare(rhs.device) == .orderedAscending
        }
    }

    private static func liveIPv4Tunnels() -> [String: LocalInterfaceSnapshot] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [:] }
        defer { freeifaddrs(first) }

        var tunnels: [String: LocalInterfaceSnapshot] = [:]
        var cursor = first
        while let entry = cursor?.pointee {
            cursor = entry.ifa_next
            guard let address = entry.ifa_addr, Int32(address.pointee.sa_family) == AF_INET,
                  entry.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            let device = String(cString: entry.ifa_name)
            guard tunnels[device] == nil,
                  isTunnelDevice(device) || entry.ifa_flags & UInt32(IFF_POINTOPOINT) != 0 else { continue }
            let ip = numericAddress(address)
            guard validIP(ip), ip != "0.0.0.0" else { continue }
            tunnels[device] = LocalInterfaceSnapshot(
                serviceName: "隧道", device: device, ipv4Address: ip, subnetMask: numericAddress(entry.ifa_netmask),
                router: "", isWiFi: false, isWired: false, linkActive: true
            )
        }
        return tunnels
    }

    static func isTunnelDevice(_ device: String) -> Bool {
        ["utun", "tun", "tap", "ppp", "ipsec", "gif", "stf"].contains { device.hasPrefix($0) }
    }

    private static func numericAddress(_ address: UnsafePointer<sockaddr>?) -> String {
        guard let address else { return "" }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                          nil, 0, NI_NUMERICHOST) == 0 else { return "" }
        return String(cString: host)
    }

    static func capture() -> LocalNetworkContext {
        let exit = DefaultExit.read()
        let exitDevice: String?
        if case .interface(let device, _) = exit {
            exitDevice = device
        } else {
            exitDevice = nil
        }

        let activeSnapshots = diagnosticInterfaces(services(), defaultDevice: exitDevice)
        let primaryIP = activeSnapshots.first(where: { $0.device == exitDevice && validIP($0.ipv4Address) })?.ipv4Address
            ?? activeSnapshots.first(where: { validIP($0.ipv4Address) && $0.linkActive != false })?.ipv4Address
            ?? activeSnapshots.first(where: { validIP($0.ipv4Address) })?.ipv4Address

        return LocalNetworkContext(
            capturedAt: Date(),
            defaultExitDescription: exit.label,
            defaultExitDevice: exitDevice,
            primaryIPv4: primaryIP,
            interfaces: activeSnapshots
        )
    }

    var summaryLine: String {
        let ipText = primaryIPv4 ?? "无"
        let ifaceSummary = interfaces
            .filter { !$0.ipv4Address.isEmpty }
            .map { "\($0.device)(\($0.ipv4Address))" }
            .joined(separator: "、")
        let ifaceText = ifaceSummary.isEmpty ? "无活跃 IPv4 接口" : ifaceSummary
        return "默认出口：\(defaultExitDescription) · 主 IPv4：\(ipText) · 活跃接口：\(ifaceText)"
    }
}
