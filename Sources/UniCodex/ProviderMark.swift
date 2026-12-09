import SwiftUI

struct ProviderMark: View {
    let kind: ProviderKind
    var hosted: HostedAPI?
    var size: CGFloat = 15

    var body: some View {
        Group {
            if let asset = hosted?.asset ?? Self.asset(for: kind) {
                Image(asset)
                    .renderingMode(.original)
                    .resizable()
                    .scaledToFit()
            } else {
                Image(systemName: "link").font(.system(size: size, weight: .medium))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    static func menuImage(for profile: ProviderProfile) -> Image {
        if let name = profile.hostedService?.asset ?? asset(for: profile.kind) {
            return Image(name).renderingMode(.original)
        }
        return Image(systemName: "link")
    }

    private static func asset(for kind: ProviderKind) -> String? {
        switch kind {
        case .openAI: "ProviderOpenAI"
        case .deepSeek: "ProviderDeepSeek"
        case .kimiCode: "ProviderKimi"
        case .gemini: "ProviderGemini"
        case .anthropic: "ProviderAnthropic"
        case .xai: "ProviderXAI"
        case .mistral: "ProviderMistral"
        case .groq: "ProviderGroq"
        case .cohere: "ProviderCohere"
        case .together: "ProviderTogether"
        case .fireworks: "ProviderFireworks"
        case .cerebras: "ProviderCerebras"
        case .perplexity: "ProviderPerplexity"
        case .nvidia: "ProviderNvidia"
        case .qwen: "ProviderQwen"
        case .zai: "ProviderZAI"
        case .moonshot: "ProviderMoonshot"
        case .minimax: "ProviderMiniMax"
        case .siliconFlow: "ProviderSiliconFlow"
        case .openRouter: "ProviderOpenRouter"
        case .volcengine: "ProviderVolcengine"
        case .huggingFace: "ProviderHuggingFace"
        case .baidu: "ProviderBaidu"
        case .hunyuan: "ProviderHunyuan"
        case .stepfun: "ProviderStepFun"
        case .compatible: nil
        }
    }
}
