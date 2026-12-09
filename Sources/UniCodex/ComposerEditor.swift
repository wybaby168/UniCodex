import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum ComposerSource: Sendable {
    case file(URL)
    case image(Data)

    static func read(_ pasteboard: NSPasteboard) -> [Self] {
        // Finder publishes file URLs and preview images for the same selection.
        if let files = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            as? [URL], !files.isEmpty
        {
            return files.map(Self.file)
        }
        return (pasteboard.pasteboardItems ?? []).prefix(ContextAttachment.maximumCount + 1).compactMap { item in
            let imageType =
                item.availableType(from: [.png, .tiff])
                ?? item.types.first { UTType($0.rawValue)?.conforms(to: .image) == true }
            guard let imageType, let bytes = item.data(forType: imageType) else { return nil }
            return .image(bytes)
        }
    }
}

struct ComposerEditor: NSViewRepresentable {
    let session: WorkbenchSession
    let focusRequest: Int
    let label: String
    let attach: ([ComposerSource]) -> Void
    let submit: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(session: session, focusRequest: focusRequest)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = EditorScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let editor = Editor(frame: NSRect(origin: .zero, size: scroll.contentSize))
        editor.isRichText = false
        editor.importsGraphics = false
        editor.allowsUndo = true
        editor.allowsDocumentBackgroundColorChange = false
        editor.drawsBackground = false
        editor.textColor = .labelColor
        editor.font = .systemFont(ofSize: TranscriptTypography.textSize)
        editor.textContainerInset = .zero
        editor.isHorizontallyResizable = false
        editor.isVerticallyResizable = true
        editor.autoresizingMask = [.width]
        editor.minSize = .zero
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.textContainer?.widthTracksTextView = true
        editor.textContainer?.containerSize = NSSize(
            width: scroll.contentSize.width, height: CGFloat.greatestFiniteMagnitude)
        editor.string = session.draft
        editor.textStorage?.delegate = context.coordinator
        editor.setAccessibilityIdentifier("composer-editor")
        scroll.documentView = editor
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? Editor else { return }
        editor.attach = attach
        editor.submit = submit
        editor.isEditable = !session.isArchived && !session.isManaging
        editor.setAccessibilityLabel(label)
        if editor.string != session.draft && !editor.hasMarkedText() {
            editor.string = session.draft
            editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
            editor.undoManager?.removeAllActions()
        }
        if context.coordinator.focusRequest != focusRequest {
            context.coordinator.focusRequest = focusRequest
            editor.requestFocus()
        }
    }

    @MainActor final class Coordinator: NSObject, @preconcurrency NSTextStorageDelegate {
        let session: WorkbenchSession
        var focusRequest: Int

        init(session: WorkbenchSession, focusRequest: Int) {
            self.session = session
            self.focusRequest = focusRequest
        }

        func textStorage(
            _ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
            range editedRange: NSRange, changeInLength delta: Int
        ) {
            if editedMask.contains(.editedCharacters), session.draft != textStorage.string {
                session.draft = textStorage.string
            }
        }
    }

    private final class EditorScrollView: NSScrollView {
        override func tile() {
            super.tile()
            guard let editor = documentView as? NSTextView else { return }
            let height = contentSize.height
            if editor.minSize.height != height { editor.minSize.height = height }
            if editor.frame.height < height { editor.setFrameSize(NSSize(width: contentSize.width, height: height)) }
        }
    }

    private final class Editor: NSTextView {
        var attach: (([ComposerSource]) -> Void)?
        var submit: (() -> Void)?
        private let draftUndo = UndoManager()
        private var needsFocus = false
        override var undoManager: UndoManager? { draftUndo }

        func requestFocus() {
            needsFocus = true
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, needsFocus, let window else { return }
                needsFocus = false
                window.makeFirstResponder(self)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if needsFocus { requestFocus() }
        }

        override func keyDown(with event: NSEvent) {
            let modifiers = event.modifierFlags.intersection([.command, .shift, .control, .option])
            if modifiers == .command, event.specialKey == .carriageReturn || event.specialKey == .enter,
                let submit, !hasMarkedText()
            {
                if !event.isARepeat { submit() }
                return
            }
            super.keyDown(with: event)
        }

        override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
            let images = [UTType.png, .tiff, .jpeg, .heic, .gif, .webP].map {
                NSPasteboard.PasteboardType($0.identifier)
            }
            return [.fileURL] + images + super.readablePasteboardTypes
        }

        override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
            guard isEditable else { return false }
            if type == .fileURL || UTType(type.rawValue)?.conforms(to: .image) == true {
                let sources = ComposerSource.read(pasteboard)
                if let attach, !sources.isEmpty {
                    attach(sources)
                    return true
                }
            }
            return super.readSelection(from: pasteboard, type: type)
        }
    }
}
