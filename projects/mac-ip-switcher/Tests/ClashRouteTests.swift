import Foundation

func testClashRoute() {
    for domain in ["example.com", "WWW.Example.COM.", "xn--fiqs8s.example"] {
        do { try ClashRouteCheck.validateDomain(domain) }
        catch { fatalError("合法域名应通过校验：\(domain)") }
    }
    for input in ["", ".", "example..com", "-a.example", "a_.example", "a\0.example",
                  "https://example.com", "example.com:443", "example.com\n", " example.com",
                  "127.0.0.1", "0x7f000001", "::1", String(repeating: "a", count: 64) + ".example"] {
        var rejected = false
        do { try ClashRouteCheck.validateDomain(input) }
        catch { rejected = true }
        precondition(rejected, "非法域名应被拒绝")
    }

    func response(_ body: String, status: Int = 200, length: Int? = nil) -> Data {
        Data("HTTP/1.0 \(status) Fixture\r\nContent-Length: \(length ?? body.utf8.count)\r\n\r\n\(body)".utf8)
    }

    let row = #"{"metadata":{"network":"tcp","sourceIP":"192.0.2.5","sourcePort":"52123","destinationPort":443,"host":"EXAMPLE.com."},"rule":"DomainSuffix","rulePayload":"example.com","chains":["节点","策略组","总策略"]}"#
    let unrelated = [
        row.replacingOccurrences(of: "192.0.2.5", with: "192.0.2.6"),
        row.replacingOccurrences(of: "52123", with: "52124"),
        row.replacingOccurrences(of: "EXAMPLE.com.", with: "alias.example"),
        row.replacingOccurrences(of: "\"tcp\"", with: "\"udp\""),
        row.replacingOccurrences(of: ":443", with: ":8443")
    ].map { $0.replacingOccurrences(of: "节点", with: "其他连接") }
    func snapshot(_ rows: [String]) -> String {
        "{\"connections\":[\(rows.joined(separator: ","))]}"
    }
    func route(_ response: Data) throws -> String? {
        try ClashRouteCheck.matchedRoute(response, domain: "example.com", sourceIP: "192.0.2.5", sourcePort: 52123)
    }

    do {
        let match = try route(response(snapshot(unrelated + [row])))
        precondition(match == "规则 DomainSuffix（example.com） · 链路 总策略 → 策略组 → 节点")
        let noMatch = try route(response(snapshot(unrelated)))
        precondition(noMatch == nil, "必须同时匹配源端口、域名、协议和目的端口")
        let noConnections = try route(response(#"{"connections":null}"#))
        precondition(noConnections == nil)

        let splitLabel = row.replacingOccurrences(of: "节点", with: #"节点\r\n名称"#)
        let cleaned = try route(response(snapshot([splitLabel])))
        precondition(cleaned?.hasSuffix("节点  名称") == true, "连接字段应保持单行")
    } catch {
        fatalError("Clash 离线响应解析失败：\(error)")
    }

    for invalid in [response(snapshot([row, row])), response(snapshot([row]), status: 403),
                    response(snapshot([row]), length: 9999)] {
        var rejected = false
        do { _ = try route(invalid) }
        catch { rejected = true }
        precondition(rejected, "歧义、非成功状态和截断响应应被拒绝")
    }
}
