import Foundation
import Security

enum OperationPhase: String, Codable {
    case draft = "待应用", authorizing = "等待系统授权", writing = "正在写入"
    case verified = "已核对", failed = "失败", cancelled = "已取消", partial = "部分成功", uncertain = "待核对"
    var busy: Bool { self == .authorizing || self == .writing }
}

enum RouteChange {
    case none, add(RouteIntent), remove(OwnedRoute)
    var needsPrivilege: Bool {
        if case .none = self { return false }
        return true
    }
    var detail: String {
        switch self {
        case .none: return "无"
        case .add(let intent): return "添加 \(intent.summary)；路由步骤保持默认出口不变"
        case .remove(let owned): return "核对并撤销 \(owned.intent.summary)"
        }
    }
}

struct ChangePlan {
    let service: Service
    let target: IPv4Configuration
    var route: RouteChange = .none
    var probe = false
    var presetName: String? = nil
    var restoring = false
    fileprivate var wifiWriteConfirmed = false

    init(service: Service, target: IPv4Configuration, route: RouteChange = .none,
         probe: Bool = false, presetName: String? = nil, restoring: Bool = false) {
        self.service = service
        self.target = target
        self.route = route
        self.probe = probe
        self.presetName = presetName
        self.restoring = restoring
    }

    var needsWiFiConfirmation: Bool { !probe && service.isWiFi && target != service.config }

    static let wifiImpact = "这会修改当前网络位置的 Wi-Fi IPv4 设置，不限于当前 Wi-Fi 名称。切换可能让这台 Mac 短时或持续断网；可以从网络配置恢复。"

}

// Only this projection is saved as the recent result. Authorization references,
// the route table, hardware inventory and DHCP contents never enter it.
struct OperationEvent: Codable {
    let phase: OperationPhase
    let time: Date
}

struct OperationSnapshot: Codable {
    let id: UUID
    let date: Date
    let serviceKey: String
    let device: String
    let original: String
    let target: String
    let route: String
    let phase: OperationPhase
    let restoring: Bool
    let probe: Bool
    let events: [OperationEvent]
    let configuration: String
    let runtime: String
    let exit: String
    let routeResult: String
    let matchedPresetName: String?
    var configurationWithPreset: String {
        guard let matchedPresetName else { return configuration }
        return "\(configuration)\n匹配预设　\(matchedPresetName)"
    }
    var text: String {
        "\(device) · \(phase.rawValue)\n原配置　\(original)\n目标　\(target)\n临时路由　\(route)\n系统配置　\(configurationWithPreset)\n接口状态　\(runtime)\n默认出口　\(exit)\n\(routeResult)"
    }
}

struct SwitchReport {
    let id = UUID()
    let date = Date()
    let plan: ChangePlan
    var events = [OperationEvent(phase: .draft, time: Date())]
    var phase: OperationPhase = .draft {
        didSet { if phase != oldValue { events.append(OperationEvent(phase: phase, time: Date())) } }
    }
    var receipt: WriteReceipt?
    var note = ""
    var before: DefaultExit = .unknown
    var after: DefaultExit?
    var runtime: InterfaceRuntime?
    var sampledAt: Date?
    var service: Service { plan.service }
    var target: IPv4Configuration { plan.target }
    var snapshot: OperationSnapshot {
        let pending = phase == .writing ? "正在写入，尚待回读" : "尚未写入"
        let ip = plan.probe ? "仅验证授权，未提交网络变更" : receipt?.text ?? pending
        return OperationSnapshot(id: id, date: sampledAt ?? date, serviceKey: service.recoveryKey, device: service.displayName,
            original: service.config.summary, target: target.summary, route: plan.route.detail, phase: phase,
            restoring: plan.restoring, probe: plan.probe, events: events,
            configuration: ip, runtime: runtime?.text ?? "尚未采样",
            exit: after.map { before.comparison(to: $0) } ?? "尚未采样", routeResult: note,
            matchedPresetName: !plan.probe && receipt?.accepted == true ? plan.presetName : nil)
    }
}

struct ChangeAccess {
    let write: (IPv4Configuration, Service) throws -> Bool
    let mutate: RouteLedger.Mutation
    static func live(_ plan: ChangePlan) throws -> Self {
        let writer = try IPv4Writer(route: plan.route.needsPrivilege)
        return Self(write: { try writer.apply($0, to: $1, confirmedWiFi: plan.wifiWriteConfirmed) }, mutate: { add, owned in
            let intent = owned.intent
            let host = intent.prefix.bits == 32
            let destination = host ? Prefix.address(intent.prefix.network) : intent.prefix.text
            let status = IPSRunRoute(writer.authorization, add, host, destination, intent.gateway, intent.device, String(owned.marker))
            guard status == errAuthorizationSuccess else { throw IPv4WriteError.authorization(status) }
        })
    }
}

@MainActor final class SwitchMonitor {
    typealias Writer = (IPv4Configuration, Service) throws -> Bool
    private let authorize: (ChangePlan) throws -> ChangeAccess
    let ledger: RouteLedger
    var liveService: (Service) throws -> Service = { expected in
        guard let current = services(only: expected.id).first(where: {
            $0.matchesIPv4WriteIdentity(expected)
        }) else { throw FieldError("网卡或网络位置已改变，请重新选择。") }
        return current
    }
    private let route: () -> DefaultExit
    private let runtime: (Service, Bool) -> InterfaceRuntime
    private let routeGate = ReadGate<DefaultExit>(), runtimeGate = ReadGate<InterfaceRuntime>()
    private let duration: TimeInterval, interval: TimeInterval
    private var deadline: TimeInterval = 0
    private var observation: Task<Void, Never>?
    private(set) var report: SwitchReport?
    var didUpdate: () -> Void = {}
    var authorizationReturned: (UUID) -> Void = { _ in }
    var busy: Bool { report?.phase.busy == true }

    init(duration: TimeInterval = 12, interval: TimeInterval = 2, write: Writer? = nil,
         authorize: @escaping (ChangePlan) throws -> ChangeAccess = ChangeAccess.live,
         ledger: RouteLedger = RouteLedger(),
         route: @escaping () -> DefaultExit = DefaultExit.read,
         runtime: @escaping (Service, Bool) -> InterfaceRuntime = InterfaceRuntime.read) {
        if let write {
            self.authorize = { _ in ChangeAccess(write: write, mutate: { _, _ in throw FieldError("无路由写入替身") }) }
        } else { self.authorize = authorize }
        self.ledger = ledger; self.duration = duration; self.interval = interval
        self.route = route; self.runtime = runtime
    }

    @discardableResult func prepare(_ plan: ChangePlan) -> Bool {
        guard !busy else { return false }
        observation?.cancel(); observation = nil
        report = SwitchReport(plan: plan)
        didUpdate()
        return true
    }
    func invalidateDraft() {
        guard report?.phase == .draft else { return }
        report = nil
        didUpdate()
    }
    func cancelDraft() {
        guard report?.phase == .draft else { return }
        report?.phase = .cancelled
        didUpdate()
    }
    @discardableResult func submit(confirmedWiFi: Bool = false, completed: @escaping (WriteReceipt?) -> Void = { _ in }) -> Bool {
        guard let frozen = report, frozen.phase == .draft else { return false }
        guard !frozen.plan.needsWiFiConfirmation || confirmedWiFi else { return false }
        guard !frozen.plan.service.isWiFi || !frozen.plan.route.needsPrivilege else { return false }
        var approved = frozen.plan
        approved.wifiWriteConfirmed = confirmedWiFi && frozen.plan.needsWiFiConfirmation
        let plan = approved, id = frozen.id
        report?.phase = .authorizing
        didUpdate()
        Task {
            let before: DefaultExit = plan.probe ? .unknown : await routeGate.read(fallback: .unknown, route)
            let granted = await Task.detached(priority: .userInitiated) { [authorize] in
                Result { try authorize(plan) }
            }.value
            guard report?.id == id else { return }
            report?.before = before
            authorizationReturned(id)
            do {
                let access = try granted.get()
                if plan.probe {
                    report?.phase = .verified
                    report?.note = "系统授权已返回。"
                } else {
                    report?.phase = .writing
                    didUpdate()
                    let result = await Task.detached(priority: .userInitiated) { [ledger, liveService] in
                        Self.execute(plan, id: id, access: access, ledger: ledger, live: liveService)
                    }.value
                    report?.receipt = result.0; report?.phase = result.1; report?.note = result.2
                }
            } catch {
                report?.phase = Self.cancelled(error) ? .cancelled : .failed
                report?.note = Self.cancelled(error) ? "用户取消了系统授权，未开始写入。" : error.localizedDescription
            }
            completed(report?.receipt)
            deadline = ProcessInfo.processInfo.systemUptime + duration
            didUpdate()
            if !plan.probe { refresh() }
        }
        return true
    }

    nonisolated static func cancelled(_ error: Error) -> Bool {
        if case IPv4WriteError.authorization(let code) = error { return code == errAuthorizationCanceled }
        return false
    }

    nonisolated static func execute(_ plan: ChangePlan, id: UUID, access: ChangeAccess, ledger: RouteLedger,
                                    live: (Service) throws -> Service) -> (WriteReceipt?, OperationPhase, String) {
        var ip: WriteReceipt?
        var removed = false
        do {
            guard plan.service.supportsIPv4Configuration else { throw FieldError("仅支持有线网卡与 Wi-Fi 的 IPv4 服务。") }
            if plan.service.isWiFi {
                guard !plan.route.needsPrivilege else { throw FieldError("临时路由仅支持有线维护接口。") }
                guard !plan.needsWiFiConfirmation || plan.wifiWriteConfirmed else {
                    throw FieldError("Wi-Fi IPv4 写入前需确认断网风险。")
                }
            }
            var service = plan.service
            if plan.route.needsPrivilege || service.isWiFi {
                service = try live(service)
                guard service.matchesIPv4WriteIdentity(plan.service) else { throw IPv4WriteError.unavailable }
                guard service.config == plan.service.config else { throw IPv4WriteError.changed }
            }
            switch plan.route {
            case .add(let intent):
                guard try ledger.record() == nil else { throw FieldError("已有受管路由记录，请先核对。") }
                try RoutePolicy.validate(intent, service: service, target: plan.target, entries: ledger.read(), live: false)
            case .remove(let record):
                try ledger.undo(record, service: service, mutate: access.mutate)
                removed = true
            case .none: break
            }
            let changed = try access.write(plan.target, service)
            ip = changed ? .verified : .alreadyMatched
            if case .add(let intent) = plan.route {
                let current = try live(service)
                guard current.config == plan.target else { throw IPv4WriteError.changed }
                try ledger.add(intent, operation: id, service: current, target: plan.target, mutate: access.mutate)
                return (ip, .verified, "临时路由已添加并回读吻合。")
            }
            return (ip, .verified, removed ? "已核对路由不存在，撤销完成。" : "")
        } catch {
            if case IPv4WriteError.uncertain(let hint) = error {
                return (.uncertain(hint), removed ? .partial : .uncertain, hint)
            }
            let changed = ip == .verified || removed
            if error is RouteReadbackError { return (ip, changed ? .partial : .uncertain, error.localizedDescription) }
            let phase: OperationPhase = changed ? .partial : (cancelled(error) ? .cancelled : .failed)
            return (ip, phase, (removed ? "路由已撤销。 " : "") + error.localizedDescription)
        }
    }

    func refresh() {
        guard let current = report, !busy, current.phase != .draft, !current.plan.probe, observation == nil else { return }
        let id = current.id, service = current.service
        observation = Task {
            while !Task.isCancelled {
                let last = ProcessInfo.processInfo.systemUptime >= deadline
                async let state = runtimeGate.read(fallback: .unknown) { [runtime] in runtime(service, last) }
                async let exit = routeGate.read(fallback: .unknown, route)
                let observed = await (state, exit)
                guard !Task.isCancelled, report?.id == id else { return }
                report?.runtime = observed.0; report?.after = observed.1; report?.sampledAt = Date()
                if last { observation = nil }
                didUpdate()
                if last { return }
                let remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
                try? await Task.sleep(nanoseconds: UInt64(min(interval, remaining) * 1_000_000_000))
            }
        }
    }
}
