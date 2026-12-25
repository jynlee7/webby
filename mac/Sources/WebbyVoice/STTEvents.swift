import Foundation

/// Parsed speech-to-text protocol event.
///
/// The JSON field names below are plan-derived and unverified against live
/// Cartesia documentation; `parse` tolerates extra/unknown fields and returns
/// `.unknown` for anything it does not recognize.
public enum STTEvent: Equatable, Sendable {
    case connected
    case transcript(text: String, isFinal: Bool)
    case turnStart
    case turnUpdate(transcript: String)
    case turnEagerEnd
    case turnEnd(transcript: String)
    case flushDone
    case done
    case error(String)
    case unknown(String)
}

/// Decoder for protocol frames.
///
/// Expected JSON events (unverified against Cartesia docs):
/// - `{"type":"connected"}`
/// - `{"type":"transcript","text":"...","is_final":true|false}`
/// - `{"type":"turn.start"}`
/// - `{"type":"turn.update","transcript":"..."}`
/// - `{"type":"turn.eager_end"}`
/// - `{"type":"turn.end","transcript":"..."}`
/// - `{"type":"flush_done"}` (or plain text `flush_done`)
/// - `{"type":"done"}` (or plain text `done`)
/// - `{"type":"error","message":"..."}` (or `"error":"..."`)
///
/// Plain-text control frames on the manual endpoint: `flush_done`, `done`.
public enum STTEventParser {
    private struct RawEvent: Decodable {
        let type: String?
        let text: String?
        let is_final: Bool?
        let transcript: String?
        let message: String?
        let error: String?
    }

    /// Parses one frame without throwing.
    public static func parse(_ frame: STTFrame) -> STTEvent {
        switch frame {
        case .binary:
            return .unknown("binary")
        case let .text(text):
            if text == "flush_done" {
                return .flushDone
            }
            if text == "done" {
                return .done
            }
            guard let data = text.data(using: .utf8),
                  let raw = try? JSONDecoder().decode(RawEvent.self, from: data)
            else {
                return .unknown("malformed")
            }
            guard let type = raw.type, !type.isEmpty else {
                return .unknown("malformed")
            }
            switch type {
            case "connected":
                return .connected
            case "transcript":
                return .transcript(text: raw.text ?? "", isFinal: raw.is_final ?? false)
            case "turn.start":
                return .turnStart
            case "turn.update":
                return .turnUpdate(transcript: raw.transcript ?? raw.text ?? "")
            case "turn.eager_end":
                return .turnEagerEnd
            case "turn.end":
                return .turnEnd(transcript: raw.transcript ?? raw.text ?? "")
            case "flush_done":
                return .flushDone
            case "done":
                return .done
            case "error":
                return .error(raw.message ?? raw.error ?? "unknown error")
            default:
                return .unknown(type)
            }
        }
    }
}

/// Parses one transcript protocol frame. Never throws.
public func parse(_ frame: STTFrame) -> STTEvent {
    STTEventParser.parse(frame)
}

/// Accumulates final transcript chunks for manual (finalize/flush) sessions.
///
/// Only `.transcript` events with `isFinal == true` are appended, verbatim and
/// without trimming or added separators. Partial transcripts and all other
/// events are ignored.
public struct ManualTranscriptAccumulator: Equatable, Sendable {
    public private(set) var text: String

    public init() {
        text = ""
    }

    public mutating func apply(_ event: STTEvent) {
        if case let .transcript(chunk, isFinal: true) = event {
            text += chunk
        }
    }
}

/// Accumulates turn-based transcripts.
///
/// `.turnUpdate` replaces the live preview (not appended); `.turnEnd` moves the
/// ended turn's transcript into `endedTurns` and resets the live preview.
public struct TurnsTranscriptAccumulator: Equatable, Sendable {
    public private(set) var liveText: String
    public private(set) var endedTurns: [String]

    public init() {
        liveText = ""
        endedTurns = []
    }

    public mutating func apply(_ event: STTEvent) {
        switch event {
        case let .turnUpdate(transcript):
            liveText = transcript
        case let .turnEnd(transcript):
            endedTurns.append(transcript)
            liveText = ""
        default:
            break
        }
    }

    /// Ended turns joined with single spaces; empty turns are skipped.
    public var questionText: String {
        endedTurns.filter { !$0.isEmpty }.joined(separator: " ")
    }
}
