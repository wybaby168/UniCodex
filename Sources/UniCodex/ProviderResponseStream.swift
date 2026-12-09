import Foundation

/// Encodes the Responses SSE consumed by Codex across translated provider protocols.
struct ProviderResponseStream {
    enum Part: Equatable { case message, summary }
    private struct TextItem {
        let kind: Part
        let id: String
        var text: String = ""
    }

    let model: ProviderModel
    private let responseID = "resp_" + UUID().uuidString.lowercased()
    private let createdAt = Int(Date().timeIntervalSince1970)
    private var items: [RPCObject] = []
    var usage: RPCObject = [:]
    private var current: TextItem?
    private var events = Data()
    private var sequence = 0

    init(_ model: ProviderModel) { self.model = model }

    mutating func begin() throws -> Data {
        try emit("response.created", ["response": response(status: "in_progress")])
        return drain()
    }

    mutating func finish(incomplete: Bool = false) throws -> Data {
        try endText()
        if incomplete {
            var incomplete = response(status: "incomplete")
            incomplete["incomplete_details"] = ["reason": "max_output_tokens"]
            try emit("response.incomplete", ["response": incomplete])
        } else {
            try emit("response.completed", ["response": response(status: "completed")])
        }
        return drain()
    }

    mutating func fail(_ error: String) -> Data {
        events.removeAll(keepingCapacity: true)
        try? emit("error", ["code": "provider_stream_error", "message": error])
        return drain()
    }

    mutating func appendText(_ chunk: String, kind: Part) throws {
        if current?.kind != kind {
            try endText()
            let item = TextItem(kind: kind, id: itemID(kind == .message ? "msg" : "rs"))
            current = item
            if kind == .message {
                try emit(
                    "response.output_item.added", ["output_index": items.count, "item": message(item, done: false)])
                try emit(
                    "response.content_part.added",
                    [
                        "item_id": item.id, "output_index": items.count,
                        "content_index": 0, "part": textPart(""),
                    ])
            } else {
                try emit(
                    "response.output_item.added", ["output_index": items.count, "item": reasoning(item, done: false)])
                try emit(
                    "response.reasoning_summary_part.added",
                    [
                        "item_id": item.id, "output_index": items.count,
                        "summary_index": 0, "part": summaryPart(""),
                    ])
            }
        }
        guard let id = current?.id else { return }
        current?.text.append(chunk)
        if kind == .message {
            try emit(
                "response.output_text.delta",
                ["item_id": id, "output_index": items.count, "content_index": 0, "delta": chunk])
        } else {
            try emit(
                "response.reasoning_summary_text.delta",
                [
                    "item_id": id, "output_index": items.count,
                    "summary_index": 0, "delta": chunk,
                ])
        }
    }

    mutating func endText() throws {
        guard let item = current else { return }
        current = nil
        let result: RPCObject
        if item.kind == .message {
            try emit(
                "response.output_text.done",
                [
                    "item_id": item.id, "output_index": items.count,
                    "content_index": 0, "text": item.text,
                ])
            try emit(
                "response.content_part.done",
                [
                    "item_id": item.id, "output_index": items.count,
                    "content_index": 0, "part": textPart(item.text),
                ])
            result = message(item, done: true)
        } else {
            try emit(
                "response.reasoning_summary_text.done",
                [
                    "item_id": item.id, "output_index": items.count,
                    "summary_index": 0, "text": item.text,
                ])
            result = reasoning(item, done: true)
        }
        try emit("response.output_item.done", ["output_index": items.count, "item": result])
        items.append(result)
    }

    mutating func completeItem(_ item: RPCObject) throws {
        var begin = item
        if begin["status"] != nil { begin["status"] = "in_progress" }
        if begin["arguments"] != nil { begin["arguments"] = "" }
        if begin["input"] != nil { begin["input"] = "" }
        try emit("response.output_item.added", ["output_index": items.count, "item": begin])
        try emit("response.output_item.done", ["output_index": items.count, "item": item])
        items.append(item)
    }

    func itemID(_ prefix: String) -> String { prefix + "_" + UUID().uuidString.lowercased() }

    private func message(_ item: TextItem, done: Bool) -> RPCObject {
        [
            "type": "message", "id": item.id, "role": "assistant",
            "status": done ? "completed" : "in_progress", "content": done ? [textPart(item.text)] : [],
        ]
    }

    private func reasoning(_ item: TextItem, done: Bool) -> RPCObject {
        ["type": "reasoning", "id": item.id, "summary": done ? [summaryPart(item.text)] : []]
    }

    private func textPart(_ text: String) -> RPCObject { ["type": "output_text", "text": text, "annotations": []] }
    private func summaryPart(_ text: String) -> RPCObject { ["type": "summary_text", "text": text] }

    private func response(status: String) -> RPCObject {
        var response: RPCObject = [
            "id": responseID, "object": "response", "status": status,
            "created_at": createdAt, "model": model.id, "output": items,
        ]
        if status != "in_progress", !usage.isEmpty {
            response["usage"] = usage
        }
        return response
    }

    private mutating func emit(_ name: String, _ fields: RPCObject) throws {
        var data = fields
        data["type"] = name
        data["sequence_number"] = sequence
        sequence += 1
        events.append(contentsOf: "event: \(name)\ndata: ".utf8)
        events.append(try JSONSerialization.data(withJSONObject: data))
        events.append(contentsOf: "\n\n".utf8)
    }

    mutating func drain() -> Data {
        let buffered = events
        events = Data()
        return buffered
    }
}
