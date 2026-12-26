//
//  CharacterCatalog.swift
//  March7thiOS
//
//  The official core writes character identifiers into its settings and matches
//  them itself, so the roster here is never authored on the iOS side: it is read
//  from the same assets/config/character_names.json that ships inside
//  March7thCore. A character added upstream therefore shows up in the team
//  editors without touching Swift, and a key that is not in the file can never
//  be selected, which keeps the run validator from rejecting a hand-typed name.
//

import Foundation

struct CharacterCatalog {
    struct Character: Identifiable, Hashable {
        /// The English key written into settings, for example "DanHeng".
        let id: String
        /// The Chinese display name, for example "丹恒".
        let name: String
    }

    static let empty = CharacterCatalog(characters: [])

    let characters: [Character]
    private let byID: [String: Character]

    init(characters: [Character]) {
        // Sorted by display name with the Chinese collation so the picker reads
        // in the order a Chinese-speaking user expects rather than by code point.
        let collator = Locale(identifier: "zh_Hans_CN")
        let ordered = characters.sorted {
            $0.name.compare($1.name, options: [.caseInsensitive], locale: collator) == .orderedAscending
        }
        self.characters = ordered
        self.byID = Dictionary(uniqueKeysWithValues: ordered.map { ($0.id, $0) })
    }

    var isEmpty: Bool { characters.isEmpty }

    func character(_ id: String) -> Character? { byID[id] }

    /// Display name for a settings key, falling back to the raw key so an
    /// unknown entry is visible instead of silently rendering as blank.
    func displayName(_ id: String) -> String { byID[id]?.name ?? id }

    func search(_ query: String) -> [Character] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return characters }
        let lowered = trimmed.lowercased()
        return characters.filter {
            $0.name.localizedCaseInsensitiveContains(trimmed) || $0.id.lowercased().contains(lowered)
        }
    }

    static func load(coreRoot: URL) -> CharacterCatalog {
        let url = coreRoot.appendingPathComponent("assets/config/character_names.json")
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .empty
        }
        let entries = object.compactMap { pair -> Character? in
            guard let name = pair.value as? String, !pair.key.isEmpty, !name.isEmpty else { return nil }
            return Character(id: pair.key, name: name)
        }
        return CharacterCatalog(characters: entries)
    }

    /// Convenience for the app: the roster lives beside the core in the bundle.
    static func load(bundle: Bundle = .main) -> CharacterCatalog {
        guard let resourceURL = bundle.resourceURL else { return .empty }
        return load(coreRoot: resourceURL.appendingPathComponent("March7thCore", isDirectory: true))
    }
}
