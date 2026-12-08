import AppKit
import SwiftUI

enum WorkbenchPalette {
    static let paper = adaptive(0xFAF8F3, 0x24231F)
    static let panel = adaptive(0xFFFEFB, 0x2B2A26)
    static let sidebar = adaptive(0xF1EEE7, 0x201F1C)
    static let text = adaptive(0x2D2A24, 0xF0EEE7)
    static let secondary = adaptive(0x676259, 0xBCB7AC)
    static let terracotta = adaptive(0x9E4A33, 0xECA48A)
    static let onTerracotta = adaptive(0xFFFFFF, 0x2B1B14)
    static let border = adaptive(0xDFDAD0, 0x48453F)
    static let selection = adaptive(0xF0E3D9, 0x422F27)

    static var canvas: Color { Color(nsColor: paper) }
    static var surface: Color { Color(nsColor: panel) }
    static var ink: Color { Color(nsColor: text) }
    static var muted: Color { Color(nsColor: secondary) }
    static var accent: Color { Color(nsColor: terracotta) }
    static var line: Color { Color(nsColor: border) }
    static var selectionTint: Color { Color(nsColor: selection) }

    private static func adaptive(_ light: UInt32, _ dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
                           green: CGFloat((hex >> 8) & 255) / 255,
                           blue: CGFloat(hex & 255) / 255, alpha: 1)
        }
    }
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
    var hasActiveProbes: Bool { isRunning || isScanningCIDR }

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
