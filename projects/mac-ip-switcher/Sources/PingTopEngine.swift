import Combine
import Darwin
import Foundation

struct PingSample: Identifiable, Equatable, Codable, Sendable {
    let id: UUID
    let seq: Int
    let timestamp: Date
    let rttMs: Double?

    init(id: UUID = UUID(), seq: Int, timestamp: Date = Date(), rttMs: Double?) {
        self.id = id
        self.seq = seq
        self.timestamp = timestamp
        self.rttMs = rttMs
    }
}

/// Rolling ICMP statistics using Welford's online algorithm.
/// `stdDevMs` uses population standard deviation (`sqrt(M2 / received)`), matching standard BSD `ping` mdev/stddev.
struct RollingPingStats: Equatable, Codable, Sendable {
    private(set) var sent: Int = 0
    private(set) var received: Int = 0
    private(set) var minMs: Double?
    private(set) var maxMs: Double?
    private(set) var avgMs: Double?
    private(set) var stdDevMs: Double?
    private(set) var lastMs: Double?
    private(set) var samples: [PingSample] = []
    private(set) var bufferCapacity: Int

    private var mean: Double = 0.0
    private var m2: Double = 0.0

    var lossPercent: Double {
        guard sent > 0 else { return 0.0 }
        return Double(sent - received) * 100.0 / Double(sent)
    }

    init(bufferCapacity: Int = 120) {
        self.bufferCapacity = max(1, bufferCapacity)
    }

    init(rtts: [Double?], bufferCapacity: Int = 120) {
        self.bufferCapacity = max(1, bufferCapacity)
        for (index, rtt) in rtts.enumerated() {
            record(seq: index + 1, timestamp: Date(), rttMs: rtt)
        }
    }

    mutating func record(seq: Int, timestamp: Date = Date(), rttMs: Double?) {
        sent += 1
        lastMs = rttMs
        if let rttMs {
            received += 1
            minMs = minMs.map { Swift.min($0, rttMs) } ?? rttMs
            maxMs = maxMs.map { Swift.max($0, rttMs) } ?? rttMs

            let delta = rttMs - mean
            mean += delta / Double(received)
            let delta2 = rttMs - mean
            m2 += delta * delta2

            avgMs = mean
            stdDevMs = sqrt(Swift.max(0.0, m2 / Double(received)))
        }

        samples.append(PingSample(seq: seq, timestamp: timestamp, rttMs: rttMs))
        if samples.count > bufferCapacity {
            samples.removeFirst(samples.count - bufferCapacity)
        }
    }

    mutating func reset() {
        sent = 0
        received = 0
        minMs = nil
        maxMs = nil
        avgMs = nil
        stdDevMs = nil
        lastMs = nil
        mean = 0.0
        m2 = 0.0
        samples.removeAll(keepingCapacity: true)
    }

    mutating func updateCapacity(_ newCapacity: Int) {
        let clamped = max(1, newCapacity)
        bufferCapacity = clamped
        if samples.count > clamped {
            samples.removeFirst(samples.count - clamped)
        }
    }
}

enum HostMonitorState: Equatable, Codable, Sendable {
    case pending
    case alive
    case degraded
    case unreachable
    case paused
    case resolveError(String)
    case probeError(String)

    var label: String {
        switch self {
        case .pending: return "未测"
        case .alive: return "正常"
        case .degraded: return "有丢包"
        case .unreachable: return "ICMP 无响应"
        case .paused: return "已暂停"
        case .resolveError: return "解析失败"
        case .probeError: return "本地失败"
        }
    }

    var probeErrorDetail: String? {
        if case .probeError(let detail) = self { return detail }
        return nil
    }

    var isAbnormal: Bool {
        switch self {
        case .degraded, .unreachable, .resolveError, .probeError: return true
        case .pending, .alive, .paused: return false
        }
    }

    static func classify(
        stats: RollingPingStats, isPaused: Bool, resolveError: String?, probeFailure: String? = nil
    ) -> HostMonitorState {
        if isPaused {
            return .paused
        }
        if let resolveError {
            return .resolveError(resolveError)
        }
        if let probeFailure {
            return .probeError(probeFailure)
        }
        if stats.sent == 0 {
            return .pending
        }
        if stats.received == 0 {
            return .unreachable
        }
        let tail = stats.samples.suffix(3)
        if tail.count >= 3 && tail.allSatisfy({ $0.rttMs == nil }) {
            return .unreachable
        }
        let recent = stats.samples.suffix(10)
        let recentLost = recent.filter { $0.rttMs == nil }.count
        let recentLossRate = recent.isEmpty ? 0.0 : Double(recentLost) * 100.0 / Double(recent.count)
        if stats.lossPercent >= 10.0 || recentLossRate >= 20.0 || stats.lastMs == nil {
            return .degraded
        }
        return .alive
    }
}

struct HostMonitorItem: Identifiable, Equatable, Codable, Sendable {
    let id: UUID
    let targetInput: String
    var resolvedIP: String?
    var resolveFailure: String?
    var probeFailure: String? = nil
    var state: HostMonitorState
    var isPaused: Bool
    var selectedForChart: Bool
    var stats: RollingPingStats
    let token: UInt32

    init(
        id: UUID = UUID(),
        targetInput: String,
        resolvedIP: String? = nil,
        resolveFailure: String? = nil,
        isPaused: Bool = false,
        selectedForChart: Bool = false,
        stats: RollingPingStats = RollingPingStats(),
        token: UInt32 = UInt32.random(in: 1...UInt32.max)
    ) {
        self.id = id
        self.targetInput = targetInput
        self.resolvedIP = resolvedIP
        self.resolveFailure = resolveFailure
        self.isPaused = isPaused
        self.selectedForChart = selectedForChart
        self.stats = stats
        self.token = token
        self.state = HostMonitorState.classify(stats: stats, isPaused: isPaused, resolveError: resolveFailure)
    }

    mutating func refreshState(globallyPaused: Bool = false) {
        state = HostMonitorState.classify(
            stats: stats, isPaused: isPaused || globallyPaused, resolveError: resolveFailure, probeFailure: probeFailure
        )
    }
}

enum PingSortColumn: String, CaseIterable, Sendable {
    case inputOrder = "导入顺序"
    case host = "目标"
    case state = "状态"
    case loss = "丢包率"
    case last = "最近"
    case min = "最小"
    case avg = "平均"
    case max = "最大"
    case stdDev = "抖动"
}

enum ProbeIntervalOption: Double, CaseIterable, Sendable {
    case halfSecond = 0.5
    case oneSecond = 1.0
    case twoSeconds = 2.0
    case fiveSeconds = 5.0

    var label: String {
        switch self {
        case .halfSecond: return "0.5 秒"
        case .oneSecond: return "1 秒"
        case .twoSeconds: return "2 秒"
        case .fiveSeconds: return "5 秒"
        }
    }
}

enum HistoryWindowOption: Int, CaseIterable, Sendable {
    case points60 = 60
    case points120 = 120
    case points300 = 300

    var label: String { "\(rawValue) 点" }
}

@MainActor
final class PingTopStore: ObservableObject {
    static let maxPacketsPerSecond = 100
    @Published private(set) var items: [HostMonitorItem] = []
    @Published private var targetGroupSnapshot: PingTopTargetGroupStorage.Snapshot = .groups([])
    @Published var isRunning: Bool = false
    @Published private(set) var isPausedAll: Bool = false
    @Published var isScanningCIDR: Bool = false
    @Published var probeInterval: TimeInterval = 1.0
    @Published var bufferCapacity: Int = 120 {
        didSet {
            let clamped = max(10, bufferCapacity)
            if bufferCapacity != clamped {
                bufferCapacity = clamped
                return
            }
            for index in items.indices {
                items[index].stats.updateCapacity(clamped)
            }
        }
    }
    @Published var selectedInterface: String? = nil
    @Published var sortColumn: PingSortColumn = .inputOrder
    @Published var sortAscending: Bool = true
    @Published var searchQuery: String = ""
    @Published var abnormalOnly = false
    @Published var statusMessage: String = "就绪"
    @Published var lastRejectedInputs: [(line: String, reason: String)] = []

    private let targetGroupStorage: PingTopTargetGroupStorage
    private var activeMonitorID: UUID?
    private var activeSweepID: UUID?
    private var session: ICMPProberSession?
    private var monitorTask: Task<Void, Never>?
    private var sweepTask: Task<Void, Never>?
    private var sweepHandle: ProcessHandle?
    private var sweepSession: ICMPProberSession?
    private var nextTokenCounter: UInt32 = 1000
    private var nextProbeSequence: UInt32 = 0
    private var pendingProbeSequences: [UUID: UInt32] = [:]

    init(targetGroupsFile: URL = PingTopTargetGroupStorage.defaultFile) {
        targetGroupStorage = PingTopTargetGroupStorage(file: targetGroupsFile)
    }

    deinit {
        monitorTask?.cancel()
        sweepTask?.cancel()
        sweepHandle?.cancel()
        sweepSession?.close()
        session?.close()
    }

    // MARK: - Summary Metrics

    var totalCount: Int { items.count }
    var aliveCount: Int { items.filter { $0.state == .alive }.count }
    var abnormalCount: Int { items.filter { $0.state.isAbnormal }.count }
    var pausedCount: Int { items.filter { $0.state == .paused }.count }
    var unmeasuredCount: Int { items.filter { $0.state == .pending }.count }

    var totalSent: Int {
        items.reduce(0) { $0 + $1.stats.sent }
    }

    var totalReceived: Int {
        items.reduce(0) { $0 + $1.stats.received }
    }

    var overallLossPercent: Double {
        let sent = totalSent
        guard sent > 0 else { return 0.0 }
        return Double(sent - totalReceived) * 100.0 / Double(sent)
    }

    var chartItems: [HostMonitorItem] {
        let selected = items.filter(\.selectedForChart)
        if !selected.isEmpty { return selected }
        return Array(items.prefix(4))
    }

    var filteredAndSortedItems: [HostMonitorItem] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = query.isEmpty && !abnormalOnly ? items : items.filter {
            (!abnormalOnly || $0.state.isAbnormal) &&
            (query.isEmpty || $0.targetInput.lowercased().contains(query) ||
             ($0.resolvedIP?.lowercased().contains(query) ?? false) ||
             $0.state.label.lowercased().contains(query))
        }
        if sortColumn == .inputOrder {
            return sortAscending ? filtered : Array(filtered.reversed())
        }

        let asc = sortAscending
        return filtered.sorted { lhs, rhs in
            switch sortColumn {
            case .inputOrder:
                return false
            case .host:
                return asc ? (lhs.targetInput.localizedStandardCompare(rhs.targetInput) == .orderedAscending)
                           : (lhs.targetInput.localizedStandardCompare(rhs.targetInput) == .orderedDescending)
            case .state:
                return asc ? (lhs.state.label < rhs.state.label) : (lhs.state.label > rhs.state.label)
            case .loss:
                return compareOptional(
                    lhs.stats.sent > 0 ? lhs.stats.lossPercent : nil,
                    rhs.stats.sent > 0 ? rhs.stats.lossPercent : nil,
                    ascending: asc
                )
            case .last:
                return compareOptional(lhs.stats.lastMs, rhs.stats.lastMs, ascending: asc)
            case .min:
                return compareOptional(lhs.stats.minMs, rhs.stats.minMs, ascending: asc)
            case .avg:
                return compareOptional(lhs.stats.avgMs, rhs.stats.avgMs, ascending: asc)
            case .max:
                return compareOptional(lhs.stats.maxMs, rhs.stats.maxMs, ascending: asc)
            case .stdDev:
                return compareOptional(lhs.stats.stdDevMs, rhs.stats.stdDevMs, ascending: asc)
            }
        }
    }

    func sortByColumn(_ column: PingSortColumn) {
        if sortColumn == column {
            sortAscending.toggle()
        } else {
            sortColumn = column
            sortAscending = true
        }
    }

    private func compareOptional(_ a: Double?, _ b: Double?, ascending: Bool) -> Bool {
        switch (a, b) {
        case let (x?, y?):
            return ascending ? (x < y) : (x > y)
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        case (nil, nil):
            return false
        }
    }

    // MARK: - Saved Target Groups

    var targetGroups: [PingTopTargetGroup] {
        guard case .groups(let groups) = targetGroupSnapshot else { return [] }
        return groups
    }

    var damagedTargetGroupRevision: PingTopTargetGroupStorage.DamagedRevision? {
        guard case .unreadable(let revision) = targetGroupSnapshot else { return nil }
        return revision
    }

    var targetGroupLoadError: PingTopTargetGroupError? {
        // The monitor loop picks up newly appended targets on its next tick.
        isRunning && !isPausedAll ? .activeMonitor : nil
    }

    func refreshTargetGroups() throws {
        targetGroupSnapshot = try targetGroupStorage.read()
    }

    func saveTargetGroup(named rawName: String, replacing damagedRevision: PingTopTargetGroupStorage.DamagedRevision? = nil) throws {
        guard !items.isEmpty else { throw PingTopTargetGroupError.emptyTargets }
        try updateTargetGroups(replacing: damagedRevision) { groups in
            let name = try Self.uniqueTargetGroupName(rawName, in: groups)
            groups.append(PingTopTargetGroup(id: UUID(), name: name, targets: items.map(\.targetInput)))
        }
    }

    @discardableResult
    func loadTargetGroup(id: UUID) throws -> (added: Int, rejected: [(line: String, reason: String)]) {
        if let error = targetGroupLoadError { throw error }
        try refreshTargetGroups()
        if damagedTargetGroupRevision != nil { throw PingTopTargetGroupError.unreadableStorage }
        guard let group = targetGroups.first(where: { $0.id == id }) else {
            throw PingTopTargetGroupError.missingGroup
        }
        return addTargetsFromText(group.targets.joined(separator: "\n"))
    }

    func renameTargetGroup(id: UUID, to rawName: String) throws {
        try updateTargetGroups { groups in
            guard let index = groups.firstIndex(where: { $0.id == id }) else {
                throw PingTopTargetGroupError.missingGroup
            }
            groups[index].name = try Self.uniqueTargetGroupName(rawName, in: groups, excluding: id)
        }
    }

    func deleteTargetGroup(id: UUID) throws {
        try updateTargetGroups { groups in
            guard let index = groups.firstIndex(where: { $0.id == id }) else {
                throw PingTopTargetGroupError.missingGroup
            }
            groups.remove(at: index)
        }
    }

    private static func uniqueTargetGroupName(
        _ rawName: String, in groups: [PingTopTargetGroup], excluding id: UUID? = nil
    ) throws -> String {
        guard let name = PingTopTargetGroupStorage.normalizedName(rawName) else {
            throw PingTopTargetGroupError.invalidName
        }
        guard name.utf8.count <= PingTopTargetGroupStorage.maxBytes else {
            throw PingTopTargetGroupError.storageCapacityExceeded
        }
        let nameKey = name.lowercased()
        guard !groups.contains(where: { $0.id != id && $0.name.lowercased() == nameKey }) else {
            throw PingTopTargetGroupError.duplicateName
        }
        return name
    }

    private func updateTargetGroups(
        replacing damagedRevision: PingTopTargetGroupStorage.DamagedRevision? = nil,
        _ edit: (inout [PingTopTargetGroup]) throws -> Void
    ) throws {
        var latest: PingTopTargetGroupStorage.Snapshot?
        defer {
            if let latest { targetGroupSnapshot = latest }
        }

        let groups = try targetGroupStorage.update { snapshot in
            latest = snapshot
            var groups: [PingTopTargetGroup]
            switch snapshot {
            case .groups(let current):
                guard damagedRevision == nil else { throw PingTopTargetGroupError.storageChanged }
                groups = current
            case .unreadable(let revision):
                guard let damagedRevision else { throw PingTopTargetGroupError.unreadableStorage }
                guard damagedRevision == revision else { throw PingTopTargetGroupError.storageChanged }
                groups = []
            }
            try edit(&groups)
            return groups
        }
        latest = .groups(groups)
    }

    // MARK: - Target Management

    private static func summarizeRejectedLine(_ text: String, maxLength: Int = 120) -> String {
        let collapsed = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        guard !collapsed.isEmpty else { return "(空输入)" }
        if collapsed.count > maxLength {
            return String(collapsed.prefix(maxLength)) + "…"
        }
        return collapsed
    }

    @discardableResult
    func addTargetsFromText(_ raw: String) -> (added: Int, rejected: [(line: String, reason: String)]) {
        do {
            let parsed = try CIDRExpander.parseTargetList(raw)
            var rejected = parsed.rejected
            var existingKeys = Set(items.map { $0.targetInput.lowercased() })
            var additions: [HostMonitorItem] = []
            let hasChartSelected = items.contains(where: \.selectedForChart)
            let limit = CIDRExpander.maxExpandedTargets
            let remaining = max(0, limit - items.count)
            let limitReason = "监控列表已达 \(limit) 个目标上限。"
            var reachedLimit = false

            for target in parsed.targets {
                let key = target.lowercased()
                guard existingKeys.insert(key).inserted else { continue }
                guard additions.count < remaining else {
                    reachedLimit = true
                    rejected.append((line: target, reason: limitReason))
                    continue
                }
                nextTokenCounter &+= 1
                let directIP = validIP(target) ? target : nil
                let shouldSelect = !hasChartSelected && additions.count < 4
                var item = HostMonitorItem(
                    targetInput: target,
                    resolvedIP: directIP,
                    selectedForChart: shouldSelect,
                    stats: RollingPingStats(bufferCapacity: bufferCapacity),
                    token: nextTokenCounter
                )
                item.refreshState(globallyPaused: isPausedAll)
                additions.append(item)
            }

            if !additions.isEmpty {
                items.append(contentsOf: additions)
                if abnormalOnly { abnormalOnly = false }
                if !searchQuery.isEmpty { searchQuery = "" }
            }
            lastRejectedInputs = rejected.map { (Self.summarizeRejectedLine($0.line), $0.reason) }
            let addedCount = additions.count
            if reachedLimit {
                statusMessage = "已导入 \(addedCount) 个目标，列表已达 \(limit) 个上限，\(rejected.count) 项未导入。"
            } else if rejected.isEmpty {
                statusMessage = addedCount > 0 ? "已导入 \(addedCount) 个目标。" : "未发现新增目标（已自动去重）。"
            } else {
                statusMessage = "已导入 \(addedCount) 个目标，\(rejected.count) 项未导入。"
            }
            return (addedCount, rejected)
        } catch {
            lastRejectedInputs = [(Self.summarizeRejectedLine(raw), error.localizedDescription)]
            statusMessage = error.localizedDescription
            return (0, lastRejectedInputs)
        }
    }

    @discardableResult
    func importHostsFile(url: URL) throws -> (added: Int, rejected: [(line: String, reason: String)]) {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        if let type = attributes[.type] as? FileAttributeType, type != .typeRegular {
            throw NetValidationError.invalidHostOrIP("仅支持导入常规文本文件")
        }
        if let size = attributes[.size] as? NSNumber, size.intValue > 2 * 1024 * 1024 {
            throw NetValidationError.tooManyTargets(count: size.intValue, max: 2 * 1024 * 1024)
        }
        let content = try String(contentsOf: url, encoding: .utf8)
        return addTargetsFromText(content)
    }

    func startCIDRScan(cidr: String, interface: String? = nil) {
        guard !isScanningCIDR else { return }
        cancelCIDRScan(updateStatus: false)
        let sweepID = UUID()
        activeSweepID = sweepID
        isScanningCIDR = true
        sweepTask = Task { [weak self] in
            guard let self else { return }
            await self.performCIDRScan(sweepID: sweepID, cidr: cidr, interface: interface)
        }
    }

    func scanOnlineWithFping(cidr: String, interface: String? = nil) async {
        guard !isScanningCIDR else { return }
        startCIDRScan(cidr: cidr, interface: interface)
        guard let task = sweepTask else { return }
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelCIDRScan()
            }
        }
    }

    private func performCIDRScan(sweepID: UUID, cidr: String, interface: String?) async {
        defer {
            if self.activeSweepID == sweepID {
                self.activeSweepID = nil
                self.isScanningCIDR = false
                self.sweepTask = nil
                self.sweepHandle = nil
                self.sweepSession?.close()
                self.sweepSession = nil
            }
        }

        do {
            let (prefix, addresses) = try CIDRExpander.parseCIDR(cidr)
            let validInterface = try TargetValidator.validateInterface(interface)
            if let validInterface {
                _ = try TargetValidator.verifyLiveInterface(validInterface)
            }

            var fpingFallbackReason: String?
            if let fpingURL = ToolLocator.find("fping") {
                statusMessage = "正在通过 fping 扫描 \(prefix.text) 在线主机…"
                var args = ["-4", "-a", "-q"]
                if let validInterface {
                    args.append(contentsOf: ["-I", validInterface])
                }
                args.append(contentsOf: ["-g", prefix.text])

                let localHandle = ProcessHandle()
                guard activeSweepID == sweepID, !Task.isCancelled else { throw CancellationError() }
                sweepHandle = localHandle
                defer {
                    localHandle.clear()
                    if self.activeSweepID == sweepID, self.sweepHandle === localHandle {
                        self.sweepHandle = nil
                    }
                }

                do {
                    let result = try await SafeProcessRunner.run(
                        executableURL: fpingURL,
                        arguments: args,
                        timeout: 25.0,
                        handle: localHandle
                    )
                    guard activeSweepID == sweepID, !Task.isCancelled else { throw CancellationError() }
                    // fping exits 0 (all alive) or 1 (some unreachable) under normal .exit termination.
                    if result.terminationReason == .exit && (result.exitCode == 0 || result.exitCode == 1) {
                        let alive = result.stdoutString
                            .components(separatedBy: .newlines)
                            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { validIP($0) }
                        let summary = addTargetsFromText(alive.joined(separator: "\n"))
                        let skipped = summary.rejected.isEmpty ? "" : " \(summary.rejected.count) 项未加入列表。"
                        statusMessage = "fping 扫描 \(prefix.text) 完成：发现 \(alive.count) 台在线主机，新增 \(summary.added) 台。\(skipped)"
                        return
                    } else {
                        let detail = result.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
                        fpingFallbackReason = detail.isEmpty ? "退出码 \(result.exitCode)" : detail
                    }
                } catch ProcessRunnerError.cancelled {
                    guard activeSweepID == sweepID else { return }
                    statusMessage = "网段发现已取消。"
                    return
                } catch is CancellationError {
                    guard activeSweepID == sweepID else { return }
                    statusMessage = "网段发现已取消。"
                    return
                } catch {
                    guard activeSweepID == sweepID, !Task.isCancelled else {
                        if activeSweepID == sweepID { statusMessage = "网段发现已取消。" }
                        return
                    }
                    fpingFallbackReason = error.localizedDescription
                }
            }

            // Fallback to built-in unprivileged ICMP sweep when fping is unavailable or fails.
            guard activeSweepID == sweepID, !Task.isCancelled else { throw CancellationError() }
            if let reason = fpingFallbackReason {
                statusMessage = "fping 不可用（\(Self.summarizeRejectedLine(reason, maxLength: 64))），自动回退内置无特权 ICMP 扫描 \(prefix.text)…"
            } else {
                statusMessage = "未检测到 fping，改用内置无特权 ICMP 扫描 \(prefix.text)…"
            }

            let localSweepSession = try ICMPProberSession(interface: validInterface, maxPacketsPerSecond: 128)
            defer {
                localSweepSession.close()
                if self.activeSweepID == sweepID, self.sweepSession === localSweepSession {
                    self.sweepSession = nil
                }
            }
            guard activeSweepID == sweepID, !Task.isCancelled else { throw CancellationError() }
            sweepSession = localSweepSession

            var aliveIPs: [String] = []
            let chunkSize = 64
            var offset = 0
            var sweepSeq: UInt32 = 1
            while offset < addresses.count {
                guard activeSweepID == sweepID, !Task.isCancelled else { throw CancellationError() }
                let slice = Array(addresses[offset..<min(offset + chunkSize, addresses.count)])
                offset += slice.count

                let batchAlive = await withTaskGroup(of: String?.self) { group in
                    for ip in slice {
                        sweepSeq &+= 1
                        let seq = sweepSeq
                        group.addTask {
                            let outcome = try? await localSweepSession.probe(toIPv4: ip, token: 0x4650494E, probeSeq: seq, timeout: 0.7)
                            if case .reply = outcome { return ip }
                            return nil
                        }
                    }
                    var found: [String] = []
                    for await maybeIP in group {
                        if let ip = maybeIP { found.append(ip) }
                    }
                    return found
                }
                aliveIPs.append(contentsOf: batchAlive)
            }
            guard activeSweepID == sweepID, !Task.isCancelled else { throw CancellationError() }
            let aliveSet = Set(aliveIPs)
            let orderedAlive = addresses.filter { aliveSet.contains($0) }
            let summary = addTargetsFromText(orderedAlive.joined(separator: "\n"))
            let discovery = fpingFallbackReason == nil ? "内置 ICMP 发现" : "fping 受限已回退内置 ICMP 扫描"
            let skipped = summary.rejected.isEmpty ? "" : " \(summary.rejected.count) 项未加入列表。"
            statusMessage = "\(discovery) \(prefix.text) 完成：在线 \(orderedAlive.count) 台，新增 \(summary.added) 台。\(skipped)"
        } catch is CancellationError {
            guard activeSweepID == sweepID else { return }
            statusMessage = "网段发现已取消。"
        } catch {
            guard activeSweepID == sweepID else { return }
            statusMessage = error.localizedDescription
        }
    }

    func cancelCIDRScan() {
        cancelCIDRScan(updateStatus: true)
    }

    private func cancelCIDRScan(updateStatus: Bool) {
        let wasActive = isScanningCIDR || sweepTask != nil
        activeSweepID = nil
        sweepHandle?.cancel()
        sweepHandle = nil
        sweepSession?.close()
        sweepSession = nil
        sweepTask?.cancel()
        sweepTask = nil
        isScanningCIDR = false
        if updateStatus && wasActive {
            statusMessage = "网段发现已取消。"
        }
    }

    func removeItem(id: UUID) {
        items.removeAll { $0.id == id }
        pendingProbeSequences.removeValue(forKey: id)
    }

    func removeAllTargets() {
        stop()
        items.removeAll()
        searchQuery = ""
        abnormalOnly = false
        lastRejectedInputs = []
        statusMessage = "已清空监控列表。"
    }

    func togglePause(id: UUID) {
        guard !isPausedAll, let index = items.firstIndex(where: { $0.id == id }) else { return }
        pendingProbeSequences.removeValue(forKey: id)
        items[index].isPaused.toggle()
        items[index].refreshState()
    }

    func toggleChartSelection(id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].selectedForChart.toggle()
    }

    func clearStats() {
        pendingProbeSequences.removeAll()
        items = items.map { item in
            var cleared = item
            cleared.stats.reset()
            cleared.probeFailure = nil
            cleared.refreshState(globallyPaused: isPausedAll)
            return cleared
        }
        statusMessage = "已清空历史统计。"
    }

    // MARK: - Probe Lifecycle

    func start() {
        if isRunning {
            if isPausedAll {
                isPausedAll = false
                refreshPauseStates()
                statusMessage = "已恢复监控。"
            }
            return
        }

        guard !items.isEmpty else {
            statusMessage = "请先添加至少一个探测目标。"
            return
        }

        do {
            let newSession = try ICMPProberSession(interface: selectedInterface, maxPacketsPerSecond: Self.maxPacketsPerSecond)
            let runID = UUID()
            activeMonitorID = runID
            session = newSession
            isRunning = true
            isPausedAll = false
            statusMessage = selectedInterface.map { "正在通过 \($0) 持续探测…" } ?? "正在持续探测…"

            monitorTask = Task { [weak self] in
                await self?.runMonitorLoop(runID: runID, using: newSession)
            }
        } catch {
            statusMessage = error.localizedDescription
            isRunning = false
        }
    }

    func pauseAll() {
        guard isRunning, !isPausedAll else { return }
        isPausedAll = true
        pendingProbeSequences.removeAll()
        refreshPauseStates()
        statusMessage = "已暂停全部探测。"
    }

    func stop() {
        activeMonitorID = nil
        monitorTask?.cancel()
        monitorTask = nil
        session?.close()
        session = nil
        if isScanningCIDR || sweepTask != nil {
            cancelCIDRScan(updateStatus: false)
        }
        pendingProbeSequences.removeAll()
        isRunning = false
        if isPausedAll {
            isPausedAll = false
            refreshPauseStates()
        }
        statusMessage = "已停止探测。"
    }

    private func refreshPauseStates() {
        items = items.map { item in
            var refreshed = item
            refreshed.refreshState(globallyPaused: isPausedAll)
            return refreshed
        }
    }

    func reserveProbeSequence(for id: UUID) -> UInt32 {
        // The wire sequence stays unique across statistics resets. The chart sequence restarts at one.
        nextProbeSequence &+= 1
        pendingProbeSequences[id] = nextProbeSequence
        return nextProbeSequence
    }

    func applyProbeResults(_ results: [(UUID, UInt32, Result<ICMPProbeOutcome, Error>)], timestamp: Date = Date()) {
        guard !isPausedAll else { return }
        let indexByID = Dictionary(uniqueKeysWithValues: items.enumerated().map { ($0.element.id, $0.offset) })
        var updated = items
        var changed = false
        for (id, sequence, result) in results {
            guard pendingProbeSequences[id] == sequence, let index = indexByID[id],
                  !updated[index].isPaused else { continue }
            pendingProbeSequences.removeValue(forKey: id)
            let failure: String?
            switch result {
            case .success(.unreachable(let code)):
                failure = "ICMP 本地发送失败（errno \(code)，\(String(cString: strerror(code)))）。"
            case .success(let outcome):
                let sampleSequence = updated[index].stats.sent + 1
                updated[index].stats.recordICMPOutcome(outcome, seq: sampleSequence, timestamp: timestamp)
                failure = nil
            case .failure(is CancellationError):
                continue
            case .failure(let error):
                failure = "ICMP 本地探测失败。\(error.localizedDescription)"
            }
            if let failure, updated[index].probeFailure == failure { continue }
            updated[index].probeFailure = failure
            updated[index].refreshState()
            changed = true
        }
        if changed { items = updated }
    }

    private func runMonitorLoop(runID: UUID, using activeSession: ICMPProberSession) async {
        defer {
            activeSession.close()
            if self.activeMonitorID == runID {
                self.activeMonitorID = nil
                self.session = nil
                self.monitorTask = nil
                self.isRunning = false
            }
        }

        struct ProbeJob: Sendable {
            let id: UUID
            let ip: String
            let token: UInt32
            let seq: UInt32
        }

        let batchSize = 64

        while !Task.isCancelled && activeMonitorID == runID {
            let tickStart = DispatchTime.now().uptimeNanoseconds

            if !isPausedAll {
                await resolvePendingHosts(runID: runID)
                guard !Task.isCancelled, activeMonitorID == runID else { break }

                let candidateIDs = items.filter { !$0.isPaused }.map(\.id)
                let timeout = max(0.3, min(probeInterval * 0.9, 2.0))
                var offset = 0

                while offset < candidateIDs.count {
                    guard !Task.isCancelled, activeMonitorID == runID, !isPausedAll else { break }
                    let end = min(offset + batchSize, candidateIDs.count)
                    let batchIDs = candidateIDs[offset..<end]
                    offset = end

                    let currentByID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
                    var jobs: [ProbeJob] = []
                    jobs.reserveCapacity(batchIDs.count)

                    for id in batchIDs {
                        guard let item = currentByID[id], !item.isPaused,
                              let ip = item.resolvedIP, validIP(ip) else { continue }
                        let nextSeq = reserveProbeSequence(for: id)
                        jobs.append(ProbeJob(id: item.id, ip: ip, token: item.token, seq: nextSeq))
                    }

                    guard !jobs.isEmpty else { continue }

                    let results = await withTaskGroup(of: (UUID, UInt32, Result<ICMPProbeOutcome, Error>).self) { group in
                        for job in jobs {
                            group.addTask {
                                do {
                                    let outcome = try await activeSession.probe(
                                        toIPv4: job.ip,
                                        token: job.token,
                                        probeSeq: job.seq,
                                        timeout: timeout
                                    )
                                    return (job.id, job.seq, .success(outcome))
                                } catch {
                                    return (job.id, job.seq, .failure(error))
                                }
                            }
                        }
                        var collected: [(UUID, UInt32, Result<ICMPProbeOutcome, Error>)] = []
                        collected.reserveCapacity(jobs.count)
                        for await entry in group {
                            collected.append(entry)
                        }
                        return collected
                    }

                    guard !Task.isCancelled, activeMonitorID == runID else { break }
                    applyProbeResults(results)
                }
            }

            guard !Task.isCancelled, activeMonitorID == runID else { break }
            let elapsedSeconds = Double(DispatchTime.now().uptimeNanoseconds - tickStart) / 1_000_000_000.0
            let sleepSeconds = max(0.05, probeInterval - elapsedSeconds)
            try? await Task.sleep(nanoseconds: UInt64(sleepSeconds * 1_000_000_000))
        }
    }

    private func resolvePendingHosts(runID: UUID) async {
        let unresolved = items.filter { !$0.isPaused && $0.resolvedIP == nil && $0.resolveFailure == nil }
        guard !unresolved.isEmpty else { return }

        let resolvedPairs = await Task.detached(priority: .utility) {
            unresolved.map { item -> (UUID, String?, String?) in
                do {
                    let ip = try TargetValidator.resolveIPv4(item.targetInput)
                    return (item.id, ip, nil)
                } catch {
                    return (item.id, nil, error.localizedDescription)
                }
            }
        }.value

        guard !Task.isCancelled, activeMonitorID == runID else { return }
        let indexByID = Dictionary(uniqueKeysWithValues: items.enumerated().map { ($0.element.id, $0.offset) })
        for (id, ip, err) in resolvedPairs {
            guard let index = indexByID[id], items.indices.contains(index) else { continue }
            items[index].resolvedIP = ip
            items[index].resolveFailure = err
            items[index].refreshState(globallyPaused: isPausedAll)
        }
    }

    // MARK: - Preview Fixture

    static func sampleFixture() -> PingTopStore {
        let store = PingTopStore()
        store.selectedInterface = "en8"
        store.probeInterval = 1.0
        store.bufferCapacity = 120
        store.statusMessage = "样例快照 · 共监控 4 个目标"

        let gw = HostMonitorItem(
            targetInput: "192.168.10.1",
            resolvedIP: "192.168.10.1",
            selectedForChart: true,
            stats: RollingPingStats(rtts: [1.2, 1.1, 1.3, 1.0, 1.4, 1.2, 1.1, 1.3, 1.2, 1.1]),
            token: 1001
        )
        let core = HostMonitorItem(
            targetInput: "core-sw-01.lab",
            resolvedIP: "10.20.0.1",
            selectedForChart: true,
            stats: RollingPingStats(rtts: [3.4, 3.8, 4.1, 3.5, 4.9, 3.6, 3.9, 4.2, 3.7, 3.5]),
            token: 1002
        )
        let ap = HostMonitorItem(
            targetInput: "10.20.8.55",
            resolvedIP: "10.20.8.55",
            selectedForChart: true,
            stats: RollingPingStats(rtts: [14.2, nil, 18.6, 42.1, nil, 22.3, 19.8, 16.5, nil, 24.0]),
            token: 1003
        )
        let down = HostMonitorItem(
            targetInput: "10.20.99.200",
            resolvedIP: "10.20.99.200",
            selectedForChart: false,
            stats: RollingPingStats(rtts: [nil, nil, nil, nil, nil, nil, nil, nil, nil, nil]),
            token: 1004
        )
        store.items = [gw, core, ap, down]
        return store
    }
}
