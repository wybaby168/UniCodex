import AppKit
import SwiftUI

struct TranscriptHostedRow: View {
    @Environment(\.uiStrings) private var strings
    let row: TranscriptLayoutRow
    let source: TranscriptSnapshot
    let session: WorkbenchSession
    @Environment(\.workbenchTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copied: UUID?

    var body: some View {
        Group {
            switch row.content {
            case .message(let size):
                if let entry = source.entry(row.items.lowerBound) { message(entry, size: size) }
            case .work(let summary):
                workHeader(summary)
            case .activity(let showLog):
                operation(at: row.items.lowerBound, showLog: showLog)
            case .reasoning(let size):
                messageText(TranscriptLayout.reasoningBlocks(in: source, items: row.items), size: size, muted: true)
                    .padding(.leading, TranscriptLayout.disclosureIndent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private func message(_ entry: TranscriptEntry, size: MessageTextSize?) -> some View {
        if entry.kind == .user {
            HStack {
                Spacer(minLength: TranscriptLayout.leadingBubbleSpace)
                messageBody(entry, size: size)
                    .padding(TranscriptLayout.bubblePadding)
                    .background(theme.accent.opacity(0.10), in: .rect(cornerRadius: 13))
            }
        } else {
            VStack(alignment: .leading, spacing: TranscriptLayout.headerGap) {
                HStack {
                    switch entry.kind {
                    case .plan:
                        Label(strings.text("mode.proposed_plan"), systemImage: "list.bullet.clipboard")
                            .foregroundStyle(theme.accent)
                    case .progress:
                        Text(strings.text("transcript.progress"))
                    default:
                        Text("Codex")
                    }
                    Spacer()
                    copyButton(for: entry)
                }
                .font(.callout.weight(.semibold))
                .frame(height: TranscriptLayout.headerHeight)
                messageBody(entry, size: size)
            }
        }
    }

    private func copyButton(for entry: TranscriptEntry) -> some View {
        let key =
            switch entry.kind {
            case .plan: "mode.copy_plan"
            case .progress: "transcript.copy_progress"
            default: "transcript.copy"
            }
        return Button {
            let clipboard = NSPasteboard.general
            clipboard.clearContents()
            if clipboard.setString(entry.text, forType: .string) { copied = UUID() }
        } label: {
            Image(systemName: copied == nil ? "document.on.document" : "checkmark")
                .frame(width: 24, height: TranscriptLayout.headerHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .accessibilityLabel(strings.text(copied == nil ? key : "transcript.copied"))
        .help(strings.text(copied == nil ? key : "transcript.copied"))
        .task(id: copied) {
            guard copied != nil else { return }
            do { try await Task.sleep(for: .milliseconds(1400)) } catch { return }
            copied = nil
        }
    }

    @ViewBuilder
    private func messageBody(_ entry: TranscriptEntry, size: MessageTextSize?) -> some View {
        if let size {
            messageText(TranscriptLayout.blocks(for: entry, in: source.folder), size: size)
        }
    }

    @ViewBuilder
    private func messageText(_ blocks: [MessageDocument.Block], size: MessageTextSize, muted: Bool = false)
        -> some View
    {
        let text = LinkedMessageText(blocks: blocks, size: size, theme: theme, muted: muted)
            .frame(width: size.documentWidth, height: size.height)
        if size.scrollsHorizontally {
            ScrollView(.horizontal) { text }
                .frame(width: size.viewportWidth, height: size.height)
        } else {
            text
        }
    }

    private func workHeader(_ summary: TranscriptWorkSummary) -> some View {
        let executing = session.showsWorkProgress && summary.runningTools > 0
        let thinking = session.showsWorkProgress && summary.isThinking
        let state = executing ? "transcript.executing" : (thinking ? "transcript.thinking" : "transcript.work")
        var labels = [strings.text(state)]
        if summary.tools > 0 { labels.append(strings.text("transcript.operations", summary.tools)) }
        if summary.incompleteTools > 0 { labels.append(strings.text("transcript.failed", summary.incompleteTools)) }
        return disclosureHeader(
            labels.joined(separator: " · "), icon: "list.bullet", key: row.id, identifier: "work-stage-disclosure",
            active: executing || thinking
        )
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
    }

    @ViewBuilder private func operation(at index: Int, showLog: Bool) -> some View {
        let record = source.records[index]
        if let activity = record.activity {
            let active = activity.state == .running && session.showsWorkProgress
            let title = activityTitle(activity, active: active)
            VStack(alignment: .leading, spacing: TranscriptLayout.disclosureGap) {
                if activity.logLines > 0 {
                    disclosureHeader(
                        title, icon: "terminal", key: record.id, identifier: "operation-disclosure", active: active)
                    if showLog, let entry = source.entry(index) {
                        LogExcerpt(text: entry.detail, lines: activity.logLines)
                            .padding(.leading, TranscriptLayout.disclosureIndent)
                    }
                } else {
                    label(title, icon: "terminal", active: active)
                        .padding(.leading, TranscriptLayout.disclosureIndent)
                        .frame(height: TranscriptLayout.disclosureHeight, alignment: .leading)
                }
            }
            .padding(.leading, TranscriptLayout.disclosureIndent)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private func activityTitle(_ activity: TranscriptRecord.Activity, active: Bool) -> String {
        let name = strings.activityTitle(activity.title)
        if activity.state == .incomplete { return strings.text("transcript.incomplete_activity", name) }
        if active {
            return activity.title == "运行命令"
                ? strings.text("transcript.command_running")
                : name + " · " + strings.text("transcript.executing")
        }
        return name
    }

    private func label(_ text: String, icon: String, active: Bool) -> some View {
        Label {
            Text(text).lineLimit(1)
        } icon: {
            Group {
                if active && !reduceMotion {
                    ProgressView().progressViewStyle(.circular).controlSize(.mini)
                } else {
                    Image(systemName: icon)
                }
            }
            .frame(width: 16, height: 16)
            .accessibilityHidden(true)
        }
        .foregroundStyle(active ? theme.accent : Color.secondary)
        .frame(height: 17, alignment: .leading)
    }

    private func disclosureHeader(_ text: String, icon: String, key: String, identifier: String, active: Bool)
        -> some View
    {
        // The native control draws only the fixed-height header. Details have their own row frames.
        DisclosureGroup(isExpanded: expansion(key)) {
            EmptyView()
        } label: {
            label(text, icon: icon, active: active)
                .frame(maxWidth: .infinity, minHeight: TranscriptLayout.disclosureHeight, alignment: .leading)
                .contentShape(.rect)
                .onTapGesture { expansion(key).wrappedValue.toggle() }
        }
        .frame(height: TranscriptLayout.disclosureHeight)
        .clipped()
        .accessibilityIdentifier(identifier)
    }

    private func expansion(_ key: String) -> Binding<Bool> {
        Binding(
            get: { session.expandedOperations.contains(key) },
            set: { open in
                if open { session.expandedOperations.insert(key) } else { session.expandedOperations.remove(key) }
            })
    }
}
