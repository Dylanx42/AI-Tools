import SwiftUI

@MainActor
final class PingTargetGroupPrompt: ObservableObject, Identifiable {
    enum Action { case rename, delete }

    let action: Action
    let group: PingTopTargetGroup
    @Published var name: String
    @Published var error: String?

    init(_ action: Action, group: PingTopTargetGroup) {
        self.action = action
        self.group = group
        self.name = group.name
    }
}

struct PingTargetGroupActions: View {
    let group: PingTopTargetGroup
    @Binding var prompt: PingTargetGroupPrompt?

    var body: some View {
        Button("重命名目标组…") { prompt = PingTargetGroupPrompt(.rename, group: group) }
        Button("删除目标组", role: .destructive) { prompt = PingTargetGroupPrompt(.delete, group: group) }
    }
}

struct PingTargetGroupForm: View {
    let store: PingTopStore
    @ObservedObject var prompt: PingTargetGroupPrompt
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if prompt.action == .rename {
                Text("重命名目标组").font(DiagnosticTypography.section)
                TextField("目标组名称", text: $prompt.name)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("目标组名称")
                    .onChange(of: prompt.name) { _ in prompt.error = nil }
            } else {
                Text("删除目标组？").font(DiagnosticTypography.section)
                Text(verbatim: prompt.group.name).fontWeight(.semibold)
                    .lineLimit(3).help(prompt.group.name)
                Text("仅删除本机保存的目标组记录，不影响当前监控列表中的主机。")
                    .foregroundStyle(WorkbenchPalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = prompt.error {
                Text(error).font(DiagnosticTypography.detail).foregroundStyle(WorkbenchPalette.failure)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("取消", action: close).keyboardShortcut(.cancelAction)
                if prompt.action == .delete {
                    Button("删除目标组", role: .destructive, action: confirm)
                } else {
                    Button("保存名称", action: confirm).keyboardShortcut(.defaultAction)
                }
            }
        }
        .font(DiagnosticTypography.body)
        .foregroundStyle(WorkbenchPalette.ink)
    }

    private func confirm() {
        do {
            switch prompt.action {
            case .rename: try store.renameTargetGroup(id: prompt.group.id, to: prompt.name)
            case .delete: try store.deleteTargetGroup(id: prompt.group.id)
            }
            close()
        } catch {
            prompt.error = error.localizedDescription
        }
    }
}

@MainActor
private final class PingTopTargetGroupsPanelState: ObservableObject {
    @Published var prompt: PingTargetGroupPrompt?
    @Published var rebuildRevision: PingTopTargetGroupStorage.DamagedRevision?
    @Published var newGroupName = ""
    @Published var errorMessage: String?
}

@MainActor
struct PingTopTargetGroupsPanel: View {
    @ObservedObject var store: PingTopStore
    let onLoad: () -> Void
    @StateObject private var state = PingTopTargetGroupsPanelState()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let prompt = state.prompt {
                PingTargetGroupForm(store: store, prompt: prompt, close: dismissAction)
            } else if let damagedRevision = state.rebuildRevision {
                confirmation(
                    title: "重建本机目标组记录？",
                    name: state.newGroupName,
                    message: "现有记录无法读取。重建会覆盖该记录并保存当前列表。",
                    button: "重建并保存"
                ) {
                    try save(replacing: damagedRevision)
                }
            } else {
                overview
            }
            if state.prompt == nil, let errorMessage = state.errorMessage {
                Text(errorMessage)
                    .font(DiagnosticTypography.detail)
                    .foregroundStyle(WorkbenchPalette.failure)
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
                    .foregroundStyle(WorkbenchPalette.warning)
            } else if store.targetGroups.isEmpty {
                Text("还没有保存的目标组。")
                    .foregroundStyle(WorkbenchPalette.muted)
            } else {
                Text("载入会去重追加并保留现有统计。请手动开始或恢复监控。")
                    .font(DiagnosticTypography.detail)
                    .foregroundStyle(WorkbenchPalette.muted)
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
                    .foregroundStyle(WorkbenchPalette.warning)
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
                .foregroundStyle(WorkbenchPalette.muted)
        } else {
            Text("按导入顺序保存全部 \(store.totalCount) 个目标。")
                .font(DiagnosticTypography.detail)
                .foregroundStyle(WorkbenchPalette.muted)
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
                .foregroundStyle(WorkbenchPalette.muted)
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
                PingTargetGroupActions(group: group, prompt: $state.prompt)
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
            Text(message).font(DiagnosticTypography.detail).foregroundStyle(WorkbenchPalette.muted)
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
            state.rebuildRevision = damagedRevision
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

    private func dismissAction() {
        state.prompt = nil
        state.rebuildRevision = nil
        state.errorMessage = nil
    }

    private func perform(_ operation: () throws -> Void) {
        do {
            try operation()
            dismissAction()
        } catch {
            if let groupError = error as? PingTopTargetGroupError,
               [.storageChanged, .missingGroup, .unreadableStorage].contains(groupError) {
                state.rebuildRevision = nil
            }
            state.errorMessage = error.localizedDescription
        }
    }
}
