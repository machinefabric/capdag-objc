/// Protocol RUNTIME-layer parity tests — writer terminal gate (L4),
/// counted drops (L8), credit flow control (L9/L10/L12/L14), unbounded
/// streams (L16), unified switch request state (L6/L7), and host stats
/// surfacing. Mirrors the same-numbered tests in
/// capdag/src/bifaci/cartridge_runtime.rs and relay_switch.rs.

import XCTest
import Foundation
@preconcurrency import SwiftCBOR
import CapDAG
@testable import Bifaci

// MARK: - Helpers

/// FrameSender that records every frame it is asked to send.
final class RecordingFrameSender: FrameSender, @unchecked Sendable {
    private var frames: [Frame] = []
    private let lock = NSLock()

    func send(_ frame: Frame) throws {
        lock.lock()
        frames.append(frame)
        lock.unlock()
    }

    func snapshot() -> [Frame] {
        lock.lock()
        defer { lock.unlock() }
        return frames
    }
}

/// Thread-safe boolean flag.
final class LockedFlag: @unchecked Sendable {
    private var value = false
    private let lock = NSLock()
    func set() { lock.lock(); value = true; lock.unlock() }
    func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
}

@available(macOS 10.15.4, iOS 13.4, *)
final class ProtocolRuntimeTests: XCTestCase {

    /// Build a ChannelFrameSender (the runtime's single output serialization
    /// point — the Swift counterpart of the Rust writer thread) writing to a
    /// temp file whose bytes the test decodes back into frames.
    private func makeWireCapture() throws -> (sender: ChannelFrameSender, writer: FrameWriter, drops: DropCounters, stragglers: StragglerCounters, url: URL) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("wire-\(UUID().uuidString).bin")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        let writer = FrameWriter(handle: handle)
        let drops = DropCounters()
        let stragglers = StragglerCounters()
        let sender = ChannelFrameSender(
            writer: writer,
            writerLock: NSLock(),
            seqAssigner: SeqAssigner(),
            drops: drops,
            stragglers: stragglers
        )
        return (sender, writer, drops, stragglers, url)
    }

    /// Decode every length-prefixed frame from a captured wire buffer.
    private func decodeWire(_ url: URL) throws -> [Frame] {
        let buf = try Data(contentsOf: url)
        var frames: [Frame] = []
        var pos = 0
        while pos + 4 <= buf.count {
            let len = Int(UInt32(buf[pos]) << 24 | UInt32(buf[pos + 1]) << 16 | UInt32(buf[pos + 2]) << 8 | UInt32(buf[pos + 3]))
            pos += 4
            frames.append(try decodeFrame(buf.subdata(in: pos..<(pos + len))))
            pos += len
        }
        XCTAssertEqual(pos, buf.count, "trailing bytes on the wire")
        return frames
    }

    private func makeChunk(rid: MessageId, streamId: String, index: UInt64, byte: UInt8) -> Frame {
        let payload = Data(CBOR.byteString([byte]).encode())
        let checksum = Frame.computeChecksum(payload)
        return Frame.chunk(reqId: rid, streamId: streamId, seq: index, payload: payload, chunkIndex: index, checksum: checksum)
    }

    // MARK: - Writer terminal gate (L4)

    // TEST7020: A flow frame reaching the writer after the flow's END has been written is suppressed as a benign counted straggler (never a drop) — END is the last flow frame on the wire.
    func test7020_writerGateSuppressesPostTerminalStragglers() throws {
        let rid = MessageId.newUUID()
        let (sender, _, drops, stragglers, url) = try makeWireCapture()

        // In-order: chunk, END — both written.
        let payload = Data([1, 2, 3])
        let checksum = Frame.computeChecksum(payload)
        let chunk = Frame.chunk(reqId: rid, streamId: "s1", seq: 0, payload: payload, chunkIndex: 0, checksum: checksum)
        try sender.send(chunk)
        let end = Frame.endOkWith(id: rid, finalPayload: nil, progress: 1.0, message: nil)
        try sender.send(end)

        // The detached-sender race: a straggler progress LOG enqueued after
        // the handler returned reaches the writer after END. Suppressed as a
        // benign counted straggler — never a drop.
        let straggler = Frame.progress(id: rid, progress: 1.0, message: "late keepalive")
        try sender.send(straggler) // benign suppression — not an error
        XCTAssertEqual(stragglers.get(.log), 1, "the suppressed straggler is counted as benign, named by frame type")
        XCTAssertEqual(drops.total, 0, "benign stragglers must never count as drops")

        let frames = try decodeWire(url)
        XCTAssertEqual(frames.count, 2, "straggler must not reach the wire")
        XCTAssertEqual(frames[0].frameType, .chunk)
        XCTAssertEqual(frames[1].frameType, .end)
        XCTAssertEqual(frames.last?.frameType, .end, "END is the last flow frame on the wire (L4)")
        // Seq is contiguous and terminal-final
        XCTAssertEqual(frames[0].seq, 0)
        XCTAssertEqual(frames[1].seq, 1)
    }

    // TEST7021: The writer gate is precise — flow frames before END are written, non-flow frames (heartbeat, credit) still pass after a flow's terminal, and only that flow is gated.
    func test7021_writerGatePrecision() throws {
        let ridA = MessageId.uint(1)
        let ridB = MessageId.uint(2)
        let (sender, _, drops, stragglers, url) = try makeWireCapture()

        // Progress before END is written (the gate never over-drops).
        try sender.send(Frame.progress(id: ridA, progress: 0.5, message: "halfway"))
        try sender.send(Frame.endOk(id: ridA, finalPayload: nil))

        // Non-flow frames for the terminated flow still pass (heartbeats and
        // credit must never be blocked by data-flow termination).
        try sender.send(Frame.heartbeat(id: ridA))
        try sender.send(Frame.credit(targetRid: ridA, streamId: nil, credits: 4, direction: .response))

        // A different flow is untouched by A's terminal.
        try sender.send(Frame.progress(id: ridB, progress: 0.1, message: "other request"))

        // But a flow frame for A is gated.
        try sender.send(Frame.log(id: ridA, level: "info", attributionClass: .internal, message: "late"))

        let frames = try decodeWire(url)
        XCTAssertEqual(
            frames.map { $0.frameType },
            [.log, .end, .heartbeat, .credit, .log]
        )
        XCTAssertEqual(stragglers.get(.log), 1, "only A's late flow frame was suppressed, as a benign straggler")
        XCTAssertEqual(drops.total, 0, "benign stragglers must never count as drops")
    }

    // TEST7027: A frame sent through a ChannelFrameSender whose receiver is gone is a counted channel_closed drop, never a silent loss.
    func test7027_channelClosedSendsAreCounted() throws {
        let (sender, writer, drops, _, _) = try makeWireCapture()

        // Receiver alive: send succeeds, nothing counted.
        let frame = Frame.progress(id: .newUUID(), progress: 0.4, message: "working")
        try sender.send(frame)
        XCTAssertEqual(drops.get(.channelClosed), 0)

        // Receiver gone (writer closed): send fails AND the drop is counted.
        writer.close()
        XCTAssertThrowsError(try sender.send(frame)) { error in
            XCTAssertTrue("\(error)".contains("Output channel closed"), "\(error)")
        }
        XCTAssertEqual(drops.get(.channelClosed), 1)
        _ = try? sender.send(frame)
        XCTAssertEqual(drops.get(.channelClosed), 2, "every dropped frame increments exactly once (L8)")
    }

    // TEST7086: The runtime's counters keep the two categories apart — benign
    // writer-gate stragglers land in the straggler counters (named by frame
    // type), a closed-channel send is a genuine drop — each counted exactly
    // once, and neither pollutes the other (L8/L4).
    func test7086_dropSnapshotMatchesInducedDrops() throws {
        let rid = MessageId.newUUID()
        let (sender, writer, drops, stragglers, _) = try makeWireCapture()

        // Source 1: benign post-terminal stragglers at the writer gate (two).
        try sender.send(Frame.endOk(id: rid, finalPayload: nil))
        for _ in 0..<2 {
            try sender.send(Frame.progress(id: rid, progress: 1.0, message: "straggler"))
        }

        // Source 2: closed-channel send (one genuine drop). Must use a FRESH
        // rid: `rid`'s END is already on the wire, so a frame for it would be
        // claimed by the terminal gate (benign straggler) before ever
        // reaching the closed writer.
        writer.close()
        _ = try? sender.send(Frame.log(id: MessageId.newUUID(), level: "info", attributionClass: .internal, message: "dead channel"))

        let stragglerSnap = stragglers.snapshot()
        XCTAssertEqual(stragglerSnap.total, 2, "each benign straggler counted exactly once (L4)")
        XCTAssertEqual(stragglerSnap.byFrameType["log"], 2)

        let snap = drops.snapshot()
        XCTAssertEqual(snap.total, 1, "each genuine drop counted exactly once (L8)")
        XCTAssertEqual(snap.byReason["channel_closed"], 1)
        XCTAssertEqual(
            snap.byReasonFrameType["channel_closed"]?["log"], 1,
            "the drop is named by frame type")
        XCTAssertNil(snap.byReason["post_terminal"], "benign stragglers never appear among drops")
    }

    // MARK: - Sequence item reassembly (RFC 8742 fragments)

    private func makeFragmentChunk(rid: MessageId, streamId: String, index: UInt64, payload: Data, meta: StreamMeta? = nil) -> Frame {
        let checksum = Frame.computeChecksum(payload)
        var frame = Frame.chunk(reqId: rid, streamId: streamId, seq: index, payload: payload, chunkIndex: index, checksum: checksum)
        frame.meta = meta
        return frame
    }

    // TEST1300: A sequence item CBOR-encoded once and split across multiple CHUNK frames (the emitListItem framing) reassembles into exactly one delivered item.
    func test1300_sequenceItemFragmentsReassembleIntoOneItem() throws {
        let rid = MessageId.newUUID()
        let frames = BlockingQueue<Frame>()

        // One large item, encoded once, then fragmented — exactly what
        // emitListItem does for an item bigger than maxChunk. Per-frame
        // decoding of any fragment fails, which is how cap→cap forwarding
        // of rendered page images broke in the reference.
        let itemBytes = (0..<60_000).map { UInt8($0 % 251) }
        let encoded = Data(CBOR.byteString(itemBytes).encode())
        let fragmentSize = 16 * 1024
        XCTAssertGreaterThan(encoded.count, fragmentSize, "item must span multiple fragments")

        // Per-item metadata rides the item's FIRST fragment only (the
        // emitListItem contract) and must survive reassembly.
        let itemMeta: StreamMeta = ["title": .utf8String("page 1")]

        frames.push(Frame.streamStart(reqId: rid, streamId: "s1", mediaUrn: "media:ext=png;image", isSequence: true))
        var index: UInt64 = 0
        var offset = 0
        while offset < encoded.count {
            let end = min(offset + fragmentSize, encoded.count)
            frames.push(makeFragmentChunk(
                rid: rid,
                streamId: "s1",
                index: index,
                payload: encoded.subdata(in: offset..<end),
                meta: index == 0 ? itemMeta : nil
            ))
            index += 1
            offset = end
        }
        // A second, single-fragment item follows — reassembly must realign
        // on the item boundary, not swallow it into the first.
        let second = Data(CBOR.byteString([7, 7, 7]).encode())
        frames.push(makeFragmentChunk(rid: rid, streamId: "s1", index: index, payload: second))
        frames.push(Frame.streamEnd(reqId: rid, streamId: "s1", chunkCount: index + 1))
        frames.push(Frame.end(id: rid))
        frames.finish()

        let package = demuxMultiStream(frameIterator: AnyIterator { frames.dequeue() })
        let inputStream = try XCTUnwrap(package.nextStream()).get()
        var items: [(CBOR, StreamMeta?)] = []
        var iterator = inputStream.makeIterator()
        while let item = iterator.next() {
            items.append(try item.get())
        }
        XCTAssertEqual(items.count, 2, "exactly two items")
        XCTAssertEqual(items[0].0, CBOR.byteString(itemBytes), "fragments must reassemble into the original item")
        XCTAssertEqual(items[0].1, itemMeta, "first fragment's meta rides the reassembled item")
        XCTAssertEqual(items[1].0, CBOR.byteString([7, 7, 7]))
        XCTAssertNil(items[1].1)
    }

    // TEST1301: A sequence stream that ENDs mid-item (trailing fragment bytes that never complete a CBOR item) surfaces a hard decode error instead of silently dropping the partial item.
    func test1301_sequenceStreamTruncatedMidItemFailsHard() throws {
        let rid = MessageId.newUUID()
        let frames = BlockingQueue<Frame>()

        let encoded = Data(CBOR.byteString([UInt8](repeating: 42, count: 4096)).encode())
        // Send only a strict prefix of the item, then STREAM_END.
        let prefix = encoded.subdata(in: 0..<(encoded.count / 2))

        frames.push(Frame.streamStart(reqId: rid, streamId: "s1", mediaUrn: "media:ext=png;image", isSequence: true))
        frames.push(makeFragmentChunk(rid: rid, streamId: "s1", index: 0, payload: prefix))
        frames.push(Frame.streamEnd(reqId: rid, streamId: "s1", chunkCount: 1))
        frames.push(Frame.end(id: rid))
        frames.finish()

        let package = demuxMultiStream(frameIterator: AnyIterator { frames.dequeue() })
        let inputStream = try XCTUnwrap(package.nextStream()).get()
        var iterator = inputStream.makeIterator()
        let item = try XCTUnwrap(iterator.next(), "truncation must surface, not close silently")
        XCTAssertThrowsError(try item.get()) { error in
            XCTAssertTrue("\(error)".contains("mid-item"), "\(error)")
        }
    }

    // TEST1302: Continuation fragments of a multi-frame sequence item are credited back by the demux on arrival — the handler grants one frame per consumed item, so without fragment grants an item spanning more frames than the credit window could never finish arriving.
    func test1302_sequenceFragmentFramesAreCreditedOnArrival() throws {
        let grantSink = RecordingFrameSender()
        let rid = MessageId.newUUID()
        let frames = BlockingQueue<Frame>()

        // One item spanning 4 fragments against a credit window of 2: only
        // demux-side fragment grants keep the producer's window open.
        let itemBytes = [UInt8](repeating: 9, count: 4096)
        let encoded = Data(CBOR.byteString(itemBytes).encode())
        let fragmentSize = (encoded.count + 3) / 4

        frames.push(Frame.streamStart(reqId: rid, streamId: "s1", mediaUrn: "media:ext=png;image", isSequence: true))
        var index: UInt64 = 0
        var offset = 0
        while offset < encoded.count {
            let end = min(offset + fragmentSize, encoded.count)
            frames.push(makeFragmentChunk(rid: rid, streamId: "s1", index: index, payload: encoded.subdata(in: offset..<end)))
            index += 1
            offset = end
        }
        XCTAssertEqual(index, 4)
        frames.push(Frame.streamEnd(reqId: rid, streamId: "s1", chunkCount: index))
        frames.push(Frame.end(id: rid))
        frames.finish()

        let package = demuxMultiStream(
            frameIterator: AnyIterator { frames.dequeue() },
            credit: InputCreditContext(sender: grantSink, rid: rid, xid: nil, initialCredit: 2)
        )
        let inputStream = try XCTUnwrap(package.nextStream()).get()
        var iterator = inputStream.makeIterator()
        let first = try XCTUnwrap(iterator.next())
        XCTAssertEqual(try first.get().0, CBOR.byteString(itemBytes))
        XCTAssertNil(iterator.next())

        // Continuation fragments (all but the item's first frame) must have
        // been credited by the demux as they arrived: 3 immediate one-frame
        // grants. The item's own frame is granted by handler consumption.
        var demuxGranted: UInt64 = 0
        for frame in grantSink.snapshot() where frame.frameType == .credit {
            demuxGranted += frame.creditCount ?? 0
        }
        XCTAssertGreaterThanOrEqual(demuxGranted, index - 1, "expected at least \(index - 1) fragment credits, saw \(demuxGranted)")
    }

    // MARK: - Credit flow control (L9/L10/L12/L14)

    // TEST7050: A credited sender emits exactly its window of chunks then stalls until a CREDIT grant arrives — observed on the frame channel.
    func test7050_senderStallsAtWindowAndResumesOnGrant() async throws {
        let sender = RecordingFrameSender()
        let router = CreditRouter()
        let rid = MessageId.newUUID()
        // Window of 4 chunks; payload needs 6 chunks at maxChunk=4 bytes.
        let output = Bifaci.OutputStream(
            sender: sender,
            streamId: "s1",
            mediaUrn: "media:enc=utf8",
            requestId: rid,
            routingId: nil,
            maxChunk: 4,
            initialCredit: 4,
            creditRouter: router
        )
        try output.start(isSequence: false)

        let data = Data((0..<24).map { UInt8($0) }) // 6 chunks of 4 bytes
        let finished = LockedFlag()
        let writerTask = Task {
            try await output.write(data)
            // write() coalesces (24 bytes is far under the batch threshold);
            // close() flushes the batch, so the window stall now happens
            // inside close's flush — same wire behavior, same law.
            try await output.close()
            finished.set()
        }

        // Exactly STREAM_START + 4 chunks appear, then the sender stalls.
        try await Task.sleep(nanoseconds: 100_000_000)
        let before = sender.snapshot()
        XCTAssertEqual(before.first?.frameType, .streamStart)
        let chunksBefore = before.filter { $0.frameType == .chunk }.count
        XCTAssertEqual(chunksBefore, 4, "sender must stall at exactly the window")
        XCTAssertFalse(finished.get(), "writer must be blocked on credit")

        // Grant 2 → the remaining 2 chunks + STREAM_END flow; data is intact
        // and chunk indexes are contiguous (nothing lost or reordered).
        router.grant(Frame.credit(targetRid: rid, streamId: "s1", credits: 2, direction: .response))
        try await writerTask.value

        let all = sender.snapshot()
        let chunksAfter = all.filter { $0.frameType == .chunk }.count - chunksBefore
        XCTAssertEqual(chunksAfter, 2, "grant releases exactly the granted chunks")
        XCTAssertEqual(all.last?.frameType, .streamEnd)
        let indexes = all.filter { $0.frameType == .chunk }.compactMap { $0.chunkIndex }
        XCTAssertEqual(indexes, [0, 1, 2, 3, 4, 5], "in order, none lost")
    }

    // TEST7062: LOG/progress frames flow while the data window is exhausted — control frames are never credited.
    func test7062_logFlowsWhileWindowExhausted() async throws {
        let sender = RecordingFrameSender()
        let router = CreditRouter()
        let rid = MessageId.newUUID()
        let output = Bifaci.OutputStream(
            sender: sender,
            streamId: "s1",
            mediaUrn: "media:enc=utf8",
            requestId: rid,
            routingId: nil,
            maxChunk: 4,
            initialCredit: 1,
            creditRouter: router
        )
        try output.start(isSequence: false)

        // Exhaust the window (1 chunk), then block trying to send another.
        // write() coalesces (8 bytes is far under the batch threshold), so the
        // explicit flush is what ships the batch: 2 chunks at maxChunk 4,
        // blocking after the first consumes the whole window.
        let finished = LockedFlag()
        let writerTask = Task {
            _ = try? await output.write(Data(repeating: 0, count: 8))
            _ = try? await output.flush() // blocks after chunk 1 (window = 1)
            finished.set()
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(finished.get(), "data sender must be stalled")

        // Progress still flows — uncredited (L14).
        try output.progress(0.5, message: "still alive")
        let sawProgress = sender.snapshot().contains {
            $0.frameType == .log && $0.logProgress == 0.5
        }
        XCTAssertTrue(sawProgress, "progress must bypass the exhausted data window")

        // Release the blocked writer (L13) so the task exits cleanly.
        router.closeRequest(rid: rid, reason: "END")
        _ = await writerTask.value
    }

    // TEST7052: Input consumption emits batched CREDIT grants — roughly one grant per half-window consumed, not one per chunk.
    func test7052_inputGrantsAreBatched() throws {
        let grantSink = RecordingFrameSender()
        let rid = MessageId.newUUID()
        let frames = BlockingQueue<Frame>()

        // Stream 16 chunks through a credited demux with window 8.
        frames.push(Frame.streamStart(reqId: rid, streamId: "s1", mediaUrn: "media:enc=utf8", isSequence: false))
        // A CONFORMING producer: first burst = the initial window (8)...
        for i in 0..<8 {
            frames.push(makeChunk(rid: rid, streamId: "s1", index: UInt64(i), byte: UInt8(i)))
        }

        let package = demuxMultiStream(
            frameIterator: AnyIterator { frames.dequeue() },
            credit: InputCreditContext(sender: grantSink, rid: rid, xid: nil, initialCredit: 8)
        )
        let stream = try XCTUnwrap(package.nextStream()).get
        let inputStream = try stream()
        // Let the demux forward all 8 pre-queued chunks before consuming so
        // phase-1 consumption never hits an empty channel (no flushes fire
        // and batching is deterministic).
        Thread.sleep(forTimeInterval: 0.1)
        var iterator = inputStream.makeIterator()
        var consumed = 0
        for _ in 0..<8 {
            let item = try XCTUnwrap(iterator.next())
            _ = try item.get()
            consumed += 1
        }
        // ...then the rest only after consumption granted more window.
        for i in 8..<16 {
            frames.push(makeChunk(rid: rid, streamId: "s1", index: UInt64(i), byte: UInt8(i)))
        }
        frames.push(Frame.streamEnd(reqId: rid, streamId: "s1", chunkCount: 16))
        frames.push(Frame.end(id: rid))
        frames.finish()
        while let item = iterator.next() {
            _ = try item.get()
            consumed += 1
        }
        XCTAssertEqual(consumed, 16)

        var grants: [UInt64] = []
        for frame in grantSink.snapshot() {
            XCTAssertEqual(frame.frameType, .credit)
            grants.append(try XCTUnwrap(frame.creditCount))
        }
        // The first 8 items were pre-queued, so their consumption never hits
        // an empty channel: no flushes fire and batching is deterministic —
        // exactly two grants of batch size 4.
        XCTAssertTrue(
            grants.count >= 2 && grants[0] == 4 && grants[1] == 4,
            "pre-queued consumption must batch deterministically at window/2: \(grants)"
        )
        // The second phase races the demux forwarding, so flush-before-block
        // (L10 corollary) may legally split grants below the batch size. The
        // invariants that hold under any scheduling: strictly fewer grant
        // frames than chunks (batching is real), and everything consumed
        // before the final block is granted (allowing at most batch-1 pending
        // at stream close, when granting is moot — the sender is done).
        let total = grants.reduce(0, +)
        XCTAssertLessThan(
            grants.count, 16,
            "fewer grant frames than chunks — batching must be real: \(grants)"
        )
        XCTAssertTrue(
            (13...16).contains(total),
            "all consumption granted (≤ batch-1 pending at close): total=\(total) \(grants)"
        )
        // Note: 16 chunks arrive against an 8-window with grants extending it
        // as the handler consumes — the shared window accounting is what lets
        // the producer legally exceed the initial window (L10).
    }

    // TEST7063: A receiver flushes pending sub-batch grants before blocking on an empty input — progress is guaranteed even when the sender's window is smaller than the receiver's grant batch threshold.
    func test7063_pendingGrantsFlushBeforeBlocking() throws {
        let grantSink = RecordingFrameSender()
        let rid = MessageId.newUUID()
        let frames = BlockingQueue<Frame>()

        // Receiver negotiated a 32 window → batch threshold 16. The sender
        // (a different link) has a window of only 8: it emits 8 chunks and
        // stalls, BELOW the receiver's batch threshold.
        frames.push(Frame.streamStart(reqId: rid, streamId: "s1", mediaUrn: "media:enc=utf8", isSequence: false))
        for i in 0..<8 {
            frames.push(makeChunk(rid: rid, streamId: "s1", index: UInt64(i), byte: UInt8(i)))
        }
        // Channel stays open — the sender is stalled, not finished.

        let package = demuxMultiStream(
            frameIterator: AnyIterator { frames.dequeue() },
            credit: InputCreditContext(sender: grantSink, rid: rid, xid: nil, initialCredit: 32)
        )
        let inputStream = try XCTUnwrap(package.nextStream()).get()
        // Let the demux forward all 8 pre-queued chunks before consuming so
        // the consumer never hits an empty channel mid-batch (a partial
        // flush would split the single deterministic 8-chunk grant).
        Thread.sleep(forTimeInterval: 0.1)

        // Consume all 8 available items, then attempt the 9th — which blocks
        // on the empty channel and MUST flush the pending 8-chunk grant first.
        let consumerReleased = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            var iterator = inputStream.makeIterator()
            for _ in 0..<8 {
                _ = try? iterator.next()?.get()
            }
            // Blocks (sender stalled) — but only AFTER flushing grants.
            _ = iterator.next()
            consumerReleased.signal()
        }

        // The flushed grant must arrive even though 8 < batch(16).
        let deadline = Date().addingTimeInterval(2)
        var grantFrames: [Frame] = []
        while Date() < deadline {
            grantFrames = grantSink.snapshot()
            if !grantFrames.isEmpty { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        let grant = try XCTUnwrap(
            grantFrames.first,
            "pending grants must flush before blocking (L10 corollary)"
        )
        XCTAssertEqual(grant.frameType, .credit)
        XCTAssertEqual(
            grant.creditCount, 8,
            "the full pending consumption is granted on flush"
        )

        // Release the parked consumer so the thread exits cleanly.
        frames.finish()
        XCTAssertEqual(consumerReleased.wait(timeout: .now() + 2), .success)
    }

    // TEST7053: A chunk received beyond the granted window is a CREDIT_VIOLATION error on that stream; the request goes on: another stream of the same request is still delivered whole (L12).
    func test7053_overWindowChunkIsCreditViolation() throws {
        let grantSink = RecordingFrameSender()
        let rid = MessageId.newUUID()
        let frames = BlockingQueue<Frame>()

        for streamId in ["s1", "s2"] {
            frames.push(Frame.streamStart(reqId: rid, streamId: streamId, mediaUrn: "media:enc=utf8", isSequence: false))
        }
        // Window is 2; a misbehaving sender pushes 3 chunks on s1 with no
        // grants possible (nothing consumed yet), and keeps to the window on s2.
        for i in 0..<3 {
            frames.push(makeChunk(rid: rid, streamId: "s1", index: UInt64(i), byte: UInt8(i)))
        }
        for i in 0..<2 {
            frames.push(makeChunk(rid: rid, streamId: "s2", index: UInt64(i), byte: UInt8(i)))
        }
        frames.push(Frame.streamEnd(reqId: rid, streamId: "s1", chunkCount: 3))
        frames.push(Frame.streamEnd(reqId: rid, streamId: "s2", chunkCount: 2))
        frames.push(Frame.end(id: rid))
        frames.finish()

        let package = demuxMultiStream(
            frameIterator: AnyIterator { frames.dequeue() },
            credit: InputCreditContext(sender: grantSink, rid: rid, xid: nil, initialCredit: 2)
        )
        let s1 = try XCTUnwrap(package.nextStream()).get()
        let s2 = try XCTUnwrap(package.nextStream()).get()
        // The demux has seen every chunk once the request has ended, and only
        // then is anything consumed — so no grant can extend the window and
        // the third chunk is a violation by construction, not by a sleep that
        // a loaded machine outlasts.
        XCTAssertNil(package.nextStream(), "the request has two streams and then ends: the violation breaks only s1")
        var first = s1.makeIterator()
        // First two chunks are within the window.
        XCTAssertNoThrow(try XCTUnwrap(first.next()).get())
        XCTAssertNoThrow(try XCTUnwrap(first.next()).get())
        // The third is the violation.
        let third = try XCTUnwrap(first.next(), "violation must be surfaced, not silently dropped")
        XCTAssertThrowsError(try third.get()) { error in
            XCTAssertTrue(
                "\(error)".contains("CREDIT_VIOLATION"),
                "error must carry the CREDIT_VIOLATION code: \(error)"
            )
        }
        // The request goes on: s2 is delivered whole.
        var second = s2.makeIterator()
        XCTAssertNoThrow(try XCTUnwrap(second.next()).get())
        XCTAssertNoThrow(try XCTUnwrap(second.next()).get())
        XCTAssertNil(second.next(), "s2 ends after its two chunks")
    }

    /// A request whose stream `s` carries one chunk per index given, then a
    /// STREAM_END saying `chunkCount`, then END, read by the demux as a
    /// handler reads it.
    private func demuxOf(_ indices: [UInt64], chunkCount: UInt64) -> InputPackage {
        let rid = MessageId.newUUID()
        let frames = BlockingQueue<Frame>()
        frames.push(Frame.streamStart(reqId: rid, streamId: "s", mediaUrn: "media:enc=utf8", isSequence: false))
        for i in indices {
            frames.push(makeChunk(rid: rid, streamId: "s", index: i, byte: UInt8(i)))
        }
        frames.push(Frame.streamEnd(reqId: rid, streamId: "s", chunkCount: chunkCount))
        frames.push(Frame.end(id: rid))
        frames.finish()
        return demuxMultiStream(frameIterator: AnyIterator { frames.dequeue() })
    }

    /// Everything the handler is given, in order: each stream's items, and any
    /// error, as text.
    private func handlerSees(_ package: InputPackage) -> [String] {
        var seen: [String] = []
        while let stream = package.nextStream() {
            switch stream {
            case .success(let stream):
                var items = stream.makeIterator()
                while let item = items.next() {
                    switch item {
                    case .success: seen.append("item")
                    case .failure(let error): seen.append("stream error: \(error)")
                    }
                }
            case .failure(let error):
                seen.append("package error: \(error)")
            }
        }
        return seen
    }

    // TEST7191: A request stream whose CHUNKs carry chunk_index 0 then 2 gives its handler a protocol error naming the chunk out of place, the stream, and the index expected and the one received.
    func test7191_chunkOutOfPlaceIsAProtocolError() {
        let seen = handlerSees(demuxOf([0, 2], chunkCount: 2))
        XCTAssertTrue(
            seen.contains { $0.contains("chunk out of place on stream s: expected 1, got 2") },
            "the out-of-place chunk must be an error, saw \(seen)"
        )
        XCTAssertEqual(seen.filter { $0 == "item" }.count, 1, "only the chunk in place is delivered: \(seen)")
    }

    // TEST7192: A stream of two CHUNKs ended by a STREAM_END whose chunk_count is 3 gives a protocol error naming the count wrong: sent 2, said 3.
    func test7192_chunkCountWrongIsAProtocolError() {
        let seen = handlerSees(demuxOf([0, 1], chunkCount: 3))
        XCTAssertTrue(
            seen.contains { $0.contains("chunk count wrong on stream s: sent 2, said 3") },
            "the wrong count must be an error, saw \(seen)"
        )
    }

    // MARK: - Unbounded streams (L16)

    // TEST7070: An unbounded input stream is consumed live — the handler observes early items while the producer is still emitting, and the stream reports itself unbounded.
    func test7070_unboundedInputConsumedLive() throws {
        let rid = MessageId.newUUID()
        let frames = BlockingQueue<Frame>()

        // Announce an UNBOUNDED stream and send only the first item.
        frames.push(Frame.streamStartUnbounded(reqId: rid, streamId: "live", mediaUrn: "media:enc=utf8", isSequence: true))
        frames.push(makeChunk(rid: rid, streamId: "live", index: 0, byte: 0))

        let package = demuxMultiStream(frameIterator: AnyIterator { frames.dequeue() })
        let stream = try XCTUnwrap(package.nextStream()).get()
        XCTAssertTrue(stream.isUnbounded, "STREAM_START flag must surface")

        // The handler receives item 0 while the producer has not produced
        // item 1 — no buffering-to-completion (L16).
        var iterator = stream.makeIterator()
        let (v0, _) = try XCTUnwrap(iterator.next()).get()
        XCTAssertEqual(v0, CBOR.byteString([0]))

        // Producer continues; consumer keeps up item by item.
        frames.push(makeChunk(rid: rid, streamId: "live", index: 1, byte: 1))
        let (v1, _) = try XCTUnwrap(iterator.next()).get()
        XCTAssertEqual(v1, CBOR.byteString([1]))

        // The unbounded stream still ENDS cleanly — no chunk_count promise.
        frames.push(Frame.streamEndUnbounded(reqId: rid, streamId: "live"))
        frames.push(Frame.end(id: rid))
        frames.finish()
        XCTAssertNil(iterator.next(), "stream closes after STREAM_END")
    }

    // TEST7073: Buffering collectors refuse unbounded streams with a hard error instead of buffering without bound.
    func test7073_collectRefusesUnboundedStreams() throws {
        func makeUnbounded() -> Bifaci.InputStream {
            let queue = BlockingQueue<Result<(CBOR, StreamMeta?), StreamError>>()
            queue.push(.success((.byteString([1]), nil)))
            // Producer stays open — an unbounded collect would hang forever;
            // the guard must reject BEFORE consuming.
            return Bifaci.InputStream(
                mediaUrn: "media:enc=utf8",
                rx: AnyIterator { queue.dequeue() },
                unbounded: true
            )
        }

        func assertRefused(_ body: @autoclosure () throws -> Any) {
            XCTAssertThrowsError(try body()) { error in
                XCTAssertTrue("\(error)".contains("unbounded"), "\(error)")
            }
        }

        assertRefused(try makeUnbounded().collectBytes())
        assertRefused(try makeUnbounded().collectItems())
        assertRefused(try makeUnbounded().collectValue())
        assertRefused(try makeUnbounded().collectCborSequence())
    }
}

// MARK: - Switch-layer unified request state (L6/L7) + stats surfacing

@available(macOS 10.15.4, iOS 13.4, *)
final class ProtocolSwitchTests: XCTestCase {

    // Helper: RelayNotify payload with capability URNs wrapped in a synthetic
    // installed cartridge (the wire schema embeds caps in cap_groups).
    private func sendNotify(writer: FrameWriter, capabilities: [String], limits: Limits) throws {
        let groupCaps: [[String: Any]] = capabilities.map { urn in
            return ["urn": urn, "title": "test", "aliases": ["test"], "args": [] as [Any]]
        }
        let manifestBytes = try JSONSerialization.data(withJSONObject: [
            "discovered": true, "installed_cartridges": [[
                "registry_url": NSNull(),
                "channel": "release",
                "id": "test-cartridge",
                "version": "0.0.0",
                "sha256": String(repeating: "0", count: 64),
                "runtime_stats": [
                    "running": true,
                    // One at-rest singleton per advertised cap (canonical
                    // URN) plus the mandatory `all` pool.
                    "pools": CborRelaySwitchTests.testPoolStatesJSON(capUrns: capabilities),
                    "active_request_count": 0,
                    "peer_request_count": 0,
                    "memory_footprint_mb": 0,
                    "memory_rss_mb": 0,
                    "restart_count": 0,
                ] as [String: Any],
                "cap_groups": [[
                    "name": "test",
                    "caps": groupCaps,
                    "adapter_urns": [] as [String],
                ]],
            ]]
        ])
        try writer.write(Frame.relayNotify(manifest: manifestBytes, limits: limits))
    }

    // Helper: answer the identity verification RelaySwitch init performs
    // (the Swift analogue of Rust's slave_notify_with_identity).
    private func handleIdentityVerification(reader: FrameReader, writer: FrameWriter) throws {
        var nonce = Data()
        var reqId: MessageId? = nil
        var xid: MessageId? = nil
        let streamId = "identity-verify"
        while true {
            guard let frame = try reader.read() else { return }
            switch frame.frameType {
            case .req:
                reqId = frame.id
                xid = frame.routingId
            case .streamStart, .streamEnd:
                break
            case .chunk:
                if let p = frame.payload { nonce.append(p) }
            case .end:
                guard let id = reqId else { return }
                // On the question's own flow and numbered, as a host sends it.
                let seq = SeqAssigner()
                for var frame in [
                    Frame.streamStart(reqId: id, streamId: streamId, mediaUrn: "media:"),
                    Frame.chunk(reqId: id, streamId: streamId, seq: 0, payload: nonce, chunkIndex: 0, checksum: Frame.computeChecksum(nonce)),
                    Frame.streamEnd(reqId: id, streamId: streamId, chunkCount: 1),
                    Frame.end(id: id),
                ] {
                    frame.routingId = xid
                    seq.assign(&frame)
                    try writer.write(frame)
                }
                return
            case .policy where reqId == nil:
                // The switch's policy comes first (12.2 §Policy).
                break
            default:
                return
            }
        }
    }

    /// Register an externally-waiting request directly in the switch's
    /// unified table (the Swift analogue of the Rust tests' direct
    /// `switch.requests.write().await.register(...)`).
    private func registerExternal(
        _ switch_: RelaySwitch,
        key: RequestKey,
        destination: Int,
        channel: BlockingQueue<Frame>?
    ) throws {
        try switch_.requests.register(key, RequestState(
            routing: RoutingEntry(sourceMasterIdx: nil, destinationMasterIdx: destination),
            origin: nil,
            externalChannel: channel.map { q in { frame in q.push(frame); return true } },
            isPeer: false,
            initialCredit: DEFAULT_INITIAL_CREDIT
        ))
    }

    // TEST7059: Terminal frames release ALL request state and every
    // registration is accounted exactly once (L7/L13) — across a mixed
    // workload of END-, ERR-, and cancel-terminated requests the active
    // table drains to empty and the terminated-by-kind counts sum to the
    // total registrations. A leaked entry keeps `active` non-empty; a
    // double- or un-counted termination breaks the conservation equation.
    // (The reference runs this over a real cartridge execution; the law
    // under test lives in the switch's request table, which is the layer
    // this mirror implements.)
    func test7059_terminalEndReleasesCreditAndLeaksNoState() throws {
        // A real master slot must exist: the requests are registered with
        // destination 0, and the cancel path WRITES a Cancel frame to that
        // destination (the reference test likewise runs against an attached
        // cartridge host). Init BLOCKS reading each master's initial
        // RelayNotify and probing its attached cartridge, so the mock master
        // sends it up front and answers the probe. The far ends stay alive
        // until shutdown so the Cancel write lands instead of failing.
        let pair1 = FileHandle.socketPair() // switch reads, master writes
        let pair2 = FileHandle.socketPair() // master reads, switch writes
        DispatchQueue.global().async {
            let reader = FrameReader(handle: pair2.read, limits: Limits())
            let writer = FrameWriter(handle: pair1.write, limits: Limits())
            try! self.sendNotify(writer: writer, capabilities: [], limits: Limits())
            try! self.handleIdentityVerification(reader: reader, writer: writer)
        }
        let switch_ = try RelaySwitch.joined(sockets: [SocketPair(id: "m0", read: pair1.read, write: pair2.write)], policy: HostPolicy(network: .full))
        defer {
            switch_.shutdown()
            try? pair1.write.close()
            try? pair2.read.close()
        }

        // The switch's question of the host was a request too, and has ended.
        let asked = switch_.protocolStats().requests.totalRegistered
        XCTAssertEqual(asked, 1)

        // Three requests, three terminal paths.
        let endKey = RequestKey(xid: .uint(1), rid: .newUUID())
        let errKey = RequestKey(xid: .uint(2), rid: .newUUID())
        let cancelKey = RequestKey(xid: .uint(3), rid: .newUUID())
        let endChannel = BlockingQueue<Frame>()
        let errChannel = BlockingQueue<Frame>()
        let cancelChannel = BlockingQueue<Frame>()
        try registerExternal(switch_, key: endKey, destination: 0, channel: endChannel)
        try registerExternal(switch_, key: errKey, destination: 0, channel: errChannel)
        try registerExternal(switch_, key: cancelKey, destination: 0, channel: cancelChannel)
        XCTAssertEqual(switch_.protocolStats().requests.active.count, 3)

        var end = Frame.endOkWith(id: endKey.rid, finalPayload: nil, progress: 1.0, message: nil)
        end.routingId = endKey.xid
        _ = try switch_.handleMasterFrame(sourceIdx: 0, frame: end)

        var err = Frame.err(id: errKey.rid, code: "HANDLER_ERROR", attributionClass: .internal, message: "boom")
        err.routingId = errKey.xid
        _ = try switch_.handleMasterFrame(sourceIdx: 0, frame: err)

        switch_.cancelRequest(rid: cancelKey.rid, reason: .user(forceKill: false))

        // Terminals must have been DELIVERED before release (L6) — a leak
        // test over a broken run proves nothing.
        XCTAssertEqual(try XCTUnwrap(endChannel.tryPop(timeout: 2)).frameType, .end)
        XCTAssertEqual(try XCTUnwrap(errChannel.tryPop(timeout: 2)).frameType, .err)

        let stats = switch_.protocolStats()
        XCTAssertTrue(
            stats.requests.active.isEmpty,
            "terminal frames must release ALL state for every (xid,rid) (L7); still active: \(stats.requests.active.map { $0.rid })"
        )
        XCTAssertEqual(stats.requests.totalRegistered, asked + 3)
        let endCount = stats.requests.terminatedByKind["end"] ?? 0
        XCTAssertGreaterThanOrEqual(endCount, 1, "the END-terminated request must be counted; got \(stats.requests.terminatedByKind)")
        let terminatedTotal = stats.requests.terminatedByKind.values.reduce(0, +)
        XCTAssertEqual(
            terminatedTotal, stats.requests.totalRegistered,
            "every registered request must be terminated exactly once (L7): \(stats.requests.terminatedByKind) vs total \(stats.requests.totalRegistered)"
        )
    }

    // TEST7061: The negotiated initial_credit is the element-wise min of all
    // masters' proposals, wire-visible at the switch. A master's RelayNotify
    // carries its limits; renegotiation must include initialCredit — the
    // regression this pins is `rebuildLimits()` dropping the credit field and
    // silently resetting it to the default (which would let switch-side
    // senders overrun a smaller window with CREDIT_VIOLATIONs at the master).
    func test7061_negotiatedInitialCreditIsMinOfProposals() throws {
        let pairA1 = FileHandle.socketPair() // switch reads A, A writes
        let pairA2 = FileHandle.socketPair() // A reads, switch writes
        let pairB1 = FileHandle.socketPair()
        let pairB2 = FileHandle.socketPair()

        let aNotified = DispatchSemaphore(value: 0)
        let bMayRenotify = DispatchSemaphore(value: 0)

        // Init BLOCKS reading each master's initial RelayNotify, so BOTH
        // masters must notify up front and answer the identity probe of
        // their attached cartridge, so they stay healthy and their limits
        // count.
        // Master A proposes the DEFAULT limits.
        DispatchQueue.global().async {
            let reader = FrameReader(handle: pairA2.read, limits: Limits())
            let writer = FrameWriter(handle: pairA1.write, limits: Limits())
            try! self.sendNotify(writer: writer, capabilities: [], limits: Limits())
            try! self.handleIdentityVerification(reader: reader, writer: writer)
            aNotified.signal()
        }
        // Master B first proposes the default too, then — once released —
        // RENEGOTIATES down to initialCredit=8 via a RelayNotify update
        // (the same wire path a live host uses to republish its limits).
        DispatchQueue.global().async {
            let reader = FrameReader(handle: pairB2.read, limits: Limits())
            let writer = FrameWriter(handle: pairB1.write, limits: Limits())
            try! self.sendNotify(writer: writer, capabilities: [], limits: Limits())
            try! self.handleIdentityVerification(reader: reader, writer: writer)
            bMayRenotify.wait()
            var low = Limits()
            low.initialCredit = 8
            try! self.sendNotify(writer: writer, capabilities: [], limits: low)
        }

        let switch_ = try RelaySwitch.joined(sockets: [
            SocketPair(id: "mA", read: pairA1.read, write: pairA2.write),
            SocketPair(id: "mB", read: pairB1.read, write: pairB2.write),
        ], policy: HostPolicy(network: .full))

        // Part 1: default-vs-default converges on the default first burst.
        XCTAssertEqual(aNotified.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(
            switch_.limits().initialCredit, DEFAULT_INITIAL_CREDIT,
            "with every master proposing the default, the negotiated min must be exactly the default"
        )

        // Part 2: B's low proposal drops the negotiated value to min(32, 8) = 8.
        bMayRenotify.signal()
        let deadline = Date().addingTimeInterval(5)
        while switch_.limits().initialCredit != 8 {
            if Date() > deadline {
                XCTFail(
                    "negotiated initial_credit must drop to the element-wise min of all masters' proposals (min(\(DEFAULT_INITIAL_CREDIT), 8) = 8); still \(switch_.limits().initialCredit) after 5s"
                )
                switch_.shutdown()
                return
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        // The OTHER fields stay at their (default) minima — renegotiation is
        // element-wise, not a wholesale swap to the lowest proposer's struct.
        XCTAssertEqual(switch_.limits().maxFrame, DEFAULT_MAX_FRAME)
        XCTAssertEqual(switch_.limits().maxChunk, DEFAULT_MAX_CHUNK)
        switch_.shutdown()
    }

    // TEST7093: A response frame for a LIVE request whose external consumer is
    // gone (dropped/timed-out caller) is a counted channel_closed drop AND
    // cancels the request upstream — the destination master receives Cancel,
    // the entry terminates as cancelled, and zero state remains: the cartridge
    // stops producing for a dead channel instead of running to completion
    // against it.
    func test7093_deadConsumerCancelsUpstream() throws {
        let pair1 = FileHandle.socketPair() // switch reads, slave writes
        let pair2 = FileHandle.socketPair() // slave reads, switch writes

        final class RidBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: MessageId?
            let seen = DispatchSemaphore(value: 0)
            func set(_ v: MessageId) {
                lock.lock()
                value = v
                lock.unlock()
                seen.signal()
            }
            func get() -> MessageId? {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
        }
        let cancelled = RidBox()
        let notified = DispatchSemaphore(value: 0)

        // Mock cartridge master: RelayNotify + identity echo, then wait for
        // the Cancel the dead-consumer path must send us.
        DispatchQueue.global().async {
            let reader = FrameReader(handle: pair2.read, limits: Limits())
            let writer = FrameWriter(handle: pair1.write, limits: Limits())
            try! self.sendNotify(writer: writer, capabilities: [CSCapIdentity], limits: Limits())
            notified.signal()
            try! self.handleIdentityVerification(reader: reader, writer: writer)
            while true {
                guard let f = try? reader.read() else { return }
                if f.frameType == .cancel {
                    cancelled.set(f.id)
                    return
                }
            }
        }

        let switch_ = try RelaySwitch.joined(sockets: [SocketPair(id: "m0", read: pair1.read, write: pair2.write)], policy: HostPolicy(network: .full))
        XCTAssertEqual(notified.wait(timeout: .now() + 2), .success)

        // A LIVE engine-origin request whose consumer is GONE: the external
        // channel refuses delivery.
        let key = RequestKey(xid: .uint(7), rid: .newUUID())
        try switch_.requests.register(key, RequestState(
            routing: RoutingEntry(sourceMasterIdx: nil, destinationMasterIdx: 0),
            origin: nil,
            externalChannel: { _ in false }, // dead consumer
            isPeer: false,
            initialCredit: DEFAULT_INITIAL_CREDIT
        ))

        // The cartridge streams a response frame into the dead channel.
        var log = Frame.log(id: key.rid, level: "info", attributionClass: .internal, message: "first result row")
        log.routingId = key.xid
        _ = try switch_.handleMasterFrame(sourceIdx: 0, frame: log)

        // The switch must cancel upstream — the master observes Cancel for
        // exactly the abandoned request.
        XCTAssertEqual(
            cancelled.seen.wait(timeout: .now() + 5), .success,
            "the destination must receive Cancel for the abandoned request"
        )
        XCTAssertEqual(cancelled.get(), key.rid, "cancel targets the abandoned request")

        // The drop is counted, the request terminates as cancelled, and no
        // state remains (L7). The cancel dispatches off-lock, so poll briefly
        // for the terminated accounting before asserting hard.
        let deadline = Date().addingTimeInterval(5)
        while (switch_.protocolStats().requests.terminatedByKind["cancelled"] ?? 0) < 1 {
            if Date() > deadline { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        let stats = switch_.protocolStats()
        XCTAssertEqual(
            stats.drops.byReason["channel_closed"], 1,
            "the abandoned frame is a counted channel_closed drop"
        )
        XCTAssertEqual(
            stats.requests.terminatedByKind["cancelled"], 1,
            "the abandoned request terminates as cancelled — it never lingers"
        )
        XCTAssertTrue(
            stats.requests.active.isEmpty,
            "no state remains for the abandoned request (L7)"
        )
        switch_.shutdown()
    }


    // TEST7085: The RelayNotify capabilities payload carries the host's protocol stats snapshot, surviving the wire round-trip.
    func test7085_relayNotifyCarriesHostProtocolStats() throws {
        let counters = DropCounters()
        counters.record(.noRoute, .chunk)
        counters.record(.noRoute, .credit)
        let stragglerCounters = StragglerCounters()
        stragglerCounters.record(.credit)
        let stats = HostProtocolStats(
            drops: counters.snapshot(),
            stragglers: stragglerCounters.snapshot(),
            outgoingRids: 3,
            incomingRxids: 5,
            incomingToPeerRids: 1,
            outgoingMaxSeq: 4,
            routingGcRunsTotal: 2,
            routingGcEvictedTotal: 7
        )
        let payload = RelayNotifyCapabilitiesPayload(discovered: true, installedCartridges: [], hostProtocolStats: stats)
        let bytes = try JSONEncoder().encode(payload)

        let parsed = try RelaySwitch.parseRelayNotifyPayload(bytes)
        let got = try XCTUnwrap(parsed.hostProtocolStats, "host stats must survive the round trip")
        XCTAssertEqual(got.drops.total, 2)
        XCTAssertEqual(got.drops.byReason["no_route"], 2)
        XCTAssertEqual(
            got.drops.byReasonFrameType["no_route"]?["credit"], 1,
            "the per-frame-type breakdown survives the wire round-trip")
        XCTAssertEqual(
            got.stragglers.byFrameType["credit"], 1,
            "the benign straggler counters survive the wire round-trip")
        XCTAssertEqual(got.incomingRxids, 5)
        XCTAssertEqual(got.routingGcEvictedTotal, 7)

        // A payload WITHOUT stats (initial capability advertisement) still
        // parses — the field is a per-republish refresh, not a requirement.
        let bare = RelayNotifyCapabilitiesPayload(discovered: true, installedCartridges: [])
        let bareBytes = try JSONEncoder().encode(bare)
        let bareParsed = try RelaySwitch.parseRelayNotifyPayload(bareBytes)
        XCTAssertNil(bareParsed.hostProtocolStats)
    }

    // TEST7196: A RelayNotify that advertises caps must name the identity cap
    // itself, recognised by equivalence: a host whose only cap the identity
    // refines is the wider pattern `cap:?effect` is refused, and one whose
    // identity is spelled with its directions written out is taken.
    func test7196_relayNotifyIdentityByEquivalence() throws {
        let transform = CapDefinition(urn: "cap:in=\"media:pdf\";convert;out=\"media:png\"", title: "Convert", aliases: ["convert"])
        func payload(_ caps: [CapDefinition]) throws -> Data {
            let group = String(data: try JSONEncoder().encode(CapGroup(name: "default", caps: caps)), encoding: .utf8)!
            let json = """
            {"discovered":true,"installed_cartridges":[{"registry_url":null,"channel":"nightly","id":"cart","version":"1.0.0",\
            "sha256":"\(String(repeating: "aa", count: 32))","cap_groups":[\(group)],\
            "runtime_stats":{"running":false,"pools":{},"active_request_count":0,"peer_request_count":0,"memory_footprint_mb":0,"memory_rss_mb":0,"restart_count":0}}]}
            """
            return json.data(using: .utf8)!
        }

        let wide = CapDefinition(urn: "cap:?effect", title: "Any effect", aliases: ["any-effect"])
        XCTAssertThrowsError(try RelaySwitch.parseRelayNotifyPayload(try payload([wide, transform])),
                             "a host without the identity cap must be refused") { error in
            XCTAssertTrue("\(error)".contains("identity cap"), "\(error)")
        }

        let spelled = CapDefinition(urn: "cap:effect=none;in=media:;out=media:", title: "Identity", aliases: ["identity"])
        let parsed = try RelaySwitch.parseRelayNotifyPayload(try payload([spelled, transform]))
        XCTAssertEqual(parsed.capUrns().count, 2, "the identity spelled out is the identity")
    }

    // TEST7025: A flow frame for a request with no routing state is a counted no_route drop — not a protocol error and not a silent loss — observable in the protocol stats snapshot.
    func test7025_unroutableFlowFrameIsCountedDrop() throws {
        let switch_ = try RelaySwitch(sockets: [], policy: HostPolicy(network: .full))

        // Response continuation (has XID) for a key that was never registered
        // (or already terminated): must be dropped + counted, never an error.
        var orphan = Frame.progress(id: .newUUID(), progress: 0.5, message: "orphan")
        orphan.routingId = .uint(999)
        let result = try switch_.handleMasterFrame(sourceIdx: 0, frame: orphan)
        XCTAssertNil(result, "nothing to deliver")

        // Request continuation (no XID) for an unknown RID: same law.
        var chunk = Frame(frameType: .chunk, id: .newUUID())
        chunk.streamId = "s"
        chunk.chunkIndex = 0
        chunk.checksum = 0
        let result2 = try switch_.handleMasterFrame(sourceIdx: 0, frame: chunk)
        XCTAssertNil(result2)

        let stats = switch_.protocolStats()
        XCTAssertEqual(
            stats.drops.byReason["no_route"], 2,
            "both drops counted, exactly once each (L8): \(stats.drops)"
        )
        XCTAssertTrue(stats.requests.active.isEmpty)
        switch_.shutdown()
    }

    // TEST8114: A flow frame that CROSSED its request's terminal in flight is
    // counted post_terminal, not no_route — the ordinary teardown race of
    // credit-based flow control must not pollute the routing-anomaly alarm.
    // A frame for a RID the table never knew stays no_route (TEST7025).
    func test8114_stragglerForTerminatedRequestIsBenignNotADrop() throws {
        let switch_ = try RelaySwitch(sockets: [], policy: HostPolicy(network: .full))
        defer { switch_.shutdown() }

        let xid = MessageId.uint(21)
        let rid = MessageId.newUUID()
        let key = RequestKey(xid: xid, rid: rid)
        let channel = BlockingQueue<Frame>()
        try registerExternal(switch_, key: key, destination: 0, channel: channel)

        var end = Frame.endOkWith(id: rid, finalPayload: nil, progress: 1.0, message: nil)
        end.routingId = xid
        _ = try switch_.handleMasterFrame(sourceIdx: 0, frame: end)
        XCTAssertEqual(try XCTUnwrap(channel.tryPop(timeout: 2)).frameType, .end)

        // A response continuation (has XID) that raced the END.
        var late = Frame.progress(id: rid, progress: 0.9, message: "late")
        late.routingId = xid
        XCTAssertNil(try switch_.handleMasterFrame(sourceIdx: 0, frame: late))

        // A request continuation (no XID) for the same terminated RID.
        var chunk = Frame(frameType: .chunk, id: rid)
        chunk.streamId = "s"
        chunk.chunkIndex = 0
        chunk.checksum = 0
        XCTAssertNil(try switch_.handleMasterFrame(sourceIdx: 0, frame: chunk))

        // A duplicate terminal for the released request.
        var dupEnd = Frame.endOkWith(id: rid, finalPayload: nil, progress: 1.0, message: nil)
        dupEnd.routingId = xid
        XCTAssertNil(try switch_.handleMasterFrame(sourceIdx: 0, frame: dupEnd))

        // A straggler is NOT a drop: it is the expected teardown crossing, and
        // it has its own counters. Counting it as a drop made a healthy
        // shutdown read as data loss. Mirrors the reference's
        // `test8114_straggler_for_terminated_request_is_benign_not_a_drop`.
        let stats = switch_.protocolStats()
        XCTAssertEqual(
            stats.stragglers.total, 3,
            "all three post-terminal frames counted as benign stragglers: \(stats.stragglers)"
        )
        XCTAssertEqual(stats.stragglers.byFrameType["log"], 1)
        XCTAssertEqual(stats.stragglers.byFrameType["chunk"], 1)
        XCTAssertEqual(stats.stragglers.byFrameType["end"], 1)
        XCTAssertEqual(
            stats.drops.total, 0,
            "nothing was dropped: \(stats.drops)"
        )
    }

    // TEST8118: the flow ledger is a WINDOW — seeded with the request's
    // negotiated initial credit, consumed by chunks, replenished by grants —
    // and engine-originated frames sent through sendToMaster are recorded as
    // its outbound half. Before this, engine grants and chunks bypassed the
    // ledger entirely, so every healthy stream snapshot read as negative by
    // exactly the un-seeded initial window.
    func test8118_sendToMasterRecordsOutboundFlowAndWindow() throws {
        let switch_ = try RelaySwitch(sockets: [], policy: HostPolicy(network: .full))
        defer { switch_.shutdown() }

        let xid = MessageId.uint(31)
        let rid = MessageId.uint(310)
        let key = RequestKey(xid: xid, rid: rid)
        try switch_.requests.register(key, RequestState(
            routing: RoutingEntry(sourceMasterIdx: nil, destinationMasterIdx: 0),
            origin: nil,
            externalChannel: nil,
            isPeer: false,
            initialCredit: 5 // negotiated window under test — odd-sized so seed arithmetic is visible
        ))

        // An outbound chunk and an outbound grant from the engine side. There
        // is no master 0 attached, so delivery fails — but the ledger records
        // BEFORE the write, exactly like the inbound path records before
        // routing, so stats never depend on delivery succeeding.
        let payload = Data(repeating: 0, count: 7)
        let checksum = Frame.computeChecksum(payload)
        var chunk = Frame.chunk(reqId: rid, streamId: "s", seq: 0, payload: payload, chunkIndex: 0, checksum: checksum)
        chunk.routingId = xid
        _ = try? switch_.sendToMaster(chunk)

        var credit = Frame.credit(targetRid: rid, streamId: "s", credits: 3, direction: .response)
        credit.routingId = xid
        _ = try? switch_.sendToMaster(credit)

        let stats = switch_.protocolStats()
        let req = try XCTUnwrap(
            stats.requests.active.first { $0.rid == rid.description },
            "request must still be active"
        )
        let stream = try XCTUnwrap(
            req.streams.first { $0.streamId == "s" },
            "stream ledger must exist for the outbound flow"
        )
        XCTAssertEqual(stream.stats.chunksOut, 1, "outbound chunk recorded")
        XCTAssertEqual(stream.stats.bytesOut, 7, "outbound bytes recorded")
        XCTAssertEqual(
            stream.stats.creditOutstanding,
            5 - 1 + 3,
            "window = seed - chunks + grants, never a bare running delta"
        )
    }

    // TEST7035: After END, the switch holds zero state for the request — entry, rid index, and response channel all released atomically, with the terminal delivered and a terminated summary recorded.
    func test7035_endTerminatesAndReleasesAllState() throws {
        let switch_ = try RelaySwitch(sockets: [], policy: HostPolicy(network: .full))

        let xid = MessageId.uint(11)
        let rid = MessageId.newUUID()
        let key = RequestKey(xid: xid, rid: rid)
        let channel = BlockingQueue<Frame>()
        try registerExternal(switch_, key: key, destination: 0, channel: channel)
        XCTAssertEqual(switch_.protocolStats().requests.active.count, 1)

        // Terminal END arrives from the master side.
        var end = Frame.endOkWith(id: rid, finalPayload: nil, progress: 1.0, message: nil)
        end.routingId = xid
        _ = try switch_.handleMasterFrame(sourceIdx: 0, frame: end)

        // The terminal was DELIVERED to the waiting channel...
        let delivered = try XCTUnwrap(channel.tryPop(timeout: 2), "END must reach the response channel")
        XCTAssertEqual(delivered.frameType, .end)
        XCTAssertEqual(delivered.finalProgress(), 1.0)

        // ...and zero state remains (L7), with the lifecycle recorded.
        let stats = switch_.protocolStats()
        XCTAssertTrue(stats.requests.active.isEmpty, "no live entry after END")
        XCTAssertEqual(stats.requests.terminatedByKind["end"], 1)
        let summary = try XCTUnwrap(stats.requests.recentTerminated.last, "terminated summary must be recorded")
        XCTAssertEqual(summary.rid, rid.description)
        XCTAssertEqual(summary.framesIn, 1, "ingress recording captured the terminal frame")

        // A follow-up frame for the released key is a BENIGN post-terminal
        // straggler — the expected teardown race, counted separately and never
        // as a drop; `no_route` stays reserved for RIDs the table never knew
        // (TEST8114). Mirrors the reference's test7035.
        var late = Frame.progress(id: rid, progress: 1.0, message: "late")
        late.routingId = xid
        _ = try switch_.handleMasterFrame(sourceIdx: 0, frame: late)
        let lateStats = switch_.protocolStats()
        XCTAssertEqual(lateStats.stragglers.byFrameType["log"], 1)
        XCTAssertEqual(
            lateStats.drops.total, 0,
            "a just-terminated request's straggler is benign — never a drop"
        )
        switch_.shutdown()
    }

    // TEST7036: After ERR, the same total-cleanup invariant holds as after END, with kind err.
    func test7036_errTerminatesAndReleasesAllState() throws {
        let switch_ = try RelaySwitch(sockets: [], policy: HostPolicy(network: .full))

        let xid = MessageId.uint(21)
        let rid = MessageId.newUUID()
        let channel = BlockingQueue<Frame>()
        try registerExternal(switch_, key: RequestKey(xid: xid, rid: rid), destination: 0, channel: channel)

        var err = Frame.err(id: rid, code: "HANDLER_ERROR", attributionClass: .internal, message: "boom")
        err.routingId = xid
        _ = try switch_.handleMasterFrame(sourceIdx: 0, frame: err)

        let delivered = try XCTUnwrap(channel.tryPop(timeout: 2), "ERR must reach the channel")
        XCTAssertEqual(delivered.frameType, .err)
        XCTAssertEqual(delivered.errorCode, "HANDLER_ERROR")

        let stats = switch_.protocolStats()
        XCTAssertTrue(stats.requests.active.isEmpty)
        XCTAssertEqual(stats.requests.terminatedByKind["err"], 1)
        switch_.shutdown()
    }

    // TEST7037: Cancelling a request terminates it AND its recursively-linked peer children — Cancel frames reach the destination, waiting channels get ERR CANCELLED, and zero state remains for parent or child.
    func test7037_cancelCascadesToChildrenAndCleansAllState() throws {
        let pair1 = FileHandle.socketPair() // engine reads, slave writes
        let pair2 = FileHandle.socketPair() // slave reads, engine writes

        let notified = DispatchSemaphore(value: 0)
        final class CancelCollector: @unchecked Sendable {
            private var rids: [MessageId] = []
            private let lock = NSLock()
            let done = DispatchSemaphore(value: 0)
            func add(_ rid: MessageId) {
                lock.lock()
                rids.append(rid)
                let count = rids.count
                lock.unlock()
                if count == 2 { done.signal() }
            }
            func get() -> [MessageId] {
                lock.lock(); defer { lock.unlock() }
                return rids
            }
        }
        let cancels = CancelCollector()

        // Mock slave: RelayNotify + identity echo, then collect the Cancel
        // frames the cascade sends us.
        DispatchQueue.global().async {
            let reader = FrameReader(handle: pair2.read, limits: Limits())
            let writer = FrameWriter(handle: pair1.write, limits: Limits())
            try! self.sendNotify(writer: writer, capabilities: [CSCapIdentity], limits: Limits())
            notified.signal()
            try! self.handleIdentityVerification(reader: reader, writer: writer)
            while cancels.get().count < 2 {
                guard let f = try? reader.read() else { return }
                if f.frameType == .cancel {
                    cancels.add(f.id)
                }
            }
        }
        XCTAssertEqual(notified.wait(timeout: .now() + 2), .success)

        let switch_ = try RelaySwitch.joined(sockets: [SocketPair(id: "m0", read: pair1.read, write: pair2.write)], policy: HostPolicy(network: .full))

        // Parent (engine-origin, has a waiting channel) + child peer call.
        let parentKey = RequestKey(xid: .uint(1), rid: .newUUID())
        let childKey = RequestKey(xid: .uint(2), rid: .newUUID())
        let parentChannel = BlockingQueue<Frame>()
        try switch_.requests.register(parentKey, RequestState(
            routing: RoutingEntry(sourceMasterIdx: nil, destinationMasterIdx: 0),
            origin: nil,
            externalChannel: { frame in parentChannel.push(frame); return true },
            isPeer: false,
            initialCredit: DEFAULT_INITIAL_CREDIT
        ))
        try switch_.requests.register(childKey, RequestState(
            routing: RoutingEntry(sourceMasterIdx: 0, destinationMasterIdx: 0),
            origin: 0,
            externalChannel: nil,
            isPeer: true,
            initialCredit: DEFAULT_INITIAL_CREDIT
        ))
        switch_.requests.linkChild(parent: parentKey, child: childKey)

        switch_.cancelRequest(rid: parentKey.rid, reason: .user(forceKill: false))

        // Parent's waiter observes ERR CANCELLED.
        let delivered = try XCTUnwrap(parentChannel.tryPop(timeout: 2), "parent channel gets ERR")
        XCTAssertEqual(delivered.errorCode, "CANCELLED")

        // Both parent and child are fully released (L7), recorded cancelled.
        let stats = switch_.protocolStats()
        XCTAssertTrue(
            stats.requests.active.isEmpty,
            "no state for parent or child remains: \(stats.requests.active)"
        )
        XCTAssertEqual(stats.requests.terminatedByKind["cancelled"], 2)

        // The destination master received Cancel for BOTH rids.
        XCTAssertEqual(cancels.done.wait(timeout: .now() + 2), .success, "slave must see both Cancels")
        let got = cancels.get()
        XCTAssertEqual(got.count, 2, "parent + cascaded child Cancel frames")
        XCTAssertTrue(got.contains(parentKey.rid))
        XCTAssertTrue(got.contains(childKey.rid))
        switch_.shutdown()
    }

    // TEST1958: a cancel carries its ATTRIBUTION end to end — a collateral
    // cancel delivers ERR ABORTED_COLLATERAL (never CANCELLED) in the
    // ORIGINATING failure's class, naming the failed step; the Cancel frame
    // the destination receives carries the same attribution in its meta; the
    // cascaded child is cancelled under the same reason; and the terminated
    // ring records code, class and reason.
    func test1958_cancelAttributionReachesErrFrameAndTerminatedRing() throws {
        let pair1 = FileHandle.socketPair()
        let pair2 = FileHandle.socketPair()
        let notified = DispatchSemaphore(value: 0)

        final class CancelCollector: @unchecked Sendable {
            private var frames: [Frame] = []
            private let lock = NSLock()
            let done = DispatchSemaphore(value: 0)
            func add(_ frame: Frame) {
                lock.lock()
                frames.append(frame)
                let count = frames.count
                lock.unlock()
                if count == 2 { done.signal() }
            }
            func get() -> [Frame] {
                lock.lock(); defer { lock.unlock() }
                return frames
            }
        }
        let cancels = CancelCollector()
        DispatchQueue.global().async {
            let reader = FrameReader(handle: pair2.read, limits: Limits())
            let writer = FrameWriter(handle: pair1.write, limits: Limits())
            try! self.sendNotify(writer: writer, capabilities: [CSCapIdentity], limits: Limits())
            notified.signal()
            try! self.handleIdentityVerification(reader: reader, writer: writer)
            while cancels.get().count < 2 {
                guard let f = try? reader.read() else { return }
                if f.frameType == .cancel { cancels.add(f) }
            }
        }
        XCTAssertEqual(notified.wait(timeout: .now() + 2), .success)

        let switch_ = try RelaySwitch.joined(sockets: [SocketPair(id: "m0", read: pair1.read, write: pair2.write)], policy: HostPolicy(network: .full))
        let parentKey = RequestKey(xid: .uint(1), rid: .newUUID())
        let childKey = RequestKey(xid: .uint(2), rid: .newUUID())
        let parentChannel = BlockingQueue<Frame>()
        try switch_.requests.register(parentKey, RequestState(
            routing: RoutingEntry(sourceMasterIdx: nil, destinationMasterIdx: 0),
            origin: nil,
            externalChannel: { frame in parentChannel.push(frame); return true },
            isPeer: false,
            initialCredit: DEFAULT_INITIAL_CREDIT
        ))
        try switch_.requests.register(childKey, RequestState(
            routing: RoutingEntry(sourceMasterIdx: 0, destinationMasterIdx: 0),
            origin: 0,
            externalChannel: nil,
            isPeer: true,
            initialCredit: DEFAULT_INITIAL_CREDIT
        ))
        switch_.requests.linkChild(parent: parentKey, child: childKey)

        let reason = CancelReason.collateral(.resource, "step s2 (cap:gen) failed: GPU_OUT_OF_MEMORY")
        switch_.cancelRequest(rid: parentKey.rid, reason: reason)

        let delivered = try XCTUnwrap(parentChannel.tryPop(timeout: 2), "parent channel gets ERR")
        XCTAssertEqual(delivered.errorCode, "ABORTED_COLLATERAL")
        XCTAssertEqual(try delivered.attributionClass(), .resource)
        let message = delivered.errorMessage ?? ""
        XCTAssertTrue(message.contains("step s2 (cap:gen) failed"), "the ERR names the originating failure: \(message)")
        XCTAssertFalse(message.lowercased().contains("cancelled"), message)

        let stats = switch_.protocolStats()
        XCTAssertTrue(stats.requests.active.isEmpty)
        for rid in [parentKey.rid.description, childKey.rid.description] {
            let summary = try XCTUnwrap(stats.requests.recentTerminated.first { $0.rid == rid }, "terminated ring holds the request")
            XCTAssertEqual(summary.kind, .cancelled)
            XCTAssertEqual(summary.cancelCode, "ABORTED_COLLATERAL")
            XCTAssertEqual(summary.cancelClass, .resource)
            XCTAssertEqual(summary.cancelReason, reason.message)
        }

        XCTAssertEqual(cancels.done.wait(timeout: .now() + 2), .success, "slave must see both Cancels")
        for frame in cancels.get() {
            XCTAssertEqual(frame.cancelReason(), reason)
        }
        switch_.shutdown()
    }

    // TEST1959: stopRequestFeeds sends a CloseStream frame — not a Cancel of
    // any kind — and LEAVES the request live (it ends naturally after the
    // drain), reports true for a live request and false for an unknown one; a
    // request that does terminate afterwards is observable via
    // recentTerminalOfRid — the evidence a stop verdict is built on.
    func test1959_stopRequestFeedsIsACloseStreamWithEvidence() throws {
        let pair1 = FileHandle.socketPair()
        let pair2 = FileHandle.socketPair()
        let notified = DispatchSemaphore(value: 0)
        let received = BlockingQueue<Frame>()
        DispatchQueue.global().async {
            let reader = FrameReader(handle: pair2.read, limits: Limits())
            let writer = FrameWriter(handle: pair1.write, limits: Limits())
            try! self.sendNotify(writer: writer, capabilities: [CSCapIdentity], limits: Limits())
            notified.signal()
            try! self.handleIdentityVerification(reader: reader, writer: writer)
            while let f = try? reader.read() {
                if f.frameType == .closeStream { received.push(f); return }
                if f.frameType == .cancel { XCTFail("a stop must never be a Cancel frame"); return }
            }
        }
        XCTAssertEqual(notified.wait(timeout: .now() + 2), .success)

        let switch_ = try RelaySwitch.joined(sockets: [SocketPair(id: "m0", read: pair1.read, write: pair2.write)], policy: HostPolicy(network: .full))
        let key = RequestKey(xid: .uint(1), rid: .newUUID())
        try switch_.requests.register(key, RequestState(
            routing: RoutingEntry(sourceMasterIdx: nil, destinationMasterIdx: 0),
            origin: nil,
            externalChannel: { _ in true },
            isPeer: false,
            initialCredit: DEFAULT_INITIAL_CREDIT
        ))

        XCTAssertFalse(switch_.stopRequestFeeds(rid: .newUUID()), "an unknown request is not stopped")
        XCTAssertTrue(switch_.stopRequestFeeds(rid: key.rid), "a live request is stopped")
        XCTAssertTrue(switch_.isRequestLive(rid: key.rid), "a stop leaves host-side request state live")
        let frame = try XCTUnwrap(received.tryPop(timeout: 2), "destination receives the CloseStream")
        XCTAssertEqual(frame.frameType, .closeStream)
        XCTAssertEqual(frame.id, key.rid)
        XCTAssertNil(frame.streamId, "a run stop closes every live feed of the request")
        XCTAssertNil(switch_.recentTerminalOfRid(rid: key.rid), "no terminal yet — none is invented")

        // The request ends naturally (END) — the evidence arrives.
        XCTAssertNotNil(switch_.requests.terminate(key, kind: .end))
        let summary = try XCTUnwrap(switch_.recentTerminalOfRid(rid: key.rid))
        XCTAssertEqual(summary.kind, .end)
        XCTAssertNil(summary.cancelCode)
        switch_.shutdown()
    }

    // TEST7038: Master death terminates every request routed to it with kind master_died, delivering synthetic MASTER_DIED ERRs to waiting channels and leaving zero state.
    func test7038_masterDeathTerminatesPendingRequests() throws {
        let pair1 = FileHandle.socketPair()
        let pair2 = FileHandle.socketPair()

        let notified = DispatchSemaphore(value: 0)
        // Mock slave: RelayNotify + identity echo, then keep the connection
        // alive until the test finishes.
        DispatchQueue.global().async {
            let reader = FrameReader(handle: pair2.read, limits: Limits())
            let writer = FrameWriter(handle: pair1.write, limits: Limits())
            try! self.sendNotify(writer: writer, capabilities: [CSCapIdentity], limits: Limits())
            notified.signal()
            try! self.handleIdentityVerification(reader: reader, writer: writer)
            _ = try? reader.read() // park until close
        }
        XCTAssertEqual(notified.wait(timeout: .now() + 2), .success)

        let switch_ = try RelaySwitch.joined(sockets: [SocketPair(id: "m0", read: pair1.read, write: pair2.write)], policy: HostPolicy(network: .full))

        let key = RequestKey(xid: .uint(5), rid: .newUUID())
        let channel = BlockingQueue<Frame>()
        try switch_.requests.register(key, RequestState(
            routing: RoutingEntry(sourceMasterIdx: nil, destinationMasterIdx: 0),
            origin: nil,
            externalChannel: { frame in channel.push(frame); return true },
            isPeer: false,
            initialCredit: DEFAULT_INITIAL_CREDIT
        ))

        try switch_.handleMasterDeath(0)

        let delivered = try XCTUnwrap(channel.tryPop(timeout: 2), "synthetic ERR must be delivered")
        XCTAssertEqual(delivered.errorCode, "MASTER_DIED")

        let stats = switch_.protocolStats()
        XCTAssertTrue(stats.requests.active.isEmpty, "zero state remains (L7)")
        XCTAssertEqual(stats.requests.terminatedByKind["master_died"], 1)
        let summary = try XCTUnwrap(stats.requests.recentTerminated.last)
        XCTAssertEqual(summary.rid, key.rid.description)
        switch_.shutdown()
    }

    // MARK: - The frame reader answers heartbeats (matches Rust spawn_frame_reader)

    /// A responder over real pools (none declared), as a started cartridge has.
    private func responderWithNoPools() throws -> HeartbeatResponder {
        let cell = PoolsCell()
        cell.pools = try RuntimePools(handlerPatterns: [], declarations: PoolDeclarations())
        return HeartbeatResponder(
            poolsCell: cell,
            dropCounters: DropCounters(),
            stragglerCounters: StragglerCounters(),
            liveFeedProviders: LiveFeedProviders()
        )
    }

    /// The frame reader between two pipes, as the runtime runs it between
    /// stdin and stdout: the host's writer and the pipe it writes into, the
    /// host's reader of what the cartridge wrote, and a queue of what the
    /// reader passed to the main loop.
    private func readerUnderTest() throws -> (hostWriter: FrameWriter, hostIn: Pipe, hostReader: FrameReader, passedOn: BlockingQueue<FrameReaderEvent>) {
        let hostIn = Pipe()
        let hostOut = Pipe()
        let sender = ChannelFrameSender(
            writer: FrameWriter(handle: hostOut.fileHandleForWriting),
            writerLock: NSLock(),
            seqAssigner: SeqAssigner(),
            drops: DropCounters(),
            stragglers: StragglerCounters()
        )
        let passedOn = BlockingQueue<FrameReaderEvent>()
        spawnFrameReader(
            reader: FrameReader(handle: hostIn.fileHandleForReading),
            responder: try responderWithNoPools(),
            output: sender
        ) { event in passedOn.push(event) }
        return (FrameWriter(handle: hostIn.fileHandleForWriting), hostIn, FrameReader(handle: hostOut.fileHandleForReading), passedOn)
    }

    /// Read one frame on a thread of its own, within `seconds`.
    private func readWithin(_ seconds: TimeInterval, _ reader: FrameReader) -> Frame? {
        let got = BlockingQueue<Frame>()
        Thread.detachNewThread {
            if let frame = try? reader.read() { got.push(frame) }
        }
        return got.tryPop(timeout: seconds)
    }

    // TEST12647: A heartbeat is answered while the main loop takes nothing — the reader's thread answers it by itself. The main loop answered it when it reached it, so the reply waited on everything the loop did first.
    func test12647_heartbeatIsAnsweredWithoutTheMainLoop() throws {
        let (hostWriter, hostIn, hostReader, passedOn) = try readerUnderTest()
        defer { try? hostIn.fileHandleForWriting.close() }

        let probe = MessageId.newUUID()
        // Nothing takes from `passedOn` until the reply has come: whatever
        // answers, it is not the main loop.
        try hostWriter.write(Frame.heartbeat(id: probe))
        let reply = try XCTUnwrap(readWithin(5, hostReader), "the heartbeat is answered with no main loop taking frames")
        XCTAssertEqual(reply.frameType, .heartbeat)
        XCTAssertEqual(reply.id, probe, "the reply is to the probe that was sent")
        let meta = try XCTUnwrap(reply.meta, "a heartbeat reply carries its meta")
        XCTAssertNotNil(meta[metaPools], "the pool state rides every reply; the host refuses one without it")

        // And the main loop is still told, so that it turns and admits.
        guard case .frame(let passed)? = passedOn.tryPop(timeout: 5) else {
            return XCTFail("the frame is passed on")
        }
        XCTAssertEqual(passed.frameType, .heartbeat)
        XCTAssertEqual(passed.id, probe)
    }

    // TEST12648: Every other frame goes to the main loop untouched and in order, and nothing is written for it; the end of input ends the reader and closes the loop's channel.
    func test12648_otherFramesReachTheLoopInOrderAndEofClosesIt() throws {
        let (hostWriter, hostIn, hostReader, passedOn) = try readerUnderTest()

        let first = MessageId.newUUID()
        let second = MessageId.newUUID()
        try hostWriter.write(Frame.end(id: first))
        try hostWriter.write(Frame.heartbeat(id: MessageId.newUUID()))
        try hostWriter.write(Frame.end(id: second))
        try hostIn.fileHandleForWriting.close() // the host closes its end

        var seen: [Frame] = []
        reading: while true {
            switch passedOn.tryPop(timeout: 5) {
            case .frame(let frame)?:
                seen.append(frame)
            case .eof?:
                break reading
            case .failed(let error)?:
                return XCTFail("the end of input is not a failure: \(error)")
            case nil:
                return XCTFail("the end of input ends the reader within five seconds")
            }
        }
        XCTAssertEqual(seen.map { $0.frameType }, [.end, .heartbeat, .end], "in the order the host sent them")
        XCTAssertEqual(seen[0].id, first)
        XCTAssertEqual(seen[2].id, second)

        let reply = try XCTUnwrap(readWithin(5, hostReader), "the heartbeat is answered")
        XCTAssertEqual(reply.frameType, .heartbeat, "one reply, to the one heartbeat")
        XCTAssertNil(readWithin(0.2, hostReader), "and nothing for the others")
    }
}
