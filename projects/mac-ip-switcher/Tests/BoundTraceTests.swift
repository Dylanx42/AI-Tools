import Darwin
import Foundation

func testBoundTrace() {
    let expired = TracerouteHop(hop: 1, ip: "203.0.113.9", hostname: nil, rttMs: 2, reachedTarget: false)
    precondition(!MTRHopSampling.item(expired, targetIP: "203.0.113.9", capacity: 1).isTarget)
    let target: [UInt8] = [203, 0, 113, 9]
    let local: [UInt8] = [192, 0, 2, 10]
    let router: [UInt8] = [198, 51, 100, 1]
    let probe = BoundTrace.Probe(
        targetAddress: 0xCB00_7109,
        identifier: 0xB711,
        sequence: 0x0201,
        magic: 0xAABB_CCDD_EEFF_1234,
        token: 0x4242_5010,
        sentNanos: 987_654_321
    )

    let outerHeaderLength = 28
    let innerHeaderLength = 24
    let innerIP = outerHeaderLength + ICMPPacketCodec.icmpHeaderLength
    let innerICMP = innerIP + innerHeaderLength
    let original = boundTraceIPv4Packet(
        source: local, destination: target, headerLength: innerHeaderLength, payload: probe.request
    )

    func timeExceeded(_ quote: Data, source: [UInt8]) -> Data {
        var payload = Data([11, 0, 0, 0, 0, 0, 0, 0])
        payload.append(quote)
        boundTraceSetChecksum(&payload, at: 2)
        return boundTraceIPv4Packet(
            source: source, destination: local, headerLength: outerHeaderLength, payload: payload
        )
    }

    let minimalQuote = original.prefix(innerHeaderLength + ICMPPacketCodec.icmpHeaderLength)
    let minimal = timeExceeded(minimalQuote, source: router)
    let hop = BoundTrace.Reply(sourceIP: "198.51.100.1", reachedTarget: false)
    precondition(BoundTrace.parseReply(minimal, for: probe) == hop, "两层 IPv4 均有选项时，最小引用应识别中间跳")
    precondition(BoundTrace.parseReply(timeExceeded(original, source: router), for: probe) == hop, "完整引用应识别中间跳")
    precondition(BoundTrace.parseReply(timeExceeded(minimalQuote, source: target), for: probe) ==
                 BoundTrace.Reply(sourceIP: "203.0.113.9", reachedTarget: false), "目标地址发出的超时报文不能结束追踪")

    for length in 0..<minimal.count {
        precondition(BoundTrace.parseReply(minimal.prefix(length), for: probe) == nil, "截断的 ICMP 引用 \(length) 应被拒绝")
    }

    let invalidQuoteFields: [(offset: Int, mask: UInt8, field: String)] = [
        (0, 0x20, "外层 IP 版本"),
        (0, 0x03, "外层 IHL 过小"),
        (9, 0x10, "外层 IP 协议"),
        (outerHeaderLength, 0x08, "外层 ICMP 类型"),
        (outerHeaderLength + 1, 0x01, "外层 ICMP code"),
        (innerIP, 0x20, "引用 IP 版本"),
        (innerIP, 0x02, "引用 IHL 过小"),
        (innerIP + 7, 0x01, "引用分片偏移"),
        (innerIP + 9, 0x10, "引用 IP 协议"),
        (innerIP + 19, 0x01, "引用目标地址"),
        (innerICMP, 0x08, "引用 ICMP 类型"),
        (innerICMP + 1, 0x01, "引用 ICMP code"),
        (innerICMP + 2, 0x01, "引用 ICMP 校验和"),
        (innerICMP + 5, 0x01, "引用 ICMP 标识符"),
        (innerICMP + 7, 0x01, "上一跳的序号"),
    ]
    for (offset, mask, field) in invalidQuoteFields {
        var wrong = minimal
        wrong[offset] ^= mask
        precondition(BoundTrace.parseReply(wrong, for: probe) == nil, "\(field)不匹配时应拒绝")
    }

    let echoHeaderLength = 20
    var echo = probe.request
    echo[0] = 0
    echo[4] ^= 0x80 // Echo Reply 允许系统改写标识符，会话凭据在完整载荷内。
    boundTraceSetChecksum(&echo, at: 2)
    let terminal = boundTraceIPv4Packet(source: target, destination: local, headerLength: echoHeaderLength, payload: echo)
    precondition(BoundTrace.parseReply(terminal, for: probe) ==
                 BoundTrace.Reply(sourceIP: "203.0.113.9", reachedTarget: true), "会话匹配的 Echo Reply 应结束追踪")
    let wrongSource = boundTraceIPv4Packet(source: router, destination: local, headerLength: echoHeaderLength, payload: echo)
    precondition(BoundTrace.parseReply(wrongSource, for: probe) == nil, "非目标地址的 Echo Reply 应被拒绝")
    precondition(BoundTrace.parseReply(terminal.dropLast(), for: probe) == nil, "载荷不完整的 Echo Reply 应被拒绝")

    let echoFields: [(offset: Int, field: String)] = [
        (1, "code"),
        (7, "头部序号"),
        (8, "magic"),
        (16, "token"),
        (20, "载荷序号"),
        (24, "发送时间戳"),
    ]
    for (offset, field) in echoFields {
        var wrong = echo
        wrong[offset] ^= 1
        boundTraceSetChecksum(&wrong, at: 2)
        let packet = boundTraceIPv4Packet(source: target, destination: local, headerLength: echoHeaderLength, payload: wrong)
        precondition(BoundTrace.parseReply(packet, for: probe) == nil, "Echo Reply 的 \(field) 不匹配时应拒绝")
    }

    print("PASS BoundTrace 最小及完整引用、多层 IPv4 选项、无关应答和终点会话匹配")
}

private func boundTraceIPv4Packet(
    source: [UInt8],
    destination: [UInt8],
    headerLength: Int,
    payload: Data
) -> Data {
    let totalLength = headerLength + payload.count
    var packet = Data(repeating: 0, count: headerLength)
    packet[0] = 0x40 | UInt8(headerLength / 4)
    packet[2] = UInt8(totalLength >> 8)
    packet[3] = UInt8(truncatingIfNeeded: totalLength)
    packet[8] = 64
    packet[9] = UInt8(IPPROTO_ICMP)
    packet.replaceSubrange(12..<16, with: source)
    packet.replaceSubrange(16..<20, with: destination)
    for offset in 20..<headerLength {
        packet[offset] = 1
    }
    boundTraceSetChecksum(&packet, at: 10)
    packet.append(payload)
    return packet
}

private func boundTraceSetChecksum(_ data: inout Data, at offset: Int) {
    data[offset] = 0
    data[offset + 1] = 0
    let checksum = ICMPPacketCodec.checksum(data)
    data[offset] = UInt8(checksum >> 8)
    data[offset + 1] = UInt8(truncatingIfNeeded: checksum)
}
