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

struct MTRDiagnosis: Equatable, Codable, Sendable {
    enum Severity: String, Codable, Sendable {
        case healthy
        case rateLimitedIntermediate
        case pathDegraded
        case targetUnreachable
        case partialBlind

        var label: String {
            switch self {
            case .healthy: return "全路径健康"
            case .rateLimitedIntermediate: return "中间跳 ICMP 限速"
            case .pathDegraded: return "端到端路径劣化"
            case .targetUnreachable: return "终点不可达"
            case .partialBlind: return "部分跳点无响应"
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
                title: "尚无有效路径跳点",
                detail: "未能采集到任何跳点数据，请先执行路径追踪或核对出接口可达性。",
                suspectHop: nil
            )
        }

        let respondingHops = hops.filter { $0.ip != nil && $0.stats.sent > 0 }
        guard !respondingHops.isEmpty else {
            return MTRDiagnosis(
                severity: .partialBlind,
                title: "全路径跳点均未返回 ICMP 响应",
                detail: "沿途节点及目标未响应 TTL 超时或 Echo 请求，可能存在策略阻断或出接口未连通。",
                suspectHop: hops.first?.hop
            )
        }

        let lastHop = hops.last!
        let destinationUnreachable = lastHop.ip == nil || (lastHop.stats.sent > 0 && lastHop.stats.received == 0)
        if destinationUnreachable {
            let lastRespondingIndex = hops.lastIndex { $0.ip != nil && $0.stats.received > 0 }
            let suspect = lastRespondingIndex.flatMap { idx in
                hops.indices.contains(idx + 1) ? hops[idx + 1].hop : hops[idx].hop
            } ?? lastHop.hop
            return MTRDiagnosis(
                severity: .targetUnreachable,
                title: "终点不可达（第 \(suspect) 跳起中断）",
                detail: "最终目标未返回 ICMP Echo 应答，请核对目标主机存活状态、回程路由及沿途防火墙 ACL。",
                suspectHop: suspect
            )
        }

        let destLoss = lastHop.stats.lossPercent

        // 1. Check end-to-end packet loss propagation.
        if destLoss >= 5.0 {
            if let culprit = firstPropagatingLossHop(in: hops, destLoss: destLoss) {
                return MTRDiagnosis(
                    severity: .pathDegraded,
                    title: String(format: "端到端路径劣化（疑似第 %d 跳起丢包）", culprit.hop),
                    detail: String(
                        format: "自第 %d 跳（%@）起丢包率升至 %.1f%%，并持续传递至终点（终点丢包 %.1f%%），需排查该跳及下游链路拥塞或丢包。",
                        culprit.hop,
                        culprit.ip ?? "*",
                        culprit.stats.lossPercent,
                        destLoss
                    ),
                    suspectHop: culprit.hop
                )
            }
            return MTRDiagnosis(
                severity: .pathDegraded,
                title: String(format: "终点存在丢包（%.1f%%）", destLoss),
                detail: String(
                    format: "中间可见跳未体现连续丢包，但最终目标（第 %d 跳 %@）丢包 %.1f%%，可能为终点负载、末端链路或回程路径丢包。",
                    lastHop.hop,
                    lastHop.ip ?? "*",
                    destLoss
                ),
                suspectHop: lastHop.hop
            )
        }

        // 2. Check sustained latency jump propagating to destination.
        if let latencyCulprit = firstSustainedLatencyJumpHop(in: hops) {
            return MTRDiagnosis(
                severity: .pathDegraded,
                title: String(format: "端到端延迟劣化（自第 %d 跳起持续升高）", latencyCulprit.hop),
                detail: String(
                    format: "第 %d 跳（%@）平均延迟跃升至 %.1f ms，且后续跳点及终点（%.1f ms）均保持高位，提示跨网段延迟或拥塞。",
                    latencyCulprit.hop,
                    latencyCulprit.ip ?? "*",
                    latencyCulprit.stats.avgMs ?? 0,
                    lastHop.stats.avgMs ?? 0
                ),
                suspectHop: latencyCulprit.hop
            )
        }

        // 3. Check intermediate control-plane ICMP rate limiting (loss or isolated RTT spike that recovers downstream).
        let intermediateHops = hops.dropLast().filter { $0.ip != nil && $0.stats.sent > 0 }
        if destLoss < 2.0 {
            if let rateLimited = intermediateHops.first(where: { $0.stats.lossPercent >= 10.0 }) {
                return MTRDiagnosis(
                    severity: .rateLimitedIntermediate,
                    title: String(format: "第 %d 跳疑似 ICMP 控制面限速（非路径故障）", rateLimited.hop),
                    detail: String(
                        format: "第 %d 跳（%@）丢包 %.1f%%，但后续跳及终点丢包仅 %.1f%%，属典型路由器控制面 ICMP 限速，不影响实际数据转发。",
                        rateLimited.hop,
                        rateLimited.ip ?? "*",
                        rateLimited.stats.lossPercent,
                        destLoss
                    ),
                    suspectHop: rateLimited.hop
                )
            }

            if let spikeHop = isolatedIntermediateLatencySpike(in: hops) {
                return MTRDiagnosis(
                    severity: .rateLimitedIntermediate,
                    title: String(format: "第 %d 跳存在单跳 ICMP 响应延迟抖动", spikeHop.hop),
                    detail: String(
                        format: "第 %d 跳（%@）平均响应 %.1f ms 明显高于前后跳，但终点平均延迟仅 %.1f ms 且无丢包，属中间节点控制面慢速回应。",
                        spikeHop.hop,
                        spikeHop.ip ?? "*",
                        spikeHop.stats.avgMs ?? 0,
                        lastHop.stats.avgMs ?? 0
                    ),
                    suspectHop: spikeHop.hop
                )
            }
        }

        // 4. Check significant intermediate blind hops (*).
        let blindIntermediateCount = hops.dropLast().filter { $0.ip == nil }.count
        if blindIntermediateCount > 0 && blindIntermediateCount >= max(2, hops.count / 2) {
            return MTRDiagnosis(
                severity: .partialBlind,
                title: "终点可达，但多数中间跳点未回应（*）",
                detail: String(
                    format: "共 %d 个中间跳点未返回 ICMP 超时，终点（%@）丢包率 %.1f%%、平均延迟 %.1f ms。",
                    blindIntermediateCount,
                    lastHop.ip ?? "*",
                    destLoss,
                    lastHop.stats.avgMs ?? 0
                ),
                suspectHop: nil
            )
        }

        return MTRDiagnosis(
            severity: .healthy,
            title: "全路径健康",
            detail: String(
                format: "共 %d 跳，终点（%@）丢包 %.1f%%，平均延迟 %.1f ms。",
                hops.count,
                lastHop.ip ?? "*",
                destLoss,
                lastHop.stats.avgMs ?? 0
            ),
            suspectHop: nil
        )
    }

    private static func firstPropagatingLossHop(in hops: [MTRHopItem], destLoss: Double) -> MTRHopItem? {
        for index in hops.indices {
            let candidate = hops[index]
            guard candidate.ip != nil, candidate.stats.sent > 0, candidate.stats.lossPercent >= 5.0 else {
                continue
            }
            let tailResponding = hops[index...].filter { $0.ip != nil && $0.stats.sent > 0 }
            guard !tailResponding.isEmpty else { continue }
            let minimumPropagatedLoss = max(3.0, destLoss * 0.5)
            if tailResponding.allSatisfy({ $0.stats.lossPercent >= minimumPropagatedLoss }) {
                return candidate
            }
        }
        return nil
    }

    private static func firstSustainedLatencyJumpHop(in hops: [MTRHopItem]) -> MTRHopItem? {
        let responding = hops.filter { $0.ip != nil && $0.stats.avgMs != nil }
        guard responding.count >= 2 else { return nil }
        for index in 1..<responding.count {
            let prevAvg = responding[index - 1].stats.avgMs!
            let currAvg = responding[index].stats.avgMs!
            let jump = currAvg - prevAvg
            guard jump >= 25.0, currAvg >= max(30.0, prevAvg * 2.0) else { continue }
            let remaining = responding[index...]
            if remaining.allSatisfy({ ($0.stats.avgMs ?? 0) >= currAvg * 0.75 }) {
                return responding[index]
            }
        }
        return nil
    }

    private static func isolatedIntermediateLatencySpike(in hops: [MTRHopItem]) -> MTRHopItem? {
        let responding = hops.filter { $0.ip != nil && $0.stats.avgMs != nil }
        guard responding.count >= 3 else { return nil }
        let destAvg = responding.last!.stats.avgMs!
        for index in 1..<(responding.count - 1) {
            let prevAvg = responding[index - 1].stats.avgMs!
            let currAvg = responding[index].stats.avgMs!
            let nextAvg = responding[index + 1].stats.avgMs!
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
        let decoded = try JSONDecoder().decode(Root.self, from: data)
        return decoded.report.hubs.enumerated().map { idx, hub in
            let hopNumber = hub.count ?? (idx + 1)
            let ip = hub.host == "???" ? nil : (validIP(hub.host) ? hub.host : nil)
            let hostname = (ip == nil && hub.host != "???") ? hub.host : nil
            let sent = max(0, hub.sent ?? 0)
            let lossPct = min(100.0, max(0.0, hub.lossPercent ?? 0.0))
            let received = Int(round(Double(sent) * (1.0 - lossPct / 100.0)))
            var stats = RollingPingStats(bufferCapacity: max(1, sent))
            for i in 0..<sent {
                let sampleRTT: Double? = i < received ? (hub.avg ?? hub.last ?? hub.best ?? 0.0) : nil
                stats.record(seq: i + 1, rttMs: sampleRTT)
            }
            return MTRHopItem(
                hop: hopNumber,
                ip: ip,
                hostname: hostname,
                isTarget: idx == decoded.report.hubs.count - 1,
                stats: stats
            )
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
            resolvedIP = targetIP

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
        hops = try MTRJSONParser.parse(result.stdout)
        diagnosis = MTRDiagnostics.analyze(hops: hops)
        currentRound = hops.last?.stats.sent ?? 0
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
        var discovered = TracerouteParser.parse(traceOutput)
        if discovered.isEmpty {
            discovered = [TracerouteHop(hop: 1, ip: targetIP, hostname: nil, rttMs: nil)]
        }

        let capacity = max(120, roundLimit ?? 300)
        var initialHops = discovered.map { hop in
            MTRHopItem(
                hop: hop.hop,
                ip: hop.ip,
                hostname: hop.hostname ?? hop.ip.flatMap { ptrCache[$0] },
                isTarget: hop.ip == targetIP,
                stats: RollingPingStats(bufferCapacity: capacity)
            )
        }
        if let last = initialHops.last, !last.isTarget, last.ip != targetIP {
            // If traceroute stopped before reaching targetIP, preserve explicit target evaluation if no tail blind hop exists.
            if last.ip != nil {
                initialHops.append(
                    MTRHopItem(
                        hop: last.hop + 1,
                        ip: targetIP,
                        hostname: ptrCache[targetIP],
                        isTarget: true,
                        stats: RollingPingStats(bufferCapacity: capacity)
                    )
                )
            } else {
                initialHops[initialHops.count - 1].isTarget = true
            }
        }

        guard activeRunID == runID, !Task.isCancelled else { throw CancellationError() }
        hops = initialHops
        if resolvePTR { kickoffPTRLookups() }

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
            currentRound = round
            let tickStart = DispatchTime.now().uptimeNanoseconds

            let snapshot = hops
            let probeTimeout = max(0.35, min(intervalSeconds * 0.9, 1.5))

            let results = await withTaskGroup(of: (Int, Double?).self) { group in
                for hopItem in snapshot {
                    guard let hopIP = hopItem.ip, validIP(hopIP) else { continue }
                    let hopNumber = hopItem.hop
                    let token = UInt32(0x4D540000 | UInt32(hopNumber & 0xFFFF))
                    let seq = UInt32(round)
                    group.addTask {
                        let rtt = try? await localSession.probeRTT(
                            toIPv4: hopIP,
                            token: token,
                            probeSeq: seq,
                            timeout: probeTimeout
                        )
                        return (hopNumber, rtt)
                    }
                }
                var collected: [(Int, Double?)] = []
                for await pair in group {
                    collected.append(pair)
                }
                return collected
            }

            guard !Task.isCancelled, activeRunID == runID else { break }
            let now = Date()
            let rttMap = Dictionary(uniqueKeysWithValues: results)
            for idx in hops.indices {
                let hopNum = hops[idx].hop
                if hops[idx].ip != nil {
                    hops[idx].stats.record(seq: round, timestamp: now, rttMs: rttMap[hopNum] ?? nil)
                } else {
                    hops[idx].stats.record(seq: round, timestamp: now, rttMs: nil)
                }
            }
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

    static func sampleFixture() -> MTRStore {
        let store = MTRStore()
        store.targetInput = "10.20.88.10"
        store.resolvedIP = "10.20.88.10"
        store.selectedInterface = "en8"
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
