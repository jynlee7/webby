import Foundation
import Observation
import WebbyCore

enum CartesiaKeyValidation: Equatable, Sendable {
    case valid
    case invalid
    case unreachable
}

/// Validates a pasted Cartesia API key without storing it. The live transport uses an
/// ephemeral URL session that refuses redirects, so the key header is only ever sent
/// to Cartesia.
struct CartesiaKeyValidator: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    private let transport: Transport

    init(transport: @escaping Transport = { try await CartesiaKeyValidator.liveTransport($0) }) {
        self.transport = transport
    }

    /// Builds the validation request. The key travels only in the header, never in
    /// the URL, and any non-HTTP(S) URL is rejected.
    static func makeRequest(for key: CredentialValue) throws -> URLRequest {
        guard let url = URL(string: "https://api.cartesia.ai/voices?limit=1"),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil
        else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 10
        request.setValue(key.secret, forHTTPHeaderField: "X-API-Key")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    func validate(_ key: CredentialValue) async -> CartesiaKeyValidation {
        do {
            let request = try Self.makeRequest(for: key)
            let (_, response) = try await transport(request)
            switch response.statusCode {
            case 200..<300:
                return .valid
            case 401, 403:
                return .invalid
            case 400..<500 where response.statusCode != 429:
                return .invalid
            default:
                return .unreachable
            }
        } catch {
            return .unreachable
        }
    }

    /// The live transport: an ephemeral session with no cookies or cache, and a task
    /// delegate that refuses redirects so the `X-API-Key` header cannot follow one to
    /// another host. The response body is returned only to be discarded by `validate`.
    static func liveTransport(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 10
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request, delegate: RejectRedirectsDelegate())
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        return (data, http)
    }
}

private final class RejectRedirectsDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// The Cartesia key and keyterms state for the Voice settings pane. The key is held
/// only in memory while being validated and in the Keychain once saved; it is never
/// written to settings, logs, or messages.
@MainActor @Observable
final class VoiceSettingsModel {
    private let settings: SettingsStore
    private let credentials: KeychainCredentialStore
    private let validator: CartesiaKeyValidator
    private var validationToken = 0

    var keyDraft = ""
    var hasKey: Bool
    var isValidating = false
    var keyMessage: String?
    var keyFailed = false
    var keytermsEnabled: Bool
    var settingsProblem: String?

    init(
        settings: SettingsStore,
        credentials: KeychainCredentialStore,
        validator: CartesiaKeyValidator = CartesiaKeyValidator()
    ) {
        self.settings = settings
        self.credentials = credentials
        self.validator = validator
        self.hasKey = false
        self.keytermsEnabled = settings.settings.cartesiaKeytermsEnabled
        do {
            hasKey = try credentials.storedValue(for: .cartesiaAPIKey) != nil
        } catch {
            hasKey = false
            keyMessage = "Webby couldn't read the Keychain. Voice settings can't use a saved key until it can."
            keyFailed = true
        }
    }

    func saveKey() async {
        guard let candidate = Self.validatedKey(keyDraft) else {
            keyMessage = "The key wasn't saved. Paste the whole key, with no spaces inside."
            keyFailed = true
            return
        }
        validationToken += 1
        let token = validationToken
        isValidating = true
        let validation = await validator.validate(CredentialValue(secret: candidate))
        guard token == validationToken else { return }
        isValidating = false
        switch validation {
        case .valid:
            do {
                try credentials.save(candidate, for: .cartesiaAPIKey)
                keyDraft = ""
                hasKey = true
                keyMessage = "Saved in your Keychain."
                keyFailed = false
            } catch {
                keyMessage = "The key wasn't saved to your Keychain. Your previous key, if any, is still in use."
                keyFailed = true
            }
        case .invalid:
            keyMessage = "Cartesia rejected this key. Check it in the Cartesia dashboard."
            keyFailed = true
        case .unreachable:
            keyMessage = "Couldn't reach Cartesia to validate the key. Check your connection and try again."
            keyFailed = true
        }
    }

    func removeKey() {
        validationToken += 1
        isValidating = false
        do {
            try credentials.remove(.cartesiaAPIKey)
            keyDraft = ""
            hasKey = false
            keyMessage = "Removed. Dictation uses on-device recognition until you add a key."
            keyFailed = false
        } catch {
            keyMessage = "The key couldn't be removed from the Keychain."
            keyFailed = true
        }
    }

    func setKeytermsEnabled(_ enabled: Bool) {
        var updated = settings.settings
        updated.cartesiaKeytermsEnabled = enabled
        do {
            try settings.replace(updated)
            keytermsEnabled = enabled
            settingsProblem = nil
        } catch {
            settingsProblem = error.localizedDescription
        }
    }

    func refresh() {
        do {
            hasKey = try credentials.storedValue(for: .cartesiaAPIKey) != nil
        } catch {
            hasKey = false
            keyMessage = "Webby couldn't read the Keychain. Voice settings can't use a saved key until it can."
            keyFailed = true
        }
        keytermsEnabled = settings.settings.cartesiaKeytermsEnabled
    }

    /// Trims the draft and applies the same key rules as `KeychainCredentialStore.save`.
    private static func validatedKey(_ text: String) -> String? {
        let candidate = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty,
              candidate.count <= 512,
              !candidate.unicodeScalars.contains(where: {
                  CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)
              })
        else { return nil }
        return candidate
    }
}
