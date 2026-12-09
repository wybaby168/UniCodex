import AppKit
import CryptoKit
import Darwin
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

struct ContextAttachment: Identifiable, Equatable, Sendable {
    enum Kind: Sendable { case image, file, folder }

    static let maximumCount = 16

    let id: String
    let name: String
    let kind: Kind
    let url: URL?
    fileprivate var image: ContextImage?
    var clipboardImageData: Data? { image?.data }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }

    static func file(_ url: URL) throws -> Self {
        guard url.isFileURL else { throw attachmentError("file", url.lastPathComponent) }
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
        let attributes = try canonical.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .contentTypeKey])
        let kind: Kind
        if attributes.isDirectory == true {
            kind = .folder
        } else if attributes.isRegularFile == true {
            let type = attributes.contentType ?? UTType(filenameExtension: canonical.pathExtension)
            // SVG source is useful code context and can be inspected without rendering embedded resources.
            kind = type?.conforms(to: .image) == true && type != .svg ? .image : .file
        } else {
            throw attachmentError("file", canonical.lastPathComponent)
        }
        return Self(id: canonical.path, name: canonical.lastPathComponent, kind: kind, url: canonical)
    }

    static func clipboardImage(_ data: Data, name: String) throws -> Self {
        let image = try ContextImage(data, name: name)
        let digest = SHA256.hash(data: image.data).map { String(format: "%02x", $0) }.joined()
        return Self(id: "clipboard:" + digest, name: name, kind: .image, url: nil, image: image)
    }
}

private func attachmentError(_ code: String, _ name: String = "") -> WorkbenchError {
    WorkbenchError(UIStrings.current.text("attachment.error." + code, name))
}

/// Check the path of the actual descriptor, including all parent directories, before consuming any bytes.
private func openAttachment(_ url: URL, flags: Int32) throws -> Int32 {
    let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | flags)
    guard fd >= 0 else { throw attachmentError("file", url.lastPathComponent) }
    var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    let status = path.withUnsafeMutableBufferPointer { fcntl(fd, F_GETPATH, $0.baseAddress!) }
    let actual = URL(fileURLWithPath: String(cString: path)).standardizedFileURL.resolvingSymlinksInPath()
    guard status == 0, actual.path == url.path else {
        Darwin.close(fd)
        throw attachmentError("file", url.lastPathComponent)
    }
    return fd
}

private struct ContextImage: Sendable {
    static let sourceByteLimit = 64 * 1_024 * 1_024
    let data: Data
    let mime: String

    init(_ bytes: Data, name: String) throws {
        guard bytes.count <= Self.sourceByteLimit else { throw attachmentError("size") }
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil) else {
            throw attachmentError("image", name)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048, kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let frame = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw attachmentError("image", name)
        }
        // Re-encode the first oriented frame without EXIF/location metadata. Keep sharp text in screenshots.
        let pixelLimit = 2 * 1_024 * 1_024
        if let png = Self.encode(frame, type: .png), png.count <= pixelLimit {
            (data, mime) = (png, "image/png")
        } else if let jpeg = Self.encode(frame, type: .jpeg), jpeg.count <= pixelLimit {
            (data, mime) = (jpeg, "image/jpeg")
        } else {
            throw attachmentError("size")
        }
    }

    private static func encode(_ image: CGImage, type: UTType) -> Data? {
        let result = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(result, type.identifier as CFString, 1, nil) else {
            return nil
        }
        let options: [CFString: Any] = type == .jpeg ? [kCGImageDestinationLossyCompressionQuality: 0.8] : [:]
        CGImageDestinationAddImage(writer, image, options as CFDictionary)
        guard CGImageDestinationFinalize(writer) else { return nil }
        return result as Data
    }
}

struct ComposerAttachmentInput: Sendable {
    let text: String
    private let context: String?
    private let images: [String]

    var imageInputBytes: Int { images.reduce(0) { $0 + $1.utf8.count } }

    static func summary(prompt: String, attachments: [ContextAttachment]) -> String {
        guard !attachments.isEmpty else { return prompt }
        let names = attachments.map { $0.name.components(separatedBy: .newlines).joined(separator: " ") }
        let caption = names.map { "📎 " + $0 }.joined(separator: "\n")
        return prompt.isEmpty ? caption : prompt + "\n\n" + caption
    }

    var items: [RPCObject] {
        [text, context].compactMap { $0 }.map { ["type": "text", "text": $0, "text_elements": [RPCObject]()] }
            + images.map { ["type": "image", "url": $0] }
    }

    var responseContent: [RPCObject] {
        [text, context].compactMap { $0 }.map { ["type": "input_text", "text": $0] }
            + images.map { ["type": "input_image", "image_url": $0] }
    }

    private static let startMarker = "<unicodex_attachment_context id=\""
    private static let endMarker = "</unicodex_attachment_context>"

    static func displayText(from content: [RPCObject]) -> String {
        content.compactMap { entry -> String? in
            guard let text = entry["text"] as? String else { return nil }
            // Codex versions can retain parts independently or join adjacent text parts in history.
            guard text.hasSuffix(endMarker), let opening = text.range(of: startMarker, options: .backwards),
                let closeID = text[opening.upperBound...].range(of: "\">\n"),
                UUID(uuidString: String(text[opening.upperBound..<closeID.lowerBound])) != nil
            else { return text }
            let visible = String(text[..<opening.lowerBound]).trimmingCharacters(in: .newlines)
            return visible.isEmpty ? nil : visible
        }.joined(separator: "\n")
    }

    static func prepare(prompt: String, attachments: [ContextAttachment], supportsImages: Bool) throws -> Self {
        guard attachments.count <= ContextAttachment.maximumCount else {
            throw WorkbenchError(UIStrings.current.text("attachment.error.count", ContextAttachment.maximumCount))
        }
        let visible = summary(prompt: prompt, attachments: attachments)
        guard !attachments.isEmpty else { return Self(text: visible, context: nil, images: []) }
        guard supportsImages || !attachments.contains(where: { $0.kind == .image }) else {
            throw attachmentError("vision")
        }
        var documents: [RPCObject] = []
        var images: [String] = []
        var imageBytes = 0
        for item in attachments {
            try Task.checkCancellation()
            var document: RPCObject = ["name": item.name]
            if let url = item.url { document["path"] = url.path }
            switch item.kind {
            case .image:
                let image: ContextImage
                if let clipboard = item.image {
                    image = clipboard
                } else if let url = item.url {
                    let file = try AttachmentFile(url)
                    guard file.size <= ContextImage.sourceByteLimit else { throw attachmentError("size") }
                    image = try ContextImage(file.read(ContextImage.sourceByteLimit + 1), name: item.name)
                } else {
                    throw attachmentError("image", item.name)
                }
                imageBytes += image.data.count
                guard imageBytes <= 10 * 1_024 * 1_024 else { throw attachmentError("size") }
                document["image_index"] = images.count + 1
                images.append("data:\(image.mime);base64," + image.data.base64EncodedString())
            case .file:
                guard let url = item.url else { throw attachmentError("file", item.name) }
                document.merge(try AttachmentFile(url).preview(for: url)) { _, new in new }
            case .folder:
                guard let url = item.url else { throw attachmentError("file", item.name) }
                document.merge(try directoryPreview(url)) { _, new in new }
            }
            documents.append(document)
        }
        let bytes = try JSONSerialization.data(
            withJSONObject: documents, options: [.sortedKeys, .withoutEscapingSlashes])
        let context =
            startMarker + UUID().uuidString + "\">\n" + String(decoding: bytes, as: UTF8.self)
            + "\n" + endMarker
        return Self(text: visible, context: context, images: images)
    }

    private static func directoryPreview(_ url: URL) throws -> RPCObject {
        let fd = try openAttachment(url, flags: O_DIRECTORY)
        guard let dir = fdopendir(fd) else {
            Darwin.close(fd)
            throw attachmentError("file", url.lastPathComponent)
        }
        defer { closedir(dir) }
        var children: [String] = []
        var inspected = 0
        var more = false
        while true {
            errno = 0
            guard let next = readdir(dir) else {
                if errno != 0 { throw attachmentError("file", url.lastPathComponent) }
                break
            }
            inspected += 1
            if inspected > 2_048 {
                more = true
                break
            }
            var entry = next.pointee
            let name = withUnsafeBytes(of: &entry.d_name) {
                String(decoding: $0.prefix(Int(entry.d_namlen)), as: UTF8.self)
            }
            guard !name.hasPrefix(".") else { continue }
            if children.count == 64 {
                more = true
                break
            }
            children.append(name + (entry.d_type == DT_DIR ? "/" : ""))
        }
        return ["type": "directory", "children": children.sorted(), "listing_truncated": more]
    }
}

private struct AttachmentFile {
    private static let textLimit = 16 * 1_024
    private let handle: FileHandle
    let size: Int64

    init(_ url: URL) throws {
        // Revalidate at send time. O_NONBLOCK also avoids a hang if a regular file was replaced by a FIFO.
        let fd = try openAttachment(url, flags: O_NONBLOCK)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            Darwin.close(fd)
            throw attachmentError("file", url.lastPathComponent)
        }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        size = info.st_size
    }

    func read(_ limit: Int) throws -> Data { try handle.read(upToCount: limit) ?? Data() }

    func preview(for url: URL) throws -> RPCObject {
        var result: RPCObject = ["type": "file", "size_bytes": size]
        if url.pathExtension.lowercased() == "pdf" {
            let limit = 8 * 1_024 * 1_024
            guard size <= limit, let pdf = try pdfDocument(limit: limit), !pdf.isLocked else {
                result["preview_status"] = "path_only"
                return result
            }
            var body = ""
            var truncated = pdf.pageCount > 8
            for index in 0..<min(pdf.pageCount, 8) {
                try Task.checkCancellation()
                let remaining = Self.textLimit - body.utf8.count
                guard remaining > 2 else {
                    truncated = true
                    break
                }
                guard let page = pdf.page(at: index), page.numberOfCharacters > 0 else { continue }
                let count = min(remaining, page.numberOfCharacters)
                let value = page.selection(for: NSRange(location: 0, length: count))?.string ?? ""
                if !body.isEmpty { body += "\n\n" }
                let prefix = Self.utf8Prefix(value, bytes: Self.textLimit - body.utf8.count)
                body += prefix
                truncated = truncated || count < page.numberOfCharacters || prefix != value
            }
            result["pages"] = pdf.pageCount
            if !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                result["text_preview"] = body
                result["truncated"] = truncated
            } else {
                result["preview_status"] = "no_extractable_text"
            }
            return result
        }
        if url.pathExtension.lowercased() == "rtf" {
            let limit = 1_024 * 1_024
            if size <= limit {
                let bytes = try read(limit + 1)
                if bytes.count <= limit,
                    let document = try? NSAttributedString(
                        data: bytes, options: [.documentType: NSAttributedString.DocumentType.rtf],
                        documentAttributes: nil)
                {
                    let preview = Self.utf8Prefix(document.string, bytes: Self.textLimit)
                    result["text_preview"] = preview
                    result["truncated"] = preview != document.string
                    return result
                }
            }
            result["preview_status"] = "path_only"
            return result
        }
        let raw = try read(Self.textLimit + 1)
        if let preview = Self.decode(raw, truncated: raw.count > Self.textLimit) {
            result["text_preview"] = preview
            result["truncated"] = raw.count > Self.textLimit
        } else {
            result["preview_status"] = "path_only"
        }
        return result
    }

    private func pdfDocument(limit: Int) throws -> PDFDocument? {
        let bytes = try read(limit + 1)
        return bytes.count <= limit ? PDFDocument(data: bytes) : nil
    }

    private static func utf8Prefix(_ value: String, bytes: Int) -> String {
        let prefix = value.utf8.prefix(bytes)
        for trim in 0...min(3, prefix.count) {
            if let result = String(bytes: prefix.dropLast(trim), encoding: .utf8) { return result }
        }
        return ""
    }

    private static func decode(_ bytes: Data, truncated: Bool) -> String? {
        let data = bytes.prefix(textLimit)
        let value: String?
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            value =
                String(data: data, encoding: .utf16)
                ?? (truncated ? String(data: data.dropLast(2), encoding: .utf16) : nil)
        } else {
            let start = data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data
            value =
                (0...(truncated ? min(3, start.count) : 0)).lazy.compactMap { trim in
                    String(bytes: start.dropLast(trim), encoding: .utf8)
                }.first
        }
        guard let value,
            !value.unicodeScalars.contains(where: {
                $0.value < 32 && $0 != "\n" && $0 != "\t" && $0 != "\r" || (127...159).contains($0.value)
            })
        else { return nil }
        return value
    }
}
