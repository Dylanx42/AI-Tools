import SwiftUI

@MainActor
struct PingTopTargetGroupsButton: View {
    @ObservedObject var store: PingTopStore
    @Binding var isPresented: Bool
    let onLoad: () -> Void

    var body: some View {
        Button { isPresented.toggle() } label: {
            Label("常用目标组", systemImage: "bookmark")
        }
        .buttonStyle(.bordered)
        .fixedSize()
        .help("保存、载入和管理本机常用目标组")
        .popover(isPresented: $isPresented) {
            PingTopTargetGroupsPanel(store: store) {
                isPresented = false
                onLoad()
            }
        }
    }
}

@MainActor
private final class PingTopTargetGroupsPanelState: ObservableObject {
    enum ManagementAction {
        case rename(PingTopTargetGroup)
        case delete(PingTopTargetGroup)
        case rebuild(PingTopTargetGroupStorage.DamagedRevision)
    }

    @Published var action: ManagementAction?
    @Published var newGroupName = ""
    @Published var editedName = ""
    @Published var errorMessage: String?
}

@MainActor
struct PingTopTargetGroupsPanel: View {
    @ObservedObject var store: PingTopStore
    let onLoad: () -> Void
    @StateObject private var state = PingTopTargetGroupsPanelState()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch state.action {
            case nil:
                overview
            case .rename(let group):
                Text("重命名目标组").font(DiagnosticTypography.section)
                TextField("目标组名称", text: $state.editedName)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { rename(group) }
                HStack {
                    Spacer()
                    Button("取消", action: dismissAction)
                    Button("保存名称") { rename(group) }
                }
            case .delete(let group):
                confirmation(
                    title: "删除目标组？",
                    name: group.name,
                    message: "将删除此组在本机保存的记录。",
                    button: "删除目标组"
                ) {
                    try store.deleteTargetGroup(id: group.id)
                }
            case .rebuild(let damagedRevision):
                confirmation(
                    title: "重建本机目标组记录？",
                    name: state.newGroupName,
                    message: "现有记录无法读取。重建会覆盖该记录并保存当前列表。",
                    button: "重建并保存"
                ) {
                    try save(replacing: damagedRevision)
                }
            }
            if let errorMessage = state.errorMessage {
                Text(errorMessage)
                    .font(DiagnosticTypography.detail)
                    .foregroundStyle(.red)
            }
        }
        .controlSize(.small)
        .padding(12)
        .frame(width: 360)
        .onAppear(perform: refresh)
    }

    @ViewBuilder
    private var overview: some View {
        HStack(alignment: .firstTextBaseline) {
            if store.damagedTargetGroupRevision != nil {
                Text("本机目标组记录无法读取。")
                    .foregroundStyle(.orange)
            } else if store.targetGroups.isEmpty {
                Text("还没有保存的目标组。")
                    .foregroundStyle(.secondary)
            } else {
                Text("载入会去重追加并保留现有统计。请手动开始或恢复监控。")
                    .font(DiagnosticTypography.detail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button("刷新", action: refresh)
                .fixedSize()
                .help("重新读取本机目标组")
        }
        if !store.targetGroups.isEmpty {
            if let error = store.targetGroupLoadError {
                Text(error.localizedDescription)
                    .font(DiagnosticTypography.detail)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(store.targetGroups) { group in
                        groupRow(group)
                            .frame(height: 28)
                    }
                }
                .padding(.trailing, 8)
            }
            .frame(height: min(CGFloat(store.targetGroups.count) * 32, 192))
        }
        Divider()
        if store.items.isEmpty {
            Text("添加目标后即可保存当前列表。")
                .font(DiagnosticTypography.detail)
                .foregroundStyle(.secondary)
        } else {
            Text("按导入顺序保存全部 \(store.totalCount) 个目标。")
                .font(DiagnosticTypography.detail)
                .foregroundStyle(.secondary)
            HStack {
                TextField("目标组名称", text: $state.newGroupName)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(requestSave)
                Button(store.damagedTargetGroupRevision != nil ? "重建并保存…" : "保存当前列表", action: requestSave)
                    .fixedSize()
                    .disabled(!hasGroupName)
            }
        }
    }

    private func groupRow(_ group: PingTopTargetGroup) -> some View {
        HStack(spacing: 8) {
            Text(group.name)
                .lineLimit(1)
                .help(group.name)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("\(group.targets.count) 个")
                .font(DiagnosticTypography.detail)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .fixedSize()
            Button("载入并追加") {
                perform {
                    try store.loadTargetGroup(id: group.id)
                    onLoad()
                }
            }
            .fixedSize()
            .disabled(store.targetGroupLoadError != nil)
            .accessibilityLabel("载入并追加 \(group.name)")
            Menu {
                Button("重命名…") {
                    state.errorMessage = nil
                    state.editedName = group.name
                    state.action = .rename(group)
                }
                Button("删除…", role: .destructive) {
                    state.errorMessage = nil
                    state.action = .delete(group)
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("管理 \(group.name)")
            .help("重命名或删除目标组")
        }
    }

    private func confirmation(
        title: String, name: String, message: String, button: String, operation: @escaping () throws -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(DiagnosticTypography.section)
            Text(name).lineLimit(2).help(name)
            Text(message).font(DiagnosticTypography.detail).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("取消", action: dismissAction)
                Button(button, role: .destructive) { perform(operation) }
            }
        }
    }

    private var hasGroupName: Bool {
        !state.newGroupName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func requestSave() {
        guard hasGroupName else { return }
        if let damagedRevision = store.damagedTargetGroupRevision {
            state.errorMessage = nil
            state.action = .rebuild(damagedRevision)
        } else {
            perform { try save() }
        }
    }

    private func refresh() {
        perform { try store.refreshTargetGroups() }
    }

    private func save(replacing damagedRevision: PingTopTargetGroupStorage.DamagedRevision? = nil) throws {
        try store.saveTargetGroup(named: state.newGroupName, replacing: damagedRevision)
        state.newGroupName = ""
    }

    private func rename(_ group: PingTopTargetGroup) {
        perform { try store.renameTargetGroup(id: group.id, to: state.editedName) }
    }

    private func dismissAction() {
        state.action = nil
        state.errorMessage = nil
    }

    private func perform(_ operation: () throws -> Void) {
        do {
            try operation()
            dismissAction()
        } catch {
            if let groupError = error as? PingTopTargetGroupError,
               [.storageChanged, .missingGroup, .unreadableStorage].contains(groupError) {
                state.action = nil
            }
            state.errorMessage = error.localizedDescription
        }
    }
}
