import Foundation

/// Native Claude Messages with streamed text, tool-use blocks, and tool results.
enum AnthropicMessages {
    static func payload(_ request: ProviderChatRequest) throws -> RPCObject {
        var system = ""
        var messages: [RPCObject] = []
        for message in request.payload["messages"] as? [RPCObject] ?? [] {
            let role = message["role"] as? String ?? "user"
            if role == "system" {
                system += message["content"] as? String ?? ""
                continue
            }
            var blocks: [RPCObject] = []
            if role == "tool" {
                guard let id = message["tool_call_id"] as? String else { throw WorkbenchError("Missing tool ID") }
                blocks.append(["type": "tool_result", "tool_use_id": id, "content": message["content"] ?? ""])
            } else {
                if let text = message["content"] as? String, !text.isEmpty {
                    blocks.append(["type": "text", "text": text])
                }
                for part in message["content"] as? [RPCObject] ?? [] {
                    if let text = part["text"] as? String, !text.isEmpty {
                        blocks.append(["type": "text", "text": text])
                    } else if let image = (part["image_url"] as? RPCObject)?["url"] as? String {
                        if image.hasPrefix("data:image/"), let sep = image.range(of: ";base64,") {
                            let media = String(image[image.index(image.startIndex, offsetBy: 5)..<sep.lowerBound])
                            blocks.append([
                                "type": "image",
                                "source": [
                                    "type": "base64", "media_type": media, "data": String(image[sep.upperBound...]),
                                ],
                            ])
                        } else if URL(string: image)?.scheme == "https" {
                            blocks.append(["type": "image", "source": ["type": "url", "url": image]])
                        } else {
                            throw WorkbenchError("Unsupported image format for Claude")
                        }
                    }
                }
                for call in message["tool_calls"] as? [RPCObject] ?? [] {
                    guard let function = call["function"] as? RPCObject, let name = function["name"] as? String,
                        let id = call["id"] as? String, let arguments = function["arguments"] as? String,
                        let input = try JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? RPCObject
                    else { throw WorkbenchError("Invalid Claude tool call in conversation") }
                    blocks.append(["type": "tool_use", "id": id, "name": name, "input": input])
                }
            }
            guard !blocks.isEmpty else { continue }
            let targetRole = role == "assistant" ? "assistant" : "user"
            if let last = messages.indices.last, messages[last]["role"] as? String == targetRole {
                var content = messages[last]["content"] as? [RPCObject] ?? []
                // Claude requires all tool_result blocks before any text in this message.
                if role == "tool" {
                    let firstOther = content.firstIndex { $0["type"] as? String != "tool_result" } ?? content.endIndex
                    content.insert(contentsOf: blocks, at: firstOther)
                } else {
                    content.append(contentsOf: blocks)
                }
                messages[last]["content"] = content
            } else {
                messages.append(["role": targetRole, "content": blocks])
            }
        }
        var body: RPCObject = [
            "model": request.model.id, "stream": true, "messages": messages,
            "max_tokens": request.payload["max_tokens"] as? Int ?? 8192,
        ]
        if !system.isEmpty { body["system"] = system }
        if !request.tools.declarations.isEmpty {
            body["tools"] = request.tools.declarations.map { source -> RPCObject in
                var tool = source
                tool["input_schema"] =
                    tool.removeValue(forKey: "parameters") ?? ["type": "object", "properties": RPCObject()] as RPCObject
                return tool
            }
            if let choice = request.payload["tool_choice"] as? String {
                body["tool_choice"] = ["type": choice == "required" ? "any" : choice]
            } else if let choice = request.payload["tool_choice"] as? RPCObject,
                let name = (choice["function"] as? RPCObject)?["name"] as? String
            {
                body["tool_choice"] = ["type": "tool", "name": name]
            }
        }
        return body
    }
}

struct AnthropicReply {
    private var reply: ProviderChatResponse
    private var stopped = false
    private var reason: String?
    private var usage: RPCObject = [:]

    init(_ request: ProviderChatRequest) { reply = ProviderChatResponse(request) }
    mutating func begin() throws -> Data { try reply.begin() }
    mutating func fail(_ message: String) -> Data { reply.fail(message) }

    mutating func consume(_ event: RPCObject) throws -> Data {
        var delta: RPCObject = [:]
        switch event["type"] as? String {
        case "message_start":
            let counts = (event["message"] as? RPCObject)?["usage"] as? RPCObject ?? [:]
            let cached = counts["cache_read_input_tokens"] as? Int ?? 0
            usage["prompt_tokens"] =
                (counts["input_tokens"] as? Int ?? 0) + (counts["cache_creation_input_tokens"] as? Int ?? 0) + cached
            usage["prompt_tokens_details"] = ["cached_tokens": cached]
        case "content_block_start":
            let block = event["content_block"] as? RPCObject ?? [:]
            if block["type"] as? String == "tool_use", let name = block["name"] as? String,
                let id = block["id"] as? String
            {
                delta["tool_calls"] = [
                    ["index": event["index"] ?? 0, "id": id, "function": ["name": name]] as RPCObject
                ]
            } else if let text = block["text"] as? String {
                delta["content"] = text
            }
        case "content_block_delta":
            let part = event["delta"] as? RPCObject ?? [:]
            delta["content"] = part["text"]
            if let fragment = part["partial_json"] as? String {
                delta["tool_calls"] = [
                    ["index": event["index"] ?? 0, "function": ["arguments": fragment]] as RPCObject
                ]
            }
        case "message_delta":
            let cause = (event["delta"] as? RPCObject)?["stop_reason"] as? String
            switch cause {
            case "end_turn", "stop_sequence": reason = "stop"
            case "max_tokens", "model_context_window_exceeded": reason = "length"
            case "tool_use": reason = "tool_calls"
            default: reason = cause
            }
            if let count = (event["usage"] as? RPCObject)?["output_tokens"] as? Int {
                usage["completion_tokens"] = count
            }
        case "message_stop": stopped = true
        case "error":
            throw WorkbenchError((event["error"] as? RPCObject)?["message"] as? String ?? "Claude stream error")
        default: break
        }
        var choice: RPCObject = ["delta": delta]
        choice["finish_reason"] = reason
        return try reply.consume(["choices": [choice], "usage": usage])
    }

    mutating func finish() throws -> Data {
        guard stopped else { throw WorkbenchError("Claude stream ended before message_stop") }
        return try reply.finish()
    }
}
