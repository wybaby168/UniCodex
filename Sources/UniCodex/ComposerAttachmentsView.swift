import ImageIO
import SwiftUI

struct ComposerAttachmentsView: View {
    let items: [ContextAttachment]
    let remove: (ContextAttachment) -> Void

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(items) { item in
                    AttachmentChip(item: item) { remove(item) }
                }
            }
            .padding(.vertical, 2)
        }
        .scrollBounceBehavior(.basedOnSize)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct AttachmentChip: View {
    let item: ContextAttachment
    let remove: () -> Void
    @Environment(\.uiStrings) private var strings
    @Environment(\.workbenchTheme) private var theme
    @State private var preview: CGImage?

    var body: some View {
        HStack(spacing: 5) {
            if let preview {
                Image(decorative: preview, scale: 2).resizable().scaledToFill()
                    .frame(width: 20, height: 20).clipShape(.rect(cornerRadius: 4))
            } else {
                Image(systemName: symbol).foregroundStyle(theme.accent)
                    .frame(width: 20, height: 20).accessibilityHidden(true)
            }
            Text(verbatim: item.name).font(.caption).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: 151)
            Button(action: remove) { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .help(strings.text("context.remove", item.name))
                .accessibilityLabel(strings.text("context.remove", item.name))
                .accessibilityIdentifier("remove-context-attachment")
        }
        .padding(.horizontal, 6).padding(.vertical, 3)
        .background(.quaternary.opacity(0.68), in: .rect(cornerRadius: 7))
        .help(item.url?.path ?? item.name)
        .task(id: item.id) {
            guard item.kind == .image else { return }
            let image = await Task.detached(priority: .utility) { Self.thumbnail(for: item) }.value
            if !Task.isCancelled { preview = image }
        }
    }

    private var symbol: String {
        switch item.kind {
        case .image: "photo"
        case .file: "doc"
        case .folder: "folder"
        }
    }

    nonisolated private static func thumbnail(for item: ContextAttachment) -> CGImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        let source: CGImageSource?
        if let data = item.clipboardImageData {
            source = CGImageSourceCreateWithData(data as CFData, options)
        } else if let url = item.url {
            source = CGImageSourceCreateWithURL(url as CFURL, options)
        } else {
            return nil
        }
        guard let source else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(
            source, 0,
            [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: 60,
            ] as CFDictionary)
    }
}
