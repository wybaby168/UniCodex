import Foundation

enum ContextFlowChecks {
    @MainActor
    static func run(desk: Workbench, folder: URL) async throws {
        let fs = FileManager.default
        let external = folder.deletingLastPathComponent().appendingPathComponent("External Context", isDirectory: true)
        try fs.createDirectory(at: external, withIntermediateDirectories: true)
        let file = external.appendingPathComponent("UNICODEX_CONTEXT_FILES.txt")
        let collection = external.appendingPathComponent("Selection", isDirectory: true)
        try fs.createDirectory(at: collection, withIntermediateDirectories: true)
        try Data("selected-text-proof-9183".utf8).write(to: file)
        try Data("unrequested-descendant-secret".utf8).write(to: collection.appendingPathComponent("visible-child.md"))
        let selected = try [ContextAttachment.file(file), ContextAttachment.file(collection)]
        let chat = desk.newConversation(in: folder)
        chat.attachments = selected
        guard !chat.isEmptyDraft else { throw WorkbenchError("An attachment-only draft was considered disposable.") }
        let spare = desk.newConversation(in: folder)
        guard chat.attachments == selected, spare.attachments.isEmpty else {
            throw WorkbenchError("Drafts shared attachments.")
        }
        desk.selectRoute(.init(profileID: ProviderProfile.originalID, modelID: "gpt-6.2-sol"), in: chat)
        guard desk.canSend(in: chat) else { throw WorkbenchError("Could not send attachments without typing.") }
        desk.send(in: chat)
        try await reply(chat, expecting: "FILES")
        guard let bubble = chat.entries.last(where: { $0.kind == .user }), bubble.text.contains(file.lastPathComponent),
            !bubble.text.contains("selected-text-proof"), chat.folder == folder, chat.attachments.isEmpty
        else { throw WorkbenchError("Incorrect attachment display, workspace, or draft cleanup.") }

        desk.selectRoute(.init(profileID: "kimi-default", modelID: "k3.1-pro"), in: chat)
        chat.draft = "UNICODEX_CONTEXT_HANDOFF"
        desk.send(in: chat)
        try await reply(chat, expecting: "HANDOFF")

        let unavailable = external.appendingPathComponent("unavailable.txt")
        try Data("will be removed".utf8).write(to: unavailable)
        let stale = try ContextAttachment.file(unavailable)
        try fs.removeItem(at: unavailable)
        let failed = desk.newConversation(in: folder)
        failed.attachments = [stale]
        failed.draft = "retry this text"
        desk.send(in: failed)
        try await wait(failed)
        guard failed.draft == "retry this text" && failed.attachments == [stale] && failed.error != nil else {
            throw WorkbenchError("An unreadable attachment discarded the user's draft.")
        }

        let goal = desk.newConversation(in: folder)
        desk.selectRoute(.init(profileID: ProviderProfile.originalID, modelID: "gpt-6.2-sol"), in: goal)
        desk.selectCollaborationMode("goal", in: goal)
        goal.attachments = selected
        goal.draft = "UNICODEX_CONTEXT_GOAL"
        desk.send(in: goal)
        try await reply(goal, expecting: "GOAL")
        guard goal.goal?.status == .complete else { throw WorkbenchError("Goal did not finish with attached context.") }
        print(
            "PASS: attachment-only submission, folder boundaries, clean transcript, cross-provider context, draft recovery, native goal"
        )
    }

    @MainActor
    private static func reply(_ session: WorkbenchSession, expecting name: String) async throws {
        try await wait(session)
        guard session.finalStatus == .completed,
            session.entries.last(where: { $0.kind == .answer })?.text == "stream CONTEXT_\(name) complete"
        else { throw WorkbenchError("Context \(name) failed: " + (session.error ?? "unexpected response")) }
    }

    @MainActor
    private static func wait(_ session: WorkbenchSession) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while session.isActive {
            guard ContinuousClock.now < deadline else { throw WorkbenchError("Attachment test timed out.") }
            try await Task.sleep(for: .milliseconds(40))
        }
    }
}
