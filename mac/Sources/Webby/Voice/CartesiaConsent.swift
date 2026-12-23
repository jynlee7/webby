import Foundation
import Observation
import SwiftUI
import WebbyCore

/// Cartesia disclosure text, versioned consent, and the user's stored acceptance.
enum CartesiaConsent {
    /// The disclosure version. Bump this when the disclosure changes so every user
    /// is asked to consent again.
    static let currentVersion = 1

    /// The required Cartesia disclosure sentence, kept verbatim from plan.md §5.3.8.
    static let mainDisclosureText = "You're using AI speech processing by Cartesia. Your audio and the spoken part of answers are recorded and may be shared with Cartesia and its third-party AI providers."

    /// Keyterms are sent with speech recognition unless the user turns them off.
    static let keytermsNote = "At connect, Webby also sends keyterms for speech recognition: the workspace title and the top tags from notes that are not kept away from AI, unless you turn keyterms off."

    /// Questions go to Anthropic, not Cartesia.
    static let anthropicNote = "Questions you ask go to Anthropic. Nothing is sent to Cartesia until you accept."

    /// The full text shown on the first-use consent sheet.
    static let disclosureText = [mainDisclosureText, keytermsNote, anthropicNote].joined(separator: "\n\n")

    /// Cartesia's form for opting out of training on inputs and outputs.
    ///
    /// UNVERIFIED PLACEHOLDER: confirm this exact URL against Cartesia's current
    /// terms and documentation before release. Keep it defined here so the sheet
    /// and tests share one source.
    static let optOutURL = URL(string: "https://cartesia.ai/opt-out")!

    static func isAccepted(in settings: WebbyCore.Settings) -> Bool {
        settings.cartesiaConsentVersion == currentVersion
    }
}

/// Tracks whether the current Cartesia disclosure has been accepted and persists
/// acceptance only after the settings file save succeeds.
@MainActor @Observable
final class CartesiaConsentModel {
    private let settingsStore: SettingsStore

    var hasAcceptedConsent: Bool
    var isPresented = false
    var problemMessage: String?
    var isSaving = false

    init(settings: SettingsStore) {
        self.settingsStore = settings
        self.hasAcceptedConsent = CartesiaConsent.isAccepted(in: settings.settings)
    }

    func requiresConsent() -> Bool {
        !CartesiaConsent.isAccepted(in: settingsStore.settings)
    }

    /// Returns true when consent is already current. Otherwise presents the sheet
    /// and returns false without sending or capturing anything.
    func requestConsentIfNeeded() -> Bool {
        if !requiresConsent() {
            hasAcceptedConsent = true
            return true
        }
        hasAcceptedConsent = false
        isPresented = true
        problemMessage = nil
        return false
    }

    /// Saves only the consent version. The sheet stays open and consent remains
    /// unaccepted until the write succeeds.
    func accept() -> Bool {
        guard !isSaving else { return false }
        isSaving = true
        defer { isSaving = false }

        var updated = settingsStore.settings
        updated.cartesiaConsentVersion = CartesiaConsent.currentVersion
        do {
            try settingsStore.replace(updated)
            hasAcceptedConsent = true
            isPresented = false
            problemMessage = nil
            return true
        } catch {
            hasAcceptedConsent = false
            isPresented = true
            problemMessage = "Webby couldn't save your consent, so Cartesia dictation is still unavailable. \(error.localizedDescription)"
            return false
        }
    }

    func decline() {
        dismissWithoutConsent()
    }

    func cancel() {
        dismissWithoutConsent()
    }

    /// Re-reads stored consent, for example when the settings pane or sheet reopens.
    func refresh() {
        hasAcceptedConsent = CartesiaConsent.isAccepted(in: settingsStore.settings)
    }

    private func dismissWithoutConsent() {
        isPresented = false
        problemMessage = nil
        hasAcceptedConsent = CartesiaConsent.isAccepted(in: settingsStore.settings)
    }
}

/// The first-use Cartesia consent sheet. It records nothing until Accept is
/// pressed, and the presenting surface owns the window.
struct CartesiaConsentView: View {
    let model: CartesiaConsentModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Before you use Cartesia dictation")
                .font(.headline)
            Text(CartesiaConsent.disclosureText)
                .fixedSize(horizontal: false, vertical: true)
            Link("Cartesia opt-out form", destination: CartesiaConsent.optOutURL)
                .accessibilityLabel("Open Cartesia's opt-out form in your browser")
            Text("You can decline and keep using on-device dictation and typing.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let problemMessage = model.problemMessage {
                Text(problemMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Consent could not be saved: \(problemMessage)")
            }
            HStack {
                Spacer()
                Button("Decline") {
                    model.decline()
                }
                .keyboardShortcut(.cancelAction)
                .disabled(model.isSaving)
                Button("Accept") {
                    _ = model.accept()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(model.isSaving)
            }
        }
        .padding(20)
        .frame(width: 460)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Cartesia consent")
    }
}
