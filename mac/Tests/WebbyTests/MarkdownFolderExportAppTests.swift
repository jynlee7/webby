import Foundation
import Testing
@testable import Webby
import WebbyCore

private let folderAppNow = Date(timeIntervalSince1970: 1_800_000_000)

private struct FolderAppWriteError: LocalizedError, Equatable {
    var errorDescription: String? { "injected folder write failure" }
}

private final class FolderAppFlag: @unchecked Sendable {
    var value = false
}

private func makeFolderAppDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("WebbyFolderExportApp-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func folderAppNote(
    id: UUID = UUID(),
    text: String,
    anchor: Anchor? = nil,
    workspaceOverride: UUID? = nil,
    source: NoteSource? = nil,
    tab: TabBinding? = nil,
    createdAt: Date = folderAppNow
) -> Note {
    Note(
        id: id,
        anchor: anchor,
        tab: tab,
        workspaceOverride: workspaceOverride,
        text: text,
        source: source,
        frame: NoteFrame(),
        placement: .window,
        createdAt: createdAt,
        updatedAt: createdAt
    )
}

private func folderAppTab(lastURL: String) -> TabBinding {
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

@MainActor
private func makeFolderAppNotesController(_ store: NoteStore) -> NotesController {
    let permission = AccessibilityPermission()
    let monitor = ContextMonitor(permission: permission)
    return NotesController(
        store: store,
        monitor: monitor,
        permission: permission,
        themes: .fallback,
        now: { folderAppNow }
    )
}

@MainActor
private func makeFolderAppModel(
    notes: [Note],
    workspaces: [WorkspaceRecord] = []
) throws -> (LibraryModel, URL) {
    let directory = try makeFolderAppDirectory()
    let store = NoteStore(fileURL: directory.appendingPathComponent("notes.json"))
    if !workspaces.isEmpty {
        try store.replaceWorkspaces(workspaces)
    }
    for note in notes {
        #expect(store.add(note))
    }
    let model = LibraryModel(
        controller: makeFolderAppNotesController(store),
        clock: { folderAppNow }
    )
    return (model, directory)
}

private func sampleFolderPlan() -> MarkdownFolderPlan {
    MarkdownFolderPlan(entries: [
        MarkdownFolderEntry(
            pathComponents: ["manifest.json"],
            data: Data("{\"version\":1}\n".utf8),
            kind: .manifest
        ),
        MarkdownFolderEntry(
            pathComponents: ["example-com", "docs", "page.md"],
            data: Data("# Docs\nBody\n".utf8),
            kind: .page
        ),
        MarkdownFolderEntry(
            pathComponents: ["example-com", "site.md"],
            data: Data("# Site\n".utf8),
            kind: .site
        ),
    ])
}

private func stagingNames(in parent: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: parent.path)
        .filter { $0.contains(".staging-") }
        .sorted()
}

@MainActor
@Suite struct MarkdownFolderExportAppTests {
    @Test func markdownExportDefaultsToSingleFileWithoutFrontMatter() {
        let defaults = ExportController.WorkspaceMarkdownExportRequest()
        #expect(defaults.destination == .singleFile)
        #expect(defaults.includeFrontMatter == false)
        #expect(defaults.markdownOptions == MarkdownExportOptions(includeFrontMatter: false))

        let chosen = ExportController.WorkspaceMarkdownExportRequest(
            destination: .folderPerPage,
            includeFrontMatter: true
        )
        #expect(chosen.destination == .folderPerPage)
        #expect(chosen.includeFrontMatter)
        #expect(chosen.markdownOptions == MarkdownExportOptions(includeFrontMatter: true))
    }

    @Test func workspaceFolderNameIsDeterministicAndSafe() throws {
        let recordID = UUID(uuidString: "33333333-0000-0000-0000-000000000061")!
        let record = WorkspaceRecord(
            id: recordID,
            title: "Docs Site",
            keys: [.host(name: "example.com")],
            createdAt: folderAppNow
        )
        let unsafe = WorkspaceRecord(
            id: UUID(uuidString: "44444444-0000-0000-0000-000000000062")!,
            title: "../../A/B",
            keys: [.host(name: "evil.test")],
            createdAt: folderAppNow
        )
        let snapshot = LibraryModel.ExportSnapshot(
            notes: [],
            workspaces: [record, unsafe],
            queryRules: []
        )

        #expect(
            ExportController.folderName(for: .workspace(.record(recordID)), snapshot: snapshot)
                == "webby-docs-site-workspace"
        )
        #expect(
            ExportController.folderName(for: .workspace(.inbox), snapshot: snapshot)
                == "webby-inbox-workspace"
        )
        let safe = try #require(
            ExportController.folderName(
                for: .workspace(.record(unsafe.id)),
                snapshot: snapshot
            )
        )
        #expect(safe == "webby-a-b-workspace")
        #expect(!safe.contains("/") && !safe.contains(".."))
        #expect(ExportController.folderName(for: .all, snapshot: snapshot) == nil)
    }

    @Test func markdownSingleFileFrontMatterIsOptInAndOtherFormatsAreUnchanged() throws {
        let recordID = UUID(uuidString: "55555555-0000-0000-0000-000000000063")!
        let record = WorkspaceRecord(
            id: recordID,
            title: "Docs Site",
            keys: [.host(name: "example.com")],
            createdAt: folderAppNow
        )
        let rawSourceCanary = "https://raw-source-canary.example/RAWSOURCE"
        let tabURLArgsCanary = "https://tab-canary.example/TABURL"
        let page = PageURL(host: "example.com", path: "/docs")
        let note = folderAppNote(
            text: "Heading #Tag\nBody text",
            anchor: .web(page: page, scope: .page),
            workspaceOverride: recordID,
            source: NoteSource(url: rawSourceCanary, title: "Source"),
            tab: folderAppTab(lastURL: tabURLArgsCanary)
        )
        let (model, directory) = try makeFolderAppModel(notes: [note], workspaces: [record])
        defer { try? FileManager.default.removeItem(at: directory) }
        let export = ExportController(model: model)
        let selection = LibraryExportSelection.workspace(.record(recordID))

        let defaultDocument = try export.makeDocument(selection: selection, format: .markdown)
        let expectedDocument = CompiledDocument.workspace(
            destination: .record(recordID),
            notes: [note],
            workspaces: [record],
            queryRules: QueryRules.builtIns
        )
        let expected = Data(MarkdownRenderer.render(expectedDocument).utf8)
        #expect(defaultDocument.data == expected)
        #expect(!String(decoding: defaultDocument.data, as: UTF8.self).hasPrefix("---\n"))

        let explicitOff = try export.makeDocument(
            selection: selection,
            format: .markdown,
            markdownOptions: MarkdownExportOptions(includeFrontMatter: false)
        )
        #expect(explicitOff.data == defaultDocument.data)

        let withFrontMatter = try export.makeDocument(
            selection: selection,
            format: .markdown,
            markdownOptions: MarkdownExportOptions(includeFrontMatter: true)
        )
        let withText = String(decoding: withFrontMatter.data, as: UTF8.self)
        let defaultText = String(decoding: defaultDocument.data, as: UTF8.self)
        #expect(withText.hasPrefix("---\ntitle: \"Docs Site\"\n"))
        #expect(withText.hasPrefix("---\n"))
        #expect(withText.hasSuffix(defaultText))
        #expect(!withText.contains(rawSourceCanary))
        #expect(!withText.contains(tabURLArgsCanary))
        #expect(!withText.contains("RAWSOURCE"))
        #expect(!withText.contains("TABURL"))

        let htmlDefault = try export.makeDocument(selection: selection, format: .html)
        let htmlWithOption = try export.makeDocument(
            selection: selection,
            format: .html,
            markdownOptions: MarkdownExportOptions(includeFrontMatter: true)
        )
        #expect(htmlDefault.data == htmlWithOption.data)

        let jsonDefault = try export.makeDocument(selection: selection, format: .json)
        let jsonWithOption = try export.makeDocument(
            selection: selection,
            format: .json,
            markdownOptions: MarkdownExportOptions(includeFrontMatter: true)
        )
        #expect(jsonDefault.data == jsonWithOption.data)
    }

    @Test func folderExportWritesCommittedDraftSnapshotAndManifest() async throws {
        let recordID = UUID(uuidString: "66666666-0000-0000-0000-000000000064")!
        let record = WorkspaceRecord(
            id: recordID,
            title: "Docs Site",
            keys: [.host(name: "example.com")],
            createdAt: folderAppNow
        )
        let page = PageURL(host: "example.com", path: "/docs")
        let note = folderAppNote(
            text: "Saved heading\nSaved body",
            anchor: .web(page: page, scope: .page),
            workspaceOverride: recordID
        )
        let (model, directory) = try makeFolderAppModel(notes: [note], workspaces: [record])
        defer { try? FileManager.default.removeItem(at: directory) }
        let parent = directory.appendingPathComponent("exports", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        let draft = LibraryTextDraft()
        draft.load(note: note)
        draft.text = "Draft heading\nCommitted draft body"

        var events: [String] = []
        let export = ExportController(
            model: model,
            commitDrafts: {
                events.append("commit")
                draft.commit(to: model)
            },
            snapshot: {
                events.append("snapshot")
                return model.exportSnapshot()
            },
            folderParentPicker: { name in
                events.append("parent:\(name)")
                return parent
            }
        )

        let url = try await export.exportFolder(selection: .workspace(.record(recordID)))
        let target = try #require(url)
        #expect(events == ["commit", "snapshot", "parent:webby-docs-site-workspace"])
        #expect(target == parent.appendingPathComponent("webby-docs-site-workspace", isDirectory: true))
        #expect(model.exportStatus == "Exported webby-docs-site-workspace")

        let manifestText = String(
            decoding: try Data(contentsOf: target.appendingPathComponent("manifest.json")),
            as: UTF8.self
        )
        #expect(manifestText.contains("\"path\": \"example-com/docs/page.md\""))
        #expect(manifestText.contains("\"kind\": \"page\""))

        let pageText = String(
            decoding: try Data(contentsOf: target.appendingPathComponent("example-com/docs/page.md")),
            as: UTF8.self
        )
        #expect(pageText.contains("Draft heading"))
        #expect(pageText.contains("Committed draft body"))
        #expect(!pageText.contains("Saved heading"))
        #expect(!pageText.hasPrefix("---\n"))
        #expect(try stagingNames(in: parent).isEmpty)
    }

    @Test func folderExportRefusesExistingWorkspaceFolderWithoutModifyingIt() async throws {
        let (model, directory) = try makeFolderAppModel(notes: [
            folderAppNote(text: "Inbox heading\nInbox body")
        ])
        defer { try? FileManager.default.removeItem(at: directory) }
        let parent = directory.appendingPathComponent("exports", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let existing = parent.appendingPathComponent("webby-inbox-workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        let marker = existing.appendingPathComponent("keep.txt")
        let original = Data("keep".utf8)
        try original.write(to: marker)

        var pickerCalls = 0
        let export = ExportController(
            model: model,
            folderParentPicker: { _ in
                pickerCalls += 1
                return parent
            }
        )

        do {
            _ = try await export.exportFolder(selection: .workspace(.inbox))
            Issue.record("Expected the existing workspace folder to be refused")
        } catch let error as ExportController.ExportError {
            #expect(error == .folderDestinationExists(existing))
        }

        #expect(pickerCalls == 1)
        #expect(try Data(contentsOf: marker) == original)
        #expect(FileManager.default.fileExists(atPath: existing.path))
        #expect(model.exportStatus == nil)
        #expect(try stagingNames(in: parent).isEmpty)
    }

    @Test func writerRefusesExistingFileDirectoryAndSymlinkWithoutModifyingThem() throws {
        let directory = try makeFolderAppDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = MarkdownFolderWriter()
        let plan = sampleFolderPlan()

        let fileTarget = directory.appendingPathComponent("existing-file")
        let fileData = Data("original file".utf8)
        try fileData.write(to: fileTarget)
        do {
            _ = try writer.write(plan, to: fileTarget)
            Issue.record("Expected an existing file to be refused")
        } catch let error as ExportController.ExportError {
            #expect(error == .folderDestinationExists(fileTarget))
        }
        #expect(try Data(contentsOf: fileTarget) == fileData)

        let directoryTarget = directory.appendingPathComponent("existing-directory", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryTarget, withIntermediateDirectories: true)
        let marker = directoryTarget.appendingPathComponent("keep.txt")
        let markerData = Data("existing content".utf8)
        try markerData.write(to: marker)
        do {
            _ = try writer.write(plan, to: directoryTarget)
            Issue.record("Expected an existing directory to be refused")
        } catch let error as ExportController.ExportError {
            #expect(error == .folderDestinationExists(directoryTarget))
        }
        #expect(try Data(contentsOf: marker) == markerData)

        let outside = directory.appendingPathComponent("outside.txt")
        let outsideData = Data("outside".utf8)
        try outsideData.write(to: outside)
        let symlinkTarget = directory.appendingPathComponent("existing-symlink")
        try FileManager.default.createSymbolicLink(
            atPath: symlinkTarget.path,
            withDestinationPath: outside.path
        )
        do {
            _ = try writer.write(plan, to: symlinkTarget)
            Issue.record("Expected an existing symlink to be refused")
        } catch let error as ExportController.ExportError {
            #expect(error == .folderDestinationExists(symlinkTarget))
        }
        #expect(
            try FileManager.default.destinationOfSymbolicLink(atPath: symlinkTarget.path)
                == outside.path
        )
        #expect(try Data(contentsOf: outside) == outsideData)

        let danglingDestination = directory.appendingPathComponent("missing-outside.txt")
        let danglingLink = directory.appendingPathComponent("dangling-symlink")
        try FileManager.default.createSymbolicLink(
            atPath: danglingLink.path,
            withDestinationPath: danglingDestination.path
        )
        do {
            _ = try writer.write(plan, to: danglingLink)
            Issue.record("Expected an existing dangling symlink to be refused")
        } catch let error as ExportController.ExportError {
            #expect(error == .folderDestinationExists(danglingLink))
        }
        #expect(
            try FileManager.default.destinationOfSymbolicLink(atPath: danglingLink.path)
                == danglingDestination.path
        )
        #expect(try stagingNames(in: directory).isEmpty)
    }

    @Test func writerTargetRaceBeforePublishLeavesExistingTargetUntouchedAndCleansStage() throws {
        let directory = try makeFolderAppDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("raced-target", isDirectory: true)
        let writer = MarkdownFolderWriter(beforePublish: { staging, destination in
            #expect(FileManager.default.fileExists(atPath: staging.path))
            try FileManager.default.createDirectory(
                at: destination,
                withIntermediateDirectories: false
            )
            try Data("raced".utf8).write(
                to: destination.appendingPathComponent("keep.txt")
            )
        })

        var didThrow = false
        do {
            _ = try writer.write(sampleFolderPlan(), to: target)
        } catch {
            didThrow = true
        }

        #expect(didThrow)
        #expect(try Data(contentsOf: target.appendingPathComponent("keep.txt")) == Data("raced".utf8))
        #expect(try stagingNames(in: directory).isEmpty)
    }

    @Test func writerMidWriteFailureRemovesOnlyItsOwnStage() throws {
        let directory = try makeFolderAppDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("failed-target", isDirectory: true)
        let unrelatedStage = directory.appendingPathComponent(
            ".failed-target.staging-unrelated",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: unrelatedStage, withIntermediateDirectories: true)
        let unrelatedMarker = unrelatedStage.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: unrelatedMarker)

        let writer = MarkdownFolderWriter(writeEntry: { entry, url in
            if entry.relativePath == "example-com/docs/page.md" {
                throw FolderAppWriteError()
            }
            try entry.data.write(to: url, options: .atomic)
        })

        do {
            _ = try writer.write(sampleFolderPlan(), to: target)
            Issue.record("Expected the injected entry failure to throw")
        } catch let error as FolderAppWriteError {
            #expect(error == FolderAppWriteError())
        }

        #expect(!FileManager.default.fileExists(atPath: target.path))
        #expect(try Data(contentsOf: unrelatedMarker) == Data("keep".utf8))
        #expect(try stagingNames(in: directory) == [".failed-target.staging-unrelated"])
    }

    @Test func writerCancellationBetweenEntriesAndAtPublishCleansStage() throws {
        let directory = try makeFolderAppDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let plan = sampleFolderPlan()

        let betweenTarget = directory.appendingPathComponent("cancel-between", isDirectory: true)
        let betweenFlag = FolderAppFlag()
        let betweenWriter = MarkdownFolderWriter(
            isCancelled: { betweenFlag.value },
            writeEntry: { entry, url in
                try entry.data.write(to: url, options: .atomic)
                if entry.relativePath == "manifest.json" {
                    betweenFlag.value = true
                }
            }
        )
        do {
            _ = try betweenWriter.write(plan, to: betweenTarget)
            Issue.record("Expected cancellation between entries")
        } catch is CancellationError {
            // Expected.
        }
        #expect(!FileManager.default.fileExists(atPath: betweenTarget.path))
        #expect(try stagingNames(in: directory).isEmpty)

        let publishTarget = directory.appendingPathComponent("cancel-publish", isDirectory: true)
        let publishFlag = FolderAppFlag()
        let publishWriter = MarkdownFolderWriter(
            isCancelled: { publishFlag.value },
            beforePublish: { staging, _ in
                #expect(FileManager.default.fileExists(atPath: staging.path))
                publishFlag.value = true
            }
        )
        do {
            _ = try publishWriter.write(plan, to: publishTarget)
            Issue.record("Expected cancellation immediately before publish")
        } catch is CancellationError {
            // Expected.
        }
        #expect(!FileManager.default.fileExists(atPath: publishTarget.path))
        #expect(try stagingNames(in: directory).isEmpty)
    }
}
