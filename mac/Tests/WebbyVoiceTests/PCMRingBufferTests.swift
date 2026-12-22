import Foundation
import Testing
@testable import WebbyVoice

private let testSession = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!

@Test func appendPreservesOrderAndSnapshotCopies() throws {
    var buffer = try PCMRingBuffer(capacityBytes: 8)

    try buffer.append(Data([1, 2, 3]))
    try buffer.append(Data([4, 5]))

    #expect(buffer.count == 5)
    #expect(!buffer.isEmpty)
    #expect(!buffer.isFull)
    #expect(buffer.snapshot() == Data([1, 2, 3, 4, 5]))

    let snapshot = buffer.snapshot()
    try buffer.append(Data([6]))
    #expect(snapshot == Data([1, 2, 3, 4, 5]))
    #expect(buffer.snapshot() == Data([1, 2, 3, 4, 5, 6]))
}

@Test func fillToExactCapacitySetsIsFull() throws {
    var buffer = try PCMRingBuffer(capacityBytes: 4)

    try buffer.append(Data([1, 2]))
    #expect(!buffer.isFull)
    try buffer.append(Data([3, 4]))

    #expect(buffer.isFull)
    #expect(buffer.count == 4)
    #expect(buffer.snapshot() == Data([1, 2, 3, 4]))
}

@Test func overflowThrowsAndLeavesBufferUnchanged() throws {
    var buffer = try PCMRingBuffer(capacityBytes: 4)
    try buffer.append(Data([1, 2, 3]))

    #expect(throws: PCMRingBufferError.overflow) {
        try buffer.append(Data([4, 5]))
    }
    #expect(buffer.count == 3)
    #expect(buffer.snapshot() == Data([1, 2, 3]))
    #expect(!buffer.isFull)

    try buffer.append(Data([4]))
    #expect(buffer.isFull)
    #expect(throws: PCMRingBufferError.overflow) {
        try buffer.append(Data([5]))
    }
    #expect(buffer.snapshot() == Data([1, 2, 3, 4]))
}

@Test func removeAllClearsBytesAndKeepsCapacity() throws {
    var buffer = try PCMRingBuffer(capacityBytes: 6)
    try buffer.append(Data([1, 2, 3, 4]))

    buffer.removeAll()

    #expect(buffer.count == 0)
    #expect(buffer.isEmpty)
    #expect(!buffer.isFull)
    #expect(buffer.snapshot() == Data())
    #expect(buffer.capacityBytes == 6)

    try buffer.append(Data([9]))
    #expect(buffer.snapshot() == Data([9]))
}

@Test func invalidCapacitiesThrow() {
    #expect(throws: PCMRingBufferError.invalidCapacity) {
        _ = try PCMRingBuffer(capacityBytes: 0)
    }
    #expect(throws: PCMRingBufferError.invalidCapacity) {
        _ = try PCMRingBuffer(capacityBytes: -1)
    }
}

@Test func defaultCapacityIsOneHundredTwentySeconds() throws {
    let buffer = try PCMRingBuffer()

    #expect(PCMRingBuffer.defaultCapacityBytes == 3_840_000)
    #expect(buffer.capacityBytes == 3_840_000)
    #expect(buffer.isEmpty)
}

@Test func appendFrameUsesFrameBytes() throws {
    var buffer = try PCMRingBuffer(capacityBytes: PCMFrame.byteCount)
    let bytes = Data(repeating: 0x5A, count: PCMFrame.byteCount)
    let frame = try #require(
        PCMFrame(session: testSession, sequence: 0, bytes: bytes, validSampleCount: 1_600)
    )

    try buffer.append(frame)

    #expect(buffer.isFull)
    #expect(buffer.count == PCMFrame.byteCount)
    #expect(buffer.snapshot() == bytes)
}

@Test func appendFrameOverflowLeavesBufferUnchanged() throws {
    var buffer = try PCMRingBuffer(capacityBytes: PCMFrame.byteCount - 1)
    let bytes = Data(repeating: 0x5A, count: PCMFrame.byteCount)
    let frame = try #require(
        PCMFrame(session: testSession, sequence: 0, bytes: bytes, validSampleCount: 1_600)
    )

    #expect(throws: PCMRingBufferError.overflow) {
        try buffer.append(frame)
    }
    #expect(buffer.isEmpty)
    #expect(buffer.snapshot() == Data())
}
