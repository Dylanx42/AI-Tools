import SwiftUI

// 使用属性包装器，兼容没有 SwiftUI 宏插件的命令行工具链。
private typealias PingMapState<Value> = SwiftUI.State<Value>

enum PingMapMetric: String, CaseIterable {
    case latest = "最近"
    case average = "平均"
    case peak = "峰值"
    case loss = "丢包率"

    var unit: String { self == .loss ? "%" : " ms" }

    func value(for row: HostMonitorItem) -> Double? {
        guard row.stats.sent > 0 else { return nil }
        let value: Double?
        switch self {
        case .latest: value = row.stats.lastMs
        case .average: value = row.stats.avgMs
        case .peak: value = row.stats.maxMs
        case .loss: value = row.stats.lossPercent
        }
        guard let value, value.isFinite, value >= 0 else { return nil }
        return value
    }

    func formatted(_ value: Double?) -> String {
        guard let value else { return "—" }
        return value.formatted(.number.precision(.fractionLength(0...2))) + unit
    }
}

enum PingMatrixReview: String, CaseIterable {
    case all = "全部目标"
    case latest = "最近 ≥ 50 ms"
    case loss = "丢包 ≥ 1.5%"
    case peak = "峰值 ≥ 600 ms"

    func matches(_ row: HostMonitorItem) -> Bool {
        switch self {
        case .all: return true
        case .latest: return (PingMapMetric.latest.value(for: row) ?? -.infinity) >= 50
        case .loss: return (PingMapMetric.loss.value(for: row) ?? -.infinity) >= 1.5
        case .peak: return (PingMapMetric.peak.value(for: row) ?? -.infinity) >= 600
        }
    }

    func scope(in rows: [HostMonitorItem]) -> Set<UUID> {
        // 空集合清除图选。指标按钮仅在有命中时提交 ID 快照。
        guard self != .all else { return [] }
        return Set(rows.lazy.filter(matches).map(\.id))
    }
}

private func mapColor(_ hex: UInt32) -> Color {
    Color(red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255,
          blue: Double(hex & 255) / 255)
}

private func mapTargetName(_ row: HostMonitorItem) -> String {
    row.resolvedIP ?? row.targetInput
}

@MainActor
struct PingFocusMatrix: View {
    let rows: [HostMonitorItem]
    let focusedID: UUID?
    let onFocus: (UUID) -> Void
    @Binding var review: PingMatrixReview

    var body: some View {
        let counts = Dictionary(uniqueKeysWithValues: PingMatrixReview.allCases.map { filter in
            (filter, filter == .all ? rows.count : rows.lazy.filter(filter.matches).count)
        })
        let sampled = rows.lazy.filter { $0.stats.sent > 0 }.count
        let priority = review
        GeometryReader { geometry in
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Label("现场复核", systemImage: "scope")
                        .font(.system(size: 19, weight: .semibold))
                    Text(sampled == 0 && !rows.isEmpty ? "暂无实测采样" : "\(sampled) / \(rows.count) 台已采样")
                        .font(.system(size: 11, weight: .medium)).monospacedDigit()
                        .foregroundStyle(mapColor(0xD6E5FF))
                        .lineLimit(1)
                    VStack(spacing: 4) {
                        HStack(spacing: 4) {
                            reviewButton(.all, count: counts[.all, default: 0])
                            reviewButton(.latest, count: counts[.latest, default: 0])
                        }
                        HStack(spacing: 4) {
                            reviewButton(.loss, count: counts[.loss, default: 0])
                            reviewButton(.peak, count: counts[.peak, default: 0])
                        }
                    }
                    .padding(.top, 4)
                }
                .frame(width: min(242, max(148, geometry.size.width * 0.42)))

                Rectangle().fill(.white.opacity(0.20)).frame(width: 1)
                    .padding(.vertical, 2).accessibilityHidden(true)

                PingMatrixSurface(rows: rows, priority: priority, priorityCount: counts[priority, default: 0],
                                  focusedID: focusedID, onFocus: onFocus)
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
        }
        .frame(minHeight: 130, idealHeight: 164, maxHeight: 200)
        .foregroundStyle(.white)
        .background(LinearGradient(colors: [mapColor(0x132E80), mapColor(0x204FCC), mapColor(0x2864DF)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private func reviewButton(_ filter: PingMatrixReview, count: Int) -> some View {
        let selected = review == filter
        return Button {
            review = filter
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(filter.rawValue)
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1).minimumScaleFactor(0.78)
                Text(count.formatted())
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(selected || filter == .all ? .white : mapColor(0xFFDA8A))
            }
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 29)
            .background(.white.opacity(selected ? 0.24 : 0.11), in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.white.opacity(selected ? 0.66 : 0.14)))
        }
        .buttonStyle(.plain)
        .disabled(filter != .all && count == 0)
        .accessibilityLabel("\(filter.rawValue)，\(count) 台")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(filter == .all ? "清除矩阵筛选" : "将当前命中的 \(count) 台目标应用到列表")
    }
}

struct PingMatrixLayout {
    let count: Int
    let columns: Int
    let pitch: CGFloat
    let origin: CGPoint

    init(count: Int, size: CGSize) {
        self.count = count
        let width = max(1, size.width - 8)
        let height = max(1, size.height - 8)
        columns = min(max(1, count), max(1, Int(ceil(sqrt(CGFloat(count) * width / height)))))
        let lines = max(1, (count + columns - 1) / columns)
        pitch = min(26, width / CGFloat(columns), height / CGFloat(lines))
        origin = CGPoint(x: (size.width - CGFloat(columns) * pitch) / 2,
                         y: (size.height - CGFloat(lines) * pitch) / 2)
    }

    func rect(at index: Int) -> CGRect {
        let gap = pitch * 0.11
        return CGRect(x: origin.x + CGFloat(index % columns) * pitch + gap,
                      y: origin.y + CGFloat(index / columns) * pitch + gap,
                      width: pitch - 2 * gap, height: pitch - 2 * gap)
    }

    func index(at point: CGPoint) -> Int? {
        let x = (point.x - origin.x) / pitch
        let y = (point.y - origin.y) / pitch
        guard x >= 0, y >= 0, x < CGFloat(columns), y < CGFloat((count + columns - 1) / columns) else { return nil }
        let index = Int(y) * columns + Int(x)
        return index < count ? index : nil
    }
}

@MainActor
private struct PingMatrixSurface: View {
    let rows: [HostMonitorItem]
    let priority: PingMatrixReview
    let priorityCount: Int
    let focusedID: UUID?
    let onFocus: (UUID) -> Void
    @PingMapState private var hoverID: UUID?

    var body: some View {
        let hover = rows.firstIndex { $0.id == hoverID }
        let focus = rows.firstIndex { $0.id == focusedID }
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Text("目标矩阵").font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 2)
                Text(priority == .all ? "黄色为异常或超阈值 · 每格 1 台" : "黄色为命中目标 · 每格 1 台").font(.system(size: 10, weight: .medium))
                    .foregroundStyle(mapColor(0xDAE8FF))
                    .fixedSize()
            }

            if rows.isEmpty {
                Text("当前范围没有目标")
                    .font(.system(size: 12)).foregroundStyle(mapColor(0xD6E5FF))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.black.opacity(0.13), in: RoundedRectangle(cornerRadius: 7))
            } else {
                GeometryReader { geometry in
                    let layout = PingMatrixLayout(count: rows.count, size: geometry.size)
                    ZStack {
                        Canvas { context, _ in
                            var cells = [Path(), Path(), Path()]
                            for (index, row) in rows.enumerated() {
                                let rect = layout.rect(at: index)
                                let baseTone = row.stats.sent > 0 ? 1 : 0
                                let highlight = priority == .all
                                    ? row.state.isAbnormal || PingMatrixReview.latest.matches(row) ||
                                        PingMatrixReview.loss.matches(row) || PingMatrixReview.peak.matches(row)
                                    : priority.matches(row)
                                let tone = highlight ? 2 : baseTone
                                let corner = min(2, rect.width * 0.22)
                                cells[tone].addRoundedRect(in: rect, cornerSize: CGSize(width: corner, height: corner))
                            }
                            context.fill(cells[0], with: .color(mapColor(0xAFC9EF).opacity(0.32)))
                            context.fill(cells[1], with: .color(mapColor(0x9DD8FF).opacity(priority == .all ? 0.86 : 0.48)))
                            context.fill(cells[2], with: .color(mapColor(0xFFCD72)))
                        }
                        ForEach(Set([focus, hover].compactMap { $0 }).sorted(), id: \.self) { index in
                            let rect = layout.rect(at: index)
                            RoundedRectangle(cornerRadius: 3).strokeBorder(.white, lineWidth: 1.4)
                                .frame(width: max(6, rect.width + 4), height: max(6, rect.height + 4))
                                .position(x: rect.midX, y: rect.midY)
                                .allowsHitTesting(false)
                        }
                    }
                    .background(.black.opacity(0.15), in: RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.white.opacity(0.15)).allowsHitTesting(false))
                    .contentShape(Rectangle())
                    .gesture(SpatialTapGesture().onEnded { tap in
                        if let index = layout.index(at: tap.location) { onFocus(rows[index].id) }
                    })
                    .onContinuousHover { phase in
                        let next: UUID?
                        switch phase {
                        case .active(let location): next = layout.index(at: location).map { rows[$0].id }
                        case .ended: next = nil
                        }
                        if next != hoverID { hoverID = next }
                    }
                    .accessibilityLabel("目标矩阵")
                    .accessibilityValue("\(rows.count) 台")
                    .accessibilityHint("点选色块查看目标详情")
                }

                HStack(spacing: 5) {
                    if let index = hover ?? focus {
                        let row = rows[index]
                        Text(mapTargetName(row)).font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .truncationMode(.middle).layoutPriority(1)
                        Spacer(minLength: 0)
                        Text(row.state.label).foregroundStyle(mapColor(0xD6E5FF))
                        Text(PingMapMetric.latest.formatted(PingMapMetric.latest.value(for: row)))
                            .monospacedDigit().fixedSize()
                    } else if priority != .all && priorityCount > 0 {
                        Circle().fill(mapColor(0xFFCD72)).frame(width: 7, height: 7)
                        Text("\(priority.rawValue) · \(priorityCount) 台").foregroundStyle(mapColor(0xFFDA8A))
                    } else {
                        Text(priority == .all ? "点选色块查看详情" : "当前没有指标命中")
                            .foregroundStyle(mapColor(0xD6E5FF))
                    }
                }
                .font(.system(size: 10)).lineLimit(1)
                .frame(height: 15, alignment: .leading)
            }
        }
    }
}

// MARK: - 网段星图

@MainActor
struct PingSubnetOrbit: View {
    let rows: [HostMonitorItem]
    let focusedID: UUID?
    let onFocus: (UUID) -> Void
    let onScope: (Set<UUID>) -> Void

    @PingMapState private var metric: PingMapMetric = .latest

    init(rows: [HostMonitorItem], focusedID: UUID?, onFocus: @escaping (UUID) -> Void,
         onScope: @escaping (Set<UUID>) -> Void) {
        self.rows = rows
        self.focusedID = focusedID
        self.onFocus = onFocus
        self.onScope = onScope
    }

    var body: some View {
        GeometryReader { geometry in
            let headerHeight: CGFloat = geometry.size.height < 255 ? 32 : 44
            let footerHeight: CGFloat = geometry.size.height < 255 ? 26 : 34
            let size = CGSize(width: geometry.size.width, height: max(0, geometry.size.height - headerHeight - footerHeight))
            let plot = PingOrbitPlot(rows: rows, metric: metric, size: size)
            VStack(spacing: 0) {
                header.frame(height: headerHeight)
                if rows.isEmpty {
                    Text("当前范围没有目标")
                        .font(.system(size: 13)).foregroundStyle(mapColor(0xA9BFCA))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    PingOrbitSurface(plot: plot, rows: rows, metric: metric, focusedID: focusedID,
                                    onFocus: onFocus, onScope: onScope)
                        .frame(width: size.width, height: size.height)
                }
                footer(limits: plot.limits).frame(height: footerHeight)
            }
        }
        .frame(idealWidth: 690, maxWidth: 1700, minHeight: 120, idealHeight: 432, maxHeight: 900)
        .foregroundStyle(mapColor(0xECF6FA))
        .background(mapColor(0x101A25))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.13)).allowsHitTesting(false))
    }

    private var header: some View {
        HStack(spacing: 8) {
            Label("网段星图", systemImage: "circle.hexagongrid")
                .font(.system(size: 16, weight: .semibold)).lineLimit(1)
            Spacer(minLength: 0)
            HStack(spacing: 2) {
                ForEach(PingMapMetric.allCases, id: \.self) { choice in
                    let selected = metric == choice
                    Button { metric = choice } label: {
                        Text(choice.rawValue).font(.system(size: 11, weight: .medium))
                            .foregroundStyle(selected ? mapColor(0xBFF5E8) : mapColor(0xACBDC9))
                            .padding(.horizontal, 8).frame(height: 23)
                            .background(selected ? mapColor(0x254A50) : Color.clear, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(3)
            .background(mapColor(0x0C151F), in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.09)).allowsHitTesting(false))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("星图指标")
        }
        .padding(.horizontal, 14)
    }

    private func footer(limits: ClosedRange<Double>?) -> some View {
        VStack(spacing: 0) {
            Rectangle().fill(.white.opacity(0.10)).frame(height: 1).accessibilityHidden(true)
            HStack(spacing: 10) {
                if let limits {
                    HStack(spacing: 6) {
                        Text(metric.formatted(limits.lowerBound))
                        Capsule().fill(LinearGradient(colors: Array(pingOrbitColors.dropFirst()),
                                                       startPoint: .leading, endPoint: .trailing))
                            .frame(minWidth: 24, idealWidth: 72, maxWidth: 72, minHeight: 4, maxHeight: 4)
                        Text(metric.formatted(limits.upperBound))
                    }
                    .monospacedDigit().lineLimit(1)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(metric.rawValue)范围")
                } else if !rows.isEmpty {
                    Text("暂无\(metric.rawValue)采样")
                }
                Spacer(minLength: 0)
                if !rows.isEmpty {
                    ViewThatFits(in: .horizontal) {
                        Text("点网段 · 拖动框选").fixedSize()
                        Text("拖动框选").fixedSize()
                    }
                    .lineLimit(1)
                }
                Button { onScope([]) } label: {
                    Label("清除选区", systemImage: "arrow.uturn.backward")
                        .fontWeight(.medium).foregroundStyle(mapColor(0xA2E8DA)).fixedSize()
                }
                .buttonStyle(.plain)
            }
            .font(.system(size: 11)).foregroundStyle(mapColor(0xA9BFCA))
            .padding(.horizontal, 14).frame(maxHeight: .infinity)
        }
    }
}

private let pingOrbitColors = [
    mapColor(0x697C91), mapColor(0x54DCC5), mapColor(0x5CCED9), mapColor(0x74B6F2),
    mapColor(0x999CF6), mapColor(0xBD94F3), mapColor(0xE1A1D4), mapColor(0xF3B38E), mapColor(0xFFD17F)
]

struct PingOrbitGeometry: Sendable {
    static let turn = CGFloat.pi * 2
    let size: CGSize
    let center: CGPoint
    let radiusX: CGFloat
    let radiusY: CGFloat

    init(size: CGSize) {
        self.size = size
        center = CGPoint(x: size.width / 2, y: size.height / 2)
        radiusY = max(1, min(size.height * 0.434, size.width * 0.34))
        radiusX = max(1, min(size.width / 2 - 109, radiusY * 1.65))
    }

    func point(_ angle: CGFloat, radius: CGFloat) -> CGPoint {
        CGPoint(x: center.x + cos(angle) * radiusX * radius,
                y: center.y + sin(angle) * radiusY * radius)
    }

    func ring(_ radius: CGFloat) -> Path {
        Path(ellipseIn: CGRect(x: center.x - radiusX * radius, y: center.y - radiusY * radius,
                              width: 2 * radiusX * radius, height: 2 * radiusY * radius))
    }

    func arc(from start: CGFloat, to end: CGFloat) -> Path {
        var path = Path()
        path.addArc(center: .zero, radius: 1, startAngle: .radians(start), endAngle: .radians(end), clockwise: false,
                    transform: CGAffineTransform(a: radiusX, b: 0, c: 0, d: radiusY, tx: center.x, ty: center.y))
        return path
    }
}

enum PingOrbitHit: Equatable {
    case star(UUID)
    case group(UInt32?)
}

/// 布局随目标、指标或尺寸更新。指针移动只读取同一份点位和分组。
final class PingOrbitPlot: Sendable {
    struct Star: Sendable {
        let id: UUID
        let rowIndex: Int
        let groupIndex: Int
        let start: CGPoint
        let point: CGPoint
        let radius: CGFloat
        let tone: Int
    }

    struct Group: Sendable {
        let network: UInt32?
        let stars: Range<Int>
        let start: CGFloat
        let end: CGFloat

        var title: String { network.map { Prefix(network: $0, bits: 24).text } ?? "未解析目标" }
        var midAngle: CGFloat { (start + end) / 2 }
    }

    struct Label: Identifiable, Sendable {
        let id: Int
        let anchor: CGPoint
        let rect: CGRect
    }

    let geometry: PingOrbitGeometry
    let stars: [Star]
    let groups: [Group]
    let labels: [Label]
    let limits: ClosedRange<Double>?
    private let starIndices: [UUID: Int]

    init(rows: [HostMonitorItem], metric: PingMapMetric, size: CGSize) {
        let geometry = PingOrbitGeometry(size: size)
        self.geometry = geometry
        let values = rows.map { metric.value(for: $0) }
        let measured = values.compactMap { $0 }
        let limits = measured.min().flatMap { low in measured.max().map { low...$0 } }
        self.limits = limits
        var buckets: [UInt32?: [(row: Int, address: UInt32)]] = [:]
        for (index, row) in rows.enumerated() {
            let address = row.resolvedIP.flatMap(Prefix.number) ?? Prefix.number(row.targetInput)
            let network = address.map { $0 & 0xFFFF_FF00 }
            buckets[network, default: []].append((index, address ?? 0))
        }
        let networks = buckets.keys.sorted { ($0.map(UInt64.init) ?? .max) < ($1.map(UInt64.init) ?? .max) }
        let gap = min(0.05, 0.74 / CGFloat(max(1, networks.count)))
        let baseShare = min(0.16, 1.3 / CGFloat(max(1, networks.count)))
        let remaining = PingOrbitGeometry.turn - (gap + baseShare) * CGFloat(networks.count)
        var angle = -CGFloat.pi / 2 + gap / 2
        var groups: [Group] = []
        var stars: [Star] = []
        stars.reserveCapacity(rows.count)
        var starIndices: [UUID: Int] = [:]
        starIndices.reserveCapacity(rows.count)
        let low = limits?.lowerBound ?? 0
        let span = (limits?.upperBound ?? 0) - low
        for network in networks {
            let members = buckets[network, default: []].sorted {
                ($0.address, rows[$0.row].targetInput) < ($1.address, rows[$1.row].targetInput)
            }
            let width = baseShare + remaining * CGFloat(members.count) / CGFloat(rows.count)
            let step = width / CGFloat(members.count)
            let starRange = stars.count..<(stars.count + members.count)
            for (offset, member) in members.enumerated() {
                let heading = angle + step * (CGFloat(offset) + 0.5)
                let value = values[member.row]
                let strength = value.map { span > 0 ? CGFloat(min(1, max(0, ($0 - low) / span))) : 0 }
                let distance = strength.map { 0.49 + 0.40 * sqrt($0) } ?? 0.44
                let tone = strength.map { 1 + Int(($0 * CGFloat(pingOrbitColors.count - 2)).rounded()) } ?? 0
                let id = rows[member.row].id
                starIndices[id] = stars.count
                stars.append(Star(id: id, rowIndex: member.row, groupIndex: groups.count,
                                  start: geometry.point(heading, radius: 0.36),
                                  point: geometry.point(heading, radius: distance),
                                  radius: min(3.0, max(0.65, geometry.radiusY * step * 0.26)), tone: tone))
            }
            groups.append(Group(network: network, stars: starRange, start: angle, end: angle + width))
            angle += width + gap
        }
        self.stars = stars
        self.groups = groups
        self.starIndices = starIndices
        labels = Self.placeLabels(groups, geometry: geometry)
    }

    func star(_ id: UUID?) -> Star? {
        id.flatMap { starIndices[$0] }.map { stars[$0] }
    }

    func ids(in rect: CGRect) -> Set<UUID> {
        Set(stars.lazy.filter { rect.contains($0.point) }.map(\.id))
    }

    func ids(in group: Group) -> Set<UUID> {
        Set(stars[group.stars].map(\.id))
    }

    func hit(at point: CGPoint) -> PingOrbitHit? {
        if let label = labels.first(where: { $0.rect.contains(point) }) {
            return .group(groups[label.id].network)
        }
        let x = (point.x - geometry.center.x) / geometry.radiusX
        let y = (point.y - geometry.center.y) / geometry.radiusY
        let radius = hypot(x, y)
        if (0.94...1.12).contains(radius) {
            let rawAngle = atan2(y, x)
            let angle = rawAngle < -.pi / 2 ? rawAngle + PingOrbitGeometry.turn : rawAngle
            if let group = groups.first(where: { $0.start <= angle && angle <= $0.end }) {
                return .group(group.network)
            }
        }
        guard (0.27...1.04).contains(radius) else { return nil }
        var nearest: UUID?
        var nearestDistance: CGFloat = 81
        for star in stars {
            let dx = point.x - star.point.x
            let dy = point.y - star.point.y
            let distance = dx * dx + dy * dy
            if distance < nearestDistance {
                nearest = star.id
                nearestDistance = distance
            }
        }
        return nearest.map(PingOrbitHit.star)
    }

    private static func placeLabels(_ groups: [Group], geometry: PingOrbitGeometry) -> [Label] {
        let spacing: CGFloat = 23
        let height = geometry.size.height
        let capacity = max(0, Int((height - 6) / spacing))
        guard capacity > 0, geometry.size.width >= 330 else { return [] }
        var left: [(id: Int, point: CGPoint)] = []
        var right: [(id: Int, point: CGPoint)] = []
        for (id, group) in groups.enumerated() {
            let anchor = geometry.point(group.midAngle, radius: 1.025)
            if anchor.x < geometry.center.x { left.append((id, anchor)) }
            else { right.append((id, anchor)) }
        }
        let width: CGFloat = 97
        var labels: [Label] = []
        for side in [left, right] {
            guard let first = side.first else { continue }
            let x = first.point.x < geometry.center.x
                ? geometry.center.x - geometry.radiusX - width - 6
                : geometry.center.x + geometry.radiusX + 6
            let entries = side.sorted { groups[$0.id].stars.count > groups[$1.id].stars.count }
                .prefix(capacity).sorted { $0.point.y < $1.point.y }
            var nextY: CGFloat = 12
            for (index, entry) in entries.enumerated() {
                let upper = height - 12 - CGFloat(entries.count - index - 1) * spacing
                let y = min(upper, max(entry.point.y, nextY))
                labels.append(Label(id: entry.id, anchor: entry.point,
                                    rect: CGRect(x: x, y: y - 10, width: width, height: 20)))
                nextY = y + spacing
            }
        }
        return labels
    }
}

@MainActor
private struct PingOrbitSurface: View {
    let plot: PingOrbitPlot
    let rows: [HostMonitorItem]
    let metric: PingMapMetric
    let focusedID: UUID?
    let onFocus: (UUID) -> Void
    let onScope: (Set<UUID>) -> Void
    @PingMapState private var hover: PingOrbitHit?
    @PingMapState private var emptySelection = false
    @GestureState private var marquee: CGRect?

    var body: some View {
        let focus = plot.star(focusedID)
        let pointed = hoveredStar
        let group = activeGroup(star: pointed ?? focus)
        ZStack {
            PingOrbitCanvas(plot: plot).equatable().accessibilityHidden(true)
            Canvas { context, _ in
                if let group {
                    context.stroke(plot.geometry.arc(from: group.start, to: group.end),
                                   with: .color(mapColor(0x8FEED9)), lineWidth: 2)
                }
                if let focus { drawHighlight(focus, context: context, color: .white) }
                if let pointed, pointed.id != focus?.id {
                    drawHighlight(pointed, context: context, color: mapColor(0x8FEED9))
                }
                if let marquee {
                    let shape = Path(marquee)
                    context.fill(shape, with: .color(mapColor(0x5DE5C5).opacity(0.16)))
                    context.stroke(shape, with: .color(mapColor(0x8FEED9)),
                                   style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                }
            }
            .allowsHitTesting(false).accessibilityHidden(true)

            readout(star: pointed ?? focus, group: group)
                .position(plot.geometry.center).allowsHitTesting(false)

            if emptySelection && marquee == nil {
                Text("选区内没有目标")
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(mapColor(0x263E48), in: Capsule())
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, 4).allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .gesture(selectionGesture)
        .onContinuousHover { phase in
            let next: PingOrbitHit?
            switch phase {
            case .active(let location): next = marquee == nil ? plot.hit(at: location) : nil
            case .ended: next = nil
            }
            if next != hover { hover = next }
        }
        .accessibilityLabel("按 IPv4 /24 排列的网段星图")
        .accessibilityHint("点选主机查看详情，点选网段或拖动框选目标")
    }

    private var hoveredStar: PingOrbitPlot.Star? {
        guard marquee == nil, case .star(let id) = hover else { return nil }
        return plot.star(id)
    }

    private func activeGroup(star: PingOrbitPlot.Star?) -> PingOrbitPlot.Group? {
        if marquee == nil, case .group(let network) = hover {
            return plot.groups.first { $0.network == network }
        }
        return star.map { plot.groups[$0.groupIndex] }
    }

    private func readout(star: PingOrbitPlot.Star?, group: PingOrbitPlot.Group?) -> some View {
        let size = min(40, max(17, plot.geometry.radiusY * 0.29))
        let title: String
        let reading: String
        let caption: String
        var readingSize = size
        if case .group = hover, marquee == nil, let group {
            title = group.title
            reading = "\(group.stars.count)"
            caption = "台目标"
        } else if let star {
            let target = rows[star.rowIndex]
            title = mapTargetName(target)
            caption = target.state.label
            if let value = metric.value(for: target) {
                reading = metric.formatted(value)
            } else {
                reading = "暂无数据"
                readingSize = min(16, size)
            }
        } else {
            title = "\(plot.groups.count) 个分组"
            reading = "\(rows.count)"
            caption = "台目标"
        }
        return VStack(spacing: 2) {
            Text(title)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(mapColor(0x9FD4D1))
            Text(reading)
                .font(.system(size: readingSize, weight: .semibold, design: .rounded)).monospacedDigit()
                .foregroundStyle(mapColor(0xEBFBFA))
            Text(caption)
                .font(.system(size: 10)).foregroundStyle(mapColor(0xACC3D0))
        }
        .lineLimit(1).minimumScaleFactor(0.70).truncationMode(.middle)
        .frame(width: max(50, plot.geometry.radiusX * 0.72))
        .accessibilityElement(children: .combine)
    }

    private var selectionGesture: some Gesture {
        DragGesture(minimumDistance: 6)
            .exclusively(before: SpatialTapGesture())
            .updating($marquee) { phase, rect, _ in
                if case .first(let drag) = phase { rect = selectionRect(from: drag) }
            }
            .onEnded { phase in
                hover = nil
                emptySelection = false
                switch phase {
                case .first(let drag):
                    let ids = plot.ids(in: selectionRect(from: drag))
                    emptySelection = ids.isEmpty
                    if !ids.isEmpty { onScope(ids) }
                case .second(let tap):
                    switch plot.hit(at: tap.location) {
                    case .star(let id): onFocus(id)
                    case .group(let network):
                        if let group = plot.groups.first(where: { $0.network == network }) { onScope(plot.ids(in: group)) }
                    case nil: break
                    }
                }
            }
    }

    private func selectionRect(from drag: DragGesture.Value) -> CGRect {
        CGRect(x: drag.startLocation.x, y: drag.startLocation.y,
               width: drag.translation.width, height: drag.translation.height).standardized
    }

    private func drawHighlight(_ star: PingOrbitPlot.Star, context: GraphicsContext, color: Color) {
        var ray = Path()
        ray.move(to: star.start)
        ray.addLine(to: star.point)
        context.stroke(ray, with: .color(color.opacity(0.77)), lineWidth: 1.5)
        let halo = CGRect(x: star.point.x - 6, y: star.point.y - 6, width: 12, height: 12)
        context.fill(Path(ellipseIn: halo), with: .color(color.opacity(0.20)))
        context.stroke(Path(ellipseIn: halo), with: .color(color), lineWidth: 1.3)
        context.fill(Path(ellipseIn: halo.insetBy(dx: 4, dy: 4)), with: .color(color))
    }
}

/// 合并同色的点和射线，悬停或框选时由上层单独绘制高亮。
private struct PingOrbitCanvas: View, Equatable {
    let plot: PingOrbitPlot

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.plot === rhs.plot }

    var body: some View {
        Canvas { context, size in
            let geo = plot.geometry
            context.fill(geo.ring(1.12), with: .radialGradient(
                Gradient(colors: [mapColor(0x1B3A44), mapColor(0x101A25).opacity(0)]),
                center: geo.center, startRadius: 2, endRadius: max(geo.radiusX, geo.radiusY) * 1.2
            ))

            var grid = Path()
            for y in stride(from: 12.0, to: size.height, by: 21) {
                for x in stride(from: 12.0, to: size.width, by: 21) {
                    grid.addEllipse(in: CGRect(x: x, y: y, width: 1.15, height: 1.15))
                }
            }
            context.fill(grid, with: .color(mapColor(0x476372).opacity(0.40)))

            for radius in [0.36, 0.53, 0.70, 0.88, 1.045] {
                context.stroke(geo.ring(radius), with: .color(mapColor(0x4C727E).opacity(0.54)),
                               style: StrokeStyle(lineWidth: 0.7, dash: radius == 0.36 ? [] : [2, 4]))
            }

            var arcs = Path(), dividers = Path()
            for group in plot.groups {
                let width = group.end - group.start
                if width * geo.radiusX >= 3 {
                    arcs.addPath(geo.arc(from: group.start, to: group.end))
                    dividers.move(to: geo.point(group.start, radius: 0.38))
                    dividers.addLine(to: geo.point(group.start, radius: 0.97))
                } else {
                    arcs.move(to: geo.point(group.start, radius: 1))
                    arcs.addLine(to: geo.point(group.end, radius: 1))
                }
            }
            context.stroke(arcs, with: .color(mapColor(0x6E99A0)), lineWidth: 1.3)
            context.stroke(dividers, with: .color(mapColor(0x38616D).opacity(0.60)), lineWidth: 0.65)

            var rays = Array(repeating: Path(), count: pingOrbitColors.count)
            var dots = rays
            for star in plot.stars {
                let radius = star.radius
                rays[star.tone].move(to: star.start)
                rays[star.tone].addLine(to: star.point)
                dots[star.tone].addEllipse(in: CGRect(x: star.point.x - radius, y: star.point.y - radius,
                                                     width: radius * 2, height: radius * 2))
            }
            for tone in pingOrbitColors.indices {
                let color = pingOrbitColors[tone]
                context.stroke(rays[tone], with: .color(color.opacity(tone == 0 ? 0.26 : 0.46)), lineWidth: 0.9)
                context.fill(dots[tone], with: .color(color))
            }

            context.fill(geo.ring(0.35), with: .color(mapColor(0x101E2A)))
            for label in plot.labels {
                let left = label.anchor.x < geo.center.x
                let side = left ? label.rect.maxX : label.rect.minX
                var leader = Path()
                leader.move(to: label.anchor)
                leader.addLine(to: CGPoint(x: side, y: label.rect.midY))
                context.stroke(leader, with: .color(mapColor(0x507684)), lineWidth: 0.75)
                context.fill(Path(roundedRect: label.rect, cornerRadius: 4), with: .color(mapColor(0x172A37)))
                let group = plot.groups[label.id]
                context.draw(Text(group.title).font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundColor(mapColor(0xB6CBD4)), at: CGPoint(x: label.rect.midX, y: label.rect.midY))
            }
        }
    }
}
