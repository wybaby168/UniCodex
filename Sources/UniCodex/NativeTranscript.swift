import AppKit
import SwiftUI

struct SessionTranscript: View {
    let session: WorkbenchSession
    @Environment(\.workbenchTheme) private var theme
    @Environment(\.uiStrings) private var strings
    @State private var canJumpToBottom = false
    @State private var jumpRequest = 0

    var body: some View {
        NativeTranscript(
            session: session, revision: session.revision, expanded: session.expandedOperations,
            theme: theme, strings: strings, canJumpToBottom: $canJumpToBottom, jumpRequest: jumpRequest
        )
        .overlay(alignment: .bottom) {
            if canJumpToBottom {
                Group {
                    if #available(macOS 26, *) {
                        jumpButton.buttonStyle(.glass)
                    } else {
                        jumpButton.buttonStyle(.bordered)
                    }
                }
                .buttonBorderShape(.circle)
                .controlSize(.large)
                .padding(.bottom, 8)
            }
        }
    }

    private var jumpButton: some View {
        let title = strings.text("transcript.jump_to_bottom")
        return Button(title, systemImage: "arrow.down") { jumpRequest &+= 1 }
            .labelStyle(.iconOnly)
            .help(title)
            .accessibilityIdentifier("transcript-jump-to-bottom")
    }
}

private struct NativeTranscript: NSViewRepresentable {
    let session: WorkbenchSession
    let revision: Int
    let expanded: Set<String>
    let theme: WorkbenchTheme
    let strings: UIStrings
    @Binding var canJumpToBottom: Bool
    let jumpRequest: Int

    func makeCoordinator() -> TranscriptViewport { TranscriptViewport(session: session) }

    func makeNSView(context: Context) -> TranscriptScrollContainer {
        let view = TranscriptScrollContainer()
        context.coordinator.attach(view)
        return view
    }

    func updateNSView(_ view: TranscriptScrollContainer, context: Context) {
        context.coordinator.update(
            revision: revision, expanded: expanded, theme: theme, strings: strings,
            canJumpToBottom: $canJumpToBottom, jumpRequest: jumpRequest)
    }

    static func dismantleNSView(_ view: TranscriptScrollContainer, coordinator: TranscriptViewport) {
        coordinator.detach()
    }
}

private final class TranscriptDocumentView: NSView {
    override var isFlipped: Bool { true }
}

private final class TranscriptScrollView: NSScrollView {
    // AppKit updates the style when the user's scrollbar preference or pointing device changes.
    override var scrollerStyle: NSScroller.Style {
        didSet {
            autohidesScrollers = scrollerStyle == .overlay
            tile()
        }
    }
}

private final class TranscriptScrollContainer: NSView {
    let scrollView = TranscriptScrollView()
    let document = TranscriptDocumentView()
    private let progress = NSProgressIndicator()
    var onLayout: (() -> Void)?

    init() {
        super.init(frame: .zero)
        scrollView.documentView = document
        scrollView.hasVerticalScroller = true
        // Keep the legacy gutter reserved even when the transcript fits in the viewport.
        scrollView.autohidesScrollers = scrollView.scrollerStyle == .overlay
        scrollView.drawsBackground = false
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.contentView.postsFrameChangedNotifications = true
        scrollView.isHidden = true
        addSubview(scrollView)
        progress.style = .spinning
        progress.controlSize = .small
        progress.startAnimation(nil)
        addSubview(progress)
    }

    required init?(coder: NSCoder) { nil }

    func updateAccessibility(using strings: UIStrings) {
        scrollView.setAccessibilityLabel(strings.text("transcript.label"))
        progress.setAccessibilityLabel(strings.text("transcript.layout"))
    }

    override func layout() {
        super.layout()
        scrollView.frame = bounds
        scrollView.layoutSubtreeIfNeeded()
        progress.frame = NSRect(x: bounds.midX - 8, y: bounds.midY - 8, width: 16, height: 16)
        onLayout?()
    }

    func showTranscript() {
        progress.stopAnimation(nil)
        progress.isHidden = true
        scrollView.isHidden = false
    }
}

@MainActor
private final class TranscriptViewport: NSObject {
    private struct MountedRow {
        let row: TranscriptLayoutRow
        let host: NSHostingView<AnyView>
    }

    private let session: WorkbenchSession
    private weak var view: TranscriptScrollContainer?
    private var source: TranscriptSnapshot?
    private var rows: [TranscriptLayoutRow] = []
    private var mounted: [Int: MountedRow] = [:]
    private var reusable: [NSHostingView<AnyView>] = []
    private var worker: Task<[TranscriptLayoutRow], Never>?
    private var dirtyFrom: Int? = 0
    private var revision: Int?
    private var expanded: Set<String> = []
    private var theme = WorkbenchTheme.ocean
    private var strings: UIStrings?
    private var measuredWidth: CGFloat = 0
    private var viewportWidth: CGFloat = 0
    private var renderScheduled = false
    private var hasOpened = false
    private var canJumpToBottom: Binding<Bool>?
    private var jumpRequest = 0
    private var followsBottom = false
    private var resizingDocument = false

    init(session: WorkbenchSession) { self.session = session }

    func attach(_ view: TranscriptScrollContainer) {
        self.view = view
        view.onLayout = { [weak self] in self?.viewportResized() }
        NotificationCenter.default.addObserver(
            self, selector: #selector(clipChanged(_:)),
            name: NSView.boundsDidChangeNotification, object: view.scrollView.contentView)
        NotificationCenter.default.addObserver(
            self, selector: #selector(clipResized(_:)),
            name: NSView.frameDidChangeNotification, object: view.scrollView.contentView)
    }

    func detach() {
        NotificationCenter.default.removeObserver(self)
        worker?.cancel()
        view?.onLayout = nil
        view = nil
        canJumpToBottom = nil
    }

    func update(
        revision: Int, expanded: Set<String>, theme: WorkbenchTheme, strings: UIStrings,
        canJumpToBottom: Binding<Bool>, jumpRequest: Int
    ) {
        self.canJumpToBottom = canJumpToBottom
        if self.revision != revision {
            self.revision = revision
            if let changed = session.takeChangedTranscriptRange() { invalidate(from: changed) }
        }
        if self.expanded != expanded {
            followsBottom = false
            for key in self.expanded.symmetricDifference(expanded) {
                let id = TranscriptLayout.expansionItemID(for: key)
                if let index = session.transcriptPosition(of: id) { invalidate(from: index) }
            }
            self.expanded = expanded
        }
        if self.theme != theme || self.strings != strings {
            self.theme = theme
            self.strings = strings
            view?.updateAccessibility(using: strings)
            removeRows(atOrAfter: 0)
            scheduleRender()
        }
        if self.jumpRequest != jumpRequest {
            self.jumpRequest = jumpRequest
            followsBottom = true
            scrollToBottom()
        }
        scheduleLayout()
    }

    private var contentWidth: CGFloat { min(750, max(90, viewportWidth - 52)) }

    private func viewportResized() {
        guard let view else { return }
        let width = floor(view.scrollView.contentView.bounds.width)
        guard width != viewportWidth, width > 0 else { return }
        viewportWidth = width
        if contentWidth != measuredWidth { invalidate(from: 0) }
        updateDocumentFrame()
        scheduleLayout()
        scheduleRender()
    }

    private func invalidate(from index: Int) { dirtyFrom = min(index, dirtyFrom ?? index) }

    private func scheduleLayout() {
        guard worker == nil, viewportWidth > 0, let dirtyFrom else { return }
        self.dirtyFrom = nil
        let width = contentWidth
        let snapshot = session.transcriptSnapshot()
        let expansion = expanded
        let sameWidth = width == measuredWidth
        let first = sameWidth ? rebuildStart(for: dirtyFrom, in: snapshot) : 0
        let start = first < rows.count ? rows[first].items.lowerBound : rows.last?.sectionEnd ?? 0
        let top =
            first < rows.count
            ? rows[first].top
            : rows.last.map { $0.bottom + TranscriptLayout.spacing } ?? TranscriptLayout.padding
        let previous = sameWidth ? rows[first...] : []
        let task = Task.detached(priority: .userInitiated) {
            let settledReasoning = Dictionary(
                uniqueKeysWithValues: previous.compactMap { row -> (Range<Int>, MessageTextSize)? in
                    guard row.items.upperBound <= dirtyFrom, case .reasoning(let size) = row.content else { return nil }
                    return (row.items, size)
                })
            return TranscriptLayout.rows(
                in: snapshot, startingAt: start, top: top, width: width, expanded: expansion,
                settledReasoning: settledReasoning)
        }
        worker = task
        Task { [weak self] in
            let measured = await task.value
            guard let self, !task.isCancelled, let view = self.view else { return }
            self.worker = nil
            if width == self.contentWidth && expansion == self.expanded {
                let follow = self.followsBottom && width == self.measuredWidth
                self.rows.replaceSubrange(first..., with: measured)
                self.source = snapshot
                self.measuredWidth = width
                self.updateDocumentFrame(follow: follow)
                if !self.hasOpened && !self.rows.isEmpty {
                    self.hasOpened = true
                    // Set the initial position while the new document is still hidden.
                    self.scrollToBottom()
                    view.showTranscript()
                }
                self.render(refreshItemsFrom: dirtyFrom)
            } else {
                // A second click can supersede this measurement before it reaches the main thread.
                self.invalidate(from: width == self.contentWidth ? start : 0)
            }
            self.scheduleLayout()
        }
    }

    private func rebuildStart(for index: Int, in snapshot: TranscriptSnapshot) -> Int {
        let row = firstRow { $0.sectionEnd > index }
        // A tool or summary appended at a boundary can extend the preceding phase.
        if row > 0, rows[row - 1].workEnd == index,
            index < snapshot.records.count, snapshot.records[index].kind.belongsToWorkStage
        {
            return firstRow { $0.sectionEnd >= index }
        }
        return row
    }

    private func updateDocumentFrame(follow: Bool = false) {
        guard let view else { return }
        let height = (rows.last?.bottom ?? 0) + TranscriptLayout.padding
        let size = CGSize(width: viewportWidth, height: height)
        guard view.document.frame.size != size else { return }
        resizingDocument = true
        view.document.setFrameSize(size)
        if follow { scrollToBottom() }
        resizingDocument = false
    }

    private func scrollToBottom() {
        guard let view else { return }
        let scroll = view.scrollView
        let bottom = max(0, view.document.frame.height - scroll.contentView.bounds.height)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: bottom))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    @objc private func clipChanged(_ notification: Notification) {
        if followsBottom, !resizingDocument, let view,
            view.document.frame.height - view.scrollView.documentVisibleRect.maxY > 2
        {
            followsBottom = false
        }
        scheduleRender()
    }

    @objc private func clipResized(_ notification: Notification) {
        viewportResized()
        scheduleRender()
    }

    private func scheduleRender() {
        guard !renderScheduled else { return }
        renderScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.renderScheduled = false
            self?.render()
        }
    }

    private func render(refreshItemsFrom: Int? = nil) {
        guard let view, let source, let strings else { return }
        let viewport = view.scrollView.documentVisibleRect
        let showJump = hasOpened && view.document.frame.height - viewport.maxY > 64
        if let canJumpToBottom, canJumpToBottom.wrappedValue != showJump {
            canJumpToBottom.wrappedValue = showJump
        }
        let overscan = min(480, viewport.height * 0.7)
        let first = firstRow { $0.bottom >= viewport.minY - overscan }
        let end = firstRow { $0.top > viewport.maxY + overscan }
        let visible = first..<max(first, end)

        // Scrolling only changes the mounted cells. The document rectangle and
        // AppKit's clip view position are untouched on this path.
        for index in Array(mounted.keys) where !visible.contains(index) { recycle(index) }
        for index in visible {
            let row = rows[index]
            let host: NSHostingView<AnyView>
            if let existing = mounted[index], existing.row.id == row.id {
                host = existing.host
                if existing.row.content != row.content || existing.row.items != row.items
                    || refreshItemsFrom.map({ row.items.upperBound > $0 }) == true
                {
                    host.rootView = rowContent(row, source: source, strings: strings)
                    mounted[index] = MountedRow(row: row, host: host)
                }
            } else {
                recycle(index)
                host = reusable.popLast() ?? NSHostingView(rootView: AnyView(EmptyView()))
                host.sizingOptions = []
                host.rootView = rowContent(row, source: source, strings: strings)
                mounted[index] = MountedRow(row: row, host: host)
                view.document.addSubview(host)
            }
            let frame = NSRect(
                x: (viewportWidth - measuredWidth) / 2, y: row.top, width: measuredWidth, height: row.height)
            if host.frame != frame { host.frame = frame }
        }
    }

    private func rowContent(_ row: TranscriptLayoutRow, source: TranscriptSnapshot, strings: UIStrings) -> AnyView {
        AnyView(
            TranscriptHostedRow(row: row, source: source, session: session)
                .environment(\.workbenchTheme, theme)
                .environment(\.uiStrings, strings)
                .environment(\.locale, strings.locale)
                .tint(theme.accent)
                .id(row.id))
    }

    private func firstRow(where predicate: (TranscriptLayoutRow) -> Bool) -> Int {
        var lower = 0
        var upper = rows.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if predicate(rows[middle]) { upper = middle } else { lower = middle + 1 }
        }
        return lower
    }

    private func removeRows(atOrAfter index: Int) {
        for key in Array(mounted.keys) where key >= index { recycle(key) }
    }

    private func recycle(_ index: Int) {
        guard let host = mounted.removeValue(forKey: index)?.host else { return }
        host.removeFromSuperview()
        host.rootView = AnyView(EmptyView())
        if reusable.count < 12 { reusable.append(host) }
    }
}
