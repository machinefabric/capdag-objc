import XCTest
@testable import Bifaci
import Ops
@preconcurrency import SwiftCBOR

// =============================================================================
// Streaming API Tests
//
// Covers TEST529-545 from cartridge_runtime.rs in the reference Rust implementation.
// Tests InputStream, InputPackage, OutputStream, and PeerCall streaming APIs.
//
// Note: We use Bifaci.InputStream and Bifaci.OutputStream to avoid ambiguity
// with Foundation types.
// =============================================================================

final class StreamingAPITests: XCTestCase {

    // MARK: - InputStream Tests (TEST529-534)

    // TEST529: InputStream recv yields chunks in order
    func test529_inputStreamIteratorOrder() throws {
        // Create an InputStream with ordered chunks
        let chunks: [Result<(CBOR, StreamMeta?), StreamError>] = [
            .success((.byteString([1, 2, 3]), nil)),
            .success((.byteString([4, 5, 6]), nil)),
            .success((.byteString([7, 8, 9]), nil)),
        ]

        var index = 0
        let iterator = AnyIterator<Result<(CBOR, StreamMeta?), StreamError>> {
            guard index < chunks.count else { return nil }
            let chunk = chunks[index]
            index += 1
            return chunk
        }

        let stream = Bifaci.InputStream(mediaUrn: "media:test", rx: iterator)

        var collectedChunks: [[UInt8]] = []
        for result in stream {
            switch result {
            case .success((let cbor, _)):
                if case .byteString(let bytes) = cbor {
                    collectedChunks.append(bytes)
                }
            case .failure(let error):
                XCTFail("Unexpected error: \(error)")
            }
        }

        XCTAssertEqual(collectedChunks.count, 3)
        XCTAssertEqual(collectedChunks[0], [1, 2, 3])
        XCTAssertEqual(collectedChunks[1], [4, 5, 6])
        XCTAssertEqual(collectedChunks[2], [7, 8, 9])
    }

    // TEST530: InputStream::collect_bytes concatenates byte chunks
    func test530_inputStreamCollectBytes() throws {
        let chunks: [Result<(CBOR, StreamMeta?), StreamError>] = [
            .success((.byteString([1, 2]), nil)),
            .success((.byteString([3, 4]), nil)),
            .success((.byteString([5, 6]), nil)),
        ]

        var index = 0
        let iterator = AnyIterator<Result<(CBOR, StreamMeta?), StreamError>> {
            guard index < chunks.count else { return nil }
            let chunk = chunks[index]
            index += 1
            return chunk
        }

        let stream = Bifaci.InputStream(mediaUrn: "media:test", rx: iterator)
        let allBytes = try stream.collectBytes()

        XCTAssertEqual([UInt8](allBytes), [1, 2, 3, 4, 5, 6])
    }

    // TEST531: InputStream::collect_bytes handles text chunks
    func test531_inputStreamCollectBytesText() throws {
        let chunks: [Result<(CBOR, StreamMeta?), StreamError>] = [
            .success((.utf8String("Hello"), nil)),
            .success((.utf8String(" "), nil)),
            .success((.utf8String("World"), nil)),
        ]

        var index = 0
        let iterator = AnyIterator<Result<(CBOR, StreamMeta?), StreamError>> {
            guard index < chunks.count else { return nil }
            let chunk = chunks[index]
            index += 1
            return chunk
        }

        let stream = Bifaci.InputStream(mediaUrn: "media:text", rx: iterator)
        let allBytes = try stream.collectBytes()

        XCTAssertEqual(String(data: allBytes, encoding: .utf8), "Hello World")
    }

    // TEST532: InputStream empty stream produces empty bytes
    func test532_inputStreamEmpty() throws {
        let chunks: [Result<(CBOR, StreamMeta?), StreamError>] = []

        var index = 0
        let iterator = AnyIterator<Result<(CBOR, StreamMeta?), StreamError>> {
            guard index < chunks.count else { return nil }
            let chunk = chunks[index]
            index += 1
            return chunk
        }

        let stream = Bifaci.InputStream(mediaUrn: "media:empty", rx: iterator)
        let allBytes = try stream.collectBytes()

        XCTAssertTrue(allBytes.isEmpty, "Empty stream must produce empty bytes")
    }

    // TEST533: InputStream propagates errors
    func test533_inputStreamErrorPropagation() throws {
        let chunks: [Result<(CBOR, StreamMeta?), StreamError>] = [
            .success((.byteString([1, 2, 3]), nil)),
            .failure(.protocolError("Test error")),
        ]

        var index = 0
        let iterator = AnyIterator<Result<(CBOR, StreamMeta?), StreamError>> {
            guard index < chunks.count else { return nil }
            let chunk = chunks[index]
            index += 1
            return chunk
        }

        let stream = Bifaci.InputStream(mediaUrn: "media:test", rx: iterator)

        var gotError = false
        for result in stream {
            if case .failure = result {
                gotError = true
            }
        }

        XCTAssertTrue(gotError, "Error must be propagated through iterator")
    }

    // TEST534: InputStream::media_urn returns correct URN
    func test534_inputStreamMediaUrn() throws {
        let iterator = AnyIterator<Result<(CBOR, StreamMeta?), StreamError>> { nil }
        let stream = Bifaci.InputStream(mediaUrn: "media:image/png", rx: iterator)

        XCTAssertEqual(stream.mediaUrn, "media:image/png")
    }

    // MARK: - InputPackage Tests (TEST535-538)

    // TEST535: InputPackage recv yields streams
    func test535_inputPackageIteration() throws {
        // Create InputPackage with multiple streams
        let stream1Chunks: [Result<(CBOR, StreamMeta?), StreamError>] = [.success((.byteString([1, 2]), nil))]
        let stream2Chunks: [Result<(CBOR, StreamMeta?), StreamError>] = [.success((.byteString([3, 4]), nil))]

        var idx1 = 0
        let iter1 = AnyIterator<Result<(CBOR, StreamMeta?), StreamError>> {
            guard idx1 < stream1Chunks.count else { return nil }
            let c = stream1Chunks[idx1]
            idx1 += 1
            return c
        }

        var idx2 = 0
        let iter2 = AnyIterator<Result<(CBOR, StreamMeta?), StreamError>> {
            guard idx2 < stream2Chunks.count else { return nil }
            let c = stream2Chunks[idx2]
            idx2 += 1
            return c
        }

        let s1 = Bifaci.InputStream(mediaUrn: "media:a", rx: iter1)
        let s2 = Bifaci.InputStream(mediaUrn: "media:b", rx: iter2)
        let streams: [Result<Bifaci.InputStream, StreamError>] = [.success(s1), .success(s2)]

        var streamIdx = 0
        let streamIter = AnyIterator<Result<Bifaci.InputStream, StreamError>> {
            guard streamIdx < streams.count else { return nil }
            let s = streams[streamIdx]
            streamIdx += 1
            return s
        }

        let package = InputPackage(rx: streamIter)

        var count = 0
        for result in package {
            if case .success = result {
                count += 1
            }
        }

        XCTAssertEqual(count, 2, "InputPackage should yield 2 streams")
    }

    // TEST536: InputPackage::collect_all_bytes aggregates all streams
    func test536_inputPackageCollectAllBytes() throws {
        // Create two streams
        let stream1Chunks: [Result<(CBOR, StreamMeta?), StreamError>] = [.success((.byteString([1, 2]), nil))]
        let stream2Chunks: [Result<(CBOR, StreamMeta?), StreamError>] = [.success((.byteString([3, 4]), nil))]

        var idx1 = 0
        let iter1 = AnyIterator<Result<(CBOR, StreamMeta?), StreamError>> {
            guard idx1 < stream1Chunks.count else { return nil }
            let c = stream1Chunks[idx1]
            idx1 += 1
            return c
        }

        var idx2 = 0
        let iter2 = AnyIterator<Result<(CBOR, StreamMeta?), StreamError>> {
            guard idx2 < stream2Chunks.count else { return nil }
            let c = stream2Chunks[idx2]
            idx2 += 1
            return c
        }

        let s1 = Bifaci.InputStream(mediaUrn: "media:a", rx: iter1)
        let s2 = Bifaci.InputStream(mediaUrn: "media:b", rx: iter2)
        let streams: [Result<Bifaci.InputStream, StreamError>] = [.success(s1), .success(s2)]

        var streamIdx = 0
        let streamIter = AnyIterator<Result<Bifaci.InputStream, StreamError>> {
            guard streamIdx < streams.count else { return nil }
            let s = streams[streamIdx]
            streamIdx += 1
            return s
        }

        let package = InputPackage(rx: streamIter)
        let allBytes = try package.collectAllBytes()

        // Bytes from both streams should be concatenated
        XCTAssertEqual([UInt8](allBytes), [1, 2, 3, 4])
    }

    // TEST537: InputPackage empty package produces empty bytes
    func test537_inputPackageEmpty() throws {
        let streams: [Result<Bifaci.InputStream, StreamError>] = []

        var streamIdx = 0
        let streamIter = AnyIterator<Result<Bifaci.InputStream, StreamError>> {
            guard streamIdx < streams.count else { return nil }
            let s = streams[streamIdx]
            streamIdx += 1
            return s
        }

        let package = InputPackage(rx: streamIter)
        let allBytes = try package.collectAllBytes()

        XCTAssertTrue(allBytes.isEmpty, "Empty package must produce empty bytes")
    }

    // TEST538: InputPackage propagates stream errors
    func test538_inputPackageErrorPropagation() throws {
        let streams: [Result<Bifaci.InputStream, StreamError>] = [
            .failure(.protocolError("Stream error")),
        ]

        var streamIdx = 0
        let streamIter = AnyIterator<Result<Bifaci.InputStream, StreamError>> {
            guard streamIdx < streams.count else { return nil }
            let s = streams[streamIdx]
            streamIdx += 1
            return s
        }

        let package = InputPackage(rx: streamIter)

        var gotError = false
        for result in package {
            if case .failure = result {
                gotError = true
            }
        }

        XCTAssertTrue(gotError, "Error must be propagated through package iterator")
    }

    // MARK: - OutputStream Tests (TEST539-542)

    // TEST539: OutputStream sends STREAM_START on first write
    func test539_outputStreamSendsStreamStart() throws {
        var sentFrames: [Frame] = []
        let mockSender = MockFrameSender { frame in
            sentFrames.append(frame)
        }

        let output = Bifaci.OutputStream(
            sender: mockSender,
            streamId: "test-stream",
            mediaUrn: "media:test",
            requestId: .uint(1),
            routingId: nil,
            maxChunk: 1000
        )

        // start() must be called before write
        try output.start(isSequence: false)
        try output.blockingWrite(Data([1, 2, 3]))

        XCTAssertGreaterThanOrEqual(sentFrames.count, 1, "Should send at least STREAM_START")

        // First frame should be STREAM_START with isSequence=false
        let first = sentFrames[0]
        XCTAssertEqual(first.frameType, .streamStart, "First frame must be STREAM_START")
        XCTAssertEqual(first.streamId, "test-stream")
        XCTAssertEqual(first.mediaUrn, "media:test")
        XCTAssertEqual(first.isSequence, false, "STREAM_START must carry isSequence=false")
    }

    // TEST7189: An array emitted after bytes still in the coalescing buffer
    // does not overtake them: the bytes ship first, then the array's
    // elements, each its own chunk, and STREAM_END counts all three.
    func test7189_arrayEmissionIsAnOrderingBarrier() async throws {
        let captured = CaptureFrameSender()
        let output = Bifaci.OutputStream(
            sender: captured,
            streamId: "stream-1",
            mediaUrn: "media:test",
            requestId: .uint(1),
            routingId: nil,
            maxChunk: 256_000
        )
        try output.start(isSequence: false)
        try await output.write(Data("abc".utf8))
        try await output.emitCbor(.array([.unsignedInt(1), .unsignedInt(2)]))
        try await output.close()

        let payloads = try captured.frames
            .filter { $0.frameType == .chunk }
            .map { try CBOR.decode([UInt8]($0.payload ?? Data())) }
        XCTAssertEqual(payloads, [.byteString(Array("abc".utf8)), .unsignedInt(1), .unsignedInt(2)],
                       "the buffered bytes ship before the array's elements")
        let streamEnd = captured.frames.first { $0.frameType == .streamEnd }
        XCTAssertEqual(streamEnd?.chunkCount, 3)
    }

    // TEST540: OutputStream::close sends STREAM_END with correct chunk_count
    func test540_outputStreamCloseSendsStreamEnd() throws {
        var sentFrames: [Frame] = []
        let mockSender = MockFrameSender { frame in
            sentFrames.append(frame)
        }

        let output = Bifaci.OutputStream(
            sender: mockSender,
            streamId: "test-stream",
            mediaUrn: "media:test",
            requestId: .uint(1),
            routingId: nil,
            maxChunk: 1000
        )

        // Three small rapid writes COALESCE into one CHUNK (scalar-stream
        // chunk boundaries are non-semantic), flushed by close() BEFORE the
        // STREAM_END that promises the count — coalescing must be lossless
        // and the count must match what actually shipped.
        try output.start(isSequence: false)
        try output.blockingWrite(Data([1]))
        try output.blockingWrite(Data([2]))
        try output.blockingWrite(Data([3]))
        try output.blockingClose()

        let chunks = sentFrames.filter { $0.frameType == .chunk }
        XCTAssertEqual(chunks.count, 1, "small rapid writes coalesce into one chunk")
        let decoded = try CBOR.decode([UInt8](chunks[0].payload ?? Data()))
        XCTAssertEqual(
            decoded, .byteString([1, 2, 3]),
            "coalescing is lossless and order-preserving"
        )

        let streamEndFrames = sentFrames.filter { $0.frameType == .streamEnd }
        XCTAssertEqual(streamEndFrames.count, 1, "Should send exactly one STREAM_END")
        XCTAssertEqual(
            streamEndFrames[0].chunkCount, 1,
            "STREAM_END promises the COALESCED chunk count"
        )
        let chunkPos = sentFrames.firstIndex { $0.frameType == .chunk }!
        let endPos = sentFrames.firstIndex { $0.frameType == .streamEnd }!
        XCTAssertLessThan(chunkPos, endPos, "the flushed tail ships BEFORE STREAM_END")
    }

    // TEST541: OutputStream chunks large data correctly
    func test541_outputStreamChunksLargeData() throws {
        var sentFrames: [Frame] = []
        let mockSender = MockFrameSender { frame in
            sentFrames.append(frame)
        }

        let maxChunk = 10
        let output = Bifaci.OutputStream(
            sender: mockSender,
            streamId: "test-stream",
            mediaUrn: "media:test",
            requestId: .uint(1),
            routingId: nil,
            maxChunk: maxChunk
        )

        // start() then write data larger than maxChunk
        try output.start(isSequence: false)
        let largeData = Data(repeating: 0x42, count: 35)
        try output.blockingWrite(largeData)
        try output.blockingClose()

        // Should have STREAM_START + 4 CHUNKs + STREAM_END
        // 35 bytes / 10 max = 4 chunks (10 + 10 + 10 + 5)
        let chunkFrames = sentFrames.filter { $0.frameType == .chunk }
        XCTAssertEqual(chunkFrames.count, 4, "35 bytes at max 10 should produce 4 chunks")

        // Verify each chunk respects max size (CBOR overhead adds bytes)
        for chunk in chunkFrames {
            // The payload contains CBOR-encoded data, so size may vary slightly
            XCTAssertNotNil(chunk.payload)
        }
    }

    // TEST8119: the coalescing AGE bound — a write arriving after the buffer's
    // oldest byte crossed COALESCE_MAX_AGE flushes the accumulated batch, so
    // steady token emission lags the wire by at most one write-gap; the tail
    // written after that flush ships with close. Nothing is lost, order is
    // preserved, and the frame count is the batch count, not the write count.
    func test8119_coalesceAgeBoundFlushesOnNextWrite() throws {
        var sentFrames: [Frame] = []
        let mockSender = MockFrameSender { frame in
            sentFrames.append(frame)
        }
        let output = Bifaci.OutputStream(
            sender: mockSender,
            streamId: "test-stream",
            mediaUrn: "media:enc=utf8",
            requestId: .uint(1),
            routingId: nil,
            maxChunk: 256_000
        )
        try output.start(isSequence: false)

        try output.blockingWrite(Data("ab".utf8))
        try output.blockingWrite(Data("cd".utf8))
        // Cross the age bound, then write again: THIS write must flush all
        // three fragments as one chunk.
        Thread.sleep(forTimeInterval: Double(COALESCE_MAX_AGE_NANOS) / 1_000_000_000 + 0.01)
        try output.blockingWrite(Data("ef".utf8))
        // A fresh fragment after the flush stays buffered until close.
        try output.blockingWrite(Data("gh".utf8))
        try output.blockingClose()

        let chunks = sentFrames.filter { $0.frameType == .chunk }
        XCTAssertEqual(
            chunks.count, 2,
            "one age-flushed batch + one close-flushed tail — never one frame per write"
        )
        XCTAssertEqual(
            try CBOR.decode([UInt8](chunks[0].payload ?? Data())),
            .byteString([UInt8]("abcdef".utf8))
        )
        XCTAssertEqual(
            try CBOR.decode([UInt8](chunks[1].payload ?? Data())),
            .byteString([UInt8]("gh".utf8))
        )
    }

    // TEST8120: byteString emissions through emitCbor coalesce (the mlx
    // per-token path), a non-byteString value is an ordering BARRIER (buffered
    // bytes ship first), and close flushes the tail — STREAM_END promises the
    // coalesced count.
    func test8120_emitCborCoalescesAndBarriersNonBytes() async throws {
        var sentFrames: [Frame] = []
        let mockSender = MockFrameSender { frame in
            sentFrames.append(frame)
        }
        let output = Bifaci.OutputStream(
            sender: mockSender,
            streamId: "test-stream",
            mediaUrn: "media:enc=utf8",
            requestId: .uint(1),
            routingId: nil,
            maxChunk: 256_000
        )
        try output.start(isSequence: false)

        // Buffered per-token emissions…
        try await output.emitCbor(.byteString([UInt8]("tok1".utf8)))
        try await output.emitCbor(.byteString([UInt8]("tok2".utf8)))
        // …a non-byteString value must NOT overtake them: barrier-flush first.
        try await output.emitCbor(.unsignedInt(7))
        // …and bytes buffered after the barrier flush with close.
        try await output.emitCbor(.byteString([UInt8]("tok3".utf8)))
        try await output.close()

        let chunks = sentFrames.filter { $0.frameType == .chunk }
        XCTAssertEqual(chunks.count, 3, "batch, barrier value, close-flushed tail")
        XCTAssertEqual(
            try CBOR.decode([UInt8](chunks[0].payload ?? Data())),
            .byteString([UInt8]("tok1tok2".utf8))
        )
        XCTAssertEqual(
            try CBOR.decode([UInt8](chunks[1].payload ?? Data())),
            .unsignedInt(7)
        )
        XCTAssertEqual(
            try CBOR.decode([UInt8](chunks[2].payload ?? Data())),
            .byteString([UInt8]("tok3".utf8))
        )

        let endPos = sentFrames.firstIndex { $0.frameType == .streamEnd }!
        let lastChunkPos = sentFrames.lastIndex { $0.frameType == .chunk }!
        XCTAssertLessThan(lastChunkPos, endPos, "tail ships before STREAM_END")
        XCTAssertEqual(
            sentFrames[endPos].chunkCount, 3,
            "STREAM_END promises the coalesced count"
        )
    }

    // TEST542: OutputStream empty stream sends STREAM_START and STREAM_END only
    func test542_outputStreamCloseWithoutStartIsNoop() throws {
        var sentFrames: [Frame] = []
        let mockSender = MockFrameSender { frame in
            sentFrames.append(frame)
        }

        let output = Bifaci.OutputStream(
            sender: mockSender,
            streamId: "test-stream",
            mediaUrn: "media:test",
            requestId: .uint(1),
            routingId: nil,
            maxChunk: 1000
        )

        // Close without calling start() — no output produced, nothing to close
        try output.blockingClose()

        XCTAssertEqual(sentFrames.count, 0, "close() without start() must send no frames")
    }

    // TEST542b: OutputStream start + close sends STREAM_START + STREAM_END (empty stream)
    func test6285_b_outputStreamStartThenCloseEmpty() throws {
        var sentFrames: [Frame] = []
        let mockSender = MockFrameSender { frame in
            sentFrames.append(frame)
        }

        let output = Bifaci.OutputStream(
            sender: mockSender,
            streamId: "test-stream",
            mediaUrn: "media:test",
            requestId: .uint(1),
            routingId: nil,
            maxChunk: 1000
        )

        // start() then close without writing — empty stream
        try output.start(isSequence: false)
        try output.blockingClose()

        let streamStartFrames = sentFrames.filter { $0.frameType == .streamStart }
        let chunkFrames = sentFrames.filter { $0.frameType == .chunk }
        let streamEndFrames = sentFrames.filter { $0.frameType == .streamEnd }

        XCTAssertEqual(streamStartFrames.count, 1)
        XCTAssertEqual(chunkFrames.count, 0)
        XCTAssertEqual(streamEndFrames.count, 1)
        XCTAssertEqual(streamEndFrames[0].chunkCount, 0)
    }

    // TEST542c: OutputStream write without start() throws
    func test6289_c_outputStreamWriteWithoutStartThrows() throws {
        let mockSender = MockFrameSender { _ in }

        let output = Bifaci.OutputStream(
            sender: mockSender,
            streamId: "test-stream",
            mediaUrn: "media:test",
            requestId: .uint(1),
            routingId: nil,
            maxChunk: 1000
        )

        XCTAssertThrowsError(try output.blockingWrite(Data([1, 2, 3])), "write() without start() must throw")
    }

    // TEST542d: OutputStream start() twice throws
    func test6291_d_outputStreamDoubleStartThrows() throws {
        let mockSender = MockFrameSender { _ in }

        let output = Bifaci.OutputStream(
            sender: mockSender,
            streamId: "test-stream",
            mediaUrn: "media:test",
            requestId: .uint(1),
            routingId: nil,
            maxChunk: 1000
        )

        try output.start(isSequence: false)
        XCTAssertThrowsError(try output.start(isSequence: false), "start() twice must throw")
    }

    // TEST542e: OutputStream mode conflict throws (start write, call emitListItem)
    func test6293_e_outputStreamModeConflictThrows() throws {
        let mockSender = MockFrameSender { _ in }

        let output = Bifaci.OutputStream(
            sender: mockSender,
            streamId: "test-stream",
            mediaUrn: "media:test",
            requestId: .uint(1),
            routingId: nil,
            maxChunk: 1000
        )

        try output.start(isSequence: false)
        XCTAssertThrowsError(try output.blockingEmitListItem(.byteString([1, 2, 3])),
            "emitListItem on write-mode stream must throw")
    }

    // MARK: - PeerCall Tests (TEST543-545)

    // TEST543: PeerCall::arg creates OutputStream with correct stream_id
    func test543_peerCallArgCreatesStream() throws {
        // PeerCall.arg() should create an OutputStream for sending arguments
        // We test this by verifying the OutputStream has a unique streamId

        var sentFrames: [Frame] = []
        let mockSender = MockFrameSender { frame in
            sentFrames.append(frame)
        }

        // Create output stream (simulating what PeerCall.arg does)
        let output = Bifaci.OutputStream(
            sender: mockSender,
            streamId: "arg-0",  // PeerCall assigns sequential stream IDs
            mediaUrn: "media:test",
            requestId: .uint(1),
            routingId: nil,
            maxChunk: 1000
        )

        try output.start(isSequence: false)
        try output.blockingWrite(Data([1, 2, 3]))
        try output.blockingClose()

        // Verify stream ID is used
        let streamStart = sentFrames.first { $0.frameType == .streamStart }
        XCTAssertEqual(streamStart?.streamId, "arg-0")
    }

    // TEST544: PeerCall::finish sends END frame
    func test544_peerCallFinishSendsEnd() throws {
        let captured = CaptureFrameSender()
        let requestId = MessageId.newUUID()

        // Create empty response channel (closes immediately)
        let emptyResponseRx = AnyIterator<Frame> { nil }

        let peer = PeerCall(
            sender: captured,
            requestId: requestId,
            maxChunk: 256_000,
            responseRx: emptyResponseRx
        )

        let _ = try peer.finish()

        let endFrames = captured.frames.filter { $0.frameType == .end }
        XCTAssertEqual(endFrames.count, 1, "must send END frame")
        XCTAssertEqual(endFrames[0].id, requestId, "END must have correct request ID")
    }

    // TEST545: PeerCall::finish returns PeerResponse with data
    func test545_peerCallFinishReturnsPeerResponse() throws {
        let captured = CaptureFrameSender()
        let reqId = MessageId.newUUID()

        // Build response frames
        var responseFrames: [Frame] = []
        responseFrames.append(Frame.streamStart(reqId: reqId, streamId: "response-stream", mediaUrn: "media:response"))

        let rawData = Data("response data".utf8)
        let cborPayload = Data(CBOR.byteString([UInt8](rawData)).encode())
        let checksum = Frame.computeChecksum(cborPayload)
        responseFrames.append(Frame.chunk(reqId: reqId, streamId: "response-stream", seq: 0, payload: cborPayload, chunkIndex: 0, checksum: checksum))
        // STREAM_END, then the END that ends the response: a stream's end
        // ends that stream, and the response goes on until the request ends.
        responseFrames.append(Frame.streamEnd(reqId: reqId, streamId: "response-stream", chunkCount: 1))
        responseFrames.append(Frame.end(id: reqId))

        var idx = 0
        let responseRx = AnyIterator<Frame> {
            guard idx < responseFrames.count else { return nil }
            let f = responseFrames[idx]
            idx += 1
            return f
        }

        let peer = PeerCall(
            sender: captured,
            requestId: reqId,
            maxChunk: 256_000,
            responseRx: responseRx
        )

        let response = try peer.finish()
        let bytes = try response.collectBytes()
        XCTAssertEqual(bytes, rawData)
    }

    // MARK: - Stream Lookup Tests (TEST678-683)

    // TEST678: find_stream with exact equivalent URN (same tags, different order) succeeds
    func test678_findStreamEquivalentUrnDifferentTagOrder() throws {
        // One stream with tags in one order
        let streams: [(mediaUrn: String, bytes: Data, meta: StreamMeta?)] = [
            ("media:fmt=json;record;llm-generation-request;enc=utf8", Data("data".utf8), nil),
        ]

        // Look for it with tags in a DIFFERENT order — is_equivalent is order-independent
        let found = findStream(streams, mediaUrn: "media:llm-generation-request;fmt=json;record;enc=utf8")
        XCTAssertNotNil(found, "Same tags in different order must match via is_equivalent")
        XCTAssertEqual(String(data: found!, encoding: .utf8), "data")
    }

    // TEST679: find_stream with base URN vs full URN fails — is_equivalent is strict This is the root cause of the cartridge_client.rs bug. Sender sent "media:llm-generation-request" but receiver looked for "media:enc=utf8;fmt=json;llm-generation-request;record".
    func test679_findStreamBaseUrnDoesNotMatchFullUrn() throws {
        let streams: [(mediaUrn: String, bytes: Data, meta: StreamMeta?)] = [
            ("media:llm-generation-request;fmt=json;record;enc=utf8", Data("data".utf8), nil),
        ]

        // Base URN should NOT match full URN (strict equivalence)
        let result = findStream(streams, mediaUrn: "media:llm-generation-request")
        XCTAssertNil(result, "Base URN must not match full URN - is_equivalent is strict")
    }

    // TEST680: require_stream with missing URN returns hard StreamError
    func test680_requireStreamMissingUrnReturnsError() throws {
        let streams: [(mediaUrn: String, bytes: Data, meta: StreamMeta?)] = [
            ("media:text", Data("data".utf8), nil),
        ]

        XCTAssertThrowsError(try requireStream(streams, mediaUrn: "media:missing")) { error in
            guard case StreamError.protocolError(let msg) = error else {
                XCTFail("Expected protocolError, got \(error)")
                return
            }
            XCTAssertTrue(msg.contains("media:missing"), "Error message should contain the missing URN")
        }
    }

    // TEST681: find_stream with multiple streams returns the correct one
    func test681_findStreamMultipleStreamsReturnsCorrect() throws {
        let streams: [(mediaUrn: String, bytes: Data, meta: StreamMeta?)] = [
            ("media:text", Data("text-data".utf8), nil),
            ("media:json", Data("json-data".utf8), nil),
            ("media:binary", Data("binary-data".utf8), nil),
        ]

        let textResult = findStream(streams, mediaUrn: "media:text")
        XCTAssertEqual(String(data: textResult!, encoding: .utf8), "text-data")

        let jsonResult = findStream(streams, mediaUrn: "media:json")
        XCTAssertEqual(String(data: jsonResult!, encoding: .utf8), "json-data")

        let binaryResult = findStream(streams, mediaUrn: "media:binary")
        XCTAssertEqual(String(data: binaryResult!, encoding: .utf8), "binary-data")
    }

    // TEST682: require_stream_str returns UTF-8 string for text data
    func test682_requireStreamStrReturnsUtf8() throws {
        let streams: [(mediaUrn: String, bytes: Data, meta: StreamMeta?)] = [
            ("media:text", Data("Hello, World!".utf8), nil),
        ]

        let result = try requireStreamStr(streams, mediaUrn: "media:text")
        XCTAssertEqual(result, "Hello, World!")
    }

    // TEST683: find_stream returns None for invalid media URN string (not a parse error — just None)
    func test683_findStreamInvalidUrnReturnsNone() throws {
        let streams: [(mediaUrn: String, bytes: Data, meta: StreamMeta?)] = [
            ("media:text", Data("data".utf8), nil),
        ]

        // Non-existent URN should return nil, not error
        let result = findStream(streams, mediaUrn: "media:nonexistent")
        XCTAssertNil(result)

        // Empty URN should return nil
        let emptyResult = findStream(streams, mediaUrn: "")
        XCTAssertNil(emptyResult)
    }

    // MARK: - PeerResponse Tests (TEST839-841)

    // TEST839: LOG frames arriving BEFORE StreamStart are delivered immediately This tests the critical fix: during a peer call, the peer (e.g., modelcartridge) sends LOG frames for minutes during model download BEFORE sending any data (StreamStart + Chunk). The handler must receive these LOGs in real-time so it can re-emit progress and keep the engine's activity timer alive. Previously, demux_single_stream blocked on awaiting StreamStart before returning PeerResponse, which meant the handler couldn't call recv() until data arrived — causing 120s activity timeouts during long downloads.
    func test839_peerResponseDeliversLogsBeforeStreamStart() throws {
        let reqId = MessageId.newUUID()

        // Build response frames: LOG frames BEFORE StreamStart
        var responseFrames: [Frame] = []
        responseFrames.append(Frame.progress(id: reqId, progress: 0.1, message: "downloading file 1/10"))
        responseFrames.append(Frame.progress(id: reqId, progress: 0.5, message: "downloading file 5/10"))
        responseFrames.append(Frame.log(id: reqId, level: "status", attributionClass: .internal, message: "large file in progress"))

        // Then the actual data
        responseFrames.append(Frame.streamStart(reqId: reqId, streamId: "s1", mediaUrn: "media:binary"))

        let rawData = Data("model output".utf8)
        let cborPayload = Data(CBOR.byteString([UInt8](rawData)).encode())
        let checksum = Frame.computeChecksum(cborPayload)
        responseFrames.append(Frame.chunk(reqId: reqId, streamId: "s1", seq: 0, payload: cborPayload, chunkIndex: 0, checksum: checksum))
        responseFrames.append(Frame.streamEnd(reqId: reqId, streamId: "s1", chunkCount: 1))
        responseFrames.append(Frame.end(id: reqId))

        var idx = 0
        let responseRx = AnyIterator<Frame> {
            guard idx < responseFrames.count else { return nil }
            let f = responseFrames[idx]
            idx += 1
            return f
        }

        // demuxPeerResponse returns PeerResponse immediately — not blocking on StreamStart
        let response = demuxPeerResponse(responseRx: responseRx)

        // First 3 items must be LOG frames
        let item1 = response.recv()
        if case .log(let f) = item1 {
            XCTAssertEqual(f.logProgress, 0.1)
            XCTAssertEqual(f.logMessage, "downloading file 1/10")
        } else {
            XCTFail("Expected LOG frame, got \(String(describing: item1))")
        }

        let item2 = response.recv()
        if case .log(let f) = item2 {
            XCTAssertEqual(f.logProgress, 0.5)
            XCTAssertEqual(f.logMessage, "downloading file 5/10")
        } else {
            XCTFail("Expected LOG frame, got \(String(describing: item2))")
        }

        let item3 = response.recv()
        if case .log(let f) = item3 {
            XCTAssertEqual(f.logMessage, "large file in progress")
        } else {
            XCTFail("Expected LOG frame, got \(String(describing: item3))")
        }

        // Next item must be data
        let item4 = response.recv()
        if case .data(let result, _) = item4 {
            let value = try result.get()
            if case .byteString(let bytes) = value {
                XCTAssertEqual(Data(bytes), rawData)
            } else {
                XCTFail("Expected byteString, got \(value)")
            }
        } else {
            XCTFail("Expected Data, got \(String(describing: item4))")
        }

        // Stream must end
        XCTAssertNil(response.recv(), "the response ends at END")
    }

    // TEST840: PeerResponse::collect_bytes rejects unhandled LOG frames.
    func test840_peerResponseCollectBytesRejectsUnhandledLogs() throws {
        let reqId = MessageId.newUUID()

        var responseFrames: [Frame] = []
        responseFrames.append(Frame.streamStart(reqId: reqId, streamId: "s1", mediaUrn: "media:binary"))
        // LOG frames interleaved with data
        responseFrames.append(Frame.progress(id: reqId, progress: 0.25, message: "working"))
        responseFrames.append(Frame.progress(id: reqId, progress: 0.75, message: "almost"))

        let cborPayload = Data(CBOR.byteString([UInt8]("hello".utf8)).encode())
        let checksum = Frame.computeChecksum(cborPayload)
        responseFrames.append(Frame.chunk(reqId: reqId, streamId: "s1", seq: 0, payload: cborPayload, chunkIndex: 0, checksum: checksum))

        responseFrames.append(Frame.log(id: reqId, level: "info", attributionClass: .internal, message: "done"))
        responseFrames.append(Frame.streamEnd(reqId: reqId, streamId: "s1", chunkCount: 1))

        var idx = 0
        let responseRx = AnyIterator<Frame> {
            guard idx < responseFrames.count else { return nil }
            let f = responseFrames[idx]
            idx += 1
            return f
        }

        let response = demuxPeerResponse(responseRx: responseRx)
        XCTAssertThrowsError(try response.collectBytes()) { error in
            guard case StreamError.protocolError(let message) = error else {
                return XCTFail("expected protocolError, got \(error)")
            }
            XCTAssertTrue(message.contains("explicit diagnostic forwarding"))
        }
    }

    // TEST841: PeerResponse::collect_value rejects unhandled LOG frames.
    func test841_peerResponseCollectValueRejectsUnhandledLogs() throws {
        let reqId = MessageId.newUUID()

        var responseFrames: [Frame] = []
        responseFrames.append(Frame.streamStart(reqId: reqId, streamId: "s1", mediaUrn: "media:binary"))
        // LOG frames before data
        responseFrames.append(Frame.progress(id: reqId, progress: 0.5, message: "half"))
        responseFrames.append(Frame.log(id: reqId, level: "debug", attributionClass: .internal, message: "processing"))

        // Single CHUNK with a CBOR unsigned int 42
        let cborPayload = Data(CBOR.unsignedInt(42).encode())
        let checksum = Frame.computeChecksum(cborPayload)
        responseFrames.append(Frame.chunk(reqId: reqId, streamId: "s1", seq: 0, payload: cborPayload, chunkIndex: 0, checksum: checksum))
        responseFrames.append(Frame.streamEnd(reqId: reqId, streamId: "s1", chunkCount: 1))

        var idx = 0
        let responseRx = AnyIterator<Frame> {
            guard idx < responseFrames.count else { return nil }
            let f = responseFrames[idx]
            idx += 1
            return f
        }

        let response = demuxPeerResponse(responseRx: responseRx)
        XCTAssertThrowsError(try response.collectValue()) { error in
            guard case StreamError.protocolError(let message) = error else {
                return XCTFail("expected protocolError, got \(error)")
            }
            XCTAssertTrue(message.contains("explicit diagnostic forwarding"))
        }
    }

    // MARK: - Keepalive Tests (TEST842-844)

    // TEST842: run_with_keepalive returns closure result (fast operation, no keepalive frames)
    func test842_runWithKeepaliveReturnsResult() async throws {
        let captured = CaptureFrameSender()
        let stream = Bifaci.OutputStream(
            sender: captured,
            streamId: "stream-1",
            mediaUrn: "media:test",
            requestId: MessageId.newUUID(),
            routingId: nil,
            maxChunk: DEFAULT_MAX_CHUNK
        )

        // Run a fast operation — no keepalive frame expected (interval is 5s)
        let result: Int = try await stream.runWithKeepalive(progress: 0.25, message: "Loading model") {
            42
        }
        XCTAssertEqual(result, 42, "Closure result must be returned")

        // No keepalive frame should have been emitted (operation was instant)
        let progressFrames = captured.frames.filter { $0.frameType == .log }
        XCTAssertEqual(progressFrames.count, 0, "No keepalive frame for instant operation")
    }

    // TEST7190: runWithKeepalive emits a keepalive progress frame every
    // KEEPALIVE_INTERVAL_SECONDS while the work runs: an operation of 5.5 s
    // produces at least one progress LOG carrying the given progress and
    // message.
    func test7190_runWithKeepaliveEmitsProgressEveryInterval() async throws {
        let captured = CaptureFrameSender()
        let stream = Bifaci.OutputStream(
            sender: captured,
            streamId: "stream-1",
            mediaUrn: "media:test",
            requestId: MessageId.newUUID(),
            routingId: nil,
            maxChunk: DEFAULT_MAX_CHUNK
        )
        XCTAssertEqual(KEEPALIVE_INTERVAL_SECONDS, 5)
        try await stream.runWithKeepalive(progress: 0.25, message: "Loading model") {
            try await Task.sleep(for: .milliseconds(5500))
        }

        let ticks = captured.frames.filter { $0.frameType == .log && $0.logLevel == "progress" }
        XCTAssertFalse(ticks.isEmpty, "a 5.5 s operation must emit a keepalive progress frame")
        for tick in ticks {
            XCTAssertEqual(tick.logProgress, 0.25)
            XCTAssertEqual(tick.logMessage, "Loading model")
        }
    }

    // TEST843: run_with_keepalive returns Ok/Err from closure
    func test843_runWithKeepaliveReturnsResultType() async throws {
        let captured = CaptureFrameSender()
        let stream = Bifaci.OutputStream(
            sender: captured,
            streamId: "stream-1",
            mediaUrn: "media:test",
            requestId: MessageId.newUUID(),
            routingId: nil,
            maxChunk: DEFAULT_MAX_CHUNK
        )

        let result: String = try await stream.runWithKeepalive(progress: 0.5, message: "Loading") {
            "model_loaded"
        }
        XCTAssertEqual(result, "model_loaded")
    }

    // TEST844: run_with_keepalive propagates errors from closure
    func test844_runWithKeepalivePropagatesError() async throws {
        let captured = CaptureFrameSender()
        let stream = Bifaci.OutputStream(
            sender: captured,
            streamId: "stream-1",
            mediaUrn: "media:test",
            requestId: MessageId.newUUID(),
            routingId: nil,
            maxChunk: DEFAULT_MAX_CHUNK
        )

        do {
            let _: Void = try await stream.runWithKeepalive(progress: 0.25, message: "Loading") {
                throw CartridgeRuntimeError.handlerError("load failed")
            }
            XCTFail("Should have thrown")
        } catch let error as CartridgeRuntimeError {
            if case .handlerError(let msg) = error {
                XCTAssertEqual(msg, "load failed")
            } else {
                XCTFail("Expected handlerError, got \(error)")
            }
        }
    }

    // MARK: - ProgressSender Tests (TEST845)

    // TEST845: ProgressSender emits progress and log frames independently of OutputStream
    func test845_progressSenderEmitsFrames() throws {
        let captured = CaptureFrameSender()
        let stream = Bifaci.OutputStream(
            sender: captured,
            streamId: "stream-1",
            mediaUrn: "media:test",
            requestId: MessageId.newUUID(),
            routingId: nil,
            maxChunk: DEFAULT_MAX_CHUNK
        )

        let ps = stream.progressSender()
        try ps.progress(0.5, message: "halfway there")
        ps.log(level: "info", attributionClass: .internal, message: "loading complete")

        XCTAssertEqual(captured.frames.count, 2, "ProgressSender should emit 2 frames")
        XCTAssertEqual(captured.frames[0].frameType, .log)
        XCTAssertEqual(captured.frames[1].frameType, .log)
        // Verify progress frame
        XCTAssertEqual(captured.frames[0].logProgress, 0.5)
        XCTAssertEqual(captured.frames[0].logMessage, "halfway there")
        // Verify log frame
        XCTAssertEqual(captured.frames[1].logLevel, "info")
        XCTAssertEqual(captured.frames[1].logMessage, "loading complete")
    }

    // TEST8100: Swift handler-error classification preserves a source-declared
    // argument URN together with its code, attribution class, and message.
    func test8100_classifyHandlerErrorPreservesOpArgumentAttribution() {
        let error = OpError.classified(
            code: "INVALID_INPUT",
            attributionClass: .input,
            message: "prompt is invalid",
            argUrn: "media:enc=utf8;prompt",
            hint: nil
        )

        let identity = classifyHandlerError(error)

        XCTAssertEqual(identity.code, "INVALID_INPUT")
        XCTAssertEqual(identity.attributionClass, .input)
        XCTAssertEqual(identity.message, "prompt is invalid")
        XCTAssertEqual(identity.argUrn, "media:enc=utf8;prompt")
        XCTAssertNil(identity.hint)
    }

    // TEST7204: a handler that cannot go on without its peer's answer, and
    // throws the peer's error as it came, ends its request with the peer's
    // ERR — its code, class, message and hint — not a HANDLER_ERROR of its
    // own. (mirrors Rust TEST7204)
    func test7204_aForwardedPeerErrorEndsTheRequestAsThePeersErr() throws {
        let refused = StreamError.remoteError(
            code: "CARTRIDGE_INSTALL_FAILED",
            attributionClass: .environment,
            message: "ggufcartridge provides the inference cap and is not installed, and installing it failed",
            argUrn: nil,
            hint: "capdag cartridge install ggufcartridge"
        )
        let frame = handlerErrFrame(id: .newUUID(), error: refused)
        XCTAssertEqual(frame.errorCode, "CARTRIDGE_INSTALL_FAILED")
        XCTAssertEqual(try frame.attributionClass(), .environment)
        XCTAssertEqual(
            frame.errorMessage,
            "ggufcartridge provides the inference cap and is not installed, and installing it failed"
        )
        XCTAssertEqual(try frame.errorHint(), "capdag cartridge install ggufcartridge")

        // The same refusal, carried through the op layer as a classified op
        // failure, keeps its hint.
        let throughOps = handlerErrFrame(id: .newUUID(), error: OpError.classified(
            code: "CARTRIDGE_INSTALL_FAILED",
            attributionClass: .environment,
            message: "ggufcartridge provides the inference cap and is not installed, and installing it failed",
            argUrn: nil,
            hint: "capdag cartridge install ggufcartridge"
        ))
        XCTAssertEqual(throughOps.errorCode, "CARTRIDGE_INSTALL_FAILED")
        XCTAssertEqual(try throughOps.errorHint(), "capdag cartridge install ggufcartridge")

        struct Broke: Error {}
        let own = handlerErrFrame(id: .newUUID(), error: Broke())
        XCTAssertEqual(own.errorCode, "HANDLER_ERROR")
        XCTAssertNil(try own.errorHint())
    }
}

// MARK: - Mock FrameSenders

/// Mock FrameSender for testing (callback-based, private to this file)
private final class MockFrameSender: FrameSender, @unchecked Sendable {
    private let onSend: (Frame) -> Void

    init(onSend: @escaping (Frame) -> Void) {
        self.onSend = onSend
    }

    func send(_ frame: Frame) throws {
        onSend(frame)
    }
}

/// Thread-safe frame-capturing sender for testing
private final class CaptureFrameSender: FrameSender, @unchecked Sendable {
    private let lock = NSLock()
    private var _frames: [Frame] = []

    var frames: [Frame] {
        lock.lock()
        defer { lock.unlock() }
        return _frames
    }

    func send(_ frame: Frame) throws {
        lock.lock()
        _frames.append(frame)
        lock.unlock()
    }
}

extension StreamingAPITests {
    // =========================================================================
    // Peer diagnostic forwarding (mirrors capdag PeerResponse::collect_bytes_forwarding)
    // =========================================================================

    /// Build a PeerResponse over a fixed item list, and an OutputStream whose
    /// emissions are captured, so forwarding can be asserted on the wire.
    private func forwardingFixture(
        _ items: [PeerResponseItem]
    ) -> (peer: PeerResponse, output: Bifaci.OutputStream, sender: CaptureFrameSender) {
        var idx = 0
        let iterator = AnyIterator<PeerResponseItem> {
            guard idx < items.count else { return nil }
            defer { idx += 1 }
            return items[idx]
        }
        let sender = CaptureFrameSender()
        let output = Bifaci.OutputStream(
            sender: sender,
            streamId: "fwd-stream",
            mediaUrn: "media:test",
            requestId: .uint(7),
            routingId: nil,
            maxChunk: 1000
        )
        return (PeerResponse(uncredited: iterator), output, sender)
    }

    // TEST7118: finite peer collection preserves source diagnostics instead of consuming them as data or dropping them. Progress is mapped into the caller's range and argument attribution survives byte-for-byte.
    func test7118_collectBytesForwardingPreservesPeerSideChannels() throws {
        let peerId = MessageId.newUUID()
        let fixture = forwardingFixture([
            .log(Frame.progress(id: peerId, progress: 0.5, message: "halfway")),
            .log(Frame.log(
                id: peerId,
                level: "warn",
                attributionClass: .resource,
                message: "cache pressure",
                argUrn: "media:model-spec"
            )),
            .data(.success(.utf8String("payload")), nil),
        ])

        let bytes = try fixture.peer.collectBytesForwarding(
            output: fixture.output,
            progressBase: 0.2,
            progressWeight: 0.4
        )
        XCTAssertEqual(bytes, Data("payload".utf8), "peer data must still be collected")

        let frames = fixture.sender.frames.filter { $0.frameType == .log }
        XCTAssertEqual(frames.count, 2, "both peer diagnostics must be forwarded")
        // 0.2 + 0.5 * 0.4 = 0.4 — the caller's range, NOT the peer's raw 0.5.
        XCTAssertEqual(try XCTUnwrap(frames[0].logProgress), 0.4, accuracy: 0.0001,
                       "peer progress must be mapped as base + p * weight")
        XCTAssertEqual(frames[0].logMessage, "halfway")
        XCTAssertEqual(try frames[1].attributionClass(), .resource,
                       "the SOURCE's class must survive — never re-classified by the caller")
        XCTAssertEqual(try frames[1].attributionArgUrn(), "media:model-spec",
                       "the source's argument attribution must survive")
    }

    // TEST1949: a peer progress LOG with no numeric value FAILS HARD. Forwarding must not silently drop it or substitute a value — a malformed frame is an emitter defect and must surface as one, which is exactly the failure the engine raises for the same frame.
    func test1949_peerProgressWithoutNumericValueFailsHard() throws {
        // level="progress" with no `progress` key — malformed at the emitter.
        var malformed = Frame(frameType: .log, id: .uint(99))
        malformed.meta = [
            "level": .utf8String("progress"),
            "message": .utf8String("no number here")
        ]
        let fixture = forwardingFixture([.log(malformed)])

        XCTAssertThrowsError(
            try fixture.peer.collectBytesForwarding(
                output: fixture.output,
                progressBase: 0,
                progressWeight: 1
            ),
            "a progress LOG without a numeric value must fail, not pass silently"
        ) { error in
            guard case StreamError.protocolError(let message) = error else {
                return XCTFail("expected a protocol error, got \(error)")
            }
            XCTAssertTrue(message.contains("progress"),
                          "the failure must name the missing progress value: \(message)")
        }
        XCTAssertTrue(
            fixture.sender.frames.filter { $0.logLevel == "progress" }.isEmpty,
            "no progress frame may be emitted from a malformed peer frame"
        )
    }

    // =========================================================================
    // The LOG contract every receiver holds a LOG to, and what a sender sends
    // =========================================================================

    /// A LOG frame whose meta is exactly `meta`, for the fixtures that carry
    /// what no frame constructor writes.
    private func logWithMeta(_ meta: [String: CBOR]) -> Frame {
        var frame = Frame(frameType: .log, id: .uint(99))
        frame.meta = meta
        return frame
    }

    /// Forward `log`, then the peer's payload: what was collected or the
    /// protocol error, and the LOG frames forwarded.
    private func forwardLog(_ log: Frame) -> (result: Result<Data, Error>, forwarded: [Frame]) {
        let fixture = forwardingFixture([.log(log), .data(.success(.utf8String("payload")), nil)])
        let result = Result {
            try fixture.peer.collectBytesForwarding(output: fixture.output, progressBase: 0, progressWeight: 1)
        }
        return (result, fixture.sender.frames.filter { $0.frameType == .log })
    }

    private func refusal(_ result: Result<Data, Error>) -> String {
        switch result {
        case .success:
            return "taken"
        case .failure(StreamError.protocolError(let message)):
            return message
        case .failure(let other):
            return "not a protocol error: \(other)"
        }
    }

    // TEST7390: a progress LOG may carry an empty message, or none: either is taken as an empty message and moves the progress.
    func test7390_aProgressLogMayCarryAnEmptyMessage() throws {
        for (fixture, log) in [
            ("empty", Frame.progress(id: .uint(99), progress: 0.5, message: "")),
            ("absent", logWithMeta(["level": .utf8String("progress"), "progress": .double(0.5)])),
        ] {
            let (result, forwarded) = forwardLog(log)
            XCTAssertEqual(try result.get(), Data("payload".utf8), fixture)
            XCTAssertEqual(forwarded.count, 1, fixture)
            XCTAssertEqual(try XCTUnwrap(forwarded.first, fixture).logRecord(), .progress(progress: 0.5, message: ""), fixture)
        }
    }

    // TEST7391: a progress LOG whose value is absent, NaN or outside [0, 1] is refused, whatever its message, naming the value; nothing is clamped.
    func test7391_aProgressLogNeedsAValueWithinWhole() {
        let cases: [(CBOR?, String)] = [
            (nil, "`progress` value is absent"),
            (.double(.nan), "`progress` value is NaN, outside [0, 1]"),
            (.double(1.7), "`progress` value is 1.7, outside [0, 1]"),
            (.double(-0.2), "`progress` value is -0.2, outside [0, 1]"),
        ]
        for (value, named) in cases {
            for message in ["working", "", nil] as [String?] {
                var meta: [String: CBOR] = ["level": .utf8String("progress")]
                if let value { meta["progress"] = value }
                if let message { meta["message"] = .utf8String(message) }
                let (result, forwarded) = forwardLog(logWithMeta(meta))
                let refused = refusal(result)
                XCTAssertTrue(refused.contains(named), "\(named) \(String(describing: message)): \(refused)")
                XCTAssertTrue(forwarded.isEmpty, "a refused progress LOG moves nothing")
            }
        }
    }

    // TEST7392: a LOG other than progress must carry a non-empty message: one with an empty message, or none, is refused.
    func test7392_aDiagnosticLogNeedsAMessage() {
        let header: [String: CBOR] = [
            "level": .utf8String("info"),
            "attribution_class": .utf8String(AttributionClass.internal.rawValue),
        ]
        var empty = header
        empty["message"] = .utf8String("")
        for (fixture, meta, named) in [
            ("empty", empty, "a LOG at level 'info' whose message is empty"),
            ("absent", header, "a LOG at level 'info' with no text message"),
        ] {
            let (result, forwarded) = forwardLog(logWithMeta(meta))
            let refused = refusal(result)
            XCTAssertTrue(refused.contains(named), "\(fixture): \(refused)")
            XCTAssertTrue(forwarded.isEmpty, "\(fixture): nothing is logged")
        }
    }

    // TEST7393: a progress LOG carries no attribution, a LOG other than progress carries no progress value, and every LOG has a non-empty level: a LOG that breaks one is refused, naming the field.
    func test7393_aLogIsRefusedForAFieldItsKindDoesNotCarry() throws {
        let internalClass = CBOR.utf8String(AttributionClass.internal.rawValue)
        let progress: [String: CBOR] = [
            "level": .utf8String("progress"), "progress": .double(0.5), "message": .utf8String("working"),
        ]
        let diagnostic: [String: CBOR] = [
            "level": .utf8String("info"), "message": .utf8String("careful"), "attribution_class": internalClass,
        ]
        func with(_ base: [String: CBOR], _ key: String, _ value: CBOR) -> [String: CBOR] {
            var meta = base
            meta[key] = value
            return meta
        }
        for (fixture, meta, named) in [
            ("progress with a class", with(progress, "attribution_class", internalClass),
             "a progress LOG that carries `attribution_class`"),
            ("progress with an argument", with(progress, "arg_urn", .utf8String("media:pdf")),
             "a progress LOG that carries `arg_urn`"),
            ("a diagnostic with a progress value", with(diagnostic, "progress", .double(0.5)),
             "a LOG at level 'info' that carries a `progress` value"),
            ("a diagnostic with an empty argument", with(diagnostic, "arg_urn", .utf8String("")),
             "a LOG at level 'info' with no valid attribution: diagnostic arg_urn must not be empty"),
            ("a diagnostic with an unknown class", with(diagnostic, "attribution_class", .utf8String("nobody")),
             "a LOG at level 'info' with no valid attribution: unknown attribution_class 'nobody'"),
            ("an empty level", with(diagnostic, "level", .utf8String("")),
             "a LOG frame whose level is empty"),
        ] {
            let (result, forwarded) = forwardLog(logWithMeta(meta))
            let refused = refusal(result)
            XCTAssertTrue(refused.contains(named), "\(fixture): \(refused)")
            XCTAssertTrue(forwarded.isEmpty, "\(fixture): nothing is forwarded")
        }
        let (result, forwarded) = forwardLog(logWithMeta(diagnostic))
        XCTAssertEqual(try result.get(), Data("payload".utf8), "a well-formed diagnostic is taken")
        XCTAssertEqual(forwarded.count, 1, "a well-formed diagnostic is forwarded")
    }

    // TEST7394: a handler's progress is clamped to [0, 1] before it is sent, by the output stream, its progress sender and runWithKeepalive; a progress of NaN is refused, naming it, and sends nothing.
    func test7394_aSentProgressIsClampedAndNanIsRefused() async throws {
        let captured = CaptureFrameSender()
        let stream = Bifaci.OutputStream(
            sender: captured,
            streamId: "stream-1",
            mediaUrn: "media:test",
            requestId: MessageId.newUUID(),
            routingId: nil,
            maxChunk: DEFAULT_MAX_CHUNK
        )
        let ps = stream.progressSender()
        try stream.progress(1.0000001, message: "a hair past")
        try stream.progress(1.7, message: "past the end")
        try stream.progress(-0.5, message: "")
        try ps.progress(.infinity, message: "unbounded")
        try ps.progress(0.25, message: "a quarter")
        let three: Int = try await stream.runWithKeepalive(progress: 7, message: "loading") { 3 }
        XCTAssertEqual(three, 3)

        for refuse in [
            { try stream.progress(.nan, message: "nothing") },
            { try ps.progress(.nan, message: "nothing") },
        ] as [() throws -> Void] {
            XCTAssertThrowsError(try refuse()) { error in
                guard case CartridgeRuntimeError.handlerError(let detail) = error else {
                    return XCTFail("expected a handler error, got \(error)")
                }
                XCTAssertTrue(detail.contains("progress of NaN"), detail)
            }
        }
        do {
            let _: Void = try await stream.runWithKeepalive(progress: .nan, message: "loading") {}
            XCTFail("a NaN keepalive progress must be refused")
        } catch CartridgeRuntimeError.handlerError(let detail) {
            XCTAssertTrue(detail.contains("progress of NaN"), detail)
        }

        let sent = try captured.frames.filter { $0.frameType == .log }.map { try $0.logRecord() }
        XCTAssertEqual(sent, [
            .progress(progress: 1, message: "a hair past"),
            .progress(progress: 1, message: "past the end"),
            .progress(progress: 0, message: ""),
            .progress(progress: 1, message: "unbounded"),
            .progress(progress: 0.25, message: "a quarter"),
        ], "each value is sent clamped, and a refused one never")
    }
}
