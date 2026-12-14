import SwiftUI

@MainActor
private final class PingSidebarState: ObservableObject {
    @Published var hoveredGroupID: UUID?
    @Published var prompt: PingTargetGroupPrompt?
}

struct PingTopSidebar: View {
    @StateObject private var state = PingSidebarState()
    @ObservedObject var store: PingTopStore
    let manage: () -> Void
    let didSelect: (String?) -> Void

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 3) {
                entry("全部目标", "square.stack.3d.up", store.totalCount, active: store.scopeSource == nil) {
                    store.scopedIDs = nil
                    didSelect(nil)
                }
                entry("已勾选对比", "rectangle.split.2x1", store.checkedItems.count, active: store.scopeSource == .checked) {
                    store.selectChecked()
                    didSelect(nil)
                }
                heading("常用目标组") {
                    Button(action: manage) {
                        Image(systemName: "plus").frame(width: 24, height: 24).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityLabel("管理常用目标组").help("保存、载入或管理常用目标组")
                }
                if store.targetGroups.isEmpty {
                    Button(store.damagedTargetGroupRevision == nil ? "添加目标组" : "检查目标组记录", action: manage)
                        .buttonStyle(.plain).foregroundStyle(WorkbenchPalette.muted)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).frame(height: 32)
                }
                ForEach(store.targetGroups) { group in
                    groupRow(group)
                }
                let subnets = store.subnets
                if !subnets.isEmpty {
                    heading("网段分布") { Text("\(subnets.count)").monospacedDigit() }
                    ForEach(subnets) { subnet in
                        entry(subnet.id, "point.3.connected.trianglepath.dotted", subnet.members.count,
                              active: store.scopeSource == .subnet(subnet.id), network: true) {
                            store.selectSubnet(subnet)
                            didSelect(nil)
                        }
                    }
                }
                WorkbenchPalette.line.opacity(0.75).frame(height: 1).padding(.horizontal, 10).padding(.top, 12)
            }
            .padding(.horizontal, 12).padding(.top, 17).padding(.bottom, 20)
        }
        .frame(width: 244)
        .background(ThemeColorRole.sidebar.swiftUI.opacity(0.72))
        .overlay(alignment: .trailing) { WorkbenchPalette.line.frame(width: 1) }
        .sheet(item: $state.prompt) { prompt in
            PingTargetGroupForm(store: store, prompt: prompt) { state.prompt = nil }
                .padding(20).frame(width: 384)
                .background(WorkbenchPalette.canvas)
        }
    }

    private func groupRow(_ group: PingTopTargetGroup) -> some View {
        let active = store.scopeSource == .group(group.id)
        let showMenu = active || state.hoveredGroupID == group.id
        let actions = PingTargetGroupActions(group: group, prompt: $state.prompt)
        return entry(group.name, "folder", group.targets.count, active: active, reservesMenu: showMenu) {
            do { didSelect(try store.selectTargetGroup(group)) }
            catch { didSelect(error.localizedDescription) }
        }
        .overlay(alignment: .trailing) {
            // Keep the menu mounted while its popup takes the pointer outside the row.
            Menu { actions } label: {
                Image(systemName: "ellipsis").font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(WorkbenchPalette.muted).frame(width: 22, height: 26)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .padding(.trailing, 4)
            .accessibilityLabel("管理目标组 \(group.name)")
            .opacity(showMenu ? 1 : 0).allowsHitTesting(showMenu).accessibilityHidden(!showMenu)
        }
        .contextMenu { actions }
        .onHover { inside in
            if inside { state.hoveredGroupID = group.id }
            else if state.hoveredGroupID == group.id { state.hoveredGroupID = nil }
        }
    }

    private func heading<Accessory: View>(_ title: String, @ViewBuilder accessory: () -> Accessory) -> some View {
        HStack {
            Text(title).fontWeight(.semibold)
            Spacer()
            accessory()
        }
        .frame(height: 25).font(.system(size: 12)).foregroundStyle(WorkbenchPalette.muted)
        .padding(.horizontal, 11).padding(.top, 21).padding(.bottom, 4)
    }

    private func entry(_ title: String, _ symbol: String, _ count: Int, active: Bool, network: Bool = false,
                       reservesMenu: Bool = false,
                       action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: reservesMenu ? 5 : 8) {
                Image(systemName: symbol).font(.system(size: network ? 12 : 14)).frame(width: 17)
                    .foregroundStyle(active ? WorkbenchPalette.accent : WorkbenchPalette.muted)
                Text(verbatim: title)
                    .font(network ? .system(size: 12.5, design: .monospaced) : .system(size: 13.5))
                    .fontWeight(active ? .semibold : .regular)
                    .minimumScaleFactor(network || reservesMenu ? 0.88 : 1)
                    .lineLimit(1).foregroundStyle(WorkbenchPalette.ink)
                Spacer(minLength: 0)
                Text(String(count)).monospacedDigit().font(.system(size: 12))
                    .foregroundStyle(WorkbenchPalette.muted).fixedSize()
            }
            .padding(.leading, 10).padding(.trailing, reservesMenu ? 32 : 10)
            .frame(height: network ? 32 : 36)
            .background(active ? WorkbenchPalette.line.opacity(0.55) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(title).accessibilityAddTraits(active ? .isSelected : [])
    }
}
