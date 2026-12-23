import Foundation
import Testing
@testable import Webby
import WebbyCore

private func makeTemporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("webby-cartesia-consent-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@MainActor
@Suite("CartesiaConsent")
struct CartesiaConsentTests {
    private let requiredSentence = "You're using AI speech processing by Cartesia. Your audio and the spoken part of answers are recorded and may be shared with Cartesia and its third-party AI providers."

    @Test func disclosureConstantHasRequiredSentenceAndHTTPSOptOutURL() {
        #expect(CartesiaConsent.currentVersion == 1)
        #expect(CartesiaConsent.disclosureText.contains(requiredSentence))
        #expect(CartesiaConsent.disclosureText.contains("keyterms"))
        #expect(CartesiaConsent.disclosureText.contains("Anthropic"))
        #expect(CartesiaConsent.optOutURL.scheme?.lowercased() == "https")
        #expect(CartesiaConsent.optOutURL.host != nil)
    }

    @Test func missingVersionRequiresConsentAndPresentsSheet() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("settings.json")
        let store = SettingsStore(fileURL: fileURL)
        let model = CartesiaConsentModel(settings: store)

        #expect(!model.hasAcceptedConsent)
        #expect(!model.isPresented)
        #expect(model.requiresConsent())
        #expect(!model.requestConsentIfNeeded())
        #expect(model.isPresented)
        #expect(model.problemMessage == nil)
        #expect(!model.hasAcceptedConsent)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    @Test func acceptedVersionNeedsNoPresentation() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("settings.json")
        let store = SettingsStore(fileURL: fileURL)
        var accepted = Settings.default
        accepted.cartesiaConsentVersion = CartesiaConsent.currentVersion
        try store.replace(accepted)

        let model = CartesiaConsentModel(settings: store)

        #expect(model.hasAcceptedConsent)
        #expect(!model.requiresConsent())
        #expect(model.requestConsentIfNeeded())
        #expect(!model.isPresented)
        #expect(model.hasAcceptedConsent)
    }

    @Test func acceptPersistsVersionAndReloadsAsAccepted() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("settings.json")
        let store = SettingsStore(fileURL: fileURL)
        let model = CartesiaConsentModel(settings: store)
        #expect(!model.requestConsentIfNeeded())

        #expect(model.accept())
        #expect(model.hasAcceptedConsent)
        #expect(!model.isPresented)
        #expect(model.problemMessage == nil)
        #expect(!model.isSaving)
        #expect(!model.requiresConsent())
        #expect(store.settings.cartesiaConsentVersion == CartesiaConsent.currentVersion)

        let reloaded = SettingsStore(fileURL: fileURL)
        #expect(reloaded.settings == store.settings)
        #expect(reloaded.settings.cartesiaConsentVersion == CartesiaConsent.currentVersion)
        #expect(CartesiaConsent.isAccepted(in: reloaded.settings))
    }

    @Test func declineAndCancelDoNotWriteConsent() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("settings.json")
        let store = SettingsStore(fileURL: fileURL)
        let model = CartesiaConsentModel(settings: store)

        #expect(!model.requestConsentIfNeeded())
        model.decline()
        #expect(!model.isPresented)
        #expect(model.problemMessage == nil)
        #expect(!model.hasAcceptedConsent)
        #expect(model.requiresConsent())
        #expect(store.settings == Settings.default)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))

        #expect(!model.requestConsentIfNeeded())
        model.cancel()
        #expect(!model.isPresented)
        #expect(model.problemMessage == nil)
        #expect(!model.hasAcceptedConsent)
        #expect(model.requiresConsent())
        #expect(store.settings == Settings.default)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    @Test func failedPersistenceLeavesConsentUnacceptedAndFileUntouched() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("settings.json")
        let original = Data("""
        {
          "version" : 4,
          "settings" : {
            "globalSkinID" : "future"
          }
        }
        """.utf8)
        try original.write(to: fileURL)

        let store = SettingsStore(fileURL: fileURL)
        #expect(store.mode != .writable)
        #expect(store.settings == Settings.default)
        let model = CartesiaConsentModel(settings: store)
        #expect(!model.requestConsentIfNeeded())

        #expect(!model.accept())
        #expect(!model.hasAcceptedConsent)
        #expect(model.isPresented)
        #expect(model.problemMessage != nil)
        #expect(!model.isSaving)
        #expect(model.requiresConsent())
        #expect(store.settings == Settings.default)
        #expect(store.settings.cartesiaConsentVersion == nil)
        #expect(try Data(contentsOf: fileURL) == original)
    }

    @Test func olderStoredVersionRequiresReconsentAndAcceptUpdatesIt() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("settings.json")
        let seed = SettingsStore(fileURL: fileURL)
        var older = Settings.default
        older.cartesiaConsentVersion = CartesiaConsent.currentVersion - 1
        try seed.replace(older)

        let store = SettingsStore(fileURL: fileURL)
        let model = CartesiaConsentModel(settings: store)
        #expect(model.requiresConsent())
        #expect(!model.hasAcceptedConsent)
        #expect(!model.requestConsentIfNeeded())
        #expect(model.isPresented)

        #expect(model.accept())
        #expect(model.hasAcceptedConsent)
        #expect(!model.requiresConsent())
        #expect(!model.isPresented)
        #expect(SettingsStore(fileURL: fileURL).settings.cartesiaConsentVersion == CartesiaConsent.currentVersion)
    }

    @Test func declineForNewerDisclosureKeepsOlderAcceptedVersion() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("settings.json")
        let seed = SettingsStore(fileURL: fileURL)
        var older = Settings.default
        let oldVersion = CartesiaConsent.currentVersion - 1
        older.cartesiaConsentVersion = oldVersion
        try seed.replace(older)

        let store = SettingsStore(fileURL: fileURL)
        let model = CartesiaConsentModel(settings: store)
        #expect(!model.requestConsentIfNeeded())
        model.decline()

        #expect(!model.isPresented)
        #expect(!model.hasAcceptedConsent)
        #expect(model.requiresConsent())
        #expect(store.settings.cartesiaConsentVersion == oldVersion)
        #expect(SettingsStore(fileURL: fileURL).settings.cartesiaConsentVersion == oldVersion)
    }

    @Test func refreshReadsExternalSettingsChanges() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("settings.json")
        let store = SettingsStore(fileURL: fileURL)
        let model = CartesiaConsentModel(settings: store)
        #expect(!model.hasAcceptedConsent)
        #expect(model.requiresConsent())

        var updated = store.settings
        updated.cartesiaConsentVersion = CartesiaConsent.currentVersion
        try store.replace(updated)
        #expect(!model.hasAcceptedConsent)

        model.refresh()
        #expect(model.hasAcceptedConsent)
        #expect(!model.requiresConsent())

        updated.cartesiaConsentVersion = nil
        try store.replace(updated)
        model.refresh()
        #expect(!model.hasAcceptedConsent)
        #expect(model.requiresConsent())
    }
}
