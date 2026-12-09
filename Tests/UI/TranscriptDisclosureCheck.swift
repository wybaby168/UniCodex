import AppKit
import SwiftUI

/// Runs against the real virtual transcript on a Mac with a WindowServer. All input is synthetic.
@main @MainActor
private struct TranscriptDisclosureCheck {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task {
            do {
                try await check(style: .overlay)
                try await check(style: .legacy)
                print(
                    "PASS: mixed work stages, stable native disclosures, selectable details, bounded mounting, and jump to bottom"
                )
                app.terminate(nil)
            } catch {
                print("FAIL: \(error.localizedDescription)")
                exit(1)
            }
        }
        app.run()
    }

    private static func check(style: NSScroller.Style) async throws {
        let session = WorkbenchSession(
            folder: FileManager.default.temporaryDirectory, modelID: "fixture", reasoningByModel: [:])
        session.upsert(.init(id: "intro", kind: .progress, text: "A message preceding the tools."))
        let log = String(repeating: "fixture output ", count: 100) + "end of command"
        let longLog = log + String(repeating: "\nnext line", count: 18) + "\nlast output line"
        session.upsert(.init(id: "cmd-0", kind: .activity, text: "Command", detail: log))
        session.upsert(.init(id: "summary", kind: .reasoning, text: "First summary."))
        session.upsert(.init(id: "summary-2", kind: .reasoning, text: "Second summary."))
        session.upsert(.init(id: "summary-3", kind: .reasoning, text: "Third summary."))
        for index in 1..<4 {
            session.upsert(.init(id: "cmd-\(index)", kind: .activity, text: "Command", detail: longLog))
        }
        session.upsert(.init(id: "after", kind: .answer, text: "A message following the tools."))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SessionTranscript(session: session))
        window.orderFront(nil)
        defer { window.close() }
        let view = window.contentView!
        func views(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(views) }
        let clock = ContinuousClock()
        func wait(_ message: String, _ predicate: () -> Bool) async throws {
            let deadline = clock.now + .seconds(4)
            while !predicate() {
                guard clock.now < deadline else { throw WorkbenchError(message) }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        func transcript() -> NSScrollView? {
            views(view).compactMap { $0 as? NSScrollView }.first { ($0.documentView?.subviews.count ?? 0) >= 3 }
        }
        try await wait("Transcript did not mount") { transcript() != nil }
        let scroll = transcript()!
        scroll.scrollerStyle = style
        view.layoutSubtreeIfNeeded()
        let document = scroll.documentView!
        func rows() -> [NSView] { document.subviews.sorted { $0.frame.minY < $1.frame.minY } }
        func row(_ index: Int) -> NSView { rows()[index] }
        try await wait("Transcript viewport width did not settle") {
            (style != .legacy || scroll.contentView.bounds.width < scroll.bounds.width)
                && document.frame.width == floor(scroll.contentView.bounds.width)
                && abs(row(0).frame.midX - document.bounds.midX) < 0.5
        }
        let viewport = scroll.contentView.bounds
        guard document.subviews.count == 3 else {
            throw WorkbenchError("Mixed work started more than one disclosure between the messages")
        }
        let initial = row(0).frame
        let group = row(1)
        let groupTop = group.frame.minY
        let headerHeight = TranscriptLayout.disclosureHeight
        func point(_ row: NSView, _ x: CGFloat, _ y: CGFloat) -> CGPoint {
            row.convert(CGPoint(x: x, y: row.isFlipped ? y : row.bounds.height - y), to: nil)
        }
        func mountedLog() -> NSScrollView? {
            views(document).compactMap { $0 as? NSScrollView }.first { $0.documentView is NSTextView }
        }
        func press(_ point: CGPoint) throws {
            let time = ProcessInfo.processInfo.systemUptime
            for (index, type) in [NSEvent.EventType.leftMouseDown, .leftMouseUp].enumerated() {
                guard
                    let event = NSEvent.mouseEvent(
                        with: type, location: point, modifierFlags: [],
                        timestamp: time + Double(index) * 0.01, windowNumber: window.windowNumber, context: nil,
                        eventNumber: index + 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)
                else { throw WorkbenchError("Could not create a fixture mouse event") }
                NSApp.postEvent(event, atStart: false)
            }
        }
        func click(_ point: CGPoint, key: String, containing: Bool) async throws {
            try press(point)
            try await wait("Same-position click failed for \(key) (opening: \(containing))") {
                session.expandedOperations.contains(key) == containing
            }
        }
        let title = point(group, group.bounds.midX, headerHeight / 2)
        try await click(title, key: "work:cmd-0", containing: true)
        try await wait("The mixed stage did not mount its details") { document.subviews.count == 8 }
        let expandedHeight = document.frame.height
        let nestedTitle = point(row(2), row(2).bounds.maxX - 12, headerHeight / 2)
        try await click(nestedTitle, key: "cmd-0", containing: true)
        try await wait("Command detail never appeared") { document.frame.height > expandedHeight }
        try await wait("Native command text did not mount") { mountedLog() != nil }
        try checkCommandLog(mountedLog()!, style: style, text: log)
        guard scroll.contentView.bounds == viewport, row(0).frame == initial, row(1).frame.minY == groupTop
        else {
            throw WorkbenchError(
                "Opening command output in style \(style.rawValue) moved clip \(viewport) → \(scroll.contentView.bounds), intro \(initial) → \(row(0).frame), or group top \(groupTop) → \(row(1).frame.minY)"
            )
        }
        try await click(nestedTitle, key: "cmd-0", containing: false)
        try await wait("Command remained expanded") { document.frame.height == expandedHeight && mountedLog() == nil }
        let longerTitle = point(row(4), row(4).bounds.midX, headerHeight / 2)
        try await click(longerTitle, key: "cmd-1", containing: true)
        try await wait("The multiline log did not mount") { (mountedLog()?.documentView?.frame.height ?? 0) > 200 }
        try checkCommandLog(mountedLog()!, style: style, text: longLog)
        try await click(longerTitle, key: "cmd-1", containing: false)
        try await wait("The multiline command remained expanded") { document.frame.height == expandedHeight }
        try await wait("Summary has no selectable text") {
            views(row(3)).contains { ($0 as? NSTextView)?.isSelectable == true }
        }
        let text = views(row(3)).compactMap { $0 as? NSTextView }.first!
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        let merged = text.string as NSString
        guard merged.hasPrefix("First summary."), merged.contains("Second summary."), merged.hasSuffix("Third summary.")
        else { throw WorkbenchError("The merged summary lost text from one of its items") }
        let selection = NSRange(location: 0, length: merged.length)
        text.setSelectedRange(selection)
        let copied = text.writeSelection(to: clipboard, types: text.writablePasteboardTypes)
        guard copied,
            clipboard.string(forType: .string) == text.string
        else {
            throw WorkbenchError(
                "Native selection copy failed for the summary"
            )
        }
        try await click(title, key: "work:cmd-0", containing: false)
        try await wait("The first stage remained expanded") {
            document.subviews.count == 3 && row(1).bounds.height == headerHeight
        }

        session.runState = .running("fixture")
        session.appendDelta(id: "tail-summary", text: "Live reasoning.", summaryIndex: 0)
        session.flushDeltas()
        try await wait("Live work header did not mount") { document.subviews.count == 4 }
        let tailFrame = row(3).frame
        let documentHeight = document.frame.height
        var command = TranscriptEntry(id: "live-command", kind: .activity, text: "Command", detail: log)
        command.activityState = .running
        session.upsert(command)
        session.appendDelta(id: "tail-summary-2", text: "Continuing reasoning.", summaryIndex: 0)
        session.flushDeltas()
        let tailTitle = point(row(3), row(3).bounds.midX, headerHeight / 2)
        try await click(tailTitle, key: "work:tail-summary", containing: true)
        try await wait("The live work stage did not include its command and both summaries") {
            document.subviews.count == 7
                && views(row(4)).contains { ($0 as? NSTextView)?.string == "Live reasoning." }
                && views(row(6)).contains { ($0 as? NSTextView)?.string == "Continuing reasoning." }
        }
        try await click(tailTitle, key: "work:tail-summary", containing: false)
        try await wait("The active group did not restore its original geometry") {
            document.subviews.count == 4 && document.frame.height == documentHeight && row(3).frame == tailFrame
        }

        func appendMessages(_ range: Range<Int>) {
            for index in range {
                session.upsert(.init(id: "long-\(index)", kind: .answer, text: "Transcript fixture message \(index)."))
            }
        }
        func scrollTo(_ y: CGFloat) {
            scroll.contentView.scroll(to: .init(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        func isAtBottom() -> Bool { abs(document.frame.height - scroll.documentVisibleRect.maxY) < 2 }
        appendMessages(0..<160)
        try await wait("Long transcript did not lay out") { document.frame.height > 6_000 }
        scrollTo(500)
        let readingOffset = scroll.documentVisibleRect.minY
        let heightBeforeAppend = document.frame.height
        appendMessages(160..<170)
        try await wait("Additional history did not lay out") { document.frame.height > heightBeforeAppend }
        guard readingOffset == scroll.documentVisibleRect.minY else {
            throw WorkbenchError("New messages moved the reading position")
        }
        let jumpPoint = view.convert(
            CGPoint(x: view.bounds.midX, y: view.isFlipped ? view.bounds.maxY - 22 : 22), to: nil)
        try press(jumpPoint)
        try await wait("Clicking the native jump button did not reach the last message") { isAtBottom() }
        let heightAfterJump = document.frame.height
        appendMessages(170..<178)
        try await wait("The explicit jump did not follow new output") {
            document.frame.height > heightAfterJump && isAtBottom()
        }
        guard document.subviews.count < 40 else { throw WorkbenchError("Too many transcript rows are mounted") }
        scrollTo(500)
        let heightAfterScrollingUp = document.frame.height
        appendMessages(178..<185)
        try await wait("Latest append did not lay out") { document.frame.height > heightAfterScrollingUp }
        guard scroll.documentVisibleRect.minY == readingOffset else {
            throw WorkbenchError("Scrolling up did not stop following new messages")
        }

        let heightBeforeWork = document.frame.height
        for index in 0..<320 {
            let kind: TranscriptEntry.Kind = index.isMultiple(of: 4) ? .reasoning : .activity
            session.upsert(.init(id: "bulk-\(index)", kind: kind, text: "Work item \(index)."))
        }
        try await wait("A long work phase generated multiple collapsed rows") {
            document.frame.height == heightBeforeWork + TranscriptLayout.spacing + headerHeight
        }
        scrollTo(document.frame.height - scroll.contentView.bounds.height)
        let foldedOffset = scroll.documentVisibleRect.minY
        let foldedHeight = document.frame.height
        try await wait("The long work header did not mount") {
            rows().last?.frame.height == headerHeight && isAtBottom()
        }
        let last = rows().last!
        let longHeaderFrame = last.frame
        let longTitle = point(last, 72, headerHeight / 2)
        try await click(longTitle, key: "work:bulk-0", containing: true)
        try await wait("The long stage did not open") { document.frame.height > foldedHeight + 5_000 }
        guard scroll.documentVisibleRect.minY == foldedOffset, document.subviews.count < 55 else {
            throw WorkbenchError("Opening the long stage moved the scroll position or mounted too many rows")
        }
        scrollTo(foldedHeight + 4_000)
        try await wait("Virtualized work rows did not mount after scrolling") {
            rows().first.map { $0.frame.minY > foldedHeight } ?? false
        }
        guard document.subviews.count < 55 else { throw WorkbenchError("Too many expanded work details are mounted") }
        scrollTo(foldedOffset)
        try await wait("The long stage header did not remount") { rows().contains { $0.frame == longHeaderFrame } }
        try await click(longTitle, key: "work:bulk-0", containing: false)
        try await wait("The long stage did not fold back to its original geometry") {
            document.frame.height == foldedHeight && isAtBottom()
        }
    }

    private static func checkCommandLog(_ scroll: NSScrollView, style: NSScroller.Style, text: String) throws {
        scroll.scrollerStyle = style
        scroll.tile()
        guard let editor = scroll.documentView as? NSTextView, editor.string == text, editor.isSelectable,
            let layout = editor.layoutManager, let container = editor.textContainer,
            let horizontal = scroll.horizontalScroller, horizontal.controlSize == .mini,
            horizontal.frame.height < NSScroller.scrollerWidth(for: .regular, scrollerStyle: style)
        else { throw WorkbenchError("Command output did not use selectable text and a thin native scroller") }
        func fits(_ fragment: String) -> Bool {
            let selection = (editor.string as NSString).range(of: fragment)
            let range = layout.glyphRange(forCharacterRange: selection, actualCharacterRange: nil)
            let bounds = layout.boundingRect(forGlyphRange: range, in: container)
                .offsetBy(dx: editor.textContainerOrigin.x, dy: editor.textContainerOrigin.y)
            return scroll.documentVisibleRect.contains(bounds)
        }
        guard fits("fixture output") else { throw WorkbenchError("The horizontal scroller hides the first line") }
        scroll.contentView.scroll(to: .init(x: max(0, editor.frame.width - scroll.contentSize.width), y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        guard fits("end of command") else { throw WorkbenchError("The end of the long command cannot be read") }
        if text.hasSuffix("last output line") {
            guard scroll.verticalScroller?.controlSize == .mini, editor.frame.height > scroll.contentSize.height else {
                throw WorkbenchError("The multiline log should have a compact vertical scroller")
            }
            scroll.contentView.scroll(to: .init(x: 0, y: editor.frame.height - scroll.contentSize.height))
            scroll.reflectScrolledClipView(scroll.contentView)
            guard fits("last output line") else { throw WorkbenchError("The last line of output cannot be read") }
        }
    }
}
