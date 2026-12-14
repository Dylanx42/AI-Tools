import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Handover snapshot

struct PingHandoverSnapshot {
    struct Row {
        let item: HostMonitorItem
        let ip: String?
        let counts: (sent: Int, received: Int)?
        let online: Bool
        let clean: Bool

        var reviewReason: String {
            guard !clean else { return "—" }
            var reasons: [String] = []
            if !online { reasons.append(item.state.label) }
            if let counts {
                if counts.sent == 0 {
                    reasons.append("未采样")
                } else if counts.sent > counts.received {
                    reasons.append("丢包 \(counts.sent - counts.received) 包")
                }
            } else {
                reasons.append("缺少可比基线")
            }
            return reasons.isEmpty ? "请核对末次状态" : reasons.joined(separator: "、")
        }
    }

    let capturedAt: Date
    let baselineDate: Date?
    let snapshotTime: String
    let baselineTime: String
    let scope: String
    let rows: [Row]

    @MainActor
    init(store: PingTopStore, capturedAt: Date = Date(), timeZone: TimeZone = .current) {
        self.capturedAt = capturedAt
        baselineDate = store.baselineDate

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss XXXXX"
        snapshotTime = formatter.string(from: capturedAt)
        baselineTime = baselineDate.map { formatter.string(from: $0) } ?? "未标记，使用累计统计"

        let scopeName = store.scopedIDs == nil ? "全部目标" : "指定名单"
        let query = store.searchQuery.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        var scopeParts = ["\(scopeName) · 范围 \(store.scopedItems.count)/\(store.items.count) 个",
                          "结果 \(store.resultFilter.rawValue)"]
        if !query.isEmpty {
            scopeParts.append("搜索「\(query)」")
        }
        scope = scopeParts.joined(separator: " · ")

        rows = store.filteredAndSortedItems.map { item in
            let ip = [item.resolvedIP, item.targetInput].compactMap { $0 }
                .first { validIP($0) && $0 != "0.0.0.0" }
            return Row(
                item: item,
                ip: ip,
                counts: store.intervalCounts(for: item),
                online: store.matches(item, filter: .online),
                clean: store.matches(item, filter: .clean)
            )
        }
    }

    var span: String { baselineDate == nil ? "累计" : "区间" }
    var onlineCount: Int { rows.lazy.filter(\.online).count }
    var cleanTargets: [String] { rows.compactMap { $0.clean ? $0.item.targetInput : nil } }
    var reviewTargets: [String] { rows.compactMap { $0.clean ? nil : $0.item.targetInput } }

    var onlineIPs: [String] {
        var seen: Set<String> = []
        var addresses: [String] = []
        for row in rows where row.online {
            if let ip = row.ip, seen.insert(ip).inserted { addresses.append(ip) }
        }
        return addresses
    }

    var samplingSummary: String {
        var sampled = 0
        var sent = 0
        var received = 0
        for row in rows {
            guard let counts = row.counts, counts.sent > 0 else { continue }
            sampled += 1
            sent += counts.sent
            received += counts.received
        }
        guard sampled > 0 else { return "\(span)暂无可用采样。" }
        return "\(span)有采样 \(sampled)/\(rows.count) 个 · 发送 \(sent) 包 · 接收 \(received) 包 · 丢包 \(sent - received) 包"
    }

    var summary: String {
        [
            "批量 Ping 上线交接",
            "快照 \(snapshotTime)",
            "基线 \(baselineTime)",
            "\(scope) · 交接 \(rows.count) 个",
            "快照连通 \(onlineCount) 个 · \(span)零丢包 \(cleanTargets.count) 个 · 待复核 \(reviewTargets.count) 个",
            samplingSummary,
            "快照连通与待复核可重叠。业务服务可用性需另行核验。"
        ].joined(separator: "\n")
    }

    var tsv: String {
        var headers = ["目标", "IPv4", "快照时间", "基线", "范围", "快照状态", "核对结果", "复核依据"]
        if baselineDate != nil { headers += ["累计发送", "累计接收"] }
        headers += [
            "\(span)发送", "\(span)接收", "\(span)丢包", "累计丢包率 (%)",
            "最近 (ms)", "平均 (ms)", "最小 (ms)", "最大 (ms)", "抖动 (ms)"
        ]
        var lines = [headers.joined(separator: "\t")]
        lines.reserveCapacity(rows.count + 1)
        for row in rows {
            let stats = row.item.stats
            let loss = row.counts.flatMap { $0.sent > 0 ? $0.sent - $0.received : nil }
            var cells = [
                row.item.targetInput, row.ip ?? "—", snapshotTime, baselineTime, scope, row.item.state.label,
                row.clean ? "\(span)零丢包" : "待复核", row.reviewReason
            ]
            if baselineDate != nil { cells += [String(stats.sent), String(stats.received)] }
            cells += [
                row.counts.map { String($0.sent) } ?? "—",
                row.counts.map { String($0.received) } ?? "—",
                loss.map { String($0) } ?? "—",
                Self.number(stats.sent > 0 ? stats.lossPercent : nil),
                Self.number(stats.lastMs), Self.number(stats.avgMs),
                Self.number(stats.minMs), Self.number(stats.maxMs), Self.number(stats.stdDevMs)
            ]
            lines.append(cells.joined(separator: "\t"))
        }
        return lines.joined(separator: "\n")
    }

    @MainActor
    func saveGroup(named name: String, to store: PingTopStore) throws {
        try store.saveTargetGroup(named: name, items: rows.map(\.item))
    }

    private static func number(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        return String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), value)
    }
}

// MARK: - Checklist input and matching

enum PingChecklistError: LocalizedError {
    case oversized
    case unreadableText
    case malformedQuotes
    case discovering

    var errorDescription: String? {
        switch self {
        case .oversized: return "清单超过 2 MiB，请分批核对。"
        case .unreadableText: return "请选择 UTF-8 或带 BOM 的 UTF-16 文本文件。"
        case .malformedQuotes: return "请修正清单中的引号后再继续。"
        case .discovering: return "网段发现结束后可加入目标。"
        }
    }
}

struct PingChecklistInput {
    struct Match {
        var matchedEntries = 0
        var matchedIDs: Set<UUID> = []
        var missing: [String] = []
    }

    static let maxBytes = 2 * 1024 * 1024
    private static let columns = CharacterSet(charactersIn: "\t,，;；、")

    private var keys: Set<String> = []
    private(set) var entries: [String] = []
    private(set) var quotedCount = 0
    private(set) var quoteErrorCount = 0
    private(set) var duplicateCount = 0
    private(set) var invalidCount = 0
    private(set) var invalidExamples: [String] = []

    init() {}

    init(_ raw: String) throws {
        guard raw.utf8.count <= Self.maxBytes else { throw PingChecklistError.oversized }
        let scalars = raw.unicodeScalars
        let separators = Self.separators(in: scalars)
        let spaces = CharacterSet.whitespaces
        var cursor = scalars.startIndex
        if scalars.first == "\u{FEFF}" { scalars.formIndex(after: &cursor) }

        while cursor < scalars.endIndex {
            if separators.contains(scalars[cursor]) || spaces.contains(scalars[cursor]) {
                scalars.formIndex(after: &cursor)
                continue
            }
            let start = cursor
            let cell: String
            if scalars[cursor] == "\"" {
                scalars.formIndex(after: &cursor)
                let contentStart = cursor
                var contentEnd: String.Index?
                while cursor < scalars.endIndex {
                    let isQuote = scalars[cursor] == "\""
                    let next = scalars.index(after: cursor)
                    if isQuote {
                        if next < scalars.endIndex, scalars[next] == "\"" {
                            cursor = scalars.index(after: next)
                            continue
                        }
                        contentEnd = cursor
                        cursor = next
                        break
                    }
                    cursor = next
                }
                while cursor < scalars.endIndex, spaces.contains(scalars[cursor]), !separators.contains(scalars[cursor]) {
                    scalars.formIndex(after: &cursor)
                }
                if let contentEnd,
                   cursor == scalars.endIndex || separators.contains(scalars[cursor]) {
                    quotedCount += 1
                    cell = String(scalars[contentStart..<contentEnd]).replacingOccurrences(of: "\"\"", with: "\"")
                } else {
                    while cursor < scalars.endIndex, !separators.contains(scalars[cursor]) {
                        scalars.formIndex(after: &cursor)
                    }
                    reject(String(scalars[start..<cursor]), malformedQuote: true)
                    continue
                }
            } else {
                var hasQuote = false
                while cursor < scalars.endIndex, !separators.contains(scalars[cursor]) {
                    hasQuote = hasQuote || scalars[cursor] == "\""
                    scalars.formIndex(after: &cursor)
                }
                cell = String(scalars[start..<cursor])
                if hasQuote {
                    reject(cell, malformedQuote: true)
                    continue
                }
            }

            let value = cell.trimmingCharacters(in: .whitespacesAndNewlines)
            if value.isEmpty { continue }
            guard let target = try? TargetValidator.validateHostOrIP(value) else {
                reject(value)
                continue
            }
            if keys.insert(target.lowercased()).inserted {
                entries.append(target)
            } else {
                duplicateCount += 1
            }
        }
    }

    // A tab or CSV delimiter keeps spaces inside cells. A plain TXT list can also use spaces.
    private static func separators(in scalars: String.UnicodeScalarView) -> CharacterSet {
        var quoted = false
        for scalar in scalars {
            if scalar == "\"" {
                quoted.toggle()
            } else if !quoted && columns.contains(scalar) {
                return columns.union(.newlines)
            }
        }
        return .whitespacesAndNewlines
    }

    private mutating func reject(_ token: String, malformedQuote: Bool = false) {
        invalidCount += 1
        if malformedQuote { quoteErrorCount += 1 }
        if invalidExamples.count < 4 {
            invalidExamples.append(String(token.prefix(64)).split(whereSeparator: \.isNewline).joined(separator: " "))
        }
    }

    func match(in items: [HostMonitorItem]) -> Match {
        guard !entries.isEmpty else { return Match() }
        var matchedKeys: Set<String> = []
        var matchedIDs: Set<UUID> = []
        for item in items {
            let key = item.targetInput.lowercased()
            if keys.contains(key) {
                matchedKeys.insert(key)
                matchedIDs.insert(item.id)
            }
            if let ip = item.resolvedIP, ip != key, keys.contains(ip), validIP(ip) {
                matchedKeys.insert(ip)
                matchedIDs.insert(item.id)
            }
        }
        return Match(
            matchedEntries: matchedKeys.count,
            matchedIDs: matchedIDs,
            missing: entries.filter { !matchedKeys.contains($0.lowercased()) }
        )
    }

    @MainActor
    @discardableResult
    func applyScope(to store: PingTopStore) -> Bool {
        guard quoteErrorCount == 0 else { return false }
        let ids = match(in: store.items).matchedIDs
        guard !ids.isEmpty else { return false }
        store.resetFilters()
        store.scopedIDs = ids
        return true
    }

    @MainActor
    func addMissing(to store: PingTopStore) throws -> (added: Int, remaining: Int) {
        guard quoteErrorCount == 0 else { throw PingChecklistError.malformedQuotes }
        guard !store.isScanningCIDR else { throw PingChecklistError.discovering }
        if let error = store.targetGroupLoadError { throw error }
        let missing = match(in: store.items).missing
        guard !missing.isEmpty else { return (0, 0) }
        // The store owns target parsing, capacity checks, and insertion order.
        let batch = missing.prefix(CIDRExpander.maxExpandedTargets)
        let result = store.addTargetsFromText(batch.joined(separator: "\n"))
        return (result.added, missing.count - result.added)
    }

    static func readText(from url: URL) throws -> String {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey])
        guard values.isRegularFile == true else { throw PingChecklistError.unreadableText }

        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let bytes = try file.read(upToCount: maxBytes + 1) ?? Data()
        guard bytes.count <= maxBytes else { throw PingChecklistError.oversized }
        if bytes.starts(with: [0xFF, 0xFE]) || bytes.starts(with: [0xFE, 0xFF]) {
            if let text = String(data: bytes, encoding: .utf16) { return text }
        } else if let text = String(data: bytes, encoding: .utf8) {
            return text
        }
        throw PingChecklistError.unreadableText
    }
}

// MARK: - Native sheets

@MainActor
private final class PingHandoverSheetState: ObservableObject {
    @Published var snapshot: PingHandoverSnapshot?
    @Published var groupName = ""
    @Published var feedback: PingWorkflowFeedback?
}

@MainActor
struct PingHandoverSheet: View {
    let store: PingTopStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var ui = PingHandoverSheetState()

    var body: some View {
        PingWorkflowSheet(title: "上线交接单", symbol: "list.clipboard", close: { dismiss() }) {
            if let snapshot = ui.snapshot {
                handover(snapshot)
            }
        }
        .onAppear {
            if ui.snapshot == nil { ui.snapshot = PingHandoverSnapshot(store: store) }
        }
    }

    private func handover(_ snapshot: PingHandoverSnapshot) -> some View {
        let clean = snapshot.cleanTargets
        let review = snapshot.reviewTargets
        let ips = snapshot.onlineIPs
        return VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                Text("\(snapshot.rows.count) 个目标").font(DiagnosticTypography.section)
                Text(snapshot.scope).foregroundStyle(WorkbenchPalette.muted)
                Text("快照 \(snapshot.snapshotTime)")
                Text("基线 \(snapshot.baselineTime)")
            }
            .textSelection(.enabled)

            VStack(spacing: 8) {
                handoverRow("快照连通", icon: "checkmark.circle", count: snapshot.onlineCount,
                            button: "复制连通 IP", values: ips)
                handoverRow("\(snapshot.span)零丢包", icon: "shield", count: clean.count,
                            button: "复制零丢包目标", values: clean)
                handoverRow("待复核", icon: "flag", count: review.count,
                            button: "复制待复核目标", values: review)
            }
            .padding(12)
            .background(WorkbenchPalette.muted.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))

            VStack(alignment: .leading, spacing: 4) {
                Text(snapshot.samplingSummary)
                Text("快照连通与待复核可重叠。业务服务可用性需另行核验。")
                    .foregroundStyle(WorkbenchPalette.muted)
            }
            .fixedSize(horizontal: false, vertical: true)

            HStack {
                Button("复制交接摘要") { copy(snapshot.summary, message: "已复制交接摘要。") }
                    .buttonStyle(.borderedProminent)
                Button("复制到 Excel") { copy(snapshot.tsv, message: "已复制 \(snapshot.rows.count) 行，可粘贴到 Excel。") }
                    .disabled(snapshot.rows.isEmpty)
            }

            Divider()
            HStack {
                TextField("目标组名称", text: $ui.groupName)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("目标组名称")
                    .onSubmit { saveGroup(snapshot) }
                Button("将此筛选存为组") { saveGroup(snapshot) }
                    .disabled(!canSave(snapshot))
            }
            if let feedback = ui.feedback { feedback }
        }
    }

    private func handoverRow(_ title: String, icon: String, count: Int, button: String, values: [String]) -> some View {
        HStack(spacing: 8) {
            Label(title, systemImage: icon)
            Text("\(count) 个").monospacedDigit().foregroundStyle(WorkbenchPalette.muted)
            Spacer()
            Button(button) { copy(values.joined(separator: "\n"), message: "已复制 \(values.count) 项。") }
                .disabled(values.isEmpty)
        }
    }

    private func canSave(_ snapshot: PingHandoverSnapshot) -> Bool {
        !snapshot.rows.isEmpty && !ui.groupName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func saveGroup(_ snapshot: PingHandoverSnapshot) {
        guard canSave(snapshot) else { return }
        do {
            try snapshot.saveGroup(named: ui.groupName, to: store)
            ui.feedback = .init("已将快照中的 \(snapshot.rows.count) 个目标保存为组。")
            ui.groupName = ""
        } catch {
            ui.feedback = .init(error.localizedDescription, isError: true)
        }
    }

    private func copy(_ text: String, message: String) {
        ui.feedback = .copied(text, message: message)
    }
}

@MainActor
private final class PingChecklistSheetState: ObservableObject {
    @Published var raw = ""
    @Published var input = PingChecklistInput() {
        didSet { cached = nil }
    }
    private var cached: (revision: UInt64, match: PingChecklistInput.Match)?

    func comparison(in store: PingTopStore) -> PingChecklistInput.Match {
        if let cached, cached.revision == store.membershipRevision { return cached.match }
        let match = input.match(in: store.items)
        cached = (store.membershipRevision, match)
        return match
    }
    @Published var openFile = false
    @Published var feedback: PingWorkflowFeedback?
}

@MainActor
struct PingChecklistSheet: View {
    @ObservedObject var store: PingTopStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var ui = PingChecklistSheetState()

    var body: some View {
        PingWorkflowSheet(title: "核对上线清单", symbol: "checklist", close: { dismiss() }) {
            HStack {
                Text("待核对名单").font(DiagnosticTypography.section)
                Spacer()
                Button("打开 TXT / CSV…") { ui.openFile = true }
            }
            Text("粘贴 Excel 多行多列的 IPv4 或主机名。请先去掉表头和备注。")
                .foregroundStyle(WorkbenchPalette.muted)
            PingTopTargetEditor(text: Binding(get: { ui.raw }, set: { updateInput($0) }))
                .frame(height: 108)
                .background(WorkbenchPalette.muted.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
                .overlay {
                    RoundedRectangle(cornerRadius: 7).strokeBorder(.quaternary)
                        .allowsHitTesting(false)
                }
            if !ui.raw.isEmpty { comparison(ui.comparison(in: store)) }
            if let feedback = ui.feedback { feedback }
        }
        .fileImporter(isPresented: $ui.openFile, allowedContentTypes: [.plainText, .commaSeparatedText, .tabSeparatedText]) { result in
            do {
                updateInput(try PingChecklistInput.readText(from: result.get()))
            } catch {
                ui.feedback = .init(error.localizedDescription, isError: true)
            }
        }
    }

    private func comparison(_ match: PingChecklistInput.Match) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                Text("匹配 \(match.matchedEntries)")
                Text("未匹配 \(match.missing.count)")
                Text("重复 \(ui.input.duplicateCount)")
                Text("无效 \(ui.input.invalidCount)")
            }
            .font(DiagnosticTypography.label)
            .monospacedDigit()
            Text("带引号 \(ui.input.quotedCount) · 引号格式错误 \(ui.input.quoteErrorCount)")
                .foregroundStyle(WorkbenchPalette.muted)
            if match.matchedEntries != match.matchedIDs.count {
                Text("匹配项对应 \(match.matchedIDs.count) 个已载入目标。")
                    .foregroundStyle(WorkbenchPalette.muted)
            }
            if !match.missing.isEmpty {
                preview("未匹配（连通性未知）", entries: Array(match.missing.prefix(4)), count: match.missing.count)
            }
            if !ui.input.invalidExamples.isEmpty {
                preview("无效示例", entries: ui.input.invalidExamples, count: ui.input.invalidCount)
            }
            if ui.input.quoteErrorCount > 0 {
                Text(PingChecklistError.malformedQuotes.localizedDescription)
                    .foregroundStyle(WorkbenchPalette.warning)
            }
            checklistActions(match)
        }
    }

    private func preview(_ name: String, entries: [String], count: Int) -> some View {
        let suffix = count > entries.count ? " …" : ""
        return VStack(alignment: .leading, spacing: 3) {
            Text(name).font(DiagnosticTypography.label)
            Text(entries.joined(separator: "　") + suffix)
                .font(DiagnosticTypography.monoDetail)
                .foregroundStyle(WorkbenchPalette.muted)
                .textSelection(.enabled)
        }
    }

    @ViewBuilder
    private func checklistActions(_ match: PingChecklistInput.Match) -> some View {
        let malformed = ui.input.quoteErrorCount > 0
        let active = store.targetGroupLoadError != nil
        let discovering = store.isScanningCIDR

        HStack {
            Button("仅显示匹配目标") {
                if ui.input.applyScope(to: store) { dismiss() }
            }
            .buttonStyle(.borderedProminent)
            .disabled(match.matchedIDs.isEmpty || malformed)
            Button("复制未匹配") {
                let missing = ui.comparison(in: store).missing
                guard !missing.isEmpty else { return }
                ui.feedback = .copied(missing.joined(separator: "\n"), message: "已复制 \(missing.count) 个未匹配目标。")
            }
            .disabled(match.missing.isEmpty || malformed)
            Button("加入缺失目标", action: addMissing)
                .disabled(match.missing.isEmpty || malformed || active || discovering)
        }
        if !match.missing.isEmpty && !malformed {
            if discovering {
                Text(PingChecklistError.discovering.localizedDescription).foregroundStyle(WorkbenchPalette.muted)
            } else if active {
                HStack {
                    Text("暂停监控后可加入缺失目标。").foregroundStyle(WorkbenchPalette.muted)
                    Spacer()
                    Button("暂停全部") { store.pauseAll() }
                }
            }
        }
    }

    private func updateInput(_ text: String) {
        ui.raw = text
        do {
            ui.input = try PingChecklistInput(text)
            ui.feedback = nil
        } catch {
            ui.input = PingChecklistInput()
            ui.feedback = .init(error.localizedDescription, isError: true)
        }
    }

    private func addMissing() {
        do {
            let result = try ui.input.addMissing(to: store)
            let added = "已加入 \(result.added) 个目标。"
            let message = result.remaining == 0 ? added : "\(added)还有 \(result.remaining) 个目标未加入，请检查列表容量。"
            ui.feedback = .init(message)
        } catch {
            ui.feedback = .init(error.localizedDescription, isError: true)
        }
    }
}

private struct PingWorkflowFeedback: View {
    let message: String
    let isError: Bool

    init(_ message: String, isError: Bool = false) {
        self.message = message
        self.isError = isError
    }

    @MainActor
    static func copied(_ text: String, message: String) -> Self {
        DiagnosticExporterUI.copyText(text) ? Self(message) : Self("复制失败，请重试。", isError: true)
    }

    var body: some View {
        Text(message).foregroundStyle(isError ? WorkbenchPalette.failure : WorkbenchPalette.muted)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct PingWorkflowSheet<Content: View>: View {
    let title: String
    let symbol: String
    let close: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(title, systemImage: symbol)
                    .font(DiagnosticTypography.title)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("关闭", action: close).keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10, content: content)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
            }
        }
        .font(DiagnosticTypography.body)
        .frame(width: 548, height: 444)
    }
}
