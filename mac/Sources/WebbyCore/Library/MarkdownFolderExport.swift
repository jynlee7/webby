import Foundation

/// The kind of Markdown file in a folder export.
public enum MarkdownFolderEntryKind: String, Equatable, Sendable {
    case manifest
    case page
    case prefix
    case site
    case notAttached = "not-attached"
}

/// One deterministic file in a Markdown folder export.
public struct MarkdownFolderEntry: Equatable, Sendable {
    /// Relative path components below the export root, including the filename.
    public let pathComponents: [String]
    /// UTF-8 file bytes. Front matter, when requested, precedes the body.
    public let data: Data
    public let kind: MarkdownFolderEntryKind

    public init(pathComponents: [String], data: Data, kind: MarkdownFolderEntryKind) {
        self.pathComponents = pathComponents
        self.data = data
        self.kind = kind
    }

    /// The relative path with forward slashes.
    public var relativePath: String {
        pathComponents.joined(separator: "/")
    }
}

/// A pure, deterministic folder-per-page export plan.
///
/// `entries` always starts with root `manifest.json`, followed by content files
/// in traversal order: not-attached notes, then each host sorted by host, its
/// whole-site notes, then the page tree in path order. The manifest lists all
/// content entries plus itself as `{path, kind}` records, with version `1`.
public struct MarkdownFolderPlan: Equatable, Sendable {
    public let entries: [MarkdownFolderEntry]

    public init(entries: [MarkdownFolderEntry]) {
        self.entries = entries
    }

    /// The bytes of the root `manifest.json` entry.
    public var manifest: Data {
        entries.first(where: { $0.kind == .manifest })?.data ?? Data()
    }

    public func entry(at relativePath: String) -> MarkdownFolderEntry? {
        entries.first { $0.relativePath == relativePath }
    }
}

/// Plans a deterministic folder-per-page Markdown export for one workspace.
///
/// The planner is pure: it reads no files, touches no `NoteStore`, generates no
/// timestamps and never reads raw `source.url` or `tab.lastURL` values. Trashed
/// and ephemeral notes are excluded; `excludedFromAgent` and `collapsed` notes
/// are included because this is a local export.
public enum MarkdownFolderExport {
    /// Length cap for a single generated directory component.
    static let slugLengthLimit = 48

    public static func plan(
        destination: WorkspaceDestination,
        notes: [Note],
        workspaces: [WorkspaceRecord],
        queryRules: [QueryRule] = QueryRules.builtIns,
        options: MarkdownExportOptions = MarkdownExportOptions()
    ) -> MarkdownFolderPlan {
        let workspaceDocument = CompiledDocument.workspace(
            destination: destination,
            notes: notes,
            workspaces: workspaces,
            queryRules: queryRules
        )
        let workspaceTitle = workspaceDocument.workspaceTitle

        let eligible = notes.filter { note in
            LibraryEligibility.isOrdinary(note)
                && !note.ephemeral
                && WorkspaceResolver.resolve(note, workspaces: workspaces) == destination
        }
        let effectiveRules = QueryRules.effective(
            rules: queryRules,
            anchors: eligible.compactMap(\.anchor)
        )
        let tree = PageTree.build(
            notes: eligible,
            destination: destination,
            workspaces: workspaces
        )

        var content: [MarkdownFolderEntry] = []
        var seenPaths = Set<String>()
        let includeHostInHeadings = tree.hosts.count > 1

        func append(
            _ pathComponents: [String],
            kind: MarkdownFolderEntryKind,
            document: CompiledDocument
        ) {
            guard let entry = makeEntry(
                pathComponents: pathComponents,
                kind: kind,
                document: document,
                options: options
            ) else { return }
            guard seenPaths.insert(entry.relativePath).inserted else { return }
            content.append(entry)
        }

        var rootAllocator = FolderNameAllocator(reserved: ["manifest.json", "not-attached.md"])

        if !tree.notAttached.isEmpty {
            let document = groupDocument(
                title: workspaceTitle,
                workspaceTitle: workspaceTitle,
                destination: destination,
                kind: .workspaceNotes,
                heading: "Not attached to a page",
                notes: tree.notAttached.map(\.note),
                queryRules: effectiveRules
            )
            append(["not-attached.md"], kind: .notAttached, document: document)
        }

        for host in tree.hosts {
            let hostDirectory = [rootAllocator.allocate(host.host)]

            if !host.siteWide.isEmpty {
                let heading = includeHostInHeadings
                    ? "\(host.host) · Whole site"
                    : "Whole site"
                let document = groupDocument(
                    title: workspaceTitle,
                    workspaceTitle: workspaceTitle,
                    destination: destination,
                    kind: .siteWide,
                    heading: heading,
                    notes: host.siteWide.map(\.note),
                    queryRules: effectiveRules
                )
                append(hostDirectory + ["site.md"], kind: .site, document: document)
            }

            appendNode(
                host.root,
                directory: hostDirectory,
                host: host.host,
                includeHostInHeadings: includeHostInHeadings,
                additionalReserved: ["site.md"],
                workspaceTitle: workspaceTitle,
                destination: destination,
                queryRules: effectiveRules,
                append: append
            )
        }

        let manifest = makeManifestEntry(entries: content)
        return MarkdownFolderPlan(entries: [manifest] + content)
    }

    // MARK: - Tree traversal

    private static func appendNode(
        _ node: PageTreeNode,
        directory: [String],
        host: String,
        includeHostInHeadings: Bool,
        additionalReserved: [String],
        workspaceTitle: String,
        destination: WorkspaceDestination,
        queryRules: [QueryRule],
        append: ([String], MarkdownFolderEntryKind, CompiledDocument) -> Void
    ) {
        let exactFileNames = node.exactPages.indices.map { index in
            index == 0 ? "page.md" : "page--\(index + 1).md"
        }
        var allocator = FolderNameAllocator(
            reserved: additionalReserved + ["prefix.md"] + exactFileNames
        )

        if !node.prefixNotes.isEmpty {
            let path = node.path
            let display = path.isEmpty ? "/" : path
            let qualified = includeHostInHeadings ? host + display : display
            let heading = "\(qualified) (and below)"
            let document = groupDocument(
                title: workspaceTitle,
                workspaceTitle: workspaceTitle,
                destination: destination,
                kind: .path,
                heading: heading,
                path: path,
                notes: node.prefixNotes.map(\.note),
                queryRules: queryRules
            )
            append(directory + ["prefix.md"], .prefix, document)
        }

        for (index, exact) in node.exactPages.enumerated() {
            let fileName = index == 0 ? "page.md" : "page--\(index + 1).md"
            let document = pageDocument(
                exact.page,
                destination: destination,
                workspaceTitle: workspaceTitle,
                notes: exact.notes.map(\.note),
                queryRules: queryRules
            )
            append(directory + [fileName], .page, document)
        }

        for child in node.children {
            let childDirectory = directory + [allocator.allocate(child.segment)]
            appendNode(
                child,
                directory: childDirectory,
                host: host,
                includeHostInHeadings: includeHostInHeadings,
                additionalReserved: [],
                workspaceTitle: workspaceTitle,
                destination: destination,
                queryRules: queryRules,
                append: append
            )
        }
    }

    // MARK: - Compiled documents

    private static func groupDocument(
        title: String,
        workspaceTitle: String,
        destination: WorkspaceDestination,
        kind: CompiledSectionKind,
        heading: String,
        path: String? = nil,
        page: PageURL? = nil,
        notes: [Note],
        queryRules: [QueryRule]
    ) -> CompiledDocument {
        let section = CompiledSection(
            kind: kind,
            heading: heading,
            path: path,
            page: page,
            notes: CompiledDocument.compiledNotes(notes, queryRules: queryRules)
        )
        return CompiledDocument(
            scope: .workspace(destination),
            title: title,
            sections: [section],
            workspaceTitle: workspaceTitle
        )
    }

    private static func pageDocument(
        _ page: PageURL,
        destination: WorkspaceDestination,
        workspaceTitle: String,
        notes: [Note],
        queryRules: [QueryRule]
    ) -> CompiledDocument {
        let section = CompiledSection(
            kind: .exactPage,
            heading: "This page",
            path: page.path,
            page: page,
            notes: CompiledDocument.compiledNotes(notes, queryRules: queryRules)
        )
        return CompiledDocument(
            scope: .page(destination, page),
            title: page.description,
            sections: [section],
            workspaceTitle: workspaceTitle
        )
    }

    // MARK: - Entries and manifest

    private static func makeEntry(
        pathComponents: [String],
        kind: MarkdownFolderEntryKind,
        document: CompiledDocument,
        options: MarkdownExportOptions
    ) -> MarkdownFolderEntry? {
        // Final containment validation: reject any path that could escape the
        // export root rather than publishing an unsafe entry.
        guard isValidRelativePath(pathComponents) else { return nil }
        let rendered = MarkdownRenderer.render(document, options: options)
        return MarkdownFolderEntry(
            pathComponents: pathComponents,
            data: Data(rendered.utf8),
            kind: kind
        )
    }

    private static func makeManifestEntry(entries: [MarkdownFolderEntry]) -> MarkdownFolderEntry {
        var lines = [
            "{",
            "  \"entries\": [",
        ]
        // The manifest lists itself first, then every content entry in
        // traversal order. It carries no timestamps, URLs or note text.
        let listed: [(path: String, kind: String)] =
            [(path: "manifest.json", kind: MarkdownFolderEntryKind.manifest.rawValue)]
            + entries.map { (path: $0.relativePath, kind: $0.kind.rawValue) }

        for (index, item) in listed.enumerated() {
            lines.append("    {")
            lines.append("      \"kind\": \(jsonString(item.kind)),")
            lines.append("      \"path\": \(jsonString(item.path))")
            let comma = index == listed.count - 1 ? "" : ","
            lines.append("    }" + comma)
        }

        lines.append("  ],")
        lines.append("  \"version\": 1")
        lines.append("}")
        let text = lines.joined(separator: "\n") + "\n"
        return MarkdownFolderEntry(
            pathComponents: ["manifest.json"],
            data: Data(text.utf8),
            kind: .manifest
        )
    }

    static func isValidRelativePath(_ components: [String]) -> Bool {
        guard !components.isEmpty else { return false }
        for component in components {
            guard !component.isEmpty,
                  component != ".",
                  component != "..",
                  !component.hasPrefix("."),
                  !component.contains("/"),
                  !component.contains("\\"),
                  !component.contains("\0")
            else { return false }
            guard component.unicodeScalars.allSatisfy({ scalar in
                scalar.value >= 0x20 && scalar.value != 0x7F
            }) else { return false }
        }
        return true
    }

    private static func jsonString(_ value: String) -> String {
        var result = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"":
                result += "\\\""
            case "\\":
                result += "\\\\"
            case "\n":
                result += "\\n"
            case "\r":
                result += "\\r"
            case "\t":
                result += "\\t"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    result += String(format: "\\u%04X", scalar.value)
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        result += "\""
        return result
    }
}

// MARK: - Safe folder names

private enum FolderSlug {
    static func make(_ source: String) -> String {
        let folded = source
            .precomposedStringWithCanonicalMapping
            .folding(
                options: [.diacriticInsensitive, .widthInsensitive, .caseInsensitive],
                locale: Locale(identifier: "en_US_POSIX")
            )
            .lowercased()
        var result = ""
        var pendingSeparator = false

        for scalar in folded.unicodeScalars {
            var value = scalar.value
            if value >= 0x41 && value <= 0x5A {
                value += 0x20
            }
            if (value >= 0x61 && value <= 0x7A) || (value >= 0x30 && value <= 0x39) {
                if pendingSeparator && !result.isEmpty {
                    result.append("-")
                }
                pendingSeparator = false
                if let ascii = Unicode.Scalar(value) {
                    result.unicodeScalars.append(ascii)
                }
            } else {
                pendingSeparator = true
            }
        }

        let bounded = truncated(result, to: MarkdownFolderExport.slugLengthLimit)
        return bounded.isEmpty ? "page" : bounded
    }

    static func truncated(_ value: String, to limit: Int) -> String {
        let limit = max(1, limit)
        var result = String(value.prefix(limit))
        while result.hasSuffix("-") {
            result.removeLast()
        }
        return result
    }
}

private struct FolderNameAllocator {
    private var used: Set<String>

    init(reserved: [String]) {
        used = Set(reserved)
    }

    mutating func allocate(_ source: String) -> String {
        let base = FolderSlug.make(source)
        if used.insert(base).inserted {
            return base
        }

        var suffixNumber = 2
        while true {
            let suffix = "-\(suffixNumber)"
            let stemLimit = max(1, MarkdownFolderExport.slugLengthLimit - suffix.count)
            let stem = FolderSlug.truncated(base, to: stemLimit)
            let candidate = (stem.isEmpty ? "page" : stem) + suffix
            if used.insert(candidate).inserted {
                return candidate
            }
            suffixNumber += 1
        }
    }
}
