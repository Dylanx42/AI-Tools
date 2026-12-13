import Darwin
import Foundation

struct ParsedICMPReply: Equatable, Sendable {
    let sourceIP: String
    let icmpType: UInt8
    let icmpCode: UInt8
    let token: UInt32
    let probeSeq: UInt32
    let sentTimestampNanos: UInt64
}

enum ICMPProbeOutcome: Equatable, Sendable {
    case reply(rttMs: Double, sourceIP: String)
    case timeout
    case unreachable(errno: Int32)
}

enum ICMPProberError: LocalizedError, Equatable {
    case socketCreationFailed(Int32)
    case socketOptionFailed(String, Int32)
    case invalidTargetIP(String)
    case duplicateProbeSuperseded
    case sessionClosed
    case selfTestFailed(String)

    var errorDescription: String? {
        switch self {
        case .socketCreationFailed(let code):
            return "无法创建无特权 ICMP 套接字（errno \(code)：\(String(cString: strerror(code)))）。"
        case .socketOptionFailed(let step, let code):
            return "配置 ICMP 套接字 \(step) 失败（errno \(code)：\(String(cString: strerror(code)))）。"
        case .invalidTargetIP(let ip):
            return "ICMP 探测目标必须是合法 IPv4 地址：\(ip)。"
        case .duplicateProbeSuperseded:
            return "同一探测序号已被新请求覆盖，旧探测已取消。"
        case .sessionClosed:
            return "ICMP 探测会话已关闭。"
        case .selfTestFailed(let reason):
            return "ICMP 环回自检失败：\(reason)。"
        }
    }
}

enum ICMPPacketCodec {
    static let icmpHeaderLength = 8
    static let payloadLength = 24
    static let totalEchoRequestLength = icmpHeaderLength + payloadLength

    static func checksum(_ data: Data) -> UInt16 {
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else {
                return 0xFFFF
            }
            var sum: UInt32 = 0
            var index = 0
            let count = raw.count
            while index + 1 < count {
                let word = (UInt32(base[index]) << 8) | UInt32(base[index + 1])
                sum &+= word
                index += 2
            }
            if index < count {
                sum &+= UInt32(base[index]) << 8
            }
            while (sum >> 16) != 0 {
                sum = (sum & 0xFFFF) + (sum >> 16)
            }
            return ~UInt16(sum & 0xFFFF)
        }
    }

    static func buildEchoRequest(
        identifier: UInt16,
        sequence: UInt16,
        magic: UInt64,
        token: UInt32,
        probeSeq: UInt32,
        timestampNanos: UInt64
    ) -> Data {
        var packet = Data(capacity: totalEchoRequestLength)
        packet.append(8) // Type = Echo Request
        packet.append(0) // Code = 0
        packet.append(0) // Checksum placeholder
        packet.append(0)
        appendBigEndian(identifier, to: &packet)
        appendBigEndian(sequence, to: &packet)
        appendBigEndian(magic, to: &packet)
        appendBigEndian(token, to: &packet)
        appendBigEndian(probeSeq, to: &packet)
        appendBigEndian(timestampNanos, to: &packet)

        let csum = checksum(packet)
        packet[2] = UInt8((csum >> 8) & 0xFF)
        packet[3] = UInt8(csum & 0xFF)
        return packet
    }

    static func parseEchoReply(_ data: Data, expectedMagic: UInt64) -> ParsedICMPReply? {
        data.withUnsafeBytes { raw -> ParsedICMPReply? in
            guard raw.count >= 20 else { return nil }
            let bytes = raw.bindMemory(to: UInt8.self)
            guard (bytes[0] >> 4) == 4 else { return nil }
            let ihl = Int(bytes[0] & 0x0F) * 4
            guard ihl >= 20, raw.count >= ihl + icmpHeaderLength + payloadLength else {
                return nil
            }

            let sourceIP = "\(bytes[12]).\(bytes[13]).\(bytes[14]).\(bytes[15])"
            let icmpType = bytes[ihl]
            let icmpCode = bytes[ihl + 1]
            // On Darwin SOCK_DGRAM IPPROTO_ICMP, kernel rewrites ICMP identifier.
            // Correlate solely by magic + (token, probeSeq) in payload.
            guard icmpType == 0, icmpCode == 0 else { return nil }

            let payloadOffset = ihl + icmpHeaderLength
            let magic = readBigEndianUInt64(bytes, at: payloadOffset)
            guard magic == expectedMagic else { return nil }

            let token = readBigEndianUInt32(bytes, at: payloadOffset + 8)
            let probeSeq = readBigEndianUInt32(bytes, at: payloadOffset + 12)
            let sentTimestampNanos = readBigEndianUInt64(bytes, at: payloadOffset + 16)
            return ParsedICMPReply(
                sourceIP: sourceIP,
                icmpType: icmpType,
                icmpCode: icmpCode,
                token: token,
                probeSeq: probeSeq,
                sentTimestampNanos: sentTimestampNanos
            )
        }
    }

    private static func appendBigEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    private static func readBigEndianUInt32(_ bytes: UnsafeBufferPointer<UInt8>, at offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24) |
        (UInt32(bytes[offset + 1]) << 16) |
        (UInt32(bytes[offset + 2]) << 8) |
        UInt32(bytes[offset + 3])
    }

    private static func readBigEndianUInt64(_ bytes: UnsafeBufferPointer<UInt8>, at offset: Int) -> UInt64 {
        let hi = UInt64(readBigEndianUInt32(bytes, at: offset))
        let lo = UInt64(readBigEndianUInt32(bytes, at: offset + 4))
        return (hi << 32) | lo
    }
}

final class ICMPProberSession: @unchecked Sendable {
    private struct ProbeKey: Hashable {
        let token: UInt32
        let probeSeq: UInt32
    }

    private final class InflightProbe: @unchecked Sendable {
        let key: ProbeKey
        let targetIP: String
        var sentTimestampNanos: UInt64?
        var timeoutItem: DispatchWorkItem?
        var cancellation: ProbeCancellationState?
        var scheduledSendCancelled = false
        var completion: ((Result<ICMPProbeOutcome, Error>, UInt64?) -> Void)?

        init(key: ProbeKey, targetIP: String, completion: @escaping (Result<ICMPProbeOutcome, Error>, UInt64?) -> Void) {
            self.key = key
            self.targetIP = targetIP
            self.completion = completion
        }
    }

    final class ProbeCancellationState: @unchecked Sendable {
        private let lock = NSLock()
        private var isCancelled = false
        private var cancelAction: (() -> Void)?

        var cancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return isCancelled
        }

        // Serialize the final cancellation check and nonblocking send against pause/remove.
        func sendIfActive(_ send: () -> Int32) -> Int32? {
            lock.lock()
            defer { lock.unlock() }
            return isCancelled ? nil : send()
        }

        func register(_ action: @escaping () -> Void) {
            lock.lock()
            if isCancelled {
                lock.unlock()
                action()
                return
            }
            cancelAction = action
            lock.unlock()
        }

        func cancel() {
            lock.lock()
            guard !isCancelled else {
                lock.unlock()
                return
            }
            isCancelled = true
            let action = cancelAction
            cancelAction = nil
            lock.unlock()
            action?()
        }
    }

    private let fd: Int32
    private let ioQueue: DispatchQueue
    private let readSource: DispatchSourceRead
    private let magic: UInt64
    private let sessionIdentifier: UInt16
    private let minIntervalNanos: UInt64

    private var sequenceCounter: UInt16 = 0
    private var nextSendUptimeNanos: UInt64 = 0
    private var inflight: [ProbeKey: InflightProbe] = [:]
    private var closed = false

    init(interface: String? = nil, maxPacketsPerSecond: Int = 100) throws {
        let validatedInterface = try TargetValidator.validateInterface(interface)
        var ifIndex: UInt32 = 0
        if let validatedInterface {
            ifIndex = try TargetValidator.verifyLiveInterface(validatedInterface)
        }

        let sock = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP)
        guard sock >= 0 else {
            throw ICMPProberError.socketCreationFailed(errno)
        }

        let flags = fcntl(sock, F_GETFL, 0)
        guard flags >= 0, fcntl(sock, F_SETFL, flags | O_NONBLOCK) == 0 else {
            let err = errno
            Darwin.close(sock)
            throw ICMPProberError.socketOptionFailed("O_NONBLOCK", err)
        }

        var noSigPipe: Int32 = 1
        _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var rcvBuf: Int32 = 256 * 1024
        _ = setsockopt(sock, SOL_SOCKET, SO_RCVBUF, &rcvBuf, socklen_t(MemoryLayout<Int32>.size))

        if let validatedInterface {
            var idx = ifIndex
            guard setsockopt(sock, IPPROTO_IP, IP_BOUND_IF, &idx, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
                let err = errno
                Darwin.close(sock)
                throw ICMPProberError.socketOptionFailed("IP_BOUND_IF(\(validatedInterface))", err)
            }
        }

        self.fd = sock
        self.ioQueue = DispatchQueue(label: "local.dylan.ip-switcher.icmp.\(UUID().uuidString)", qos: .userInitiated)
        self.magic = UInt64.random(in: 1...UInt64.max)
        self.sessionIdentifier = UInt16(truncatingIfNeeded: getpid())
        let pps = max(1, maxPacketsPerSecond)
        self.minIntervalNanos = UInt64(1_000_000_000 / pps)

        let source = DispatchSource.makeReadSource(fileDescriptor: sock, queue: ioQueue)
        self.readSource = source
        source.setEventHandler { [weak self] in
            self?.drainSocket()
        }
        source.setCancelHandler {
            Darwin.close(sock)
        }
        source.resume()
    }

    deinit {
        if !readSource.isCancelled {
            readSource.cancel()
        }
    }

    // Serialize a user marker with sendto, never between packet timestamp and transmission.
    @MainActor func sampleBoundary() -> (date: Date, uptime: UInt64) {
        ioQueue.sync { (Date(), DispatchTime.now().uptimeNanoseconds) }
    }

    func close() {
        ioQueue.async {
            self.shutdownOnQueue()
        }
    }

    func sendProbe(
        toIPv4 ip: String,
        token: UInt32,
        probeSeq: UInt32,
        timeout: TimeInterval = 1.0,
        completion: @escaping @Sendable (Result<ICMPProbeOutcome, Error>) -> Void
    ) {
        sendProbeInternal(
            toIPv4: ip,
            token: token,
            probeSeq: probeSeq,
            timeout: timeout,
            cancelState: nil,
            completion: { result, _ in completion(result) }
        )
    }

    private func sendProbeInternal(
        toIPv4 ip: String,
        token: UInt32,
        probeSeq: UInt32,
        timeout: TimeInterval,
        cancelState: ProbeCancellationState?,
        completion: @escaping @Sendable (Result<ICMPProbeOutcome, Error>, UInt64?) -> Void
    ) {
        if cancelState?.cancelled == true {
            completion(.failure(CancellationError()), nil)
            return
        }

        var addr = in_addr()
        guard validIP(ip), ip != "0.0.0.0",
              ip.withCString({ inet_pton(AF_INET, $0, &addr) }) == 1 else {
            completion(.failure(ICMPProberError.invalidTargetIP(ip)), nil)
            return
        }

        let targetSockAddr: sockaddr_in = {
            var s = sockaddr_in()
            s.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            s.sin_family = sa_family_t(AF_INET)
            s.sin_port = 0
            s.sin_addr = addr
            return s
        }()

        let key = ProbeKey(token: token, probeSeq: probeSeq)
        let boundedTimeout = max(0.05, timeout)

        ioQueue.async { [self] in
            if cancelState?.cancelled == true {
                completion(.failure(CancellationError()), nil)
                return
            }
            guard !self.closed else {
                completion(.failure(ICMPProberError.sessionClosed), nil)
                return
            }

            if let existing = self.inflight.removeValue(forKey: key) {
                self.finishEntry(existing, with: .failure(ICMPProberError.duplicateProbeSuperseded))
            }

            let entry = InflightProbe(key: key, targetIP: ip, completion: completion)
            entry.cancellation = cancelState
            self.inflight[key] = entry
            cancelState?.register { [weak self, weak entry] in
                guard let self, let entry else { return }
                self.cancelEntry(entry)
            }
            guard self.inflight[key] === entry, !entry.scheduledSendCancelled else {
                return
            }

            let nowNanos = DispatchTime.now().uptimeNanoseconds
            let scheduledNanos = max(nowNanos, self.nextSendUptimeNanos)
            self.nextSendUptimeNanos = scheduledNanos &+ self.minIntervalNanos

            if scheduledNanos <= nowNanos {
                self.transmit(entry: entry, sockaddr: targetSockAddr, timeout: boundedTimeout)
            } else {
                self.ioQueue.asyncAfter(deadline: DispatchTime(uptimeNanoseconds: scheduledNanos)) { [weak self] in
                    self?.transmit(entry: entry, sockaddr: targetSockAddr, timeout: boundedTimeout)
                }
            }
        }
    }

    func probe(
        toIPv4 ip: String,
        token: UInt32,
        probeSeq: UInt32,
        timeout: TimeInterval = 1.0
    ) async throws -> ICMPProbeOutcome {
        try await timedProbe(toIPv4: ip, token: token, probeSeq: probeSeq, timeout: timeout).outcome
    }

    // The timestamp comes from the actual send attempt, including rate-limit delays and retries.
    func timedProbe(toIPv4 ip: String, token: UInt32, probeSeq: UInt32, timeout: TimeInterval,
                    cancelState: ProbeCancellationState = ProbeCancellationState())
        async throws -> (outcome: ICMPProbeOutcome, sentAt: UInt64?) {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled || cancelState.cancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.sendProbeInternal(
                    toIPv4: ip,
                    token: token,
                    probeSeq: probeSeq,
                    timeout: timeout,
                    cancelState: cancelState
                ) { result, sentAt in
                    continuation.resume(with: result.map { (outcome: $0, sentAt: sentAt) })
                }
            }
        } onCancel: {
            cancelState.cancel()
        }
    }

    func probeRTT(
        toIPv4 ip: String,
        token: UInt32,
        probeSeq: UInt32,
        timeout: TimeInterval = 1.0
    ) async throws -> Double? {
        switch try await probe(toIPv4: ip, token: token, probeSeq: probeSeq, timeout: timeout) {
        case .reply(let rttMs, _):
            return rttMs
        case .timeout, .unreachable:
            return nil
        }
    }

    private final class SelfTestState: @unchecked Sendable {
        private let lock = NSLock()
        private var bestRTT: Double?
        private var lastError: Error?

        func record(_ result: Result<ICMPProbeOutcome, Error>) {
            lock.lock()
            switch result {
            case .success(.reply(let rttMs, _)):
                bestRTT = bestRTT.map { min($0, rttMs) } ?? rttMs
            case .failure(let error):
                lastError = error
            case .success(.timeout), .success(.unreachable):
                break
            }
            lock.unlock()
        }

        func snapshot() -> (rtt: Double?, error: Error?) {
            lock.lock()
            let values = (bestRTT, lastError)
            lock.unlock()
            return values
        }
    }

    static func loopbackSelfTest() throws -> Double {
        let session = try ICMPProberSession(maxPacketsPerSecond: 100)
        defer { session.close() }

        let group = DispatchGroup()
        let state = SelfTestState()

        for seq in UInt32(1)...UInt32(2) {
            group.enter()
            session.sendProbe(toIPv4: "127.0.0.1", token: 0x53454C46, probeSeq: seq, timeout: 1.0) { result in
                state.record(result)
                group.leave()
            }
        }

        let waitResult = group.wait(timeout: .now() + 2.5)
        let (rtt, err) = state.snapshot()

        if let rtt {
            return rtt
        }
        if waitResult == .timedOut {
            throw ICMPProberError.selfTestFailed("等待 127.0.0.1 Echo Reply 超时")
        }
        if let err {
            throw ICMPProberError.selfTestFailed(err.localizedDescription)
        }
        throw ICMPProberError.selfTestFailed("未收到 127.0.0.1 的有效 Echo Reply")
    }

    static func checksum(_ data: Data) -> UInt16 {
        ICMPPacketCodec.checksum(data)
    }

    static func buildEchoRequest(
        identifier: UInt16,
        sequence: UInt16,
        magic: UInt64,
        token: UInt32,
        probeSeq: UInt32,
        timestampNanos: UInt64
    ) -> Data {
        ICMPPacketCodec.buildEchoRequest(
            identifier: identifier,
            sequence: sequence,
            magic: magic,
            token: token,
            probeSeq: probeSeq,
            timestampNanos: timestampNanos
        )
    }

    static func parseEchoReply(_ data: Data, expectedMagic: UInt64) -> ParsedICMPReply? {
        ICMPPacketCodec.parseEchoReply(data, expectedMagic: expectedMagic)
    }

    private func cancelEntry(_ entry: InflightProbe) {
        ioQueue.async {
            self.completeEntry(entry, result: .failure(CancellationError()))
        }
    }

    private func transmit(entry: InflightProbe, sockaddr: sockaddr_in, timeout: TimeInterval) {
        sendPacket(entry: entry, sockaddr: sockaddr, timeout: timeout, retryOnBufferFull: true)
    }

    private func sendPacket(
        entry: InflightProbe,
        sockaddr: sockaddr_in,
        timeout: TimeInterval,
        retryOnBufferFull: Bool
    ) {
        guard !closed, !entry.scheduledSendCancelled, inflight[entry.key] === entry else {
            return
        }

        if entry.cancellation?.cancelled == true {
            completeEntry(entry, result: .failure(CancellationError()))
            return
        }
        sequenceCounter &+= 1
        let sentNanos = DispatchTime.now().uptimeNanoseconds
        entry.sentTimestampNanos = sentNanos
        let packet = ICMPPacketCodec.buildEchoRequest(
            identifier: sessionIdentifier,
            sequence: sequenceCounter,
            magic: magic,
            token: entry.key.token,
            probeSeq: entry.key.probeSeq,
            timestampNanos: sentNanos
        )

        var addrCopy = sockaddr
        func transmitDatagram() -> Int32 {
            let sent = packet.withUnsafeBytes { raw -> Int in
                withUnsafePointer(to: &addrCopy) { ptr in
                    ptr.withMemoryRebound(to: Darwin.sockaddr.self, capacity: 1) { saPtr in
                        Darwin.sendto(fd, raw.baseAddress, raw.count, 0, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            return sent < 0 ? errno : 0
        }
        let err: Int32
        if let cancellation = entry.cancellation {
            guard let result = cancellation.sendIfActive(transmitDatagram) else {
                completeEntry(entry, result: .failure(CancellationError()))
                return
            }
            err = result
        } else {
            err = transmitDatagram()
        }
        if err != 0 {
            if retryOnBufferFull && (err == ENOBUFS || err == EAGAIN || err == EWOULDBLOCK) {
                ioQueue.asyncAfter(deadline: .now() + .milliseconds(15)) { [weak self] in
                    self?.sendPacket(entry: entry, sockaddr: sockaddr, timeout: timeout, retryOnBufferFull: false)
                }
                return
            }
            completeEntry(entry, result: .success(.unreachable(errno: err)))
            return
        }

        armTimeout(for: entry, timeout: timeout)
    }

    private func armTimeout(for entry: InflightProbe, timeout: TimeInterval) {
        guard !closed, !entry.scheduledSendCancelled, inflight[entry.key] === entry else {
            return
        }
        let item = DispatchWorkItem { [weak self, weak entry] in
            guard let self, let entry else { return }
            self.completeEntry(entry, result: .success(.timeout))
        }
        entry.timeoutItem = item
        ioQueue.asyncAfter(deadline: .now() + timeout, execute: item)
    }

    private func drainSocket() {
        guard !closed else { return }
        var buffer = [UInt8](repeating: 0, count: 4096)
        while !closed {
            var srcAddr = sockaddr_storage()
            var srcLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let bytesRead = buffer.withUnsafeMutableBytes { raw -> Int in
                withUnsafeMutablePointer(to: &srcAddr) { addrPtr in
                    addrPtr.withMemoryRebound(to: Darwin.sockaddr.self, capacity: 1) { saPtr in
                        Darwin.recvfrom(fd, raw.baseAddress, raw.count, 0, saPtr, &srcLen)
                    }
                }
            }
            if bytesRead < 0 {
                if errno == EINTR { continue }
                break
            }
            if bytesRead == 0 { break }

            let recvNanos = DispatchTime.now().uptimeNanoseconds
            let packet = Data(buffer.prefix(bytesRead))
            guard let reply = ICMPPacketCodec.parseEchoReply(packet, expectedMagic: magic) else {
                continue
            }
            let key = ProbeKey(token: reply.token, probeSeq: reply.probeSeq)
            guard let current = inflight[key],
                  let expectedSentNanos = current.sentTimestampNanos,
                  expectedSentNanos == reply.sentTimestampNanos else {
                continue
            }
            let rttNanos = recvNanos >= reply.sentTimestampNanos ? (recvNanos - reply.sentTimestampNanos) : 0
            let rttMs = Double(rttNanos) / 1_000_000.0
            completeEntry(current, result: .success(.reply(rttMs: rttMs, sourceIP: reply.sourceIP)))
        }
    }

    private func finishEntry(_ entry: InflightProbe, with result: Result<ICMPProbeOutcome, Error>) {
        entry.scheduledSendCancelled = true
        entry.timeoutItem?.cancel()
        entry.timeoutItem = nil
        let completion = entry.completion
        entry.completion = nil
        completion?(result, entry.sentTimestampNanos)
    }

    private func completeEntry(_ entry: InflightProbe, result: Result<ICMPProbeOutcome, Error>) {
        guard let current = inflight[entry.key], current === entry else { return }
        inflight.removeValue(forKey: entry.key)
        finishEntry(entry, with: result)
    }

    private func shutdownOnQueue() {
        guard !closed else { return }
        closed = true
        let pending = Array(inflight.values)
        inflight.removeAll()
        for entry in pending {
            finishEntry(entry, with: .failure(ICMPProberError.sessionClosed))
        }
        if !readSource.isCancelled {
            readSource.cancel()
        }
    }
}
