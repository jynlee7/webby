import Foundation
import Testing
@testable import WebbyVoice

private let testSession = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

@Test func frameAcceptsExactByteCountAndValidSampleRange() throws {
    let bytes = Data(repeating: 0xAB, count: PCMFrame.byteCount)

    let first = try #require(
        PCMFrame(session: testSession, sequence: 0, bytes: bytes, validSampleCount: 1)
    )
    let last = try #require(
        PCMFrame(session: testSession, sequence: 1, bytes: bytes, validSampleCount: PCMFrame.samplesPerFrame)
    )

    #expect(first.bytes == bytes)
    #expect(first.validSampleCount == 1)
    #expect(last.validSampleCount == PCMFrame.samplesPerFrame)
    #expect(PCMFrame.byteCount == 3_200)
    #expect(PCMFrame.samplesPerFrame == 1_600)
}

@Test func frameRejectsWrongByteCount() {
    let short = Data(repeating: 0, count: PCMFrame.byteCount - 1)
    let long = Data(repeating: 0, count: PCMFrame.byteCount + 1)

    #expect(PCMFrame(session: testSession, sequence: 0, bytes: short, validSampleCount: 1) == nil)
    #expect(PCMFrame(session: testSession, sequence: 0, bytes: long, validSampleCount: 1) == nil)
    #expect(PCMFrame(session: testSession, sequence: 0, bytes: Data(), validSampleCount: 1) == nil)
}

@Test func frameRejectsOutOfRangeValidSampleCount() {
    let bytes = Data(repeating: 0, count: PCMFrame.byteCount)

    #expect(PCMFrame(session: testSession, sequence: 0, bytes: bytes, validSampleCount: 0) == nil)
    #expect(PCMFrame(session: testSession, sequence: 0, bytes: bytes, validSampleCount: -1) == nil)
    #expect(
        PCMFrame(
            session: testSession,
            sequence: 0,
            bytes: bytes,
            validSampleCount: PCMFrame.samplesPerFrame + 1
        ) == nil
    )
}

@Test func frameIsPaddedOnlyBelowSamplesPerFrame() throws {
    let bytes = Data(repeating: 0, count: PCMFrame.byteCount)

    let padded = try #require(
        PCMFrame(session: testSession, sequence: 0, bytes: bytes, validSampleCount: PCMFrame.samplesPerFrame - 1)
    )
    let full = try #require(
        PCMFrame(session: testSession, sequence: 0, bytes: bytes, validSampleCount: PCMFrame.samplesPerFrame)
    )
    let single = try #require(
        PCMFrame(session: testSession, sequence: 0, bytes: bytes, validSampleCount: 1)
    )

    #expect(padded.isPadded)
    #expect(single.isPadded)
    #expect(!full.isPadded)
}

@Test func frameEqualityComparesFields() throws {
    let bytes = Data(repeating: 0x11, count: PCMFrame.byteCount)
    let a = try #require(
        PCMFrame(session: testSession, sequence: 7, bytes: bytes, validSampleCount: 1_600)
    )
    let b = try #require(
        PCMFrame(session: testSession, sequence: 7, bytes: bytes, validSampleCount: 1_600)
    )
    let c = try #require(
        PCMFrame(session: testSession, sequence: 8, bytes: bytes, validSampleCount: 1_600)
    )

    #expect(a == b)
    #expect(a != c)
}
