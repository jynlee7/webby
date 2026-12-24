import Foundation
import WebbyCore

/// Derives the Cartesia keyterms for a dictation target from its workspace.
///
/// Terms are the resolved workspace title followed by the most frequent tags on
/// eligible notes in the same workspace. Trashed, AI-excluded and ephemeral
/// notes never contribute terms and cannot be a target.
enum CartesiaKeyterms {
    static let maxTerms = 100
    static let maxCharacters = 1_200
    static let maxTags = 20

    private struct TagTally {
        var count: Int
        var name: String
    }

    /// Returns keyterms for `targetNote`, or `[]` when disabled or when the
    /// target note is not eligible to share context with Cartesia.
    ///
    /// Tags are parsed only from eligible notes resolved to the same workspace
    /// destination as the target, then ranked by count descending, case-insensitive
    /// display name ascending, and search key ascending. When the same tag key has
    /// multiple spellings, the lexicographically smallest name is kept regardless
    /// of input order. Terms are trimmed at their edges, deduplicated
    /// case-insensitively against the title and each other, and capped in order so
    /// a term that would exceed either cap is left out along with the rest.
    static func extract(
        targetNote: Note,
        notes: [Note],
        workspaces: [WorkspaceRecord],
        enabled: Bool = true
    ) -> [String] {
        guard enabled, isEligible(targetNote) else {
            return []
        }

        let destination = WorkspaceResolver.resolve(targetNote, workspaces: workspaces)
        var tallies: [String: TagTally] = [:]

        for note in notes where isEligible(note) {
            guard WorkspaceResolver.resolve(note, workspaces: workspaces) == destination else {
                continue
            }
            for tag in Tags.parse(note.text) {
                if var existing = tallies[tag.searchKey] {
                    existing.count += 1
                    if tag.name < existing.name {
                        existing.name = tag.name
                    }
                    tallies[tag.searchKey] = existing
                } else {
                    tallies[tag.searchKey] = TagTally(count: 1, name: tag.name)
                }
            }
        }

        let topTags = tallies
            .map { (searchKey: $0.key, name: $0.value.name, count: $0.value.count) }
            .sorted { lhs, rhs in
                if lhs.count != rhs.count {
                    return lhs.count > rhs.count
                }
                let lhsName = lhs.name.folding(options: [.caseInsensitive], locale: nil)
                let rhsName = rhs.name.folding(options: [.caseInsensitive], locale: nil)
                if lhsName != rhsName {
                    return lhsName < rhsName
                }
                if lhs.searchKey != rhs.searchKey {
                    return lhs.searchKey < rhs.searchKey
                }
                return lhs.name < rhs.name
            }
            .prefix(maxTags)
            .map(\.name)

        var terms: [String] = []
        var seen: Set<String> = []
        appendTerm(title(for: destination, workspaces: workspaces), to: &terms, seen: &seen)
        for tag in topTags {
            appendTerm(tag, to: &terms, seen: &seen)
        }
        return cappedTerms(terms)
    }

    /// Trims, skips empty terms, and applies the same 100-term/1,200-character
    /// comma-joined caps as `CartesiaSTTClient`. Stops before the first term that
    /// would cross either cap so the result is deterministic and prefix-stable.
    static func cappedTerms(
        _ terms: [String],
        maxTerms: Int = CartesiaKeyterms.maxTerms,
        maxCharacters: Int = CartesiaKeyterms.maxCharacters
    ) -> [String] {
        var result: [String] = []
        var characters = 0
        for raw in terms {
            if result.count >= maxTerms {
                break
            }
            let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if term.isEmpty {
                continue
            }
            let addition = result.isEmpty ? term.count : term.count + 1
            if characters + addition > maxCharacters {
                break
            }
            characters += addition
            result.append(term)
        }
        return result
    }

    private static func isEligible(_ note: Note) -> Bool {
        note.trashedAt == nil && !note.excludedFromAgent && !note.ephemeral
    }

    private static func appendTerm(
        _ raw: String,
        to terms: inout [String],
        seen: inout Set<String>
    ) {
        let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return }
        let key = term.folding(options: [.caseInsensitive], locale: nil)
        guard seen.insert(key).inserted else { return }
        terms.append(term)
    }

    private static func title(
        for destination: WorkspaceDestination,
        workspaces: [WorkspaceRecord]
    ) -> String {
        switch destination {
        case .inbox:
            return "Inbox"
        case .implicit(let key):
            return key.displayName
        case .record(let id):
            guard let record = workspaces.first(where: { $0.id == id }) else {
                return "Workspace"
            }
            if let title = record.title?.trimmingCharacters(in: .whitespacesAndNewlines),
               !title.isEmpty {
                return title
            }
            let names = Set(record.keys.map(\.displayName)).sorted()
            if !names.isEmpty {
                return names.joined(separator: " · ")
            }
            return "Workspace"
        }
    }
}
