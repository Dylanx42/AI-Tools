import Foundation
import Darwin

final class Fixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    lazy var ledger: RouteLedger = {
        let result = RouteLedger(file: directory.appendingPathComponent("route.json"))
        result.read = { [unowned self] in self.rows }
        return result
    }()
    let original = IPv4Configuration(values: ["ConfigMethod":"Manual","Addresses":["192.0.2.30"],"SubnetMasks":["255.255.255.0"]])
    let manual = IPv4Configuration(values: ["ConfigMethod":"Manual","Addresses":["192.0.2.42"],"SubnetMasks":["255.255.255.0"]])
    lazy var service = make(original)
    var writes = 0, mutations = 0
    var failIP = false, failRoute = false
    var rows = [KernelEntry(prefix: try! Prefix("192.0.2.0/24"), gateway: nil, device: "en8", index: 8, flags: RTF_UP, marker: 0)]
    func make(_ config: IPv4Configuration) -> Service {
        Service(locationID: "bench", id: "wired", name: "USB 千兆以太网", device: "en8",
                enabled: true, ipv4Enabled: true, config: config, current: config, usb: "USB Gigabit",
                hardwareAddress: "02:00:00:00:00:08", linkActive: true, isEthernet: true)
    }
    func access() -> ChangeAccess {
        ChangeAccess(write: { [unowned self] target, service in
            if failIP { throw FieldError("写入替身失败") }
            precondition(service.config == self.service.config)
            if target == service.config { return false }
            writes += 1; self.service = make(target); return true
        }, mutate: { [unowned self] add, owned in
            if failRoute { throw FieldError("路由替身失败") }
            mutations += 1
            if add { rows.append(KernelEntry(prefix: owned.intent.prefix, gateway: owned.intent.gateway,
                device: owned.intent.device, index: 8, flags: RTF_UP | RTF_GATEWAY | RTF_STATIC | RTF_PROTO2, marker: owned.marker)) }
            else { rows.removeAll { owned.matches($0) } }
        })
    }
}

func routeScenarios() throws {
    func blocked(_ title: String, _ work: () throws -> Void) {
        do { try work(); fatalError("Allowed \(title)") } catch {}
    }
    blocked("active default") { try IPv4Writer.protectDefault(.interface("en8", wifi: false), device: "en8") }
    blocked("unknown default") { try IPv4Writer.protectDefault(.unknown, device: "en8") }
    try IPv4Writer.protectDefault(.interface("en0", wifi: true), device: "en8")
    let f = Fixture()
    defer { try? FileManager.default.removeItem(at: f.directory) }
    let intent = try RouteIntent("198.51.100.0/24","192.0.2.1",f.service)
    let host = try RouteIntent("198.51.100.25","192.0.2.1",f.service)
    precondition(host.prefix.bits == 32)
    blocked("default route") { _ = try RouteIntent("0.0.0.0/0","192.0.2.1",f.service) }
    blocked("host bits") { _ = try RouteIntent("198.51.100.25/24","192.0.2.1",f.service) }
    blocked("off-link gateway") {
        try RoutePolicy.validate(RouteIntent("198.51.100.0/24","203.0.113.1",f.service),
                                 service: f.service, target: f.manual, entries: f.rows, live: true)
    }
    for bad in [
        KernelEntry(prefix: intent.prefix, gateway: "192.0.2.1", device: "en8", index: 8, flags: RTF_STATIC, marker: 0),
        KernelEntry(prefix: try Prefix("198.51.0.0/16"), gateway: nil, device: "utun2", index: 20, flags: RTF_UP, marker: 0),
        KernelEntry(prefix: try Prefix("192.0.2.1"), gateway: nil, device: "en0", index: 2, flags: RTF_UP, marker: 0)] {
        blocked("conflict before IPv4 change") {
            try RoutePolicy.validate(intent, service: f.service, target: f.manual, entries: f.rows + [bad], live: false)
        }
        blocked("conflicting route \(bad.device)") {
            try RoutePolicy.validate(intent, service: f.service, target: f.manual, entries: f.rows + [bad], live: true)
        }
    }
    var plan = ChangePlan(service: f.service, target: f.manual, route: .add(intent))
    func run(_ p: ChangePlan, _ l: RouteLedger) -> OperationPhase {
        SwitchMonitor.execute(p, id: UUID(), access: f.access(), ledger: l, live: { _ in f.service }).1
    }
    f.failIP = true
    precondition(run(plan, f.ledger) == .failed && f.mutations == 0)
    f.failIP = false; f.failRoute = true
    precondition(run(plan, f.ledger) == .partial && f.service.config == f.manual && f.mutations == 0)
    let pending = try f.ledger.record()!
    f.failRoute = false
    try f.ledger.undo(pending, service: f.service, mutate: f.access().mutate)
    plan = ChangePlan(service: f.service, target: f.manual, route: .add(intent))
    precondition(run(plan, f.ledger) == .verified && f.mutations == 1)
    precondition(run(plan, f.ledger) == .failed && f.mutations == 1)
    let restarted = RouteLedger(file: f.ledger.file)
    restarted.read = { f.rows }
    let owned = try restarted.record()!
    let original = f.rows.removeLast()
    f.rows.append(KernelEntry(prefix: intent.prefix, gateway: intent.gateway, device: intent.device,
                              index: 8, flags: original.flags, marker: original.marker + 1))
    blocked("external replacement") { try restarted.undo(owned, service: f.service, mutate: f.access().mutate) }
    precondition(f.mutations == 1)
    var altered = original
    altered.metrics = [1, 1500]
    f.rows[f.rows.count-1] = altered
    blocked("external metric change") { try restarted.undo(owned, service: f.service, mutate: f.access().mutate) }
    f.rows[f.rows.count-1] = original
    let undo = ChangePlan(service: f.service, target: f.original, route: .remove(owned), restoring: true)
    precondition(run(undo, restarted) == .verified && f.service.config == f.original)
    let cleared = try restarted.record() == nil
    precondition(cleared && f.mutations == 2)
    // A route was launched but readback never proved what the kernel installed.
    let unclear = ChangeAccess(write: { _,_ in false }, mutate: { _,_ in })
    let routeOnly = ChangePlan(service: f.service, target: f.service.config, route: .add(intent))
    precondition(SwitchMonitor.execute(routeOnly, id: UUID(), access: unclear, ledger: restarted, live: { _ in f.service }).1 == .uncertain)
    let unverified = try restarted.record()!
    try restarted.undo(unverified, service: f.service, mutate: f.access().mutate)
    precondition(run(routeOnly, restarted) == .verified)
    let removeAgain = ChangePlan(service: f.service, target: f.manual, route: .remove(try restarted.record()!), restoring: true)
    f.failIP = true
    precondition(run(removeAgain, restarted) == .partial && f.service.config == f.original)
    print("PASS route host/CIDR, /0, VPN, existing prefix, wrong interface, partial success, duplicate, restart, external replacement and verified undo")
}
