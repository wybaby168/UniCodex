import Foundation

enum ProviderVisionChecks {
    static func metadata() throws {
        let known = ModelChoice(["model": "test", "inputModalities": ["text", "image"]])
        let text = ModelChoice(["model": "test", "inputModalities": ["text"]])
        let missing = ModelChoice(["model": "test"])
        guard known?.supportsImages == true, text?.supportsImages == false, missing?.supportsImages == false else {
            throw WorkbenchError("Incorrect Codex model input modalities.")
        }
        let mistral = ProviderCatalog.parse([["id": "test", "capabilities": ["vision": true]]], kind: .mistral)
        let router = ProviderCatalog.parse(
            [
                [
                    "id": "test/model:free", "supported_parameters": ["tools"],
                    "architecture": ["input_modalities": ["text", "image"]],
                    "pricing": ["prompt": "0", "completion": "0"],
                ]
            ], kind: .openRouter)
        guard mistral.first?.choice.supportsImages == true, router.first?.choice.supportsImages == true else {
            throw WorkbenchError("Discovered vision capability was lost.")
        }
        let malformed: RPCObject = [
            "input": [["type": "message", "role": "user", "content": [["type": "input_image", "file_id": "no-url"]]]]
        ]
        let model = ProviderModel.gemini("test", "Vision fixture")
        guard (try? GeminiRequest(malformed, model: model)) == nil,
            (try? ProviderChatRequest(malformed, model: model, kind: .openRouter)) == nil
        else { throw WorkbenchError("An unsupported image source was silently discarded.") }
    }

    @MainActor static func offline(desk: Workbench, folder: URL) async throws {
        // 11 x 9 solid blue. The upstream fixture checks dimensions and decoded RGB after adaptation.
        let png = Data(
            base64Encoded:
                "iVBORw0KGgoAAAANSUhEUgAAAAsAAAAJCAIAAABrBkF6AAAAEklEQVR4nGMwyduDHzGMqkBBALYUh1voBlYhAAAAAElFTkSuQmCC")!
        let url = folder.appendingPathComponent("vision fixture.png")
        try png.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        for kind in [ProviderKind.openAI, .kimiCode, .gemini, .openRouter, .anthropic] {
            guard let profile = desk.providers.profiles.first(where: { $0.kind == kind }) else {
                throw WorkbenchError("Missing test profile: " + kind.title)
            }
            if kind == .kimiCode { try desk.providers.save(profile, key: "sk-offline-kimi-only") }
            if kind == .gemini { try desk.providers.save(profile, key: "offline-synthetic-google") }
            guard let model = desk.models(for: profile).first(where: \.supportsImages) else {
                throw WorkbenchError("Missing image-capable test model: " + kind.title)
            }
            let session = desk.newConversation(in: folder)
            let route = ModelRoute(profileID: profile.id, modelID: model.id)
            desk.selectRoute(route, in: session)
            guard session.route == route else { throw WorkbenchError("Unavailable image test route: " + kind.title) }
            session.attachments = [try ContextAttachment.file(url)]
            session.draft = "UNICODEX_VISION_FIXTURE Inspect the supplied image."
            desk.send(in: session)
            let deadline = ContinuousClock.now + .seconds(20)
            while session.isActive {
                guard ContinuousClock.now < deadline else {
                    throw WorkbenchError("Image test timed out: " + kind.title)
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            guard session.finalStatus == .completed,
                session.entries.last(where: { $0.kind == .answer })?.text == "image verified"
            else {
                throw WorkbenchError("Image test failed for \(kind.title): \(session.error ?? "no verified response")")
            }
        }
        if let groq = desk.providers.profiles.first(where: { $0.kind == .groq }),
            let model = desk.models(for: groq).first(where: { !$0.supportsImages })
        {
            let textOnly = desk.newConversation(in: folder)
            desk.selectRoute(.init(profileID: groq.id, modelID: model.id), in: textOnly)
            textOnly.draft = "Image for another model"
            textOnly.attachments = [try ContextAttachment.file(url)]
            desk.send(in: textOnly)
            guard !textOnly.isActive, textOnly.attachments.count == 1, !textOnly.draft.isEmpty else {
                throw WorkbenchError("A text-only route submitted or discarded its image draft.")
            }
        } else {
            throw WorkbenchError("Missing text-only fixture route.")
        }
        print(
            "PASS: actual image pixels reached OpenAI/Kimi Responses, Gemini, OpenRouter Chat and Anthropic Messages via Codex"
        )
    }
}
