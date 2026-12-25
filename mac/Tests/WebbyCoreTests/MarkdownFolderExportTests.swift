import Foundation
import Testing
@testable import WebbyCore

private let folderRecordID = UUID(uuidString: "00000000-0000-0000-0000-0000000000B1")!
private let folderUnusedRecordID = UUID(uuidString: "00000000-0000-0000-0000-0000000000B2")!
private let folderSlugRecordID = UUID(uuidString: "00000000-0000-0000-0000-0000000000B3")!
private let folderFrontMatterRecordID = UUID(uuidString: "00000000-0000-0000-0000-0000000000B4")!
private let folderCanaryRecordID = UUID(uuidString: "00000000-0000-0000-0000-0000000000B5")!

private func folderUUID(_ suffix: String) -> UUID {
    UUID(uuidString: "00000000-0000-0000-0000-000000000" + suffix)!
}

private func folderDate(_ value: TimeInterval) -> Date {
    Date(timeIntervalSinceReferenceDate: value)
}

private func folderRecord(
    _ id: UUID,
    title: String? = nil,
    keys: [WorkspaceKey]
) -> WorkspaceRecord {
    WorkspaceRecord(id: id, title: title, keys: keys, createdAt: folderDate(0))
}

private func folderNote(
    _ suffix: String,
    anchor: Anchor? = nil,
    tab: TabBinding? = nil,
    workspaceOverride: UUID? = nil,
    text: String,
    source: NoteSource? = nil,
    collapsed: Bool = false,
    hidden: Bool = false,
    excludedFromAgent: Bool = false,
    pinnedAt: TimeInterval? = nil,
    trashedAt: TimeInterval? = nil,
    ephemeral: Bool = false,
    created: TimeInterval,
    updated: TimeInterval? = nil
) -> Note {
    Note(
        id: folderUUID(suffix),
        anchor: anchor,
        tab: tab,
        workspaceOverride: workspaceOverride,
        text: text,
        source: source,
        frame: NoteFrame(),
        placement: .window,
        collapsed: collapsed,
        hidden: hidden,
        pinnedAt: pinnedAt.map(folderDate),
        trashedAt: trashedAt.map(folderDate),
        excludedFromAgent: excludedFromAgent,
        createdAt: folderDate(created),
        updatedAt: folderDate(updated ?? created),
        ephemeral: ephemeral
    )
}

private func folderTab(lastURL: String) -> TabBinding {
    TabBinding(
        browser: "chrome",
        profile: "Default",
        session: "session-1",
        tabID: 7,
        windowID: 1,
        index: 0,
        lastURL: lastURL
    )
}

private func folderWeb(
    _ path: String,
    query: String? = nil,
    host: String = "example.com",
    scope: WebScope = .page
) -> Anchor {
    .web(page: PageURL(host: host, path: path, query: query), scope: scope)
}

private func folderText(_ entry: MarkdownFolderEntry) -> String {
    String(decoding: entry.data, as: UTF8.self)
}

private func folderText(_ plan: MarkdownFolderPlan, _ path: String) -> String? {
    plan.entry(at: path).map(folderText)
}

private func folderPaths(_ plan: MarkdownFolderPlan) -> [String] {
    plan.entries.map(\.relativePath)
}

private func folderKinds(_ plan: MarkdownFolderPlan) -> [MarkdownFolderEntryKind] {
    plan.entries.map(\.kind)
}

@Test func folderPlanIsDeterministicWithExpectedTreeAndManifest() {
    let workspaces = [
        folderRecord(folderRecordID, keys: [.host(name: "example.com")]),
        folderRecord(folderUnusedRecordID, keys: [.host(name: "unused.test")]),
    ]
    let rules = [QueryRule(host: "example.com", key: "v")]
    let notes = [
        folderNote(
            "001",
            workspaceOverride: folderRecordID,
            text: "Standalone thought\nInbox body #Zeta #alpha",
            created: 0,
            updated: 100
        ),
        folderNote(
            "002",
            anchor: folderWeb("/", scope: .site),
            text: "Site note\nSite body #site",
            created: 100
        ),
        folderNote(
            "003",
            anchor: folderWeb("/", host: "other.test", scope: .site),
            workspaceOverride: folderRecordID,
            text: "Other site\nOther body",
            created: 100
        ),
        folderNote(
            "004",
            anchor: folderWeb("/a", scope: .prefix(path: "/a")),
            text: "Prefix note\nPrefix body",
            created: 200
        ),
        folderNote(
            "005",
            anchor: folderWeb("/a", scope: .page),
            text: "Exact a\nExact body",
            created: 300
        ),
        folderNote(
            "006",
            anchor: folderWeb("/a/b", scope: .page),
            text: "Child page\nChild body",
            created: 400
        ),
        folderNote(
            "007",
            anchor: folderWeb("/a/b", query: "v=1", scope: .page),
            text: "Query 1\nQuery body 1",
            created: 500
        ),
        folderNote(
            "008",
            anchor: folderWeb("/a/b", query: "v=2", scope: .page),
            text: "Query 2\nQuery body 2",
            created: 600
        ),
        folderNote(
            "009",
            anchor: folderWeb("/c", scope: .page),
            text: "C page\nC body",
            created: 700
        ),
    ]

    let plan = MarkdownFolderExport.plan(
        destination: .record(folderRecordID),
        notes: notes,
        workspaces: workspaces,
        queryRules: rules
    )
    let repeated = MarkdownFolderExport.plan(
        destination: .record(folderRecordID),
        notes: notes.reversed(),
        workspaces: workspaces.reversed(),
        queryRules: rules
    )

    #expect(plan == repeated)
    #expect(folderPaths(plan) == [
        "manifest.json",
        "not-attached.md",
        "example-com/site.md",
        "example-com/a/prefix.md",
        "example-com/a/page.md",
        "example-com/a/b/page.md",
        "example-com/a/b/page--2.md",
        "example-com/a/b/page--3.md",
        "example-com/c/page.md",
        "other-test/site.md",
    ])
    #expect(folderKinds(plan) == [
        .manifest,
        .notAttached,
        .site,
        .prefix,
        .page,
        .page,
        .page,
        .page,
        .page,
        .site,
    ])
    #expect(plan.entries[0].pathComponents == ["manifest.json"])
    #expect(plan.manifest == plan.entries[0].data)

    let manifest = folderText(plan, "manifest.json") ?? ""
    #expect(manifest.hasPrefix("{\n  \"entries\": [\n"))
    #expect(manifest.contains("      \"kind\": \"manifest\",\n      \"path\": \"manifest.json\""))
    #expect(manifest.contains("      \"kind\": \"not-attached\",\n      \"path\": \"not-attached.md\""))
    #expect(manifest.contains("      \"kind\": \"prefix\",\n      \"path\": \"example-com/a/prefix.md\""))
    #expect(manifest.contains("      \"kind\": \"page\",\n      \"path\": \"example-com/a/b/page--3.md\""))
    #expect(manifest.hasSuffix("  ],\n  \"version\": 1\n}\n"))
    #expect(!manifest.contains("http://"))
    #expect(!manifest.contains("https://"))
    #expect(!manifest.contains("canary"))

    let prefixBody = folderText(plan, "example-com/a/prefix.md") ?? ""
    let exactBody = folderText(plan, "example-com/a/page.md") ?? ""
    let childBody = folderText(plan, "example-com/a/b/page.md") ?? ""
    #expect(prefixBody.contains("Prefix note"))
    #expect(!prefixBody.contains("Exact a"))
    #expect(exactBody.contains("Exact a"))
    #expect(!exactBody.contains("Prefix note"))
    #expect(!exactBody.contains("Child page"))
    #expect(childBody.contains("Child page"))
    #expect(!childBody.contains("Prefix note"))
    #expect(!childBody.contains("Query 1"))

    let notAttached = folderText(plan, "not-attached.md") ?? ""
    #expect(notAttached.contains("Standalone thought"))

    let queryTitles = [
        folderText(plan, "example-com/a/b/page.md") ?? "",
        folderText(plan, "example-com/a/b/page--2.md") ?? "",
        folderText(plan, "example-com/a/b/page--3.md") ?? "",
    ]
    #expect(queryTitles[0].contains("Child page"))
    #expect(queryTitles[1].contains("Query 1"))
    #expect(queryTitles[2].contains("Query 2"))
}

@Test func emptyWorkspacePlanHasOnlyExactManifest() {
    let plan = MarkdownFolderExport.plan(
        destination: .inbox,
        notes: [],
        workspaces: []
    )
    let expected = """
    {
      "entries": [
        {
          "kind": "manifest",
          "path": "manifest.json"
        }
      ],
      "version": 1
    }

    """
    #expect(folderPaths(plan) == ["manifest.json"])
    #expect(folderKinds(plan) == [.manifest])
    #expect(folderText(plan, "manifest.json") == expected)
    #expect(plan.manifest == plan.entries[0].data)
}

@Test func planExcludesTrashedAndEphemeralButIncludesExcludedAndCollapsed() {
    let workspaces = [folderRecord(folderRecordID, keys: [])]
    let notes = [
        folderNote(
            "001",
            anchor: folderWeb("/shown"),
            workspaceOverride: folderRecordID,
            text: "Trashed note\nTrashed body",
            trashedAt: 10,
            created: 10
        ),
        folderNote(
            "002",
            anchor: folderWeb("/shown"),
            workspaceOverride: folderRecordID,
            text: "Ephemeral note\nEphemeral body",
            ephemeral: true,
            created: 20
        ),
        folderNote(
            "003",
            anchor: folderWeb("/shown"),
            workspaceOverride: folderRecordID,
            text: "Kept for export\nVisible body #tag",
            excludedFromAgent: true,
            created: 0
        ),
        folderNote(
            "004",
            anchor: folderWeb("/shown"),
            workspaceOverride: folderRecordID,
            text: "Collapsed note\nCollapsed body",
            collapsed: true,
            hidden: true,
            created: 1
        ),
    ]

    let plan = MarkdownFolderExport.plan(
        destination: .record(folderRecordID),
        notes: notes,
        workspaces: workspaces
    )

    #expect(folderPaths(plan) == [
        "manifest.json",
        "example-com/shown/page.md",
    ])
    let body = folderText(plan, "example-com/shown/page.md") ?? ""
    #expect(body.contains("Kept for export"))
    #expect(body.contains("Collapsed note"))
    #expect(body.contains("keep away from AI"))
    #expect(body.contains("collapsed"))
    #expect(!body.contains("Trashed note"))
    #expect(!body.contains("Ephemeral note"))
}

@Test func folderNamesAreSafeBoundedSlugsWithDeterministicCollisions() {
    let workspaces = [folderRecord(folderSlugRecordID, keys: [])]
    let longPath1 = "/" + String(repeating: "a", count: 100) + "1"
    let longPath2 = "/" + String(repeating: "a", count: 100) + "2"
    let notes = [
        folderNote(
            "001",
            anchor: folderWeb("/A", host: "a-b.com"),
            workspaceOverride: folderSlugRecordID,
            text: "Upper sibling",
            created: 10
        ),
        folderNote(
            "002",
            anchor: folderWeb("/a", host: "a-b.com"),
            workspaceOverride: folderSlugRecordID,
            text: "Lower sibling",
            created: 20
        ),
        folderNote(
            "003",
            anchor: folderWeb("/", host: "a.b.com"),
            workspaceOverride: folderSlugRecordID,
            text: "Host collision",
            created: 30
        ),
        folderNote(
            "004",
            anchor: folderWeb("/%2e%2e/secret", host: "München.Example"),
            workspaceOverride: folderSlugRecordID,
            text: "Encoded traversal",
            created: 40
        ),
        folderNote(
            "005",
            anchor: folderWeb("/..", host: "München.Example"),
            workspaceOverride: folderSlugRecordID,
            text: "Dot segment",
            created: 50
        ),
        folderNote(
            "006",
            anchor: folderWeb(longPath1, host: "München.Example"),
            workspaceOverride: folderSlugRecordID,
            text: "Long first",
            created: 60
        ),
        folderNote(
            "007",
            anchor: folderWeb(longPath2, host: "München.Example"),
            workspaceOverride: folderSlugRecordID,
            text: "Long second",
            created: 70
        ),
        folderNote(
            "008",
            anchor: folderWeb("/page", host: "München.Example"),
            workspaceOverride: folderSlugRecordID,
            text: "Page segment",
            created: 80
        ),
        folderNote(
            "009",
            anchor: folderWeb("/日本語", host: "München.Example"),
            workspaceOverride: folderSlugRecordID,
            text: "Unicode segment",
            created: 90
        ),
    ]

    let plan = MarkdownFolderExport.plan(
        destination: .record(folderSlugRecordID),
        notes: notes,
        workspaces: workspaces
    )
    let paths = folderPaths(plan)

    #expect(paths.contains("manifest.json"))
    #expect(paths.contains("a-b-com/a/page.md"))
    #expect(paths.contains("a-b-com/a-2/page.md"))
    #expect(paths.contains("a-b-com-2/page.md"))
    #expect(paths.contains("munchen-example/2e-2e/secret/page.md"))
    #expect(paths.contains("munchen-example/page/page.md"))
    #expect(paths.contains("munchen-example/page-2/page.md"))
    #expect(paths.contains("munchen-example/page-3/page.md"))
    #expect(!paths.contains { $0.contains("..") || $0.contains("%") || $0.contains("\\") })
    #expect(paths.allSatisfy { !$0.hasPrefix("/") })

    let longComponents = paths
        .filter { $0.hasPrefix("munchen-example/aaaa") }
        .map { String($0.split(separator: "/")[1]) }
    #expect(longComponents.count == 2)
    #expect(longComponents.allSatisfy { $0.count <= 48 })
    #expect(Set(longComponents).count == 2)
    #expect(longComponents.contains(String(repeating: "a", count: 48)))

    for entry in plan.entries where entry.kind != .manifest {
        for component in entry.pathComponents.dropLast() {
            #expect(!component.isEmpty)
            #expect(component != ".")
            #expect(component != "..")
            #expect(component.count <= 48)
            #expect(component.unicodeScalars.allSatisfy { scalar in
                (scalar.value >= 0x61 && scalar.value <= 0x7A)
                    || (scalar.value >= 0x30 && scalar.value <= 0x39)
                    || scalar.value == 0x2D
            })
        }
    }
}

@Test func frontMatterIsOptInEscapedSortedAndDateOrdered() {
    let customTitle = "Ops \"A\" \\ B\u{1}\nC"
    let workspaces = [
        folderRecord(
            folderFrontMatterRecordID,
            title: customTitle,
            keys: [.host(name: "example.com")]
        )
    ]
    let notes = [
        folderNote(
            "001",
            workspaceOverride: folderFrontMatterRecordID,
            text: "Alpha \"quoted\" \\ path\tend #Beta #alpha\nBody one",
            created: 0,
            updated: 3 * 86_400
        ),
        folderNote(
            "002",
            anchor: folderWeb("/p", scope: .site),
            workspaceOverride: folderFrontMatterRecordID,
            text: "Second\nBody two #beta #ALPHA #zeta",
            created: 86_400,
            updated: 2 * 86_400
        ),
    ]

    let document = CompiledDocument.workspace(
        destination: .record(folderFrontMatterRecordID),
        notes: notes,
        workspaces: workspaces
    )
    let defaultRendered = MarkdownRenderer.render(document)
    let disabled = MarkdownRenderer.render(
        document,
        options: MarkdownExportOptions(includeFrontMatter: false)
    )
    let enabled = MarkdownRenderer.render(
        document,
        options: MarkdownExportOptions(includeFrontMatter: true)
    )
    let expectedPrefix = #"""
    ---
    title: "Ops \"A\" \\ B\u0001\nC"
    workspace: "Ops \"A\" \\ B\u0001\nC"
    tags: ["ALPHA", "Beta", "zeta"]
    created: "2001-01-01"
    updated: "2001-01-04"
    ---
    """# + "\n"

    #expect(disabled == defaultRendered)
    #expect(enabled == expectedPrefix + defaultRendered)
    #expect(enabled == MarkdownRenderer.render(
        document,
        options: MarkdownExportOptions(includeFrontMatter: true)
    ))
    #expect(!defaultRendered.hasPrefix("---"))
    #expect(String(enabled.dropFirst(expectedPrefix.count)) == defaultRendered)

    let empty = CompiledDocument(
        scope: .workspace(.inbox),
        title: "Empty",
        sections: []
    )
    let emptyFrontMatter = MarkdownRenderer.render(
        empty,
        options: MarkdownExportOptions(includeFrontMatter: true)
    )
    #expect(emptyFrontMatter == """
    ---
    title: "Empty"
    workspace: "Inbox"
    tags: []
    ---
    # Empty

    """)
}

@Test func folderFrontMatterCoversEveryFileAndOmitsRawURLs() {
    let sourceCanary = "https://raw-source-canary.invalid/secret"
    let tabCanary = "https://raw-tab-canary.invalid/secret2"
    let workspaces = [
        folderRecord(
            folderCanaryRecordID,
            title: "Research",
            keys: [.host(name: "example.com")]
        )
    ]
    let notes = [
        folderNote(
            "001",
            anchor: folderWeb("/a"),
            workspaceOverride: folderCanaryRecordID,
            text: "Page note\nPage body #tag",
            source: NoteSource(url: sourceCanary),
            created: 0,
            updated: 2 * 86_400
        ),
        folderNote(
            "002",
            anchor: folderWeb("/", scope: .site),
            workspaceOverride: folderCanaryRecordID,
            text: "Site note\nSite body #site",
            source: NoteSource(url: sourceCanary),
            created: 86_400
        ),
        folderNote(
            "003",
            anchor: folderWeb("/ignored"),
            tab: folderTab(lastURL: tabCanary),
            workspaceOverride: folderCanaryRecordID,
            text: "Tab note\nTab body",
            source: NoteSource(url: sourceCanary),
            created: 2 * 86_400
        ),
    ]

    let plain = MarkdownFolderExport.plan(
        destination: .record(folderCanaryRecordID),
        notes: notes,
        workspaces: workspaces,
        options: MarkdownExportOptions(includeFrontMatter: false)
    )
    let withFrontMatter = MarkdownFolderExport.plan(
        destination: .record(folderCanaryRecordID),
        notes: notes,
        workspaces: workspaces,
        options: MarkdownExportOptions(includeFrontMatter: true)
    )
    let repeated = MarkdownFolderExport.plan(
        destination: .record(folderCanaryRecordID),
        notes: notes.reversed(),
        workspaces: workspaces.reversed(),
        options: MarkdownExportOptions(includeFrontMatter: true)
    )

    #expect(withFrontMatter == repeated)
    #expect(folderPaths(withFrontMatter) == folderPaths(plain))
    #expect(folderKinds(withFrontMatter) == folderKinds(plain))

    for (plainEntry, entry) in zip(plain.entries, withFrontMatter.entries) {
        if entry.kind == .manifest {
            #expect(entry.data == plainEntry.data)
            continue
        }
        let plainText = folderText(plainEntry)
        let text = folderText(entry)
        #expect(text.hasPrefix("---\n"))
        #expect(text.hasSuffix(plainText))
        let frontMatterEnd = text.range(of: "\n---\n")
        let frontMatter = frontMatterEnd.map { String(text[..<$0.lowerBound]) } ?? ""
        let body = frontMatterEnd.map { String(text[$0.upperBound...]) } ?? ""
        #expect(body == plainText)
        #expect(frontMatter.contains("title: \""))
        #expect(frontMatter.contains("workspace: \"Research\""))
        #expect(frontMatter.contains("tags: ["))
        switch entry.kind {
        case .page:
            #expect(frontMatter.contains("created: \"2001-01-01\""))
            #expect(frontMatter.contains("updated: \"2001-01-03\""))
        case .site:
            #expect(frontMatter.contains("created: \"2001-01-02\""))
            #expect(frontMatter.contains("updated: \"2001-01-02\""))
        case .notAttached:
            #expect(frontMatter.contains("created: \"2001-01-03\""))
            #expect(frontMatter.contains("updated: \"2001-01-03\""))
        case .manifest, .prefix:
            break
        }
        #expect(!frontMatter.contains("http://"))
        #expect(!frontMatter.contains("https://"))
        #expect(!frontMatter.contains(sourceCanary))
        #expect(!frontMatter.contains(tabCanary))

        if entry.kind == .page {
            #expect(frontMatter.contains("page: \"example.com/a\""))
        } else {
            #expect(!frontMatter.contains("page:"))
        }
    }

    let manifest = folderText(withFrontMatter, "manifest.json") ?? ""
    #expect(!manifest.contains("http://"))
    #expect(!manifest.contains("https://"))
    #expect(!manifest.contains(sourceCanary))
    #expect(!manifest.contains(tabCanary))
    #expect(manifest.contains("\"path\": \"example-com/a/page.md\""))
    #expect(manifest.contains("\"path\": \"example-com/site.md\""))
    #expect(manifest.contains("\"path\": \"not-attached.md\""))

    let exactFrontMatter = folderText(withFrontMatter, "example-com/a/page.md") ?? ""
    #expect(exactFrontMatter.contains("page: \"example.com/a\""))
    #expect(exactFrontMatter.contains("title: \"example.com/a\""))
}
