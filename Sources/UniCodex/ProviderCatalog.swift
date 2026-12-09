import Foundation

enum ProviderWireAPI: String, Codable, CaseIterable {
    case responses, chatCompletions
}

struct ProviderPreset {
    let title: String
    let endpoint: String
    let globalEndpoint: String?
    let model: ProviderModel

    init(
        _ title: String, _ endpoint: String, _ id: String, _ name: String, _ context: Int = 32_768,
        global: String? = nil, image: Bool = false, efforts: [String] = []
    ) {
        self.title = title
        self.endpoint = endpoint
        self.globalEndpoint = global
        self.model = .init(
            id: id, name: name, context: context, image: image, defaultEffort: "medium", efforts: efforts)
    }
}

extension ProviderKind {
    var hasRegions: Bool { self == .kimiCode || preset?.globalEndpoint != nil }
    var allowsCustomModels: Bool { self == .compatible || (preset != nil && self != .openRouter) }
    var supportsDiscovery: Bool {
        switch self {
        case .gemini, .anthropic, .xai, .mistral, .groq, .together, .fireworks, .cerebras, .nvidia,
            .qwen, .moonshot, .siliconFlow, .openRouter, .volcengine, .huggingFace:
            true
        default: false
        }
    }

    var preset: ProviderPreset? {
        switch self {
        case .baidu:
            .init(
                "Baidu Qianfan", "https://qianfan.baidubce.com/v2", "ernie-5.5-flash-preview",
                "ERNIE 5.5 Flash Preview", 128_000, efforts: ["low", "medium", "high"])
        case .hunyuan:
            .init(
                "Tencent Hunyuan", "https://tokenhub.tencentmaas.com/v1", "hy3", "Tencent Hy3", 262_144,
                global: "https://tokenhub-intl.tencentmaas.com/v1")
        case .stepfun:
            .init("StepFun", "https://api.stepfun.com/v1", "step-3.5-flash", "Step 3.5 Flash")
        case .anthropic:
            .init(
                "Anthropic", "https://api.anthropic.com/v1", "claude-sonnet-5-5", "Claude Sonnet 5.5", 200_000,
                image: true)
        case .xai:
            .init("xAI", "https://api.x.ai/v1", "grok-4.3", "Grok 4.3", 128_000, image: true)
        case .mistral:
            .init("Mistral AI", "https://api.mistral.ai/v1", "mistral-large-latest", "Mistral Large")
        case .groq:
            .init(
                "Groq", "https://api.groq.com/openai/v1", "openai/gpt-oss-120b", "GPT-OSS 120B", 131_072,
                efforts: ["low", "medium", "high"])
        case .cohere:
            .init("Cohere", "https://api.cohere.ai/compatibility/v1", "command-a-03-2025", "Command A", 256_000)
        case .together:
            .init("Together AI", "https://api.together.ai/v1", "openai/gpt-oss-120b", "GPT-OSS 120B", 131_072)
        case .fireworks:
            .init(
                "Fireworks AI", "https://api.fireworks.ai/inference/v1", "accounts/fireworks/models/gpt-oss-120b",
                "GPT-OSS 120B", 131_072)
        case .cerebras:
            .init("Cerebras", "https://api.cerebras.ai/v1", "gpt-oss-120b", "GPT-OSS 120B")
        case .perplexity:
            .init("Perplexity Agent API", "https://api.perplexity.ai/v1", "openai/gpt-6.2-sol", "GPT-6.2 Sol")
        case .nvidia:
            .init(
                "NVIDIA NIM", "https://integrate.api.nvidia.com/v1", "mistralai/mistral-large-4-1t-a52b",
                "Mistral Large 4", 128_000)
        case .qwen:
            .init(
                "Alibaba Cloud · Qwen", "https://dashscope.aliyuncs.com/compatible-mode/v1", "qwen-plus", "Qwen Plus",
                global: "https://dashscope-intl.aliyuncs.com/compatible-mode/v1")
        case .zai:
            .init(
                "Z.ai · GLM", "https://open.bigmodel.cn/api/paas/v4", "glm-4.7", "GLM-4.7",
                global: "https://api.z.ai/api/paas/v4")
        case .moonshot:
            .init(
                "Moonshot AI", "https://api.moonshot.cn/v1", "kimi-k2.5", "Kimi K2.5", 262_144,
                global: "https://api.moonshot.ai/v1", image: true)
        case .minimax:
            .init(
                "MiniMax", "https://api.minimax.cn/v1", "MiniMax-M3", "MiniMax M3", 512_000,
                global: "https://api.minimax.io/v1")
        case .siliconFlow:
            .init(
                "SiliconFlow", "https://api.siliconflow.cn/v1", "Qwen/Qwen3-32B", "Qwen3 32B",
                global: "https://api.siliconflow.com/v1")
        case .volcengine:
            .init(
                "Volcengine · Doubao", "https://ark.cn-beijing.volces.com/api/v3", "doubao-seed-2-1-pro-260915",
                "Doubao Seed 2.1 Pro")
        case .huggingFace:
            .init("Hugging Face", "https://router.huggingface.co/v1", "openai/gpt-oss-120b", "GPT-OSS 120B", 131_072)
        case .openRouter:
            .init(
                "OpenRouter Free", "https://openrouter.ai/api/v1", "openrouter/free", "Free Models Router", image: true)
        case .openAI, .gemini, .kimiCode, .deepSeek, .compatible: nil
        }
    }
}

enum ProviderCatalog {
    static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 256
            && id.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
    }

    static func isFreeRoute(_ id: String) -> Bool { id == "openrouter/free" || id.hasSuffix(":free") }

    static func models(for profile: ProviderProfile, key: String) async throws -> [ProviderModel] {
        if profile.kind == .gemini {
            let ids = Set(try await GeminiAPI.availableModelIDs(using: key))
            return profile.kind.builtInModels.filter { ids.contains($0.id) }
        }
        guard profile.kind.supportsDiscovery, let url = URL(string: profile.endpoint) else {
            throw WorkbenchError(UIStrings.current.text("error.profile_models_required"))
        }
        let client = GeminiAPI.session(timeout: 15)
        defer { client.invalidateAndCancel() }
        var request = URLRequest(url: url.appendingPathComponent("models"))
        if profile.kind == .anthropic {
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        } else if !key.isEmpty {
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        }
        let (bytes, response) = try await client.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 502
        guard status == 200 else { throw WorkbenchError("\(profile.kind.title) · HTTP \(status)") }
        let object = try JSONSerialization.jsonObject(with: bytes)
        // The Together API returns the list directly; most vendors wrap it in data.
        guard let entries = (object as? RPCObject)?["data"] as? [RPCObject] ?? object as? [RPCObject] else {
            throw WorkbenchError(UIStrings.current.text("error.profile_models_required"))
        }
        let result = parse(entries, kind: profile.kind)
        guard !result.isEmpty else { throw WorkbenchError(UIStrings.current.text("error.profile_models_required")) }
        return result
    }

    static func parse(_ entries: [RPCObject], kind: ProviderKind) -> [ProviderModel] {
        var seen = Set<String>()
        let models: [ProviderModel] = entries.compactMap { entry in
            guard let id = entry["id"] as? String, validID(id), !seen.contains(id) else { return nil }
            if kind == .openRouter {
                guard isFreeRoute(id), let pricing = entry["pricing"] as? RPCObject,
                    zeroPrice(pricing["prompt"]), zeroPrice(pricing["completion"]),
                    pricing.values.allSatisfy(zeroPrice),
                    id == "openrouter/free" || (entry["supported_parameters"] as? [String])?.contains("tools") == true
                else { return nil }
            }
            if let type = entry["type"] as? String,
                ["embedding", "rerank", "audio", "image", "moderation"].contains(type)
            {
                return nil
            }
            let capabilities = entry["capabilities"] as? RPCObject
            if capabilities?["completion_chat"] as? Bool == false || capabilities?["function_calling"] as? Bool == false
            {
                return nil
            }
            if let providers = entry["providers"] as? [RPCObject], !providers.isEmpty,
                providers.allSatisfy({ $0["supports_tools"] as? Bool == false })
            {
                return nil
            }
            if [
                "embed", "rerank", "tts", "whisper", "moderation", "transcri", "guard", "safety", "detector",
                "stable-diffusion",
            ]
            .contains(where: id.lowercased().contains) {
                return nil
            }
            seen.insert(id)
            let architecture = entry["architecture"] as? RPCObject
            let inputs = (architecture?["input_modalities"] ?? entry["input_modalities"]) as? [String]
            let vision = inputs?.contains("image") ?? (capabilities?["vision"] as? Bool)
            if var model = kind.builtInModels.first(where: { $0.id == id }) {
                if let vision { model.image = vision }
                return model
            }
            // The Claude Messages catalog supports vision even when its models list omits modalities.
            let image = vision ?? (kind == .anthropic)
            let context =
                entry["context_length"] as? Int ?? entry["max_model_len"] as? Int ?? entry["context_window"] as? Int
                ?? 32_768
            let name = entry["display_name"] as? String ?? entry["name"] as? String ?? id
            let reasoning = kind == .huggingFace ? entry["reasoning"] as? RPCObject : nil
            let advertised = reasoning?["supported_efforts"] as? [String] ?? []
            let efforts = ["none", "minimal", "low", "medium", "high", "xhigh", "max"].filter(advertised.contains)
            let preferred = reasoning?["default_effort"] as? String ?? "medium"
            return .init(
                id: id, name: name, context: min(max(context, 1024), 16_777_216), image: image,
                defaultEffort: efforts.contains(preferred) ? preferred : efforts.first ?? "", efforts: efforts)
        }
        return models.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func zeroPrice(_ value: Any?) -> Bool {
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return false }
        let raw = (value as? String) ?? (value as? NSNumber)?.stringValue ?? ""
        // Decimal(string:) accepts trailing junk; require a complete price token.
        guard raw.range(of: #"^[+]?0+(\.0+)?([eE][+-]?[0-9]+)?$"#, options: .regularExpression) != nil else {
            return false
        }
        return true
    }
}
