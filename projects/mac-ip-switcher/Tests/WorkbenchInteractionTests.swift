import AppKit
import Carbon.HIToolbox

let pingTopSpreadsheetRows = (1...32).map { row in
    ["192.0.2.\(row)", "198.51.100.\(row)"]
}

@MainActor
func testPingTopClipboardImport() {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let store = PingTopStore()
    let targets = pingTopSpreadsheetRows.flatMap { $0 }
    let tabularText = pingTopSpreadsheetRows.map { $0.joined(separator: "\t") }.joined(separator: "\r\n")
    let spreadsheetItem = NSPasteboardItem()
    precondition(spreadsheetItem.setString(tabularText, forType: .tabularText))
    precondition(spreadsheetItem.setString("203.0.113.250", forType: .string))
    precondition(board.writeObjects([spreadsheetItem]))

    precondition(store.importClipboard(board), "Excel 表格粘贴失败")
    precondition(store.totalCount == 64 && store.items.map(\.targetInput) == targets, "32 行双列必须按行导入")
    precondition(store.lastRejectedInputs.isEmpty && !store.isRunning && !store.isScanningCIDR,
                 "仅导入表格目标时应保持待探测")
    let originalItems = store.items
    precondition(!store.importClipboard(board), "重复粘贴不应新增目标")
    precondition(store.items == originalItems && store.lastRejectedInputs.isEmpty, "重复粘贴改变了已导入目标")

    board.clearContents()
    precondition(!store.importClipboard(board), "空剪贴板不应导入目标")
    precondition(board.setString(" \t\r\n", forType: .string))
    precondition(!store.importClipboard(board), "纯空白不应导入目标")
    precondition(store.items == originalItems && store.lastRejectedInputs.isEmpty, "空输入改变了目标或拒绝项")

    board.clearContents()
    let mixed = "192.0.2.1, 203.0.113.1;\tSwitch-01.invalid\r\n\r\n"
        + "switch-01.invalid 203.0.113.4/30,; 203.0.113.1 bad@host"
    precondition(board.setString(mixed, forType: .string))
    precondition(store.importClipboard(board), "普通文本中应有可导入目标")
    let added = ["203.0.113.1", "Switch-01.invalid", "203.0.113.5", "203.0.113.6"]
    precondition(store.items.map(\.targetInput) == targets + added, "混合分隔符、去重或 CIDR 展开顺序有误")
    precondition(store.lastRejectedInputs.map { $0.line } == ["bad@host"], "只应拒绝无效目标")
    precondition(!store.isRunning && !store.isScanningCIDR && store.items.allSatisfy {
        $0.state == .pending && $0.stats.sent == 0 && $0.stats.samples.isEmpty
    }, "导入不应启动监控或发现在线主机")
    precondition(store.items.first { $0.targetInput == "Switch-01.invalid" }?.resolvedIP == nil,
                 "导入主机名不应立即解析")
    print("PASS PingTop 剪贴板 32×2 按行导入、空白、去重、混合分隔符、CIDR 展开及不自动探测")
}

@MainActor
private func postWorkbenchKey(_ key: String, keyCode: Int, modifiers: NSEvent.ModifierFlags = [], in window: NSWindow) {
    precondition(NSApp.isActive && window.isKeyWindow && NSApp.keyWindow === window, "发送按键前工作台应为键盘窗口")
    let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                 context: nil, characters: key, charactersIgnoringModifiers: key,
                                 isARepeat: false, keyCode: UInt16(keyCode))!
    NSApp.postEvent(event, atStart: false)
}

@MainActor
func testWorkbenchTabShortcuts(_ bench: Workbench) async {
    let window = bench.window
    let keyCodes = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5]

    func pressCommand(_ digit: Int) async {
        postWorkbenchKey(String(digit), keyCode: keyCodes[digit - 1], modifiers: .command, in: window)
        await waitFor("⌘\(digit) 未在键盘窗口切换到对应页签") {
            bench.selectedTabIndex == digit - 1 && window.isKeyWindow && NSApp.keyWindow === window
        }
        if let view = window.firstResponder as? NSView {
            precondition(view.window === window && !view.isHiddenOrHasHiddenAncestor, "⌘\(digit) 后第一响应者不可见")
        }
    }

    func targetEditor(in view: NSView) -> NSTextView? {
        guard !view.isHidden else { return nil }
        if let editor = view as? NSTextView, editor.isEditable, !editor.isFieldEditor {
            return editor
        }
        return view.subviews.lazy.compactMap { targetEditor(in: $0) }.first
    }

    precondition(bench.selectedTabIndex == 0 && window.makeFirstResponder(bench.address))
    precondition(bench.address.currentEditor().map { $0 === window.firstResponder } == true)
    postWorkbenchKey("\t", keyCode: kVK_Tab, in: window)
    await waitFor("Tab 键未将焦点移到子网掩码") {
        bench.mask.currentEditor().map { $0 === window.firstResponder } == true
    }

    precondition(window.makeFirstResponder(bench.address))
    guard let addressEditor = bench.address.currentEditor(), addressEditor === window.firstResponder else {
        fatalError("网卡页地址输入框未获得第一响应者")
    }
    await pressCommand(2)
    precondition(bench.address.isHiddenOrHasHiddenAncestor && bench.address.currentEditor() == nil
                 && window.firstResponder !== addressEditor, "切到 PingTop 后网卡地址仍持有焦点")

    let content = window.contentView!
    await waitFor("PingTop 多行目标输入框未挂载") {
        content.layoutSubtreeIfNeeded()
        return targetEditor(in: content)?.window === window
    }
    let pingEditor = targetEditor(in: content)!
    precondition(window.makeFirstResponder(pingEditor) && window.firstResponder === pingEditor,
                 "PingTop 目标输入框未获得第一响应者")
    await pressCommand(3)
    precondition((pingEditor.window == nil || pingEditor.isHiddenOrHasHiddenAncestor) && window.firstResponder !== pingEditor,
                 "切到路径追踪后 PingTop 输入框仍持有焦点")

    for digit in [4, 5, 1] {
        await pressCommand(digit)
    }
    precondition(!bench.address.isHiddenOrHasHiddenAncestor, "⌘1 应恢复可见的网卡地址输入框")
    print("PASS 原生 Tab 移焦、⌘1～⌘5 切换及隐藏输入框焦点释放")
}
