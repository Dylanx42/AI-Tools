import Combine
import Darwin
import Foundation

struct TracerouteHop: Equatable, Sendable {
    let hop: Int
    let ip: String?
    let hostname: String?
    let rttMs: Double?
}

enum TracerouteParser {
    static func parse(_ output: String) -> [TracerouteHop] {
        var hopsByNumber: [Int: TracerouteHop] = [:]
        let lines = output.components(separatedBy: .newlines)

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let tokens = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard let first = tokens.first, let hopNumber = Int(first), hopNumber >= 1, hopNumber <= 64 else {
                continue
            }

            let rest = Array(tokens.dropFirst())
            guard !rest.isEmpty else { continue }
            if rest.allSatisfy({ $0 == "*" }) {
                if hopsByNumber[hopNumber] == nil {
                    hopsByNumber[hopNumber] = TracerouteHop(hop: hopNumber, ip: nil, hostname: nil, rttMs: nil)
                }
                continue
            }

            var foundIP: String?
            var foundHostname: String?
            var foundRTT: Double?

            for idx in rest.indices {
                let tok = rest[idx]
                if tok == "*" { continue }
                if tok.hasPrefix("("), tok.hasSuffix(")") {
                    let inner = String(tok.dropFirst().dropLast())
                    if validIP(inner), foundIP == nil {
                        foundIP = inner
                        if idx > 0 {
                            let prev = rest[idx - 1]
                            if prev != "*", !validIP(prev), Double(prev) == nil {
                                foundHostname = prev
                            }
                        }
                    }
                } else if validIP(tok), foundIP == nil {
                    foundIP = tok
                } else if tok == "ms", idx > 0, foundRTT == nil, let rtt = Double(rest[idx - 1]) {
                    foundRTT = rtt
                }
            }

            let parsed = TracerouteHop(hop: hopNumber, ip: foundIP, hostname: foundHostname, rttMs: foundRTT)
            if let existing = hopsByNumber[hopNumber] {
                if existing.ip == nil && parsed.ip != nil {
                    hopsByNumber[hopNumber] = parsed
                }
            } else {
                hopsByNumber[hopNumber] = parsed
            }
        }

        return hopsByNumber.keys.sorted().compactMap { hopsByNumber[$0] }
    }
}

struct MTRHopItem: Identifiable, Equatable, Codable, Sendable {
    var id: Int { hop }
    let hop: Int
    var ip: String?
    var hostname: String?
    var isTarget: Bool
    var stats: RollingPingStats

    struct ReportedRTT: Equatable, Codable, Sendable {
        let last: Double?
        let best: Double?
        let average: Double?
        let worst: Double?
        let standardDeviation: Double?
    }

    var reportedRTT: ReportedRTT?
    var lastMs: Double? { reportedRTT.map { $0.last } ?? stats.lastMs }
    var minMs: Double? { reportedRTT.map { $0.best } ?? stats.minMs }
    var avgMs: Double? { reportedRTT.map { $0.average } ?? stats.avgMs }
    var maxMs: Double? { reportedRTT.map { $0.worst } ?? stats.maxMs }
    var stdDevMs: Double? { reportedRTT.map { $0.standardDeviation } ?? stats.stdDevMs }

    var sampledLossPercent: Double? {
        guard ip != nil, stats.sent > 0 else { return nil }
        return stats.lossPercent
    }

    init(
        hop: Int,
        ip: String? = nil,
        hostname: String? = nil,
        isTarget: Bool = false,
        stats: RollingPingStats = RollingPingStats(bufferCapacity: 300)
    ) {
        self.hop = hop
        self.ip = ip
        self.hostname = hostname
        self.isTarget = isTarget
        self.stats = stats
    }
}

extension RollingPingStats {
    mutating func recordICMPOutcome(_ outcome: ICMPProbeOutcome, seq: Int, timestamp: Date = Date()) {
        switch outcome {
        case .reply(let rttMs, _):
            record(seq: seq, timestamp: timestamp, rttMs: rttMs)
        case .timeout:
            record(seq: seq, timestamp: timestamp, rttMs: nil)
        case .unreachable:
            break // ICMPProber uses this outcome when sendto fails locally.
        }
    }
}

enum MTRHopSampling {
    static func discoveredHops(_ output: String, targetIP: String, capacity: Int) -> [MTRHopItem] {
        TracerouteParser.parse(output).map { hop in
            MTRHopItem(
                hop: hop.hop,
                ip: hop.ip,
                hostname: hop.hostname,
                isTarget: hop.ip == targetIP,
                stats: RollingPingStats(bufferCapacity: capacity)
            )
        }
    }

    static func probeRound(
        hops: [MTRHopItem],
        session: ICMPProberSession,
        round: Int,
        tokenPrefix: UInt32,
        timeout: TimeInterval
    ) async -> [Int: ICMPProbeOutcome] {
        await withTaskGroup(of: (Int, ICMPProbeOutcome?).self) { group in
            for hop in hops {
                guard let ip = hop.ip, validIP(ip) else { continue }
                let hopNumber = hop.hop
                let token = tokenPrefix | UInt32(hopNumber & 0xFFFF)
                group.addTask {
                    let outcome = try? await session.probe(toIPv4: ip, token: token, probeSeq: UInt32(round), timeout: timeout)
                    return (hopNumber, outcome)
                }
            }

            var outcomes: [Int: ICMPProbeOutcome] = [:]
            for await (hopNumber, outcome) in group {
                outcomes[hopNumber] = outcome
            }
            return outcomes
        }
    }

    static func record(_ outcomes: [Int: ICMPProbeOutcome], round: Int, in hops: inout [MTRHopItem]) {
        let timestamp = Date()
        for index in hops.indices {
            guard hops[index].ip != nil, let outcome = outcomes[hops[index].hop] else { continue }
            hops[index].stats.recordICMPOutcome(outcome, seq: round, timestamp: timestamp)
        }
    }
}

struct MTRDiagnosis: Equatable, Codable, Sendable {
    enum Severity: String, Codable, Sendable {
        case healthy
        case rateLimitedIntermediate
        case pathDegraded
        case targetUnreachable
        case partialBlind

        var label: String {
            switch self {
            case .healthy: return "未见持续异常"
            case .rateLimitedIntermediate: return "中间跳应答异常"
            case .pathDegraded: return "应答质量异常"
            case .targetUnreachable: return "目标 ICMP 无响应"
            case .partialBlind: return "路径证据不足"
            }
        }
    }

    let severity: Severity
    let title: String
    let detail: String
    let suspectHop: Int?
}

enum MTRDiagnostics {
    static func analyze(hops: [MTRHopItem]) -> MTRDiagnosis {
        guard !hops.isEmpty else {
            return MTRDiagnosis(
                severity: .partialBlind,
                title: "未采集到路径跳点",
                detail: "追踪未返回可用跳点。目标应答需单独核对。",
                suspectHop: nil
            )
        }

        guard let target = hops.last(where: { $0.isTarget && $0.ip != nil }) else {
            let known = hops.filter { $0.ip != nil }.count
            let title = known == 0 ? "路径跳点均不可观测" : "追踪未识别到目标跳点"
            return MTRDiagnosis(
                severity: .partialBlind,
                title: title,
                detail: "追踪记录 \(hops.count) 跳，识别到 \(known) 个跳点地址。星号表示该跳地址未知，无法据此判定目标连通性或故障位置。",
                suspectHop: nil
            )
        }

        guard let targetLoss = target.sampledLossPercent else {
            return MTRDiagnosis(
                severity: .partialBlind,
                title: "目标跳点暂无 ICMP 样本",
                detail: "追踪已识别目标为第 \(target.hop) 跳，尚无法评估目标的 ICMP 应答。",
                suspectHop: nil
            )
        }

        if target.stats.received == 0 {
            return MTRDiagnosis(
                severity: .targetUnreachable,
                title: "已采样目标未回复 ICMP",
                detail: "对第 \(target.hop) 跳目标的 \(target.stats.sent) 次探测均未收到应答。可结合端口状态与回程路由核对。",
                suspectHop: target.hop
            )
        }

        let path = hops.filter { $0.hop <= target.hop }.sorted { $0.hop < $1.hop }
        let sampledHops = Set(path.filter { $0.sampledLossPercent != nil }.map(\.hop)).count
        let targetSummary = String(format: "对目标的 ICMP 探测收到 %d/%d 次应答，丢包 %.1f%%", target.stats.received, target.stats.sent, targetLoss)
        if sampledHops < target.hop {
            return MTRDiagnosis(
                severity: .partialBlind,
                title: "目标有应答，逐跳证据不足",
                detail: "\(targetSummary)。仅 \(sampledHops)/\(target.hop) 跳有可用样本，无法定位故障跳点。",
                suspectHop: nil
            )
        }

        if targetLoss >= 5.0 {
            let minimumPropagatedLoss = max(3.0, targetLoss * 0.5)
            let candidate = path.dropLast().indices.first { index in
                path[index].stats.lossPercent >= 5.0 &&
                    path[index...].allSatisfy { $0.stats.lossPercent >= minimumPropagatedLoss }
            }.map { path[$0] }
            return MTRDiagnosis(
                severity: .pathDegraded,
                title: "目标 ICMP 应答有丢包",
                detail: candidate.map {
                    "\(targetSummary)。从第 \($0.hop) 跳起各跳均观察到应答丢包，具体原因仍需核对。"
                } ?? "\(targetSummary)。现有逐跳样本无法定位原因。",
                suspectHop: candidate?.hop
            )
        }

        if let latencyCulprit = firstSustainedLatencyJumpHop(in: path),
           let culpritAvg = latencyCulprit.avgMs, let targetAvg = target.avgMs {
            return MTRDiagnosis(
                severity: .pathDegraded,
                title: "多跳 ICMP 应答延迟偏高",
                detail: String(
                    format: "第 %d 跳平均应答 %.1f ms，后续样本保持高位，目标平均 %.1f ms。故障位置仍需结合链路证据确认。",
                    latencyCulprit.hop, culpritAvg, targetAvg
                ),
                suspectHop: latencyCulprit.hop
            )
        }

        if targetLoss < 2.0 {
            let lossyHops = path.dropLast().filter { $0.stats.lossPercent >= 2.0 }
            if lossyHops.count == 1, let candidate = lossyHops.first, candidate.stats.lossPercent >= 10.0 {
                return MTRDiagnosis(
                    severity: .rateLimitedIntermediate,
                    title: "第 \(candidate.hop) 跳 ICMP 应答较少",
                    detail: String(
                        format: "该跳丢包 %.1f%%，后续跳与目标均低于 2%%。可能与该跳针对 ICMP 的限速或策略有关。",
                        candidate.stats.lossPercent
                    ),
                    suspectHop: candidate.hop
                )
            }

            if lossyHops.contains(where: { $0.stats.lossPercent >= 10.0 }) {
                let observations = lossyHops.map { hop in
                    String(
                        format: "第 %d 跳收到 %d/%d 次应答，丢包 %.1f%%",
                        hop.hop, hop.stats.received, hop.stats.sent, hop.stats.lossPercent
                    )
                }
                return MTRDiagnosis(
                    severity: .rateLimitedIntermediate,
                    title: "中间跳 ICMP 应答异常",
                    detail: (observations + [targetSummary, "现有样本无法确定原因或定位转发故障。"]).joined(separator: "。"),
                    suspectHop: nil
                )
            }

            if let spikeHop = isolatedIntermediateLatencySpike(in: path),
               let spikeAvg = spikeHop.avgMs, let targetAvg = target.avgMs {
                return MTRDiagnosis(
                    severity: .rateLimitedIntermediate,
                    title: "第 \(spikeHop.hop) 跳 ICMP 应答较慢",
                    detail: String(
                        format: "该跳平均应答 %.1f ms，目标平均 %.1f ms。后续样本未见同等延迟。",
                        spikeAvg, targetAvg
                    ),
                    suspectHop: spikeHop.hop
                )
            }
        }

        return MTRDiagnosis(
            severity: .healthy,
            title: "样本未见持续性应答异常",
            detail: "\(targetSummary)。结论限于本次 ICMP 应答样本。",
            suspectHop: nil
        )
    }

    private static func firstSustainedLatencyJumpHop(in hops: [MTRHopItem]) -> MTRHopItem? {
        let responding = hops.filter { $0.ip != nil && $0.avgMs != nil }
        guard responding.count >= 3 else { return nil }
        for index in 1..<(responding.count - 1) {
            let prevAvg = responding[index - 1].avgMs!
            let currAvg = responding[index].avgMs!
            let jump = currAvg - prevAvg
            guard jump >= 25.0, currAvg >= max(30.0, prevAvg * 2.0) else { continue }
            let remaining = responding[index...]
            if remaining.allSatisfy({ ($0.avgMs ?? 0) >= currAvg * 0.75 }) {
                return responding[index]
            }
        }
        return nil
    }

    private static func isolatedIntermediateLatencySpike(in hops: [MTRHopItem]) -> MTRHopItem? {
        let responding = hops.filter { $0.ip != nil && $0.avgMs != nil }
        guard responding.count >= 3 else { return nil }
        let destAvg = responding.last!.avgMs!
        for index in 1..<(responding.count - 1) {
            let prevAvg = responding[index - 1].avgMs!
            let currAvg = responding[index].avgMs!
            let nextAvg = responding[index + 1].avgMs!
            if currAvg - prevAvg >= 25.0,
               currAvg >= max(30.0, prevAvg * 2.0),
               nextAvg <= currAvg * 0.65,
               destAvg <= currAvg * 0.65 {
                return responding[index]
            }
        }
        return nil
    }
}

enum MTREngineMode: String, Codable, CaseIterable, Sendable {
    case nativeTwoPhase = "原生免密双阶段引擎"
    case mtrJSON = "mtr --json 引擎"
}

enum MTRJSONParser {
    private struct Root: Decodable {
        let report: Report
    }

    private struct Report: Decodable {
        let hubs: [Hub]
    }

    private struct Hub: Decodable {
        let count: Int?
        let host: String
        let lossPercent: Double?
        let sent: Int?
        let avg: Double?
        let best: Double?
        let worst: Double?
        let stdDev: Double?
        let last: Double?

        enum CodingKeys: String, CodingKey {
            case count
            case host
            case lossPercent = "Loss%"
            case sent = "Snt"
            case avg = "Avg"
            case best = "Best"
            case worst = "Wrst"
            case stdDev = "StDev"
            case last = "Last"
        }
    }

    static func parse(_ data: Data) throws -> [MTRHopItem] {
        try parse(data, targetIP: nil)
    }

    static func parse(_ data: Data, targetIP: String?) throws -> [MTRHopItem] {
        let decoded = try JSONDecoder().decode(Root.self, from: data)
        return decoded.report.hubs.enumerated().map { index, hub in
            let ip = validIP(hub.host) && hub.host != "0.0.0.0" ? hub.host : nil
            let hostname = ip == nil && hub.host != "???" && hub.host != "*" ? hub.host : nil
            let isTarget = ip.map { address in
                // Keep the original parser's terminal marker for callers without a target.
                targetIP.map { $0 == address } ?? (index == decoded.report.hubs.count - 1)
            } ?? false
            var hop = MTRHopItem(hop: hub.count ?? (index + 1), ip: ip, hostname: hostname, isTarget: isTarget)

            // Snt on an anonymous TTL is a tool counter with no attributable hop address.
            guard ip != nil, let sent = hub.sent, sent > 0, let loss = hub.lossPercent, (0...100).contains(loss) else {
                return hop
            }
            let received = sent - Int((Double(sent) * loss / 100.0).rounded())
            if received > 0 {
                hop.reportedRTT = MTRHopItem.ReportedRTT(
                    last: hub.last, best: hub.best, average: hub.avg, worst: hub.worst, standardDeviation: hub.stdDev
                )
            }
            // Preserve RollingPingStats counts for existing callers. The original RTT
            // aggregates above are used in diagnosis and export.
            let representativeRTT = hub.avg ?? hub.last ?? hub.best ?? hub.worst ?? 0
            for index in 0..<sent {
                hop.stats.record(seq: index + 1, rttMs: index < received ? representativeRTT : nil)
            }
            return hop
        }
    }

}

@MainActor
final class MTRStore: ObservableObject {
    @Published var targetInput: String = ""
    @Published var resolvedIP: String?
    @Published var selectedInterface: String? = nil
    @Published var roundLimit: Int? = 100
    @Published var intervalSeconds: TimeInterval = 1.0
    @Published var resolvePTR: Bool = false {
        didSet {
            if resolvePTR {
                kickoffPTRLookups()
            }
        }
    }
    @Published private(set) var hops: [MTRHopItem] = []
    @Published private(set) var diagnosis: MTRDiagnosis?
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var phaseDescription: String = "待命"
    @Published private(set) var activeEngineMode: MTREngineMode = .nativeTwoPhase
    @Published private(set) var mtrCapable: Bool = false
    @Published private(set) var currentRound: Int = 0
    @Published var errorMessage: String?

    private(set) var samplingInterface: String?
    private(set) var samplingCommand: String?
    private(set) var samplingEngineMode: MTREngineMode?
    private(set) var samplingContext: LocalNetworkContext?

    private var activeRunID: UUID?
    private var runTask: Task<Void, Never>?
    private var processHandle: ProcessHandle?
    private var session: ICMPProberSession?
    private var ptrCache: [String: String] = [:]
    private var pendingPTR: Set<String> = []

    deinit {
        runTask?.cancel()
        processHandle?.cancel()
        session?.close()
    }

    var equivalentCommandPreview: String {
        let target = resolvedIP ?? (targetInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "<target>" : targetInput.trimmingCharacters(in: .whitespacesAndNewlines))
        let ifaceFlag = selectedInterface.flatMap { try? TargetValidator.validateInterface($0) }.map { " -i \($0)" } ?? ""
        if activeEngineMode == .mtrJSON && mtrCapable {
            let mtrIface = selectedInterface.flatMap { try? TargetValidator.validateInterface($0) }.map { " -I \($0)" } ?? ""
            let cycles = roundLimit.map { " -c \($0)" } ?? ""
            return "mtr -rw -n\(cycles)\(mtrIface) -- \(target)"
        }
        return "/usr/sbin/traceroute -n -q 1 -w 1 -m 30\(ifaceFlag) -- \(target)"
    }

    static func probeUnprivilegedMtrCapability() async -> Bool {
        guard let mtrURL = ToolLocator.find("mtr") else { return false }
        do {
            let res = try await SafeProcessRunner.run(
                executableURL: mtrURL,
                arguments: ["-n", "--json", "-c", "1", "127.0.0.1"],
                timeout: 3.0
            )
            return res.exitCode == 0 && !res.stdout.isEmpty
        } catch {
            return false
        }
    }

    func checkMtrCapability() async {
        let capable = await Self.probeUnprivilegedMtrCapability()
        mtrCapable = capable
        if !capable {
            activeEngineMode = .nativeTwoPhase
            if !isRunning {
                phaseDescription = "已启用原生免密双阶段引擎（traceroute + 无特权 ICMP）"
            }
        }
    }

    func selectEngineMode(_ mode: MTREngineMode) {
        if mode == .mtrJSON && !mtrCapable {
            activeEngineMode = .nativeTwoPhase
            phaseDescription = "本机 mtr 需特权套接字，已自动保持原生免密双阶段引擎。"
            return
        }
        activeEngineMode = mode
    }

    func clear() {
        stop()
        hops = []
        diagnosis = nil
        currentRound = 0
        resolvedIP = nil
        samplingInterface = nil
        samplingCommand = nil
        samplingEngineMode = nil
        samplingContext = nil
        errorMessage = nil
        phaseDescription = "待命"
    }

    func stop() {
        activeRunID = nil
        runTask?.cancel()
        runTask = nil
        processHandle?.cancel()
        processHandle = nil
        session?.close()
        session = nil
        isRunning = false
        if phaseDescription.hasPrefix("正在") || phaseDescription.hasPrefix("阶段") {
            phaseDescription = "已停止"
        }
    }

    func start() {
        stop()
        errorMessage = nil
        hops = []
        diagnosis = nil
        currentRound = 0
        resolvedIP = nil
        samplingInterface = nil
        samplingCommand = nil
        samplingEngineMode = nil
        samplingContext = nil

        let rawTarget = targetInput
        let rawInterface = selectedInterface
        let runID = UUID()
        activeRunID = runID

        isRunning = true
        phaseDescription = "正在校验目标与解析地址…"

        runTask = Task { [weak self] in
            guard let self else { return }
            await self.executeWorkflow(runID: runID, rawTarget: rawTarget, rawInterface: rawInterface)
        }
    }

    private func executeWorkflow(runID: UUID, rawTarget: String, rawInterface: String?) async {
        defer {
            if self.activeRunID == runID {
                self.activeRunID = nil
                self.isRunning = false
                self.runTask = nil
                self.processHandle = nil
                self.session?.close()
                self.session = nil
            }
        }

        do {
            let validatedHost = try TargetValidator.validateHostOrIP(rawTarget)
            let validInterface = try TargetValidator.validateInterface(rawInterface)
            if let validInterface {
                _ = try TargetValidator.verifyLiveInterface(validInterface)
            }

            let targetIP = try await Task.detached(priority: .userInitiated) {
                try TargetValidator.resolveIPv4(validatedHost)
            }.value
            guard activeRunID == runID, !Task.isCancelled else { return }
            samplingContext = .capture()
            resolvedIP = targetIP
            samplingInterface = validInterface

            if activeEngineMode == .mtrJSON, mtrCapable, let mtrURL = ToolLocator.find("mtr") {
                try await runMtrJSON(runID: runID, mtrURL: mtrURL, targetIP: targetIP, interface: validInterface)
                return
            }

            try await runTwoPhaseEngine(runID: runID, targetIP: targetIP, interface: validInterface)
        } catch is CancellationError {
            guard activeRunID == runID else { return }
            phaseDescription = "已取消"
        } catch ProcessRunnerError.cancelled {
            guard activeRunID == runID else { return }
            phaseDescription = "已取消"
        } catch {
            guard activeRunID == runID else { return }
            errorMessage = error.localizedDescription
            phaseDescription = "探测失败"
        }
    }

    private func runMtrJSON(runID: UUID, mtrURL: URL, targetIP: String, interface: String?) async throws {
        guard activeRunID == runID, !Task.isCancelled else { throw CancellationError() }
        phaseDescription = "正在运行 mtr --json…"
        var args = ["-n", "--json", "-c", String(max(1, roundLimit ?? 10))]
        if let interface {
            args.append(contentsOf: ["-I", interface])
        }
        args.append(contentsOf: ["--", targetIP])
        samplingEngineMode = .mtrJSON
        samplingCommand = (["mtr"] + args).joined(separator: " ")

        let localHandle = ProcessHandle()
        processHandle = localHandle
        defer {
            localHandle.clear()
            if self.activeRunID == runID, self.processHandle === localHandle {
                self.processHandle = nil
            }
        }
        let result = try await SafeProcessRunner.run(
            executableURL: mtrURL,
            arguments: args,
            timeout: 120.0,
            handle: localHandle
        )
        guard activeRunID == runID, !Task.isCancelled else { throw CancellationError() }
        guard result.exitCode == 0 else {
            let msg = result.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            throw FieldError(msg.isEmpty ? "mtr 执行失败（退出码 \(result.exitCode)）。" : msg)
        }
        hops = try MTRJSONParser.parse(result.stdout, targetIP: targetIP)
        diagnosis = MTRDiagnostics.analyze(hops: hops)
        currentRound = hops.map(\.stats.sent).max() ?? 0
        phaseDescription = "mtr --json 采样完成"
        if resolvePTR { kickoffPTRLookups() }
    }

    private func runTwoPhaseEngine(runID: UUID, targetIP: String, interface: String?) async throws {
        guard let tracerouteURL = ToolLocator.find("traceroute") else {
            throw ProcessRunnerError.invalidExecutable("/usr/sbin/traceroute")
        }

        guard activeRunID == runID, !Task.isCancelled else { throw CancellationError() }
        phaseDescription = "阶段 1/2：正在发现逐跳路由…"
        var args = ["-n", "-q", "1", "-w", "1", "-m", "30"]
        if let interface {
            args.append(contentsOf: ["-i", interface])
        }
        args.append(contentsOf: ["--", targetIP])
        samplingEngineMode = .nativeTwoPhase
        samplingCommand = (["/usr/sbin/traceroute"] + args).joined(separator: " ")

        let localHandle = ProcessHandle()
        processHandle = localHandle
        defer {
            localHandle.clear()
            if self.activeRunID == runID, self.processHandle === localHandle {
                self.processHandle = nil
            }
        }

        let traceOutput: String
        do {
            let result = try await SafeProcessRunner.run(
                executableURL: tracerouteURL,
                arguments: args,
                timeout: 35.0,
                handle: localHandle
            )
            traceOutput = result.stdoutString
        } catch ProcessRunnerError.timedOut(_, let partial) {
            traceOutput = partial?.stdoutString ?? ""
        }
        if activeRunID == runID, processHandle === localHandle {
            processHandle = nil
        }

        guard activeRunID == runID, !Task.isCancelled else { throw CancellationError() }
        let capacity = max(120, roundLimit ?? 300)
        hops = MTRHopSampling.discoveredHops(traceOutput, targetIP: targetIP, capacity: capacity)
        for index in hops.indices where hops[index].hostname == nil {
            hops[index].hostname = hops[index].ip.flatMap { ptrCache[$0] }
        }
        diagnosis = MTRDiagnostics.analyze(hops: hops)
        if resolvePTR { kickoffPTRLookups() }
        guard hops.contains(where: { $0.ip != nil }) else {
            phaseDescription = "路径追踪结束，暂无可采样的跳点地址"
            return
        }

        let localSession = try ICMPProberSession(interface: interface, maxPacketsPerSecond: 100)
        defer {
            localSession.close()
            if self.activeRunID == runID, self.session === localSession {
                self.session = nil
            }
        }
        guard activeRunID == runID, !Task.isCancelled else { throw CancellationError() }
        session = localSession

        phaseDescription = "阶段 2/2：正在并发采集各跳 ICMP 样本…"
        let maxRounds = roundLimit ?? Int.max
        var round = 0
        while !Task.isCancelled && activeRunID == runID && round < maxRounds {
            round += 1
            let tickStart = DispatchTime.now().uptimeNanoseconds
            let probeTimeout = max(0.35, min(intervalSeconds * 0.9, 1.5))
            let outcomes = await MTRHopSampling.probeRound(
                hops: hops, session: localSession, round: round, tokenPrefix: 0x4D540000, timeout: probeTimeout
            )

            guard !Task.isCancelled, activeRunID == runID else { break }
            MTRHopSampling.record(outcomes, round: round, in: &hops)
            currentRound = round
            diagnosis = MTRDiagnostics.analyze(hops: hops)

            if round >= maxRounds { break }
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - tickStart) / 1_000_000_000.0
            let sleepSec = max(0.05, intervalSeconds - elapsed)
            try? await Task.sleep(nanoseconds: UInt64(sleepSec * 1_000_000_000))
        }

        if !Task.isCancelled, activeRunID == runID {
            phaseDescription = "已完成 \(round) 轮路径采样"
        }
    }

    private func kickoffPTRLookups() {
        let targets = hops.compactMap { hop -> String? in
            guard let ip = hop.ip, ptrCache[ip] == nil, !pendingPTR.contains(ip) else { return nil }
            return ip
        }
        guard !targets.isEmpty else { return }
        targets.forEach { pendingPTR.insert($0) }

        Task.detached(priority: .utility) { [weak self] in
            var resolved: [String: String] = [:]
            for ip in targets {
                if let host = Self.reverseLookup(ip: ip) {
                    resolved[ip] = host
                }
            }
            let snapshot = resolved
            await self?.applyPTRResults(targets: targets, resolved: snapshot)
        }
    }

    private func applyPTRResults(targets: [String], resolved: [String: String]) {
        for ip in targets { pendingPTR.remove(ip) }
        for (ip, host) in resolved {
            ptrCache[ip] = host
            for idx in hops.indices where hops[idx].ip == ip {
                hops[idx].hostname = host
            }
        }
    }

    nonisolated private static func reverseLookup(ip: String) -> String? {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        guard ip.withCString({ inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 else {
            return nil
        }
        var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                getnameinfo(saPtr, socklen_t(MemoryLayout<sockaddr_in>.size), &hostBuffer, socklen_t(hostBuffer.count), nil, 0, NI_NAMEREQD)
            }
        }
        guard rc == 0 else { return nil }
        let host = String(cString: hostBuffer)
        return host.isEmpty ? nil : host
    }

    // MARK: - Preview Fixture

    static func sampleFixture(samplingContext: LocalNetworkContext? = nil) -> MTRStore {
        let store = MTRStore()
        store.targetInput = "10.20.88.10"
        store.resolvedIP = "10.20.88.10"
        store.selectedInterface = "en8"
        store.samplingInterface = store.selectedInterface
        store.samplingEngineMode = .nativeTwoPhase
        store.samplingCommand = store.equivalentCommandPreview
        store.samplingContext = samplingContext
        store.currentRound = 20
        store.phaseDescription = "已完成 20 轮路径采样（原生免密双阶段引擎）"

        func makeStats(avg: Double, lossCount: Int) -> RollingPingStats {
            var rtts: [Double?] = []
            for i in 0..<20 {
                if i < lossCount {
                    rtts.append(nil)
                } else {
                    rtts.append(max(0.2, avg + Double((i % 5) - 2) * 0.35))
                }
            }
            return RollingPingStats(rtts: rtts, bufferCapacity: 120)
        }

        store.hops = [
            MTRHopItem(hop: 1, ip: "192.168.10.1", hostname: "gw-access", isTarget: false, stats: makeStats(avg: 1.1, lossCount: 0)),
            MTRHopItem(hop: 2, ip: "172.16.0.1", hostname: "agg-sw-01", isTarget: false, stats: makeStats(avg: 2.3, lossCount: 0)),
            MTRHopItem(hop: 3, ip: "172.16.255.6", hostname: "core-rtr-02", isTarget: false, stats: makeStats(avg: 18.4, lossCount: 8)),
            MTRHopItem(hop: 4, ip: "10.20.0.2", hostname: "dist-sw-04", isTarget: false, stats: makeStats(avg: 3.1, lossCount: 0)),
            MTRHopItem(hop: 5, ip: "10.20.88.10", hostname: "srv-monitor", isTarget: true, stats: makeStats(avg: 3.6, lossCount: 0))
        ]
        store.diagnosis = MTRDiagnostics.analyze(hops: store.hops)
        return store
    }
}
