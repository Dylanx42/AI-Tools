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

            let traceIfaceFlag = validInterface.map { " -i \($0)" } ?? ""
            let nmapIfaceFlag = validInterface.map { " -e \($0)" } ?? ""
            var commands = [
                "ping -c 10 \(targetIP)",
                "/usr/sbin/traceroute -n -q 1 -w 1 -m 30\(traceIfaceFlag) -- \(targetIP)"
            ]
            if ToolLocator.find("nmap") != nil {
                commands.append("nmap -n -sT -p \(normalizedPorts)\(nmapIfaceFlag) -oX - -- \(targetIP)")
            } else {
                commands.append("内置 TCP Connect 探测 -p \(normalizedPorts)\(validInterface.map { " (\($0))" } ?? "") -- \(targetIP)")
            }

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
                nmapResult: nmapResult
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
            let rtt = try await localSession.probeRTT(toIPv4: targetIP, token: 0x4A4F494E, probeSeq: UInt32(seq), timeout: 1.0)
            stats.record(seq: seq, rttMs: rtt)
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

        var discovered = TracerouteParser.parse(traceOutput)
        if discovered.isEmpty {
            discovered = [TracerouteHop(hop: 1, ip: targetIP, hostname: nil, rttMs: nil)]
        }

        var hops = discovered.map {
            MTRHopItem(hop: $0.hop, ip: $0.ip, hostname: $0.hostname, isTarget: $0.ip == targetIP, stats: RollingPingStats(bufferCapacity: 20))
        }
        if let last = hops.last, !last.isTarget, last.ip != targetIP {
            if last.ip != nil {
                hops.append(MTRHopItem(hop: last.hop + 1, ip: targetIP, isTarget: true, stats: RollingPingStats(bufferCapacity: 20)))
            } else {
                hops[hops.count - 1].isTarget = true
            }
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
            let results = await withTaskGroup(of: (Int, Double?).self) { group in
                for hop in hops {
                    guard let hopIP = hop.ip, validIP(hopIP) else { continue }
                    let hopNo = hop.hop
                    group.addTask {
                        let rtt = try? await localSession.probeRTT(
                            toIPv4: hopIP,
                            token: UInt32(0x4A4D5400 | UInt32(hopNo & 0xFF)),
                            probeSeq: UInt32(round),
                            timeout: 0.9
                        )
                        return (hopNo, rtt)
                    }
                }
                var out: [(Int, Double?)] = []
                for await pair in group { out.append(pair) }
                return out
            }
            guard activeRunID == runID, !Task.isCancelled else { throw CancellationError() }
            let rttMap = Dictionary(uniqueKeysWithValues: results)
            for idx in hops.indices {
                let rtt = hops[idx].ip != nil ? (rttMap[hops[idx].hop] ?? nil) : nil
                hops[idx].stats.record(seq: round, rttMs: rtt)
            }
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
            if !output.stdout.isEmpty {
                return try NmapXMLParser.parse(
                    output.stdout,
                    commandLine: ([nmapURL.path] + args).joined(separator: " "),
                    engineLabel: "nmap（原生 XML）"
                )
            }
            let msg = output.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            throw NmapScanError.processFailed(msg.isEmpty ? "nmap 端口核验失败（退出码 \(output.exitCode)）。" : msg)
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
        JointDiagnosisSnapshot(
            id: base.id,
            timestamp: base.timestamp,
            targetInput: base.targetInput,
            resolvedIP: base.resolvedIP,
            portSpec: base.portSpec,
            interface: base.interface,
            localContext: base.localContext,
            equivalentCommands: base.equivalentCommands,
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
        nmapResult: NmapScanResult
    ) -> JointDiagnosisConclusion {
        let reachabilityLayer: String
        if ping.received == 0 {
            reachabilityLayer = "ICMP 不可达（10/10 超时，丢包 100%）。"
        } else if ping.lossPercent > 0 {
            reachabilityLayer = String(
                format: "ICMP 部分可达（%d/%d 响应，丢包 %.1f%%，平均 %.2f ms，抖动 %.2f ms）。",
                ping.received, ping.sent, ping.lossPercent, ping.avgMs ?? 0, ping.stdDevMs ?? 0
            )
        } else {
            reachabilityLayer = String(
                format: "ICMP 连通稳定（%d/%d 响应，0%% 丢包，最小/平均/最大 %.2f/%.2f/%.2f ms）。",
                ping.received, ping.sent, ping.minMs ?? 0, ping.avgMs ?? 0, ping.maxMs ?? 0
            )
        }

        let pathLayer = "\(mtrDiagnosis.title)：\(mtrDiagnosis.detail)"

        let allPorts = nmapResult.hosts.first?.ports ?? []
        let openPorts = allPorts.filter { $0.state == .open }
        let closedPorts = allPorts.filter { $0.state == .closed }
        let filteredPorts = allPorts.filter { $0.state == .filtered || $0.state == .openFiltered }

        let serviceLayer: String
        if allPorts.isEmpty {
            serviceLayer = "未采集到端口状态。"
        } else {
            let openDesc = openPorts.isEmpty ? "无" : openPorts.map { "\($0.port)/\($0.serviceName.isEmpty ? $0.protocolName : $0.serviceName)" }.joined(separator: "、")
            serviceLayer = "开放 \(openPorts.count) 个（\(openDesc)），关闭 \(closedPorts.count) 个，过滤/无响应 \(filteredPorts.count) 个。"
        }

        let overallSummary: String
        if ping.received == 0 && !openPorts.isEmpty {
            overallSummary = "主机业务端口已连通（开放 \(openPorts.count) 个端口），但 ICMP 全部无响应，属典型的禁 Ping 策略或安全组屏蔽 ICMP。"
        } else if ping.received == 0 && !closedPorts.isEmpty {
            overallSummary = "目标对端口返回 RST（关闭），网络三层可达但对应服务未监听，且主机可能屏蔽了 ICMP Echo。"
        } else if ping.received == 0 && openPorts.isEmpty && closedPorts.isEmpty {
            overallSummary = "ICMP 与目标 TCP 端口均无任何应答，请按 \(mtrDiagnosis.severity.label) 线索重点核查路由、出接口绑定（\(interface ?? localContext.defaultExitDescription)）及沿途防火墙。"
        } else if mtrDiagnosis.severity == .pathDegraded {
            overallSummary = "三层可通但路径存在劣化（\(mtrDiagnosis.title)），建议结合路径跳点与服务监听状态定位拥塞段。"
        } else if openPorts.isEmpty && !filteredPorts.isEmpty {
            overallSummary = "三层 ICMP 连通正常，但探测端口均被过滤或无响应，重点检查目标主机防火墙 / 安全组入站规则。"
        } else if openPorts.isEmpty && !closedPorts.isEmpty {
            overallSummary = "三层网络及路径健康，但被测端口均处于关闭状态，请检查目标主机对应进程是否启动及监听地址（是否仅监听 127.0.0.1）。"
        } else {
            overallSummary = "目标 \(targetInput)（\(targetIP)）三层连通、路径及所测业务端口均存在有效响应。"
        }

        var checks = [
            "误判核对 1（ICMP 无响应 ≠ 主机断电）：若端口返回开放或 RST（closed），说明主机在线且三层可达，仅 ICMP Echo 被防火墙或内核策略丢弃。",
            "误判核对 2（单跳丢包 ≠ 端到端故障）：MTR 中间某跳丢包或高延迟而终点 0% 丢包，通常是路由器控制面 ICMP 限速，不影响转发平面。",
            "误判核对 3（filtered / closed 需结合上下文核实）：本机出接口为「\(interface ?? (localContext.defaultExitDevice ?? "自动"))」，请同时核对源地址回程路由、对端 ACL/防火墙及服务监听网卡。"
        ]
        if let selected = interface, let defaultDev = localContext.defaultExitDevice, selected != defaultDev {
            checks[2] += " 注意：当前指定出接口 \(selected) 与默认出口 \(defaultDev) 不同，跨网段目标需确认存在对应明细静态路由。"
        }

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
            nmapResult: nmapFixture.result!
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
                "ping -c 10 10.20.88.10",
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
