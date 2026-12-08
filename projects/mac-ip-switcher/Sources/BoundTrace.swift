import Darwin
import Foundation
import os

enum BoundTrace {
    struct Probe {
        let targetAddress: UInt32
        let magic: UInt64
        let token: UInt32
        let sequence: UInt16
        let sentNanos: UInt64
        let request: Data

        init(targetAddress: UInt32, identifier: UInt16, sequence: UInt16, magic: UInt64, token: UInt32, sentNanos: UInt64) {
            self.targetAddress = targetAddress
            self.magic = magic
            self.token = token
            self.sequence = sequence
            self.sentNanos = sentNanos
            self.request = ICMPPacketCodec.buildEchoRequest(
                identifier: identifier,
                sequence: sequence,
                magic: magic,
                token: token,
                probeSeq: UInt32(sequence),
                timestampNanos: sentNanos
            )
        }
    }

    struct Reply: Equatable {
        let sourceIP: String
        let reachedTarget: Bool
    }

    private struct SocketIOError: LocalizedError {
        let operation: String
        let code: Int32

        var errorDescription: String? {
            "ICMP 逐跳发现 \(operation) 失败（errno \(code)：\(String(cString: strerror(code)))）。"
        }
    }

    private static let timeoutNanos: UInt64 = 1_000_000_000
    private static let minimumSendIntervalNanos: UInt64 = 50_000_000
    private static let cancellationPollMilliseconds: UInt64 = 25

    /// 每跳完成后在后台队列按 TTL 顺序调用 onHop。
    static func discover(
        targetIP: String,
        interface: String,
        onHop: @escaping @Sendable (TracerouteHop) -> Void
    ) async throws -> [TracerouteHop] {
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let hops: [TracerouteHop] = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(with: Result {
                        try run(targetIP: targetIP, interface: interface, onHop: onHop, cancelled: cancelled)
                    })
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
        try Task.checkCancellation()
        return hops
    }

    private static func run(
        targetIP: String,
        interface: String,
        onHop: @Sendable (TracerouteHop) -> Void,
        cancelled: OSAllocatedUnfairLock<Bool>
    ) throws -> [TracerouteHop] {
        try checkCancellation(cancelled)

        var destination = sockaddr_in()
        destination.sin_family = sa_family_t(AF_INET)
        let destinationLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        destination.sin_len = UInt8(destinationLength)
        guard !targetIP.utf8.contains(0), inet_pton(AF_INET, targetIP, &destination.sin_addr) == 1 else {
            throw ICMPProberError.invalidTargetIP(targetIP)
        }
        let targetAddress = UInt32(bigEndian: destination.sin_addr.s_addr)
        var interfaceIndex = try TargetValidator.verifyLiveInterface(interface)

        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP)
        guard fd >= 0 else {
            throw ICMPProberError.socketCreationFailed(errno)
        }
        defer { Darwin.close(fd) }

        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw ICMPProberError.socketOptionFailed("O_NONBLOCK", errno)
        }
        guard setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &interfaceIndex, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
            throw ICMPProberError.socketOptionFailed("IP_BOUND_IF(\(interface))", errno)
        }

        var receiveBufferSize: Int32 = 256 * 1024
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &receiveBufferSize, socklen_t(MemoryLayout<Int32>.size))
        var receiveBuffer = [UInt8](repeating: 0, count: 4096)

        let identifier = UInt16.random(in: 1...UInt16.max)
        let firstSequence = UInt16.random(in: 0...UInt16.max)
        let magic = UInt64.random(in: 1...UInt64.max)
        let token = UInt32.random(in: 0...UInt32.max)
        var hops: [TracerouteHop] = []
        var nextSendNanos: UInt64 = 0

        for hopNumber in 1...30 {
            let now = DispatchTime.now().uptimeNanoseconds
            if now < nextSendNanos {
                Thread.sleep(forTimeInterval: Double(nextSendNanos - now) / 1_000_000_000)
            }
            try checkCancellation(cancelled)

            var ttl = Int32(hopNumber)
            guard setsockopt(fd, IPPROTO_IP, IP_TTL, &ttl, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                throw ICMPProberError.socketOptionFailed("IP_TTL", errno)
            }

            let sentNanos = DispatchTime.now().uptimeNanoseconds
            let probe = Probe(
                targetAddress: targetAddress,
                identifier: identifier,
                sequence: firstSequence &+ UInt16(hopNumber - 1),
                magic: magic,
                token: token,
                sentNanos: sentNanos
            )
            let sent = probe.request.withUnsafeBytes { raw in
                withUnsafePointer(to: &destination) { address in
                    address.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                        Darwin.sendto(fd, raw.baseAddress, raw.count, 0, socketAddress, destinationLength)
                    }
                }
            }
            guard sent >= 0 else { throw SocketIOError(operation: "sendto", code: errno) }
            guard sent == probe.request.count else { throw SocketIOError(operation: "sendto", code: EIO) }
            nextSendNanos = sentNanos + minimumSendIntervalNanos

            let response = try waitForReply(fd, probe: probe, buffer: &receiveBuffer, cancelled: cancelled)
            try checkCancellation(cancelled)
            let hop = TracerouteHop(
                hop: hopNumber,
                ip: response?.reply.sourceIP,
                hostname: nil,
                rttMs: response.map { Double($0.receivedNanos - sentNanos) / 1_000_000 },
                reachedTarget: response?.reply.reachedTarget ?? false
            )
            hops.append(hop)
            onHop(hop)
            if response?.reply.reachedTarget == true { break }
        }
        return hops
    }

    private static func waitForReply(
        _ fd: Int32,
        probe: Probe,
        buffer: inout [UInt8],
        cancelled: OSAllocatedUnfairLock<Bool>
    ) throws -> (reply: Reply, receivedNanos: UInt64)? {
        let deadline = probe.sentNanos + timeoutNanos
        while true {
            try checkCancellation(cancelled)
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { return nil }
            let remainingMilliseconds = (deadline - now + 999_999) / 1_000_000
            let waitMilliseconds = Int32(min(remainingMilliseconds, cancellationPollMilliseconds))
            var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&event, 1, waitMilliseconds)
            if ready < 0 {
                let code = errno
                if code == EINTR { continue }
                throw SocketIOError(operation: "poll", code: code)
            }
            guard ready > 0 else { continue }
            guard event.revents & Int16(POLLIN) != 0 else {
                throw SocketIOError(operation: "poll", code: event.revents & Int16(POLLNVAL) != 0 ? EBADF : EIO)
            }

            let count = buffer.withUnsafeMutableBytes { raw in
                Darwin.recv(fd, raw.baseAddress, raw.count, 0)
            }
            if count < 0 {
                let code = errno
                if code == EINTR || code == EAGAIN || code == EWOULDBLOCK { continue }
                throw SocketIOError(operation: "recv", code: code)
            }
            let receivedNanos = DispatchTime.now().uptimeNanoseconds
            guard receivedNanos < deadline else { return nil }
            if let reply = parseReply(Data(buffer.prefix(count)), for: probe) {
                return (reply, receivedNanos)
            }
        }
    }

    private static func checkCancellation(_ cancelled: OSAllocatedUnfairLock<Bool>) throws {
        if cancelled.withLock({ $0 }) { throw CancellationError() }
    }

    static func parseReply(_ packet: Data, for probe: Probe) -> Reply? {
        packet.withUnsafeBytes { raw -> Reply? in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard let icmp = icmpOffset(in: bytes, ipOffset: 0), bytes[icmp + 1] == 0 else { return nil }

            switch bytes[icmp] {
            case 11:
                let quotedIP = icmp + ICMPPacketCodec.icmpHeaderLength
                guard let quotedICMP = icmpOffset(in: bytes, ipOffset: quotedIP),
                      bytes[quotedIP + 6] & 0x1F == 0, bytes[quotedIP + 7] == 0,
                      ipv4Address(in: bytes, at: quotedIP + 16) == probe.targetAddress else { return nil }

                // TTL 超时报文至少引用原 ICMP 头，校验头中的类型、校验和、标识符和序号。
                let headerLength = ICMPPacketCodec.icmpHeaderLength
                guard bytes[quotedICMP..<(quotedICMP + headerLength)].elementsEqual(probe.request.prefix(headerLength)) else {
                    return nil
                }
                let sourceIP = "\(bytes[12]).\(bytes[13]).\(bytes[14]).\(bytes[15])"
                return Reply(sourceIP: sourceIP, reachedTarget: false)
            case 0:
                guard ipv4Address(in: bytes, at: 12) == probe.targetAddress,
                      bytes[icmp + 6] == probe.request[6], bytes[icmp + 7] == probe.request[7],
                      let reply = ICMPPacketCodec.parseEchoReply(packet, expectedMagic: probe.magic),
                      reply.token == probe.token, reply.probeSeq == UInt32(probe.sequence),
                      reply.sentTimestampNanos == probe.sentNanos else { return nil }
                return Reply(sourceIP: reply.sourceIP, reachedTarget: true)
            default:
                return nil
            }
        }
    }

    private static func icmpOffset(in bytes: UnsafeBufferPointer<UInt8>, ipOffset: Int) -> Int? {
        guard bytes.count - ipOffset >= 20, bytes[ipOffset] >> 4 == 4,
              bytes[ipOffset + 9] == UInt8(IPPROTO_ICMP) else { return nil }
        let headerLength = Int(bytes[ipOffset] & 0x0F) * 4
        let offset = ipOffset + headerLength
        guard headerLength >= 20, bytes.count - offset >= ICMPPacketCodec.icmpHeaderLength else { return nil }
        return offset
    }

    private static func ipv4Address(in bytes: UnsafeBufferPointer<UInt8>, at offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24) |
        (UInt32(bytes[offset + 1]) << 16) |
        (UInt32(bytes[offset + 2]) << 8) |
        UInt32(bytes[offset + 3])
    }
}
