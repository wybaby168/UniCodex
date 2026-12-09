import Foundation

enum HostedAPI: String, Codable, CaseIterable {
    case azure, bedrock, vertex, cloudflare

    var title: String {
        switch self {
        case .azure: "Azure OpenAI"
        case .bedrock: "Amazon Bedrock"
        case .cloudflare: "Cloudflare Workers AI"
        case .vertex: "Google Vertex AI"
        }
    }

    var asset: String {
        switch self {
        case .azure: "ProviderAzure"
        case .bedrock: "ProviderBedrock"
        case .cloudflare: "ProviderCloudflare"
        case .vertex: "ProviderVertex"
        }
    }

    var example: String {
        switch self {
        case .azure: "https://RESOURCE.openai.azure.com/openai/v1"
        case .bedrock: "https://bedrock-runtime.us-east-1.amazonaws.com/openai/v1"
        case .cloudflare: "https://api.cloudflare.com/client/v4/accounts/ACCOUNT/ai/v1"
        case .vertex: "https://aiplatform.googleapis.com/v1/projects/PROJECT/locations/global/endpoints/openapi"
        }
    }

    func accepts(_ parts: URLComponents) -> Bool {
        guard let host = parts.host?.lowercased(), parts.port == nil || parts.port == 443 else { return false }
        switch self {
        case .azure:
            return host.hasSuffix(".openai.azure.com") || host.hasSuffix(".services.ai.azure.com")
        case .bedrock:
            let labels = host.split(separator: ".")
            return labels.count == 4
                && ((labels.first == "bedrock-runtime" && host.hasSuffix(".amazonaws.com"))
                    || (labels.first == "bedrock-mantle" && host.hasSuffix(".api.aws")))
        case .cloudflare:
            return host == "api.cloudflare.com"
        case .vertex:
            return host == "aiplatform.googleapis.com"
                || (host.hasSuffix("-aiplatform.googleapis.com") && host.split(separator: ".").count == 3)
        }
    }
}
