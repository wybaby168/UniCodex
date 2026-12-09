import AppKit
import SwiftUI

enum LogLayout {
    static let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    static let padding: CGFloat = 7
    static let scrollerClearance: CGFloat = 16
    private static let lineHeight = ceil(NSLayoutManager().defaultLineHeight(for: font))

    static func visibleLines(in text: String, limit: Int = 11) -> Int {
        text.isEmpty ? 0 : text.lazy.filter(\.isNewline).prefix(limit - 1).count + 1
    }

    static func height(lines: Int) -> CGFloat {
        max(44, CGFloat(lines) * lineHeight + 2 * padding + scrollerClearance)
    }
}

struct LogExcerpt: View {
    let text: String
    let lines: Int

    var body: some View {
        LogTextArea(text: text)
            .frame(height: LogLayout.height(lines: lines))
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 6))
    }
}

private struct LogTextArea: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> LogScrollView { LogScrollView() }

    func updateNSView(_ view: LogScrollView, context: Context) { view.update(text) }
}

private final class LogScrollView: NSScrollView {
    private let editor = NSTextView(frame: .zero)
    private var textSize = CGSize.zero

    init() {
        super.init(frame: .zero)
        drawsBackground = false
        automaticallyAdjustsContentInsets = false
        hasHorizontalScroller = true
        hasVerticalScroller = true
        horizontalScroller?.controlSize = .mini
        verticalScroller?.controlSize = .mini
        autohidesScrollers = true
        setAccessibilityIdentifier("command-log")

        editor.isEditable = false
        editor.isSelectable = true
        editor.isRichText = false
        editor.drawsBackground = false
        editor.font = LogLayout.font
        editor.textColor = .labelColor
        editor.isHorizontallyResizable = false
        editor.isVerticallyResizable = false
        editor.textContainerInset = .init(width: LogLayout.padding, height: LogLayout.padding)
        editor.textContainer?.widthTracksTextView = false
        editor.textContainer?.heightTracksTextView = false
        editor.textContainer?.lineFragmentPadding = 0
        editor.textContainer?.containerSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        documentView = editor
    }

    required init?(coder: NSCoder) { nil }

    override var scrollerStyle: NSScroller.Style {
        didSet { fitDocument() }
    }

    func update(_ text: String) {
        guard text != editor.string, let layout = editor.layoutManager, let container = editor.textContainer else {
            return
        }
        editor.string = text
        layout.ensureLayout(for: container)
        textSize = layout.usedRect(for: container).size
        fitDocument()
    }

    private func fitDocument() {
        // Overlay scrollers paint on top of the document. Give the last line
        // and the end of long lines enough room to scroll clear of the knobs.
        let margin = 2 * LogLayout.padding + (scrollerStyle == .overlay ? LogLayout.scrollerClearance : 0)
        editor.setFrameSize(.init(width: ceil(textSize.width) + margin, height: ceil(textSize.height) + margin))
    }
}
