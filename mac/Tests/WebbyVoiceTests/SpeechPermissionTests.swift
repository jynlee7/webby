import Foundation
import Testing
@testable import WebbyVoice

private final class PermissionLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    func append(_ entry: String) {
        lock.lock()
        entries.append(entry)
        lock.unlock()
    }

    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}

@Test func injectedPermissionClosuresForwardStatusAndRequests() async {
    let log = PermissionLog()
    let permission = SpeechPermission(
        microphoneStatus: {
            log.append("microphoneStatus")
            return .notDetermined
        },
        requestMicrophone: {
            log.append("requestMicrophone")
            return .authorized
        },
        speechStatus: {
            log.append("speechStatus")
            return .denied
        },
        requestSpeech: {
            log.append("requestSpeech")
            return .restricted
        }
    )

    #expect(permission.microphoneStatus() == .notDetermined)
    #expect(permission.speechStatus() == .denied)
    let microphone = await permission.requestMicrophone()
    let speech = await permission.requestSpeech()

    #expect(microphone == .authorized)
    #expect(speech == .restricted)
    #expect(log.values == [
        "microphoneStatus",
        "speechStatus",
        "requestMicrophone",
        "requestSpeech",
    ])
}

@Test func livePermissionIsConstructibleAndReportsKnownStatus() {
    let live = SpeechPermission.live
    let microphone = live.microphoneStatus()
    let speech = live.speechStatus()

    let known: [SpeechAuthorization] = [
        .notDetermined,
        .denied,
        .restricted,
        .authorized,
    ]
    #expect(known.contains(microphone))
    #expect(known.contains(speech))
}
