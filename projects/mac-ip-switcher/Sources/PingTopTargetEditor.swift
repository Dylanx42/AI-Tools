import AppKit
import SwiftUI

/// Plain text on both sides of the binding, including tabs between spreadsheet cells.
struct PingTopTargetEditor: NSViewRepresentable {
    @Binding var text: String

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = PingTopEditorScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let editor = PingTopPlainTextView(frame: scroll.contentView.bounds)
        editor.delegate = context.coordinator
        editor.isRichText = false
        editor.importsGraphics = false
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.drawsBackground = false
        editor.textColor = .labelColor
        editor.insertionPointColor = .labelColor
        editor.font = .monospacedSystemFont(ofSize: DiagnosticTypography.bodySize, weight: .regular)
        editor.textContainerInset = NSSize(width: 6, height: 7)
        editor.isHorizontallyResizable = false
        editor.isVerticallyResizable = true
        editor.autoresizingMask = [.width]
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.textContainer?.widthTracksTextView = true
        editor.textContainer?.containerSize.height = CGFloat.greatestFiniteMagnitude
        editor.setAccessibilityLabel("监控目标，多行文本")
        scroll.documentView = editor
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let editor = scroll.documentView as? NSTextView, editor.string != text else { return }
        editor.string = text
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: PingTopTargetEditor
        init(_ parent: PingTopTargetEditor) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            parent.text = editor.string
        }
    }
}

private final class PingTopEditorScrollView: NSScrollView {
    override func layout() {
        super.layout()
        guard let editor = documentView as? NSTextView else { return }
        let minimum = NSSize(width: 0, height: contentView.bounds.height)
        guard editor.minSize != minimum else { return }
        editor.minSize = minimum
        editor.sizeToFit()
    }
}

private final class PingTopPlainTextView: NSTextView {
    override func paste(_ sender: Any?) {
        if let cells = NSPasteboard.general.pingTopTabularTargets {
            insertText(cells, replacementRange: selectedRange())
        } else {
            pasteAsPlainText(sender)
        }
    }
}

extension NSPasteboard {
    var pingTopTabularTargets: String? {
        guard let cells = string(forType: .tabularText),
              !cells.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return cells
    }
}
