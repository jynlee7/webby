import AVFoundation
import Foundation
import Speech

/// Normalized microphone or speech-recognition authorization state.
public enum SpeechAuthorization: Equatable, Sendable {
    case notDetermined
    case denied
    case restricted
    case authorized
}

/// Injectable authorization adapters for microphone and speech recognition.
///
/// Status closures never prompt. Request closures must only be called after an
/// explicit user action (for example, pressing a dictation shortcut); they are
/// never invoked during initialization or status checks.
public struct SpeechPermission: Sendable {
    public var microphoneStatus: @Sendable () -> SpeechAuthorization
    public var requestMicrophone: @Sendable () async -> SpeechAuthorization
    public var speechStatus: @Sendable () -> SpeechAuthorization
    public var requestSpeech: @Sendable () async -> SpeechAuthorization

    public init(
        microphoneStatus: @escaping @Sendable () -> SpeechAuthorization,
        requestMicrophone: @escaping @Sendable () async -> SpeechAuthorization,
        speechStatus: @escaping @Sendable () -> SpeechAuthorization,
        requestSpeech: @escaping @Sendable () async -> SpeechAuthorization
    ) {
        self.microphoneStatus = microphoneStatus
        self.requestMicrophone = requestMicrophone
        self.speechStatus = speechStatus
        self.requestSpeech = requestSpeech
    }

    /// System microphone and speech-recognition authorization.
    public static let live = SpeechPermission(
        microphoneStatus: {
            mapMicrophoneStatus(AVCaptureDevice.authorizationStatus(for: .audio))
        },
        requestMicrophone: {
            await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    if granted {
                        continuation.resume(returning: .authorized)
                    } else {
                        continuation.resume(
                            returning: mapMicrophoneStatus(
                                AVCaptureDevice.authorizationStatus(for: .audio)
                            )
                        )
                    }
                }
            }
        },
        speechStatus: {
            mapSpeechStatus(SFSpeechRecognizer.authorizationStatus())
        },
        requestSpeech: {
            await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { status in
                    continuation.resume(returning: mapSpeechStatus(status))
                }
            }
        }
    )
}

private func mapMicrophoneStatus(_ status: AVAuthorizationStatus) -> SpeechAuthorization {
    switch status {
    case .notDetermined:
        return .notDetermined
    case .restricted:
        return .restricted
    case .denied:
        return .denied
    case .authorized:
        return .authorized
    @unknown default:
        return .denied
    }
}

private func mapSpeechStatus(
    _ status: SFSpeechRecognizerAuthorizationStatus
) -> SpeechAuthorization {
    switch status {
    case .notDetermined:
        return .notDetermined
    case .restricted:
        return .restricted
    case .denied:
        return .denied
    case .authorized:
        return .authorized
    @unknown default:
        return .denied
    }
}
