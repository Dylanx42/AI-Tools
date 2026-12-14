import AppKit
import Combine
import SwiftUI

struct ReturnFocus {
    private(set) var operation: UUID?
    mutating func arm(_ id: UUID, key: Bool) { operation = key ? id : nil }
    mutating func relinquish() { operation = nil }
    mutating func consume(_ id: UUID, visible: Bool, foregroundAllowed: Bool) -> Bool {
        guard operation == id else { return false }
        operation = nil
        return visible && foregroundAllowed
    }
}

@MainActor final class Workbench: NSObject, NSWindowDelegate {
    let window: NSWindow = WorkbenchWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 720),
                                           styleMask: [.titled, .closable, .resizable, .miniaturizable],
                                           backing: .buffered, defer: false)
    let refreshButton = NSButton()
    var refresh: () -> Void = {}
    let interfaceList = NSStackView()
    private(set) var interfaceRows: [NetworkInterfaceRow] = []
    private let emptyInterfaces = NSTextField(labelWithString: "暂无网卡")
    let copyParameters = NSButton()
    private let sendTo: NSPopUpButton = NetworkMenuButton(frame: .zero, pullsDown: true)
    let presets = NSStackView()
    let mode = NetworkModePicker()
    let address = NSTextField(), mask = NSTextField(), gateway = NSTextField(), saveName = NSTextField()
    let destination = NSTextField(), nextHop = NSTextField()
    let current = NetworkStatusOverview()
    let targetText = NSTextField(wrappingLabelWithString: "")
    private var editor: NSStackView!
    private var manualFields: NSStackView!
    private let wifiScope = NSTextField(wrappingLabelWithString: "此 IPv4 配置属于当前网络位置的 Wi-Fi 服务，切换热点后可能继续沿用。")
    private var routeEditorCard: NSView!
    private var showsRouteEditor = true
    private lazy var reviewActions = column(spacing: 0)
    private lazy var footer = makeFooter()
    private let reviewBar = WorkbenchSurface(fill: WorkbenchPalette.paper)
    private var review: NSView!
    private var reviewFields: NSStackView!
    private let reviewHeading = NSTextField(labelWithString: "")
    private var timelineCard: NSView!
    let preview = NSTextField(wrappingLabelWithString: "")
    let timeline = NSTextField(wrappingLabelWithString: "")
    let note = NSTextField(wrappingLabelWithString: "")
    let primary = WorkbenchPrimaryButton()
    let secondary = NSButton(), adjust = NSButton(), details = NSButton()
    let detailText = NSTextField(wrappingLabelWithString: "")
    private let advanced = NSStackView()
    private let emptyPresets = NSTextField(labelWithString: "暂无预设")
    let restoreButton: NSButton = NetworkSidebarButton(), routeUndo: NSButton = NetworkSidebarButton()
    let history: NSButton = NetworkSidebarButton(), newButton: NSButton = NetworkSidebarButton()
    let probeButton = NSButton()
    let copyButton = NSButton(), deleteButton = NSButton()
    var onDevice: (String) -> Void = { _ in }
    var onPreset: (String) -> Void = { _ in }
    var onClosed: () -> Void = {}, onRead: () -> Void = {}
    var revise: () -> Void = {}
    var action: () -> Void = {}, back: () -> Void = {}, restore: () -> Void = {}, undo: () -> Void = {}
    var probe: () -> Void = {}, recent: () -> Void = {}, new: () -> Void = {}, copy: () -> Void = {}, delete: () -> Void = {}
    var onQuickTransferToTab: (Int) -> Void = { _ in }
    var onTabChanged: (Int) -> Void = { _ in }
    var onThemeSelected: (WorkbenchTheme) -> Void = { _ in }
    var onIconSelected: (WorkbenchIcon) -> Void = { _ in }

    private(set) var pingTopStore = PingTopStore()
    private(set) var mtrStore = MTRStore()
    private(set) var nmapStore = NmapStore()
    private(set) var jointStore = JointDiagnosisStore()
    private(set) var interfaceContext = DiagnosticInterfaceContext()
    private(set) var selectedTabIndex: Int = 0

    private let selection = WorkbenchSelection()
    private let diagnosticNotice = NSTextField(wrappingLabelWithString: "")
    private var diagnosticNoticeRow: NSView!
    private var diagnosticNoticeHeight: NSLayoutConstraint!
    private var interfaceChanges: AnyCancellable?
    private var exitChanges: AnyCancellable?
    private var diagnosticSelectionChanges: AnyCancellable?
    private var actionNotice: String?
    private var interfaceWarning: String?
    private var hasDiagnosticSnapshot = false
    private var usesPreviewFixtures = false
    private var tabViews: [NSView] = []
    private var pingTopHost: NSHostingView<PingTopView>!
    private var mtrHost: NSHostingView<MTRView>!
    private var nmapHost: NSHostingView<NmapView>!
    private var jointHost: NSHostingView<JointDiagnosisView>!
    nonisolated(unsafe) private var keyMonitor: Any?

    private var serviceKeys: [String] = [], presetIDs: [String] = []
    private var fields: [NSControl] { mode.segments + [address, mask, gateway, saveName, destination, nextHop] }
    private let aliasStore: InterfaceAliasStore
    private var aliasChanges: AnyCancellable?
    private var displayedNetworkService: Service?
    private var interfaceSelectionEnabled = true
    private var editable = true
    var focus = ReturnFocus()

    init(aliasStore: InterfaceAliasStore? = nil) {
        self.aliasStore = aliasStore ?? .shared
        super.init()
        window.title = "网络工作台"
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 676, height: 520)
        window.delegate = self

        let root = WorkbenchSurface(fill: WorkbenchPalette.paper)
        window.contentView = root

        let navigation = makeHostingView(WorkbenchNavigation(selection: selection, select: { [weak self] tab in
            self?.selectTab(tab)
        }, selectTheme: { [weak self] theme in
            self?.onThemeSelected(theme)
        }, selectIcon: { [weak self] icon in
            self?.onIconSelected(icon)
        }))
        let contentContainer = NSView()
        let notice = WorkbenchSurface(fill: WorkbenchPalette.selection)
        diagnosticNotice.textColor = WorkbenchPalette.text
        diagnosticNotice.font = .systemFont(ofSize: 12, weight: .medium)
        diagnosticNotice.maximumNumberOfLines = 2
        diagnosticNotice.translatesAutoresizingMaskIntoConstraints = false
        let dismiss = NSButton(title: "关闭", target: self, action: #selector(dismissDiagnosticNotice))
        dismiss.isBordered = false
        dismiss.setAccessibilityLabel("关闭提示")
        dismiss.translatesAutoresizingMaskIntoConstraints = false
        notice.addSubview(diagnosticNotice)
        notice.addSubview(dismiss)
        diagnosticNoticeRow = notice
        notice.isHidden = true
        diagnosticNoticeHeight = notice.heightAnchor.constraint(equalToConstant: 0)
        window.backgroundColor = WorkbenchPalette.paper
        for view in [navigation, notice, contentContainer] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            navigation.topAnchor.constraint(equalTo: root.topAnchor),
            navigation.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            navigation.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            navigation.heightAnchor.constraint(equalToConstant: WorkbenchNavigation.height),
            diagnosticNoticeHeight,
            notice.topAnchor.constraint(equalTo: navigation.bottomAnchor),
            notice.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            notice.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            diagnosticNotice.leadingAnchor.constraint(equalTo: notice.leadingAnchor, constant: 18),
            diagnosticNotice.trailingAnchor.constraint(equalTo: dismiss.leadingAnchor, constant: -12),
            diagnosticNotice.centerYAnchor.constraint(equalTo: notice.centerYAnchor),
            dismiss.trailingAnchor.constraint(equalTo: notice.trailingAnchor, constant: -16),
            dismiss.centerYAnchor.constraint(equalTo: notice.centerYAnchor),
            contentContainer.topAnchor.constraint(equalTo: notice.bottomAnchor),
            contentContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            contentContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            contentContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        let networkTab = makeNetworkTab()
        pingTopHost = makeHostingView(makePingTopView())
        mtrHost = makeHostingView(makeMTRView())
        nmapHost = makeHostingView(makeNmapView())
        jointHost = makeHostingView(makeJointView())

        tabViews = [networkTab, pingTopHost, mtrHost, nmapHost, jointHost]
        for (idx, tabView) in tabViews.enumerated() {
            tabView.translatesAutoresizingMaskIntoConstraints = false
            tabView.isHidden = idx != 0
            contentContainer.addSubview(tabView)
            NSLayoutConstraint.activate([
                tabView.topAnchor.constraint(equalTo: contentContainer.topAnchor),
                tabView.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
                tabView.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
                tabView.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor)
            ])
        }

        rebuildNetworkKeyLoop()
        window.center()

        installKeyboardMonitor()
        observeDiagnosticInterfaces()
        aliasChanges = self.aliasStore.changes.sink { [weak self] id in self?.refreshInterfaceAlias(id) }
    }

    deinit {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    private func makeNetworkTab() -> NSView {
        let tab = NSView()
        let left = WorkbenchSurface(fill: WorkbenchPalette.sidebar)
        let divider = WorkbenchSurface(fill: WorkbenchPalette.border)
        let footerLine = WorkbenchSurface(fill: WorkbenchPalette.border)
        let sidebar = scrollColumn(makeSidebar(), margin: 12)
        let margin: CGFloat = 22
        let formWidth: CGFloat = 850
        let body = scrollColumn(makeNetworkForm(), margin: margin, limit: formWidth)
        let main = column(spacing: 0)
        main.addFullWidth(body)
        main.addFullWidth(reviewBar)
        reviewBar.isHidden = true

        for view in [left, divider, main] {
            view.translatesAutoresizingMaskIntoConstraints = false
            tab.addSubview(view)
        }
        left.addSubview(sidebar)
        reviewBar.addSubview(footerLine)
        reviewBar.addSubview(reviewActions)
        for view in [sidebar, footerLine, reviewActions] { view.translatesAutoresizingMaskIntoConstraints = false }
        constrainColumn(reviewActions, in: reviewBar, margin: margin, limit: formWidth)
        NSLayoutConstraint.activate([
            left.leadingAnchor.constraint(equalTo: tab.leadingAnchor),
            left.topAnchor.constraint(equalTo: tab.topAnchor),
            left.bottomAnchor.constraint(equalTo: tab.bottomAnchor),
            left.widthAnchor.constraint(equalToConstant: 232),
            sidebar.leadingAnchor.constraint(equalTo: left.leadingAnchor),
            sidebar.trailingAnchor.constraint(equalTo: left.trailingAnchor),
            sidebar.topAnchor.constraint(equalTo: left.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: left.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: left.trailingAnchor),
            divider.topAnchor.constraint(equalTo: tab.topAnchor),
            divider.bottomAnchor.constraint(equalTo: tab.bottomAnchor),
            divider.widthAnchor.constraint(equalToConstant: 1),
            main.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
            main.trailingAnchor.constraint(equalTo: tab.trailingAnchor),
            main.topAnchor.constraint(equalTo: tab.topAnchor),
            main.bottomAnchor.constraint(equalTo: tab.bottomAnchor),
            footerLine.leadingAnchor.constraint(equalTo: reviewBar.leadingAnchor),
            footerLine.trailingAnchor.constraint(equalTo: reviewBar.trailingAnchor),
            footerLine.topAnchor.constraint(equalTo: reviewBar.topAnchor),
            footerLine.heightAnchor.constraint(equalToConstant: 1),
            reviewActions.topAnchor.constraint(equalTo: footerLine.bottomAnchor, constant: 9),
            reviewActions.bottomAnchor.constraint(equalTo: reviewBar.bottomAnchor, constant: -10)
        ])
        return tab
    }

    private func makeSidebar() -> NSStackView {
        let sidebar = column(spacing: 22)
        let adapter = sidebarSection("网络接口")
        emptyInterfaces.font = .systemFont(ofSize: 12)
        emptyInterfaces.textColor = WorkbenchPalette.secondary
        interfaceList.orientation = .vertical
        interfaceList.alignment = .leading
        interfaceList.spacing = 3
        interfaceList.isHidden = true
        adapter.addArrangedSubview(emptyInterfaces)
        adapter.addFullWidth(interfaceList)
        sidebar.addFullWidth(adapter)

        let library = sidebarSection("预设")
        emptyPresets.font = .systemFont(ofSize: 12)
        emptyPresets.textColor = WorkbenchPalette.secondary
        library.addArrangedSubview(emptyPresets)
        presets.orientation = .vertical
        presets.alignment = .leading
        presets.spacing = 3
        presets.isHidden = true
        library.addFullWidth(presets)
        configureSidebarButton(newButton, "新建方案", #selector(newClick), icon: "plus")
        library.addFullWidth(newButton)
        sidebar.addFullWidth(library)

        let recovery = sidebarSection("历史与恢复")
        configureSidebarButton(history, "最近一次结果", #selector(historyClick), icon: "clock")
        configureSidebarButton(restoreButton, "恢复上次配置", #selector(restoreClick), icon: "arrow.uturn.backward")
        configureSidebarButton(routeUndo, "撤销受管路由", #selector(undoClick), icon: "arrow.counterclockwise")
        restoreButton.toolTip = "预览恢复上次配置的方案"
        routeUndo.toolTip = "预览撤销受管路由的方案"
        for button in [history, restoreButton, routeUndo] { recovery.addFullWidth(button) }
        sidebar.addFullWidth(recovery)
        return sidebar
    }

    private func makeNetworkForm() -> NSStackView {
        let body = column(spacing: 10)
        configure(refreshButton, "刷新", #selector(refreshClick), icon: "arrow.clockwise", quiet: true)
        refreshButton.toolTip = "刷新接口与路由状态"
        configure(copyParameters, "复制参数", #selector(copyParametersClick), quiet: true)
        copyParameters.setAccessibilityLabel("复制 IPv4 参数")
        copyParameters.isEnabled = false
        for button in [refreshButton, copyParameters] {
            button.font = .systemFont(ofSize: 12, weight: .medium)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        sendTo.addItem(withTitle: "发送到")
        sendTo.font = .systemFont(ofSize: 12, weight: .medium)
        sendTo.toolTip = "将目的地址、网关或下一跳送至诊断"
        sendTo.setAccessibilityLabel("发送目标到诊断")
        for tab in WorkbenchTab.diagnostics {
            let item = NSMenuItem(title: tab.title, action: #selector(quickDiagClick(_:)), keyEquivalent: "")
            item.tag = tab.rawValue
            item.target = self
            sendTo.menu?.addItem(item)
        }
        current.installActions(refresh: refreshButton, copy: copyParameters, sendTo: sendTo)
        body.addFullWidth(card(current, vertical: 9))

        mode.onChange = { [weak self] in self?.modeChanged() }
        let modeRow = NSStackView(views: [sectionTitle("IPv4 配置"), NSView(), mode])
        modeRow.alignment = .centerY
        wifiScope.font = .systemFont(ofSize: 12, weight: .medium)
        wifiScope.textColor = WorkbenchPalette.secondary
        wifiScope.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        wifiScope.isHidden = true
        let modeSection = column(spacing: 4)
        modeSection.addFullWidth(modeRow)
        modeSection.addFullWidth(wifiScope)
        manualFields = column(spacing: 7)
        manualFields.addFullWidth(fieldPair(
            field("IP 地址", address, "IPv4"),
            field("子网掩码", mask, "255.255.255.0")
        ))
        manualFields.addFullWidth(fieldPair(
            field("网关（可选）", gateway, ""),
            field("保存为预设（可选）", saveName, "预设名称", monospaced: false)
        ))
        let ipv4 = column(spacing: 8)
        ipv4.addFullWidth(modeSection)
        ipv4.addFullWidth(manualFields)

        let route = column(spacing: 7)
        let routeHeading = NSStackView(views: [sectionTitle("临时路由"), caption("可选")])
        routeHeading.alignment = .firstBaseline
        route.addArrangedSubview(routeHeading)
        route.addFullWidth(fieldPair(
            field("目的", destination, "IPv4 或 CIDR"),
            field("下一跳", nextHop, "直连 IPv4 地址")
        ))
        editor = column(spacing: 9)
        editor.addFullWidth(card(ipv4, horizontal: 20, vertical: 11, elevated: true))
        routeEditorCard = card(route, horizontal: 20, vertical: 11, elevated: true)
        editor.addFullWidth(routeEditorCard)
        editor.addFullWidth(footer)
        body.addFullWidth(editor)

        reviewHeading.font = .systemFont(ofSize: 14, weight: .semibold)
        reviewHeading.textColor = WorkbenchPalette.text
        reviewFields = column(spacing: 5)
        reviewFields.addArrangedSubview(caption("目标配置"))
        reviewFields.addFullWidth(targetText)
        reviewFields.setCustomSpacing(12, after: targetText)
        reviewFields.addArrangedSubview(caption("临时路由"))
        reviewFields.addFullWidth(preview)
        let proposal = column(spacing: 12)
        proposal.addArrangedSubview(reviewHeading)
        proposal.addFullWidth(reviewFields)
        review = card(proposal)
        body.addFullWidth(review)
        review.isHidden = true

        let result = column(spacing: 8)
        result.addArrangedSubview(sectionTitle("操作时间线"))
        result.addFullWidth(timeline)
        timelineCard = card(result)
        body.addFullWidth(timelineCard)
        timelineCard.isHidden = true
        for text in [targetText, preview, timeline, detailText] {
            text.font = .systemFont(ofSize: 13)
            text.textColor = WorkbenchPalette.text
            text.isSelectable = true
            text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }

        configure(details, "详细信息", #selector(toggleDetails), icon: "chevron.right", quiet: true)
        details.setButtonType(.pushOnPushOff)
        body.addArrangedSubview(details)
        advanced.orientation = .vertical
        advanced.alignment = .leading
        advanced.spacing = 8
        configure(probeButton, "仅验证系统授权…", #selector(probeClick))
        configure(copyButton, "复制诊断摘要", #selector(copyClick))
        configure(deleteButton, "删除所选预设…", #selector(deleteClick))
        advanced.addFullWidth(detailText)
        advanced.addArrangedSubview(NSStackView(views: [probeButton, copyButton, deleteButton]))
        body.addFullWidth(advanced)
        advanced.isHidden = true
        return body
    }

    private func makeFooter() -> NSStackView {
        configure(primary, "预览方案", #selector(primaryClick))
        primary.font = .systemFont(ofSize: 13, weight: .semibold)
        primary.keyEquivalent = "\r"
        configure(adjust, "调整方案", #selector(reviseClick), quiet: true)
        configure(secondary, "取消方案", #selector(backClick), quiet: true)
        let actions = NSStackView(views: [NSView(), adjust, secondary, primary])
        actions.alignment = .centerY
        actions.spacing = 12
        let footer = column(spacing: 6)
        note.font = .systemFont(ofSize: 12, weight: .medium)
        note.textColor = WorkbenchPalette.secondary
        note.maximumNumberOfLines = 3
        footer.addFullWidth(note)
        footer.addFullWidth(actions)
        showNote("")
        adjust.isHidden = true
        secondary.isHidden = true
        return footer
    }

    private func configure(_ button: NSButton, _ title: String, _ action: Selector, icon: String? = nil, quiet: Bool = false) {
        button.title = title
        button.target = self
        button.action = action
        button.bezelStyle = quiet ? .recessed : .rounded
        if quiet { button.isBordered = false }
        button.font = .systemFont(ofSize: 13, weight: .medium)
        if let icon {
            button.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
            button.imagePosition = .imageLeading
        }
    }

    private func sidebarSection(_ title: String) -> NSStackView {
        let section = column(spacing: 4)
        let label = caption(title)
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        section.addArrangedSubview(label)
        return section
    }

    private func configureSidebarButton(_ button: NSButton, _ title: String, _ action: Selector, icon: String) {
        configure(button, title, action, icon: icon, quiet: true)
        button.font = .systemFont(ofSize: 13.5)
        button.heightAnchor.constraint(equalToConstant: 32).isActive = true
        button.alignment = .left
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    private func sectionTitle(_ value: String) -> NSTextField {
        let label = NSTextField(labelWithString: value)
        label.font = .systemFont(ofSize: 14, weight: .semibold)
        label.textColor = WorkbenchPalette.text
        return label
    }

    private func caption(_ value: String) -> NSTextField {
        let label = NSTextField(labelWithString: value)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = WorkbenchPalette.secondary
        return label
    }

    private func field(_ title: String, _ input: NSTextField, _ placeholder: String, monospaced: Bool = true) -> NSStackView {
        input.bezelStyle = .roundedBezel
        input.font = monospaced ? .monospacedSystemFont(ofSize: 13, weight: .regular) : .systemFont(ofSize: 13)
        input.controlSize = .regular
        input.placeholderString = placeholder
        input.setAccessibilityLabel(title)
        let group = column(spacing: 3)
        group.addArrangedSubview(caption(title))
        group.addFullWidth(input)
        return group
    }

    private func fieldPair(_ first: NSView, _ second: NSView) -> NSStackView {
        let row = NSStackView(views: [first, second])
        row.alignment = .top
        row.distribution = .fillEqually
        row.spacing = 14
        return row
    }

    private func column(spacing: CGFloat) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        return stack
    }

    private func card(_ content: NSStackView, horizontal: CGFloat = 16, vertical: CGFloat = 13, elevated: Bool = false) -> NSView {
        let panel: NSView = elevated ? NetworkFormCard() :
            WorkbenchSurface(fill: WorkbenchPalette.panel, stroke: WorkbenchPalette.border, radius: 12)
        content.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: panel.topAnchor, constant: vertical),
            content.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: horizontal),
            content.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -horizontal),
            content.bottomAnchor.constraint(equalTo: panel.bottomAnchor, constant: -vertical)
        ])
        return panel
    }

    private func constrainColumn(_ column: NSView, in container: NSView, margin: CGFloat, limit: CGFloat?) {
        let useAvailableWidth = column.widthAnchor.constraint(equalTo: container.widthAnchor, constant: -2 * margin)
        guard let limit else {
            NSLayoutConstraint.activate([
                column.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: margin),
                useAvailableWidth
            ])
            return
        }
        useAvailableWidth.priority = .dragThatCannotResizeWindow
        NSLayoutConstraint.activate([
            column.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            column.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: margin),
            column.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -margin),
            column.widthAnchor.constraint(lessThanOrEqualToConstant: limit),
            useAvailableWidth
        ])
    }

    private func scrollColumn(_ content: NSStackView, margin: CGFloat, limit: CGFloat? = nil) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let document = FlippedView()
        scroll.documentView = document
        document.translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(content)
        // Use the full scroll view width to align the form with the fixed footer when a legacy scroller takes up space.
        constrainColumn(content, in: limit == nil ? document : scroll, margin: margin, limit: limit)
        NSLayoutConstraint.activate([
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            content.topAnchor.constraint(equalTo: document.topAnchor, constant: 21),
            content.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -17)
        ])
        return scroll
    }

    private func makeHostingView<V: View>(_ rootView: V) -> NSHostingView<V> {
        let host = NSHostingView(rootView: rootView)
        host.sizingOptions = []
        host.setContentHuggingPriority(.defaultLow, for: .horizontal)
        host.setContentHuggingPriority(.defaultLow, for: .vertical)
        host.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        host.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        return host
    }

    private func makePingTopView() -> PingTopView {
        PingTopView(
            store: pingTopStore,
            interfaceContext: interfaceContext,
            onSendToMTR: { [weak self] target in
                guard let self else { return }
                self.sendToMTR(target, interface: self.pingTopStore.selectedInterface)
            },
            onSendToNmap: { [weak self] target in
                guard let self else { return }
                self.sendToNmap(target, interface: self.pingTopStore.selectedInterface)
            },
            onSendToJoint: { [weak self] target in
                guard let self else { return }
                self.sendToJoint(target, interface: self.pingTopStore.selectedInterface)
            }
        )
    }

    func makeMTRView() -> MTRView {
        MTRView(
            store: mtrStore,
            interfaceContext: interfaceContext,
            onTransfer: { [weak self] tab, target, interface in
                guard let self else { return }
                switch tab {
                case .pingTop: self.sendToPingTop(target, interface: interface)
                case .nmap: self.sendToNmap(target, interface: interface)
                case .joint: self.sendToJoint(target, interface: interface)
                case .network, .mtr: break
                }
            }
        )
    }

    private var nmapTransferInterface: String? {
        if nmapStore.result?.hosts.isEmpty == false { return nmapStore.resultInterface }
        return nmapStore.selectedInterface
    }

    private func makeNmapView() -> NmapView {
        NmapView(
            store: nmapStore,
            interfaceContext: interfaceContext,
            onSendToPingTop: { [weak self] target in
                guard let self else { return }
                self.sendToPingTop(target, interface: self.nmapTransferInterface)
            },
            onSendToMTR: { [weak self] target in
                guard let self else { return }
                self.sendToMTR(target, interface: self.nmapTransferInterface)
            },
            onSendToJoint: { [weak self] target in
                guard let self else { return }
                self.sendToJoint(target, interface: self.nmapTransferInterface)
            }
        )
    }

    func makeJointView() -> JointDiagnosisView {
        JointDiagnosisView(
            store: jointStore,
            interfaceContext: interfaceContext,
            onSendToPingTop: { [weak self] _ in
                guard let self, let snapshot = self.jointStore.snapshot else { return }
                self.sendToPingTop(snapshot.targetInput, interface: snapshot.interface)
            },
            onSendToMTR: { [weak self] _ in
                guard let self, let snapshot = self.jointStore.snapshot else { return }
                self.sendToMTR(snapshot.targetInput, interface: snapshot.interface)
            },
            onSendToNmap: { [weak self] _ in
                guard let self, let snapshot = self.jointStore.snapshot else { return }
                self.sendToNmap(snapshot.targetInput, interface: snapshot.interface)
            }
        )
    }

    private func installKeyboardMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let winNumber = event.windowNumber
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
            let key = event.charactersIgnoringModifiers?.lowercased()
            let repeating = event.isARepeat
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let self, self.acceptsInputShortcuts,
                      winNumber == 0 || self.window.windowNumber == winNumber else { return false }
                if key == "z", let manager = self.focusedTextEditor?.undoManager {
                    if flags == .command { manager.undo(); return true }
                    if flags == [.command, .shift] { manager.redo(); return true }
                }
                guard flags == .command, let key else { return false }
                if key == "v" {
                    if repeating && self.canPasteTargetsHere { return true }
                    return self.pasteInWorkbench()
                }
                if let digit = Int(key), WorkbenchTab(rawValue: digit - 1) != nil {
                    self.selectTab(digit - 1)
                    return true
                }
                return false
            }
            return handled ? nil : event
        }
    }

    private var acceptsInputShortcuts: Bool {
        NSApp.keyWindow === window && window.attachedSheet == nil
    }

    private var isReviewDraft: Bool { !review.isHidden && !secondary.isHidden }

    private var networkKeyOrder: [NSControl] {
        let sidebar = (interfaceRows as [NSControl]) + presets.arrangedSubviews.compactMap { $0 as? NSControl }
        let tools: [NSControl] = [newButton, history, restoreButton, routeUndo, refreshButton, copyParameters, sendTo]
        let detailsControls: [NSControl] = [details, probeButton, copyButton, deleteButton]
        let actions: [NSControl] = [adjust, secondary, primary]
        let form = editor.isHidden ? detailsControls + actions : fields + actions + detailsControls
        return sidebar + tools + form
    }

    private func rebuildNetworkKeyLoop() {
        let order = networkKeyOrder
        window.initialFirstResponder = order.first
        for (view, next) in zip(order, order.dropFirst() + order.prefix(1)) {
            view.nextKeyView = next
        }
    }

    private func canFocus(_ control: NSControl) -> Bool {
        control.window === window && !control.isHiddenOrHasHiddenAncestor
            && control.isEnabled && control.acceptsFirstResponder
    }

    @discardableResult
    private func focusNetworkControl(_ control: NSControl) -> Bool {
        guard canFocus(control), window.makeFirstResponder(control) else { return false }
        window.contentView?.layoutSubtreeIfNeeded()
        control.scrollToVisible(control.bounds)
        return true
    }

    fileprivate func handleNetworkKey(_ event: NSEvent) -> Bool {
        guard selectedTabIndex == WorkbenchTab.network.rawValue,
              window.attachedSheet == nil, NSApp.modalWindow == nil,
              let key = event.charactersIgnoringModifiers else { return false }
        let responder = window.firstResponder
        if let view = responder as? NSView, !view.isDescendant(of: tabViews[WorkbenchTab.network.rawValue]) {
            return false
        }

        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if flags.isEmpty && (key == "\u{F702}" || key == "\u{F703}"),
           mode.segments.contains(where: { $0 === responder }) {
            let segment = mode.segments[key == "\u{F702}" ? 0 : 1]
            if focusNetworkControl(segment) { segment.performClick(nil) }
            return true
        }
        let isDraftReturn = isReviewDraft && (key == "\r" || key == "\u{3}")
        if flags.isEmpty && (key == " " || isDraftReturn) {
            if let button = responder as? NSButton, canFocus(button),
               (isDraftReturn ? [adjust, secondary, primary].contains(button) : networkKeyOrder.contains(button)) {
                if !event.isARepeat { button.performClick(nil) }
                return true
            }
            return isDraftReturn
        }
        guard flags.subtracting(.shift).isEmpty, key == "\t" || key == "\u{19}",
              (responder as? NSTextView)?.hasMarkedText() != true else { return false }
        // Keep the network actions reachable with the system's text-field-only Tab setting.
        let order = networkKeyOrder.filter(canFocus)
        guard !order.isEmpty else { return false }
        let current = order.firstIndex { $0 === responder || $0.currentEditor().map { $0 === responder } == true }
        let backwards = flags.contains(.shift) || key == "\u{19}"
        let step = backwards ? -1 : 1
        let next = current.map { ($0 + step + order.count) % order.count } ?? (backwards ? order.count - 1 : 0)
        return focusNetworkControl(order[next])
    }

    var focusedTextEditor: NSTextView? {
        guard acceptsInputShortcuts, let editor = window.firstResponder as? NSTextView,
              editor.isEditable, !editor.isHiddenOrHasHiddenAncestor else { return nil }
        return editor
    }

    var canPasteTargetsHere: Bool {
        acceptsInputShortcuts && selectedTabIndex == WorkbenchTab.pingTop.rawValue &&
            !(window.firstResponder is NSTextView)
    }

    @discardableResult
    func pasteInWorkbench() -> Bool {
        if let editor = focusedTextEditor {
            editor.paste(nil)
            return true
        }
        guard canPasteTargetsHere else { return false }
        importPingTopClipboard()
        return true
    }

    func importPingTopClipboard(_ board: NSPasteboard = .general) {
        if selectedTabIndex != WorkbenchTab.pingTop.rawValue { selectTab(WorkbenchTab.pingTop.rawValue) }
        _ = pingTopStore.importClipboard(board)
    }

    func selectTab(_ index: Int) {
        guard let tab = WorkbenchTab(rawValue: index) else { return }
        if selectedTabIndex != index, !window.makeFirstResponder(nil) { return }
        if tab != .network { focus.relinquish() }
        selectedTabIndex = index
        selection.index = index
        for (i, view) in tabViews.enumerated() {
            view.isHidden = i != index
        }
        actionNotice = nil
        if tab != .network { refreshDiagnosticInterfaces() }
        if tab == .nmap && !nmapStore.isScanning {
            nmapStore.refreshBinaryAvailability()
        }
        checkSelectedDiagnosticInterface()
        onTabChanged(index)
    }

    func refreshDiagnosticInterfaces() {
        guard !usesPreviewFixtures else { return }
        interfaceContext.refresh()
    }

    private func observeDiagnosticInterfaces() {
        exitChanges = interfaceContext.$defaultExitLabel.removeDuplicates().sink { [weak self] label in
            self?.current.setDefaultExit(label)
        }
        interfaceChanges = interfaceContext.$interfaces.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in
            guard let self else { return }
            self.hasDiagnosticSnapshot = true
            self.checkSelectedDiagnosticInterface()
        }
        let selections = [
            pingTopStore.$selectedInterface, mtrStore.$selectedInterface,
            nmapStore.$selectedInterface, jointStore.$selectedInterface
        ]
        diagnosticSelectionChanges = Publishers.MergeMany(selections.map { $0.removeDuplicates().dropFirst() })
            .receive(on: RunLoop.main).sink { [weak self] _ in self?.checkSelectedDiagnosticInterface() }
    }

    private func checkSelectedDiagnosticInterface() {
        if hasDiagnosticSnapshot, let tab = WorkbenchTab(rawValue: selectedTabIndex),
           let device = diagnosticInterface(for: tab),
           !interfaceContext.interfaces.contains(where: { $0.device == device }) {
            interfaceWarning = "指定的出接口 \(device) 已不可用，请重新选择出接口。"
        } else {
            interfaceWarning = nil
        }
        renderDiagnosticNotice()
    }

    func showDiagnosticNotice(_ message: String?) {
        actionNotice = message
        renderDiagnosticNotice()
    }

    private func renderDiagnosticNotice() {
        let message = actionNotice ?? interfaceWarning
        guard diagnosticNotice.stringValue != (message ?? "") else { return }
        diagnosticNotice.stringValue = message ?? ""
        diagnosticNoticeRow.isHidden = message == nil
        diagnosticNoticeHeight.constant = message == nil ? 0 : 38
        if let message, window.isKeyWindow {
            NSAccessibility.post(element: diagnosticNotice, notification: .announcementRequested,
                                 userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        }
    }

    @objc private func dismissDiagnosticNotice() {
        actionNotice = nil
        interfaceWarning = nil
        renderDiagnosticNotice()
    }

    private func prepareTransfer(to tab: WorkbenchTab, interface: String?) -> Bool {
        selectTab(tab.rawValue)
        guard selectedTabIndex == tab.rawValue else { return false }
        let running = isRunning(tab)
        if tab == .pingTop, running || !pingTopStore.items.isEmpty {
            let currentInterface = pingTopStore.selectedInterface
            if currentInterface == interface { return true }
            let currentExit = currentInterface ?? "系统自动选路"
            let sourceExit = interface ?? "系统自动选路"
            showDiagnosticNotice("出接口冲突。\(tab.title) 使用 \(currentExit)，来源页使用 \(sourceExit)。请统一出接口后重试。")
            return false
        }
        if running {
            showDiagnosticNotice("\(tab.title)正在运行，请结束当前任务后重试。")
            return false
        }
        setDiagnosticInterface(interface, for: tab)
        checkSelectedDiagnosticInterface()
        return true
    }

    private func isRunning(_ tab: WorkbenchTab) -> Bool {
        switch tab {
        case .network: false
        case .pingTop: pingTopStore.isRunning || pingTopStore.isScanningCIDR
        case .mtr: mtrStore.isRunning
        case .nmap: nmapStore.isScanning
        case .joint: jointStore.isRunning
        }
    }

    private func diagnosticInterface(for tab: WorkbenchTab) -> String? {
        switch tab {
        case .network: nil
        case .pingTop: pingTopStore.selectedInterface
        case .mtr: mtrStore.selectedInterface
        case .nmap: nmapStore.selectedInterface
        case .joint: jointStore.selectedInterface
        }
    }

    private func setDiagnosticInterface(_ interface: String?, for tab: WorkbenchTab) {
        switch tab {
        case .network: break
        case .pingTop: pingTopStore.selectedInterface = interface
        case .mtr: mtrStore.selectedInterface = interface
        case .nmap: nmapStore.selectedInterface = interface
        case .joint: jointStore.selectedInterface = interface
        }
    }

    func sendToPingTop(_ targetsRaw: String, interface: String? = nil) {
        let trimmed = targetsRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, prepareTransfer(to: .pingTop, interface: interface) else { return }
        _ = pingTopStore.addTargetsFromText(trimmed)
    }

    func sendToMTR(_ target: String, interface: String? = nil) {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, prepareTransfer(to: .mtr, interface: interface) else { return }
        if mtrStore.targetInput != trimmed { mtrStore.resolvedIP = nil }
        mtrStore.targetInput = trimmed
        mtrStore.errorMessage = nil
    }

    func sendToNmap(_ target: String, interface: String? = nil) {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, prepareTransfer(to: .nmap, interface: interface) else { return }
        nmapStore.targetInput = trimmed
        nmapStore.cancelPendingConfirmation()
        nmapStore.errorMessage = nil
    }

    func sendToJoint(_ target: String, interface: String? = nil) {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, prepareTransfer(to: .joint, interface: interface) else { return }
        jointStore.targetInput = trimmed
        jointStore.errorMessage = nil
    }

    func loadSampleFixturesForPreview() {
        pingTopStore = PingTopStore.sampleFixture()
        mtrStore = MTRStore.sampleFixture()
        nmapStore = NmapStore.sampleFixture()
        jointStore = JointDiagnosisStore.sampleFixture()
        interfaceContext = DiagnosticInterfaceContext.sampleFixture()
        usesPreviewFixtures = true
        hasDiagnosticSnapshot = true
        observeDiagnosticInterfaces()

        pingTopHost.rootView = makePingTopView()
        mtrHost.rootView = makeMTRView()
        nmapHost.rootView = makeNmapView()
        jointHost.rootView = makeJointView()
    }

    private var renderedPresets: [Preset] = []

    func setCatalog(_ list: [Service], selected: Service?, saved: [Preset]) {
        let keys = list.map(\.recoveryKey)
        let interfacesChanged = keys != serviceKeys
        if interfacesChanged {
            serviceKeys = keys
            for row in interfaceRows { row.removeFromSuperview() }
            interfaceRows = list.map { service in
                let row = NetworkInterfaceRow(service: service)
                row.target = self
                row.action = #selector(selectDevice(_:))
                row.installMenu(target: self, rename: #selector(renameInterface(_:)), restore: #selector(restoreInterfaceName(_:)))
                interfaceList.addFullWidth(row)
                return row
            }
            interfaceList.isHidden = list.isEmpty
            emptyInterfaces.isHidden = !list.isEmpty
        }
        for (row, service) in zip(interfaceRows, list) {
            row.update(service, alias: aliasStore.alias(for: service.id), selected: service.recoveryKey == selected?.recoveryKey)
            row.isEnabled = interfaceSelectionEnabled
        }
        guard saved != renderedPresets else {
            if interfacesChanged { rebuildNetworkKeyLoop() }
            return
        }
        renderedPresets = saved
        for v in presets.arrangedSubviews { v.removeFromSuperview() }
        presetIDs = saved.map(\.id)
        presets.isHidden = saved.isEmpty
        emptyPresets.isHidden = !saved.isEmpty
        for (i, preset) in saved.enumerated() {
            let button = NetworkSidebarButton()
            configureSidebarButton(button, preset.name, #selector(selectPreset(_:)), icon: "bookmark")
            button.tag = i
            button.toolTip = "预览\(preset.name) · \(preset.address) · \(preset.mask)"
            presets.addFullWidth(button)
        }
        rebuildNetworkKeyLoop()
    }

    func showCurrent(_ service: Service?, matchingPreset: String?, managedRoute: String = "路由尚未核对") {
        displayedNetworkService = service
        copyParameters.isEnabled = service != nil
        let isWiFi = service?.isWiFi == true
        showsRouteEditor = !isWiFi
        routeEditorCard.isHidden = !showsRouteEditor
        wifiScope.isHidden = !isWiFi
        modeChanged()
        current.setService(service, managedRoute: managedRoute)
        guard let service else {
            current.stringValue = "请选择有线网卡或 Wi-Fi。"
            return
        }
        let state = service.pendingStaticIPv4 == nil ? "当前配置" : "当前配置（静态 IPv4 未生效）"
        let preset = matchingPreset.map { "\n匹配预设　\($0)" } ?? ""
        current.stringValue = "\(aliasStore.displayName(for: service))\n运行 IPv4　\(service.runtimeIPv4Text)\n\(state)　\(service.config.summary)\(preset)"
    }

    private func refreshInterfaceAlias(_ id: String) {
        for row in interfaceRows where row.service.id == id {
            row.update(row.service, alias: aliasStore.alias(for: id), selected: row.isSelected)
        }
        if let service = displayedNetworkService, service.id == id {
            current.setInterfaceName(aliasStore.displayName(for: service))
        }
    }

    func fill(_ target: IPv4Configuration) {
        mode.selectedSegment = target.method == "DHCP" ? 1 : 0
        address.stringValue = target.address; mask.stringValue = target.mask; gateway.stringValue = target.router
        saveName.stringValue = ""; destination.stringValue = ""; nextHop.stringValue = ""
        modeChanged()
    }

    func state(editing: Bool, busy: Bool, primary title: String, back: Bool,
               review reviewTitle: String? = nil, showsTimeline: Bool = false, canAdjust: Bool = false) {
        let isReview = reviewTitle != nil
        let phaseChanged = editor.isHidden != isReview
        let draftChanged = isReviewDraft != (isReview && back)
        let actionsChanged = secondary.isHidden == back || adjust.isHidden == canAdjust
        let finishedInForeground = isReview && !back && !busy && !primary.isEnabled
            && window.isKeyWindow && (window.firstResponder == nil || window.firstResponder === window)
        let moveFocus = selectedTabIndex == WorkbenchTab.network.rawValue
            && (phaseChanged || actionsChanged || finishedInForeground)
        if moveFocus { window.makeFirstResponder(nil) }

        editable = editing
        fields.forEach { $0.isEnabled = editing }
        editor.isHidden = isReview
        review.isHidden = !isReview
        reviewHeading.stringValue = reviewTitle ?? ""
        reviewFields.isHidden = targetText.stringValue.isEmpty && preview.stringValue.isEmpty
        timelineCard.isHidden = !showsTimeline
        modeChanged()
        interfaceSelectionEnabled = !busy
        for row in interfaceRows { row.isEnabled = !busy }
        for case let b as NSButton in presets.arrangedSubviews { b.isEnabled = !busy }
        [newButton, probeButton, deleteButton, history].forEach { $0.isEnabled = !busy }
        primary.title = title; primary.isEnabled = !busy
        primary.keyEquivalent = isReview && back ? "" : "\r"
        adjust.isHidden = !canAdjust
        secondary.isHidden = !back
        if phaseChanged {
            footer.removeFromSuperview()
            reviewBar.isHidden = !isReview
            (isReview ? reviewActions : editor).addFullWidth(footer)
        }
        if phaseChanged || actionsChanged { rebuildNetworkKeyLoop() }
        if phaseChanged || draftChanged {
            window.contentView?.layoutSubtreeIfNeeded()
            current.enclosingScrollView?.documentView?.scroll(.zero)
        }
        if moveFocus {
            if back { focusNetworkControl(canAdjust ? adjust : secondary) }
            else if !isReview { focusNetworkControl(mode.segments[mode.selectedSegment]) }
            else if !busy { focusNetworkControl(primary) }
        }
    }

    func showNote(_ text: String) {
        note.stringValue = text
        note.toolTip = text.isEmpty ? nil : text
        note.isHidden = text.isEmpty
    }

    func refreshAppearance() {
        window.isOpaque = true
        window.backgroundColor = WorkbenchPalette.paper
        window.titlebarAppearsTransparent = true
        if let content = window.contentView { refreshTheme(in: content) }
    }

    func show() { NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil) }
    func windowWillClose(_ notification: Notification) { focus.relinquish(); onClosed() }
    func windowDidMiniaturize(_ notification: Notification) { focus.relinquish() }
    func windowDidBecomeKey(_ notification: Notification) { onRead() }

    @objc private func quickDiagClick(_ sender: NSMenuItem) {
        if window.makeFirstResponder(nil) { onQuickTransferToTab(sender.tag) }
    }
    @objc private func refreshClick() {
        refreshDiagnosticInterfaces()
        refresh()
    }
    @objc private func copyParametersClick() {
        if let service = displayedNetworkService { _ = copyIPv4Parameters(service, to: .general) }
    }
    private func modeChanged() {
        manualFields.isHidden = mode.selectedSegment == 1
        for field in [address, mask, gateway, saveName] { field.isEnabled = editable && !manualFields.isHidden }
        for field in [destination, nextHop] { field.isEnabled = editable && showsRouteEditor }
    }
    @objc private func selectPreset(_ sender: NSButton) {
        if presetIDs.indices.contains(sender.tag) { onPreset(presetIDs[sender.tag]) }
    }
    @objc private func selectDevice(_ row: NetworkInterfaceRow) { onDevice(row.service.recoveryKey) }
    @objc private func renameInterface(_ item: NSMenuItem) {
        guard window.isVisible, !window.isMiniaturized, window.attachedSheet == nil,
              let id = item.representedObject as? String,
              let row = interfaceRows.first(where: { $0.service.id == id && $0.isEnabled }) else { return }
        let alert = NSAlert()
        alert.messageText = "重命名网卡"
        alert.informativeText = "\(row.service.workbenchName)（\(row.service.device)）。留空恢复默认名称。"
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 246, height: 24))
        input.stringValue = aliasStore.alias(for: id) ?? ""
        input.placeholderString = row.service.workbenchName
        input.setAccessibilityLabel("自定义网卡名称")
        input.usesSingleLineMode = true
        alert.accessoryView = input
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = input
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn { self?.aliasStore.setAlias(input.stringValue, for: id) }
        }
    }
    @objc private func restoreInterfaceName(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String,
              interfaceRows.contains(where: { $0.service.id == id && $0.isEnabled }) else { return }
        aliasStore.setAlias("", for: id)
    }
    @objc private func toggleDetails() {
        let expanded = details.state == .on
        details.image = NSImage(systemSymbolName: expanded ? "chevron.down" : "chevron.right", accessibilityDescription: nil)
        advanced.isHidden = !expanded
    }
    @objc private func primaryClick() {
        if isReviewDraft || window.makeFirstResponder(nil) { action() }
    }
    @objc private func reviseClick() { revise() }
    @objc private func backClick() { back() }
    @objc private func restoreClick() { restore() }
    @objc private func undoClick() { undo() }
    @objc private func probeClick() { probe() }
    @objc private func newClick() { new() }
    @objc private func historyClick() { recent() }
    @objc private func copyClick() { copy() }
    @objc private func deleteClick() { delete() }
}

@MainActor final class NetworkStatusOverview: NSStackView {
    let runningIndicator = NSImageView()
    let interfaceName = NSTextField(labelWithString: "")
    let deviceName = NSTextField(labelWithString: "")
    let runtime = NSTextField(labelWithString: "")
    let subnet = NSTextField(labelWithString: "")
    let router = NSTextField(labelWithString: "")
    let defaultExit = NSTextField(labelWithString: "")
    let managedRoute = NSTextField(labelWithString: "")
    let evidence = NSTextField(wrappingLabelWithString: "")
    let configurationMode = NSTextField(labelWithString: "")
    private let badge = WorkbenchSurface(fill: WorkbenchPalette.selection, radius: 9)
    private let metrics = NSStackView()

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        // 窄窗给最长 IPv4 留出一行，宽窗突出运行参数。
        let wide = newSize.width >= 560
        let size: CGFloat = wide ? 16 : 10.5
        guard runtime.font?.pointSize != size else { return }
        spacing = wide ? 12 : 6
        for value in [runtime, subnet, router] {
            value.font = .monospacedDigitSystemFont(ofSize: size, weight: wide ? .semibold : .medium)
        }
        for value in [defaultExit, managedRoute] {
            value.font = .systemFont(ofSize: wide ? 13 : 11, weight: .medium)
        }
    }

    // The historical result screen appends original configuration to this summary.
    var stringValue = "" {
        didSet {
            let lines = stringValue.components(separatedBy: "\n")
            interfaceName.stringValue = lines.first ?? ""
            interfaceName.toolTip = interfaceName.stringValue
            var details = lines.dropFirst()
            if details.first?.hasPrefix("运行 IPv4　") == true { details = details.dropFirst() }
            evidence.stringValue = details.joined(separator: "\n")
            evidence.isHidden = evidence.stringValue.isEmpty
        }
    }

    func setInterfaceName(_ name: String) {
        let remainder = stringValue.drop(while: { $0 != "\n" })
        stringValue = name + remainder
    }

    func installActions(refresh: NSButton, copy: NSButton, sendTo: NSPopUpButton) {
        orientation = .vertical
        alignment = .leading
        spacing = 6
        runningIndicator.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 7, weight: .regular))
        runningIndicator.setAccessibilityElement(false)
        runningIndicator.imageScaling = .scaleNone
        runningIndicator.widthAnchor.constraint(equalToConstant: 8).isActive = true
        runningIndicator.heightAnchor.constraint(equalToConstant: 8).isActive = true
        interfaceName.font = .systemFont(ofSize: 15, weight: .semibold)
        interfaceName.textColor = WorkbenchPalette.text
        interfaceName.lineBreakMode = .byTruncatingTail
        interfaceName.setContentHuggingPriority(.fittingSizeCompression, for: .horizontal)
        interfaceName.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        deviceName.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        deviceName.textColor = WorkbenchPalette.secondary
        deviceName.setContentCompressionResistancePriority(.required, for: .horizontal)
        let titleRow = NSStackView(views: [runningIndicator, interfaceName, deviceName, badge, refresh, copy, sendTo])
        titleRow.alignment = .centerY
        titleRow.spacing = 6
        addFullWidth(titleRow)

        configurationMode.font = .systemFont(ofSize: 11, weight: .semibold)
        configurationMode.textColor = WorkbenchPalette.text
        configurationMode.setAccessibilityLabel("当前配置模式")
        configurationMode.setContentCompressionResistancePriority(.required, for: .horizontal)
        configurationMode.translatesAutoresizingMaskIntoConstraints = false
        badge.addSubview(configurationMode)
        NSLayoutConstraint.activate([
            configurationMode.leadingAnchor.constraint(equalTo: badge.leadingAnchor, constant: 6),
            configurationMode.trailingAnchor.constraint(equalTo: badge.trailingAnchor, constant: -6),
            configurationMode.topAnchor.constraint(equalTo: badge.topAnchor, constant: 2),
            configurationMode.bottomAnchor.constraint(equalTo: badge.bottomAnchor, constant: -2)
        ])

        metrics.alignment = .top
        metrics.distribution = .fillEqually
        metrics.spacing = 6
        for (title, values) in [
            ("运行 IPv4", [runtime]), ("子网掩码", [subnet]), ("默认网关", [router]),
            ("出口与受管路由", [defaultExit, managedRoute])
        ] {
            let caption = NSTextField(labelWithString: title)
            caption.font = .systemFont(ofSize: 11, weight: .medium)
            caption.textColor = WorkbenchPalette.secondary
            let group = NSStackView()
            group.orientation = .vertical
            group.alignment = .leading
            group.spacing = 2
            group.addArrangedSubview(caption)
            for value in values {
                value.font = value === managedRoute || value === defaultExit
                    ? .systemFont(ofSize: 11, weight: .medium)
                    : .monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
                value.textColor = WorkbenchPalette.text
                value.lineBreakMode = .byTruncatingTail
                value.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                group.addFullWidth(value)
            }
            metrics.addArrangedSubview(group)
        }
        addFullWidth(metrics)
        evidence.font = .systemFont(ofSize: 12)
        evidence.textColor = WorkbenchPalette.secondary
        evidence.isSelectable = true
        evidence.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addFullWidth(evidence)
        setService(nil, managedRoute: "")
        setDefaultExit("尚未采样")
        stringValue = "请选择有线网卡或 Wi-Fi。"
    }

    func setService(_ service: Service?, managedRoute route: String) {
        let running = service?.runningIPv4
        runningIndicator.contentTintColor = (running == nil ? ThemeColorRole.secondary : .healthy).adaptive
        deviceName.stringValue = service?.device ?? ""
        deviceName.isHidden = service == nil
        configurationMode.stringValue = service?.config.modeLabel ?? ""
        badge.isHidden = service == nil
        metrics.isHidden = service == nil
        setMetric(runtime, value: service?.runtimeIPv4Text ?? "—")
        let mask = running?.mask ?? ""
        let gateway = running?.router ?? ""
        setMetric(subnet, value: validMask(mask) ? mask : "—")
        setMetric(router, value: validIP(gateway) && gateway != "0.0.0.0" ? gateway : "—")
        setMetric(managedRoute, value: route.isEmpty ? "路由尚未核对" : route)
    }

    func setDefaultExit(_ label: String) { setMetric(defaultExit, value: label) }

    private func setMetric(_ field: NSTextField, value: String) {
        field.stringValue = value
        field.toolTip = value
    }
}

@MainActor final class NetworkModePicker: NSStackView {
    let segments: [NSButton] = [NetworkModeButton(title: "手动"), NetworkModeButton(title: "DHCP")]
    var onChange: () -> Void = {}

    var selectedSegment = 0 {
        didSet {
            for (index, button) in segments.enumerated() {
                button.state = index == selectedSegment ? .on : .off
                button.needsDisplay = true
            }
        }
    }

    init() {
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .centerY
        spacing = 2
        edgeInsets = NSEdgeInsets(top: 3, left: 3, bottom: 3, right: 3)
        let track = WorkbenchSurface(fill: WorkbenchPalette.paper, stroke: WorkbenchPalette.border, radius: 14)
        track.autoresizingMask = [.width, .height]
        track.frame = bounds
        addSubview(track, positioned: .below, relativeTo: nil)
        for (index, button) in segments.enumerated() {
            button.tag = index
            button.target = self
            button.action = #selector(select(_:))
            addArrangedSubview(button)
        }
        segments[0].state = .on
    }

    required init?(coder: NSCoder) { nil }

    @objc private func select(_ button: NSButton) {
        selectedSegment = button.tag
        onChange()
    }
}

@MainActor private final class NetworkModeButton: NSButton {
    init(title: String) {
        super.init(frame: .zero)
        self.title = title
        font = .systemFont(ofSize: 12, weight: .semibold)
        setButtonType(.radio)
        isBordered = false
        setAccessibilityLabel(title + " IPv4")
    }

    required init?(coder: NSCoder) { nil }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }
    override var intrinsicContentSize: NSSize { NSSize(width: 54, height: 22) }

    override func draw(_ dirtyRect: NSRect) {
        if state == .on || isHighlighted {
            (isEnabled ? WorkbenchPalette.selection : WorkbenchPalette.border).setFill()
            drawFocusRingMask()
        }
        let color = isEnabled && state == .on ? WorkbenchPalette.text : WorkbenchPalette.secondary
        drawNetworkTitle(title, font: font ?? .systemFont(ofSize: 12), color: color, in: bounds, alignment: .center)
    }

    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 11, yRadius: 11).fill() }
}

@MainActor private final class NetworkFormCard: NSView {
    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.borderWidth = 1
        layer?.shadowOffset = CGSize(width: 0, height: -2)
    }

    required init?(coder: NSCoder) { nil }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let layer else { return }
        let appearance = effectiveAppearance
        let theme = WorkbenchThemeSelection.shared.current
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer.backgroundColor = ThemeColorRole.panel.color(for: theme, appearance: appearance).cgColor
        layer.borderColor = ThemeColorRole.border.color(for: theme, appearance: appearance).cgColor
        layer.shadowColor = (dark ? NSColor.black : ThemeColorRole.text.color(for: theme, appearance: appearance)).cgColor
        layer.masksToBounds = false
        layer.shadowOpacity = dark ? 0.28 : 0.11
        layer.shadowRadius = dark ? 5 : 6
        layer.shadowPath = CGPath(roundedRect: bounds, cornerWidth: 12, cornerHeight: 12, transform: nil)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

@MainActor private final class NetworkSidebarButton: NSButton {
    private var tracking: NSTrackingArea?
    private var hovering = false

    // The custom row draws edge to edge, without a native bezel or its alignment margins.
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }

    override var intrinsicContentSize: NSSize {
        let size = (title as NSString).size(withAttributes: [.font: font ?? NSFont.systemFont(ofSize: 13.5)])
        return NSSize(width: ceil(size.width) + 41, height: 32)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .inVisibleRect, .activeAlways],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        if isEnabled && (isHighlighted || hovering) {
            (isHighlighted ? WorkbenchPalette.selection : WorkbenchPalette.panel).setFill()
            drawFocusRingMask()
        }
        let color = isEnabled ? WorkbenchPalette.text : WorkbenchPalette.secondary
        drawNetworkSymbol(image, centeredAt: NSPoint(x: 17, y: bounds.midY), color: color, size: 12)
        drawNetworkTitle(title, font: font ?? .systemFont(ofSize: 13.5), color: color,
                         in: NSRect(x: 31, y: 0, width: max(0, bounds.width - 41), height: bounds.height))
    }

    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill() }
}

@MainActor final class NetworkInterfaceRow: NSButton {
    private(set) var service: Service
    private(set) var isSelected = false
    private(set) var subtitle = ""
    private let menuButton = NSButton()
    private var tracking: NSTrackingArea?
    private var hovering = false
    private var hasAlias = false

    init(service: Service) {
        self.service = service
        super.init(frame: .zero)
        font = .systemFont(ofSize: 13, weight: .medium)
        isBordered = false
        setButtonType(.momentaryPushIn)
        heightAnchor.constraint(equalToConstant: 42).isActive = true
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        menuButton.isBordered = false
        menuButton.image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: nil)
        menuButton.contentTintColor = WorkbenchPalette.secondary
        menuButton.target = self
        menuButton.action = #selector(openMenu)
        menuButton.isHidden = true
        menuButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(menuButton)
        NSLayoutConstraint.activate([
            menuButton.widthAnchor.constraint(equalToConstant: 24),
            menuButton.heightAnchor.constraint(equalToConstant: 28),
            menuButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            menuButton.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }

    func installMenu(target: AnyObject, rename: Selector, restore: Selector) {
        let actions = NSMenu()
        actions.autoenablesItems = false
        for (title, action) in [("重命名网卡…", rename), ("恢复默认名称", restore)] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = target
            item.representedObject = service.id
            actions.addItem(item)
        }
        menu = actions
        menuButton.menu = actions
    }

    func update(_ service: Service, alias: String?, selected: Bool) {
        self.service = service
        isSelected = selected
        hasAlias = alias != nil
        title = alias ?? service.workbenchName
        subtitle = "\(service.device) · \(service.runtimeIPv4Text)"
        toolTip = title + "\n" + subtitle
        setAccessibilityLabel(title)
        setAccessibilityHelp(subtitle)
        setAccessibilitySelected(selected)
        menuButton.setAccessibilityLabel("管理网卡 \(title)")
        menu?.items.last?.isEnabled = isEnabled && hasAlias
        needsDisplay = true
    }

    override var isEnabled: Bool {
        didSet {
            menuButton.isEnabled = isEnabled
            menuButton.isHidden = !isEnabled || !hovering
            menu?.items.first?.isEnabled = isEnabled
            menu?.items.last?.isEnabled = isEnabled && hasAlias
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? { isEnabled ? menu : nil }

    @objc private func openMenu() {
        guard isEnabled else { return }
        menu?.popUp(positioning: nil, at: NSPoint(x: 0, y: menuButton.bounds.maxY), in: menuButton)
    }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 42) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .inVisibleRect, .activeInKeyWindow],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { setHover(true) }
    override func mouseExited(with event: NSEvent) { setHover(false) }

    private func setHover(_ value: Bool) {
        hovering = value
        menuButton.isHidden = !hovering || !isEnabled
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if isSelected || (isEnabled && (isHighlighted || hovering)) {
            (isSelected || isHighlighted ? WorkbenchPalette.selection : WorkbenchPalette.panel).setFill()
            drawFocusRingMask()
        }
        let status = service.runningIPv4 == nil ? ThemeColorRole.secondary : .healthy
        status.adaptive.setFill()
        NSBezierPath(roundedRect: NSRect(x: 10, y: bounds.midY - 4, width: 8, height: 8), xRadius: 3, yRadius: 3).fill()
        let textWidth = max(0, bounds.width - (menuButton.isHidden ? 35 : 51))
        let titleY = isFlipped ? bounds.midY - 17 : bounds.midY + 1
        let subtitleY = isFlipped ? bounds.midY + 1 : bounds.midY - 17
        drawNetworkTitle(title, font: font ?? .systemFont(ofSize: 13, weight: .medium),
                         color: isEnabled ? WorkbenchPalette.text : WorkbenchPalette.secondary,
                         in: NSRect(x: 25, y: titleY, width: textWidth, height: 16))
        drawNetworkTitle(subtitle, font: .monospacedSystemFont(ofSize: 11, weight: .regular), color: WorkbenchPalette.secondary,
                         in: NSRect(x: 25, y: subtitleY, width: textWidth, height: 16))
    }

    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill() }
}

@MainActor private final class NetworkMenuButton: NSPopUpButton {
    private var displayTitle: String { (pullsDown ? item(at: 0)?.title : titleOfSelectedItem) ?? "" }
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }

    override var intrinsicContentSize: NSSize {
        let size = (displayTitle as NSString).size(withAttributes: [.font: font ?? NSFont.systemFont(ofSize: 13.5)])
        return NSSize(width: ceil(size.width) + 34, height: pullsDown ? 24 : 32)
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 7, yRadius: 7)
        (isHighlighted ? WorkbenchPalette.selection : WorkbenchPalette.panel).setFill()
        WorkbenchPalette.border.setStroke()
        path.fill()
        path.stroke()
        let color = isEnabled ? WorkbenchPalette.text : WorkbenchPalette.secondary
        drawNetworkTitle(displayTitle, font: font ?? .systemFont(ofSize: 13.5), color: color,
                         in: NSRect(x: 9, y: 0, width: max(0, bounds.width - 34), height: bounds.height))
        drawNetworkSymbol(NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil),
                          centeredAt: NSPoint(x: bounds.maxX - 13, y: bounds.midY), color: color, size: 9)
    }

    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill() }
}

@MainActor private func drawNetworkTitle(_ title: String, font: NSFont, color: NSColor, in rect: NSRect,
                                        alignment: NSTextAlignment = .left) {
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = alignment
    paragraph.lineBreakMode = .byTruncatingTail
    let style: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
    let text = title as NSString
    let height = ceil(text.size(withAttributes: style).height)
    text.draw(in: NSRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height), withAttributes: style)
}

@MainActor private func drawNetworkSymbol(_ image: NSImage?, centeredAt point: NSPoint, color: NSColor, size: CGFloat) {
    let symbolStyle = NSImage.SymbolConfiguration(pointSize: size, weight: .medium)
        .applying(.init(paletteColors: [color]))
    guard let symbol = image?.withSymbolConfiguration(symbolStyle) else { return }
    symbol.draw(in: NSRect(x: point.x - symbol.size.width / 2, y: point.y - symbol.size.height / 2,
                           width: symbol.size.width, height: symbol.size.height),
                from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
}

private final class FlippedView: NSView { override var isFlipped: Bool { true } }

private final class WorkbenchWindow: NSWindow {
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, (delegate as? Workbench)?.handleNetworkKey(event) == true { return }
        super.sendEvent(event)
    }
}
