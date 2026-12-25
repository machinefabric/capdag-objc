/// Live-feed transport-resolution parity tests (13.2 §Reference Media, live
/// family): selector parsing, the synthetic provider, capture-edge overrun
/// accounting, stop conditions, and `LiveFeedContext` resolution through the
/// demux. Mirrors the same-numbered tests in
/// capdag/src/bifaci/cartridge_runtime.rs (TEST8128–TEST8134) and their
/// Python mirrors.

import XCTest
import Foundation
@preconcurrency import SwiftCBOR
import CapDAG
@testable import Bifaci

/// The live family the test cartridge registers: the synthetic clock's
/// frames, opened by the cartridge as its own family. A device family is
/// never a cartridge's: the host opens it (13.2 §Live feeds).
private let TEST_FRAMES = "media:live;test-frames"

/// A registry holding the test family, as a cartridge registers its own.
private func testFramesProviders() throws -> LiveFeedProviders {
    let providers = LiveFeedProviders()
    try providers.register(pattern: TEST_FRAMES, provider: SyntheticFeedProvider())
    return providers
}

/// A manifest whose test cap consumes a live feed: the arg is declared
/// with the test family's reference URN, is_sequence (a feed is a sequence
/// of items), and a stdin source carrying the CONTENT urn — the exact
/// file-path reference shape, unbounded.
private let LIVE_FEED_MANIFEST = #"""
{"name":"FeedCartridge","version":"1.0.0","channel":"release","registry_url":null,"description":"Live feed test cartridge","cap_groups":[{"name":"default","caps":[{"urn":"cap:effect=none","title":"Identity","aliases":["identity"],"args":[{"media_urn":"media:","name":"input","required":true,"sources":[{"stdin":"media:"}]}],"outputs":[{"media_urn":"media:","name":"output","output_description":"The input data, unchanged"}]},{"urn":"cap:drain;in=\"media:feed-frames\";out=\"media:enc=utf8;fmt=json;record\"","title":"Drain","aliases":["drain"],"args":[{"media_urn":"media:live;test-frames","name":"frames","required":true,"is_sequence":true,"streaming":true,"sources":[{"stdin":"media:feed-frames"}]}],"outputs":[{"media_urn":"media:enc=utf8;fmt=json;record","name":"summary","output_description":"What was drained"}]}]}]}
"""#

private let FEED_CAP_URN = #"cap:drain;in="media:feed-frames";out="media:enc=utf8;fmt=json;record""#

@available(macOS 10.15.4, iOS 13.4, *)
final class LiveFeedTests: XCTestCase {

    // MARK: - Helpers

    // Build a resolution context over the feed manifest. `argIsSequence`
    // false flips the arg's declared `is_sequence` to exercise the contract
    // violation; `streams` false makes the arg read the feed whole.
    private func makeContext(
        argIsSequence: Bool = true,
        streams: Bool = true,
        capUrn: String = FEED_CAP_URN,
        reference: String = TEST_FRAMES
    ) throws -> (ctx: LiveFeedContext, providers: LiveFeedProviders, handles: LiveFeedHandles) {
        var json = argIsSequence
            ? LIVE_FEED_MANIFEST
            : LIVE_FEED_MANIFEST.replacingOccurrences(of: "\"is_sequence\":true", with: "\"is_sequence\":false")
        json = json.replacingOccurrences(of: TEST_FRAMES, with: reference)
        if !streams {
            json = json.replacingOccurrences(of: ",\"streaming\":true", with: "")
        }
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(json.utf8))
        let providers = try testFramesProviders()
        let handles = LiveFeedHandles()
        let ctx = try LiveFeedContext(
            capUrn: capUrn,
            manifest: manifest,
            providers: providers,
            handles: handles
        )
        return (ctx, providers, handles)
    }

    // Feed a live-feed reference through the demux: STREAM_START with the
    // reference URN (the test family's unless said), one CHUNK carrying the
    // selector JSON, STREAM_END, END.
    private func demuxLiveReference(ctx: LiveFeedContext, selector: String, reference: String = TEST_FRAMES) -> InputPackage {
        let rid = MessageId.newUUID()
        let payload = Data(CBOR.utf8String(selector).encode())
        let frames: [Frame] = [
            Frame.streamStart(reqId: rid, streamId: "ref", mediaUrn: reference),
            Frame.chunk(
                reqId: rid, streamId: "ref", seq: 0,
                payload: payload, chunkIndex: 0,
                checksum: Frame.computeChecksum(payload)
            ),
            Frame.streamEnd(reqId: rid, streamId: "ref", chunkCount: 1),
            Frame.end(id: rid),
        ]
        var index = 0
        let iterator = AnyIterator<Frame> {
            guard index < frames.count else { return nil }
            let frame = frames[index]
            index += 1
            return frame
        }
        return demuxMultiStream(frameIterator: iterator, liveFeedCtx: ctx)
    }

    // A meta field read as an unsigned integer; nil when absent or another
    // CBOR type (which the callers assert against).
    private func unsignedMeta(_ meta: StreamMeta, _ key: String) -> UInt64? {
        guard case .unsignedInt(let value)? = meta[key] else { return nil }
        return value
    }

    // MARK: - Tests

    // TEST8128: a live-feed reference resolves through the demux exactly like
    // a file path — the handler receives an UNBOUNDED SEQUENCE InputStream
    // labeled with the arg's stdin CONTENT urn, delivering the captured items
    // with seq/pts_us/capture_ts_us metadata, and the op is none the wiser.
    func test8128_liveFeedReferenceResolvesToUnboundedContentStream() throws {
        let (ctx, _, handles) = try makeContext()
        let package = demuxLiveReference(
            ctx: ctx,
            selector: #"{"params":{"items":5,"interval_ms":1,"item_bytes":4}}"#
        )
        guard let first = package.nextStream() else {
            return XCTFail("the resolved feed stream must be delivered")
        }
        let stream = try first.get()
        XCTAssertEqual(stream.mediaUrn, "media:feed-frames", "labeled with the CONTENT urn")
        XCTAssertTrue(stream.isUnbounded, "a live feed makes no length promise (L16)")
        XCTAssertEqual(
            stream.streamMeta?["feed"], CBOR.utf8String("synthetic"),
            "STREAM_START meta carries the provider's format actuals"
        )

        var seqs: [UInt64] = []
        for itemResult in stream {
            let (value, meta) = try itemResult.get()
            guard case .byteString(let bytes) = value else {
                return XCTFail("a live item is raw payload bytes, got \(value)")
            }
            XCTAssertEqual(bytes.count, 4, "the selector's item_bytes is honored")
            let itemMeta = try XCTUnwrap(meta, "every live item carries metadata")
            seqs.append(try XCTUnwrap(unsignedMeta(itemMeta, "seq"), "item must carry integer seq"))
            XCTAssertNotNil(itemMeta["pts_us"], "item carries pts_us")
            XCTAssertNotNil(itemMeta["capture_ts_us"], "item carries capture_ts_us")
        }
        XCTAssertEqual(seqs, [0, 1, 2, 3, 4], "all items, in capture order")
        XCTAssertEqual(handles.count, 1, "the open feed registered its handle")

        // The manifest lookup is canonical-to-canonical: the same cap spelled
        // with its tags in another order resolves the same arg. (Swift
        // manifests carry the declared surface spelling, so this is the seam
        // where a string compare would silently fail to find the arg.)
        let reordered = try makeContext(
            capUrn: #"cap:in="media:feed-frames";drain;out="media:enc=utf8;fmt=json;record""#
        )
        let reorderedStream = try reordered.ctx.resolve(
            streamId: "feed",
            referenceUrn: TEST_FRAMES,
            selectorBytes: Data(#"{"stop":{"max_items":1},"params":{"items":1,"interval_ms":0}}"#.utf8)
        )
        XCTAssertEqual(
            reorderedStream.mediaUrn, "media:feed-frames",
            "a differently-spelled cap URN finds the same declared arg"
        )
        reordered.handles.discardAll()
    }

    // TEST7447: a request that opened a live feed says what the feed
    // delivered: its handle's tally — the reference, the items and bytes its
    // consumer was given, the items lost to overrun — is the `live_feed` meta
    // of an `info` LOG the runtime sends before the request's terminal, and
    // reads back whole; a `live_feed` entry that is not a whole tally is
    // refused, naming what is wrong, and a LOG with none carries no tally.
    func test7447_aRequestReportsItsLiveFeedsTallyBeforeItsTerminal() throws {
        let (ctx, _, handles) = try makeContext()
        let package = demuxLiveReference(
            ctx: ctx,
            selector: #"{"params":{"items":5,"interval_ms":1,"item_bytes":4}}"#
        )
        let stream = try XCTUnwrap(package.nextStream(), "the resolved feed stream must be delivered").get()
        for item in stream {
            _ = try item.get()
        }
        let tally = try XCTUnwrap(handles.all().first?.tally, "the opened feed is bound to its source")
        let expected = LiveFeedTally(
            referenceUrn: TEST_FRAMES, device: nil, items: 5, bytes: 20, overruns: 0
        )
        XCTAssertEqual(tally, expected, "the five 4-byte items the consumer was given")

        let log = tally.logFrame(id: MessageId.newUUID())
        XCTAssertEqual(log.frameType, .log)
        XCTAssertEqual(log.meta?["level"], CBOR.utf8String("info"))
        XCTAssertEqual(try LiveFeedTally.from(meta: try XCTUnwrap(log.meta)), expected, "the LOG carries it whole")

        let partial: [String: CBOR] = [
            LiveFeedTally.metaKey: .map([
                .utf8String("reference"): .utf8String(TEST_FRAMES),
                .utf8String("items"): .utf8String("five"),
                .utf8String("bytes"): .unsignedInt(20),
                .utf8String("overruns"): .unsignedInt(0),
            ])
        ]
        XCTAssertThrowsError(try LiveFeedTally.from(meta: partial)) { error in
            XCTAssertTrue("\(error)".contains("live_feed.items"), "\(error)")
        }
        XCTAssertNil(try LiveFeedTally.from(meta: [:]), "no entry, no tally")
    }

    // TEST8129: overrun under drop-oldest — a flooding feed with a lagging
    // consumer loses items ONLY at the capture edge, counts every loss, and
    // stamps the next delivered item with a gap marker so the discontinuity
    // is visible in-band. delivered + dropped always equals captured.
    func test8129_overrunDropOldestCountsAndMarksGaps() throws {
        let (ctx, providers, _) = try makeContext()
        let package = demuxLiveReference(
            ctx: ctx,
            selector: #"{"params":{"items":50,"interval_ms":2,"item_bytes":4,"ring":2}}"#
        )
        let stream = try XCTUnwrap(package.nextStream()).get()
        let iterator = stream.makeIterator()
        // Start, then lag: the producer captures the rest before anything more
        // is consumed — the bounded delivery queue + tiny ring force
        // capture-edge drops.
        let first = try XCTUnwrap(iterator.next(), "the first item").get()
        XCTAssertNil(try XCTUnwrap(first.1)["gap"], "nothing was lost before the first item")
        Thread.sleep(forTimeInterval: 0.5)

        var delivered: UInt64 = 1
        var droppedViaGaps: UInt64 = 0
        var lastSeq: UInt64? = nil
        while let itemResult = iterator.next() {
            let (_, meta) = try itemResult.get()  // drop-oldest never fails the stream
            let itemMeta = try XCTUnwrap(meta)
            let seq = try XCTUnwrap(unsignedMeta(itemMeta, "seq"), "item must carry integer seq")
            if let previous = lastSeq {
                XCTAssertGreaterThan(seq, previous, "seq strictly increases across gaps")
            }
            if let gap = itemMeta["gap"] {
                guard case .map(let fields) = gap,
                      case .unsignedInt(let dropped)? = fields[.utf8String("dropped")] else {
                    return XCTFail("gap carries an integer dropped count, got \(gap)")
                }
                XCTAssertGreaterThan(dropped, 0, "a gap marker means real loss")
                droppedViaGaps += dropped
            }
            delivered += 1
            lastSeq = seq
        }
        XCTAssertLessThan(delivered, 50, "a lagging consumer cannot receive everything")
        XCTAssertGreaterThan(droppedViaGaps, 0, "the loss is visible in-band")
        XCTAssertEqual(
            delivered + droppedViaGaps, 50,
            "every captured item is either delivered or counted as dropped — nothing silent"
        )
        XCTAssertEqual(
            providers.overrunsTotal, droppedViaGaps,
            "the runtime-wide overrun counter matches the in-band accounting"
        )
    }

    // TEST8130: on_overrun=fail — a pipeline that declares it needs every
    // frame gets a classified FEED_OVERRUN stream error instead of loss.
    func test8130_overrunFailEndsFeedWithClassifiedError() throws {
        let (ctx, _, _) = try makeContext()
        let package = demuxLiveReference(
            ctx: ctx,
            selector: #"{"on_overrun":"fail","params":{"items":50,"interval_ms":2,"item_bytes":4,"ring":2}}"#
        )
        let stream = try XCTUnwrap(package.nextStream()).get()
        let iterator = stream.makeIterator()
        // Start, then lag.
        _ = try XCTUnwrap(iterator.next(), "the first item").get()
        Thread.sleep(forTimeInterval: 0.5)

        var sawOverrunError = false
        while let itemResult = iterator.next() {
            if case .failure(let error) = itemResult {
                XCTAssertTrue(
                    "\(error)".contains("FEED_OVERRUN"),
                    "the failure names the overrun: \(error)"
                )
                sawOverrunError = true
            }
        }
        XCTAssertTrue(sawOverrunError, "on_overrun=fail must surface the overrun as an error")
    }

    // TEST8131: max_items stop condition — the feed ends itself after
    // exactly N captured items; the stream ends cleanly (a run stops on its
    // own when its input ends, 15.2 §Runs Stop).
    func test8131_maxItemsStopConditionEndsFeed() throws {
        let (ctx, _, _) = try makeContext()
        let package = demuxLiveReference(
            ctx: ctx,
            selector: #"{"stop":{"max_items":3},"params":{"items":1000,"interval_ms":1,"item_bytes":4}}"#
        )
        let stream = try XCTUnwrap(package.nextStream()).get()
        var delivered = 0
        for itemResult in stream {
            _ = try itemResult.get()  // items deliver cleanly
            delivered += 1
        }
        XCTAssertEqual(delivered, 3, "the stop condition bounds the feed exactly")
    }

    /// Hands the sink of the feed it opens to the test, which captures into it.
    private final class HandedSink: LiveFeedProvider, @unchecked Sendable {
        var sink: LiveFeedSink?
        var name: String { "handed" }
        var contentUrn: String { MEDIA_FEED_FRAMES }
        func open(selector: LiveFeedSelector, sink: LiveFeedSink) throws -> StreamMeta? {
            self.sink = sink
            return nil
        }
    }

    /// How many items the feeder takes while nothing reads: the delivery queue
    /// full, and one it holds.
    private let feederTakes = 9

    private func handedFeed(_ selector: String = "") throws -> (LiveFeedSink, OpenedFeed, LiveFeedProviders) {
        let provider = HandedSink()
        let providers = LiveFeedProviders()
        try providers.register(pattern: "media:live;handed", provider: provider)
        let opened = try openFeed(
            providers: providers,
            referenceUrn: "media:live;handed",
            selector: try LiveFeedSelector.parse(Data(selector.utf8))
        )
        return (try XCTUnwrap(provider.sink), opened, providers)
    }

    private func capture(_ sink: LiveFeedSink, _ items: Range<UInt64>, payload: [UInt8] = [0]) {
        for index in items {
            XCTAssertTrue(sink.push(LiveFeedItem(payload: payload, ptsUs: index, captureTsUs: index)), "the feed closed at item \(index)")
        }
    }

    private func until(_ what: String, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            guard Date() < deadline else { return XCTFail(what) }
            Thread.sleep(forTimeInterval: 0.002)
        }
    }

    /// Capture the feed's first item and read it: its reader has started.
    private func startReading(_ sink: LiveFeedSink, _ opened: OpenedFeed) throws {
        capture(sink, 0..<1)
        _ = try XCTUnwrap(opened.items.next(), "the first item").get()
        opened.handle.bind(referenceUrn: "media:live;handed", streamMeta: nil)
        until("the feed sees that its reader took an item") { opened.handle.readerStarted }
    }

    /// The items left in the feed: each its `seq`, and what its gap says was
    /// dropped before it.
    private func rest(of opened: OpenedFeed) throws -> [[UInt64]] {
        var items: [[UInt64]] = []
        while let item = opened.items.next() {
            let meta = try XCTUnwrap(try item.get().1, "an item carries its meta")
            var dropped: UInt64 = 0
            if case .map(let gap)? = meta["gap"], case .unsignedInt(let count)? = gap[.utf8String("dropped")] {
                dropped = count
            }
            items.append([try XCTUnwrap(unsignedMeta(meta, "seq")), dropped])
        }
        return items
    }

    private func withoutAGap(_ items: Range<UInt64>) -> [[UInt64]] {
        items.map { [$0, 0] }
    }

    // TEST7432: stopping a feed whose reader has caught up ends its stream at once: the items the feeder took before the stop are delivered, in order, and none of those its ring still held, so every reader of the feed gets the same items.
    func test7432_aClosedFeedDeliversNothingItsRingStillHolds() throws {
        let (sink, opened, _) = try handedFeed()
        try startReading(sink, opened)
        // The reader has started, and lags: the feeder fills the delivery queue
        // and waits, the rest of what was captured still in the ring.
        capture(sink, 1..<41)
        until("the feeder fills the delivery queue") { opened.handle.held == 40 - feederTakes }
        opened.handle.close()
        XCTAssertEqual(try rest(of: opened), withoutAGap(1..<10))
    }

    // TEST7480: stopping a feed whose reader is still starting ends the capture, and everything captured until then is delivered, in order: who stops the input wants what was said before the stop. A feed discarded, as by an abort, delivers nothing its ring still held.
    func test7480_aStopBeforeTheReaderStartsDeliversWhatWasKept() throws {
        let (sink, opened, _) = try handedFeed()
        capture(sink, 0..<200)
        opened.handle.close()
        XCTAssertFalse(sink.push(LiveFeedItem(payload: [0], ptsUs: 200, captureTsUs: 200)), "nothing is captured after the stop")
        XCTAssertEqual(try rest(of: opened), withoutAGap(0..<200))

        let (aborted, discarded, _) = try handedFeed()
        capture(aborted, 0..<200)
        until("the feeder fills the delivery queue") { discarded.handle.held == 200 - feederTakes }
        discarded.handle.discard()
        XCTAssertEqual(try rest(of: discarded), withoutAGap(0..<9))
    }

    // TEST7481: a feed keeps KEPT_FOR_A_START bytes for a reader that has not started. Past that nothing it kept is dropped: its ring goes on behind, dropping its own oldest item and counting it, so a reader that starts later is given the beginning, one gap, and the present.
    func test7481_aFeedPastItsBoundKeepsTheBeginningAndThePresent() throws {
        let (sink, opened, providers) = try handedFeed()
        // What the feeder takes from the ring is not in it.
        capture(sink, 0..<9)
        until("the feeder fills the delivery queue") { opened.handle.held == 0 }
        // One payload, shared by the eight items.
        capture(sink, 9..<17, payload: [UInt8](repeating: 0, count: KEPT_FOR_A_START / 8))
        XCTAssertEqual(providers.overrunsTotal, 0, "the bound is what it keeps")
        let captured: UInt64 = 17 + 64 + 6
        capture(sink, 17..<captured)
        sink.finish()
        XCTAssertEqual(try rest(of: opened), withoutAGap(0..<17) + [[23, 6]] + withoutAGap(24..<captured))
        XCTAssertEqual(providers.overrunsTotal, 6)
    }

    // TEST7482: a reader that starts late and is slower than its device is given all that was kept for it, and from then on the ring alone: the items it loses are dropped oldest first and counted, none of them one that was kept.
    func test7482_whatWasKeptIsNeverDroppedForASlowReader() throws {
        let (sink, opened, providers) = try handedFeed()
        capture(sink, 0..<100)
        _ = try XCTUnwrap(opened.items.next(), "the first item").get()
        capture(sink, 100..<500)
        sink.finish()
        let items = try rest(of: opened)
        XCTAssertEqual(Array(items.prefix(99)), withoutAGap(1..<100))
        XCTAssertEqual(items.last?[0], 499, "the present is delivered")
        let lost = items.reduce(UInt64(0)) { $0 + $1[1] }
        XCTAssertGreaterThan(lost, 0, "a reader slower than its device loses items")
        XCTAssertEqual(UInt64(items.count) + 1 + lost, 500, "every item is delivered or counted")
        XCTAssertEqual(providers.overrunsTotal, lost)
    }

    // TEST7479: a feed whose reader starts late loses nothing: everything captured before the reader took its first item is delivered, in order from the first, with no gap and no overrun counted.
    func test7479_aFeedKeepsEverythingUntilItsReaderStarts() throws {
        let (sink, opened, _) = try handedFeed()
        // Items as a microphone gives them, 10 ms each: 5 s of them before the
        // reader starts and 1 s after.
        Thread.detachNewThread {
            for index in UInt64(0)..<600 {
                guard sink.push(LiveFeedItem(payload: [0], ptsUs: index * 10_000, captureTsUs: index)) else { return }
                Thread.sleep(forTimeInterval: 0.01)
            }
            sink.finish()
        }
        Thread.sleep(forTimeInterval: 5)
        XCTAssertEqual(try rest(of: opened), withoutAGap(0..<600))
        XCTAssertEqual(opened.handle.overruns, 0)
    }

    // TEST7448: under on_overrun=fail, the item a full ring refuses is lost to the overrun that ends the feed, and is counted as one: the feed's tally and the runtime-wide counter each say one item was lost, and the stream ends with the FEED_OVERRUN error naming it.
    func test7448_aFeedThatFailsOnOverrunCountsTheItemItRefused() throws {
        let (sink, opened, providers) = try handedFeed(#"{"on_overrun":"fail","params":{"ring":2}}"#)
        try startReading(sink, opened)
        // The reader has started, and lags: what the feeder can take is taken,
        // two items fill the ring and the next is refused.
        for index in UInt64(1)..<10 {
            capture(sink, index..<index + 1)
            until("the feeder takes it") { opened.handle.held == 0 }
        }
        capture(sink, 10..<12)
        XCTAssertFalse(sink.push(LiveFeedItem(payload: [2], ptsUs: 12, captureTsUs: 12)), "a full ring under fail ends the feed")

        for _ in 1..<10 {
            _ = try XCTUnwrap(opened.items.next(), "what the feeder took is delivered").get()
        }
        let ended = try XCTUnwrap(opened.items.next(), "the feed ends with its error")
        guard case .failure(let error) = ended else {
            return XCTFail("the overrun ends the feed as an error, got \(ended)")
        }
        let said = "\(error)"
        XCTAssertTrue(said.contains("FEED_OVERRUN") && said.contains("seq=12"), said)
        XCTAssertNil(opened.items.next(), "nothing follows the error")

        let tally = try XCTUnwrap(opened.handle.tally, "a bound handle tallies")
        XCTAssertEqual([tally.items, tally.overruns], [10, 1], "the refused item is the one lost")
        XCTAssertEqual(opened.handle.overruns, 1)
        XCTAssertEqual(providers.overrunsTotal, 1, "the runtime-wide counter counts it too")
    }

    // TEST8132: stop = close the tap — closing the feed's handle ends the
    // stream cleanly mid-capture: what the feeder took before the close is
    // delivered, nothing more is taken from its ring, and the stream ends
    // without error.
    func test8132_handleCloseStopsFeed() throws {
        let (ctx, _, handles) = try makeContext()
        let package = demuxLiveReference(
            ctx: ctx,
            selector: #"{"params":{"items":100000,"interval_ms":2,"item_bytes":4}}"#
        )
        let stream = try XCTUnwrap(package.nextStream()).get()
        let iterator = stream.makeIterator()

        // Consume one live item, then stop.
        let first = try XCTUnwrap(iterator.next(), "live item").get()
        guard case .byteString = first.0 else {
            return XCTFail("a live item is raw payload bytes, got \(first.0)")
        }
        XCTAssertEqual(handles.count, 1)
        handles.all()[0].close()

        // The stream must END (not hang, not error).
        let deadline = Date().addingTimeInterval(5)
        while let item = iterator.next() {
            _ = try item.get()  // delivered items are clean
            XCTAssertLessThan(Date(), deadline, "a closed feed must end promptly")
        }
    }

    // TEST7433: a cap that takes a sequence without streaming reads a live feed whole: given the synthetic feed with max_items = 3, it receives the three items as one bounded sequence once the feed has ended; given a feed a stop ends, it receives the items taken before the stop, in order.
    func test7433_aSequenceInputThatDoesNotStreamReadsAFeedWhole() throws {
        func readAll(_ stream: Bifaci.InputStream) throws -> [UInt64] {
            var seqs: [UInt64] = []
            for itemResult in stream {
                let (_, meta) = try itemResult.get()
                seqs.append(try XCTUnwrap(meta.flatMap { unsignedMeta($0, "seq") }, "each item carries its seq"))
            }
            return seqs
        }

        let (ctx, _, _) = try makeContext(streams: false)
        let bounded = try XCTUnwrap(demuxLiveReference(
            ctx: ctx,
            selector: #"{"stop":{"max_items":3},"params":{"items":100,"interval_ms":1,"item_bytes":4}}"#
        ).nextStream()).get()
        XCTAssertFalse(bounded.isUnbounded, "read whole, the feed is a bounded sequence")
        XCTAssertEqual(try readAll(bounded), [0, 1, 2], "the three items the stop condition admits")

        let (stoppedCtx, _, handles) = try makeContext(streams: false)
        let stopped = try XCTUnwrap(demuxLiveReference(
            ctx: stoppedCtx,
            selector: #"{"params":{"items":100000,"interval_ms":2,"item_bytes":4}}"#
        ).nextStream()).get()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
            for handle in handles.all() { handle.close() }
        }
        let taken = try readAll(stopped)
        XCTAssertTrue(!taken.isEmpty && taken.count < 100000, "the items taken before the stop: \(taken.count)")
        XCTAssertEqual(taken, Array(0..<UInt64(taken.count)), "in order, nothing skipped")
    }

    // TEST8133: a live-feed arg declared is_sequence=false is a contract
    // violation — a feed is an unbounded SEQUENCE — and fails hard at
    // resolution, never delivering a mislabeled stream.
    func test8133_scalarLiveFeedArgRejected() throws {
        let (ctx, _, _) = try makeContext(argIsSequence: false)
        let package = demuxLiveReference(ctx: ctx, selector: "{}")
        guard let result = package.nextStream() else {
            return XCTFail("the failure must be delivered")
        }
        guard case .failure(let error) = result else {
            return XCTFail("a scalar live-feed arg must be rejected")
        }
        XCTAssertTrue("\(error)".contains("is_sequence"), "\(error)")
    }

    // TEST8134: an unparseable selector is a hard error — never a silent
    // all-defaults feed.
    func test8134_invalidSelectorRejected() throws {
        let (ctx, _, _) = try makeContext()
        let package = demuxLiveReference(ctx: ctx, selector: "{not json")
        guard let result = package.nextStream() else {
            return XCTFail("the failure must be delivered")
        }
        guard case .failure(let error) = result else {
            return XCTFail("garbage selectors must be rejected")
        }
        XCTAssertTrue("\(error)".contains("selector"), "\(error)")

        // The same hard-error rule at the parser itself: an empty value is
        // the all-defaults selector, an unknown field is not.
        XCTAssertEqual(try LiveFeedSelector.parse(Data("   ".utf8)).onOverrun, .dropOldest,
                       "an empty selector is all-defaults")
        XCTAssertNil(try LiveFeedSelector.parse(Data()).device)
        XCTAssertThrowsError(try LiveFeedSelector.parse(Data(#"{"devise":"mic"}"#.utf8)),
                             "an unknown field is a hard error, never silently ignored")
        XCTAssertEqual(
            try LiveFeedSelector.parse(Data(#"{"on_overrun":"fail","stop":{"max_items":7}}"#.utf8)).stop.maxItems,
            7
        )
    }

    // A TRANSPORT-BLIND cap (no explicit live arg): its main input consumes
    // `mainIn` via stdin. Used by the main-input fallback tests.
    private func makeBlindContext(
        mainIn: String
    ) throws -> (ctx: LiveFeedContext, providers: LiveFeedProviders, handles: LiveFeedHandles) {
        let capUrn = "cap:consume;in=\"\(mainIn)\";out=\"media:enc=utf8;fmt=json;record\""
        let escapedCap = capUrn.replacingOccurrences(of: "\"", with: "\\\"")
        let json = """
        {"name":"BlindCartridge","version":"1.0.0","channel":"release","registry_url":null,\
        "description":"Transport-blind live consumer","cap_groups":[{"name":"default","caps":[\
        {"urn":"\(escapedCap)","title":"Consume","aliases":["consume"],"args":[\
        {"media_urn":"\(mainIn)","name":"frames","required":true,"is_sequence":true,"streaming":true,\
        "sources":[{"stdin":"\(mainIn)"}]}],\
        "outputs":[{"media_urn":"media:enc=utf8;fmt=json;record","name":"summary","output_description":"What was consumed"}]}]}]}
        """
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(json.utf8))
        let providers = try testFramesProviders()
        let handles = LiveFeedHandles()
        let ctx = try LiveFeedContext(
            capUrn: capUrn,
            manifest: manifest,
            providers: providers,
            handles: handles
        )
        return (ctx, providers, handles)
    }

    // TEST8137: main-input fallback — a cap with NO explicit reference arg
    // consumes a live source of the cartridge's own family through its MAIN
    // INPUT when the family's content urn conforms to it. This is what makes generic
    // machines (planned over the CONTENT type) valid live-source machines.
    func test8137_mainInputFallbackResolvesLiveReference() throws {
        let (ctx, _, handles) = try makeBlindContext(mainIn: "media:feed-frames")
        let package = demuxLiveReference(
            ctx: ctx,
            selector: #"{"params":{"items":3,"interval_ms":1,"item_bytes":4}}"#
        )
        guard let first = package.nextStream() else {
            return XCTFail("the resolved feed stream must be delivered")
        }
        let stream = try first.get()
        XCTAssertEqual(stream.mediaUrn, "media:feed-frames", "labeled with the PROVIDER's content urn")
        XCTAssertTrue(stream.isUnbounded)
        var count = 0
        for itemResult in stream {
            _ = try itemResult.get()
            count += 1
        }
        XCTAssertEqual(count, 3, "all captured items delivered through the main input")
        XCTAssertEqual(handles.count, 1, "the open feed registered its handle")
    }

    // TEST8138: main-input fallback content mismatch — a provider whose
    // content does not fit the cap's main input is a hard error at
    // resolution, never a mislabeled stream.
    func test8138_mainInputFallbackContentMismatchRejected() throws {
        let (ctx, _, _) = try makeBlindContext(mainIn: "media:audio;audio-frames;pcm")
        let package = demuxLiveReference(ctx: ctx, selector: "{}")
        guard let result = package.nextStream() else {
            return XCTFail("the failure must be delivered")
        }
        guard case .failure(let error) = result else {
            return XCTFail("a non-conforming provider content must be rejected")
        }
        XCTAssertTrue(
            "\(error)".contains("does not fit"),
            "the error names the failure to fit: \(error)"
        )
    }

    // TEST7469: a cartridge runtime given a DEVICE reference refuses it,
    // naming the rule: the host that runs the plan opens every device feed
    // and streams its items to the cap (13.2 §Live feeds). A cap that declares
    // the device's reference and one that takes its content at its main
    // input are refused alike, and nothing is opened.
    func test7469_aDeviceReferenceIsRefusedByACartridge() throws {
        for reference in DEVICE_FAMILIES {
            for (ctx, _, handles) in [
                try makeContext(reference: reference),
                try makeBlindContext(mainIn: MEDIA_FEED_FRAMES),
            ] {
                let package = demuxLiveReference(ctx: ctx, selector: "{}", reference: reference)
                guard let result = package.nextStream() else {
                    return XCTFail("the refusal must be delivered")
                }
                guard case .failure(let error) = result else {
                    return XCTFail("a cartridge never opens device '\(reference)'")
                }
                guard case StreamError.protocolError(let message) = error else {
                    return XCTFail("the refusal is a protocol error: \(error)")
                }
                XCTAssertEqual(
                    message,
                    "a device feed ('\(reference)') is opened by the host that runs the plan, never by a cartridge (13.2 §Live feeds)"
                )
                XCTAssertEqual(handles.count, 0, "nothing was opened")
            }
        }
    }

    // TEST7470: a cartridge's live families never open a device: a provider
    // registered for a device family is refused, naming it; a device
    // reference is refused, naming the rule that the host opens it; and a
    // reference no registered family covers is refused, naming it.
    func test7470_liveFamiliesRefuseADeviceReference() throws {
        // The message a refusal carries: every one is a handler error.
        func refusal(_ error: Error) -> String {
            guard case CartridgeRuntimeError.handlerError(let message) = error else {
                XCTFail("the refusal is a handler error: \(error)")
                return ""
            }
            return message
        }
        let providers = try testFramesProviders()
        for device in DEVICE_FAMILIES {
            XCTAssertThrowsError(try providers.register(pattern: device, provider: SyntheticFeedProvider())) { error in
                XCTAssertEqual(
                    refusal(error),
                    "live family '\(device)' covers references the built-in device family '\(device)' covers, "
                        + "which the host that runs the plan opens"
                )
            }
            XCTAssertThrowsError(
                try openFeed(providers: providers, referenceUrn: device, selector: try LiveFeedSelector.parse(Data()))
            ) { error in
                XCTAssertEqual(refusal(error), deviceFeedRefused(device))
            }
            XCTAssertNil(providers.contentUrn(for: try CSMediaUrn.fromString(device)), device)
        }
        XCTAssertThrowsError(try providers.register(pattern: "media:live", provider: SyntheticFeedProvider())) { error in
            XCTAssertTrue(refusal(error).contains("covers references the built-in device family"), "\(error)")
        }
        XCTAssertThrowsError(
            try openFeed(providers: providers, referenceUrn: "media:live;quotes", selector: try LiveFeedSelector.parse(Data()))
        ) { error in
            XCTAssertEqual(refusal(error), "live reference 'media:live;quotes' is in no live family this cartridge registered")
        }
    }

    // TEST8136: unknown selector fields are rejected at every nesting level
    // — a misspelled stop condition (`duration` for `duration_ms`) silently
    // ignored would run an unbounded feed the caller meant to bound.
    func test8136_unknownSelectorFieldsRejected() throws {
        for bad in [
            #"{"devise": "mic0"}"#,
            #"{"stop": {"duration": 1000}}"#,
            #"{"stop": {"max_item": 3}}"#,
        ] {
            let (ctx, _, _) = try makeContext()
            let package = demuxLiveReference(ctx: ctx, selector: bad)
            guard let result = package.nextStream() else {
                return XCTFail("the failure must be delivered: \(bad)")
            }
            guard case .failure(let error) = result else {
                return XCTFail("unknown selector field must be rejected: \(bad)")
            }
            XCTAssertTrue("\(error)".contains("selector"), "\(bad): \(error)")
        }
    }
}
