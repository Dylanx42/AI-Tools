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

enum PingOverviewMetric: String, CaseIterable {
    case latest = "最近"
    case average = "平均"
    case loss = "丢包率"

    func value(_ stats: RollingPingStats, previous: Bool = false) -> Double? {
        let sent = stats.sent - (previous ? 1 : 0)
        guard sent > 0 else { return nil }
        let received = stats.received - (previous && stats.lastMs != nil ? 1 : 0)
        switch self {
        case .latest:
            return previous ? stats.samples.dropLast().last?.rttMs : stats.lastMs
        case .average:
            guard let average = stats.avgMs, received > 0 else { return nil }
            return previous ? max(0, (average * Double(stats.received) - (stats.lastMs ?? 0)) / Double(received)) : average
        case .loss:
            return Double(sent - received) * 100 / Double(sent)
        }
    }
}

enum PingScopeSource: Equatable {
    case checked
    case group(UUID)
    case subnet(String)
    case checklist
}

struct PingSubnet: Identifiable {
    let id: String
    let members: Set<UUID>
}

enum PingResultFilter: String, CaseIterable, Sendable {
    case all = "全部"
    case online = "只看连通"
    case clean = "零丢包"
    case review = "待复核"
    case abnormal = "只看异常"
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

enum PingChartMode: String, CaseIterable {
    case trend, distribution, comparison
}

struct PingLatencyQuantiles {
    let p50: Double?
    let p95: Double?
    let p99: Double?

    init(_ values: [Double]) {
        let sorted = values.sorted()
        func percentile(_ fraction: Double) -> Double? {
            guard !sorted.isEmpty else { return nil }
            let position = fraction * Double(sorted.count - 1)
            let low = Int(position)
            let high = min(low + 1, sorted.count - 1)
            return sorted[low] + (sorted[high] - sorted[low]) * (position - Double(low))
        }
        p50 = percentile(0.50)
        p95 = percentile(0.95)
        p99 = percentile(0.99)
    }
}

enum PingLatencyBucket: String, CaseIterable {
    case under10 = "<10 ms"
    case under30 = "10–30 ms"
    case through80 = "30–80 ms"
    case over80 = ">80 ms"
    case timeout = "无响应"
    case unmeasured = "无采样"

    init(stats: RollingPingStats) {
        switch stats.lastMs {
        case let value? where value < 10: self = .under10
        case let value? where value < 30: self = .under30
        case let value? where value <= 80: self = .through80
        case .some: self = .over80
        case .none: self = stats.sent > 0 ? .timeout : .unmeasured
        }
    }
}

struct PingSubnetHealth: Identifiable {
    let subnet: PingSubnet
    let alive: Int
    let abnormal: Int
    let mean: Double?
    let p95: Double?

    var id: String { subnet.id }
    var total: Int { subnet.members.count }
}

struct PingChartDistribution {
    let quantiles: PingLatencyQuantiles
    let counts: [PingLatencyBucket: Int]
    let subnets: [PingSubnetHealth]

    init(items: [HostMonitorItem]) {
        struct SubnetStats {
            var members: Set<UUID> = []
            var alive = 0
            var abnormal = 0
            var latencies: [Double] = []
        }
        var allLatencies: [Double] = []
        var counts: [PingLatencyBucket: Int] = [:]
        var subnetStats: [String: SubnetStats] = [:]
        for item in items {
            counts[PingLatencyBucket(stats: item.stats), default: 0] += 1
            if let rtt = item.stats.lastMs { allLatencies.append(rtt) }
            guard let subnet = item.subnetID else { continue }
            subnetStats[subnet, default: SubnetStats()].members.insert(item.id)
            if item.state == .alive { subnetStats[subnet, default: SubnetStats()].alive += 1 }
            if item.state.isAbnormal { subnetStats[subnet, default: SubnetStats()].abnormal += 1 }
            if let rtt = item.stats.lastMs { subnetStats[subnet, default: SubnetStats()].latencies.append(rtt) }
        }
        quantiles = PingLatencyQuantiles(allLatencies)
        self.counts = counts
        subnets = subnetStats.map { id, stats in
            let mean = stats.latencies.isEmpty ? nil : stats.latencies.reduce(0, +) / Double(stats.latencies.count)
            return PingSubnetHealth(subnet: PingSubnet(id: id, members: stats.members), alive: stats.alive,
                                    abnormal: stats.abnormal, mean: mean, p95: PingLatencyQuantiles(stats.latencies).p95)
        }.sorted { $0.id.compare($1.id, options: .numeric) == .orderedAscending }
    }
}

private extension HostMonitorItem {
    var subnetID: String? {
        guard let address = resolvedIP, let dot = address.lastIndex(of: ".") else { return nil }
        return String(address[...dot]) + "0/24"
    }
}

// 普通启动只读组信息。正式版和 Beta 可显式指定组，独立试用版始终从空列表开始。
@MainActor
func preparePingTopLaunch(store: PingTopStore, localTrial: Bool, arguments: [String]) -> WorkbenchTab {
    do {
        if !localTrial, arguments.count == 3, arguments[1] == "--ping-group" {
            try store.openSavedGroup(named: arguments[2])
        } else {
            try store.refreshTargetGroups()
        }
    } catch { store.statusMessage = error.localizedDescription }
    return .pingTop
}

@MainActor
final class PingTopStore: ObservableObject {
    static let maxPacketsPerSecond = 100
    @Published private(set) var items: [HostMonitorItem] = [] {
        // @Published sends before storing the new value. Synchronous readers can still cache the old snapshot.
        didSet {
            cachedSummary = nil
            invalidateScope()
        }
    }
    @Published private var targetGroupSnapshot: PingTopTargetGroupStorage.Snapshot = .groups([])
    @Published var isRunning: Bool = false
    @Published private(set) var isPausedAll: Bool = false
    @Published var isScanningCIDR: Bool = false
    @Published var probeInterval: TimeInterval = 1.0
    @Published var bufferCapacity: Int = 120 {
        didSet {
            let clamped = max(10, bufferCapacity)
            if bufferCapacity != clamped { bufferCapacity = clamped }
            guard let first = items.first, first.stats.bufferCapacity != clamped else { return }
            var updated = items
            for index in updated.indices {
                updated[index].stats.updateCapacity(clamped)
            }
            items = updated
        }
    }
    @Published var selectedInterface: String? = nil
    @Published var showChart = false
    @Published private var chartModeOverride: PingChartMode?
    @Published var sortColumn: PingSortColumn = .inputOrder {
        didSet { cachedSortedItems = nil }
    }
    @Published var sortAscending: Bool = true {
        didSet { cachedSortedItems = nil }
    }
    @Published var searchQuery: String = "" {
        didSet {
            invalidateScope()
            if searchQuery != oldValue { resetChartMode() }
        }
    }
    @Published private var range: (source: PingScopeSource, ids: Set<UUID>)? {
        didSet {
            invalidateScope()
            if range?.source != oldValue?.source || range?.ids != oldValue?.ids { resetChartMode() }
        }
    }
    var scopeSource: PingScopeSource? { range?.source }
    var scopedIDs: Set<UUID>? {
        get { range?.ids }
        set { range = newValue.map { (.checklist, $0) } }
    }
    @Published var resultFilter: PingResultFilter = .all {
        didSet { cachedSortedItems = nil }
    }
    @Published private var baseline: Baseline? {
        didSet { invalidateScope() }
    }
    @Published var statusMessage: String = "就绪"
    @Published var lastRejectedInputs: [(line: String, reason: String)] = []

    var abnormalOnly: Bool {
        get { resultFilter == .abnormal }
        set {
            guard newValue != abnormalOnly else { return }
            resultFilter = newValue ? .abnormal : .all
        }
    }

    private struct Boundary {
        let sent: Int
        let received: Int
        let latest: Double?
        let mean: Double?

        init(_ stats: RollingPingStats) {
            sent = stats.sent
            received = stats.received
            latest = stats.lastMs
            mean = stats.avgMs
        }
    }

    private struct Baseline {
        let date: Date
        let uptime: UInt64
        var counts: [UUID: Boundary]
    }

    private struct Summary {
        var alive = 0
        var abnormal = 0
        var paused = 0
        var pending = 0
        var sent = 0
        var received = 0
        var checked: [HostMonitorItem] = []
        var sumRTT = 0.0
    }

    private struct ScopedTargets {
        let items: [HostMonitorItem]
        let indices: [PingResultFilter: [Int]]
        let counts: [PingResultFilter: Int]
    }

    private var cachedSummary: Summary?
    private var cachedScope: ScopedTargets?
    private var cachedSortedItems: [HostMonitorItem]?
    private var cachedSubnets: [PingSubnet]?
    // Item IDs and import positions only change when targets are appended or removed.
    private(set) var membershipRevision: UInt64 = 0
    private var indexByID: [UUID: Int] = [:]
    private var cachedHostOrder: (ascending: Bool, indices: [Int])?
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
    private var pendingProbeSequences: [UUID: (seq: UInt32, reserved: UInt64, cancellation: ICMPProberSession.ProbeCancellationState)] = [:]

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
    var aliveCount: Int { summary.alive }
    var abnormalCount: Int { summary.abnormal }
    var pausedCount: Int { summary.paused }
    var unmeasuredCount: Int { summary.pending }
    var totalSent: Int { summary.sent }
    var totalReceived: Int { summary.received }
    var checkedItems: [HostMonitorItem] { summary.checked }
    var overallAverage: Double? { totalReceived == 0 ? nil : summary.sumRTT / Double(totalReceived) }

    var overallLossPercent: Double {
        let current = summary
        guard current.sent > 0 else { return 0.0 }
        return Double(current.sent - current.received) * 100.0 / Double(current.sent)
    }

    private var summary: Summary {
        if let cachedSummary { return cachedSummary }
        var current = Summary()
        for item in items {
            switch item.state {
            case .alive: current.alive += 1
            case .paused: current.paused += 1
            case .pending: current.pending += 1
            case .degraded, .unreachable, .resolveError, .probeError: current.abnormal += 1
            }
            current.sent += item.stats.sent
            current.received += item.stats.received
            current.sumRTT += (item.stats.avgMs ?? 0) * Double(item.stats.received)
            if item.selectedForChart { current.checked.append(item) }
        }
        cachedSummary = current
        return current
    }

    // MARK: - Result Scope, Baseline and Sorting

    var baselineDate: Date? { baseline?.date }

    func markBaseline() {
        let (date, now) = session?.sampleBoundary() ?? (Date(), DispatchTime.now().uptimeNanoseconds)
        let counts = Dictionary(uniqueKeysWithValues: items.lazy.map {
            ($0.id, Boundary($0.stats))
        })
        baseline = Baseline(date: date, uptime: now, counts: counts)
    }

    func removeBaseline() {
        if baseline != nil { baseline = nil }
    }

    func intervalCounts(for item: HostMonitorItem) -> (sent: Int, received: Int)? {
        let sent = item.stats.sent
        let received = item.stats.received
        guard let baseline else { return (sent, received) }
        guard let start = baseline.counts[item.id], sent >= start.sent, received >= start.received,
              sent - start.sent >= received - start.received else { return nil }
        return (sent - start.sent, received - start.received)
    }

    func baselineValue(for item: HostMonitorItem, metric: PingOverviewMetric) -> Double? {
        guard let point = baseline?.counts[item.id], point.sent > 0 else { return nil }
        switch metric {
        case .latest: return point.latest
        case .average: return point.mean
        case .loss: return Double(point.sent - point.received) * 100 / Double(point.sent)
        }
    }

    func resetFilters() {
        if !searchQuery.isEmpty { searchQuery = "" }
        if scopedIDs != nil { scopedIDs = nil }
        if resultFilter != .all { resultFilter = .all }
    }

    func matches(_ item: HostMonitorItem, filter: PingResultFilter) -> Bool {
        switch filter {
        case .all: return true
        case .online: return isOnline(item)
        case .clean: return isOnline(item) && hasZeroLoss(item)
        case .review: return !matches(item, filter: .clean)
        case .abnormal: return item.state.isAbnormal
        }
    }

    private func isOnline(_ item: HostMonitorItem) -> Bool {
        (item.state == .alive || item.state == .degraded) && item.stats.lastMs != nil
    }

    private func hasZeroLoss(_ item: HostMonitorItem) -> Bool {
        guard let counts = intervalCounts(for: item) else { return false }
        return counts.sent > 0 && counts.sent == counts.received
    }

    private var normalizedQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    var scopedItems: [HostMonitorItem] {
        if scopedIDs == nil && normalizedQuery.isEmpty { return items }
        return scope.items
    }

    var chartMode: PingChartMode {
        get {
            let items = scopedItems
            if items.count <= 12 { return chartModeOverride == .comparison ? .comparison : .trend }
            if let chartModeOverride { return chartModeOverride }
            let checked = items.lazy.filter(\.selectedForChart).prefix(9).count
            return (1...8).contains(checked) ? .trend : .distribution
        }
        set { chartModeOverride = newValue }
    }

    private func resetChartMode() {
        if chartModeOverride != nil { chartModeOverride = nil }
    }

    var chartItems: [HostMonitorItem] {
        let items = scopedItems
        let checked = Array(items.lazy.filter(\.selectedForChart).prefix(8))
        if !checked.isEmpty { return checked }
        if items.count <= 12 {
            return Array(items.lazy.filter { !$0.stats.samples.isEmpty }.prefix(8))
        }

        // Keep only the five best candidates while scanning the scope in import order.
        typealias Rank = (abnormal: Bool, loss: Double, latency: Double)
        var ranked: [(item: HostMonitorItem, rank: Rank)] = []
        for item in items where !item.stats.samples.isEmpty {
            let recent = item.stats.samples.suffix(10)
            let recentLoss = Double(recent.filter { $0.rttMs == nil }.count) * 100 / Double(recent.count)
            let rank: Rank = (item.state.isAbnormal, max(item.stats.lossPercent, recentLoss),
                              item.stats.lastMs ?? item.stats.avgMs ?? 0)
            let index = ranked.firstIndex { other in
                if rank.abnormal != other.rank.abnormal { return rank.abnormal }
                if rank.loss != other.rank.loss { return rank.loss > other.rank.loss }
                return rank.latency > other.rank.latency
            } ?? ranked.endIndex
            if index < 5 {
                ranked.insert((item, rank), at: index)
                if ranked.count > 5 { ranked.removeLast() }
            }
        }
        return ranked.map(\.item)
    }

    var filterCounts: [PingResultFilter: Int] { scope.counts }

    private var scope: ScopedTargets {
        if let cachedScope { return cachedScope }
        let query = normalizedQuery
        let ids = scopedIDs
        var all: [Int] = []
        var online: [Int] = []
        var clean: [Int] = []
        var review: [Int] = []
        var abnormal: [Int] = []
        for (index, item) in items.enumerated() {
            guard ids?.contains(item.id) != false,
                  query.isEmpty || item.targetInput.lowercased().contains(query) ||
                  item.resolvedIP?.lowercased().contains(query) == true ||
                  item.state.label.contains(query) else { continue }
            all.append(index)
            let connected = isOnline(item)
            if connected { online.append(index) }
            if connected && hasZeroLoss(item) {
                clean.append(index)
            } else {
                review.append(index)
            }
            if item.state.isAbnormal { abnormal.append(index) }
        }
        let indices: [PingResultFilter: [Int]] = [
            .all: all, .online: online, .clean: clean, .review: review, .abnormal: abnormal
        ]
        let snapshot = ScopedTargets(
            items: all.count == items.count ? items : all.map { items[$0] },
            indices: indices, counts: indices.mapValues(\.count)
        )
        cachedScope = snapshot
        return snapshot
    }

    private func invalidateScope() {
        cachedScope = nil
        cachedSortedItems = nil
    }

    var filteredAndSortedItems: [HostMonitorItem] {
        if let cachedSortedItems { return cachedSortedItems }
        let sorted = makeSortedItems()
        cachedSortedItems = sorted
        return sorted
    }

    private func makeSortedItems() -> [HostMonitorItem] {
        if sortColumn == .host {
            if resultFilter == .all && scopedIDs == nil && normalizedQuery.isEmpty {
                return hostOrder(ascending: sortAscending).map { items[$0] }
            }
            let matching = scope.indices[resultFilter, default: []]
            guard !matching.isEmpty else { return [] }
            let ordered = hostOrder(ascending: sortAscending)
            if matching.count == items.count { return ordered.map { items[$0] } }
            var included = Array(repeating: false, count: items.count)
            for index in matching { included[index] = true }
            return ordered.compactMap { included[$0] ? items[$0] : nil }
        }

        let filtered = resultFilter == .all ? scopedItems : scope.indices[resultFilter, default: []].map { items[$0] }
        let column = sortColumn
        if column == .inputOrder {
            return sortAscending ? filtered : Array(filtered.reversed())
        }

        let asc = sortAscending
        return filtered.sorted { lhs, rhs in
            switch column {
            case .inputOrder, .host:
                return false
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

    private func hostOrder(ascending: Bool) -> [Int] {
        if let cachedHostOrder, cachedHostOrder.ascending == ascending { return cachedHostOrder.indices }
        var addresses: [UInt32] = []
        for item in items {
            guard let address = Prefix.number(item.targetInput) else { break }
            addresses.append(address)
        }
        let ordered: [Int]
        if addresses.count == items.count {
            ordered = items.indices.sorted { lhs, rhs in
                ascending ? addresses[lhs] < addresses[rhs] : addresses[lhs] > addresses[rhs]
            }
        } else {
            let direction: ComparisonResult = ascending ? .orderedAscending : .orderedDescending
            ordered = items.indices.sorted { lhs, rhs in
                items[lhs].targetInput.localizedStandardCompare(items[rhs].targetInput) == direction
            }
        }
        cachedHostOrder = (ascending, ordered)
        return ordered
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
        hasActiveProbes ? .activeMonitor : nil
    }

    var hasActiveProbes: Bool { (isRunning && !isPausedAll) || isScanningCIDR }

    var subnets: [PingSubnet] {
        if let cachedSubnets { return cachedSubnets }
        var members: [String: Set<UUID>] = [:]
        for item in items {
            guard let subnet = item.subnetID else { continue }
            members[subnet, default: []].insert(item.id)
        }
        let result = members.map { PingSubnet(id: $0.key, members: $0.value) }.sorted {
            $0.id.compare($1.id, options: .numeric) == .orderedAscending
        }
        cachedSubnets = result
        return result
    }

    func selectSubnet(_ subnet: PingSubnet) {
        range = (.subnet(subnet.id), subnet.members)
    }

    func selectChecked() {
        range = (.checked, Set(checkedItems.map(\.id)))
    }

    // Explicit group navigation is the only scope action that may append targets.
    @discardableResult
    func selectTargetGroup(_ group: PingTopTargetGroup) throws -> String? {
        let names = Set(group.targets.map { $0.lowercased() })
        func existingIDs() -> Set<UUID> {
            Set(items.lazy.filter { names.contains($0.targetInput.lowercased()) }.map(\.id))
        }
        var ids = existingIDs()
        if ids.count < names.count && !hasActiveProbes {
            try loadTargetGroup(id: group.id)
            ids = existingIDs()
        }
        range = (.group(group.id), ids)
        guard ids.count < names.count else { return nil }
        let reason = isScanningCIDR ? "停止发现后可载入整组" : hasActiveProbes ? "暂停后可载入整组" : "请检查未导入的目标"
        return "当前仅显示列表内已有的 \(ids.count)/\(names.count) 台，\(reason)"
    }

    func refreshTargetGroups() throws {
        targetGroupSnapshot = try targetGroupStorage.read()
    }

    func saveTargetGroup(named rawName: String, replacing damagedRevision: PingTopTargetGroupStorage.DamagedRevision? = nil) throws {
        try saveTargetGroup(named: rawName, targets: items.map(\.targetInput), replacing: damagedRevision)
    }

    func saveTargetGroup(named rawName: String, items: [HostMonitorItem]) throws {
        var seen = Set<String>()
        var targets: [String] = []
        for item in items {
            let target = try TargetValidator.validateHostOrIP(item.targetInput)
            if seen.insert(target.lowercased()).inserted { targets.append(target) }
        }
        try saveTargetGroup(named: rawName, targets: targets)
    }

    private func saveTargetGroup(
        named rawName: String, targets: [String], replacing damagedRevision: PingTopTargetGroupStorage.DamagedRevision? = nil
    ) throws {
        guard !targets.isEmpty else { throw PingTopTargetGroupError.emptyTargets }
        let limit = CIDRExpander.maxExpandedTargets
        guard targets.count <= limit else {
            throw NetValidationError.tooManyTargets(count: targets.count, max: limit)
        }
        try updateTargetGroups(replacing: damagedRevision) { groups in
            let name = try Self.uniqueTargetGroupName(rawName, in: groups)
            groups.append(PingTopTargetGroup(id: UUID(), name: name, targets: targets))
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

    // Startup only. Resolve a local name without accepting host data, file paths or a start action.
    func openSavedGroup(named name: String) throws {
        guard !isRunning, items.isEmpty else { throw PingTopTargetGroupError.activeMonitor }
        try refreshTargetGroups()
        if damagedTargetGroupRevision != nil { throw PingTopTargetGroupError.unreadableStorage }
        guard let group = targetGroups.first(where: { $0.name == name }) else {
            throw PingTopTargetGroupError.missingGroup
        }
        _ = try loadTargetGroup(id: group.id)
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
        if scopeSource == .group(id) { scopedIDs = nil }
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

    // Sample-only updates keep these indices and the natural host order valid.
    private func replaceTargets(_ updated: [HostMonitorItem]) {
        let previousSmall = scopedItems.count <= 12
        membershipRevision &+= 1
        cachedSubnets = nil
        items = updated
        indexByID = Dictionary(uniqueKeysWithValues: updated.indices.lazy.map { (updated[$0].id, $0) })
        cachedHostOrder = nil
        if updated.isEmpty && showChart { showChart = false }
        if updated.isEmpty || previousSmall != (scopedItems.count <= 12) { resetChartMode() }
    }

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
                var item = HostMonitorItem(
                    targetInput: target,
                    resolvedIP: directIP,
                    stats: RollingPingStats(bufferCapacity: bufferCapacity),
                    token: nextTokenCounter
                )
                item.refreshState(globallyPaused: isPausedAll)
                additions.append(item)
            }

            if !additions.isEmpty {
                replaceTargets(items + additions)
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
        guard let index = indexByID[id] else { return }
        pendingProbeSequences.removeValue(forKey: id)?.cancellation.cancel()
        var updated = items
        updated.remove(at: index)
        replaceTargets(updated)
        if range?.ids.contains(id) == true { range?.ids.remove(id) }
        if baseline?.counts[id] != nil { baseline?.counts.removeValue(forKey: id) }
    }

    func removeAllTargets() {
        stop()
        replaceTargets([])
        resetFilters()
        removeBaseline()
        lastRejectedInputs = []
        statusMessage = "已清空监控列表。"
    }

    func togglePause(id: UUID) {
        guard !isPausedAll, let index = indexByID[id] else { return }
        pendingProbeSequences.removeValue(forKey: id)?.cancellation.cancel()
        var item = items[index]
        item.isPaused.toggle()
        item.refreshState()
        items[index] = item
    }

    func toggleChartSelection(id: UUID) {
        guard let index = indexByID[id] else { return }
        items[index].selectedForChart.toggle()
        resetChartMode()
        if scopeSource == .checked { selectChecked() }
    }

    func clearStats() {
        cancelPendingProbes()
        if let baseline, !baseline.counts.isEmpty {
            self.baseline = Baseline(date: baseline.date, uptime: baseline.uptime, counts: [:])
        }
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
        cancelPendingProbes()
        isPausedAll = true
        refreshPauseStates()
        statusMessage = "已暂停全部探测。"
    }

    func stop() {
        activeMonitorID = nil
        cancelPendingProbes()
        monitorTask?.cancel()
        monitorTask = nil
        session?.close()
        session = nil
        if isScanningCIDR || sweepTask != nil {
            cancelCIDRScan(updateStatus: false)
        }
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

    private func cancelPendingProbes() {
        for pending in pendingProbeSequences.values { pending.cancellation.cancel() }
        pendingProbeSequences.removeAll()
    }

    func reserveProbeSequence(for id: UUID, cancellation: ICMPProberSession.ProbeCancellationState = .init()) -> UInt32 {
        // The wire sequence stays unique across statistics resets. The chart sequence restarts at one.
        nextProbeSequence &+= 1
        pendingProbeSequences[id]?.cancellation.cancel()
        pendingProbeSequences[id] = (nextProbeSequence, DispatchTime.now().uptimeNanoseconds, cancellation)
        return nextProbeSequence
    }

    func applyProbeResults(_ results: [(UUID, UInt32, Result<ICMPProbeOutcome, Error>)], timestamp: Date = Date(),
                           sentTimes: [UUID: UInt64] = [:]) {
        guard !isPausedAll else { return }
        var updated = items
        var changed = false
        for (id, sequence, result) in results {
            guard let pending = pendingProbeSequences[id], pending.seq == sequence else { continue }
            pendingProbeSequences.removeValue(forKey: id)
            guard let index = indexByID[id], !updated[index].isPaused else { continue }
            let failure: String?
            switch result {
            case .success(.unreachable(let code)):
                failure = "ICMP 本地发送失败（errno \(code)，\(String(cString: strerror(code)))）。"
            case .success(let outcome):
                let sampleSequence = updated[index].stats.sent + 1
                updated[index].stats.recordICMPOutcome(outcome, seq: sampleSequence, timestamp: timestamp)
                // A batch may finish after an operator marks a baseline. Count pre-marker
                // packets in the lifetime totals only. At most one sequence per ID is current.
                if let start = baseline?.uptime, (sentTimes[id] ?? pending.reserved) < start,
                   baseline?.counts[id] != nil {
                    baseline?.counts[id] = Boundary(updated[index].stats)
                }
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
                self.cancelPendingProbes()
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
            let cancellation: ICMPProberSession.ProbeCancellationState
        }

        let batchSize = 64

        while !Task.isCancelled && activeMonitorID == runID {
            let tickStart = DispatchTime.now().uptimeNanoseconds

            if !isPausedAll {
                await resolvePendingHosts(runID: runID)
                guard !Task.isCancelled, activeMonitorID == runID else { break }

                let candidateIDs = items.compactMap { $0.isPaused ? nil : $0.id }
                let timeout = max(0.3, min(probeInterval * 0.9, 2.0))
                var offset = 0

                while offset < candidateIDs.count {
                    guard !Task.isCancelled, activeMonitorID == runID, !isPausedAll else { break }
                    let end = min(offset + batchSize, candidateIDs.count)
                    let batchIDs = candidateIDs[offset..<end]
                    offset = end

                    var jobs: [ProbeJob] = []
                    jobs.reserveCapacity(batchIDs.count)

                    for id in batchIDs {
                        guard let index = indexByID[id] else { continue }
                        let item = items[index]
                        guard !item.isPaused, let ip = item.resolvedIP, validIP(ip) else { continue }
                        let cancellation = ICMPProberSession.ProbeCancellationState()
                        let nextSeq = reserveProbeSequence(for: id, cancellation: cancellation)
                        jobs.append(ProbeJob(id: item.id, ip: ip, token: item.token, seq: nextSeq, cancellation: cancellation))
                    }

                    guard !jobs.isEmpty else { continue }

                    let results = await withTaskGroup(of: (UUID, UInt32, Result<ICMPProbeOutcome, Error>, UInt64?).self) { group in
                        for job in jobs {
                            group.addTask {
                                do {
                                    let sample = try await activeSession.timedProbe(
                                        toIPv4: job.ip,
                                        token: job.token,
                                        probeSeq: job.seq,
                                        timeout: timeout,
                                        cancelState: job.cancellation
                                    )
                                    return (job.id, job.seq, .success(sample.outcome), sample.sentAt)
                                } catch {
                                    return (job.id, job.seq, .failure(error), nil)
                                }
                            }
                        }
                        var collected: [(UUID, UInt32, Result<ICMPProbeOutcome, Error>, UInt64?)] = []
                        collected.reserveCapacity(jobs.count)
                        for await entry in group {
                            collected.append(entry)
                        }
                        return collected
                    }

                    guard !Task.isCancelled, activeMonitorID == runID else { break }
                    var sentTimes: [UUID: UInt64] = [:]
                    for (id, _, _, time) in results { sentTimes[id] = time }
                    applyProbeResults(results.map { ($0.0, $0.1, $0.2) }, sentTimes: sentTimes)
                }
            }

            guard !Task.isCancelled, activeMonitorID == runID else { break }
            let elapsedSeconds = Double(DispatchTime.now().uptimeNanoseconds - tickStart) / 1_000_000_000.0
            let sleepSeconds = max(0.05, probeInterval - elapsedSeconds)
            try? await Task.sleep(nanoseconds: UInt64(sleepSeconds * 1_000_000_000))
        }
    }

    private func resolvePendingHosts(runID: UUID) async {
        let unresolved = items.compactMap { item -> (UUID, String)? in
            guard !item.isPaused, item.resolvedIP == nil, item.resolveFailure == nil else { return nil }
            return (item.id, item.targetInput)
        }
        guard !unresolved.isEmpty else { return }

        let resolvedPairs = await Task.detached(priority: .utility) {
            unresolved.map { id, target -> (UUID, String?, String?) in
                do {
                    let ip = try TargetValidator.resolveIPv4(target)
                    return (id, ip, nil)
                } catch {
                    return (id, nil, error.localizedDescription)
                }
            }
        }.value

        guard !Task.isCancelled, activeMonitorID == runID else { return }
        var updated = items
        var changed = false
        for (id, ip, err) in resolvedPairs {
            guard let index = indexByID[id] else { continue }
            updated[index].resolvedIP = ip
            updated[index].resolveFailure = err
            updated[index].refreshState(globallyPaused: isPausedAll)
            changed = true
        }
        if changed {
            membershipRevision &+= 1
            cachedSubnets = nil
            items = updated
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
        store.replaceTargets([gw, core, ap, down])
        return store
    }
}
