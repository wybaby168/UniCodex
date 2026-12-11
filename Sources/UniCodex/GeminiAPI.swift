import Foundation

enum GeminiAPI {
    static let baseURL = URL(string: "https://generativelanguage.googleapis.com/v1beta")!

    static func request(at url: URL, key: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        return request
    }

    static func session(timeout: TimeInterval, resourceTimeout: TimeInterval = 300) -> URLSession {
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = timeout
        settings.timeoutIntervalForResource = max(timeout, resourceTimeout)
        return URLSession(configuration: settings, delegate: DirectRequests(), delegateQueue: nil)
    }

    static func message(for status: Int) -> String {
        switch status {
        case 400: "Google 拒绝了请求（400）。请检查模型、API Key 和地区设置。"
        case 401, 403: "Google API Key 验证失败或缺少权限（\(status)）。"
        case 404: "Google 未提供此模型（404）。请在顶部选择其他 Gemini 模型。"
        case 429: "Gemini 达到了请求频率或项目额度限制（429）。"
        default: "Gemini 请求失败（\(status)）。"
        }
    }

    private final class DirectRequests: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}
