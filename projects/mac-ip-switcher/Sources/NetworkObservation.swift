import Foundation
import IOKit
import SystemConfiguration

enum InterfaceRuntime: Equatable {
    case disconnected, waitingDHCP, noLease, ready(String), unknown

    var text: String {
        switch self {
        case .disconnected: return "链路断开。检查网线和对端端口，再刷新。"
        case .waitingDHCP: return "等待 DHCP 租约…"
        case .noLease: return "尚未观察到 DHCP 租约。检查对端 DHCP 服务或 VLAN，再刷新。"
        case .ready(let address): return "IPv4 已就绪 · \(address)"
        case .unknown: return "无法判断。请核对网卡或网络位置，再刷新。"
        }
    }

    enum Lease { case valid, absent, unknown }

    static func classify(config: IPv4Configuration, live: IPv4Configuration, link: Bool?,
                         lease: Lease, expiredWindow: Bool) -> Self {
        if link == false { return .disconnected }
        if config.isManual {
            guard validIP(live.address), live.address == config.address, live.mask == config.mask else { return .unknown }
            return .ready(live.address)
        }
        guard config.method == "DHCP" else { return .unknown }
        if lease == .valid, validIP(live.address), live.address != "0.0.0.0",
           !live.address.hasPrefix("169.254.") { return .ready(live.address) }
        guard link == true, lease == .absent else { return .unknown }
        return expiredWindow ? .noLease : .waitingDHCP
    }

    static func leaseState(_ info: CFDictionary?, now: Date) -> Lease {
        guard let info else { return .absent }
        guard let start = DHCPInfoGetLeaseStartTime(info) as Date?, start <= now else { return .unknown }
        if let end = DHCPInfoGetLeaseExpirationTime(info) as Date?, end <= now { return .absent }
        return .valid
    }

    static func read(_ target: Service, expiredWindow: Bool) -> Self {
        guard let service = services(only: target.id).first(where: {
            $0.recoveryKey == target.recoveryKey && $0.device == target.device && $0.canConfigure && $0.devicePresent
        }), let store = SCDynamicStoreCreate(nil, "IP Switcher observation" as CFString, nil, nil) else { return .unknown }
        let base = "State:/Network/Service/\(service.id)"
        let ipKey = "\(base)/IPv4", dhcpKey = "\(base)/DHCP"
        let linkKey = "State:/Network/Interface/\(service.device)/Link"
        guard let snapshot = SCDynamicStoreCopyMultiple(store, [ipKey, dhcpKey, linkKey] as CFArray, nil) as? [String: Any] else { return .unknown }
        let link = (snapshot[linkKey] as? [String: Any])?["Active"] as? Bool
        let live = IPv4Configuration(values: snapshot[ipKey] as? [String: Any] ?? [:])
        let dhcp = snapshot[dhcpKey] as? [String: Any]
        return classify(config: service.config, live: live, link: link,
                        lease: leaseState(dhcp.map { $0 as CFDictionary }, now: Date()), expiredWindow: expiredWindow)
    }
}

// Follow the BSD interface's hardware ancestry. A renamed service, bridge or
// Thunderbolt adapter doesn't become USB just because its display name says so.
func usbProduct(for device: String) -> String? {
    let matching = IOBSDNameMatching(kIOMainPortDefault, 0, device)
    var node = IOServiceGetMatchingService(kIOMainPortDefault, matching)
    while node != IO_OBJECT_NULL {
        if IOObjectConformsTo(node, "IOUSBHostDevice") != 0 || IOObjectConformsTo(node, "IOUSBDevice") != 0 {
            let product = IORegistryEntryCreateCFProperty(node, "USB Product Name" as CFString, nil, 0)?.takeRetainedValue() as? String
            IOObjectRelease(node)
            return product ?? "USB"
        }
        var parent: io_registry_entry_t = 0
        let result = IORegistryEntryGetParentEntry(node, kIOServicePlane, &parent)
        IOObjectRelease(node)
        guard result == KERN_SUCCESS else { break }
        node = parent
    }
    return nil
}

enum WriteReceipt: Equatable {
    case verified, alreadyMatched, failed(String), uncertain(String)

    var needsCheckpoint: Bool {
        switch self { case .verified, .uncertain: return true; default: return false }
    }
    var accepted: Bool { self == .verified || self == .alreadyMatched }

    var text: String {
        switch self {
        case .verified: return "已写入，系统回读与目标一致。"
        case .alreadyMatched: return "系统回读已与目标一致，无需写入。"
        case .failed(let reason): return "未完成。\(reason) 核对网卡及授权后可重试。"
        case .uncertain(let reason): return "回读待核对。\(reason) 请核对系统网络设置，必要时恢复上一次配置。"
        }
    }

    static func attempt(_ write: () throws -> Bool) -> Self {
        do { return try write() ? .verified : .alreadyMatched }
        catch IPv4WriteError.uncertain(let reason) { return .uncertain(reason) }
        catch { return .failed(error.localizedDescription) }
    }
}

extension IPv4Configuration {
    var summary: String {
        if isManual { return "\(modeLabel) · \(address) · \(mask) · 网关 \(router.isEmpty ? "无" : router)" }
        return modeLabel
    }
}

enum RunningBuild {
    private static let trialIdentifier = "local.dylan.ip-switcher.minimal-v2"
    static let isLocalTrial = Bundle.main.bundleIdentifier == trialIdentifier
    static let storageDirectory = isLocalTrial ? trialIdentifier : "local.dylan.ip-switcher"
    static let displayName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "IP 快捷设置"
    static var version: String {
        let info = Bundle.main.infoDictionary ?? [:]
        return "\(info["CFBundleShortVersionString"] as? String ?? "未知")（构建 \(info["CFBundleVersion"] as? String ?? "未知")）"
    }
    static var path: String { Bundle.main.bundleURL.resolvingSymlinksInPath().path }
}
