import AppKit
import Combine

enum WorkbenchIcon: String, CaseIterable {
    case original, pulse, network, radio, compass, lightning

    var title: String {
        switch self {
        case .original: "预设交接"
        case .pulse: "脉冲"
        case .network: "网络节点"
        case .radio: "波束"
        case .compass: "路由罗盘"
        case .lightning: "闪电"
        }
    }

    @MainActor private static let originalArtwork: NSImage? = {
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns") {
            return NSImage(contentsOf: url)
        }
        #if REGRESSION
        // test.sh compiles a standalone executable without an application bundle.
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return NSImage(contentsOf: project.appendingPathComponent("Resources/AppIcon.icns"))
        #else
        return nil
        #endif
    }()

    @MainActor
    func previewImage(size: CGFloat = 18) -> NSImage {
        guard self == .original else { return renderedImage(size: size, template: false) }
        let image = applicationImage() ?? statusImage()
        image.size = NSSize(width: size, height: size)
        image.accessibilityDescription = title
        return image
    }

    @MainActor
    func statusImage() -> NSImage {
        if self == .original,
           let image = NSImage(systemSymbolName: "network", accessibilityDescription: title) {
            image.isTemplate = true
            return image
        }
        return renderedImage(size: 18, template: true)
    }

    @MainActor
    func applicationImage() -> NSImage? {
        if self == .original {
            let image = Self.originalArtwork?.copy() as? NSImage
            image?.accessibilityDescription = title
            return image
        }
        return renderedImage(size: 512, template: false)
    }

    private var background: CGColor? {
        let hex: UInt32
        switch self {
        case .original: return nil
        case .pulse: hex = 0xC56140
        case .network: hex = 0x325BCF
        case .radio: hex = 0x127B70
        case .compass: hex = 0x744CC0
        case .lightning: hex = 0xD47415
        }
        return CGColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
                       green: CGFloat((hex >> 8) & 255) / 255,
                       blue: CGFloat(hex & 255) / 255, alpha: 1)
    }

    @MainActor
    private func renderedImage(size: CGFloat, template: Bool) -> NSImage {
        let path = glyph
        let fill = template ? nil : background
        // 使用原型的 64 点底板和 24 点图形。菜单栏只绘制图形，由系统着色。
        let image = NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState()
            defer { context.restoreGState() }
            context.translateBy(x: rect.minX, y: rect.minY)
            context.scaleBy(x: rect.width / 64, y: rect.height / 64)
            if let fill {
                context.setFillColor(fill)
                context.addPath(CGPath(roundedRect: CGRect(x: 1, y: 1, width: 62, height: 62),
                                       cornerWidth: 16, cornerHeight: 16, transform: nil))
                context.fillPath()
            }
            let inset: CGFloat = template ? 4 : 11
            let scale = (64 - 2 * inset) / 24
            context.translateBy(x: inset, y: inset)
            context.scaleBy(x: scale, y: scale)
            context.setStrokeColor(CGColor(gray: template ? 0 : 1, alpha: 1))
            context.setLineWidth(2.15)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.addPath(path)
            context.strokePath()
            return true
        }
        image.isTemplate = template
        image.accessibilityDescription = title
        return image
    }

    private var glyph: CGPath {
        let path = CGMutablePath()
        func line(_ points: [(CGFloat, CGFloat)]) {
            path.addLines(between: points.map { CGPoint(x: $0.0, y: $0.1) })
        }
        func circle(radius: CGFloat) {
            path.addEllipse(in: CGRect(x: 12 - radius, y: 12 - radius, width: radius * 2, height: radius * 2))
        }
        func arc(radius: CGFloat, from start: CGFloat, to end: CGFloat) {
            path.move(to: CGPoint(x: 12 + radius * cos(start), y: 12 + radius * sin(start)))
            path.addArc(center: CGPoint(x: 12, y: 12), radius: radius, startAngle: start, endAngle: end, clockwise: false)
        }
        switch self {
        case .original, .network:
            for (x, y): (CGFloat, CGFloat) in [(9, 2), (2, 16), (16, 16)] {
                path.addRoundedRect(in: CGRect(x: x, y: y, width: 6, height: 6), cornerWidth: 1, cornerHeight: 1)
            }
            line([(5, 16), (5, 12), (19, 12), (19, 16)])
            line([(12, 8), (12, 12)])
        case .pulse:
            line([(2, 12), (6, 12), (9, 2.5), (15, 21.5), (18, 12), (22, 12)])
        case .radio:
            circle(radius: 2)
            for radius: CGFloat in [6, 10] {
                arc(radius: radius, from: -.pi / 4, to: .pi / 4)
                arc(radius: radius, from: 3 * .pi / 4, to: 5 * .pi / 4)
            }
        case .compass:
            circle(radius: 10)
            line([(16.2, 7.8), (14.1, 14.1), (7.8, 16.2), (9.9, 9.9)])
            path.closeSubpath()
        case .lightning:
            line([(13.5, 2.5), (3.5, 14), (11.5, 14), (10.5, 21.5), (20.5, 10), (12.5, 10)])
            path.closeSubpath()
        }
        return path
    }
}

@MainActor
final class WorkbenchIconSelection: ObservableObject {
    static let shared = WorkbenchIconSelection()
    static let preferenceKey = "workbenchApplicationIcon"
    @Published private(set) var current: WorkbenchIcon = .original

    func select(_ icon: WorkbenchIcon) {
        if current != icon { current = icon }
    }

    func restore(from defaults: UserDefaults) {
        select(defaults.string(forKey: Self.preferenceKey).flatMap(WorkbenchIcon.init(rawValue:)) ?? .original)
    }

    func save(_ icon: WorkbenchIcon, to defaults: UserDefaults) {
        defaults.set(icon.rawValue, forKey: Self.preferenceKey)
        select(icon)
    }
}
