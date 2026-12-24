import Foundation
import Testing
@testable import Webby
import WebbyCore

@MainActor
private final class FakeDictationEditor: DictationTextEditing {
    var inserted: [String] = []
    var flushCount = 0
    var discardCount = 0

    func insertDictation(_ segment: String) {
        inserted.append(segment)
    }

    func flushPendingDictation() {
        flushCount += 1
    }

    func discardPendingDictation() {
        discardCount += 1
    }
}

@MainActor
@Suite struct NoteDictationEditorTests {
    // MARK: Insertion

    @Test func appendAddsSegmentAtTheCurrentEnd() {
        #expect(DictationInsertion.append(" world", to: "hello") == "hello world")
        #expect(DictationInsertion.append("next", to: "") == "next")
    }

    @Test func appendPreservesExistingTextWhitespaceAndNewlines() {
        #expect(DictationInsertion.append("line", to: "first\n  ") == "first\n  line")
        #expect(DictationInsertion.append(" \n", to: "keep ") == "keep  \n")
        #expect(DictationInsertion.append("second", to: "first\n") == "first\nsecond")
    }

    @Test func appendIgnoresOnlyEmptySegments() {
        #expect(DictationInsertion.append("", to: "hello") == "hello")
        #expect(DictationInsertion.append(" ", to: "hello") == "hello ")
        #expect(DictationInsertion.append("\n", to: "") == "\n")
    }

    // MARK: Pending composition buffer

    @Test func pendingKeepsFIFOOrderAndFlushesJoinedText() {
        var buffer = PendingDictationBuffer()
        #expect(buffer.isEmpty)
        #expect(buffer.utf16Count == 0)

        let first = buffer.append("First")
        let second = buffer.append(" second")
        let third = buffer.append("  third\n")
        #expect(first)
        #expect(second)
        #expect(third)
        #expect(buffer.segments == ["First", " second", "  third\n"])
        #expect(buffer.utf16Count == "First second  third\n".utf16.count)
        #expect(!buffer.didOverflow)
        #expect(buffer.overflowMessage == nil)

        let flushed = buffer.flush()
        #expect(flushed == "First second  third\n")
        #expect(buffer.isEmpty)
        #expect(buffer.utf16Count == 0)
    }

    @Test func pendingIgnoresEmptySegments() {
        var buffer = PendingDictationBuffer()
        let accepted = buffer.append("")
        #expect(accepted)
        #expect(buffer.isEmpty)
        #expect(buffer.utf16Count == 0)
        let flushed = buffer.flush()
        #expect(flushed == "")
    }

    @Test func pendingLimitCountsUTF16UnitsIncludingEmoji() {
        var buffer = PendingDictationBuffer()
        let emoji = "😀"
        #expect(emoji.utf16.count == 2)

        for _ in 0..<1_000 {
            let accepted = buffer.append(emoji)
            #expect(accepted)
        }
        #expect(buffer.utf16Count == PendingDictationBuffer.capacity)
        #expect(buffer.utf16Count == 2_000)
        #expect(!buffer.didOverflow)

        let overflowed = buffer.append("x")
        #expect(!overflowed)
        #expect(buffer.utf16Count == 2_000)
        #expect(buffer.segments.count == 1_000)
        #expect(buffer.didOverflow)
        #expect(buffer.overflowMessage == PendingDictationBuffer.overflowMessage)
        let flushed = buffer.flush()
        #expect(flushed == String(repeating: emoji, count: 1_000))
    }

    @Test func pendingDropsWholeSegmentThatWouldExceedLimit() {
        var buffer = PendingDictationBuffer()
        let emoji = "😀"
        for _ in 0..<999 {
            let accepted = buffer.append(emoji)
            #expect(accepted)
        }
        #expect(buffer.utf16Count == 1_998)

        // 3 UTF-16 units would make 2,001, so the whole segment is dropped.
        let overflowed = buffer.append("😀a")
        #expect(!overflowed)
        #expect(buffer.utf16Count == 1_998)
        #expect(buffer.segments.allSatisfy { $0 == emoji })
        #expect(buffer.overflowMessage == PendingDictationBuffer.overflowMessage)

        // A segment that still fits is accepted without disturbing existing order.
        let fits = buffer.append("ab")
        #expect(fits)
        #expect(buffer.utf16Count == 2_000)
        let flushed = buffer.flush()
        #expect(flushed == String(repeating: emoji, count: 999) + "ab")
    }

    @Test func pendingOverflowPreservesAcceptedSegmentsAndSetsVisibleMessage() {
        var buffer = PendingDictationBuffer()
        let kept = buffer.append("keep")
        #expect(kept)
        let tooBig = buffer.append(String(repeating: "x", count: PendingDictationBuffer.capacity))
        #expect(!tooBig)
        #expect(buffer.overflowMessage == PendingDictationBuffer.overflowMessage)
        #expect(buffer.segments == ["keep"])
        #expect(buffer.utf16Count == 4)
        let flushed = buffer.flush()
        #expect(flushed == "keep")
    }

    @Test func pendingDiscardDropsSegmentsAndOverflowState() {
        var buffer = PendingDictationBuffer()
        let kept = buffer.append("keep")
        #expect(kept)
        let tooBig = buffer.append(String(repeating: "x", count: PendingDictationBuffer.capacity))
        #expect(!tooBig)
        #expect(buffer.didOverflow)

        buffer.discard()
        #expect(buffer.isEmpty)
        #expect(buffer.utf16Count == 0)
        #expect(buffer.overflowMessage == nil)
        #expect(!buffer.didOverflow)
        let flushed = buffer.flush()
        #expect(flushed == "")
    }

    // MARK: Model state and injection points

    @Test func modelDictationDefaultsAreInert() {
        let model = NoteModel(
            id: UUID(),
            text: "Existing",
            collapsed: false,
            isEditable: true,
            themes: .fallback
        )
        #expect(model.dictationAvailable == false)
        #expect(model.dictationState == .idle)
        #expect(model.dictationStatusMessage == nil)
        #expect(model.isDictationActive == false)

        model.startDictation()
        model.stopDictation()
        model.cancelDictation()
        model.typeInstead()

        #expect(model.text == "Existing")
        #expect(model.dictationState == .idle)
        #expect(model.dictationAvailable == false)
    }

    @Test func modelSelectsEditorWhenPresentAndFallsBackToDraftOtherwise() {
        let model = NoteModel(
            id: UUID(),
            text: "Existing",
            collapsed: false,
            isEditable: true,
            themes: .fallback
        )
        var textChanges = 0
        model.onTextChange = { textChanges += 1 }

        model.insertDictation("")
        #expect(model.text == "Existing")
        #expect(textChanges == 0)

        model.insertDictation(" more")
        #expect(model.text == "Existing more")
        #expect(textChanges == 1)

        let editor = FakeDictationEditor()
        model.dictationEditor = editor
        model.insertDictation(" deferred")
        #expect(editor.inserted == [" deferred"])
        #expect(model.text == "Existing more")
        #expect(textChanges == 1)
    }

    @Test func modelStopFlushesPendingAndCancelDiscardsPending() {
        let model = NoteModel(
            id: UUID(),
            text: "",
            collapsed: false,
            isEditable: true,
            themes: .fallback
        )
        let editor = FakeDictationEditor()
        model.dictationEditor = editor
        var actions: [String] = []
        model.stopDictation = { actions.append("stop") }
        model.cancelDictation = { actions.append("cancel") }

        model.stopDictationSession()
        #expect(editor.flushCount == 1)
        #expect(editor.discardCount == 0)
        #expect(actions == ["stop"])

        model.cancelDictationSession()
        #expect(editor.flushCount == 1)
        #expect(editor.discardCount == 1)
        #expect(actions == ["stop", "cancel"])
    }

    @Test func isDictationActiveCoversRecordingAndStopping() {
        let model = NoteModel(
            id: UUID(),
            text: "",
            collapsed: false,
            isEditable: true,
            themes: .fallback
        )
        #expect(!model.isDictationActive)

        model.dictationState = .recording
        #expect(model.isDictationActive)

        model.dictationState = .stopping
        #expect(model.isDictationActive)

        model.dictationState = .unavailable("No microphone")
        #expect(!model.isDictationActive)

        model.dictationState = .failed("Recognition failed")
        #expect(!model.isDictationActive)

        model.dictationState = .idle
        #expect(!model.isDictationActive)
    }

    // MARK: Editor policy

    @Test func escapeCancelsOnlyActiveDictation() {
        #expect(DictationEditorPolicy.shouldCancelDictation(onEscape: true, state: .recording))
        #expect(DictationEditorPolicy.shouldCancelDictation(onEscape: true, state: .stopping))

        #expect(!DictationEditorPolicy.shouldCancelDictation(onEscape: true, state: .idle))
        #expect(!DictationEditorPolicy.shouldCancelDictation(onEscape: true, state: .unavailable("No microphone")))
        #expect(!DictationEditorPolicy.shouldCancelDictation(onEscape: true, state: .failed("Recognition failed")))
        #expect(!DictationEditorPolicy.shouldCancelDictation(onEscape: false, state: .recording))
    }

    @Test func markedTextDefersDictationInsertion() {
        #expect(DictationEditorPolicy.shouldDeferInsertion(hasMarkedText: true))
        #expect(!DictationEditorPolicy.shouldDeferInsertion(hasMarkedText: false))
    }

    // MARK: Cartesia notice and retry presentation

    @Test func cartesiaNoticeShowsOnlyForActiveCartesiaDictation() {
        #expect(DictationNotice.cartesiaText == "AI speech processing by Cartesia. Audio is recorded and may be shared with Cartesia.")
        #expect(DictationNotice.showsCartesiaNotice(isActive: true, usesCartesia: true))
        #expect(!DictationNotice.showsCartesiaNotice(isActive: true, usesCartesia: false))
        #expect(!DictationNotice.showsCartesiaNotice(isActive: false, usesCartesia: true))
        #expect(!DictationNotice.showsCartesiaNotice(isActive: false, usesCartesia: false))
    }

    @Test func retryActionsShowOnlyWhenRetryIsAvailableOnFailure() {
        #expect(DictationNotice.showsRetryActions(canRetry: true, state: .failed("connection lost")))
        #expect(!DictationNotice.showsRetryActions(canRetry: false, state: .failed("connection lost")))
        #expect(!DictationNotice.showsRetryActions(canRetry: true, state: .recording))
        #expect(!DictationNotice.showsRetryActions(canRetry: true, state: .stopping))
        #expect(!DictationNotice.showsRetryActions(canRetry: true, state: .idle))
    }

    @Test func modelExposesRetryAndNoticeStateWithCallbacks() {
        let model = NoteModel(
            id: UUID(),
            text: "",
            collapsed: false,
            isEditable: true,
            themes: .fallback
        )
        #expect(!model.dictationShowsCartesiaNotice)
        #expect(!model.dictationCanRetry)

        var actions: [String] = []
        model.retryDictation = { actions.append("retry") }
        model.dismissRetry = { actions.append("dismiss") }
        model.retryDictation()
        model.dismissRetry()
        #expect(actions == ["retry", "dismiss"])
    }
}
