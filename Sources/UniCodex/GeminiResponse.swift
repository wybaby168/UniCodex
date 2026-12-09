import Foundation

struct GeminiResponse {
    static let textSignaturePrefix = "workbench_gemini_text:"
    private let request: GeminiRequest
    private var stream: ProviderResponseStream
    private var finishReason: String?

    init(_ request: GeminiRequest) {
        self.request = request
        self.stream = ProviderResponseStream(request.model)
    }

    mutating func begin() throws -> Data { try stream.begin() }

    mutating func fail(_ error: String) -> Data { stream.fail(error) }

    mutating func finish() throws -> Data {
        switch finishReason {
        case "STOP": return try stream.finish()
        case "MAX_TOKENS": return try stream.finish(incomplete: true)
        case nil: throw WorkbenchError("Gemini 的回复流提前断开了。")
        default: throw WorkbenchError("Google 结束了此次 Gemini 回复（\(finishReason ?? "")）。")
        }
    }

    mutating func consume(_ chunk: RPCObject) throws -> Data {
        if let feedback = chunk["promptFeedback"] as? RPCObject, feedback["blockReason"] != nil {
            throw WorkbenchError("Google 拦截了此次 Gemini 请求。")
        }
        if let metadata = chunk["usageMetadata"] as? RPCObject {
            let input = metadata["promptTokenCount"] as? Int ?? 0
            let thinking = metadata["thoughtsTokenCount"] as? Int ?? 0
            let output = (metadata["candidatesTokenCount"] as? Int ?? 0) + thinking
            stream.usage = [
                "input_tokens": input, "output_tokens": output,
                "total_tokens": metadata["totalTokenCount"] as? Int ?? input + output,
                "input_tokens_details": ["cached_tokens": metadata["cachedContentTokenCount"] as? Int ?? 0],
                "output_tokens_details": ["reasoning_tokens": thinking],
            ]
        }
        guard let candidate = (chunk["candidates"] as? [RPCObject])?.first else { return Data() }
        finishReason = candidate["finishReason"] as? String ?? finishReason
        let content = candidate["content"] as? RPCObject
        for part in content?["parts"] as? [RPCObject] ?? [] {
            let signature = part["thoughtSignature"] as? String
            if let call = part["functionCall"] as? RPCObject {
                try stream.endText()
                try functionCall(call, signature: signature)
            } else {
                let isSummary = part["thought"] as? Bool == true
                if let text = part["text"] as? String, !text.isEmpty {
                    try stream.appendText(text, kind: isSummary ? .summary : .message)
                }
                if let signature, !isSummary {
                    try stream.endText()
                    try stream.completeItem([
                        "type": "reasoning", "id": stream.itemID("rs"), "summary": [RPCObject](),
                        "encrypted_content": Self.textSignaturePrefix + signature,
                    ])
                }
            }
        }
        return stream.drain()
    }

    private mutating func functionCall(_ call: RPCObject, signature: String?) throws {
        guard let name = call["name"] as? String, let function = request.functions[name] else {
            throw WorkbenchError("Gemini 请求了当前任务中不可用的工具。")
        }
        let metadata = GeminiCall(providerID: call["id"] as? String, signature: signature)
        let args = call["args"] as? RPCObject ?? [:]
        var item: RPCObject = [
            "id": stream.itemID("fc"), "name": function.name, "call_id": metadata.encodedID(),
            "type": function.custom ? "custom_tool_call" : "function_call", "status": "completed",
        ]
        item["namespace"] = function.namespace
        if function.custom {
            guard let input = args["input"] as? String else {
                throw WorkbenchError("Gemini 返回的工具调用缺少输入。")
            }
            item["input"] = input
        } else {
            let data = try JSONSerialization.data(withJSONObject: args, options: .sortedKeys)
            item["arguments"] = String(decoding: data, as: UTF8.self)
        }
        try stream.completeItem(item)
    }

}
