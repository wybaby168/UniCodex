import Foundation

struct TranscriptArchive: Sendable {
    let index: TranscriptIndex
    let recent: [TranscriptEntry]
}

@MainActor
struct TranscriptArchiveBuilder {
    private var index = TranscriptIndex()
    private var recent: [TranscriptEntry] = []

    mutating func append(_ entries: [TranscriptEntry], namespace: String?) throws {
        for var entry in entries {
            if let namespace { entry.id = namespace + "/" + entry.id }
            guard index.positions[entry.id] == nil else { continue }
            try index.store(entry)
            recent.append(entry)
        }
        if recent.count > WorkbenchSession.recentEntryLimit {
            recent.removeFirst(recent.count - WorkbenchSession.recentEntryLimit)
        }
        var bytes = recent.reduce(0) { $0 + $1.estimatedBytes }
        while recent.count > 1 && bytes > WorkbenchSession.recentEstimatedByteLimit {
            bytes -= recent.removeFirst().estimatedBytes
        }
    }

    func finish(in folder: URL) async -> TranscriptArchive {
        let retained = recent
        let prepared = await Task.detached(priority: .userInitiated) {
            retained.map { $0.preparingDocument(in: folder) }
        }.value
        return .init(index: index, recent: prepared)
    }
}

@MainActor
enum TranscriptHistoryReader {
    private struct Page {
        let items: [TranscriptEntry]
        let next: String?
        let largestImageInputBytes: Int
    }

    // Allow room for JSON and other turn items below the connection’s 32 MiB frame limit.
    // Unknown legacy segments are measured once before safely batching their subsequent reads.
    nonisolated static func itemLimit(largestImageInputBytes bytes: Int?) -> Int {
        guard let bytes, bytes >= 0 else { return 1 }
        return min(48, max(1, (16 * 1_024 * 1_024) / max(1, bytes)))
    }

    @discardableResult static func read(
        _ rpc: CodexConnection, threadID: String, namespace: String?,
        largestImageInputBytes: Int? = nil, codexHome: URL? = nil, into archive: inout TranscriptArchiveBuilder
    ) async throws -> Int {
        var pagePeak = largestImageInputBytes
        if pagePeak == nil, let codexHome,
            let response = try? await rpc.request("thread/read", ["threadId": threadID, "includeTurns": false]),
            let thread = response["thread"] as? RPCObject, thread["id"] as? String == threadID,
            let path = thread["path"] as? String, smallRollout(path: path, threadID: threadID, codexHome: codexHome)
        {
            pagePeak = 0
        }
        var measuredPeak = 0
        var cursor: String?
        var cursors = Set<String>()
        var paginatesItems = true

        repeat {
            try Task.checkCancellation()
            var params: RPCObject = ["threadId": threadID, "sortDirection": "asc"]
            if let cursor { params["cursor"] = cursor }
            let page: Page
            params["limit"] = itemLimit(largestImageInputBytes: pagePeak.map { max($0, measuredPeak) })
            if paginatesItems {
                do {
                    page = try await readPage(rpc, params: params, paginatesItems: true)
                } catch let error as EngineRequestError where cursor == nil && itemPaginationUnavailable(error) {
                    paginatesItems = false
                    page = try await readPage(rpc, params: params, paginatesItems: false)
                }
            } else {
                page = try await readPage(rpc, params: params, paginatesItems: false)
            }

            measuredPeak = max(measuredPeak, page.largestImageInputBytes)
            try archive.append(page.items, namespace: namespace)
            cursor = page.next
            if let cursor, !cursors.insert(cursor).inserted {
                throw WorkbenchError("会话历史的分页游标重复。")
            }
        } while cursor != nil
        return measuredPeak
    }

    // A small, app-owned rollout bounds the total inline image bytes even without per-turn metadata.
    nonisolated static func smallRollout(path: String, threadID: String, codexHome: URL) -> Bool {
        let url = URL(fileURLWithPath: path)
        guard UUID(uuidString: threadID) != nil, path.hasPrefix("/"),
            url.lastPathComponent.hasPrefix("rollout-"),
            url.lastPathComponent.hasSuffix("-" + threadID + ".jsonl"),
            !url.pathComponents.contains("..")
        else { return false }

        let home = codexHome.standardizedFileURL
        let resolvedHome = home.resolvingSymlinksInPath()
        func insideStore(_ file: URL, _ base: URL) -> Bool {
            ["sessions", "archived_sessions"].contains {
                file.path.hasPrefix(base.appendingPathComponent($0).path + "/")
            }
        }
        guard insideStore(url, home) || insideStore(url, resolvedHome),
            insideStore(url.resolvingSymlinksInPath(), resolvedHome),
            let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
            info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize
        else { return false }
        return size > 0 && size <= 8 * 1_024 * 1_024
    }

    private static func readPage(
        _ rpc: CodexConnection, params base: RPCObject,
        paginatesItems: Bool
    ) async throws -> Page {
        var params = base
        if paginatesItems {
            let reply = try await rpc.request("thread/items/list", params)
            let raw = (reply["data"] as? [RPCObject] ?? []).compactMap { $0["item"] as? RPCObject }
            return page(raw, next: reply["nextCursor"] as? String)
        }
        params["limit"] = 1
        params["itemsView"] = "full"
        let reply = try await rpc.request("thread/turns/list", params)
        let turn = (reply["data"] as? [RPCObject] ?? []).first
        return page(turn?["items"] as? [RPCObject] ?? [], next: reply["nextCursor"] as? String)
    }

    private static func itemPaginationUnavailable(_ error: EngineRequestError) -> Bool {
        let message = error.message.lowercased()
        return error.code == -32601 || message.contains("does not support") || message.contains("unsupported")
            || message.contains("requires paginated history")
    }

    private static func page(_ raw: [RPCObject], next: String?) -> Page {
        let entries = raw.compactMap { item -> TranscriptEntry? in
            guard var entry = TranscriptEntry(item) else { return nil }
            if entry.activityState == .running { entry.activityState = .incomplete }
            return entry
        }
        let peak = entries.compactMap(\.attachmentContext).map { $0.images.reduce(0) { $0 + $1.utf8.count } }.max() ?? 0
        return Page(items: entries.filter { !$0.text.isEmpty }, next: next, largestImageInputBytes: peak)
    }
}
