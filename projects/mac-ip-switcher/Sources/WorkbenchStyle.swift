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
    private let themedChrome: Bool
    private var backdrop: ThemeBackdrop?

    init(fill: NSColor, stroke: NSColor? = nil, radius: CGFloat = 0,
         themedChrome: Bool = false, allowsDesktopBackdrop: Bool = false) {
        self.fill = fill
        self.stroke = stroke
        self.radius = radius
        self.themedChrome = themedChrome
        super.init(frame: .zero)
        if themedChrome && allowsDesktopBackdrop {
            let material = ThemeBackdrop()
            material.autoresizingMask = [.width, .height]
            material.apply(WorkbenchThemeSelection.shared.current)
            backdrop = material
            addSubview(material)
        }
    }

    override func layout() {
        super.layout()
        backdrop?.frame = bounds
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let inset: CGFloat = stroke == nil ? 0 : 0.5
        let rect = bounds.insetBy(dx: inset, dy: inset)
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        fill.setFill()
        path.fill()
        if themedChrome, WorkbenchThemeSelection.shared.current == .prism {
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let a = NSColor(srgbRed: 0.57, green: 0.34, blue: 0.94, alpha: dark ? 0.24 : 0.17)
            let b = NSColor(srgbRed: 0.19, green: 0.7, blue: 0.86, alpha: dark ? 0.15 : 0.10)
            NSGradient(starting: a, ending: b)?.draw(in: path, angle: 22)
        }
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

    private var nativeGlass = false

    func refreshBezel() {
        nativeGlass = WorkbenchGlass.isEnabled(
            theme: WorkbenchThemeSelection.shared.current,
            reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        )
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), nativeGlass {
            bezelStyle = .glass
        } else {
            bezelStyle = .rounded
        }
        #endif
        isBordered = nativeGlass
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize {
        if nativeGlass { return super.intrinsicContentSize }
        let size = (title as NSString).size(withAttributes: [.font: font ?? NSFont.systemFont(ofSize: 13)])
        return NSSize(width: ceil(size.width) + 26, height: max(29, ceil(size.height) + 10))
    }

    override func draw(_ dirtyRect: NSRect) {
        if nativeGlass { super.draw(dirtyRect); return }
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
