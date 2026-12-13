import Foundation

@MainActor
func testPingTopMaps() throws {
    let store = PingTopStore()
    store.addTargetsFromText("192.0.2.1 192.0.2.2")
    let ids = store.items.map(\.id)
    store.applyProbeResults([(ids[0], store.reserveProbeSequence(for: ids[0]), .success(.reply(rttMs: 72, sourceIP: "192.0.2.1"))),
                             (ids[1], store.reserveProbeSequence(for: ids[1]), .success(.timeout))])
    store.presentation = .matrix
    store.matrixReview = .latest
    precondition(store.filteredAndSortedItems.map(\.id) == [ids[0]])
    precondition(store.matrixSourceItems.count == 2)
    store.presentation = .list
    store.presentation = .matrix
    precondition(store.matrixReview == .latest)
    store.matrixReview = .loss
    precondition(store.filteredAndSortedItems.map(\.id) == [ids[1]])
    store.resetFilters()
    precondition(store.filteredAndSortedItems.count == 2)
    let pending = HostMonitorItem(targetInput: "pending.example")
    let atThreshold = HostMonitorItem(targetInput: "192.0.2.19", stats: RollingPingStats(rtts: [600, 50]))
    let timeout = HostMonitorItem(targetInput: "host.example", resolvedIP: "192.0.2.3",
                                  stats: RollingPingStats(rtts: [699, nil]))
    let below = HostMonitorItem(targetInput: "192.0.3.2", stats: RollingPingStats(rtts: [599, 49.99]))
    let lossSamples = Array<Double?>(repeating: 1, count: 197) + [nil, nil, nil]
    let packetLoss = HostMonitorItem(targetInput: "192.0.3.12", stats: RollingPingStats(rtts: lossSamples))
    let rows = [pending, atThreshold, timeout, below, packetLoss]

    precondition(PingMapMetric.loss.value(for: pending) == nil, "未发送的目标没有丢包率")
    precondition(PingMapMetric.loss.value(for: atThreshold) == 0)
    precondition(PingMapMetric.latest.value(for: timeout) == nil, "末次超时没有 RTT")
    precondition(PingMatrixReview.latest.scope(in: rows) == [atThreshold.id])
    precondition(PingMatrixReview.loss.scope(in: rows) == [timeout.id, packetLoss.id])
    precondition(PingMatrixReview.peak.scope(in: rows) == [atThreshold.id, timeout.id])
    precondition(PingMatrixReview.all.scope(in: rows).isEmpty)

    for count in [0, 1, 37, 355, 16_384] {
        let grid = PingMatrixLayout(count: count, size: CGSize(width: 185, height: 62))
        precondition(grid.index(at: CGPoint(x: -1, y: -1)) == nil)
        for index in 0..<count {
            let rect = grid.rect(at: index)
            precondition(grid.index(at: CGPoint(x: rect.midX, y: rect.midY)) == index)
        }
        let unused = grid.rect(at: count)
        precondition(grid.index(at: CGPoint(x: unused.midX, y: unused.midY)) == nil)
    }

    for size in [CGSize(width: 400, height: 202), CGSize(width: 1700, height: 822)] {
        let plot = PingOrbitPlot(rows: rows, metric: .latest, size: size)
        precondition(plot.groups.map(\.title) == ["192.0.2.0/24", "192.0.3.0/24", "未解析目标"])
        precondition(plot.ids(in: plot.groups[0]) == [atThreshold.id, timeout.id])
        precondition(plot.stars.prefix(2).map(\.id) == [timeout.id, atThreshold.id])
        precondition(plot.limits == 49.99...50)
        precondition(plot.star(timeout.id)?.tone == 0 && plot.star(atThreshold.id)?.tone != 0)
        let focus = plot.star(atThreshold.id)!
        precondition(plot.hit(at: focus.point) == .star(atThreshold.id))
        let bounds = CGRect(origin: .zero, size: size)
        precondition(plot.ids(in: bounds) == Set(rows.map(\.id)))
        let box = CGRect(x: focus.point.x - 2, y: focus.point.y - 2, width: 4, height: 4)
        precondition(plot.ids(in: box) == [atThreshold.id])
        precondition(plot.ids(in: CGRect(x: 0, y: 0, width: 5, height: 5)).isEmpty)
        for label in plot.labels {
            precondition(bounds.contains(label.rect))
            let point = CGPoint(x: label.rect.midX, y: label.rect.midY)
            precondition(plot.hit(at: point) == .group(plot.groups[label.id].network))
        }
        for group in plot.groups {
            precondition(plot.hit(at: plot.geometry.point(group.midAngle, radius: 1)) == .group(group.network))
        }

        let reordered = PingOrbitPlot(rows: rows.reversed(), metric: .latest, size: size)
        precondition(reordered.stars.map(\.point) == plot.stars.map(\.point))
        let peaked = PingOrbitPlot(rows: rows, metric: .peak, size: size)
        precondition(peaked.star(timeout.id)?.tone != 0 && peaked.limits == 1...699)

        var recovered = timeout
        recovered.stats.record(seq: 3, rttMs: 65)
        let refreshed = [pending, atThreshold, recovered, below, packetLoss]
        let updated = PingOrbitPlot(rows: refreshed, metric: .latest, size: size)
        precondition(updated.limits == 49.99...65 && updated.star(recovered.id)?.tone != 0)
        precondition(PingMatrixReview.latest.scope(in: refreshed) == [atThreshold.id, recovered.id])

        let pendingPlot = PingOrbitPlot(rows: [pending], metric: .loss, size: size)
        precondition(pendingPlot.limits == nil && pendingPlot.stars.count == 1 && pendingPlot.stars[0].tone == 0)
        let empty = PingOrbitPlot(rows: [], metric: .latest, size: size)
        precondition(empty.stars.isEmpty && empty.groups.isEmpty && empty.limits == nil && empty.hit(at: .zero) == nil)
    }

    let denseRows = (0..<16_384).map { index in
        HostMonitorItem(targetInput: "198.18.\(index / 256).\(index % 256)",
                        stats: RollingPingStats(rtts: [Double(index % 231)]), token: UInt32(index + 1))
    }
    let dense = PingOrbitPlot(rows: denseRows, metric: .latest, size: CGSize(width: 400, height: 202))
    precondition(dense.stars.count == denseRows.count && dense.groups.count == 64)
    precondition(dense.ids(in: dense.groups[63]) == Set(denseRows.suffix(256).map(\.id)))
}
