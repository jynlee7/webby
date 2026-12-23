import Foundation
import Testing
@testable import Webby
import WebbyCore

private func makeTemporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("webby-voice-settings-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func httpResponse(_ status: Int) -> HTTPURLResponse {
    HTTPURLResponse(
        url: URL(string: "https://api.cartesia.ai/voices")!,
        statusCode: status,
        httpVersion: nil,
        headerFields: nil
    )!
}

private enum TestTransportError: Error {
    case offline
}

private final class MemorySecretStorage: SecretStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]
    private var writeCallCount = 0
    var readFailure: SecretStorageError?
    var writeFailure: SecretStorageError?
    var deleteFailure: SecretStorageError?

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    func read(account: String) throws -> String? {
        try locked {
            if let readFailure { throw readFailure }
            return values[account]
        }
    }

    func write(_ secret: String, account: String) throws {
        try locked {
            writeCallCount += 1
            if let writeFailure { throw writeFailure }
            values[account] = secret
        }
    }

    func delete(account: String) throws {
        try locked {
            if let deleteFailure { throw deleteFailure }
            values[account] = nil
        }
    }

    var accounts: [String: String] { locked { values } }
    var writeCalls: Int { locked { writeCallCount } }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) {
        stored = value
    }

    var value: Value {
        get {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        set {
            lock.lock()
            stored = newValue
            lock.unlock()
        }
    }
}

private final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if opened {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func open() {
        lock.lock()
        opened = true
        let pending = waiters
        waiters = []
        lock.unlock()
        for waiter in pending {
            waiter.resume()
        }
    }
}

private func makeValidator(status: Int, seen: LockedBox<String?>? = nil) -> CartesiaKeyValidator {
    CartesiaKeyValidator(transport: { request in
        seen?.value = request.value(forHTTPHeaderField: "X-API-Key")
        return (Data(), httpResponse(status))
    })
}

@MainActor
@Suite("VoiceSettings")
struct VoiceSettingsTests {
    @Test func requestKeepsKeyOutOfTheURLAndSetsTheHeader() throws {
        let key = CredentialValue(secret: "sk-cartesia-SENTINEL")
        let request = try CartesiaKeyValidator.makeRequest(for: key)
        let url = try #require(request.url)

        #expect(request.httpMethod == "GET")
        #expect(url.host == "api.cartesia.ai")
        #expect(url.path == "/voices")
        #expect(url.query == "limit=1")
        #expect(url.absoluteString.contains("cartesia.ai/voices"))
        #expect(url.absoluteString.contains("limit=1"))
        #expect(!url.absoluteString.contains("SENTINEL"))
        #expect(request.value(forHTTPHeaderField: "X-API-Key") == key.secret)
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
    }

    @Test func validateMapsResponseStatuses() async {
        let key = CredentialValue(secret: "sk-cartesia-key")
        let cases: [(Int, CartesiaKeyValidation)] = [
            (200, .valid),
            (201, .valid),
            (401, .invalid),
            (403, .invalid),
            (404, .invalid),
            (400, .invalid),
            (429, .unreachable),
            (500, .unreachable),
            (503, .unreachable),
        ]
        for (status, expected) in cases {
            let validator = makeValidator(status: status)
            #expect(await validator.validate(key) == expected, "status \(status)")
        }

        let offline = CartesiaKeyValidator(transport: { _ in
            throw TestTransportError.offline
        })
        #expect(await offline.validate(key) == .unreachable)
    }

    @Test func saveValidKeyStoresTrimmedValueAndClearsDraft() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("settings.json")
        let storage = MemorySecretStorage()
        let credentials = KeychainCredentialStore(storage: storage)
        let settings = SettingsStore(fileURL: fileURL)
        let seen = LockedBox<String?>(nil)
        let model = VoiceSettingsModel(
            settings: settings,
            credentials: credentials,
            validator: makeValidator(status: 200, seen: seen)
        )
        #expect(!model.hasKey)

        model.keyDraft = "  sk-cartesia-123  \n"
        await model.saveKey()

        #expect(seen.value == "sk-cartesia-123")
        #expect(storage.accounts == ["cartesia": "sk-cartesia-123"])
        #expect(model.keyDraft.isEmpty)
        #expect(model.hasKey)
        #expect(model.isValidating == false)
        #expect(model.keyMessage == "Saved in your Keychain.")
        #expect(!model.keyFailed)
    }

    @Test func invalidKeyLeavesStoredKeyUntouched() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("settings.json")
        let storage = MemorySecretStorage()
        let credentials = KeychainCredentialStore(storage: storage)
        try credentials.save("existing-cartesia-key", for: .cartesiaAPIKey)
        let settings = SettingsStore(fileURL: fileURL)
        let model = VoiceSettingsModel(
            settings: settings,
            credentials: credentials,
            validator: makeValidator(status: 401)
        )
        #expect(model.hasKey)

        model.keyDraft = "rejected-key"
        await model.saveKey()

        #expect(storage.accounts == ["cartesia": "existing-cartesia-key"])
        #expect(storage.writeCalls == 1) // Only the setup write; the rejected key is not stored.
        #expect(model.hasKey)
        #expect(model.keyDraft == "rejected-key")
        #expect(model.isValidating == false)
        #expect(model.keyMessage == "Cartesia rejected this key. Check it in the Cartesia dashboard.")
        #expect(model.keyFailed)
    }

    @Test func unreachableValidationWithoutStoredKeyDoesNotWriteKeychain() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("settings.json")
        let storage = MemorySecretStorage()
        let credentials = KeychainCredentialStore(storage: storage)
        let settings = SettingsStore(fileURL: fileURL)
        let validator = CartesiaKeyValidator(transport: { _ in
            throw TestTransportError.offline
        })
        let model = VoiceSettingsModel(settings: settings, credentials: credentials, validator: validator)

        model.keyDraft = "some-key"
        await model.saveKey()

        #expect(storage.accounts.isEmpty)
        #expect(storage.writeCalls == 0)
        #expect(!model.hasKey)
        #expect(model.keyDraft == "some-key")
        #expect(model.isValidating == false)
        #expect(model.keyMessage == "Couldn't reach Cartesia to validate the key. Check your connection and try again.")
        #expect(model.keyFailed)
    }

    @Test func malformedOrEmptyKeyIsRejectedWithoutValidationOrKeychainWrite() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("settings.json")
        let storage = MemorySecretStorage()
        let credentials = KeychainCredentialStore(storage: storage)
        let settings = SettingsStore(fileURL: fileURL)
        let calls = LockedBox(0)
        let validator = CartesiaKeyValidator(transport: { _ in
            calls.value += 1
            return (Data(), httpResponse(200))
        })
        let model = VoiceSettingsModel(settings: settings, credentials: credentials, validator: validator)

        for draft in ["", "   \n", "sk cartesia", "sk\ncartesia", String(repeating: "a", count: 513)] {
            model.keyDraft = draft
            await model.saveKey()
            #expect(calls.value == 0, "draft \(draft.prefix(20))")
            #expect(storage.writeCalls == 0)
            #expect(model.keyFailed)
            #expect(model.keyMessage != nil)
            #expect(!model.isValidating)
        }
        #expect(storage.accounts.isEmpty)
    }

    @Test func keychainSaveFailurePreservesOldKeyAndReportsFailure() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("settings.json")
        let storage = MemorySecretStorage()
        let credentials = KeychainCredentialStore(storage: storage)
        try credentials.save("old-cartesia-key", for: .cartesiaAPIKey)
        storage.writeFailure = .denied
        let settings = SettingsStore(fileURL: fileURL)
        let model = VoiceSettingsModel(
            settings: settings,
            credentials: credentials,
            validator: makeValidator(status: 200)
        )

        model.keyDraft = "new-cartesia-key"
        await model.saveKey()

        #expect(storage.accounts == ["cartesia": "old-cartesia-key"])
        #expect(model.hasKey)
        #expect(model.keyDraft == "new-cartesia-key")
        #expect(model.isValidating == false)
        #expect(model.keyFailed)
        #expect(model.keyMessage != nil)
    }

    @Test func staleValidationIsIgnoredAfterRemoveKey() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("settings.json")
        let storage = MemorySecretStorage()
        let credentials = KeychainCredentialStore(storage: storage)
        let settings = SettingsStore(fileURL: fileURL)
        let started = AsyncGate()
        let release = AsyncGate()
        let validator = CartesiaKeyValidator(transport: { _ in
            started.open()
            await release.wait()
            return (Data(), httpResponse(200))
        })
        let model = VoiceSettingsModel(settings: settings, credentials: credentials, validator: validator)
        model.keyDraft = "slow-key"

        let save = Task { await model.saveKey() }
        await started.wait()
        model.removeKey()
        release.open()
        await save.value

        #expect(storage.accounts.isEmpty)
        #expect(!model.hasKey)
        #expect(!model.isValidating)
        #expect(model.keyDraft.isEmpty)
        #expect(model.keyMessage == "Removed. Dictation uses on-device recognition until you add a key.")
        #expect(!model.keyFailed)
    }

    @Test func staleValidationIsIgnoredAfterNewerSaveKey() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("settings.json")
        let storage = MemorySecretStorage()
        let credentials = KeychainCredentialStore(storage: storage)
        let settings = SettingsStore(fileURL: fileURL)
        let firstStarted = AsyncGate()
        let firstRelease = AsyncGate()
        let validator = CartesiaKeyValidator(transport: { request in
            if request.value(forHTTPHeaderField: "X-API-Key") == "first-key" {
                firstStarted.open()
                await firstRelease.wait()
            }
            return (Data(), httpResponse(200))
        })
        let model = VoiceSettingsModel(settings: settings, credentials: credentials, validator: validator)

        model.keyDraft = "first-key"
        let firstSave = Task { await model.saveKey() }
        await firstStarted.wait()

        model.keyDraft = "second-key"
        await model.saveKey()
        #expect(storage.accounts == ["cartesia": "second-key"])
        #expect(model.hasKey)
        #expect(!model.isValidating)

        firstRelease.open()
        await firstSave.value

        #expect(storage.accounts == ["cartesia": "second-key"])
        #expect(model.hasKey)
        #expect(model.keyDraft.isEmpty)
        #expect(!model.isValidating)
        #expect(model.keyMessage == "Saved in your Keychain.")
        #expect(!model.keyFailed)
    }

    @Test func removeKeyDeletesTheCartesiaAccountAndResetsState() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("settings.json")
        let storage = MemorySecretStorage()
        let credentials = KeychainCredentialStore(storage: storage)
        try credentials.save("cartesia-key", for: .cartesiaAPIKey)
        let settings = SettingsStore(fileURL: fileURL)
        let model = VoiceSettingsModel(
            settings: settings,
            credentials: credentials,
            validator: makeValidator(status: 200)
        )
        #expect(model.hasKey)
        model.keyDraft = "unsaved-draft"

        model.removeKey()

        #expect(storage.accounts.isEmpty)
        #expect(!model.hasKey)
        #expect(model.keyDraft.isEmpty)
        #expect(!model.isValidating)
        #expect(!model.keyFailed)
        #expect(model.keyMessage == "Removed. Dictation uses on-device recognition until you add a key.")
    }

    @Test func removeKeyFailureKeepsKeyAndReportsFailure() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("settings.json")
        let storage = MemorySecretStorage()
        let credentials = KeychainCredentialStore(storage: storage)
        try credentials.save("cartesia-key", for: .cartesiaAPIKey)
        storage.deleteFailure = .failed(-1)
        let settings = SettingsStore(fileURL: fileURL)
        let model = VoiceSettingsModel(
            settings: settings,
            credentials: credentials,
            validator: makeValidator(status: 200)
        )

        model.removeKey()

        #expect(storage.accounts == ["cartesia": "cartesia-key"])
        #expect(model.hasKey)
        #expect(model.keyFailed)
        #expect(model.keyMessage != nil)
    }

    @Test func keytermsTogglePersistsThroughSettingsStore() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("settings.json")
        let settings = SettingsStore(fileURL: fileURL)
        let model = VoiceSettingsModel(
            settings: settings,
            credentials: KeychainCredentialStore(storage: MemorySecretStorage()),
            validator: makeValidator(status: 200)
        )
        #expect(!model.keytermsEnabled)

        model.setKeytermsEnabled(true)

        #expect(model.keytermsEnabled)
        #expect(settings.settings.cartesiaKeytermsEnabled)
        #expect(model.settingsProblem == nil)
        #expect(SettingsStore(fileURL: fileURL).settings.cartesiaKeytermsEnabled)

        model.setKeytermsEnabled(false)
        #expect(!model.keytermsEnabled)
        #expect(!settings.settings.cartesiaKeytermsEnabled)
        #expect(!SettingsStore(fileURL: fileURL).settings.cartesiaKeytermsEnabled)
    }

    @Test func keytermsToggleRevertsOnReadOnlySettingsWithProblem() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("settings.json")
        try Data("""
        {
          "version" : 4,
          "settings" : {
            "globalSkinID" : "future"
          }
        }
        """.utf8).write(to: fileURL)
        let settings = SettingsStore(fileURL: fileURL)
        #expect(settings.mode != .writable)
        let model = VoiceSettingsModel(
            settings: settings,
            credentials: KeychainCredentialStore(storage: MemorySecretStorage()),
            validator: makeValidator(status: 200)
        )

        model.setKeytermsEnabled(true)

        #expect(!model.keytermsEnabled)
        #expect(!settings.settings.cartesiaKeytermsEnabled)
        #expect(model.settingsProblem != nil)
    }

    @Test func initLoadsHasKeyAndKeyterms() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("settings.json")
        let storage = MemorySecretStorage()
        let credentials = KeychainCredentialStore(storage: storage)
        try credentials.save("cartesia-key", for: .cartesiaAPIKey)
        let settings = SettingsStore(fileURL: fileURL)
        var updated = settings.settings
        updated.cartesiaKeytermsEnabled = true
        try settings.replace(updated)

        let model = VoiceSettingsModel(
            settings: settings,
            credentials: credentials,
            validator: makeValidator(status: 200)
        )

        #expect(model.hasKey)
        #expect(model.keytermsEnabled)
        #expect(model.keyMessage == nil)
        #expect(!model.keyFailed)
    }

    @Test func keychainReadFailureAtInitReportsUnavailableMessage() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("settings.json")
        let storage = MemorySecretStorage()
        storage.readFailure = .denied
        let settings = SettingsStore(fileURL: fileURL)

        let model = VoiceSettingsModel(
            settings: settings,
            credentials: KeychainCredentialStore(storage: storage),
            validator: makeValidator(status: 200)
        )

        #expect(!model.hasKey)
        #expect(model.keyFailed)
        #expect(model.keyMessage != nil)
    }

    @Test func refreshReReadsStateWithoutClobberingInFlightValidation() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("settings.json")
        let storage = MemorySecretStorage()
        let credentials = KeychainCredentialStore(storage: storage)
        let settings = SettingsStore(fileURL: fileURL)
        let started = AsyncGate()
        let release = AsyncGate()
        let validator = CartesiaKeyValidator(transport: { _ in
            started.open()
            await release.wait()
            return (Data(), httpResponse(200))
        })
        let model = VoiceSettingsModel(settings: settings, credentials: credentials, validator: validator)

        model.keyDraft = "pending-key"
        let save = Task { await model.saveKey() }
        await started.wait()

        try credentials.save("external-key", for: .cartesiaAPIKey)
        var updated = settings.settings
        updated.cartesiaKeytermsEnabled = true
        try settings.replace(updated)

        model.refresh()
        #expect(model.hasKey)
        #expect(model.keytermsEnabled)
        #expect(model.isValidating)
        #expect(model.keyDraft == "pending-key")

        release.open()
        await save.value
        #expect(storage.accounts == ["cartesia": "pending-key"])
        #expect(model.keyDraft.isEmpty)
    }
}
