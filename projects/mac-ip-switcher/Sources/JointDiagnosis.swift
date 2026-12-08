import Combine
import Foundation

enum JointStepStatus: String, Codable, Equatable, Sendable {
    case pending = "等待中"
    case running = "执行中"
    case completed = "已完成"
    case failed = "失败"
    case cancelled = "已取消"
}

struct JointPingSummary: Codable, Equatable, Sendable {
    let targetIP: String
    let sent: Int
    let received: Int
    let lossPercent: Double
    let minMs: Double?
    let avgMs: Double?
    let maxMs: Double?
    let stdDevMs: Double?

    var sampledLossPercent: Double? {
        sent > 0 ? lossPercent : nil
    }
}

struct JointDiagnosisConclusion: Codable, Equatable, Sendable {
    let reachabilityLayer: String
    let pathLayer: String
    let serviceLayer: String
    let overallSummary: String
    let falsePositiveChecks: [String]
}

struct JointDiagnosisSnapshot: Codable, Equatable, Sendable {
    let id: UUID
    let timestamp: Date
    let targetInput: String
    let resolvedIP: String?
    let portSpec: String
    let interface: String?
    let localContext: LocalNetworkContext
    let equivalentCommands: [String]
    let pingSummary: JointPingSummary?
    let mtrHops: [MTRHopItem]
    let mtrDiagnosis: MTRDiagnosis?
    let nmapResult: NmapScanResult?
    let conclusion: JointDiagnosisConclusion?
}

extension LocalNetworkContext {
    func diagnosticRouteScope(interface: String?) -> String {
        let setting = interface.map { "采集时指定接口 \($0)" } ?? "采集时使用系统自动选路"
        return "\(setting)。本机默认出口快照为 \(defaultExitDescription)。目标实际出接口和回程路径未采集。"
    }
}

@MainActor
final class JointDiagnosisStore: ObservableObject {
    @Published var targetInput: String = ""
    @Published var portSpec: String = "22,443,10050"
    @Published var selectedInterface: String? = nil

    @Published private(set) var isRunning: Bool = false
    @Published private(set) var step1PingStatus: JointStepStatus = .pending
    @Published private(set) var step2PathStatus: JointStepStatus = .pending
    @Published private(set) var step3PortStatus: JointStepStatus = .pending
    @Published private(set) var step4ConclusionStatus: JointStepStatus = .pending
    @Published private(set) var snapshot: JointDiagnosisSnapshot?
    @Published var errorMessage: String?

    private var activeRunID: UUID?
    private var runTask: Task<Void, Never>?
    private var activeProcessHandle: ProcessHandle?
    private var activeICMPSession: ICMPProberSession?

    deinit {
        runTask?.cancel()
        activeProcessHandle?.cancel()
        activeICMPSession?.close()
    }

    func stopDiagnosis() {
        activeRunID = nil
        runTask?.cancel()
        runTask = nil
        activeProcessHandle?.cancel()
        activeProcessHandle = nil
        activeICMPSession?.close()
        activeICMPSession = nil
        isRunning = false
        if step1PingStatus == .running { step1PingStatus = .cancelled }
        if step2PathStatus == .running { step2PathStatus = .cancelled }
        if step3PortStatus == .running { step3PortStatus = .cancelled }
        if step4ConclusionStatus == .running { step4ConclusionStatus = .cancelled }
    }

    func startDiagnosis() {
        stopDiagnosis()
        errorMessage = nil
        step1PingStatus = .pending
        step2PathStatus = .pending
        step3PortStatus = .pending
        step4ConclusionStatus = .pending
        snapshot = nil

        let rawTarget = targetInput
        let rawPorts = portSpec
        let rawInterface = selectedInterface
        let runID = UUID()
        activeRunID = runID

        isRunning = true
        runTask = Task { [weak self] in
            guard let self else { return }
            await self.executeDiagnosis(runID: runID, rawTarget: rawTarget, rawPorts: rawPorts, rawInterface: rawInterface)
        }
    }

    private func executeDiagnosis(runID: UUID, rawTarget: String, rawPorts: String, rawInterface: String?) async {
        defer {
            if self.activeRunID == runID {
                self.activeRunID = nil
                self.isRunning = false
                self.runTask = nil
                self.activeProcessHandle = nil
                self.activeICMPSession?.close()
                self.activeICMPSession = nil
            }
        }

        do {
            let validatedTarget = try TargetValidator.validateHostOrIP(rawTarget)
            let normalizedPorts = try TargetValidator.validatePortSpec(rawPorts, maxPorts: 1024)
            let expandedPorts = try TargetValidator.expandPorts(normalizedPorts, maxPorts: 1024)
            let validInterface = try TargetValidator.validateInterface(rawInterface)
            if let validInterface {
                _ = try TargetValidator.verifyLiveInterface(validInterface)
            }

            let localContext = LocalNetworkContext.capture()
            let targetIP = try await Task.detached(priority: .userInitiated) {
                try TargetValidator.resolveIPv4(validatedTarget)
            }.value
            guard activeRunID == runID, !Task.isCancelled else { throw CancellationError() }

            let pingIfaceFlag = validInterface.map { " -b \($0)" } ?? ""
            let traceIfaceFlag = validInterface.map { " -i \($0)" } ?? ""
            let commands = [
                "ping -c 10\(pingIfaceFlag) \(targetIP)",
                "/usr/sbin/traceroute -n -q 1 -w 1 -m 30\(traceIfaceFlag) -- \(targetIP)"
            ]

            var currentSnapshot = JointDiagnosisSnapshot(
                id: UUID(),
                timestamp: Date(),
                targetInput: validatedTarget,
                resolvedIP: targetIP,
                portSpec: normalizedPorts,
                interface: validInterface,
                localContext: localContext,
                equivalentCommands: commands,
                pingSummary: nil,
                mtrHops: [],
                mtrDiagnosis: nil,
                nmapResult: nil,
                conclusion: nil
            )
            guard activeRunID == runID, !Task.isCancelled else { throw CancellationError() }
            snapshot = currentSnapshot

            // Step 1: 活不活 & 稳不稳 (10 ICMP probes)
            step1PingStatus = .running
            let pingSummary = try await runStep1Ping(runID: runID, targetIP: targetIP, interface: validInterface)
            guard activeRunID == runID, !Task.isCancelled else { throw CancellationError() }
            step1PingStatus = .completed
            currentSnapshot = updateSnapshot(currentSnapshot, pingSummary: pingSummary)
            snapshot = currentSnapshot

            // Step 2: 哪里坏 (Two-phase traceroute + ICMP hop sampling)
            step2PathStatus = .running
            let (hops, mtrDiagnosis) = try await runStep2Path(runID: runID, targetIP: targetIP, interface: validInterface)
            guard activeRunID == runID, !Task.isCancelled else { throw CancellationError() }
            step2PathStatus = .completed
            currentSnapshot = updateSnapshot(currentSnapshot, mtrHops: hops, mtrDiagnosis: mtrDiagnosis)
            snapshot = currentSnapshot

            // Step 3: 开什么 (Port check)
            step3PortStatus = .running
            let nmapResult = try await runStep3Ports(
                runID: runID,
                targetInput: validatedTarget,
                targetIP: targetIP,
                normalizedPorts: normalizedPorts,
                expandedPorts: expandedPorts,
                interface: validInterface
            )
            guard activeRunID == runID, !Task.isCancelled else { throw CancellationError() }
            step3PortStatus = .completed
            currentSnapshot = updateSnapshot(currentSnapshot, nmapResult: nmapResult)
            snapshot = currentSnapshot

            // Step 4: Four-layer conclusion & false-positive checks
            step4ConclusionStatus = .running
            let conclusion = Self.buildConclusion(
                targetInput: validatedTarget,
                targetIP: targetIP,
                interface: validInterface,
                localContext: localContext,
                ping: pingSummary,
                mtrDiagnosis: mtrDiagnosis,
                nmapResult: nmapResult,
                requestedPortCount: expandedPorts.count
            )
            guard activeRunID == runID, !Task.isCancelled else { throw CancellationError() }
            step4ConclusionStatus = .completed
            snapshot = updateSnapshot(currentSnapshot, conclusion: conclusion)
        } catch is CancellationError {
            guard activeRunID == runID else { return }
            errorMessage = "联合诊断已取消。"
        } catch ProcessRunnerError.cancelled {
            guard activeRunID == runID else { return }
            errorMessage = "联合诊断已取消。"
        } catch {
            guard activeRunID == runID else { return }
            if step1PingStatus == .running { step1PingStatus = .failed }
            if step2PathStatus == .running { step2PathStatus = .failed }
            if step3PortStatus == .running { step3PortStatus = .failed }
            if step4ConclusionStatus == .running { step4ConclusionStatus = .failed }
            errorMessage = error.localizedDescription
        }
    }

    private func runStep1Ping(runID: UUID, targetIP: String, interface: String?) async throws -> JointPingSummary {
        let localSession = try ICMPProberSession(interface: interface, maxPacketsPerSecond: 100)
        defer {
            localSession.close()
            if self.activeRunID == runID, self.activeICMPSession === localSession {
                self.activeICMPSession = nil
            }
        }
        guard activeRunID == runID, !Task.isCancelled else { throw CancellationError() }
        activeICMPSession = localSession

        var stats = RollingPingStats(bufferCapacity: 20)
        for seq in 1...10 {
            guard activeRunID == runID, !Task.isCancelled else { throw CancellationError() }
            let outcome = try await localSession.probe(toIPv4: targetIP, token: 0x4A4F494E, probeSeq: UInt32(seq), timeout: 1.0)
            stats.recordICMPOutcome(outcome, seq: seq)
            if seq < 10 {
                try await Task.sleep(nanoseconds: 80_000_000)
            }
        }

        return JointPingSummary(
            targetIP: targetIP,
            sent: stats.sent,
            received: stats.received,
            lossPercent: stats.lossPercent,
            minMs: stats.minMs,
            avgMs: stats.avgMs,
            maxMs: stats.maxMs,
            stdDevMs: stats.stdDevMs
        )
    }

    private func runStep2Path(runID: UUID, targetIP: String, interface: String?) async throws -> ([MTRHopItem], MTRDiagnosis) {
        guard let tracerouteURL = ToolLocator.find("traceroute") else {
            throw ProcessRunnerError.invalidExecutable("/usr/sbin/traceroute")
        }

        var args = ["-n", "-q", "1", "-w", "1", "-m", "30"]
        if let interface {
            args.append(contentsOf: ["-i", interface])
        }
        args.append(contentsOf: ["--", targetIP])

        let localHandle = ProcessHandle()
        guard activeRunID == runID, !Task.isCancelled else { throw CancellationError() }
        activeProcessHandle = localHandle
        defer {
            localHandle.clear()
            if self.activeRunID == runID, self.activeProcessHandle === localHandle {
                self.activeProcessHandle = nil
            }
        }
        let traceOutput: String
        do {
            let res = try await SafeProcessRunner.run(executableURL: tracerouteURL, arguments: args, timeout: 25.0, handle: localHandle)
            traceOutput = res.stdoutString
        } catch ProcessRunnerError.timedOut(_, let partial) {
            traceOutput = partial?.stdoutString ?? ""
        }
        if activeRunID == runID, activeProcessHandle === localHandle {
            activeProcessHandle = nil
        }
        guard activeRunID == runID, !Task.isCancelled else { throw CancellationError() }

        var hops = MTRHopSampling.discoveredHops(traceOutput, targetIP: targetIP, capacity: 20)
        guard hops.contains(where: { $0.ip != nil }) else {
            return (hops, MTRDiagnostics.analyze(hops: hops))
        }

        let localSession = try ICMPProberSession(interface: interface, maxPacketsPerSecond: 100)
        defer {
            localSession.close()
            if self.activeRunID == runID, self.activeICMPSession === localSession {
                self.activeICMPSession = nil
            }
        }
        guard activeRunID == runID, !Task.isCancelled else { throw CancellationError() }
        activeICMPSession = localSession

        for round in 1...5 {
            guard activeRunID == runID, !Task.isCancelled else { throw CancellationError() }
            let outcomes = await MTRHopSampling.probeRound(
                hops: hops, session: localSession, round: round, tokenPrefix: 0x4A4D5400, timeout: 0.9
            )
            guard activeRunID == runID, !Task.isCancelled else { throw CancellationError() }
            MTRHopSampling.record(outcomes, round: round, in: &hops)
            if round < 5 {
                try await Task.sleep(nanoseconds: 120_000_000)
            }
        }

        return (hops, MTRDiagnostics.analyze(hops: hops))
    }

    private func runStep3Ports(
        runID: UUID,
        targetInput: String,
        targetIP: String,
        normalizedPorts: String,
        expandedPorts: [UInt16],
        interface: String?
    ) async throws -> NmapScanResult {
        if let nmapURL = ToolLocator.find("nmap") {
            var args = ["-n", "-sT", "-p", normalizedPorts]
            if let interface {
                args.append(contentsOf: ["-e", interface])
            }
            args.append(contentsOf: ["-oX", "-", "--", targetIP])
            let localHandle = ProcessHandle()
            guard activeRunID == runID, !Task.isCancelled else { throw CancellationError() }
            activeProcessHandle = localHandle
            defer {
                localHandle.clear()
                if self.activeRunID == runID, self.activeProcessHandle === localHandle {
                    self.activeProcessHandle = nil
                }
            }
            let output = try await SafeProcessRunner.run(executableURL: nmapURL, arguments: args, timeout: 60.0, handle: localHandle)
            if activeRunID == runID, activeProcessHandle === localHandle {
                activeProcessHandle = nil
            }
            guard activeRunID == runID, !Task.isCancelled else { throw CancellationError() }
            return try NmapXMLParser.parseProcessOutput(output)
        }

        let start = DispatchTime.now().uptimeNanoseconds
        let hosts = try await TCPConnectFallbackProber.scan(
            hosts: [(targetInput, targetIP)],
            ports: expandedPorts,
            interface: interface
        )
        guard activeRunID == runID, !Task.isCancelled else { throw CancellationError() }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000.0
        return NmapScanResult(
            commandLine: "内置 TCP Connect 探测 -p \(normalizedPorts) -- \(targetIP)",
            engineLabel: "内置 TCP Connect 探测（未安装 nmap）",
            usedFallback: true,
            elapsedSeconds: elapsed,
            summary: String(format: "已完成 %d 个端口核验（耗时 %.2f 秒）。", expandedPorts.count, elapsed),
            hosts: hosts
        )
    }

    private func updateSnapshot(
        _ base: JointDiagnosisSnapshot,
        pingSummary: JointPingSummary? = nil,
        mtrHops: [MTRHopItem]? = nil,
        mtrDiagnosis: MTRDiagnosis? = nil,
        nmapResult: NmapScanResult? = nil,
        conclusion: JointDiagnosisConclusion? = nil
    ) -> JointDiagnosisSnapshot {
        var commands = base.equivalentCommands
        if let nmapResult, !nmapResult.usedFallback, !nmapResult.commandLine.isEmpty {
            commands.append(nmapResult.commandLine)
        }
        return JointDiagnosisSnapshot(
            id: base.id,
            timestamp: base.timestamp,
            targetInput: base.targetInput,
            resolvedIP: base.resolvedIP,
            portSpec: base.portSpec,
            interface: base.interface,
            localContext: base.localContext,
            equivalentCommands: commands,
            pingSummary: pingSummary ?? base.pingSummary,
            mtrHops: mtrHops ?? base.mtrHops,
            mtrDiagnosis: mtrDiagnosis ?? base.mtrDiagnosis,
            nmapResult: nmapResult ?? base.nmapResult,
            conclusion: conclusion ?? base.conclusion
        )
    }

    static func buildConclusion(
        targetInput: String,
        targetIP: String,
        interface: String?,
        localContext: LocalNetworkContext,
        ping: JointPingSummary,
        mtrDiagnosis: MTRDiagnosis,
        nmapResult: NmapScanResult,
        requestedPortCount: Int? = nil
    ) -> JointDiagnosisConclusion {
        let pingFinding: String
        let reachabilityLayer: String
        if let loss = ping.sampledLossPercent {
            pingFinding = ping.received > 0
                ? "直 Ping 收到 \(ping.received)/\(ping.sent) 次 ICMP 应答"
                : "直 Ping 已发送 \(ping.sent) 次，未收到 ICMP 应答"
            let lossText = String(format: "丢包 %.1f%%", loss)
            let latency = [ping.avgMs.map { String(format: "平均 %.2f ms", $0) },
                           ping.stdDevMs.map { String(format: "抖动 %.2f ms", $0) }]
                .compactMap { $0 }
            reachabilityLayer = ([pingFinding, lossText] + latency).joined(separator: "，") + "。"
        } else {
            pingFinding = "直 Ping 无有效样本"
            reachabilityLayer = "\(pingFinding)（发送 0 次）。"
        }

        let pathLayer = "\(mtrDiagnosis.title)。\(mtrDiagnosis.detail)"
        let pathFinding: String
        switch mtrDiagnosis.severity {
        case .partialBlind:
            pathFinding = "逐跳证据不足。\(mtrDiagnosis.detail)"
        case .targetUnreachable:
            pathFinding = "逐跳阶段未收到已采样目标的 ICMP 应答。"
        case .pathDegraded:
            pathFinding = "逐跳采样观察到应答质量异常，原因待核对。"
        case .rateLimitedIntermediate:
            pathFinding = "逐跳采样观察到中间跳应答偏差。"
        case .healthy:
            pathFinding = "逐跳样本未见持续性应答异常。"
        }

        let ports = nmapResult.hosts.filter { $0.address == targetIP }.flatMap(\.ports)
        let states = Dictionary(grouping: ports, by: \.state)
        let stateOrder: [NmapPortEntry.PortState] = [.open, .closed, .filtered, .openFiltered, .closedFiltered, .unfiltered, .unknown]
        let portFinding = stateOrder.compactMap { state -> String? in
            guard let entries = states[state] else { return nil }
            let label = state == .filtered ? "过滤或未响应" : state.badgeText
            return "\(label) \(entries.count) 个"
        }.joined(separator: "、")
        let serviceFinding = ports.isEmpty ? "未采集到目标端口状态" : "端口结果 \(portFinding)"
        let capturedPortCount = Set(ports.map(\.id)).count
        let serviceLayer: String
        if let requestedPortCount, capturedPortCount < requestedPortCount {
            serviceLayer = "\(serviceFinding)。请求 \(requestedPortCount) 个端口，取得 \(capturedPortCount) 个独立端口状态，其余状态未知。"
        } else {
            serviceLayer = "\(serviceFinding)。"
        }

        let targetLabel = targetInput == targetIP ? targetIP : "\(targetInput)（\(targetIP)）"
        let overallSummary = "目标 \(targetLabel)。\(pingFinding)。\(serviceFinding)。\(pathFinding)"
        let checks = [
            "直 Ping 与 TCP 端口属于独立取证。开放端口说明本次 TCP 连接成功，关闭和过滤状态需结合扫描原因与监听情况。",
            "逐跳 ICMP 应答反映探针结果。星号表示跳点地址未知，目标应答与转发故障位置需分别核对。",
            localContext.diagnosticRouteScope(interface: interface)
        ]

        return JointDiagnosisConclusion(
            reachabilityLayer: reachabilityLayer,
            pathLayer: pathLayer,
            serviceLayer: serviceLayer,
            overallSummary: overallSummary,
            falsePositiveChecks: checks
        )
    }

    // MARK: - Preview Fixture

    static func sampleFixture() -> JointDiagnosisStore {
        let store = JointDiagnosisStore()
        store.targetInput = "10.20.88.10"
        store.portSpec = "22,443,10050"
        store.selectedInterface = "en8"
        store.step1PingStatus = .completed
        store.step2PathStatus = .completed
        store.step3PortStatus = .completed
        store.step4ConclusionStatus = .completed

        let context = LocalNetworkContext(
            capturedAt: Date(),
            defaultExitDescription: "Wi-Fi（en0）",
            defaultExitDevice: "en0",
            primaryIPv4: "192.168.10.25",
            interfaces: [
                LocalInterfaceSnapshot(serviceName: "Wi-Fi", device: "en0", ipv4Address: "192.168.10.25", subnetMask: "255.255.255.0", router: "192.168.10.1", isWiFi: true, isWired: false, linkActive: true),
                LocalInterfaceSnapshot(serviceName: "USB 千兆以太网", device: "en8", ipv4Address: "10.20.1.50", subnetMask: "255.255.255.0", router: "", isWiFi: false, isWired: true, linkActive: true)
            ]
        )
        let ping = JointPingSummary(targetIP: "10.20.88.10", sent: 10, received: 10, lossPercent: 0.0, minMs: 2.8, avgMs: 3.4, maxMs: 4.5, stdDevMs: 0.52)
        let mtrFixture = MTRStore.sampleFixture()
        let nmapFixture = NmapStore.sampleFixture()
        let conclusion = buildConclusion(
            targetInput: "10.20.88.10",
            targetIP: "10.20.88.10",
            interface: "en8",
            localContext: context,
            ping: ping,
            mtrDiagnosis: mtrFixture.diagnosis!,
            nmapResult: nmapFixture.result!,
            requestedPortCount: 3
        )

        store.snapshot = JointDiagnosisSnapshot(
            id: UUID(),
            timestamp: Date(),
            targetInput: "10.20.88.10",
            resolvedIP: "10.20.88.10",
            portSpec: "22,443,10050",
            interface: "en8",
            localContext: context,
            equivalentCommands: [
                "ping -c 10 -b en8 10.20.88.10",
                "/usr/sbin/traceroute -n -q 1 -w 1 -m 30 -i en8 -- 10.20.88.10",
                "nmap -n -sT -p 22,443,10050 -e en8 -oX - -- 10.20.88.10"
            ],
            pingSummary: ping,
            mtrHops: mtrFixture.hops,
            mtrDiagnosis: mtrFixture.diagnosis,
            nmapResult: nmapFixture.result,
            conclusion: conclusion
        )
        return store
    }
}
