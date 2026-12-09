import Foundation

struct ModelSearchIndex {
    struct Item: Identifiable {
        let id: ModelRoute
        let name: String
        let profileName: String
        let kind: ProviderKind
        let hosted: HostedAPI?
    }

    private struct Catalog {
        let providerKeys: [Key]
        let models: [(item: Item, keys: [Key])]
    }

    private struct Key: Hashable {
        let value: String
        let initials: String

        init(_ text: String) {
            value = ModelSearchIndex.normalized(text)
            var initials = ""
            var previous: Character?
            for c in text {
                if c.isLetter || c.isNumber {
                    if previous == nil || (previous?.isLowercase == true && c.isUppercase) {
                        initials.append(c)
                    }
                    previous = c
                } else {
                    previous = nil
                }
            }
            self.initials = ModelSearchIndex.normalized(initials)
        }

        func score(_ term: String) -> Int? {
            if value == term { return 0 }
            if value.hasPrefix(term) { return 10 }
            if initials == term { return 15 }
            if value.contains(term) { return 20 }
            let length = term.count
            guard length >= 3, length <= value.count, let first = term.first else { return nil }

            // Try each start so a vendor prefix cannot mask a better abbreviation in the model ID.
            var best: Int?
            for start in value.indices where value[start] == first {
                var cursor = term.index(after: term.startIndex)
                var skipped = 0
                for c in value[value.index(after: start)...] {
                    if c == term[cursor] {
                        cursor = term.index(after: cursor)
                        if cursor == term.endIndex {
                            best = min(best ?? skipped, skipped)
                            break
                        }
                    } else {
                        skipped += 1
                        if skipped >= (best ?? (2 * length + 1)) { break }
                    }
                }
            }
            return best.map { 30 + min($0, 20) }
        }
    }

    private let catalogs: [Catalog]

    init(profiles: [(profile: ProviderProfile, models: [ModelChoice])]) {
        catalogs = profiles.map { profile, models in
            var names = [profile.name, profile.kind.title, profile.kind.rawValue]
            if let cloud = profile.hostedService { names.append(cloud.title) }
            names += profile.kind.searchAliases.split(whereSeparator: \.isWhitespace).map(String.init)
            return Catalog(
                providerKeys: Self.keys(for: names),
                models: models.map { model in
                    let item = Item(
                        id: ModelRoute(profileID: profile.id, modelID: model.id), name: model.name,
                        profileName: profile.name, kind: profile.kind, hosted: profile.hostedService)
                    return (item, Self.keys(for: [model.name, model.id]))
                })
        }
    }

    func matches(_ query: String) -> [Item] {
        let terms = query.split(whereSeparator: \.isWhitespace).map { Self.normalized(String($0)) }.filter {
            !$0.isEmpty
        }
        if terms.isEmpty {
            return query.allSatisfy(\.isWhitespace) ? catalogs.flatMap { $0.models.map(\.item) } : []
        }
        let phrase = terms.joined()
        var matches: [(item: Item, score: Int, order: Int)] = []
        for catalog in catalogs {
            let providerScores = terms.map { term in catalog.providerKeys.compactMap { $0.score(term) }.min() }
            for (item, keys) in catalog.models {
                let scores = terms.enumerated().compactMap { index, term -> Int? in
                    let model = keys.compactMap { $0.score(term) }.min()
                    // A matching model ID or name wins ties with the provider alone.
                    return [model, providerScores[index].map { $0 + 5 }].compactMap { $0 }.min()
                }
                if scores.count == terms.count {
                    let score = keys.contains { $0.value == phrase } ? -1 : scores.reduce(0, +)
                    matches.append((item, score, matches.count))
                }
            }
        }
        return matches.sorted { ($0.score, $0.order) < ($1.score, $1.order) }.map(\.item)
    }

    private static func normalized(_ text: String) -> String {
        text.folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        )
        .filter { $0.isLetter || $0.isNumber }
    }

    private static func keys(for fields: [String]) -> [Key] {
        var keys = Set<Key>()
        for field in Set(fields) where !field.isEmpty {
            keys.insert(Key(field))
            if field.unicodeScalars.contains(where: { $0.properties.isIdeographic }),
                let pinyin = field.applyingTransform(.mandarinToLatin, reverse: false)
            {
                keys.insert(Key(pinyin))
            }
        }
        return Array(keys)
    }
}
