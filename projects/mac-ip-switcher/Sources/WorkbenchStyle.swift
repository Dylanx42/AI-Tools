import AppKit
import SwiftUI

enum WorkbenchPalette {
    static let paper = ThemeColorRole.paper.adaptive
    static let panel = ThemeColorRole.panel.adaptive
    static let sidebar = ThemeColorRole.sidebar.adaptive
    static let text = ThemeColorRole.text.adaptive
    static let secondary = ThemeColorRole.secondary.adaptive
    static let terracotta = ThemeColorRole.accent.adaptive
    static let onTerracotta = ThemeColorRole.onAccent.adaptive
    static let border = ThemeColorRole.border.adaptive
    static let selection = ThemeColorRole.selection.adaptive

    static var healthy: Color { ThemeColorRole.healthy.swiftUI }
    static var warning: Color { ThemeColorRole.warning.swiftUI }
    static var failure: Color { ThemeColorRole.failure.swiftUI }
    static var signal: Color { ThemeColorRole.signal.swiftUI }
    static var reference: Color { ThemeColorRole.reference.swiftUI }
    static var canvas: Color { ThemeColorRole.paper.swiftUI }
    static var surface: Color { ThemeColorRole.panel.swiftUI }
    static var ink: Color { ThemeColorRole.text.swiftUI }
    static var muted: Color { ThemeColorRole.secondary.swiftUI }
    static var accent: Color { ThemeColorRole.accent.swiftUI }
    static var line: Color { ThemeColorRole.border.swiftUI }
    static var selectionTint: Color { ThemeColorRole.selection.swiftUI }
}

@MainActor final class WorkbenchSurface: NSView {
    private let fill: NSColor
    private let stroke: NSColor?
    private let radius: CGFloat

    init(fill: NSColor, stroke: NSColor? = nil, radius: CGFloat = 0) {
        self.fill = fill
        self.stroke = stroke
        self.radius = radius
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let inset: CGFloat = stroke == nil ? 0 : 0.5
        let rect = bounds.insetBy(dx: inset, dy: inset)
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        fill.setFill()
        path.fill()
        if let stroke {
            stroke.setStroke()
            path.stroke()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

@MainActor final class WorkbenchPrimaryButton: NSButton {
    init() {
        super.init(frame: .zero)
        isBordered = false
        font = .systemFont(ofSize: 13, weight: .semibold)
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        let size = (title as NSString).size(withAttributes: [.font: font ?? NSFont.systemFont(ofSize: 13)])
        return NSSize(width: ceil(size.width) + 26, height: max(29, ceil(size.height) + 10))
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7)
        (isEnabled ? WorkbenchPalette.terracotta : WorkbenchPalette.border).setFill()
        path.fill()
        if isHighlighted && isEnabled {
            NSColor.black.withAlphaComponent(0.16).setFill()
            path.fill()
        }
        let style: [NSAttributedString.Key: Any] = [
            .font: font ?? NSFont.systemFont(ofSize: 13),
            .foregroundColor: isEnabled ? WorkbenchPalette.onTerracotta : WorkbenchPalette.secondary
        ]
        let size = (title as NSString).size(withAttributes: style)
        (title as NSString).draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2),
                                withAttributes: style)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

@MainActor func workbenchHeading(_ value: String) -> NSTextField {
    let label = NSTextField(labelWithString: value)
    label.font = .systemFont(ofSize: 22, weight: .semibold)
    label.textColor = WorkbenchPalette.text
    return label
}

@MainActor extension NSStackView {
    func addFullWidth(_ child: NSView) {
        addArrangedSubview(child)
        child.widthAnchor.constraint(equalTo: widthAnchor, constant: -edgeInsets.left - edgeInsets.right).isActive = true
    }
}


@MainActor extension PingTopStore {
    @discardableResult
    func importClipboard(_ board: NSPasteboard = .general) -> Bool {
        guard let text = board.pingTopTabularTargets ?? board.string(forType: .string),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            lastRejectedInputs = []
            statusMessage = "剪贴板中没有目标文本。请先复制 IP、主机名或 CIDR。"
            return false
        }
        return addTargetsFromText(text).added > 0
    }
}
