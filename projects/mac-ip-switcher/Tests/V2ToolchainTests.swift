import Darwin
import Foundation

private func checkV2(_ condition: () throws -> Bool, _ message: String, line: UInt = #line) rethrows {
    if !(try condition()) {
        fatalError("V2ToolchainTests Line \(line): \(message)")
    }
}

private func checkV2(_ condition: @autoclosure () throws -> Bool, _ message: String, line: UInt = #line) {
    do {
        if !(try condition()) {
            fatalError("V2ToolchainTests Line \(line): \(message)")
        }
    } catch {
        fatalError("V2ToolchainTests Line \(line): \(message) — unexpected error \(error)")
    }
}

private func checkThrows<T>(_ message: String, line: UInt = #line, _ body: () throws -> T) {
    do {
        _ = try body()
        fatalError("V2ToolchainTests Line \(line): Expected throw for \(message)")
    } catch {}
}

private func checkThrowsError<E: Error & Equatable, T>(
    _ expected: E,
    _ message: String,
    line: UInt = #line,
    _ body: () throws -> T
) {
    do {
        _ = try body()
        fatalError("V2ToolchainTests Line \(line): Expected \(expected) for \(message)")
    } catch let error as E {
        if error != expected {
            fatalError("V2ToolchainTests Line \(line): \(message) — got \(error), expected \(expected)")
        }
    } catch {
        fatalError("V2ToolchainTests Line \(line): \(message) — unexpected error \(error)")
    }
}

// MARK: - 1. CIDR Expansion & /22 Guard

private func testCIDRExpansionAndLimit() throws {
    let slash32 = try CIDRExpander.parseCIDR("192.0.2.10/32")
    checkV2(slash32.prefix.bits == 32 && slash32.prefix.text == "192.0.2.10/32", "/32 prefix")
    checkV2(slash32.addresses == ["192.0.2.10"], "/32 addresses")

    let slash31 = try CIDRExpander.parseCIDR("192.0.2.11/31")
    checkV2(slash31.prefix.bits == 31 && slash31.prefix.text == "192.0.2.10/31", "/31 prefix normalization")
    checkV2(slash31.addresses == ["192.0.2.10", "192.0.2.11"], "/31 addresses")

    let slash24 = try CIDRExpander.parseCIDR("192.0.2.0/24")
    checkV2(slash24.prefix.bits == 24 && slash24.addresses.count == 254, "/24 host count")
    checkV2(slash24.addresses.first == "192.0.2.1" && slash24.addresses.last == "192.0.2.254", "/24 bounds")

    let slash22 = try CIDRExpander.parseCIDR("10.20.0.0/22")
    checkV2(slash22.prefix.bits == 22 && slash22.addresses.count == 1022 && slash22.addresses.count <= 1024, "/22 host count <= 1024")
    checkV2(slash22.addresses.first == "10.20.0.1" && slash22.addresses.last == "10.20.3.254", "/22 bounds")

    let rawList = """
    # 注释行应忽略
    192.0.2.2
    Core-SW.lab, 192.0.2.1; core-sw.lab
    192.0.2.0/30
    192.0.2.4/30
    192.0.2.2
    """
    let parsed = try CIDRExpander.parseTargetList(rawList)
    checkV2(parsed.rejected.isEmpty, "valid list should have no rejections")
    checkV2(
        parsed.targets == ["192.0.2.2", "Core-SW.lab", "192.0.2.1", "192.0.2.5", "192.0.2.6"],
        "target list deduplication & order preservation failed: \(parsed.targets)"
    )

    checkThrowsError(NetValidationError.cidrTooLarge(bits: 21), "reject /21") {
        try CIDRExpander.parseCIDR("10.20.0.0/21")
    }
    checkThrowsError(NetValidationError.cidrTooLarge(bits: 16), "reject /16") {
        try CIDRExpander.parseCIDR("10.20.0.0/16")
    }
    checkThrowsError(NetValidationError.cidrTooLarge(bits: 0), "reject /0") {
        try CIDRExpander.parseCIDR("10.20.0.0/0")
    }
    checkThrowsError(NetValidationError.disallowedAddress("0.0.0.0/24"), "reject 0.0.0.0/24") {
        try CIDRExpander.parseCIDR("0.0.0.0/24")
    }
    checkThrowsError(NetValidationError.leadingDashNotAllowed("CIDR 网段"), "reject -10.0.0.0/24") {
        try CIDRExpander.parseCIDR("-10.0.0.0/24")
    }
    for invalid in ["", "   ", "192.0.2.1", "192.0.2.0/33", "999.0.2.0/24", "192.0.2.0/abc", "192.0.2.0/-1", "10.0.0.0/24\0"] {
        checkThrows("invalid CIDR \(invalid)") { try CIDRExpander.parseCIDR(invalid) }
    }

    let mixed = try CIDRExpander.parseTargetList("10.0.0.0/21\n-10.0.0.0/24\n192.0.2.5")
    checkV2(mixed.targets == ["192.0.2.5"] && mixed.rejected.count == 2, "mixed target list rejection count")

    print("PASS V2 CIDR expansion (/32,/31,/24,/22), dedup/order and /21,/16,/0/invalid rejections")
}

// MARK: - 2. Target / Interface / Port Validation & Injection Defense

private func testValidationAndInjectionDefense() throws {
    checkV2(try TargetValidator.validateHostOrIP("127.0.0.1") == "127.0.0.1", "allow 127.0.0.1")
    checkV2(try TargetValidator.validateHostOrIP("192.0.2.42") == "192.0.2.42", "allow IPv4")
    checkV2(try TargetValidator.validateHostOrIP("  core-sw-01.lab.internal  ") == "core-sw-01.lab.internal", "allow RFC1123 host")
    checkV2(try TargetValidator.validateHostOrIP("localhost") == "localhost", "allow single-label RFC1123 host")

    for dashPayload in ["-oN", "--script=vuln", "-f", "-127.0.0.1"] {
        checkThrowsError(NetValidationError.leadingDashNotAllowed("目标主机或 IP"), "reject leading dash \(dashPayload)") {
            try TargetValidator.validateHostOrIP(dashPayload)
        }
    }
    checkThrowsError(NetValidationError.disallowedAddress("0.0.0.0"), "reject 0.0.0.0") {
        try TargetValidator.validateHostOrIP("0.0.0.0")
    }
    checkThrowsError(NetValidationError.emptyTarget, "reject empty target") {
        try TargetValidator.validateHostOrIP("   ")
    }
    for badChars in ["10.0.0.1 10.0.0.2", "host\"name", "host'name", "host;id", "host|cat", "host&id", "10.0.0.1\0foo"] {
        checkThrows("reject dangerous target \(badChars)") {
            try TargetValidator.validateHostOrIP(badChars)
        }
    }
    for badHost in ["999.1.2.3", "192.168.1", "-bad.example.com", "bad-.example.com", "a..b.com", String(repeating: "a", count: 64) + ".com"] {
        checkThrows("reject malformed host \(badHost)") {
            try TargetValidator.validateHostOrIP(badHost)
        }
    }

    // Interface validation
    checkV2(try TargetValidator.validateInterface(nil) == nil, "nil interface")
    checkV2(try TargetValidator.validateInterface("   ") == nil, "blank interface")
    checkV2(try TargetValidator.validateInterface("en0") == "en0", "valid interface en0")
    checkV2(try TargetValidator.validateInterface("vlan0.100") == "vlan0.100", "valid interface vlan0.100")
    checkThrowsError(NetValidationError.leadingDashNotAllowed("网络接口名称"), "reject -i") {
        try TargetValidator.validateInterface("-i")
    }
    for badIface in ["en0;id", "en0 id", "en0\0", "interface_name_too_long"] {
        checkThrows("reject invalid interface \(badIface)") {
            try TargetValidator.validateInterface(badIface)
        }
    }
    checkV2(try TargetValidator.verifyLiveInterface("lo0") != 0, "lo0 must exist on Darwin")
    checkThrowsError(NetValidationError.missingInterface("nonexistent99"), "reject missing live interface") {
        try TargetValidator.verifyLiveInterface("nonexistent99")
    }

    // Port validation & expansion
    let normalized = try TargetValidator.validatePortSpec("22, 443, 8000-8002, 443")
    checkV2(normalized == "22,443,8000-8002,443", "normalized port spec: \(normalized)")
    let expanded = try TargetValidator.expandPorts("22, 443, 8000-8002, 443")
    checkV2(expanded == [22, 443, 8000, 8001, 8002], "expanded deduplicated ports: \(expanded)")
    checkV2(try TargetValidator.expandPorts("1-1024", maxPorts: 1024).count == 1024, "max port count boundary 1024")

    checkThrowsError(NetValidationError.leadingDashNotAllowed("端口规则"), "reject -p") {
        try TargetValidator.validatePortSpec("-p")
    }
    checkThrowsError(NetValidationError.tooManyPorts(count: 1025, max: 1024), "reject port span > max") {
        try TargetValidator.expandPorts("1-1025", maxPorts: 1024)
    }
    for badPort in ["", "0", "65536", "70000", "100-50", "22;id", "22,,80", "22-", "1-2-3", "22\0"] {
        checkThrows("reject invalid port \(badPort)") {
            try TargetValidator.validatePortSpec(badPort)
        }
    }

    print("PASS V2 target/interface/port validation and option-injection defense")
}

// MARK: - 3. Darwin SOCK_DGRAM ICMP Codec, Loopback & RollingPingStats

private func appendBE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
    var big = value.bigEndian
    withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
}

private func buildSyntheticICMPReplyPacket(
    ihlBytes: Int,
    ipVersion: UInt8 = 4,
    sourceOctets: [UInt8] = [198, 51, 100, 77],
    icmpType: UInt8 = 0,
    icmpCode: UInt8 = 0,
    identifier: UInt16 = 0xDEAD,
    sequence: UInt16 = 1,
    magic: UInt64,
    token: UInt32,
    probeSeq: UInt32,
    timestampNanos: UInt64
) -> Data {
    precondition(ihlBytes >= 20 && ihlBytes % 4 == 0)
    precondition(sourceOctets.count == 4)

    let totalLen = ihlBytes + ICMPPacketCodec.icmpHeaderLength + ICMPPacketCodec.payloadLength
    var ipHeader = [UInt8](repeating: 0, count: ihlBytes)
    ipHeader[0] = (ipVersion << 4) | UInt8(ihlBytes / 4)
    ipHeader[2] = UInt8((totalLen >> 8) & 0xFF)
    ipHeader[3] = UInt8(totalLen & 0xFF)
    ipHeader[8] = 64 // TTL
    ipHeader[9] = UInt8(IPPROTO_ICMP)
    ipHeader[12] = sourceOctets[0]
    ipHeader[13] = sourceOctets[1]
    ipHeader[14] = sourceOctets[2]
    ipHeader[15] = sourceOctets[3]
    ipHeader[16] = 127
    ipHeader[17] = 0
    ipHeader[18] = 0
    ipHeader[19] = 1
    // Fill any IPv4 options (when ihlBytes > 20) with NOP (0x01)
    for idx in 20..<ihlBytes {
        ipHeader[idx] = 0x01
    }

    var icmp = Data(capacity: ICMPPacketCodec.icmpHeaderLength + ICMPPacketCodec.payloadLength)
    icmp.append(icmpType)
    icmp.append(icmpCode)
    icmp.append(0)
    icmp.append(0)
    appendBE(identifier, to: &icmp)
    appendBE(sequence, to: &icmp)
    appendBE(magic, to: &icmp)
    appendBE(token, to: &icmp)
    appendBE(probeSeq, to: &icmp)
    appendBE(timestampNanos, to: &icmp)

    let csum = ICMPPacketCodec.checksum(icmp)
    icmp[2] = UInt8((csum >> 8) & 0xFF)
    icmp[3] = UInt8(csum & 0xFF)

    var packet = Data(ipHeader)
    packet.append(icmp)
    return packet
}

private func testICMPCodecLoopbackAndStats() throws {
    let magic: UInt64 = 0xA1B2_C3D4_E5F6_0708
    let token: UInt32 = 0x1357_2468
    let probeSeq: UInt32 = 42
    let sentTS: UInt64 = 987_654_321_012

    // Verify Echo Request layout & RFC 1071 checksum invariant
    let request = ICMPPacketCodec.buildEchoRequest(
        identifier: 0x1234,
        sequence: 9,
        magic: magic,
        token: token,
        probeSeq: probeSeq,
        timestampNanos: sentTS
    )
    checkV2(request.count == ICMPPacketCodec.totalEchoRequestLength, "Echo Request length must be 32 bytes")
    checkV2(ICMPPacketCodec.checksum(request) == 0, "Echo Request RFC1071 checksum must verify to 0")

    // Standard 20-byte IPv4 header, identifier rewritten by kernel (0xCAFE != 0x1234)
    let reply20 = buildSyntheticICMPReplyPacket(
        ihlBytes: 20,
        sourceOctets: [198, 51, 100, 42],
        identifier: 0xCAFE,
        sequence: 9,
        magic: magic,
        token: token,
        probeSeq: probeSeq,
        timestampNanos: sentTS
    )
    let parsed20 = ICMPPacketCodec.parseEchoReply(reply20, expectedMagic: magic)
    checkV2(
        parsed20 == ParsedICMPReply(
            sourceIP: "198.51.100.42",
            icmpType: 0,
            icmpCode: 0,
            token: token,
            probeSeq: probeSeq,
            sentTimestampNanos: sentTS
        ),
        "20B IPv4 header Echo Reply parse failed"
    )

    // Variable 28-byte IPv4 header (including 8B IPv4 Options), identifier rewritten
    let reply28 = buildSyntheticICMPReplyPacket(
        ihlBytes: 28,
        sourceOctets: [203, 0, 113, 99],
        identifier: 0xBEEF,
        sequence: 9,
        magic: magic,
        token: token,
        probeSeq: probeSeq,
        timestampNanos: sentTS
    )
    let parsed28 = ICMPPacketCodec.parseEchoReply(reply28, expectedMagic: magic)
    checkV2(
        parsed28 == ParsedICMPReply(
            sourceIP: "203.0.113.99",
            icmpType: 0,
            icmpCode: 0,
            token: token,
            probeSeq: probeSeq,
            sentTimestampNanos: sentTS
        ),
        "28B IPv4 header with options Echo Reply parse failed"
    )

    // Safety negative checks: wrong magic, type=8, type=11, code!=0, IPv6, invalid IHL, truncated packets
    checkV2(ICMPPacketCodec.parseEchoReply(reply20, expectedMagic: magic ^ 1) == nil, "wrong magic must return nil")

    let type8 = buildSyntheticICMPReplyPacket(ihlBytes: 20, icmpType: 8, magic: magic, token: token, probeSeq: probeSeq, timestampNanos: sentTS)
    checkV2(ICMPPacketCodec.parseEchoReply(type8, expectedMagic: magic) == nil, "Echo Request type=8 must return nil")

    let type11 = buildSyntheticICMPReplyPacket(ihlBytes: 20, icmpType: 11, magic: magic, token: token, probeSeq: probeSeq, timestampNanos: sentTS)
    checkV2(ICMPPacketCodec.parseEchoReply(type11, expectedMagic: magic) == nil, "Time Exceeded type=11 must return nil")

    let badCode = buildSyntheticICMPReplyPacket(ihlBytes: 20, icmpType: 0, icmpCode: 1, magic: magic, token: token, probeSeq: probeSeq, timestampNanos: sentTS)
    checkV2(ICMPPacketCodec.parseEchoReply(badCode, expectedMagic: magic) == nil, "non-zero code must return nil")

    let ipv6 = buildSyntheticICMPReplyPacket(ihlBytes: 20, ipVersion: 6, magic: magic, token: token, probeSeq: probeSeq, timestampNanos: sentTS)
    checkV2(ICMPPacketCodec.parseEchoReply(ipv6, expectedMagic: magic) == nil, "non-IPv4 packet must return nil")

    var smallIHL = reply20
    smallIHL[0] = 0x44 // version=4, ihl=4 (16B < 20B)
    checkV2(ICMPPacketCodec.parseEchoReply(smallIHL, expectedMagic: magic) == nil, "IHL<5 must return nil")

    for truncated in [Data(), Data(reply20.prefix(19)), Data(reply20.prefix(20)), Data(reply20.prefix(51)), Data(reply28.prefix(59))] {
        checkV2(ICMPPacketCodec.parseEchoReply(truncated, expectedMagic: magic) == nil, "truncated packet length \(truncated.count) must return nil")
    }

    // Real unprivileged Darwin loopback ICMP self-test
    let loopbackRTT = try ICMPProberSession.loopbackSelfTest()
    checkV2(loopbackRTT > 0.0 && loopbackRTT < 1000.0, "loopback ICMP RTT should be > 0 ms, got \(loopbackRTT)")

    // RollingPingStats mathematical precision, capacity clamping & reset
    let statsMixed = RollingPingStats(rtts: [10.0, nil, 20.0, 30.0, nil], bufferCapacity: 10)
    checkV2(statsMixed.sent == 5 && statsMixed.received == 3, "sent/received count")
    checkV2(abs(statsMixed.lossPercent - 40.0) < 1e-9, "loss percent 40%")
    checkV2(statsMixed.minMs == 10.0 && statsMixed.maxMs == 30.0, "min/max")
    checkV2(abs((statsMixed.avgMs ?? -1) - 20.0) < 1e-9, "avg 20.0")
    checkV2(statsMixed.lastMs == nil, "lastMs nil after trailing loss")
    let expectedMixedStdDev = sqrt(200.0 / 3.0)
    checkV2(abs((statsMixed.stdDevMs ?? -1) - expectedMixedStdDev) < 1e-9, "population stddev accuracy")

    let statsEven = RollingPingStats(rtts: [2.0, 4.0, 6.0, 8.0], bufferCapacity: 10)
    checkV2(statsEven.lossPercent == 0.0 && statsEven.lastMs == 8.0, "loss 0% & lastMs")
    checkV2(abs((statsEven.avgMs ?? -1) - 5.0) < 1e-9, "avg 5.0")
    checkV2(abs((statsEven.stdDevMs ?? -1) - sqrt(5.0)) < 1e-9, "stddev sqrt(5)")

    var bounded = RollingPingStats(bufferCapacity: 3)
    for seq in 1...5 {
        bounded.record(seq: seq, rttMs: Double(seq) * 2.0)
    }
    checkV2(bounded.sent == 5 && bounded.samples.count == 3, "window capacity clamping")
    checkV2(bounded.samples.map(\.seq) == [3, 4, 5], "window preserves latest samples")
    bounded.updateCapacity(2)
    checkV2(bounded.bufferCapacity == 2 && bounded.samples.map(\.seq) == [4, 5], "updateCapacity shrinks buffer")

    bounded.reset()
    checkV2(
        bounded.sent == 0 && bounded.received == 0 && bounded.lossPercent == 0.0 &&
        bounded.minMs == nil && bounded.maxMs == nil && bounded.avgMs == nil &&
        bounded.stdDevMs == nil && bounded.lastMs == nil && bounded.samples.isEmpty,
        "reset clears all counters and samples"
    )

    // HostMonitorState classification
    checkV2(HostMonitorState.classify(stats: RollingPingStats(), isPaused: false, resolveError: nil) == .pending, "pending state")
    checkV2(HostMonitorState.classify(stats: statsEven, isPaused: false, resolveError: nil) == .alive, "alive state")
    checkV2(HostMonitorState.classify(stats: statsEven, isPaused: true, resolveError: nil) == .paused, "paused state")
    checkV2(HostMonitorState.classify(stats: statsMixed, isPaused: false, resolveError: nil) == .degraded, "degraded state")
    checkV2(HostMonitorState.classify(stats: RollingPingStats(rtts: [nil, nil, nil]), isPaused: false, resolveError: nil) == .unreachable, "unreachable state")
    checkV2(HostMonitorState.classify(stats: statsEven, isPaused: false, resolveError: "NXDOMAIN") == .resolveError("NXDOMAIN"), "resolve error state")

    print("PASS V2 Darwin SOCK_DGRAM ICMP 20B/28B offset parsing, loopback self-test and Welford stats")
}

// MARK: - 4. MTR Parsing & Automatic Misattribution Logic

private func makeMTRHop(hop: Int, ip: String?, avgMs: Double?, sent: Int = 20, lossCount: Int = 0, isTarget: Bool = false) -> MTRHopItem {
    var rtts: [Double?] = []
    for i in 0..<sent {
        if i < lossCount {
            rtts.append(nil)
        } else {
            rtts.append(avgMs)
        }
    }
    return MTRHopItem(
        hop: hop,
        ip: ip,
        hostname: nil,
        isTarget: isTarget,
        stats: RollingPingStats(rtts: rtts, bufferCapacity: max(20, sent))
    )
}

private func testMTRParsingAndDiagnostics() throws {
    let traceSample = """
    traceroute to 10.20.88.10 (10.20.88.10), 30 hops max, 60 byte packets
     1  192.168.10.1  1.125 ms
     2  *
     3  core-rtr-02.lab (172.16.255.6)  18.420 ms  19.100 ms
     4  * dist-sw.lab (10.20.0.2)  4.510 ms
     5  10.20.88.10 (10.20.88.10)  5.120 ms
    """
    let hops = TracerouteParser.parse(traceSample)
    checkV2(hops.count == 5, "expected 5 parsed traceroute hops, got \(hops.count)")
    checkV2(hops[0] == TracerouteHop(hop: 1, ip: "192.168.10.1", hostname: nil, rttMs: 1.125), "hop 1 standard IP")
    checkV2(hops[1] == TracerouteHop(hop: 2, ip: nil, hostname: nil, rttMs: nil), "hop 2 timeout *")
    checkV2(hops[2] == TracerouteHop(hop: 3, ip: "172.16.255.6", hostname: "core-rtr-02.lab", rttMs: 18.420), "hop 3 hostname + IP")
    checkV2(hops[3] == TracerouteHop(hop: 4, ip: "10.20.0.2", hostname: "dist-sw.lab", rttMs: 4.510), "hop 4 mixed * + hostname")
    checkV2(hops[4] == TracerouteHop(hop: 5, ip: "10.20.88.10", hostname: nil, rttMs: 5.120), "hop 5 numeric IP repeated in parens")

    // MTR JSON parser fixture
    let mtrJSON = """
    {
      "report": {
        "hubs": [
          {"count": 1, "host": "192.168.10.1", "Loss%": 0.0, "Snt": 10, "Avg": 1.2, "Best": 1.0, "Wrst": 1.5, "StDev": 0.1, "Last": 1.1},
          {"count": 2, "host": "???", "Loss%": 100.0, "Snt": 10, "Avg": 0.0, "Best": 0.0, "Wrst": 0.0, "StDev": 0.0, "Last": 0.0},
          {"count": 3, "host": "10.20.88.10", "Loss%": 0.0, "Snt": 10, "Avg": 3.4, "Best": 3.1, "Wrst": 3.9, "StDev": 0.2, "Last": 3.3}
        ]
      }
    }
    """.data(using: .utf8)!
    let parsedJSONHops = try MTRJSONParser.parse(mtrJSON)
    checkV2(parsedJSONHops.count == 3 && parsedJSONHops[1].ip == nil && parsedJSONHops[2].isTarget, "MTR JSON fixture parsing")

    // Scenario 1: Intermediate hop 2 40% loss while downstream & target 0% loss -> rateLimitedIntermediate(suspectHop: 2)
    let rateLimitedHops = [
        makeMTRHop(hop: 1, ip: "192.168.10.1", avgMs: 1.1, sent: 20, lossCount: 0),
        makeMTRHop(hop: 2, ip: "172.16.0.1", avgMs: 2.3, sent: 20, lossCount: 8), // 40%
        makeMTRHop(hop: 3, ip: "10.20.0.2", avgMs: 3.1, sent: 20, lossCount: 0),
        makeMTRHop(hop: 4, ip: "10.20.88.10", avgMs: 3.5, sent: 20, lossCount: 0, isTarget: true)
    ]
    let rateLimitedDiag = MTRDiagnostics.analyze(hops: rateLimitedHops)
    checkV2(rateLimitedDiag.severity == .rateLimitedIntermediate && rateLimitedDiag.suspectHop == 2, "intermediate rate-limit attribution: \(rateLimitedDiag)")

    // Scenario 2a: Loss propagation starting at hop 3 -> pathDegraded(suspectHop: 3)
    let lossPropagatingHops = [
        makeMTRHop(hop: 1, ip: "192.168.10.1", avgMs: 1.0, sent: 20, lossCount: 0),
        makeMTRHop(hop: 2, ip: "172.16.0.1", avgMs: 2.0, sent: 20, lossCount: 0),
        makeMTRHop(hop: 3, ip: "172.16.255.6", avgMs: 5.0, sent: 20, lossCount: 6), // 30%
        makeMTRHop(hop: 4, ip: "10.20.88.10", avgMs: 5.5, sent: 20, lossCount: 6, isTarget: true) // 30%
    ]
    let lossDiag = MTRDiagnostics.analyze(hops: lossPropagatingHops)
    checkV2(lossDiag.severity == .pathDegraded && lossDiag.suspectHop == 3, "propagating loss attribution: \(lossDiag)")

    // Scenario 2b: Sustained latency jump starting at hop 3 -> pathDegraded(suspectHop: 3)
    let latencyJumpHops = [
        makeMTRHop(hop: 1, ip: "192.168.10.1", avgMs: 1.5, sent: 20, lossCount: 0),
        makeMTRHop(hop: 2, ip: "172.16.0.1", avgMs: 2.2, sent: 20, lossCount: 0),
        makeMTRHop(hop: 3, ip: "172.16.255.6", avgMs: 48.0, sent: 20, lossCount: 0),
        makeMTRHop(hop: 4, ip: "10.20.88.10", avgMs: 50.0, sent: 20, lossCount: 0, isTarget: true)
    ]
    let latencyDiag = MTRDiagnostics.analyze(hops: latencyJumpHops)
    checkV2(latencyDiag.severity == .pathDegraded && latencyDiag.suspectHop == 3, "sustained latency jump attribution: \(latencyDiag)")

    // Scenario 3: Healthy all-0% loss steady path -> .healthy
    let healthyHops = [
        makeMTRHop(hop: 1, ip: "192.168.10.1", avgMs: 1.0, sent: 20, lossCount: 0),
        makeMTRHop(hop: 2, ip: "172.16.0.1", avgMs: 2.0, sent: 20, lossCount: 0),
        makeMTRHop(hop: 3, ip: "10.20.88.10", avgMs: 3.5, sent: 20, lossCount: 0, isTarget: true)
    ]
    let healthyDiag = MTRDiagnostics.analyze(hops: healthyHops)
    checkV2(healthyDiag.severity == .healthy && healthyDiag.suspectHop == nil, "healthy path attribution: \(healthyDiag)")

    // Scenario 4: Target 100% unreachable -> .targetUnreachable
    let unreachableHops = [
        makeMTRHop(hop: 1, ip: "192.168.10.1", avgMs: 1.0, sent: 20, lossCount: 0),
        makeMTRHop(hop: 2, ip: "172.16.0.1", avgMs: 2.0, sent: 20, lossCount: 0),
        makeMTRHop(hop: 3, ip: "10.20.88.10", avgMs: nil, sent: 20, lossCount: 20, isTarget: true)
    ]
    let unreachableDiag = MTRDiagnostics.analyze(hops: unreachableHops)
    checkV2(unreachableDiag.severity == .targetUnreachable && unreachableDiag.suspectHop == 3, "target unreachable attribution: \(unreachableDiag)")

    print("PASS V2 MTR traceroute/JSON parsing and automatic rate-limit vs path-degraded attribution")
}

// MARK: - 5. Nmap XML Parser, Safety Assessment & Offline TCP Connect Fallback

private func testNmapParsingSafetyAndTCPFallback() async throws {
    let portScanXML = """
    <?xml version="1.0" encoding="UTF-8"?>
    <nmaprun scanner="nmap" args="nmap -n -sT -sV -p 22,23,80,161 -oX - -- 10.20.88.10">
      <hosthint><status state="up" reason="arp-response"/><address addr="10.20.88.10" addrtype="ipv4"/></hosthint>
      <host>
        <status state="up" reason="syn-ack"/>
        <address addr="02:00:00:00:00:10" addrtype="mac"/>
        <address addr="10.20.88.10" addrtype="ipv4"/>
        <hostnames><hostname name="srv-monitor.lab" type="PTR"/></hostnames>
        <ports>
          <port protocol="tcp" portid="22">
            <state state="open" reason="syn-ack"/>
            <service name="ssh" product="OpenSSH" version="9.6p1"/>
          </port>
          <port protocol="tcp" portid="23">
            <state state="closed" reason="conn-refused"/>
            <service name="telnet"/>
          </port>
          <port protocol="tcp" portid="80">
            <state state="filtered" reason="no-response"/>
            <service name="http"/>
          </port>
          <port protocol="udp" portid="161">
            <state state="open|filtered" reason="no-response"/>
            <service name="snmp"/>
          </port>
        </ports>
      </host>
      <runstats><finished elapsed="1.45" summary="Nmap done: 1 IP address (1 host up) scanned in 1.45 seconds"/></runstats>
    </nmaprun>
    """.data(using: .utf8)!

    let parsed = try NmapXMLParser.parse(portScanXML)
    checkV2(parsed.hosts.count == 1 && !parsed.usedFallback, "hosthint must not duplicate host")
    checkV2(parsed.elapsedSeconds == 1.45, "elapsed time")
    let host = parsed.hosts[0]
    checkV2(host.address == "10.20.88.10" && host.hostname == "srv-monitor.lab" && host.status == "up", "host metadata")
    checkV2(host.ports.count == 4, "4 ports parsed")
    checkV2(host.ports[0] == NmapPortEntry(port: 22, protocolName: "tcp", state: .open, reason: "syn-ack", serviceName: "ssh", product: "OpenSSH", version: "9.6p1"), "open + -sV fields")
    checkV2(host.ports[1].state == .closed && host.ports[1].serviceName == "telnet", "closed port")
    checkV2(host.ports[2].state == .filtered && host.ports[2].serviceName == "http", "filtered port")
    checkV2(host.ports[3].state == .openFiltered && host.ports[3].protocolName == "udp", "open|filtered udp port")

    let pingOnlyXML = """
    <?xml version="1.0" encoding="UTF-8"?>
    <nmaprun scanner="nmap" args="nmap -n -sn -oX - -- 192.0.2.50">
      <host>
        <status state="up" reason="echo-reply"/>
        <address addr="192.0.2.50" addrtype="ipv4"/>
      </host>
      <runstats><finished elapsed="0.12" summary="1 IP address (1 host up)"/></runstats>
    </nmaprun>
    """.data(using: .utf8)!
    let snResult = try NmapXMLParser.parse(pingOnlyXML)
    checkV2(snResult.hosts.count == 1 && snResult.hosts[0].status == "up" && snResult.hosts[0].statusReason == "echo-reply" && snResult.hosts[0].ports.isEmpty, "-sn host up")

    for badXML in [Data(), Data("<nmaprun><host".utf8), Data("<notnmap/>".utf8)] {
        checkThrows("invalid nmap XML") { try NmapXMLParser.parse(badXML) }
    }

    // Safety assessment checks
    let eval23 = NmapSafetyAssessment.evaluate(targetsRaw: "192.168.10.0/23", portSpec: "22", serviceVersionDetection: false, hostDiscoveryOnly: false)
    if case .requiresConfirmation = eval23.assessment {} else { checkV2(false, "/23 must require confirmation") }

    let eval22 = NmapSafetyAssessment.evaluate(targetsRaw: "10.20.0.0/22", portSpec: "22", serviceVersionDetection: false, hostDiscoveryOnly: false)
    if case .requiresConfirmation = eval22.assessment {} else { checkV2(false, "/22 must require confirmation") }

    let evalMultiSV = NmapSafetyAssessment.evaluate(targetsRaw: "192.0.2.1 192.0.2.2", portSpec: "22,443", serviceVersionDetection: true, hostDiscoveryOnly: false)
    if case .requiresConfirmation = evalMultiSV.assessment {} else { checkV2(false, "multi-target -sV must require confirmation") }

    let eval21 = NmapSafetyAssessment.evaluate(targetsRaw: "10.20.0.0/21", portSpec: "22", serviceVersionDetection: false, hostDiscoveryOnly: false)
    if case .rejected = eval21.assessment {} else { checkV2(false, "/21 must be rejected") }

    let evalSafe = NmapSafetyAssessment.evaluate(targetsRaw: "192.0.2.1", portSpec: "22,443", serviceVersionDetection: false, hostDiscoveryOnly: false)
    checkV2(evalSafe.assessment == .safe && evalSafe.ports == [22, 443], "single host 2 ports must be safe")

    // Offline TCP Connect fallback test against real loopback sockets (one listening, one closed)
    func bindLoopbackEphemeral(listenSocket: Bool) -> (fd: Int32, port: UInt16) {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        checkV2(fd >= 0, "create loopback test socket")
        var reuse: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bindRc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: Darwin.sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        checkV2(bindRc == 0, "bind loopback test socket")
        if listenSocket {
            checkV2(Darwin.listen(fd, 4) == 0, "listen loopback test socket")
        }

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRc = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: Darwin.sockaddr.self, capacity: 1) { saPtr in
                Darwin.getsockname(fd, saPtr, &len)
            }
        }
        checkV2(nameRc == 0, "getsockname loopback test socket")
        return (fd, UInt16(bigEndian: boundAddr.sin_port))
    }

    let listener = bindLoopbackEphemeral(listenSocket: true)
    defer { Darwin.close(listener.fd) }

    let closedSocket = bindLoopbackEphemeral(listenSocket: false)
    let closedPort = closedSocket.port
    Darwin.close(closedSocket.fd)

    checkV2(listener.port != closedPort, "ephemeral open & closed ports must differ")

    let fallbackHosts = try await TCPConnectFallbackProber.scan(
        hosts: [("127.0.0.1", "127.0.0.1")],
        ports: [listener.port, closedPort],
        timeout: 1.0
    )
    checkV2(fallbackHosts.count == 1 && fallbackHosts[0].status == "up", "loopback fallback host up")
    let openEntry = fallbackHosts[0].ports.first { $0.port == Int(listener.port) }
    let closedEntry = fallbackHosts[0].ports.first { $0.port == Int(closedPort) }
    checkV2(openEntry?.state == .open, "listening port must be detected as open, got \(String(describing: openEntry))")
    checkV2(closedEntry?.state == .closed, "closed port must be detected as closed, got \(String(describing: closedEntry))")

    print("PASS V2 Nmap XML parser, safety limits (/23,/22,-sV,/21) and real loopback TCP Connect open/closed detection")
}

// MARK: - 6. ReportExporter Payloads, Round-Trip JSON, Markdown & RFC4180 CSV

@MainActor
private func testReportExporter() throws {
    let fixedDate = Date(timeIntervalSince1970: 1_796_622_600)
    let context = LocalNetworkContext(
        capturedAt: fixedDate,
        defaultExitDescription: "Wi-Fi（en0）",
        defaultExitDevice: "en0",
        primaryIPv4: "192.168.10.25",
        interfaces: [
            LocalInterfaceSnapshot(serviceName: "Wi-Fi", device: "en0", ipv4Address: "192.168.10.25", subnetMask: "255.255.255.0", router: "192.168.10.1", isWiFi: true, isWired: false, linkActive: true),
            LocalInterfaceSnapshot(serviceName: "USB 千兆以太网", device: "en8", ipv4Address: "10.20.1.50", subnetMask: "255.255.255.0", router: "", isWiFi: false, isWired: true, linkActive: true)
        ]
    )

    let pingPayload = ReportExporter.payload(from: PingTopStore.sampleFixture(), context: context)
    let mtrPayload = ReportExporter.payload(from: MTRStore.sampleFixture(), context: context)
    let nmapPayload = ReportExporter.payload(from: NmapStore.sampleFixture(), context: context)
    let jointPayload = ReportExporter.payload(from: JointDiagnosisStore.sampleFixture())

    let reports = [pingPayload, mtrPayload, nmapPayload, jointPayload]
    let titles = ["批量 Ping 报告", "路径追踪报告", "端口检测报告", "综合诊断报告"]
    for (payload, title) in zip(reports, titles) {
        checkV2(!payload.equivalentCommands.isEmpty, "\(payload.module.rawValue) equivalent CLI must not be empty")
        checkV2(payload.sampleCount > 0, "\(payload.module.rawValue) sampleCount > 0")
        checkV2(payload.disclaimer == ReportExporter.fixedDisclaimer, "\(payload.module.rawValue) fixed disclaimer")
        checkV2(!payload.localContext.interfaces.isEmpty, "\(payload.module.rawValue) context interfaces")

        let md = ReportExporter.toMarkdown(payload)
        checkV2(md.hasPrefix("# \(title)\n"), "Markdown heading")
        checkV2(md.contains("- 生成时间："), "Markdown generatedAt")
        checkV2(md.contains("- 本机网络上下文：\(payload.localContext.summaryLine)"), "Markdown network context")
        checkV2(md.contains("- 采集样本数：\(payload.sampleCount)"), "Markdown sampleCount")
        checkV2(md.contains(payload.equivalentCommands[0]), "Markdown equivalent CLI")
        checkV2(md.contains(ReportExporter.fixedDisclaimer), "Markdown disclaimer")

        let jsonData = try ReportExporter.toJSON(payload)
        let decoded = try ReportExporter.fromJSON(jsonData)
        checkV2(decoded.module == payload.module, "JSON module round-trip")
        checkV2(decoded.sampleCount == payload.sampleCount, "JSON sampleCount round-trip")
        checkV2(decoded.equivalentCommands == payload.equivalentCommands, "JSON CLI round-trip")
        checkV2(decoded.headers == payload.headers, "JSON headers round-trip")
        checkV2(decoded.rows == payload.rows, "JSON rows round-trip")
        checkV2(decoded.conclusions == payload.conclusions, "JSON conclusions round-trip")
        checkV2(decoded.disclaimer == ReportExporter.fixedDisclaimer, "JSON disclaimer round-trip")
        checkV2(decoded.localContext.defaultExitDescription == payload.localContext.defaultExitDescription, "JSON context exit")
        checkV2(decoded.localContext.interfaces == payload.localContext.interfaces, "JSON context interfaces")
        checkV2(abs(decoded.generatedAt.timeIntervalSince(payload.generatedAt)) < 1.0, "JSON timestamp within 1s")

        let csv = ReportExporter.toCSV(payload)
        checkV2(csv.contains("\r\n") && csv.hasPrefix(payload.headers.map(ReportExporter.escapeCSVField).joined(separator: ",")), "CSV header & CRLF")
    }

    // Exact Equatable round-trip with integer-second timestamp
    let exactPayload = DiagnosticReportPayload(
        generatedAt: fixedDate,
        localContext: context,
        module: .nmap,
        sampleCount: 1,
        equivalentCommands: ["nmap -n -sT -p 22 -- 10.20.88.10"],
        headers: ["主机", "说明"],
        rows: [DiagnosticReportRow(cells: ["主机": "10.20.88.10", "说明": "port, \"quoted\"\nnewline"])],
        conclusions: ["ok"],
        disclaimer: ReportExporter.fixedDisclaimer
    )
    let exactDecoded = try ReportExporter.fromJSON(try ReportExporter.toJSON(exactPayload))
    checkV2(exactDecoded == exactPayload, "exact Codable equality round-trip")

    try ReportOfflineTests.run()

    // RFC 4180 CSV escaping checks
    checkV2(ReportExporter.escapeCSVField("plain") == "plain", "CSV plain field")
    checkV2(ReportExporter.escapeCSVField("a,b") == "\"a,b\"", "CSV comma escaping")
    checkV2(ReportExporter.escapeCSVField("a\"b") == "\"a\"\"b\"", "CSV double-quote escaping")
    checkV2(ReportExporter.escapeCSVField("line1\nline2") == "\"line1\nline2\"", "CSV LF escaping")
    checkV2(ReportExporter.escapeCSVField("a, \"b\"\r\nc") == "\"a, \"\"b\"\"\r\nc\"", "CSV combined RFC4180 escaping")
    let exactCSV = ReportExporter.toCSV(exactPayload)
    checkV2(exactCSV == "主机,说明\r\n10.20.88.10,\"port, \"\"quoted\"\"\nnewline\"\r\n", "full RFC4180 CSV payload output: \(exactCSV)")

    print("PASS V2 ReportExporter (PingTop/MTR/Nmap/Joint) Markdown, JSON round-trip and RFC4180 CSV")
}

// MARK: - 7. SafeProcessRunner Timeout & Cancellation Orphan/Zombie Reaping

private final class CapturedPIDBox: @unchecked Sendable {
    private let lock = NSLock()
    private var pid: pid_t?

    func captureFirstLine(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = pid_t(trimmed), parsed > 0 else { return }
        lock.lock()
        if pid == nil {
            pid = parsed
        }
        lock.unlock()
    }

    func value() -> pid_t? {
        lock.lock()
        let current = pid
        lock.unlock()
        return current
    }
}

private func isProcessReaped(_ pid: pid_t) -> Bool {
    // Give the kernel/Foundation.Process termination handler a brief moment if needed, though it should already be reaped.
    for _ in 0..<20 {
        if Darwin.kill(pid, 0) != 0 && errno == ESRCH {
            return true
        }
        usleep(10_000)
    }
    return Darwin.kill(pid, 0) != 0 && errno == ESRCH
}

private func testSafeProcessRunnerReaping() async throws {
    let shURL = URL(fileURLWithPath: "/bin/sh")
    let sleepURL = URL(fileURLWithPath: "/bin/sleep")

    let completeLine = CapturedPIDBox()
    let framed = try await SafeProcessRunner.run(
        executableURL: shURL, arguments: ["-c", "printf 12; /bin/sleep 0.05; printf '34\\n'"],
        emitUnterminatedStdoutLine: false, onStdoutLine: { completeLine.captureFirstLine($0) }
    )
    checkV2(completeLine.value() == 1234 && framed.stdoutString == "1234\n", "stdout line spanning writes")
    let partialLine = CapturedPIDBox()
    let unterminated = try await SafeProcessRunner.run(
        executableURL: shURL, arguments: ["-c", "printf 1234"],
        emitUnterminatedStdoutLine: false, onStdoutLine: { partialLine.captureFirstLine($0) }
    )
    checkV2(partialLine.value() == nil && unterminated.stdoutString == "1234",
            "complete-line callbacks suppress the unterminated tail, with raw stdout preserved")

    // A. Cancellation after ~150ms: /bin/sh prints PID then execs /bin/sleep 30 (same PID)
    let cancelPidBox = CapturedPIDBox()
    let cancelTask = Task {
        try await SafeProcessRunner.run(
            executableURL: shURL,
            arguments: ["-c", "echo $$; exec /bin/sleep 30"],
            timeout: 30.0,
            onStdoutLine: { cancelPidBox.captureFirstLine($0) }
        )
    }

    let pidWaitEnd = DispatchTime.now().uptimeNanoseconds + 1_500_000_000
    while cancelPidBox.value() == nil && DispatchTime.now().uptimeNanoseconds < pidWaitEnd {
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    guard let cancelPid = cancelPidBox.value() else {
        fatalError("V2ToolchainTests: failed to capture child PID before cancellation")
    }
    checkV2(Darwin.kill(cancelPid, 0) == 0, "child process \(cancelPid) should be alive before cancel")

    try? await Task.sleep(nanoseconds: 150_000_000)
    let cancelStart = DispatchTime.now().uptimeNanoseconds
    cancelTask.cancel()

    var caughtCancel = false
    do {
        _ = try await cancelTask.value
    } catch ProcessRunnerError.cancelled {
        caughtCancel = true
    } catch is CancellationError {
        caughtCancel = true
    }
    let cancelElapsed = Double(DispatchTime.now().uptimeNanoseconds - cancelStart) / 1_000_000_000.0
    checkV2(caughtCancel, "cancelled task must throw .cancelled")
    checkV2(cancelElapsed < 2.0, "cancellation must finish within 2s, took \(cancelElapsed)s")
    checkV2(isProcessReaped(cancelPid), "cancelled pid \(cancelPid) must not remain alive or zombie")
    checkV2(ProcessRegistry.shared.activeCount == 0, "ProcessRegistry must be empty after cancel")

    // B. Short timeout (~150ms) on /bin/sleep 30 (via exec to inspect PID)
    let timeoutPidBox = CapturedPIDBox()
    let timeoutStart = DispatchTime.now().uptimeNanoseconds
    var caughtTimeout = false
    do {
        _ = try await SafeProcessRunner.run(
            executableURL: shURL,
            arguments: ["-c", "echo $$; exec /bin/sleep 30"],
            timeout: 0.15,
            onStdoutLine: { timeoutPidBox.captureFirstLine($0) }
        )
    } catch ProcessRunnerError.timedOut {
        caughtTimeout = true
    }
    let timeoutElapsed = Double(DispatchTime.now().uptimeNanoseconds - timeoutStart) / 1_000_000_000.0
    checkV2(caughtTimeout, "timed out runner must throw .timedOut")
    checkV2(timeoutElapsed < 2.0, "timeout must return within 2s, took \(timeoutElapsed)s")
    if let timeoutPid = timeoutPidBox.value() {
        checkV2(isProcessReaped(timeoutPid), "timed out pid \(timeoutPid) must not remain alive or zombie")
    }
    checkV2(ProcessRegistry.shared.activeCount == 0, "ProcessRegistry must be empty after timeout")

    // C. Direct /bin/sleep 30 cancelled via ProcessHandle after 150ms
    let handle = ProcessHandle()
    let directTask = Task {
        try await SafeProcessRunner.run(
            executableURL: sleepURL,
            arguments: ["30"],
            timeout: 30.0,
            handle: handle
        )
    }
    try? await Task.sleep(nanoseconds: 150_000_000)
    let handleCancelStart = DispatchTime.now().uptimeNanoseconds
    handle.cancel()
    var caughtHandleCancel = false
    do {
        _ = try await directTask.value
    } catch ProcessRunnerError.cancelled {
        caughtHandleCancel = true
    }
    let handleElapsed = Double(DispatchTime.now().uptimeNanoseconds - handleCancelStart) / 1_000_000_000.0
    checkV2(caughtHandleCancel && handleElapsed < 2.0, "ProcessHandle cancel on /bin/sleep 30 took \(handleElapsed)s")
    checkV2(ProcessRegistry.shared.activeCount == 0, "ProcessRegistry empty after handle cancel")

    // D. [H-2] Subprocess ignoring SIGTERM (SIG_IGN) under short timeout (0.15s) & forced SIGKILL reaping without ObjC NSInvalidArgumentException
    let pyURL = URL(fileURLWithPath: "/usr/bin/python3")
    let sigIgnExec = FileManager.default.isExecutableFile(atPath: pyURL.path) ? pyURL : shURL
    let sigIgnShortArgs: [String] = (sigIgnExec == pyURL)
        ? ["-c", "import os,signal,time; signal.signal(signal.SIGTERM, signal.SIG_IGN); print(os.getpid(), flush=True); time.sleep(30)"]
        : ["-c", "trap '' TERM; echo $$; sleep 30"]

    let sigIgnTimeoutPidBox = CapturedPIDBox()
    let sigIgnStart = DispatchTime.now().uptimeNanoseconds
    var caughtSigIgnTimeout = false
    do {
        _ = try await SafeProcessRunner.run(
            executableURL: sigIgnExec,
            arguments: sigIgnShortArgs,
            timeout: 0.15,
            onStdoutLine: { sigIgnTimeoutPidBox.captureFirstLine($0) }
        )
    } catch ProcessRunnerError.timedOut {
        caughtSigIgnTimeout = true
    }
    let sigIgnElapsed = Double(DispatchTime.now().uptimeNanoseconds - sigIgnStart) / 1_000_000_000.0
    checkV2(caughtSigIgnTimeout, "[H-2] SIG_IGN short timeout must throw .timedOut without ObjC exception")
    checkV2(sigIgnElapsed < 2.5, "[H-2] SIG_IGN short timeout must complete within 2.5s, took \(sigIgnElapsed)s")
    if let pid = sigIgnTimeoutPidBox.value() {
        checkV2(isProcessReaped(pid), "[H-2] SIG_IGN timed-out pid \(pid) must be killed and reaped")
    }
    checkV2(ProcessRegistry.shared.activeCount == 0, "[H-2] ProcessRegistry must be empty after SIG_IGN timeout")

    // D2. Ensure SIG_IGN is 100% installed (wait for PID stdout flush) before cancelling via ProcessHandle -> forces SIGTERM ignore -> 0.3s SIGKILL escalation
    let sigIgnReadyPidBox = CapturedPIDBox()
    let sigIgnHandle = ProcessHandle()
    let sigIgnCancelTask = Task {
        try await SafeProcessRunner.run(
            executableURL: sigIgnExec,
            arguments: sigIgnShortArgs,
            timeout: 15.0,
            handle: sigIgnHandle,
            onStdoutLine: { sigIgnReadyPidBox.captureFirstLine($0) }
        )
    }
    let readyDeadline = DispatchTime.now().uptimeNanoseconds + 3_000_000_000
    while sigIgnReadyPidBox.value() == nil && DispatchTime.now().uptimeNanoseconds < readyDeadline {
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    guard let sigIgnPid = sigIgnReadyPidBox.value() else {
        sigIgnHandle.cancel()
        fatalError("V2ToolchainTests: failed to observe SIG_IGN child PID ready signal")
    }
    checkV2(Darwin.kill(sigIgnPid, 0) == 0, "[H-2] SIG_IGN child \(sigIgnPid) alive before cancel")
    sigIgnHandle.cancel()

    var caughtSigIgnCancel = false
    do {
        _ = try await sigIgnCancelTask.value
    } catch ProcessRunnerError.cancelled {
        caughtSigIgnCancel = true
    } catch is CancellationError {
        caughtSigIgnCancel = true
    }
    checkV2(caughtSigIgnCancel, "[H-2] SIG_IGN cancelled task must throw .cancelled")
    checkV2(isProcessReaped(sigIgnPid), "[H-2] SIG_IGN child \(sigIgnPid) must be reaped via SIGKILL")
    checkV2(ProcessRegistry.shared.activeCount == 0, "[H-2] ProcessRegistry empty after SIG_IGN cancel")

    print("PASS V2 SafeProcessRunner timeout/cancellation/SIG_IGN SIGKILL reaping with zero ObjC exception")
}

// MARK: - 8. Red-Team Regressions (H-1, M-1, M-2, L-1~L-4)

@MainActor
private func testStoreStopRestartRunIDIsolation() async throws {
    // 1. [H-1] JointDiagnosisStore: stopDiagnosis() immediately followed by startDiagnosis()
    let joint = JointDiagnosisStore()
    joint.targetInput = "127.0.0.1"
    joint.portSpec = "22,443"
    joint.startDiagnosis()
    checkV2(joint.isRunning, "[H-1] JointDiagnosis initial run should be running")
    // Let Run #1 enter Step 1 (10 probes * 80ms = ~720ms)
    try? await Task.sleep(nanoseconds: 60_000_000)
    joint.stopDiagnosis()
    checkV2(!joint.isRunning, "[H-1] JointDiagnosis stopDiagnosis should synchronously clear isRunning")
    joint.startDiagnosis()
    checkV2(joint.isRunning && joint.errorMessage == nil, "[H-1] JointDiagnosis Run #2 should be running cleanly")
    // Wait 160ms so Run #1's cancelled Task finishes its catch/defer on @MainActor while Run #2 is still in Step 1
    try? await Task.sleep(nanoseconds: 160_000_000)
    checkV2(joint.isRunning, "[H-1] Stale JointDiagnosis defer must NOT reset Run #2 isRunning to false")
    checkV2(joint.errorMessage == nil, "[H-1] Stale JointDiagnosis catch must NOT pollute Run #2 errorMessage: \(String(describing: joint.errorMessage))")
    joint.stopDiagnosis()
    try? await Task.sleep(nanoseconds: 40_000_000)
    checkV2(!joint.isRunning, "[H-1] JointDiagnosis final stopDiagnosis must clear isRunning")

    // 2. [H-1] MTRStore: stop() immediately followed by start()
    let mtr = MTRStore()
    mtr.targetInput = "127.0.0.1"
    mtr.roundLimit = 25
    mtr.intervalSeconds = 0.5
    mtr.start()
    checkV2(mtr.isRunning, "[H-1] MTRStore initial run should be running")
    try? await Task.sleep(nanoseconds: 35_000_000)
    mtr.stop()
    checkV2(!mtr.isRunning, "[H-1] MTRStore stop should synchronously clear isRunning")
    mtr.start()
    checkV2(mtr.isRunning && mtr.errorMessage == nil, "[H-1] MTRStore Run #2 should be running")
    try? await Task.sleep(nanoseconds: 150_000_000)
    checkV2(mtr.isRunning, "[H-1] Stale MTRStore defer must NOT reset Run #2 isRunning to false")
    checkV2(mtr.phaseDescription != "已取消" && mtr.phaseDescription != "已停止", "[H-1] Stale MTRStore catch must NOT overwrite phaseDescription (\(mtr.phaseDescription))")
    checkV2(mtr.errorMessage == nil, "[H-1] Stale MTRStore catch must NOT set errorMessage")
    mtr.stop()
    try? await Task.sleep(nanoseconds: 40_000_000)
    checkV2(!mtr.isRunning, "[H-1] MTRStore final stop must clear isRunning")

    // 3. [H-1] NmapStore: stopScan() immediately followed by startScan()
    let nmap = NmapStore()
    nmap.targetInput = "127.0.0.1"
    nmap.portSpec = "1-64"
    nmap.startScan()
    checkV2(nmap.isScanning, "[H-1] NmapStore initial scan should be running")
    await Task.yield()
    try? await Task.sleep(nanoseconds: 5_000_000)
    nmap.stopScan()
    checkV2(!nmap.isScanning, "[H-1] NmapStore stopScan should synchronously clear isScanning")
    nmap.startScan()
    checkV2(nmap.isScanning && nmap.errorMessage == nil, "[H-1] NmapStore Run #2 should be scanning")

    let nmapDeadline = DispatchTime.now().uptimeNanoseconds + 15_000_000_000
    while nmap.isScanning && DispatchTime.now().uptimeNanoseconds < nmapDeadline {
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    checkV2(!nmap.isScanning, "[H-1] NmapStore Run #2 should complete within deadline")
    checkV2(nmap.errorMessage == nil, "[H-1] Stale NmapStore catch must NOT pollute Run #2 with cancellation error: \(String(describing: nmap.errorMessage))")
    checkV2(nmap.result != nil, "[H-1] NmapStore Run #2 must produce valid scan result")

    print("PASS V2 [H-1] MTRStore / NmapStore / JointDiagnosisStore stop-restart activeRunID isolation")
}

@MainActor
private func testNmapConfirmationSignatureAndLimits() throws {
    let store = NmapStore()
    store.targetInput = "192.168.10.0/23"
    store.portSpec = "22"

    // Cold bypass attempt without prior pending signature must be intercepted
    store.startScan(confirmedLargeScope: true)
    checkV2(!store.isScanning && store.pendingConfirmationWarning != nil, "[M-1] Cold confirmedLargeScope=true must still require confirmation")
    checkV2(store.pendingConfirmationSignature != nil, "[M-1] Confirmation signature must be recorded")

    // Modifying targetInput must immediately invalidate pending warning & signature
    store.targetInput = "10.20.0.0/22"
    checkV2(store.pendingConfirmationWarning == nil && store.pendingConfirmationSignature == nil, "[M-1] Mutating targetInput must clear pending confirmation")

    // Trying to confirm stale approval after target mutation must NOT start scan
    store.startScan(confirmedLargeScope: true)
    checkV2(!store.isScanning && store.pendingConfirmationWarning != nil, "[M-1] Stale confirmation must not bypass new target scope")

    // Modifying portSpec must immediately invalidate pending warning & signature
    store.portSpec = "22,443"
    checkV2(store.pendingConfirmationWarning == nil && store.pendingConfirmationSignature == nil, "[M-1] Mutating portSpec must clear pending confirmation")
    store.startScan(confirmedLargeScope: true)
    checkV2(!store.isScanning && store.pendingConfirmationWarning != nil, "[M-1] Stale confirmation must not bypass new portSpec")

    // Modifying selectedInterface or serviceVersionDetection must also clear pending confirmation
    store.selectedInterface = "lo0"
    checkV2(store.pendingConfirmationWarning == nil && store.pendingConfirmationSignature == nil, "[M-1] Mutating selectedInterface must clear pending confirmation")

    // Hard cap on total host * port combinations (> 65,536 rejected)
    let excessive = NmapSafetyAssessment.evaluate(
        targetsRaw: "10.20.0.0/22",
        portSpec: "1-100",
        serviceVersionDetection: false,
        hostDiscoveryOnly: false
    )
    if case .rejected = excessive.assessment {} else {
        checkV2(false, "[M-1] 1022 hosts * 100 ports (102,200 > 65,536) must be rejected")
    }

    print("PASS V2 [M-1] NmapStore ConfirmationSignature parameter binding and host*port hard cap")
}

private final class ProbeResultCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var results: [Int: Result<ICMPProbeOutcome, Error>] = [:]

    func record(index: Int, result: Result<ICMPProbeOutcome, Error>) {
        lock.lock()
        results[index] = result
        lock.unlock()
    }

    func get(_ index: Int) -> Result<ICMPProbeOutcome, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return results[index]
    }
}

private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func tryClaim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

private func waitForDispatchGroup(_ group: DispatchGroup, timeoutSeconds: TimeInterval) async -> Bool {
    await withCheckedContinuation { continuation in
        let once = OnceFlag()
        group.notify(queue: .global(qos: .userInitiated)) {
            if once.tryClaim() {
                continuation.resume(returning: true)
            }
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeoutSeconds) {
            if once.tryClaim() {
                continuation.resume(returning: false)
            }
        }
    }
}

private func testICMPSessionCollisionAndClose() async throws {
    // Use 2 pps (500ms pacing interval) so subsequent probes remain deterministically queued in `inflight` regardless of host network state
    let session = try ICMPProberSession(maxPacketsPerSecond: 2)
    let group = DispatchGroup()
    let collector = ProbeResultCollector()

    // Primer probe #0 consumes immediate transmit slot and advances nextSendUptimeNanos by +500ms
    group.enter()
    session.sendProbe(toIPv4: "127.0.0.1", token: 0x4D32_0000, probeSeq: 1, timeout: 1.0) { res in
        collector.record(index: 0, result: res)
        group.leave()
    }

    // Probe #1 and Probe #2 share the EXACT same ProbeKey (token: 0x4D32_CAFE, probeSeq: 42)
    group.enter()
    session.sendProbe(toIPv4: "127.0.0.1", token: 0x4D32_CAFE, probeSeq: 42, timeout: 2.0) { res in
        collector.record(index: 1, result: res)
        group.leave()
    }

    group.enter()
    session.sendProbe(toIPv4: "127.0.0.1", token: 0x4D32_CAFE, probeSeq: 42, timeout: 2.0) { res in
        collector.record(index: 2, result: res)
        group.leave()
    }

    // Probe #3 uses a distinct key and stays in-flight until session.close()
    group.enter()
    session.sendProbe(toIPv4: "127.0.0.1", token: 0x4D32_BEEF, probeSeq: 99, timeout: 2.0) { res in
        collector.record(index: 3, result: res)
        group.leave()
    }

    // Close session while Probe #2 and Probe #3 are still queued in-flight
    session.close()

    let finishedInTime = await waitForDispatchGroup(group, timeoutSeconds: 2.0)
    checkV2(finishedInTime, "[M-2] All colliding and in-flight probes must receive deterministic callbacks without hanging")

    if case .failure(let err1) = collector.get(1) {
        checkV2((err1 as? ICMPProberError) == .duplicateProbeSuperseded, "[M-2] Superseded probe must fail with .duplicateProbeSuperseded, got \(err1)")
    } else {
        checkV2(false, "[M-2] Probe #1 should have failed due to duplicate ProbeKey superseding")
    }

    for idx in [2, 3] {
        if case .failure(let err) = collector.get(idx) {
            checkV2((err as? ICMPProberError) == .sessionClosed, "[M-2] In-flight probe #\(idx) must fail with .sessionClosed on close(), got \(err)")
        } else {
            checkV2(false, "[M-2] Probe #\(idx) should have failed with .sessionClosed")
        }
    }

    // Also test async probe() Task cancellation race while queued
    let cancelSession = try ICMPProberSession(maxPacketsPerSecond: 2)
    defer { cancelSession.close() }
    _ = try? await cancelSession.probe(toIPv4: "127.0.0.1", token: 0x4341_4E30, probeSeq: 1, timeout: 0.5)

    let cancelStart = DispatchTime.now().uptimeNanoseconds
    let probeTask = Task {
        try await cancelSession.probe(toIPv4: "127.0.0.1", token: 0x4341_4E31, probeSeq: 2, timeout: 3.0)
    }
    try? await Task.sleep(nanoseconds: 15_000_000)
    probeTask.cancel()
    var caughtProbeCancel = false
    do {
        _ = try await probeTask.value
    } catch is CancellationError {
        caughtProbeCancel = true
    }
    let probeCancelElapsed = Double(DispatchTime.now().uptimeNanoseconds - cancelStart) / 1_000_000_000.0
    checkV2(caughtProbeCancel && probeCancelElapsed < 0.8, "[M-2/L-3] Cancelled async probe() must throw CancellationError promptly (\(probeCancelElapsed)s)")

    print("PASS V2 [M-2] ICMPProberSession duplicate ProbeKey collision, close() in-flight callback & cancellation")
}

@MainActor
private func testLowSeverityFixes() async throws {
    // [L-1] PingTopStore manages CIDR sweep task and cancels cleanly on cancelCIDRScan() / stop()
    let pingStore = PingTopStore()
    pingStore.startCIDRScan(cidr: "192.0.2.0/24")
    checkV2(pingStore.isScanningCIDR, "[L-1] startCIDRScan should mark isScanningCIDR = true")
    pingStore.stop()
    checkV2(!pingStore.isScanningCIDR, "[L-1] stop() should also cancel active CIDR scan")

    // [L-2] PingTopStore truncates oversized invalid input in lastRejectedInputs
    let hugeInvalid = "-" + String(repeating: "x", count: 600)
    let rejectedResult = pingStore.addTargetsFromText(hugeInvalid)
    checkV2(rejectedResult.added == 0 && pingStore.lastRejectedInputs.count == 1, "[L-2] Oversized invalid input rejected")
    checkV2(pingStore.lastRejectedInputs[0].line.count <= 121, "[L-2] Rejected summary must be truncated to <=121 chars, got \(pingStore.lastRejectedInputs[0].line.count)")

    // [L-4] NmapHostResult unique IDs when two hosts share the same IP
    let dupHostXML = """
    <?xml version="1.0" encoding="UTF-8"?>
    <nmaprun scanner="nmap" args="nmap -n -sn -oX - -- a.lab b.lab">
      <host><status state="up" reason="echo-reply"/><address addr="10.20.88.10" addrtype="ipv4"/><hostnames><hostname name="a.lab"/></hostnames></host>
      <host><status state="up" reason="echo-reply"/><address addr="10.20.88.10" addrtype="ipv4"/><hostnames><hostname name="b.lab"/></hostnames></host>
      <runstats><finished elapsed="0.1" summary="2 hosts"/></runstats>
    </nmaprun>
    """.data(using: .utf8)!
    let parsedDup = try NmapXMLParser.parse(dupHostXML)
    checkV2(parsedDup.hosts.count == 2 && parsedDup.hosts[0].id != parsedDup.hosts[1].id, "[L-4] Duplicate-IP hosts must have unique Identifiable IDs")

    // [L-4] DiagnosticInterfaceContext.applyServices clears stale interfaces when empty list is applied
    let ifaceCtx = DiagnosticInterfaceContext.sampleFixture()
    checkV2(!ifaceCtx.interfaces.isEmpty, "[L-4] Fixture initially has interfaces")
    ifaceCtx.applyServices([])
    checkV2(ifaceCtx.interfaces.isEmpty, "[L-4] applyServices([]) must clear stale interface snapshots")

    print("PASS V2 [L-1 ~ L-4] CIDR task lifecycle, rejected input truncation, unique NmapHostResult IDs and empty interface cleanup")
}

@MainActor
func v2ToolchainTests() async throws {
    try testCIDRExpansionAndLimit()
    try testValidationAndInjectionDefense()
    try testICMPCodecLoopbackAndStats()
    try testMTRParsingAndDiagnostics()
    try await testNmapParsingSafetyAndTCPFallback()
    try testReportExporter()
    try await testSafeProcessRunnerReaping()
    try await testStoreStopRestartRunIDIsolation()
    try testNmapConfirmationSignatureAndLimits()
    try await testICMPSessionCollisionAndClose()
    try await testLowSeverityFixes()
    print("PASS all V2.0.0 offline toolchain regressions")
}
