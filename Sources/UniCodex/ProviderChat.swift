import Foundation

/// Translates Codex Responses items to the provider's Chat Completions protocol.
/// Every request carries the complete applicable history, including tool calls and results.
struct ProviderChatRequest {
    let model: ProviderModel
    let tools: ProviderTools
    let payload: RPCObject

    init(_ request: RPCObject, model: ProviderModel, kind: ProviderKind) throws {
        self.model = model
        self.tools = ProviderTools(request)
        var history = ChatHistory()
        if let instructions = request["instructions"] as? String, !instructions.isEmpty {
            history.instructions.append(instructions)
        }
        if let text = request["input"] as? String {
            history.messages.append(["role": "user", "content": text])
        }
        for item in request["input"] as? [RPCObject] ?? [] { try history.append(item) }
        history.flushAssistant()
        if !history.instructions.isEmpty {
            history.messages.insert(
                ["role": "system", "content": history.instructions.joined(separator: "\n\n")], at: 0)
        }
        guard !history.messages.isEmpty else { throw WorkbenchError("Empty chat request") }
        var body: RPCObject = ["model": model.id, "messages": history.messages, "stream": true]
        if !tools.declarations.isEmpty {
            body["tools"] = tools.declarations.map { ["type": "function", "function": $0] as RPCObject }
            if let choice = request["tool_choice"] as? String, ["auto", "none", "required"].contains(choice) {
                body["tool_choice"] = choice
            } else if let choice = request["tool_choice"] as? RPCObject,
                let name = choice["name"] as? String,
                let function = tools.functions.values.first(where: {
                    $0.name == name && $0.namespace == choice["namespace"] as? String
                })
            {
                body["tool_choice"] = ["type": "function", "function": ["name": function.wireName]] as RPCObject
            }
        }
        if let limit = request["max_output_tokens"] as? Int, limit > 0 { body["max_tokens"] = limit }
        if let reasoning = request["reasoning"] as? RPCObject, let effort = reasoning["effort"] as? String,
            model.efforts.contains(effort)
        {
            body["reasoning_effort"] = effort
        }
        if kind == .minimax { body["reasoning_split"] = true }
        if kind == .openRouter {
            guard ProviderCatalog.isFreeRoute(model.id) else {
                throw WorkbenchError("OpenRouter Free requires a free model.")
            }
            // Require matching feature support, and prevent any priced routing or fallback.
            body["provider"] =
                ["require_parameters": true, "max_price": ["prompt": 0, "completion": 0, "request": 0]] as RPCObject
        }
        self.payload = body
    }

    static func text(_ value: Any) -> String {
        if let text = value as? String { return text }
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed) else {
            return ""
        }
        return String(decoding: data, as: UTF8.self)
    }

    private struct ChatHistory {
        var instructions: [String] = []
        var messages: [RPCObject] = []
        var assistantText = ""
        var calls: [RPCObject] = []
        var seen = Set<String>()
        var reasoning = ""

        mutating func flushAssistant() {
            if !assistantText.isEmpty || !calls.isEmpty {
                var message: RPCObject = ["role": "assistant", "content": assistantText]
                if !calls.isEmpty { message["tool_calls"] = calls }
                if !reasoning.isEmpty { message["reasoning_content"] = reasoning }
                messages.append(message)
            }
            assistantText = ""
            calls.removeAll(keepingCapacity: true)
            reasoning = ""
        }

        mutating func append(_ item: RPCObject) throws {
            let type = item["type"] as? String
            switch type {
            case "reasoning":
                if let value = item["encrypted_content"] as? String,
                    value.hasPrefix(ProviderChatResponse.historyPrefix),
                    let data = Data(base64Encoded: String(value.dropFirst(ProviderChatResponse.historyPrefix.count))),
                    let text = String(data: data, encoding: .utf8)
                {
                    reasoning = text
                }
            case "message", nil:
                let role = item["role"] as? String ?? "user"
                var parts: [RPCObject] = []
                if let content = item["content"] as? String {
                    parts.append(["type": "text", "text": content])
                }
                for part in item["content"] as? [RPCObject] ?? [] {
                    if let text = part["text"] as? String {
                        parts.append(["type": "text", "text": text])
                    } else if let image = part["image_url"] as? String {
                        var imageURL = ["url": image]
                        if let detail = part["detail"] as? String, ["auto", "low", "high"].contains(detail) {
                            imageURL["detail"] = detail
                        }
                        parts.append(["type": "image_url", "image_url": imageURL])
                    } else if part["type"] as? String == "input_image" {
                        throw WorkbenchError(UIStrings.current.text("context.unsupported_image_source"))
                    }
                }
                guard !parts.isEmpty else { return }
                let text = parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
                if role == "assistant" {
                    assistantText += text
                } else if role == "developer" || role == "system" {
                    instructions.append(text)
                } else {
                    flushAssistant()
                    let content: Any =
                        parts.contains { $0["type"] as? String == "image_url" } ? parts as Any : text as Any
                    messages.append(["role": "user", "content": content])
                }
            case "custom_tool_call", "function_call":
                guard let id = item["call_id"] as? String, let name = item["name"] as? String else { return }
                let custom = type == "custom_tool_call"
                let function = ProviderFunction(name: name, namespace: item["namespace"] as? String, custom: custom)
                let args =
                    custom
                    ? ProviderChatRequest.text(["input": item["input"] as? String ?? ""])
                    : item["arguments"] as? String ?? "{}"
                calls.append([
                    "id": id, "type": "function", "function": ["name": function.wireName, "arguments": args],
                ])
                seen.insert(id)
            case "function_call_output", "custom_tool_call_output":
                flushAssistant()
                let output = ProviderChatRequest.text(item["output"] ?? "")
                if let id = item["call_id"] as? String, seen.contains(id) {
                    messages.append(["role": "tool", "tool_call_id": id, "content": output])
                } else {
                    messages.append(["role": "user", "content": "Previous tool output:\n" + output])
                }
            default: break
            }
        }
    }
}

struct ProviderChatResponse {
    static let historyPrefix = "workbench_chat_reasoning:"
    private struct Call {
        var id = ""
        var name = ""
        var arguments = ""
    }
    private let tools: ProviderTools
    private var stream: ProviderResponseStream
    private var calls: [Int: Call] = [:]
    private var reasoning = ""
    private var endReason: String?

    init(_ request: ProviderChatRequest) {
        self.tools = request.tools
        self.stream = ProviderResponseStream(request.model)
    }

    mutating func begin() throws -> Data { try stream.begin() }
    mutating func fail(_ message: String) -> Data { stream.fail(message) }

    mutating func consume(_ chunk: RPCObject) throws -> Data {
        if let error = chunk["error"] as? RPCObject {
            throw WorkbenchError(error["message"] as? String ?? "Provider stream error")
        }
        if let usage = chunk["usage"] as? RPCObject {
            let input = usage["prompt_tokens"] as? Int ?? 0
            let output = usage["completion_tokens"] as? Int ?? 0
            let inputDetails = usage["prompt_tokens_details"] as? RPCObject
            let outputDetails = usage["completion_tokens_details"] as? RPCObject
            stream.usage = [
                "input_tokens": input, "output_tokens": output,
                "total_tokens": usage["total_tokens"] as? Int ?? input + output,
                "input_tokens_details": ["cached_tokens": inputDetails?["cached_tokens"] as? Int ?? 0],
                "output_tokens_details": ["reasoning_tokens": outputDetails?["reasoning_tokens"] as? Int ?? 0],
            ]
        }
        guard let choice = (chunk["choices"] as? [RPCObject])?.first else { return Data() }
        endReason = choice["finish_reason"] as? String ?? endReason
        let delta = choice["delta"] as? RPCObject ?? [:]
        if let text = delta["content"] as? String, !text.isEmpty { try stream.appendText(text, kind: .message) }
        if let text = delta["reasoning_content"] as? String { reasoning.append(text) }
        for update in delta["tool_calls"] as? [RPCObject] ?? [] {
            let index = update["index"] as? Int ?? 0
            guard (0..<256).contains(index) else { throw WorkbenchError("Invalid tool call index") }
            if let id = update["id"] as? String, !id.isEmpty { calls[index, default: Call()].id = id }
            if let function = update["function"] as? RPCObject {
                if let name = function["name"] as? String { calls[index, default: Call()].name.append(name) }
                if let args = function["arguments"] as? String { calls[index, default: Call()].arguments.append(args) }
            }
        }
        return stream.drain()
    }

    mutating func finish() throws -> Data {
        guard let endReason else { throw WorkbenchError("Provider stream ended before the completion event") }
        if endReason == "length" { return try stream.finish(incomplete: true) }
        guard ["stop", "tool_calls", "function_call", "eos", "COMPLETE"].contains(endReason) else {
            throw WorkbenchError("Provider ended the response (\(endReason))")
        }
        if (endReason == "tool_calls" || endReason == "function_call") && calls.isEmpty {
            throw WorkbenchError("Missing streamed tool call")
        }
        if !calls.isEmpty {
            try stream.endText()
            if !reasoning.isEmpty {
                try stream.completeItem([
                    "type": "reasoning", "id": stream.itemID("rs"), "summary": [RPCObject](),
                    "encrypted_content": Self.historyPrefix + Data(reasoning.utf8).base64EncodedString(),
                ])
            }
        }
        for index in calls.keys.sorted() {
            guard let call = calls[index], let function = tools.functions[call.name], !call.id.isEmpty else {
                throw WorkbenchError("Provider returned an unknown or incomplete tool call")
            }
            var item: RPCObject = [
                "type": function.custom ? "custom_tool_call" : "function_call",
                "name": function.name, "id": stream.itemID("fc"), "call_id": call.id, "status": "completed",
            ]
            item["namespace"] = function.namespace
            let arguments = call.arguments.isEmpty ? "{}" : call.arguments
            guard let parsed = try JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? RPCObject else {
                throw WorkbenchError("Provider returned invalid tool arguments")
            }
            if function.custom {
                guard let input = parsed["input"] as? String else { throw WorkbenchError("Missing tool input") }
                item["input"] = input
            } else {
                item["arguments"] = arguments
            }
            try stream.completeItem(item)
        }
        return try stream.finish()
    }
}
