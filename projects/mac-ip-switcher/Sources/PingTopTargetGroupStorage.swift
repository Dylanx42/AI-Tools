import Darwin
import Foundation

struct PingTopTargetGroup: Codable, Equatable, Identifiable {
    let id: UUID
    var name: String
    let targets: [String]
}

enum PingTopTargetGroupError: LocalizedError, Equatable {
    case emptyTargets
    case invalidName
    case duplicateName
    case missingGroup
    case activeMonitor
    case unreadableStorage
    case storageUnavailable
    case storageBusy
    case storageChanged
    case storageCapacityExceeded

    var errorDescription: String? {
        switch self {
        case .emptyTargets: return "请先添加至少一个目标。"
        case .invalidName: return "请输入单行目标组名称。"
        case .duplicateName: return "已存在同名目标组，请使用其他名称。"
        case .missingGroup: return "找不到该目标组。"
        case .activeMonitor: return "请先暂停监控或停止发现，再载入目标组。"
        case .unreadableStorage: return "本机目标组记录无法读取。请确认重建后再保存。"
        case .storageUnavailable: return "无法访问本机目标组记录，请检查文件及权限。"
        case .storageBusy: return "另一实例正在更新目标组，请稍后重试。"
        case .storageChanged: return "目标组记录在确认期间已变化，请核对当前记录后重新操作。"
        case .storageCapacityExceeded:
            return "本机目标组记录总量上限为 \(PingTopTargetGroupStorage.maxBytes / (1024 * 1024)) MiB。请先删除不需要的组或缩减本次保存内容。"
        }
    }
}

struct PingTopTargetGroupStorage {
    static let defaultFile = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("\(RunningBuild.storageDirectory)/ping-top-target-groups-v1.json")
    // One group with 16,384 253-byte hostnames takes just over 4 MiB as JSON.
    static let maxBytes = 8 * 1024 * 1024

    struct DamagedRevision: Equatable {
        fileprivate let info: stat

        static func == (lhs: Self, rhs: Self) -> Bool {
            let a = lhs.info
            let b = rhs.info
            return a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size &&
                a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec &&
                a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
        }
    }

    enum Snapshot {
        case groups([PingTopTargetGroup])
        case unreadable(DamagedRevision)
    }

    let file: URL

    func read() throws -> Snapshot {
        // An open descriptor keeps the same file even if a writer atomically replaces its path.
        let fd = open(file.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT {
                // Trial edits fork the saved groups on first write. Never lock or write the original.
                if RunningBuild.isLocalTrial && file == Self.defaultFile {
                    let original = file.deletingLastPathComponent().deletingLastPathComponent()
                        .appendingPathComponent("local.dylan.ip-switcher/ping-top-target-groups-v1.json")
                    return try PingTopTargetGroupStorage(file: original).read()
                }
                return .groups([])
            }
            throw PingTopTargetGroupError.storageUnavailable
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else {
            throw PingTopTargetGroupError.storageUnavailable
        }
        let revision = DamagedRevision(info: info)
        guard info.st_size <= Self.maxBytes else { return .unreadable(revision) }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let bytes = try input.read(upToCount: Int(info.st_size) + 1) ?? Data()
        guard bytes.count == info.st_size else { throw PingTopTargetGroupError.storageUnavailable }
        guard let groups = Self.decodeGroups(bytes) else { return .unreadable(revision) }
        return .groups(groups)
    }

    func update(_ edit: (Snapshot) throws -> [PingTopTargetGroup]) throws -> [PingTopTargetGroup] {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // Lock a separate file whose inode stays in place across JSON replacements.
        let fd = open(file.path + ".lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw PingTopTargetGroupError.storageUnavailable }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw PingTopTargetGroupError.storageUnavailable
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw errno == EWOULDBLOCK ? PingTopTargetGroupError.storageBusy : .storageUnavailable
        }

        let groups = try edit(read())
        let bytes = try JSONEncoder().encode(groups)
        guard bytes.count <= Self.maxBytes else { throw PingTopTargetGroupError.storageCapacityExceeded }
        try bytes.write(to: file, options: .atomic)
        return groups
    }

    static func normalizedName(_ rawName: String) -> String? {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.utf8.contains(0), name.rangeOfCharacter(from: .newlines) == nil else {
            return nil
        }
        return name
    }

    private static func decodeGroups(_ data: Data) -> [PingTopTargetGroup]? {
        guard let groups = try? JSONDecoder().decode([PingTopTargetGroup].self, from: data) else { return nil }
        var ids = Set<UUID>()
        var names = Set<String>()
        for group in groups {
            guard ids.insert(group.id).inserted,
                  normalizedName(group.name) == group.name,
                  names.insert(group.name.lowercased()).inserted,
                  (1...CIDRExpander.maxExpandedTargets).contains(group.targets.count) else { return nil }
            var targets = Set<String>()
            guard group.targets.allSatisfy({ target in
                (try? TargetValidator.validateHostOrIP(target)) == target && targets.insert(target.lowercased()).inserted
            }) else { return nil }
        }
        return groups
    }
}
