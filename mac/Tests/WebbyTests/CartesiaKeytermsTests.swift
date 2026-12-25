import Foundation
import Testing
import WebbyCore
@testable import Webby

private let workspaceID = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
private let secondWorkspaceID = UUID(uuidString: "00000000-0000-0000-0000-0000000000A2")!

private func note(
    anchor: Anchor? = nil,
    tab: TabBinding? = nil,
    workspaceOverride: UUID? = nil,
    text: String = "",
    trashedAt: Date? = nil,
    excludedFromAgent: Bool = false,
    ephemeral: Bool = false
) -> Note {
    Note(
        anchor: anchor,
        tab: tab,
        workspaceOverride: workspaceOverride,
        text: text,
        frame: NoteFrame(x: 0, y: 0, width: 320, height: 240),
        placement: .window,
        trashedAt: trashedAt,
        excludedFromAgent: excludedFromAgent,
        ephemeral: ephemeral
    )
}

private func webAnchor(_ host: String) -> Anchor {
    .web(page: PageURL(host: host, path: "/a"), scope: .page)
}

private func record(
    id: UUID = workspaceID,
    title: String? = nil,
    keys: [WorkspaceKey]
) -> WorkspaceRecord {
    WorkspaceRecord(
        id: id,
        title: title,
        keys: keys,
        createdAt: Date(timeIntervalSinceReferenceDate: 0)
    )
}

private func tab() -> TabBinding {
    TabBinding(
        browser: "chrome",
        profile: "Default",
        session: "session-1",
        tabID: 7,
        windowID: 2,
        index: 1,
        lastURL: "https://navigated.example.com/elsewhere"
    )
}

@Test func recordTitleIsUsedAndTrimmed() {
    let workspaces = [record(title: "  Work Notes  ", keys: [.host(name: "example.com")])]
    let target = note(anchor: webAnchor("example.com"))

    let terms = CartesiaKeyterms.extract(
        targetNote: target,
        notes: [target],
        workspaces: workspaces
    )
    #expect(terms == ["Work Notes"])
}

@Test func implicitKeysUseDisplayNamesAndInboxUsesInbox() throws {
    let hostTarget = note(anchor: webAnchor("example.com"))
    #expect(
        CartesiaKeyterms.extract(targetNote: hostTarget, notes: [hostTarget], workspaces: [])
            == ["example.com"]
    )

    let appTarget = note(anchor: .app(bundleID: "com.example.Notes"))
    #expect(
        CartesiaKeyterms.extract(targetNote: appTarget, notes: [appTarget], workspaces: [])
            == ["com.example.Notes"]
    )

    let filePage = try #require(PageURL(string: "file:///tmp/note.txt", queryRules: []))
    let filesTarget = note(anchor: .web(page: filePage, scope: .page))
    #expect(
        CartesiaKeyterms.extract(targetNote: filesTarget, notes: [filesTarget], workspaces: [])
            == ["Local files"]
    )

    let tabsTarget = note(tab: tab())
    #expect(
        CartesiaKeyterms.extract(targetNote: tabsTarget, notes: [tabsTarget], workspaces: [])
            == ["Tabs without a page"]
    )

    let inboxTarget = note()
    #expect(
        CartesiaKeyterms.extract(targetNote: inboxTarget, notes: [inboxTarget], workspaces: [])
            == ["Inbox"]
    )
}

@Test func recordTitleFallsBackToSortedUniqueKeyNamesThenWorkspace() {
    let keyed = record(
        title: "   ",
        keys: [
            .host(name: "zeta.example"),
            .host(name: "alpha.example"),
            .host(name: "beta.example"),
            .host(name: "alpha.example"),
        ]
    )
    let target = note(anchor: webAnchor("alpha.example"))
    #expect(
        CartesiaKeyterms.extract(targetNote: target, notes: [target], workspaces: [keyed])
            == ["alpha.example · beta.example · zeta.example"]
    )

    let empty = record(title: nil, keys: [])
    let overrideTarget = note(workspaceOverride: workspaceID)
    #expect(
        CartesiaKeyterms.extract(targetNote: overrideTarget, notes: [overrideTarget], workspaces: [empty])
            == ["Workspace"]
    )
}

@Test func tagsAreRankedByCountThenCaseInsensitiveName() {
    let workspaces = [record(title: "Work", keys: [.host(name: "example.com")])]
    let target = note(anchor: webAnchor("example.com"), text: "#common #zebra #alpha")
    let notes = [
        target,
        note(anchor: webAnchor("example.com"), text: "#common #beta #alpha"),
        note(anchor: webAnchor("example.com"), text: "#common"),
    ]

    let terms = CartesiaKeyterms.extract(
        targetNote: target,
        notes: notes,
        workspaces: workspaces
    )
    #expect(terms == ["Work", "common", "alpha", "beta", "zebra"])
}

@Test func tagsFromOtherWorkspacesAreExcludedAndOverridesResolve() {
    let first = record(title: "A", keys: [.host(name: "a.example")])
    let second = record(id: secondWorkspaceID, title: "B", keys: [.host(name: "b.example")])
    let target = note(anchor: webAnchor("a.example"), text: "#shared")
    let notes = [
        target,
        note(anchor: webAnchor("a.example"), text: "#shared #onlya"),
        note(anchor: webAnchor("b.example"), text: "#onlyb"),
        note(workspaceOverride: workspaceID, text: "#overridden"),
    ]

    let terms = CartesiaKeyterms.extract(
        targetNote: target,
        notes: notes,
        workspaces: [first, second]
    )
    #expect(terms == ["A", "shared", "onlya", "overridden"])
}

@Test func topTagsAreCappedAtTwenty() {
    let workspaces = [record(title: "Notes", keys: [.host(name: "example.com")])]
    let tagText = (0..<25).map { String(format: "#tag%02d", $0) }.joined(separator: " ")
    let target = note(anchor: webAnchor("example.com"), text: tagText)

    let terms = CartesiaKeyterms.extract(
        targetNote: target,
        notes: [target],
        workspaces: workspaces
    )
    #expect(terms.count == 21)
    #expect(terms.first == "Notes")
    #expect(Array(terms.dropFirst()) == (0..<20).map { "tag\(String(format: "%02d", $0))" })
}

@Test func ineligibleNotesNeverContributeTags() {
    let workspaces = [record(title: "Work", keys: [.host(name: "example.com")])]
    let target = note(anchor: webAnchor("example.com"), text: "#eligible #both")
    let notes = [
        target,
        note(anchor: webAnchor("example.com"), text: "#both"),
        note(anchor: webAnchor("example.com"), text: "#secret #both", excludedFromAgent: true),
        note(
            anchor: webAnchor("example.com"),
            text: "#trashy #both",
            trashedAt: Date(timeIntervalSinceReferenceDate: 1)
        ),
        note(anchor: webAnchor("example.com"), text: "#ephemeral #both", ephemeral: true),
    ]

    let terms = CartesiaKeyterms.extract(
        targetNote: target,
        notes: notes,
        workspaces: workspaces
    )
    #expect(terms == ["Work", "both", "eligible"])
}

@Test func ineligibleOrDisabledTargetsReturnNoTerms() {
    let workspaces = [record(title: "Work", keys: [.host(name: "example.com")])]
    let excluded = note(anchor: webAnchor("example.com"), text: "#work", excludedFromAgent: true)
    let trashed = note(
        anchor: webAnchor("example.com"),
        text: "#work",
        trashedAt: Date(timeIntervalSinceReferenceDate: 1)
    )
    let ephemeral = note(anchor: webAnchor("example.com"), text: "#work", ephemeral: true)

    for target in [excluded, trashed, ephemeral] {
        #expect(
            CartesiaKeyterms.extract(targetNote: target, notes: [target], workspaces: workspaces).isEmpty
        )
    }

    let eligible = note(anchor: webAnchor("example.com"), text: "#work")
    #expect(
        CartesiaKeyterms.extract(
            targetNote: eligible,
            notes: [eligible],
            workspaces: workspaces,
            enabled: false
        ).isEmpty
    )
}

@Test func duplicateTitleAndTagsAreDeduplicatedCaseInsensitively() {
    let workspaces = [record(title: "Swift", keys: [.host(name: "example.com")])]
    let target = note(anchor: webAnchor("example.com"), text: "#swift #SWIFT #other")

    let terms = CartesiaKeyterms.extract(
        targetNote: target,
        notes: [target],
        workspaces: workspaces
    )
    #expect(terms == ["Swift", "other"])
}

@Test func sameTagKeyPicksSmallestNameAndIsOrderIndependent() {
    let target = note()
    let first = note(text: "#Swift")
    let second = note(text: "#swift")
    let notes = [target, first, second]

    let forward = CartesiaKeyterms.extract(
        targetNote: target,
        notes: notes,
        workspaces: []
    )
    let reversed = CartesiaKeyterms.extract(
        targetNote: target,
        notes: Array(notes.reversed()),
        workspaces: []
    )
    #expect(forward == ["Inbox", "Swift"])
    #expect(reversed == forward)
}

@Test func resultIsDeterministicForShuffledInputOrder() {
    let workspaces = [record(title: "Work", keys: [.host(name: "example.com")])]
    let target = note(anchor: webAnchor("example.com"))
    let notes = [
        target,
        note(anchor: webAnchor("example.com"), text: "#zeta #alpha"),
        note(anchor: webAnchor("example.com"), text: "#beta #alpha"),
        note(anchor: webAnchor("example.com"), text: "#zeta #beta"),
    ]

    let forward = CartesiaKeyterms.extract(
        targetNote: target,
        notes: notes,
        workspaces: workspaces
    )
    let reversed = CartesiaKeyterms.extract(
        targetNote: target,
        notes: Array(notes.reversed()),
        workspaces: workspaces
    )
    #expect(forward == ["Work", "alpha", "beta", "zeta"])
    #expect(reversed == forward)
}

@Test func emptyNotesStillReturnsTheTitleForAnEligibleTarget() {
    let target = note()
    #expect(CartesiaKeyterms.extract(targetNote: target, notes: [], workspaces: []) == ["Inbox"])
}

@Test func termCapsStopBeforeAddingExceedingTerm() {
    #expect(CartesiaKeyterms.maxTerms == 100)
    #expect(CartesiaKeyterms.maxCharacters == 1_200)
    #expect(CartesiaKeyterms.maxTags == 20)

    let many = CartesiaKeyterms.cappedTerms((0..<150).map { "term\($0)" })
    #expect(many.count == 100)
    #expect(many.last == "term99")

    let long = CartesiaKeyterms.cappedTerms([
        String(repeating: "a", count: 500),
        String(repeating: "b", count: 500),
        String(repeating: "c", count: 300),
    ])
    #expect(long.count == 2)
    #expect(long.joined(separator: ",").count == 1_001)

    #expect(CartesiaKeyterms.cappedTerms(["  one  ", "   ", "two"]) == ["one", "two"])
}

@Test func extractAppliesCharacterCapToTitleAndTags() {
    let workspaces = [record(title: "W", keys: [.host(name: "example.com")])]
    let longTags = (0..<20).map { index in
        "#" + String(repeating: "a", count: 100) + String(format: "%02d", index)
    }
    let target = note(anchor: webAnchor("example.com"), text: longTags.joined(separator: " "))

    let terms = CartesiaKeyterms.extract(
        targetNote: target,
        notes: [target],
        workspaces: workspaces
    )
    #expect(terms.count == 12)
    #expect(terms.first == "W")
    let joined = terms.joined(separator: ",")
    #expect(joined.count <= CartesiaKeyterms.maxCharacters)
    #expect(joined.count == 1_134)
}
