import AppKit
import CoreText
import Foundation
import PDFKit

enum ComposerAttachmentChecks {
    private static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw WorkbenchError(message) }
    }

    static func run() throws {
        var buffer = EngineFrameBuffer()
        let early = buffer.read(Data("{\"id\":1,".utf8))
        let coalesced = buffer.read(Data("\"v\":\"ok\"}\n{\"id\":2}\n{\"id\":".utf8))
        let trailing = buffer.read(Data("3}\n".utf8))
        let partial = buffer.read(Data(#"{"id":4}"#.utf8))
        let delimiter = buffer.read(Data([10]))
        try require(
            early.isEmpty && coalesced.compactMap { $0["id"] as? Int } == [1, 2]
                && coalesced.first?["v"] as? String == "ok" && trailing.first?["id"] as? Int == 3
                && partial.isEmpty && delimiter.first?["id"] as? Int == 4 && !buffer.isOverLimit,
            "Split and coalesced engine frames did not preserve their boundaries")
        let legacy = try JSONDecoder().decode(
            ConversationSegment.self,
            from: Data(#"{"threadID":"old","route":{"profileID":"p","modelID":"m"}}"#.utf8))
        let mib = 1_024 * 1_024
        try require(
            legacy.largestImageInputBytes == nil
                && TranscriptHistoryReader.itemLimit(largestImageInputBytes: legacy.largestImageInputBytes) == 1,
            "Legacy image histories must be measured before batching")
        try require(
            TranscriptHistoryReader.itemLimit(largestImageInputBytes: 0) == 48
                && TranscriptHistoryReader.itemLimit(largestImageInputBytes: 8 * mib) == 2
                && TranscriptHistoryReader.itemLimit(largestImageInputBytes: 14 * mib) == 1,
            "History paging does not preserve the frame budget")
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("unicodex-attachments-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let id = UUID().uuidString
        let store = root.appendingPathComponent("sessions", isDirectory: true)
        try files.createDirectory(at: store, withIntermediateDirectories: true)
        let log = store.appendingPathComponent("rollout-example-" + id + ".jsonl")
        let outside = root.appendingPathComponent(log.lastPathComponent)
        try Data("legacy".utf8).write(to: log)
        try Data("elsewhere".utf8).write(to: outside)
        try require(
            TranscriptHistoryReader.smallRollout(path: log.path, threadID: id, codexHome: root)
                && !TranscriptHistoryReader.smallRollout(path: outside.path, threadID: id, codexHome: root),
            "Small legacy transcripts should keep batched loading in the app-owned rollout store")
        try files.removeItem(at: log)
        try files.createSymbolicLink(at: log, withDestinationURL: outside)
        try require(
            !TranscriptHistoryReader.smallRollout(path: log.path, threadID: id, codexHome: root),
            "Rollout estimate followed a link outside the workbench")
        let folder = root.appendingPathComponent("sample")
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let text = folder.appendingPathComponent("example.txt")
        let secret = root.appendingPathComponent("external.txt")
        let token = "preview-" + UUID().uuidString
        let external = "outside-" + UUID().uuidString
        try (token + String(repeating: "物", count: 20_000)).write(to: text, atomically: true, encoding: .utf8)
        try external.write(to: secret, atomically: true, encoding: .utf8)
        try files.createSymbolicLink(at: folder.appendingPathComponent("link"), withDestinationURL: secret)
        try Data("hidden".utf8).write(to: folder.appendingPathComponent(".private"))
        let fileItem = try ContextAttachment.file(text)
        let directory = try ContextAttachment.file(folder)
        let payload = try ComposerAttachmentInput.prepare(
            prompt: "Read these", attachments: [fileItem, directory], supportsImages: false)
        let content = try contextText(payload)
        try require(
            content.contains(token) && content.contains("example.txt") && content.contains("truncated"),
            "Missing bounded UTF-8 preview")
        try require(
            content.contains("directory") && content.contains("link") && !content.contains(external)
                && !content.contains(".private") && content.utf8.count < 20_000,
            "Folder preview expanded beyond selection")
        try require(
            ComposerAttachmentInput.displayText(from: payload.items) == payload.text
                && !payload.text.contains(token) && payload.text.contains(fileItem.name),
            "Context leaked into message display")
        let joined = payload.items.compactMap { $0["text"] as? String }.joined(separator: "\n")
        try require(
            ComposerAttachmentInput.displayText(from: [["text": joined]]) == payload.text,
            "Joined history lost attachment caption")
        try require(
            ComposerAttachmentInput.displayText(from: [["text": "<unicodex_attachment_context id=\"sample\">"]])
                == "<unicodex_attachment_context id=\"sample\">", "Ordinary message was hidden")
        try documentFixtures(in: root)
        try imageFixtures(in: root)

        let original = root.appendingPathComponent("original")
        try files.moveItem(at: folder, to: original)
        try files.createSymbolicLink(at: folder, withDestinationURL: root)
        try files.copyItem(at: secret, to: root.appendingPathComponent("example.txt"))
        try require(
            (try? ComposerAttachmentInput.prepare(prompt: "", attachments: [fileItem], supportsImages: true)) == nil,
            "Reading through a substituted parent directory must fail")
        try require(
            (try? ComposerAttachmentInput.prepare(prompt: "", attachments: [directory], supportsImages: true)) == nil,
            "Listing a substituted directory must fail")
        let plain = try ComposerAttachmentInput.prepare(prompt: "hello", attachments: [], supportsImages: false)
        try require(plain.items.count == 1 && plain.items.first?["text"] as? String == "hello", "Plain input changed")
    }

    private static func contextText(_ payload: ComposerAttachmentInput) throws -> String {
        guard payload.items.count >= 2, let context = payload.items[1]["text"] as? String else {
            throw WorkbenchError("Missing attachment context block")
        }
        return context
    }

    private static func documentFixtures(in root: URL) throws {
        let rtf = root.appendingPathComponent("test.rtf")
        try Data(#"{\rtf1\ansi Hello RTF sample}"#.utf8).write(to: rtf)
        let pdf = root.appendingPathComponent("test.pdf")
        var rect = CGRect(x: 0, y: 0, width: 250, height: 80)
        guard let pdfWriter = CGContext(pdf as CFURL, mediaBox: &rect, nil) else { throw WorkbenchError("PDF fixture") }
        pdfWriter.beginPDFPage(nil)
        pdfWriter.textPosition = CGPoint(x: 15, y: 45)
        let text = NSAttributedString(string: "PDF text fixture", attributes: [.font: NSFont.systemFont(ofSize: 14)])
        CTLineDraw(CTLineCreateWithAttributedString(text), pdfWriter)
        pdfWriter.endPDFPage()
        pdfWriter.closePDF()
        let binary = root.appendingPathComponent("file.bin")
        try Data([0, 1, 2, 3]).write(to: binary)
        let payload = try ComposerAttachmentInput.prepare(
            prompt: "", attachments: [rtf, pdf, binary].map(ContextAttachment.file), supportsImages: false)
        let context = try contextText(payload)
        try require(
            context.contains("Hello RTF sample") && context.contains("PDF text fixture")
                && context.contains("path_only") && !context.contains("\\rtf1"),
            "Document or binary reference verification failed")
    }

    private static func imageFixtures(in root: URL) throws {
        guard
            let pixels = CGContext(
                data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw WorkbenchError("PNG fixture") }
        pixels.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        pixels.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        guard let image = pixels.makeImage(),
            let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        else { throw WorkbenchError("PNG fixture encoding") }
        let screenshot = try ContextAttachment.clipboardImage(png, name: "Pasted Image")
        let duplicate = try ContextAttachment.clipboardImage(png, name: "Another Name")
        let imageFile = root.appendingPathComponent("picture.png")
        try png.write(to: imageFile)
        let file = try ContextAttachment.file(imageFile)
        try require(
            screenshot.id == duplicate.id && screenshot.url == nil && file.kind == .image, "Image draft identity")
        let payload = try ComposerAttachmentInput.prepare(
            prompt: "", attachments: [screenshot, file], supportsImages: true)
        let urls = payload.items.compactMap { $0["url"] as? String }
        try require(
            urls.count == 2 && urls.allSatisfy { $0.hasPrefix("data:image/png;base64,") }
                && payload.responseContent.compactMap { $0["image_url"] as? String } == urls,
            "Image bytes missing on draft or goal input")
        try require(
            ComposerAttachmentInput.displayText(from: payload.responseContent) == payload.text
                && !payload.text.contains("base64"), "Image leaked into transcript")
        try require(
            (try? ComposerAttachmentInput.prepare(prompt: "", attachments: [screenshot], supportsImages: false)) == nil,
            "Image was silently dropped on a text-only route")
        try require(
            (try? ContextAttachment.clipboardImage(Data([1, 2, 3]), name: "Broken")) == nil, "Accepted malformed image")
    }
}
