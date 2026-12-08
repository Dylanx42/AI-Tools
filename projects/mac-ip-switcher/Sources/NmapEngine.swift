import Combine
import Darwin
import Foundation

struct NmapPortEntry: Identifiable, Codable, Equatable, Sendable {
    enum PortState: String, Codable, Equatable, Sendable {
        case open = "open"
        case closed = "closed"
        case filtered = "filtered"
        case openFiltered = "open|filtered"
        case unfiltered = "unfiltered"
        case closedFiltered = "closed|filtered"
        case unknown = "unknown"

        init(nmapString: String) {
            switch nmapString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "open": self = .open
            case "closed": self = .closed
            case "filtered": self = .filtered
            case "open|filtered": self = .openFiltered
            case "unfiltered": self = .unfiltered
            case "closed|filtered": self = .closedFiltered
            default: self = .unknown
            }
        }

        var badgeText: String {
            switch self {
            case .open: return "开放"
            case .closed: return "关闭"
            case .filtered: return "被过滤"
            case .openFiltered: return "开放|过滤"
            case .unfiltered: return "未过滤"
            case .closedFiltered: return "关闭|过滤"
            case .unknown: return "未知"
            }
        }
    }

    var id: String { "\(protocolName)/\(port)" }
    let port: Int
    let protocolName: String
    let state: PortState
    let reason: String
    let serviceName: String
    let product: String
    let version: String
}

struct NmapHostResult: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let address: String
    let hostname: String?
    let status: String
    let statusReason: String
    let ports: [NmapPortEntry]

    init(
        id: String? = nil,
        address: String,
        hostname: String?,
        status: String,
        statusReason: String,
        ports: [NmapPortEntry]
    ) {
        if let id, !id.isEmpty {
            self.id = id
        } else if let hostname, !hostname.isEmpty {
            self.id = "\(address)#\(hostname)"
        } else {
            self.id = address
        }
        self.address = address
        self.hostname = hostname
        self.status = status
        self.statusReason = statusReason
        self.ports = ports
    }
}

struct NmapScanResult: Codable, Equatable, Sendable {
    let commandLine: String
    let engineLabel: String
    let usedFallback: Bool
    let elapsedSeconds: Double?
    let summary: String
    let hosts: [NmapHostResult]
}

enum NmapScanError: LocalizedError, Equatable {
    case invalidXML(String)
    case processFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidXML(let reason):
            return "解析 Nmap XML 结果失败：\(reason)。"
        case .processFailed(let reason):
            return reason
        }
    }
}

enum NmapXMLParser {
    static func parseProcessOutput(_ output: ProcessRunResult) throws -> NmapScanResult {
        guard output.terminationReason == .exit, output.exitCode == 0, !output.stdout.isEmpty else {
            let message = output.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            let status = output.terminationReason == .exit ? "退出码 \(output.exitCode)" : "终止信号 \(output.exitCode)"
            throw NmapScanError.processFailed(message.isEmpty ? "nmap 端口核验失败（\(status)）。" : message)
        }
        return try NmapXMLParser.parse(
            output.stdout,
            commandLine: ([output.executablePath] + output.arguments).joined(separator: " "),
            engineLabel: "nmap（原生 XML）"
        )
    }

    static func parse(_ data: Data, commandLine: String = "", engineLabel: String = "nmap") throws -> NmapScanResult {
        guard !data.isEmpty else {
            throw NmapScanError.invalidXML("输出内容为空")
        }

        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        parser.shouldResolveExternalEntities = false

        guard parser.parse() else {
            let detail = parser.parserError?.localizedDescription ?? "XML 格式错误"
            throw NmapScanError.invalidXML(detail)
        }
        guard delegate.sawNmapRun else {
            throw NmapScanError.invalidXML("缺少 <nmaprun> 根节点")
        }

        return NmapScanResult(
            commandLine: commandLine.isEmpty ? delegate.args : commandLine,
            engineLabel: engineLabel,
            usedFallback: false,
            elapsedSeconds: delegate.elapsedSeconds,
            summary: delegate.summary.isEmpty ? "扫描完成，共 \(delegate.hosts.count) 台主机。" : delegate.summary,
            hosts: delegate.hosts
        )
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var sawNmapRun = false
        var args = ""
        var elapsedSeconds: Double?
        var summary = ""
        var hosts: [NmapHostResult] = []

        private var inHost = false
        private var inHostHint = false
        private var inRunstats = false
        private var inPorts = false

        private var currentAddress = ""
        private var currentAddressType = ""
        private var currentHostname: String?
        private var currentStatus = "unknown"
        private var currentStatusReason = ""
        private var currentPorts: [NmapPortEntry] = []

        private var activePortNumber: Int?
        private var activePortProtocol = "tcp"
        private var activePortState = NmapPortEntry.PortState.unknown
        private var activePortReason = ""
        private var activeServiceName = ""
        private var activeProduct = ""
        private var activeVersion = ""

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String]
        ) {
            switch elementName {
            case "nmaprun":
                sawNmapRun = true
                args = attributeDict["args"] ?? ""
            case "hosthint":
                inHostHint = true
            case "host":
                guard !inHostHint else { return }
                inHost = true
                currentAddress = ""
                currentAddressType = ""
                currentHostname = nil
                currentStatus = "unknown"
                currentStatusReason = ""
                currentPorts = []
            case "status":
                guard inHost, !inHostHint else { return }
                currentStatus = attributeDict["state"] ?? "unknown"
                currentStatusReason = attributeDict["reason"] ?? ""
            case "address":
                guard inHost, !inHostHint else { return }
                let addr = attributeDict["addr"] ?? ""
                let addrType = attributeDict["addrtype"] ?? ""
                if currentAddress.isEmpty || (addrType == "ipv4" && currentAddressType != "ipv4") {
                    currentAddress = addr
                    currentAddressType = addrType
                }
            case "hostname":
                guard inHost, !inHostHint else { return }
                if currentHostname == nil, let name = attributeDict["name"], !name.isEmpty {
                    currentHostname = name
                }
            case "ports":
                guard inHost, !inHostHint else { return }
                inPorts = true
            case "port":
                guard inHost, inPorts, !inHostHint else { return }
                activePortNumber = attributeDict["portid"].flatMap(Int.init)
                activePortProtocol = attributeDict["protocol"] ?? "tcp"
                activePortState = .unknown
                activePortReason = ""
                activeServiceName = ""
                activeProduct = ""
                activeVersion = ""
            case "state":
                guard inHost, inPorts, activePortNumber != nil else { return }
                activePortState = NmapPortEntry.PortState(nmapString: attributeDict["state"] ?? "")
                activePortReason = attributeDict["reason"] ?? ""
            case "service":
                guard inHost, inPorts, activePortNumber != nil else { return }
                activeServiceName = attributeDict["name"] ?? ""
                activeProduct = attributeDict["product"] ?? ""
                activeVersion = attributeDict["version"] ?? ""
            case "runstats":
                inRunstats = true
            case "finished":
                guard inRunstats else { return }
                if let elapsedText = attributeDict["elapsed"] {
                    elapsedSeconds = Double(elapsedText)
                }
                if let text = attributeDict["summary"] {
                    summary = text
                }
            default:
                break
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            switch elementName {
            case "hosthint":
                inHostHint = false
            case "port":
                if inHost, inPorts, let port = activePortNumber {
                    currentPorts.append(
                        NmapPortEntry(
                            port: port,
                            protocolName: activePortProtocol,
                            state: activePortState,
                            reason: activePortReason,
                            serviceName: activeServiceName,
                            product: activeProduct,
                            version: activeVersion
                        )
                    )
                }
                activePortNumber = nil
            case "ports":
                inPorts = false
            case "host":
                if inHost, !currentAddress.isEmpty {
                    let hostID = "\(hosts.count)#\(currentHostname ?? "")#\(currentAddress)"
                    hosts.append(
                        NmapHostResult(
                            id: hostID,
                            address: currentAddress,
                            hostname: currentHostname,
                            status: currentStatus,
                            statusReason: currentStatusReason,
                            ports: currentPorts
                        )
                    )
                }
                inHost = false
            case "runstats":
                inRunstats = false
            default:
                break
            }
        }
    }
}

enum NmapSafetyAssessment: Equatable, Sendable {
    static let maxTotalPortProbes = 65_536

    case safe
    case requiresConfirmation(warning: String)
    case rejected(reason: String)

    struct Evaluation: Equatable, Sendable {
        let assessment: NmapSafetyAssessment
        let targets: [String]
        let ports: [UInt16]
        let normalizedPortSpec: String?
    }

    static func evaluate(
        targetsRaw: String,
        portSpec: String?,
        serviceVersionDetection: Bool,
        hostDiscoveryOnly: Bool
    ) -> Evaluation {
        let parsedTargets: (targets: [String], rejected: [(line: String, reason: String)])
        do {
            parsedTargets = try CIDRExpander.parseTargetList(targetsRaw)
        } catch {
            return Evaluation(assessment: .rejected(reason: error.localizedDescription), targets: [], ports: [], normalizedPortSpec: nil)
        }

        if let firstRejected = parsedTargets.rejected.first {
            return Evaluation(
                assessment: .rejected(reason: "目标「\(firstRejected.line)」无效：\(firstRejected.reason)"),
                targets: [],
                ports: [],
                normalizedPortSpec: nil
            )
        }

        let targets = parsedTargets.targets
        guard !targets.isEmpty else {
            return Evaluation(assessment: .rejected(reason: "请输入至少一个有效的 IPv4、主机名或 CIDR 网段（最大 /22）。"), targets: [], ports: [], normalizedPortSpec: nil)
        }

        var ports: [UInt16] = []
        var normalizedPorts: String?
        if !hostDiscoveryOnly {
            do {
                let rawSpec = portSpec ?? ""
                let normalized = try TargetValidator.validatePortSpec(rawSpec, maxPorts: 1024)
                let expanded = try TargetValidator.expandPorts(normalized, maxPorts: 1024)
                ports = expanded
                normalizedPorts = normalized
            } catch {
                return Evaluation(assessment: .rejected(reason: error.localizedDescription), targets: targets, ports: [], normalizedPortSpec: nil)
            }

            let (totalProbes, overflow) = targets.count.multipliedReportingOverflow(by: ports.count)
            if overflow || totalProbes > maxTotalPortProbes {
                return Evaluation(
                    assessment: .rejected(
                        reason: "单次扫描探测组合过多（\(targets.count) 台主机 × \(ports.count) 个端口，超出安全上限 \(maxTotalPortProbes) 项），请缩小网段或端口范围。"
                    ),
                    targets: targets,
                    ports: [],
                    normalizedPortSpec: nil
                )
            }
        }

        // Check for > /24 CIDR input (i.e. /23 or /22) or > 256 targets (ignoring # comment lines).
        let hasLargeCIDR = targetsRaw
            .components(separatedBy: CharacterSet.newlines)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#") }
            .flatMap { $0.components(separatedBy: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ",;"))) }
            .contains { token in
                guard token.contains("/"), let (prefix, _) = try? CIDRExpander.parseCIDR(token) else { return false }
                return prefix.bits < 24
            }

        if hasLargeCIDR || targets.count > 256 {
            return Evaluation(
                assessment: .requiresConfirmation(warning: "扫描范围超过 /24（共 \(targets.count) 个目标），耗时较长且可能触发安全策略告警，是否确认继续？"),
                targets: targets,
                ports: ports,
                normalizedPortSpec: normalizedPorts
            )
        }

        if serviceVersionDetection && !hostDiscoveryOnly && (targets.count > 1 || ports.count > 32) {
            return Evaluation(
                assessment: .requiresConfirmation(warning: "已启用服务版本识别（-sV）且扫描规模较大（\(targets.count) 台主机 × \(ports.count) 个端口），是否确认继续？"),
                targets: targets,
                ports: ports,
                normalizedPortSpec: normalizedPorts
            )
        }

        if !hostDiscoveryOnly && ports.count > 100 {
            return Evaluation(
                assessment: .requiresConfirmation(warning: "单次扫描端口较多（共 \(ports.count) 个端口），是否确认继续？"),
                targets: targets,
                ports: ports,
                normalizedPortSpec: normalizedPorts
            )
        }

        return Evaluation(
            assessment: .safe,
            targets: targets,
            ports: ports,
            normalizedPortSpec: normalizedPorts
        )
    }
}

enum TCPConnectFallbackProber {
    static let maxConcurrency = 32
    static let defaultTimeout: TimeInterval = 1.2

    static func scan(
        hosts: [(input: String, ip: String)],
        ports: [UInt16],
        interface: String? = nil,
        timeout: TimeInterval = defaultTimeout,
        maxConcurrency: Int = maxConcurrency
    ) async throws -> [NmapHostResult] {
        var ifIndex: UInt32 = 0
        if let validIface = try TargetValidator.validateInterface(interface) {
            ifIndex = try TargetValidator.verifyLiveInterface(validIface)
        }

        guard !hosts.isEmpty else { return [] }
        if ports.isEmpty {
            return hosts.enumerated().map { idx, host in
                let hostname = host.input != host.ip ? host.input : nil
                return NmapHostResult(
                    id: "\(idx)#\(host.input)#\(host.ip)",
                    address: host.ip,
                    hostname: hostname,
                    status: "unknown",
                    statusReason: "no-ports",
                    ports: []
                )
            }
        }

        let boundedConcurrency = max(1, min(64, maxConcurrency))
        var perHostPorts = Array(repeating: [NmapPortEntry](), count: hosts.count)
        let queue = DispatchQueue(label: "local.dylan.ip-switcher.tcp-fallback.\(UUID().uuidString)", qos: .userInitiated)

        try await withThrowingTaskGroup(of: (Int, NmapPortEntry).self) { group in
            var nextHostIndex = 0
            var nextPortIndex = 0

            func enqueueNext(_ taskGroup: inout ThrowingTaskGroup<(Int, NmapPortEntry), Error>) -> Bool {
                guard !Task.isCancelled, nextHostIndex < hosts.count else { return false }
                let hIdx = nextHostIndex
                let ip = hosts[hIdx].ip
                let port = ports[nextPortIndex]

                nextPortIndex += 1
                if nextPortIndex >= ports.count {
                    nextPortIndex = 0
                    nextHostIndex += 1
                }

                taskGroup.addTask {
                    let entry = try await probeSinglePort(
                        ip: ip,
                        port: port,
                        ifIndex: ifIndex,
                        timeout: timeout,
                        queue: queue
                    )
                    return (hIdx, entry)
                }
                return true
            }

            for _ in 0..<boundedConcurrency {
                if !enqueueNext(&group) { break }
            }

            while let (hostIdx, entry) = try await group.next() {
                perHostPorts[hostIdx].append(entry)
                _ = enqueueNext(&group)
            }
        }

        return hosts.enumerated().map { idx, host in
            let sortedPorts = perHostPorts[idx].sorted { $0.port < $1.port }
            let anyResponsive = sortedPorts.contains { $0.state == .open || $0.state == .closed }
            let hostname = host.input != host.ip ? host.input : nil
            return NmapHostResult(
                id: "\(idx)#\(host.input)#\(host.ip)",
                address: host.ip,
                hostname: hostname,
                status: anyResponsive ? "up" : "unknown",
                statusReason: anyResponsive ? "tcp-response" : "no-response",
                ports: sortedPorts
            )
        }
    }

    private static func probeSinglePort(
        ip: String,
        port: UInt16,
        ifIndex: UInt32,
        timeout: TimeInterval,
        queue: DispatchQueue
    ) async throws -> NmapPortEntry {
        try Task.checkCancellation()

        var addr = in_addr()
        guard ip.withCString({ inet_pton(AF_INET, $0, &addr) }) == 1 else {
            throw NetValidationError.invalidHostOrIP(ip)
        }

        var sockaddr = sockaddr_in()
        sockaddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sockaddr.sin_family = sa_family_t(AF_INET)
        sockaddr.sin_port = port.bigEndian
        sockaddr.sin_addr = addr

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            return NmapPortEntry(
                port: Int(port),
                protocolName: "tcp",
                state: .filtered,
                reason: "socket-error-\(errno)",
                serviceName: "",
                product: "",
                version: ""
            )
        }

        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            Darwin.close(fd)
            return NmapPortEntry(
                port: Int(port),
                protocolName: "tcp",
                state: .filtered,
                reason: "fcntl-error",
                serviceName: "",
                product: "",
                version: ""
            )
        }

        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        if ifIndex != 0 {
            var idx = ifIndex
            if setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &idx, socklen_t(MemoryLayout<UInt32>.size)) != 0 {
                let err = errno
                Darwin.close(fd)
                return NmapPortEntry(
                    port: Int(port),
                    protocolName: "tcp",
                    state: .filtered,
                    reason: "if-bind-error-\(err)",
                    serviceName: "",
                    product: "",
                    version: ""
                )
            }
        }

        let rc = withUnsafePointer(to: &sockaddr) { ptr in
            ptr.withMemoryRebound(to: Darwin.sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        if rc == 0 {
            Darwin.close(fd)
            return NmapPortEntry(
                port: Int(port),
                protocolName: "tcp",
                state: .open,
                reason: "syn-ack",
                serviceName: "",
                product: "",
                version: ""
            )
        }

        let connectErr = errno
        if connectErr != EINPROGRESS {
            Darwin.close(fd)
            if connectErr == ECONNREFUSED {
                return NmapPortEntry(port: Int(port), protocolName: "tcp", state: .closed, reason: "conn-refused", serviceName: "", product: "", version: "")
            }
            return NmapPortEntry(
                port: Int(port),
                protocolName: "tcp",
                state: .filtered,
                reason: String(cString: strerror(connectErr)),
                serviceName: "",
                product: "",
                version: ""
            )
        }

        let coordinator = TCPConnectWaiter(fd: fd, port: Int(port), timeout: timeout, queue: queue)
        return try await withTaskCancellationHandler {
            try await coordinator.wait()
        } onCancel: {
            coordinator.cancel()
        }
    }
}

private final class TCPConnectWaiter: @unchecked Sendable {
    private let fd: Int32
    private let port: Int
    private let timeout: TimeInterval
    private let queue: DispatchQueue
    private var source: DispatchSourceWrite?
    private var timeoutItem: DispatchWorkItem?
    private var continuation: CheckedContinuation<NmapPortEntry, Error>?
    private var completed = false

    init(fd: Int32, port: Int, timeout: TimeInterval, queue: DispatchQueue) {
        self.fd = fd
        self.port = port
        self.timeout = timeout
        self.queue = queue
    }

    func wait() async throws -> NmapPortEntry {
        try await withCheckedThrowingContinuation { cont in
            queue.async { [self] in
                if self.completed {
                    Darwin.close(self.fd)
                    cont.resume(throwing: CancellationError())
                    return
                }
                self.continuation = cont
                let writeSource = DispatchSource.makeWriteSource(fileDescriptor: self.fd, queue: self.queue)
                self.source = writeSource

                writeSource.setEventHandler { [weak self] in
                    self?.handleWritable()
                }
                let rawFD = self.fd
                writeSource.setCancelHandler {
                    Darwin.close(rawFD)
                }

                let item = DispatchWorkItem { [weak self] in
                    self?.finish(
                        entry: NmapPortEntry(
                            port: self?.port ?? 0,
                            protocolName: "tcp",
                            state: .filtered,
                            reason: "no-response",
                            serviceName: "",
                            product: "",
                            version: ""
                        ),
                        error: nil
                    )
                }
                self.timeoutItem = item
                self.queue.asyncAfter(deadline: .now() + max(0.1, self.timeout), execute: item)
                writeSource.resume()
            }
        }
    }

    func cancel() {
        queue.async {
            self.finish(entry: nil, error: CancellationError())
        }
    }

    private func handleWritable() {
        guard !completed else { return }
        var soError: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        let rc = getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len)
        if rc != 0 {
            soError = errno
        }
        let entry: NmapPortEntry
        if soError == 0 {
            entry = NmapPortEntry(port: port, protocolName: "tcp", state: .open, reason: "syn-ack", serviceName: "", product: "", version: "")
        } else if soError == ECONNREFUSED {
            entry = NmapPortEntry(port: port, protocolName: "tcp", state: .closed, reason: "conn-refused", serviceName: "", product: "", version: "")
        } else {
            entry = NmapPortEntry(port: port, protocolName: "tcp", state: .filtered, reason: String(cString: strerror(soError)), serviceName: "", product: "", version: "")
        }
        finish(entry: entry, error: nil)
    }

    private func finish(entry: NmapPortEntry?, error: Error?) {
        guard !completed else { return }
        completed = true
        timeoutItem?.cancel()
        timeoutItem = nil
        if let source, !source.isCancelled {
            source.cancel()
        }
        source = nil

        guard let cont = continuation else { return }
        continuation = nil
        if let error {
            cont.resume(throwing: error)
        } else if let entry {
            cont.resume(returning: entry)
        }
    }
}

enum NmapPreset: String, CaseIterable, Codable, Sendable {
    case opsCommon = "运维常用"
    case networkDevice = "网络设备"
    case webCommon = "Web 常用"
    case hostDiscoveryOnly = "仅主机发现 (-sn)"
    case custom = "自定义"

    var defaultPorts: String {
        switch self {
        case .opsCommon: return "22,443,10050"
        case .networkDevice: return "22,23,80,443,161,179,830"
        case .webCommon: return "80,443,8080,8443"
        case .hostDiscoveryOnly: return ""
        case .custom: return "22,443,10050"
        }
    }

    var isHostDiscoveryOnly: Bool {
        self == .hostDiscoveryOnly
    }
}

@MainActor
final class NmapStore: ObservableObject {
    struct ConfirmationSignature: Equatable, Sendable {
        let targetInput: String
        let targets: [String]
        let portSpec: String
        let serviceVersionDetection: Bool
        let hostDiscoveryOnly: Bool
        let selectedInterface: String?
    }

    @Published var targetInput: String = "" {
        didSet {
            if targetInput != oldValue {
                cancelPendingConfirmation()
            }
        }
    }
    @Published var selectedPreset: NmapPreset = .opsCommon
    @Published var portSpec: String = NmapPreset.opsCommon.defaultPorts {
        didSet {
            if portSpec != oldValue {
                cancelPendingConfirmation()
            }
        }
    }
    @Published var serviceVersionDetection: Bool = false {
        didSet {
            if serviceVersionDetection != oldValue {
                cancelPendingConfirmation()
            }
        }
    }
    @Published var hostDiscoveryOnly: Bool = false {
        didSet {
            if hostDiscoveryOnly != oldValue {
                cancelPendingConfirmation()
            }
        }
    }
    @Published var selectedInterface: String? = nil {
        didSet {
            if selectedInterface != oldValue {
                cancelPendingConfirmation()
            }
        }
    }

    @Published private(set) var isScanning: Bool = false
    private(set) var resultInterface: String?
    @Published private(set) var result: NmapScanResult?
    @Published var pendingConfirmationWarning: String? {
        didSet {
            if pendingConfirmationWarning == nil {
                pendingConfirmationSignature = nil
            }
        }
    }
    private(set) var pendingConfirmationSignature: ConfirmationSignature?
    @Published var errorMessage: String?
    @Published private(set) var hasNmapBinary: Bool = ToolLocator.find("nmap") != nil

    private var activeRunID: UUID?
    private var scanTask: Task<Void, Never>?
    private var processHandle: ProcessHandle?
    private var activeICMPSession: ICMPProberSession?

    deinit {
        scanTask?.cancel()
        processHandle?.cancel()
        activeICMPSession?.close()
    }

    func cancelPendingConfirmation() {
        pendingConfirmationSignature = nil
        if pendingConfirmationWarning != nil {
            pendingConfirmationWarning = nil
        }
    }

    func applyPreset(_ preset: NmapPreset) {
        selectedPreset = preset
        hostDiscoveryOnly = preset.isHostDiscoveryOnly
        if !preset.isHostDiscoveryOnly {
            portSpec = preset.defaultPorts
        }
    }

    func refreshBinaryAvailability() {
        hasNmapBinary = ToolLocator.find("nmap") != nil
    }

    func assessSafety() -> NmapSafetyAssessment {
        NmapSafetyAssessment.evaluate(
            targetsRaw: targetInput,
            portSpec: portSpec,
            serviceVersionDetection: serviceVersionDetection,
            hostDiscoveryOnly: hostDiscoveryOnly
        ).assessment
    }

    var equivalentCommandPreview: String {
        let eval = NmapSafetyAssessment.evaluate(
            targetsRaw: targetInput,
            portSpec: portSpec,
            serviceVersionDetection: serviceVersionDetection,
            hostDiscoveryOnly: hostDiscoveryOnly
        )
        let targetTokens = eval.targets.isEmpty ? ["<target>"] : Array(eval.targets.prefix(4))
        let suffix = eval.targets.count > 4 ? " ...(共\(eval.targets.count)项)" : ""
        let ifacePart: [String] = {
            guard let validIface = try? TargetValidator.validateInterface(selectedInterface) else { return [] }
            return ["-e", validIface]
        }()

        if ToolLocator.find("nmap") != nil {
            var parts = ["nmap", "-n"]
            if hostDiscoveryOnly {
                parts.append("-sn")
            } else {
                parts.append(contentsOf: ["-sT", "-p", eval.normalizedPortSpec ?? (portSpec.isEmpty ? "<ports>" : portSpec)])
                if serviceVersionDetection { parts.append("-sV") }
            }
            parts.append(contentsOf: ifacePart)
            parts.append(contentsOf: ["-oX", "-", "--"])
            parts.append(contentsOf: targetTokens)
            return parts.joined(separator: " ") + suffix
        }

        if hostDiscoveryOnly {
            return "内置无特权 ICMP 主机发现 -- \(targetTokens.joined(separator: " "))\(suffix)"
        }
        return "内置 TCP Connect 探测 -p \(eval.normalizedPortSpec ?? portSpec) -- \(targetTokens.joined(separator: " "))\(suffix)"
    }

    func stopScan() {
        activeRunID = nil
        scanTask?.cancel()
        scanTask = nil
        processHandle?.cancel()
        processHandle = nil
        activeICMPSession?.close()
        activeICMPSession = nil
        isScanning = false
    }

    func startScan(confirmedLargeScope: Bool = false) {
        let confirmedSignature = confirmedLargeScope ? pendingConfirmationSignature : nil
        stopScan()
        errorMessage = nil
        cancelPendingConfirmation()
        refreshBinaryAvailability()

        let eval = NmapSafetyAssessment.evaluate(
            targetsRaw: targetInput,
            portSpec: portSpec,
            serviceVersionDetection: serviceVersionDetection,
            hostDiscoveryOnly: hostDiscoveryOnly
        )

        let normalizedInterface: String?
        do {
            normalizedInterface = try TargetValidator.validateInterface(selectedInterface)
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        let currentSignature = ConfirmationSignature(
            targetInput: targetInput.trimmingCharacters(in: .whitespacesAndNewlines),
            targets: eval.targets,
            portSpec: hostDiscoveryOnly ? "" : (eval.normalizedPortSpec ?? portSpec.trimmingCharacters(in: .whitespacesAndNewlines)),
            serviceVersionDetection: hostDiscoveryOnly ? false : serviceVersionDetection,
            hostDiscoveryOnly: hostDiscoveryOnly,
            selectedInterface: normalizedInterface
        )

        switch eval.assessment {
        case .rejected(let reason):
            errorMessage = reason
            return
        case .requiresConfirmation(let warning):
            if !confirmedLargeScope || confirmedSignature != currentSignature {
                pendingConfirmationSignature = currentSignature
                pendingConfirmationWarning = warning
                return
            }
        case .safe:
            break
        }

        let discoverOnly = hostDiscoveryOnly
        let detectVersion = serviceVersionDetection
        let preview = equivalentCommandPreview
        let runID = UUID()
        activeRunID = runID

        isScanning = true
        scanTask = Task { [weak self] in
            guard let self else { return }
            await self.executeScan(
                runID: runID,
                targets: eval.targets,
                ports: eval.ports,
                normalizedPorts: eval.normalizedPortSpec,
                interface: normalizedInterface,
                hostDiscoveryOnly: discoverOnly,
                serviceVersionDetection: detectVersion,
                commandPreview: preview
            )
        }
    }

    private func executeScan(
        runID: UUID,
        targets: [String],
        ports: [UInt16],
        normalizedPorts: String?,
        interface: String?,
        hostDiscoveryOnly: Bool,
        serviceVersionDetection: Bool,
        commandPreview: String
    ) async {
        defer {
            if self.activeRunID == runID {
                self.activeRunID = nil
                self.isScanning = false
                self.scanTask = nil
                self.processHandle = nil
                self.activeICMPSession?.close()
                self.activeICMPSession = nil
            }
        }

        do {
            let validInterface = try TargetValidator.validateInterface(interface)
            if let validInterface {
                _ = try TargetValidator.verifyLiveInterface(validInterface)
            }

            if let nmapURL = ToolLocator.find("nmap") {
                var args = ["-n"]
                if hostDiscoveryOnly {
                    args.append("-sn")
                } else if let normalizedPorts {
                    args.append(contentsOf: ["-sT", "-p", normalizedPorts])
                    if serviceVersionDetection {
                        args.append("-sV")
                    }
                }
                if let validInterface {
                    args.append(contentsOf: ["-e", validInterface])
                }
                args.append(contentsOf: ["-oX", "-", "--"])
                args.append(contentsOf: targets)

                let localHandle = ProcessHandle()
                guard activeRunID == runID, !Task.isCancelled else { throw CancellationError() }
                processHandle = localHandle
                defer {
                    localHandle.clear()
                    if self.activeRunID == runID, self.processHandle === localHandle {
                        self.processHandle = nil
                    }
                }
                let output = try await SafeProcessRunner.run(
                    executableURL: nmapURL,
                    arguments: args,
                    timeout: 180.0,
                    handle: localHandle
                )
                guard activeRunID == runID, !Task.isCancelled else { throw CancellationError() }
                let parsed = try NmapXMLParser.parseProcessOutput(output)
                resultInterface = validInterface
                result = parsed
                return
            }

            // Fallback when nmap binary is absent.
            let start = DispatchTime.now().uptimeNanoseconds
            let resolvedPairs = try await Task.detached(priority: .userInitiated) {
                try targets.map { target -> (input: String, ip: String) in
                    let ip = try TargetValidator.resolveIPv4(target)
                    return (target, ip)
                }
            }.value

            guard activeRunID == runID, !Task.isCancelled else { throw CancellationError() }

            if hostDiscoveryOnly {
                let localSession = try ICMPProberSession(interface: validInterface, maxPacketsPerSecond: 128)
                defer {
                    localSession.close()
                    if self.activeRunID == runID, self.activeICMPSession === localSession {
                        self.activeICMPSession = nil
                    }
                }
                guard activeRunID == runID, !Task.isCancelled else { throw CancellationError() }
                activeICMPSession = localSession

                let batchSize = 64
                var discoveredHosts = Array<NmapHostResult?>(repeating: nil, count: resolvedPairs.count)
                var offset = 0
                while offset < resolvedPairs.count {
                    guard activeRunID == runID, !Task.isCancelled else { throw CancellationError() }
                    let end = min(offset + batchSize, resolvedPairs.count)
                    let slice = offset..<end
                    offset = end

                    try await withThrowingTaskGroup(of: (Int, NmapHostResult).self) { group in
                        for idx in slice {
                            let item = resolvedPairs[idx]
                            let seq = UInt32(idx + 1)
                            group.addTask {
                                let outcome = try await localSession.probe(
                                    toIPv4: item.ip,
                                    token: 0x4E4D4150,
                                    probeSeq: seq,
                                    timeout: 0.8
                                )
                                let isUp: Bool
                                let reason: String
                                switch outcome {
                                case .reply:
                                    isUp = true
                                    reason = "echo-reply"
                                case .timeout:
                                    isUp = false
                                    reason = "no-response"
                                case .unreachable(let code):
                                    isUp = false
                                    reason = "errno-\(code)"
                                }
                                return (
                                    idx,
                                    NmapHostResult(
                                        id: "\(idx)#\(item.input)#\(item.ip)",
                                        address: item.ip,
                                        hostname: item.input != item.ip ? item.input : nil,
                                        status: isUp ? "up" : "down",
                                        statusReason: reason,
                                        ports: []
                                    )
                                )
                            }
                        }
                        for try await (idx, hostResult) in group {
                            discoveredHosts[idx] = hostResult
                        }
                    }
                }

                guard activeRunID == runID, !Task.isCancelled else { throw CancellationError() }
                let hosts = discoveredHosts.compactMap { $0 }
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000.0
                let upCount = hosts.filter { $0.status == "up" }.count
                resultInterface = validInterface
                result = NmapScanResult(
                    commandLine: commandPreview,
                    engineLabel: "内置无特权 ICMP 发现（未安装 nmap）",
                    usedFallback: true,
                    elapsedSeconds: elapsed,
                    summary: "共发现 \(hosts.count) 个目标，其中 \(upCount) 台响应 ICMP。",
                    hosts: hosts
                )
            } else {
                let hosts = try await TCPConnectFallbackProber.scan(
                    hosts: resolvedPairs,
                    ports: ports,
                    interface: validInterface
                )
                guard activeRunID == runID, !Task.isCancelled else { throw CancellationError() }
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000.0
                resultInterface = validInterface
                result = NmapScanResult(
                    commandLine: commandPreview,
                    engineLabel: "内置 TCP Connect 探测（未安装 nmap）",
                    usedFallback: true,
                    elapsedSeconds: elapsed,
                    summary: String(format: "已完成 %d 台主机 × %d 个端口探测（耗时 %.2f 秒）。", hosts.count, ports.count, elapsed),
                    hosts: hosts
                )
            }
        } catch is CancellationError {
            guard activeRunID == runID else { return }
            errorMessage = "扫描已取消。"
        } catch ProcessRunnerError.cancelled {
            guard activeRunID == runID else { return }
            errorMessage = "扫描已取消。"
        } catch {
            guard activeRunID == runID else { return }
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Preview Fixture

    static func sampleFixture() -> NmapStore {
        let store = NmapStore()
        store.targetInput = "10.20.88.10"
        store.selectedPreset = .opsCommon
        store.portSpec = "22,443,10050"
        store.selectedInterface = "en8"
        store.resultInterface = store.selectedInterface
        store.result = NmapScanResult(
            commandLine: "nmap -n -sT -p 22,443,10050 -e en8 -oX - -- 10.20.88.10",
            engineLabel: "nmap（原生 XML）",
            usedFallback: false,
            elapsedSeconds: 0.48,
            summary: "1 IP address (1 host up) scanned in 0.48 seconds",
            hosts: [
                NmapHostResult(
                    address: "10.20.88.10",
                    hostname: "srv-monitor",
                    status: "up",
                    statusReason: "syn-ack",
                    ports: [
                        NmapPortEntry(port: 22, protocolName: "tcp", state: .open, reason: "syn-ack", serviceName: "ssh", product: "OpenSSH", version: "9.6"),
                        NmapPortEntry(port: 443, protocolName: "tcp", state: .open, reason: "syn-ack", serviceName: "https", product: "nginx", version: "1.26.1"),
                        NmapPortEntry(port: 10050, protocolName: "tcp", state: .filtered, reason: "no-response", serviceName: "zabbix-agent", product: "", version: "")
                    ]
                )
            ]
        )
        return store
    }
}
