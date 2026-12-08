import Darwin
import Foundation
import Network

enum ClashRouteCheck {
    private static let httpsPort: NWEndpoint.Port = 443
    private static let responseLimit = 2 * 1024 * 1024

    static func check(domain: String) async throws -> String {
        try Task.checkCancellation()
        try validateDomain(domain)

        let target = "\(domain):\(httpsPort.rawValue)"
        let tls = ClashRouteConnection(NWConnection(host: .name(domain, nil), port: httpsPort, using: .tls))
        defer { tls.cancel() }
        let sourcePort: UInt16?
        do {
            sourcePort = try await withTimeout(seconds: 8) { try await tls.start() }
        } catch {
            try Task.checkCancellation()
            let status = error is ClashRouteTimeout ? "TLS 握手超时" : "TLS 握手失败"
            return "\(status) · \(target)\nClash：暂无本次连接的核对结果"
        }

        try Task.checkCancellation()
        let handshake = "TLS 握手成功 · \(target)"
        guard let sourcePort, let sourceIP = tls.localAddress else {
            return "\(handshake)\nClash：未取得本连接源地址或端口"
        }

        do {
            let response = try await readConnections()
            try Task.checkCancellation()
            let detail = try matchedRoute(response, domain: domain, sourceIP: sourceIP, sourcePort: sourcePort)
            try Task.checkCancellation()
            return "\(handshake)\nClash：\(detail ?? "未匹配到本次连接")"
        } catch {
            try Task.checkCancellation()
            let detail: String
            switch error {
            case is ClashRouteTimeout: detail = "读取连接列表超时"
            case let error as FieldError: detail = error.message
            default: detail = "无法读取本机连接列表"
            }
            return "\(handshake)\nClash：\(detail)"
        }
    }

    static func validateDomain(_ domain: String) throws {
        let name = withoutRootDot(domain)
        var address = in_addr()
        guard (try? TargetValidator.validateHostOrIP(name)) == name,
              name.withCString({ inet_aton($0, &address) }) == 0 else {
            throw FieldError("请输入合法域名。")
        }
    }

    private static func withoutRootDot(_ domain: String) -> String {
        domain.hasSuffix(".") ? String(domain.dropLast()) : domain
    }

    private static func readConnections() async throws -> Data {
        let socket = "/var/run/clash-verge-service/users/\(getuid())/verge-mihomo.sock"
        let controller = ClashRouteConnection(NWConnection(to: .unix(path: socket), using: .tcp))
        defer { controller.cancel() }
        // 使用 HTTP/1.0 并请求关闭连接，读到 EOF 后校验响应。
        let request = Data("GET /connections HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n".utf8)
        return try await withTimeout(seconds: 2) {
            _ = try await controller.start()
            return try await controller.exchange(request, responseLimit: responseLimit)
        }
    }

    static func matchedRoute(_ response: Data, domain: String, sourceIP: String, sourcePort: UInt16) throws -> String? {
        let body = try responseBody(response)
        guard let snapshot = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let records = snapshot["connections"] else {
            throw FieldError("连接列表格式无效")
        }
        if records is NSNull { return nil }
        guard let connections = records as? [Any] else { throw FieldError("连接列表格式无效") }

        let host = withoutRootDot(domain).lowercased()
        var matched: [String: Any]?
        for case let row as [String: Any] in connections {
            guard let metadata = row["metadata"] as? [String: Any],
                  (metadata["network"] as? String)?.lowercased() == "tcp",
                  metadata["sourceIP"] as? String == sourceIP,
                  port(metadata["sourcePort"]) == sourcePort,
                  port(metadata["destinationPort"]) == httpsPort.rawValue,
                  let connectionHost = metadata["host"] as? String,
                  withoutRootDot(connectionHost).lowercased() == host else { continue }
            guard matched == nil else { throw FieldError("有多条连接符合条件，无法确认实际链路") }
            matched = row
        }
        guard let matched else { return nil }

        let rule = display(matched["rule"] as? String ?? "")
        let payload = display(matched["rulePayload"] as? String ?? "")
        let ruleText = (rule.isEmpty ? "未报告" : rule) + (payload.isEmpty ? "" : "（\(payload)）")
        let chain = (matched["chains"] as? [String] ?? []).reversed()
        var steps = chain.prefix(7).map(display)
        if chain.count > 8 { steps.append("…") }
        if chain.count >= 8, let exit = chain.last { steps.append(display(exit)) }
        let path = steps.filter { !$0.isEmpty }.joined(separator: " → ")
        return "规则 \(ruleText) · 链路 \(path.isEmpty ? "未报告" : path)"
    }

    private static func port(_ value: Any?) -> UInt16? {
        let text = (value as? String) ?? (value as? NSNumber)?.stringValue
        return text.flatMap { UInt16($0) }
    }

    private static func display(_ value: String) -> String {
        let characters = value.unicodeScalars.prefix(65)
        let controls = CharacterSet.controlCharacters.union(.newlines)
        let line = characters.prefix(64).map { controls.contains($0) ? " " : String($0) }
            .joined().trimmingCharacters(in: .whitespaces)
        return characters.count > 64 ? line + "…" : line
    }

    private static func responseBody(_ response: Data) throws -> Data {
        let separator = Data("\r\n\r\n".utf8)
        guard let boundary = response.prefix(16 * 1024).range(of: separator),
              let header = String(data: response[..<boundary.lowerBound], encoding: .utf8) else {
            throw FieldError("本机接口响应格式无效")
        }
        let lines = header.components(separatedBy: "\r\n")
        let status = lines[0].split(separator: " ", maxSplits: 2)
        guard status.count >= 2, status[0] == "HTTP/1.0" || status[0] == "HTTP/1.1", status[1] == "200" else {
            throw FieldError("本机接口未返回成功状态")
        }

        let body = response[boundary.upperBound...]
        for line in lines.dropFirst() {
            let field = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard field.count == 2 else { throw FieldError("本机接口响应格式无效") }
            switch field[0].lowercased() {
            case "content-length":
                guard Int(field[1].trimmingCharacters(in: .whitespaces)) == body.count else {
                    throw FieldError("本机接口响应长度不符")
                }
            case "transfer-encoding":
                throw FieldError("本机接口响应编码不受支持")
            default:
                break
            }
        }
        return body
    }

    private static func withTimeout<Value: Sendable>(
        seconds: UInt64, operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: seconds * 1_000_000_000)
                throw ClashRouteTimeout()
            }
            defer { group.cancelAll() }
            guard let value = try await group.next() else { throw CancellationError() }
            return value
        }
    }
}

private struct ClashRouteTimeout: Error {}

private final class ClashRouteConnection: @unchecked Sendable {
    private static let queue = DispatchQueue(label: "mac-ip-switcher.clash-route", qos: .utility)
    private let connection: NWConnection

    init(_ connection: NWConnection) {
        self.connection = connection
    }

    var localAddress: String? {
        guard case let .hostPort(host, _)? = connection.currentPath?.localEndpoint else { return nil }
        switch host {
        case let .ipv4(ip): return IPv4Address(ip.rawValue)?.debugDescription
        case let .ipv6(ip): return IPv6Address(ip.rawValue)?.debugDescription
        default: return nil
        }
    }

    private var localPort: UInt16? {
        guard case let .hostPort(_, port)? = connection.currentPath?.localEndpoint,
              port.rawValue != 0 else { return nil }
        return port.rawValue
    }

    func start() async throws -> UInt16? {
        try Task.checkCancellation()
        let readiness = AsyncThrowingStream<UInt16?, Error> { continuation in
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    continuation.yield(self?.localPort)
                    continuation.finish()
                case .failed(let error):
                    continuation.finish(throwing: error)
                case .cancelled:
                    continuation.finish(throwing: CancellationError())
                default:
                    break
                }
            }
            connection.start(queue: Self.queue)
        }
        defer { connection.stateUpdateHandler = nil }

        var iterator = readiness.makeAsyncIterator()
        guard let port = try await iterator.next() else { throw CancellationError() }
        return port
    }

    func cancel() {
        connection.cancel()
    }

    func exchange(_ request: Data, responseLimit: Int) async throws -> Data {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                connection.send(content: request, completion: .contentProcessed { error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                })
            }

            var response = Data()
            while true {
                try Task.checkCancellation()
                let available = responseLimit - response.count
                let (chunk, complete) = try await receive(maxLength: min(16 * 1024, available + 1))
                if let chunk {
                    guard chunk.count <= available else { throw FieldError("连接列表超过读取上限") }
                    response.append(chunk)
                }
                if complete { return response }
            }
        } onCancel: {
            self.cancel()
        }
    }

    private func receive(maxLength: Int) async throws -> (Data?, Bool) {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: maxLength) { data, _, complete, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: (data, complete)) }
            }
        }
    }
}
