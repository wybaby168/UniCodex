import Foundation

struct TranscriptLayoutRow: Sendable {
    enum Content: Equatable, Sendable {
        case message(MessageTextSize?)
        case work(TranscriptWorkSummary)
        case activity(showLog: Bool)
        case reasoning(MessageTextSize)
    }

    let id: String
    let items: Range<Int>
    let top: CGFloat
    let height: CGFloat
    let content: Content
    var workEnd: Int? = nil

    var bottom: CGFloat { top + height }
    // All rows in an expanded phase are invalidated from the same header.
    var sectionEnd: Int { workEnd ?? items.upperBound }
}

struct TranscriptWorkSummary: Equatable, Sendable {
    private(set) var tools = 0
    private(set) var runningTools = 0
    private(set) var incompleteTools = 0
    private(set) var isThinking = false

    mutating func include(_ record: TranscriptRecord) {
        if let activity = record.activity {
            tools += 1
            switch activity.state {
            case .running: runningTools += 1
            case .failed, .incomplete: incompleteTools += 1
            default: break
            }
        } else if record.isStreaming {
            isThinking = true
        }
    }
}

extension TranscriptEntry.Kind {
    var belongsToWorkStage: Bool { self == .activity || self == .reasoning }
}

enum TranscriptLayout {
    static let padding: CGFloat = 20
    static let spacing: CGFloat = 15
    static let disclosureHeight: CGFloat = 23
    static let disclosureGap: CGFloat = 5
    static let disclosureIndent: CGFloat = 14
    private static let detailSpacing: CGFloat = 4
    static let headerHeight: CGFloat = 21
    static let headerGap: CGFloat = 7
    static let bubblePadding: CGFloat = 11
    static let leadingBubbleSpace: CGFloat = 54
    private static let workPrefix = "work:"
    // Long open stages still mount a bounded number of independently laid out rows.
    private static let reasoningItemsPerRow = 12

    static func expansionItemID(for key: String) -> String {
        key.hasPrefix(workPrefix) ? String(key.dropFirst(workPrefix.count)) : key
    }

    static func rows(
        in snapshot: TranscriptSnapshot, startingAt start: Int, top: CGFloat, width: CGFloat,
        expanded: Set<String>, settledReasoning: [Range<Int>: MessageTextSize] = [:]
    ) -> [TranscriptLayoutRow] {
        var rows: [TranscriptLayoutRow] = []
        var nextTop = top
        var index = start
        while index < snapshot.records.count && !Task.isCancelled {
            let record = snapshot.records[index]
            if record.kind.belongsToWorkStage {
                var end = index
                var summary = TranscriptWorkSummary()
                while end < snapshot.records.count, snapshot.records[end].kind.belongsToWorkStage, !Task.isCancelled {
                    summary.include(snapshot.records[end])
                    end += 1
                }
                let items = index..<end
                let key = workPrefix + record.id
                rows.append(
                    .init(
                        id: key, items: items, top: nextTop, height: disclosureHeight, content: .work(summary),
                        workEnd: end))
                nextTop += disclosureHeight
                if expanded.contains(key) {
                    layoutWorkDetails(
                        in: snapshot, items: items, width: width, expanded: expanded,
                        settledReasoning: settledReasoning,
                        top: &nextTop, rows: &rows)
                }
                index = end
                nextTop += spacing
                continue
            }

            let isUser = record.kind == .user
            let available = isUser ? max(25, width - leadingBubbleSpace - 2 * bubblePadding) : width
            let size = snapshot.entry(index).map {
                MessageTextLayout.measure(
                    blocks(for: $0, in: snapshot.folder), width: available, fitsContent: isUser)
            }
            let body = size?.height ?? 0
            let height = isUser ? 2 * bubblePadding + body : headerHeight + headerGap + max(18, body)
            rows.append(
                .init(id: record.id, items: index..<(index + 1), top: nextTop, height: height, content: .message(size)))
            index += 1
            nextTop += height + spacing
        }
        return rows
    }

    static func blocks(for entry: TranscriptEntry, in folder: URL) -> [MessageDocument.Block] {
        return entry.document?.blocks ?? MessageDocument(entry.text, in: folder).blocks
    }

    static func reasoningBlocks(in snapshot: TranscriptSnapshot, items: Range<Int>) -> [MessageDocument.Block] {
        items.lazy.compactMap { snapshot.entry($0) }.flatMap { blocks(for: $0, in: snapshot.folder) }
    }

    private static func layoutWorkDetails(
        in snapshot: TranscriptSnapshot, items: Range<Int>, width: CGFloat, expanded: Set<String>,
        settledReasoning: [Range<Int>: MessageTextSize], top: inout CGFloat, rows: inout [TranscriptLayoutRow]
    ) {
        let workEnd = items.upperBound
        var index = items.lowerBound
        var gap = disclosureGap
        while index < workEnd && !Task.isCancelled {
            let record = snapshot.records[index]
            var end = index + 1
            let content: TranscriptLayoutRow.Content
            let height: CGFloat
            if let activity = record.activity {
                let showLog = activity.logLines > 0 && expanded.contains(record.id)
                content = .activity(showLog: showLog)
                height = disclosureHeight + (showLog ? disclosureGap + LogLayout.height(lines: activity.logLines) : 0)
            } else {
                while end < workEnd, end - index < reasoningItemsPerRow, snapshot.records[end].kind == .reasoning {
                    end += 1
                }
                let batch = index..<end
                let size: MessageTextSize
                if let settled = settledReasoning[batch] {
                    size = settled
                } else {
                    let blocks = reasoningBlocks(in: snapshot, items: batch)
                    guard !blocks.isEmpty else {
                        index = end
                        continue
                    }
                    size = MessageTextLayout.measure(blocks, width: max(1, width - disclosureIndent), muted: true)
                }
                content = .reasoning(size)
                height = size.height
            }
            top += gap
            rows.append(
                .init(id: record.id, items: index..<end, top: top, height: height, content: content, workEnd: workEnd))
            top += height
            gap = detailSpacing
            index = end
        }
    }
}
