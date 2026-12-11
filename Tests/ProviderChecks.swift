import Foundation

enum ProviderChecks {
    static func catalog() throws {
        try ProviderVisionChecks.metadata()
        try modelSearch()
        for service in HostedAPI.allCases {
            var profile = ProviderProfile(name: service.title, kind: .compatible)
            profile.hostedService = service
            profile.customWireAPI = .chatCompletions
            profile.customURL = service.example
            profile.customModels = ["test-deployment"]
            let saved = try profile.validated()
            guard saved.usesChatCompletions && saved.defaultModel == "test-deployment" else {
                throw WorkbenchError("Cloud profile lost its deployment or protocol.")
            }
            profile.customURL = "https://example.org/tenant"
            guard (try? profile.validated()) == nil else { throw WorkbenchError("Unexpected cloud endpoint.") }
        }
        let zero: RPCObject = ["prompt": "0", "completion": "0.000", "request": "0e-10"]
        func model(_ id: String, _ prices: RPCObject, tools: Bool = true) -> RPCObject {
            ["id": id, "pricing": prices, "supported_parameters": tools ? ["tools"] : []]
        }
        let entries: [RPCObject] = [
            model("openrouter/free", zero, tools: false), model("fixture/chat:free", zero),
            model("fixture/chat:free", zero), model("fixture/paid", zero),
            model("fixture/input:free", ["prompt": "0.00001", "completion": "0"]),
            model("fixture/output:free", ["prompt": "0", "completion": "0.01"]),
            model("fixture/request:free", ["prompt": "0", "completion": "0", "request": "0.01"]),
            model("fixture/unknown:free", ["prompt": "0"]), model("fixture/no-tools:free", zero, tools: false),
            model("fixture/malformed:free", ["prompt": "0 USD", "completion": "0"]),
        ]
        let freeIDs = ProviderCatalog.parse(entries, kind: .openRouter).map(\.id)
        guard freeIDs.count == 2, Set(freeIDs) == ["openrouter/free", "fixture/chat:free"] else {
            throw WorkbenchError("Free discovery returned a paid, duplicate, unsupported, or unpriced model.")
        }
        for kind in ProviderKind.allCases where kind.preset != nil {
            let profile = try ProviderProfile(name: kind.title, kind: kind).validated()
            guard URL(string: profile.endpoint)?.scheme == "https", !profile.defaultModel.isEmpty,
                profile.definitions.contains(where: { $0.id == profile.defaultModel })
            else { throw WorkbenchError("Invalid provider preset: " + kind.rawValue) }
            if profile.usesChatCompletions, let model = profile.definitions.first {
                let request = try ProviderChatRequest(
                    ["instructions": "fixture", "input": "Hello"], model: model, kind: kind)
                guard request.payload["model"] as? String == model.id, request.payload["stream"] as? Bool == true,
                    (request.payload["messages"] as? [RPCObject])?.last?["role"] as? String == "user"
                else { throw WorkbenchError("Incorrect outbound request: " + kind.rawValue) }
            }
        }
        let paid = ProviderModel(id: "provider/paid", name: "paid", context: 4096)
        guard (try? ProviderChatRequest(["input": "Hello"], model: paid, kind: .openRouter)) == nil else {
            throw WorkbenchError("Free router emitted a paid inference request.")
        }
        for host in HostedAPI.allCases {
            var custom = ProviderProfile(name: host.title, kind: .compatible)
            custom.hostedService = host
            custom.customModels = ["my-deployment"]
            custom.customURL = host.example
            _ = try custom.validated()
            custom.customURL = "https://unrelated.example/v1"
            guard (try? custom.validated()) == nil else {
                throw WorkbenchError("Invalid hosted endpoint was accepted.")
            }
        }
        let saved = Data(
            #"{"id":"legacy-profile","name":"Legacy","kind":"compatible","region":"china","customURL":"https://example.com/v1","customModels":["test"],"defaultModel":"test"}"#
                .utf8)
        let legacy = try JSONDecoder().decode(ProviderProfile.self, from: saved)
        guard !legacy.usesChatCompletions else { throw WorkbenchError("Existing profile changed wire protocol.") }
    }

    private static func modelSearch() throws {
        let primary = ProviderProfile(id: "main", name: "工作区", kind: .openAI)
        let team = ProviderProfile(id: "team", name: "研发团队", kind: .openAI)
        let router = ProviderProfile(id: "router", name: "Router", kind: .openRouter)
        let qwen = ProviderProfile(id: "qwen", name: "千问", kind: .qwen)
        func model(_ id: String, _ name: String) -> ModelChoice {
            ModelChoice(id: id, name: name, defaultEffort: nil, efforts: [])
        }
        let sol = model("gpt-6.2-sol", "GPT 6.2 Sol")
        let index = ModelSearchIndex(profiles: [
            (router, [model("openrouter/free", "Free Models Router"), model("foo/gpt-6.2-sol:free", "Sol Free")]),
            (primary, [sol]), (team, [sol]), (qwen, [model("qwen-plus", "Qwen Plus")]),
        ])
        func routes(_ query: String) -> [String] {
            index.matches(query).map { $0.id.profileID + "/" + $0.id.modelID }
        }
        let direct = ["main/gpt-6.2-sol", "team/gpt-6.2-sol"]
        guard Array(routes("ＧＰＴ６２soL").prefix(2)) == direct,
            Array(routes("GPT 6.2 Sol").prefix(2)) == direct,
            Set(routes("g62s")) == Set(direct + ["router/foo/gpt-6.2-sol:free"]),
            routes("yanfatuandui g62s") == [direct[1]], routes("yftd sol") == [direct[1]],
            routes("tongyiqianwen plus") == ["qwen/qwen-plus"], routes("tyqw") == ["qwen/qwen-plus"],
            routes("openrouter/free").first == "router/openrouter/free", routes("…").isEmpty,
            routes("absentmodel").isEmpty, routes("    ").count == 5
        else { throw WorkbenchError("Model search lost ranking, a route, a provider alias, or a pinyin match.") }
    }

    @MainActor
    static func refreshCatalogs(paths: EnginePaths, base: String) async throws {
        var isolated = EnginePaths(
            codexHome: paths.codexHome.deletingLastPathComponent().appendingPathComponent("catalog-engine"),
            credentialFile: paths.credentialFile, binary: paths.binary, endpoint: paths.endpoint)
        isolated.providerTestEndpoints[.deepSeek] = base + "/catalog/deepseek"
        isolated.providerTestEndpoints[.gemini] = base + "/catalog/google"
        let suite = "local.unicodex.catalog-refresh." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let keys = FixtureKeys()
        let desk = Workbench(paths: isolated, defaults: defaults, profileKeys: keys)
        defer { desk.close() }
        let deepSeek = desk.providers.profile(ProviderKind.deepSeek.builtInProfileID!)!
        var gemini = desk.providers.profile(ProviderKind.gemini.builtInProfileID!)!
        gemini.verifiedModelIDs = ["gemini-3.8-flash"]
        try desk.providers.save(deepSeek, key: "fixture-catalog-deepseek")
        try desk.providers.save(gemini, key: "fixture-catalog-gemini")
        await desk.refreshModelCatalogs()
        await desk.refreshModelCatalogs()
        guard let refreshed = desk.providers.profile(deepSeek.id),
            refreshed.definitions.map(\.id) == ["deepseek-catalog-1"],
            refreshed.definitions.first?.context == 131_072,
            refreshed.definitions.first?.efforts == ["low", "max"],
            refreshed.definitions.first?.image == true,
            let google = desk.providers.profile(gemini.id),
            Set(google.definitions.map(\.id)) == ["gemini-3.8-flash", "gemini-next-catalog-preview"]
        else { throw WorkbenchError("Live catalog omitted new models or provider capabilities.") }

        let draft = desk.selected
        desk.selectRoute(.init(profileID: deepSeek.id, modelID: "deepseek-catalog-1"), in: draft)
        draft.draft = "Preserve this draft and its selected model"
        async let first = desk.refreshCatalog(for: refreshed, key: "")
        async let second = desk.refreshCatalog(for: refreshed, key: "")
        let responses = try await (first, second)
        guard responses.0.map(\.id) == ["deepseek-catalog-2"], responses.0 == responses.1,
            draft.modelID == "deepseek-catalog-1",
            desk.model(for: draft) == nil
        else { throw WorkbenchError("Catalog refresh changed an existing session or was not coalesced.") }
        do {
            _ = try await desk.refreshCatalog(for: refreshed, key: "")
            throw WorkbenchError("Expected HTTP 503 from the model catalog.")
        } catch let error as WorkbenchError where error.localizedDescription.contains("503") {}

        try desk.providers.save(refreshed, key: nil)
        let restored = ProviderConfiguration(defaults: defaults, keys: keys)
        guard let catalog = restored.profile(deepSeek.id), catalog.catalogUpdatedAt != nil,
            catalog.definitions.map(\.id) == ["deepseek-catalog-2"]
        else { throw WorkbenchError("A failed refresh or an older preferences draft erased the last valid catalog.") }
        print("PASS: provider URL refresh, pagination, capability updates, coalescing and offline persistence")
    }

    @MainActor
    static func offline(desk: Workbench, folder: URL) async throws {
        let session = desk.newConversation(in: folder)
        for kind in [ProviderKind.openRouter, .groq, .anthropic] {
            let profile =
                desk.providers.profiles.first { $0.kind == kind }
                ?? ProviderProfile(name: kind.title, kind: kind)
            try desk.providers.save(profile, key: "fixture-" + kind.rawValue)
            let modelID = kind.builtInModels[0].id
            desk.selectRoute(.init(profileID: profile.id, modelID: modelID), in: session)
            guard session.route == ModelRoute(profileID: profile.id, modelID: modelID) else {
                throw WorkbenchError("Could not select " + kind.rawValue)
            }
            try await reply(
                in: session, desk: desk, prompt: "OFFLINE_CHAT_" + kind.rawValue,
                expected: "verified " + kind.rawValue, timeout: 15)
        }
        print(
            "PASS: free-only catalog and Chat Completions / Anthropic Messages tool streams, key isolation, cross-provider continuation"
        )
        try await ProviderVisionChecks.offline(desk: desk, folder: folder)
    }

    @MainActor
    static func live(directory: String, catalog: String) async throws {
        let bytes = FileHandle.standardInput.readDataToEndOfFile()
        let key = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw WorkbenchError("OpenRouter key required on standard input.") }
        let scratch = URL(fileURLWithPath: directory, isDirectory: true)
        let paths = EnginePaths(
            codexHome: scratch.appendingPathComponent("engine", isDirectory: true),
            credentialFile: scratch.appendingPathComponent("no-openai-credentials"),
            binary: ProcessInfo.processInfo.environment["WORKBENCH_TEST_CODEX_BINARY"].map(URL.init(fileURLWithPath:))
                ?? EnginePaths.local.binary,
            endpoint: "http://127.0.0.1:1", modelCatalog: URL(fileURLWithPath: catalog))
        let suite = "local.unicodex.test.free." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let desk = Workbench(paths: paths, defaults: defaults, profileKeys: FixtureKeys())
        defer { desk.close() }
        guard var profile = desk.providers.profiles.first(where: { $0.kind == .openRouter }),
            profile.endpoint == "https://openrouter.ai/api/v1"
        else {
            throw WorkbenchError("Missing first-party OpenRouter endpoint.")
        }
        profile.discoveredModels = try await ProviderCatalog.models(for: profile, key: key)
        try desk.providers.save(profile, key: key)
        desk.providers.setDefault(profile.id)
        desk.connect()
        let readyBy = ContinuousClock.now + .seconds(15)
        while desk.connection != .ready {
            if let error = desk.connectionError { throw WorkbenchError(error) }
            guard ContinuousClock.now < readyBy else { throw WorkbenchError("Local engine startup timed out.") }
            try await Task.sleep(for: .milliseconds(50))
        }
        let session = desk.newConversation(in: paths.workspace)
        guard session.route == ModelRoute(profileID: profile.id, modelID: "openrouter/free") else {
            throw WorkbenchError("Live smoke requires the free OpenRouter route.")
        }
        desk.selectPermissionMode(.readOnly, in: session)
        let nonce = UUID().uuidString
        try Data(nonce.utf8).write(to: paths.workspace.appendingPathComponent("fixture.txt"))
        try await reply(
            in: session, desk: desk,
            prompt: "Use the shell to read fixture.txt. Reply with the exact file contents only.",
            expected: nonce, timeout: 110)
        print(
            "PASS: real Codex engine and openrouter/free returned the hidden nonce from a file. "
                + "Discovered \(profile.definitions.count) free tool-capable routes.")
    }

    @MainActor
    private static func reply(
        in session: WorkbenchSession, desk: Workbench, prompt: String, expected: String,
        timeout: Int
    ) async throws {
        session.draft = prompt
        desk.send(in: session)
        let deadline = ContinuousClock.now + .seconds(timeout)
        while session.isActive {
            guard ContinuousClock.now < deadline else { throw WorkbenchError("Timed out waiting for provider reply.") }
            try await Task.sleep(for: .milliseconds(40))
        }
        guard session.finalStatus == .completed,
            session.entries.last(where: { $0.kind == .answer })?.text.trimmingCharacters(in: .whitespacesAndNewlines)
                == expected
        else {
            throw WorkbenchError(
                "Provider did not return the expected answer: "
                    + (session.error ?? session.finalStatus?.rawValue ?? "unknown"))
        }
    }
}
