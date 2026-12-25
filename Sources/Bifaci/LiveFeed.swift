//
//  LiveFeed.swift
//  Bifaci
//
//  Live-feed transport resolution (13.2 §Reference Media, live family).
//
//  A live feed is an input that arrives BY REFERENCE: the wire value is a
//  small selector record, and the runtime — never the op — resolves it by
//  opening the feed through a `LiveFeedProvider` the cartridge registered
//  for a live family of its own, and delivering an UNBOUNDED SEQUENCE stream
//  of items labeled with the arg's stdin content URN. The op is
//  transport-blind: it consumes items exactly as it would consume a file's
//  bytes, and cannot tell the difference.
//
//  A DEVICE feed (`DEVICE_FAMILIES`: the synthetic clock, the microphone,
//  the webcam) is never a cartridge's to open: the host that runs the plan
//  opens it and streams its items to the cap that consumes them as that
//  cap's ordinary input stream (13.2 §Live feeds). A provider registered
//  for a device family is refused, and a device reference given to a
//  cartridge is refused, each naming that rule.
//
//  Backpressure is end-to-end and every stage has a defined full-state
//  behavior (12.5 §Overrun): wire credit stalls the op's output → the op
//  stops consuming input → the BOUNDED delivery queue fills → the feeder
//  stops draining the capture ring → the ring fills → the capture edge
//  applies the feed's declared overrun policy. Loss can occur only at the
//  capture edge, only under the declared policy, and always counted — with
//  an in-band `gap` marker on the next delivered item so downstream sees
//  the discontinuity. The policy is for a reader that lags, not for one that
//  is still starting: until its reader takes an item, a feed keeps everything
//  it captures, up to `KEPT_FOR_A_START` bytes (12.5 §Before the reader
//  starts).
//
//  `SyntheticFeedProvider` is the deterministic clock of
//  `media:live;synthetic`: the shared test range registers it as a family
//  of its own to exercise the transport without a host.
//
//  Mirrors capdag/src/bifaci/live_feed.rs (and the LiveFeedContext part of
//  cartridge_runtime.rs) one-to-one.
//

import Foundation
import CapDAG
@preconcurrency import SwiftCBOR

/// Reference-family pattern: any media URN carrying the `live` marker tag
/// is a live-feed reference (the live analog of `media:file-path`).
public let MEDIA_LIVE_FEED: String = "media:live"

/// The built-in deterministic test feed's reference URN.
public let MEDIA_LIVE_SYNTHETIC: String = "media:live;synthetic"

/// The microphone's reference family.
public let MICROPHONE_REFERENCE: String = "media:audio;live;microphone"

/// The webcam's reference family.
public let WEBCAM_REFERENCE: String = "media:image;live;webcam"

/// The reference of every device family: what the host that runs the plan
/// opens, and a cartridge's own family may not cover. (matches Rust
/// `capture::DEVICE_FAMILIES`)
public let DEVICE_FAMILIES: [String] = [MEDIA_LIVE_SYNTHETIC, MICROPHONE_REFERENCE, WEBCAM_REFERENCE]

/// Whether `reference` is a reference of a device family.
public func isDeviceReference(_ reference: CSMediaUrn) -> Bool {
    DEVICE_FAMILIES.contains { device in
        guard let family = try? CSMediaUrn.fromString(device) else {
            preconditionFailure("BUG: device family constant '\(device)' is an invalid media URN")
        }
        return reference.conforms(to: family)
    }
}

/// Why a cartridge refuses a device reference: the rule that only the host
/// that runs the plan opens a device feed (13.2 §Live feeds). (matches Rust
/// `live_feed::device_feed_refused`)
public func deviceFeedRefused(_ referenceUrn: String) -> String {
    "a device feed ('\(referenceUrn)') is opened by the host that runs the plan, never by a cartridge (13.2 §Live feeds)"
}

/// Ring capacity when the selector's params don't override it (`ring`).
private let DEFAULT_RING_CAP: Int = 64

/// Bounded delivery-queue capacity — the op-side half of the backpressure
/// chain. Small on purpose: the ring is the elastic stage.
private let DELIVERY_QUEUE_CAP: Int = 8

/// How many bytes of items a feed keeps for a reader that has not started
/// (12.5 §Before the reader starts). Past it the feed goes on with its ring
/// and its overrun policy, behind what it kept. (matches Rust
/// `live_feed::KEPT_FOR_A_START`)
public let KEPT_FOR_A_START: Int = 512 * 1024 * 1024

/// How long the feeder waits between re-checks while the ring is empty or
/// the delivery queue is full — the granularity at which a close or a
/// `duration_ms` deadline takes effect.
private let FEEDER_POLL_INTERVAL: TimeInterval = 0.05

// MARK: - Selector

/// How the capture edge behaves when the ring is full because the consumer
/// lags reality (12.5 §Overrun).
public enum OverrunPolicy: String, Sendable {
    /// Evict the oldest ring entry, count the overrun, stamp the next
    /// delivered item with a `gap` marker. Real-time consumers prefer
    /// fresh data over complete data. The default.
    case dropOldest = "drop-oldest"
    /// End the feed with a classified `FEED_OVERRUN` error. For pipelines
    /// that need every item and say so explicitly.
    case fail = "fail"
}

/// Stop conditions for a feed (absent = "until stopped").
public struct LiveFeedStop: Sendable {
    /// End the feed after this much capture time.
    public var durationMs: UInt64?
    /// End the feed after this many CAPTURED items (dropped items count —
    /// they were captured).
    public var maxItems: UInt64?

    public init(durationMs: UInt64? = nil, maxItems: UInt64? = nil) {
        self.durationMs = durationMs
        self.maxItems = maxItems
    }
}

/// The selector record carried as a live-feed reference arg's value (JSON).
/// An empty value is the all-defaults selector.
public struct LiveFeedSelector: Sendable {
    /// Provider-defined device selector. A provider with exactly one
    /// device may default this.
    public var device: String?
    /// Provider-defined capture parameters (sample rate, resolution, …).
    public var params: [String: JSONValue]
    public var stop: LiveFeedStop
    public var onOverrun: OverrunPolicy

    public init(
        device: String? = nil,
        params: [String: JSONValue] = [:],
        stop: LiveFeedStop = LiveFeedStop(),
        onOverrun: OverrunPolicy = .dropOldest
    ) {
        self.device = device
        self.params = params
        self.stop = stop
        self.onOverrun = onOverrun
    }

    /// A `params` entry read as an unsigned integer, or nil when absent or
    /// not a non-negative integer.
    public func paramUInt(_ key: String) -> UInt64? {
        guard case .integer(let value)? = params[key], value >= 0 else { return nil }
        return UInt64(value)
    }

    /// Parse a selector from the reference value bytes. Empty (or
    /// whitespace-only) bytes are the all-defaults selector; anything else
    /// must be a valid selector record — an unparseable selector is a hard
    /// error, never a silent default. Unknown fields are rejected: a
    /// misspelled knob must not be silently ignored.
    public static func parse(_ bytes: Data) throws -> LiveFeedSelector {
        let text = String(decoding: bytes, as: UTF8.self)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return LiveFeedSelector()
        }
        func reject(_ why: String) -> CartridgeRuntimeError {
            CartridgeRuntimeError.handlerError(
                "live-feed selector is not a valid selector record: \(why) (value: \(trimmed))"
            )
        }
        let root: JSONValue
        do {
            root = try JSONDecoder().decode(JSONValue.self, from: Data(trimmed.utf8))
        } catch {
            throw reject("\(error)")
        }
        guard case .object(let fields) = root else {
            throw reject("a selector must be a JSON object")
        }

        var selector = LiveFeedSelector()
        for (key, value) in fields {
            switch key {
            case "device":
                switch value {
                case .string(let device): selector.device = device
                case .null: selector.device = nil
                default: throw reject("`device` must be a string")
                }
            case "params":
                guard case .object(let params) = value else {
                    throw reject("`params` must be an object")
                }
                selector.params = params
            case "stop":
                guard case .object(let stopFields) = value else {
                    throw reject("`stop` must be an object")
                }
                for (stopKey, stopValue) in stopFields {
                    switch stopKey {
                    case "duration_ms":
                        selector.stop.durationMs = try unsignedField(stopValue, "stop.duration_ms", reject)
                    case "max_items":
                        selector.stop.maxItems = try unsignedField(stopValue, "stop.max_items", reject)
                    default:
                        throw reject("unknown field `stop.\(stopKey)`")
                    }
                }
            case "on_overrun":
                guard case .string(let raw) = value, let policy = OverrunPolicy(rawValue: raw) else {
                    throw reject("`on_overrun` must be one of \"drop-oldest\", \"fail\"")
                }
                selector.onOverrun = policy
            default:
                throw reject("unknown field `\(key)`")
            }
        }
        return selector
    }

    private static func unsignedField(
        _ value: JSONValue,
        _ path: String,
        _ reject: (String) -> CartridgeRuntimeError
    ) throws -> UInt64? {
        switch value {
        case .null:
            return nil
        case .integer(let raw) where raw >= 0:
            return UInt64(raw)
        default:
            throw reject("`\(path)` must be a non-negative integer")
        }
    }
}

// MARK: - Items and ring

/// One captured item, as a provider hands it to the sink. `seq` and gap
/// accounting are assigned by the sink/feeder — providers supply only the
/// payload and its timestamps.
public struct LiveFeedItem: Sendable {
    /// Raw item bytes (one audio buffer, one video frame, …).
    public let payload: [UInt8]
    /// Presentation timestamp, microseconds from capture start.
    public let ptsUs: UInt64
    /// Wall-clock capture time, Unix microseconds.
    public let captureTsUs: UInt64

    public init(payload: [UInt8], ptsUs: UInt64, captureTsUs: UInt64) {
        self.payload = payload
        self.ptsUs = ptsUs
        self.captureTsUs = captureTsUs
    }
}

/// A captured item annotated by the sink at push time.
private struct RingItem {
    let item: LiveFeedItem
    /// Capture-order index, monotonic from 0, counting dropped items too —
    /// a gap in delivered `seq` is real (12.4 §Live Feeds).
    let seq: UInt64
    /// Items dropped between the item before this one and this one.
    var droppedBefore: UInt64 = 0
}

/// What the feeder hands to the consumer: an item with its meta, or the error
/// that ends the feed.
private typealias Delivery = BlockingQueue<Result<(CBOR, StreamMeta?), StreamError>>

/// What the feeder found when it asked the ring for the next item.
private enum FeedTake {
    case item(LiveFeedItem, seq: UInt64, droppedBefore: UInt64)
    /// `on_overrun = fail` fired: the loss IS the outcome, surface it as
    /// the stream's terminal error.
    case failed(String)
    /// Finished: the producer is done and the ring drained, or the tap was
    /// closed and nothing it still holds is to be delivered.
    case done
}

/// Runtime-wide overrun total (rides heartbeat meta as `overruns_total`).
public final class OverrunCounter: @unchecked Sendable {
    private var count: UInt64 = 0
    private let lock = NSLock()

    public init() {}

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    public var total: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

/// The shared state of one open feed: the capture ring plus its accounting.
/// Every field is guarded by `condition`, which both the capture edge and
/// the feeder wait on.
private final class FeedShared: @unchecked Sendable {
    private let condition = NSCondition()
    private var ring: [RingItem] = []
    /// The payload bytes the ring holds.
    private var ringBytes = 0
    /// How many items at the front of the ring were captured before the reader
    /// started. The overrun policy never drops one.
    private var kept = 0
    /// How many items the ring holds beyond its capacity, until the reader has
    /// caught up with what was kept for it. Zero once it has.
    private var catchingUp = 0
    /// Set by a stop that came before the reader had caught up: the feeder
    /// delivers what the ring holds, then ends the stream.
    private var drains = false
    /// Set when the producer finished (stop condition, device closed) —
    /// the feeder drains the ring then ends the stream.
    private var producerDone = false
    /// Set by `on_overrun = fail` with the failure message; the feeder
    /// surfaces it as the stream's terminal error.
    private var failure: String?
    /// Feed closed (stop, abort, or delivery side gone): providers observe
    /// this via `push()` returning false and must stop capturing.
    private var closed = false
    /// Items captured so far (delivered + dropped) — the `seq` source and
    /// the `max_items` stop-condition counter.
    private var captured: UInt64 = 0
    /// This feed's total overruns.
    private var overrunCount: UInt64 = 0
    /// Items the feeder handed to the consumer, and their payload bytes.
    private var deliveredItems: UInt64 = 0
    private var deliveredBytes: UInt64 = 0

    let ringCap: Int
    let policy: OverrunPolicy
    private let runtimeOverruns: OverrunCounter
    /// The op took an item from the delivery queue.
    private var read = false
    /// The delivery queue, asked how many items wait in it.
    private let delivery: Delivery

    init(ringCap: Int, policy: OverrunPolicy, runtimeOverruns: OverrunCounter, delivery: Delivery) {
        self.delivery = delivery
        self.ringCap = ringCap
        self.policy = policy
        self.runtimeOverruns = runtimeOverruns
    }

    var isClosed: Bool {
        condition.lock()
        defer { condition.unlock() }
        return closed
    }

    var overruns: UInt64 {
        condition.lock()
        defer { condition.unlock() }
        return overrunCount
    }

    /// The items handed to the consumer so far, and their payload bytes.
    var delivered: (items: UInt64, bytes: UInt64) {
        condition.lock()
        defer { condition.unlock() }
        return (deliveredItems, deliveredBytes)
    }

    /// The feeder handed one item of `bytes` payload bytes to the consumer.
    func recordDelivered(bytes: UInt64) {
        condition.lock()
        deliveredItems += 1
        deliveredBytes += bytes
        condition.unlock()
    }

    /// End the capture (`LiveFeedHandle.close`).
    func stop() {
        condition.lock()
        stopHoldingLock()
        condition.unlock()
    }

    private func stopHoldingLock() {
        if !closed {
            closed = true
            drains = catchingUp > 0
        }
        condition.broadcast()
    }

    /// End the feed and deliver nothing more of it: its request ended or was
    /// cancelled, or its reader is gone.
    func discard() {
        condition.lock()
        closed = true
        drains = false
        condition.broadcast()
        condition.unlock()
    }

    /// Whether the op took an item from the delivery queue.
    var readerStarted: Bool {
        condition.lock()
        defer { condition.unlock() }
        return readerStartedHoldingLock()
    }

    /// An item handed over is counted once it is in the queue, so this never
    /// counts one as taken that was not. While one is being handed over it can
    /// miss one that was: what it saw once stands.
    private func readerStartedHoldingLock() -> Bool {
        read = read || deliveredItems > UInt64(delivery.count)
        return read
    }

    /// The items the ring holds.
    var held: Int {
        condition.lock()
        defer { condition.unlock() }
        return ring.count
    }

    /// Drop the oldest item that was not kept, counting it, and say so on the
    /// item after it (on `next`, when there is none).
    private func dropOldest(before next: inout RingItem) {
        let dropped = ring.remove(at: kept)
        ringBytes -= dropped.item.payload.count
        overrunCount += 1
        runtimeOverruns.increment()
        if kept < ring.count {
            ring[kept].droppedBefore += dropped.droppedBefore + 1
        } else {
            next.droppedBefore += dropped.droppedBefore + 1
        }
    }

    func finishProducer() {
        condition.lock()
        producerDone = true
        condition.broadcast()
        condition.unlock()
    }

    /// Capture-edge push. Returns the seq assigned, or nil when the feed is
    /// closed (including by this push under `on_overrun = fail`).
    func push(_ item: LiveFeedItem) -> UInt64? {
        condition.lock()
        if closed {
            condition.unlock()
            return nil
        }
        let seq = captured
        captured += 1
        var entry = RingItem(item: item, seq: seq)
        let bytes = item.payload.count
        // An item captured before the reader started is kept (12.5 §Before the
        // reader starts); after that a full ring applies the overrun policy
        // (12.5 §Overrun). The reader has started once it took an item from the
        // delivery queue.
        let keeps = !readerStartedHoldingLock() && ringBytes + bytes <= KEPT_FOR_A_START
        if !keeps && ring.count >= ringCap + catchingUp {
            switch policy {
            case .dropOldest:
                if kept == 0 {
                    // The reader took all that was kept for it and still lags:
                    // it is slower than the source, and has the ring alone from
                    // here.
                    catchingUp = 0
                }
                while ring.count >= ringCap + catchingUp {
                    dropOldest(before: &entry)
                }
            case .fail:
                // The item the full ring refuses is lost to the overrun
                // that ends the feed: it is counted like any other.
                overrunCount += 1
                runtimeOverruns.increment()
                failure = "FEED_OVERRUN: capture ring full at item seq=\(seq) — the consumer's "
                    + "window lagged reality and the feed declared on_overrun=fail"
                closed = true
                condition.broadcast()
                condition.unlock()
                return nil
            }
        }
        ringBytes += bytes
        ring.append(entry)
        if keeps {
            kept = ring.count
            catchingUp = kept
        }
        condition.broadcast()
        let stillOpen = !closed
        condition.unlock()
        return stillOpen ? seq : nil
    }

    /// Feeder-side take: the next ring item, the terminal failure, or done.
    /// Waits (bounded, so a close or a deadline takes effect) while the
    /// ring is empty and the producer is still running.
    func take(deadline: Date?) -> FeedTake {
        condition.lock()
        defer { condition.unlock() }
        while true {
            if let message = failure {
                failure = nil
                return .failed(message)
            }
            if let deadline = deadline, Date() >= deadline {
                stopHoldingLock()
            }
            // Closed: no item more is taken, and the stream ends, unless its
            // reader had not caught up: what the ring holds is delivered first.
            if closed && !drains {
                return .done
            }
            if !ring.isEmpty {
                let entry = ring.removeFirst()
                ringBytes -= entry.item.payload.count
                kept = max(kept - 1, 0)
                if kept == 0 && ring.count <= ringCap {
                    catchingUp = 0
                }
                condition.broadcast()
                return .item(entry.item, seq: entry.seq, droppedBefore: entry.droppedBefore)
            }
            if closed || producerDone {
                return .done
            }
            condition.wait(until: Date().addingTimeInterval(FEEDER_POLL_INTERVAL))
        }
    }
}

// MARK: - Provider-facing handles

/// The provider's write side of a feed. Owned by the provider's capture
/// thread; `push` applies the overrun policy at the capture edge.
public final class LiveFeedSink: @unchecked Sendable {
    private let shared: FeedShared
    private let maxItems: UInt64?

    fileprivate init(shared: FeedShared, maxItems: UInt64?) {
        self.shared = shared
        self.maxItems = maxItems
    }

    /// Push one captured item. Returns `false` when the feed is closed —
    /// the provider must stop capturing and release the device. Until the
    /// feed's reader starts the item is kept (12.5 §Before the reader starts);
    /// after that a full ring applies the feed's overrun policy (12.5
    /// §Overrun); under `fail` the feed ends and this returns `false`.
    @discardableResult
    public func push(_ item: LiveFeedItem) -> Bool {
        guard let seq = shared.push(item) else {
            return false
        }
        // max_items counts CAPTURED items; reaching it finishes the
        // producer side (the ring still drains).
        if let maxItems = maxItems, seq + 1 >= maxItems {
            finish()
            return false
        }
        return true
    }

    /// The producer finished on its own (stop condition, device closed).
    /// The feeder drains the remaining ring, then the stream ends.
    public func finish() {
        shared.finishProducer()
    }

    /// Whether the feed has been closed (stop/abort/consumer gone).
    public var isClosed: Bool {
        shared.isClosed
    }
}

/// A handle to one open feed, held by the runtime per request so a stop
/// (a CloseStream frame to the feed-bearing request) can close the tap and
/// let the run drain (15.2 §Runs Stop).
public final class LiveFeedHandle: @unchecked Sendable {
    private let shared: FeedShared
    /// The input stream (bifaci `stream_id`) this feed was resolved for, once
    /// the runtime has bound it — what a CloseStream naming one stream is
    /// matched against. nil for host-opened taps, which are not wire streams.
    public private(set) var streamId: String?
    /// The reference the feed was opened for, and the device its stream meta
    /// names, once the runtime has bound them: what the feed's tally reports.
    private var source: (referenceUrn: String, device: String?)?

    fileprivate init(shared: FeedShared) {
        self.shared = shared
    }

    /// Bind the handle to the input stream it was resolved for.
    func bind(streamId: String) {
        self.streamId = streamId
    }

    /// Bind the handle to the reference it was opened for and the device its
    /// stream meta names (`device`, when the provider gives one).
    func bind(referenceUrn: String, streamMeta: StreamMeta?) {
        var device: String? = nil
        if case .utf8String(let named)? = streamMeta?["device"] {
            device = named
        }
        source = (referenceUrn, device)
    }

    /// What the feed has delivered so far, once bound to its source; nil for
    /// a handle never bound.
    public var tally: LiveFeedTally? {
        guard let source else { return nil }
        let delivered = shared.delivered
        return LiveFeedTally(
            referenceUrn: source.referenceUrn,
            device: source.device,
            items: delivered.items,
            bytes: delivered.bytes,
            overruns: shared.overruns
        )
    }

    /// Close the tap, as a stop does: the provider's next `push` returns false
    /// and nothing more is captured. A feed whose reader has caught up ends at
    /// once: the feeder takes no item more, and what the ring still holds is
    /// not delivered. One whose reader is starting, or has yet to catch up with
    /// what was kept for it, delivers what it holds first: who stops the input
    /// wants what was captured until then. An overrun failure recorded before
    /// the close still ends the stream as its error.
    public func close() {
        shared.stop()
    }

    /// Close the tap and deliver nothing the feed still holds: its request
    /// ended or was cancelled.
    public func discard() {
        shared.discard()
    }

    /// Whether what reads the feed has started.
    var readerStarted: Bool {
        shared.readerStarted
    }

    /// The items captured and not yet handed to the consumer.
    var held: Int {
        shared.held
    }

    /// This feed's overrun total so far.
    public var overruns: UInt64 {
        shared.overruns
    }
}

/// One request's open feed handles — shared between the request's
/// `LiveFeedContext` (which registers each opened feed) and the runtime's
/// per-rid registry (whose stop path closes through the same object).
public final class LiveFeedHandles: @unchecked Sendable {
    private var handles: [LiveFeedHandle] = []
    private let lock = NSLock()

    public init() {}

    func add(_ handle: LiveFeedHandle) {
        lock.lock()
        handles.append(handle)
        lock.unlock()
    }

    /// The handles opened so far, in open order.
    public func all() -> [LiveFeedHandle] {
        lock.lock()
        defer { lock.unlock() }
        return handles
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return handles.count
    }

    /// Close every open tap and deliver nothing the feeds still hold: the
    /// request ended or was cancelled.
    public func discardAll() {
        for handle in all() {
            handle.discard()
        }
    }

    /// Close the taps a CloseStream names: the one bound to `streamId`, or
    /// every tap when `streamId` is nil. Returns how many were closed.
    @discardableResult
    public func close(streamId: String?) -> Int {
        var closed = 0
        for handle in all() where streamId == nil || handle.streamId == streamId {
            handle.close()
            closed += 1
        }
        return closed
    }
}

// MARK: - Providers

/// A live-capture backend. Implementations own a capture thread: `open`
/// starts capture pushing into `sink` and returns the stream-level format
/// actuals (sample rate, resolution, …) for STREAM_START meta. `push`
/// returning false — or `sink.isClosed` — means stop capturing and
/// release the device.
public protocol LiveFeedProvider: Sendable {
    /// Provider name, for errors and logs.
    var name: String { get }
    /// The CONTENT media URN this provider's feed delivers (e.g. the
    /// microphone provider delivers `media:audio;audio-frames;pcm`). Used when a
    /// live reference resolves against a cap's MAIN INPUT (the cap declares
    /// no explicit reference arg): the content urn must conform to the main
    /// input's declared urn, and the delivered stream is labeled with it.
    var contentUrn: String { get }
    /// Open the device described by `selector` and start capturing into
    /// `sink`. A device that cannot be opened is a hard error — never a
    /// silent empty feed.
    func open(selector: LiveFeedSelector, sink: LiveFeedSink) throws -> StreamMeta?
}

/// What a live output a cartridge opens does with what a run gives it (13.2
/// §Live outputs): handed the selector record naming the feed to open and
/// the items, each the item's bytes, in order, as the run gives them, it
/// writes them out and returns when the items end; what it throws fails the
/// run, naming the output.
public typealias LiveOutputOpener = @Sendable (LiveFeedSelector, AnyIterator<[UInt8]>) throws -> Void

/// Registered providers: reference-URN pattern → provider, for the live
/// families a cartridge resolves itself. One reference has one opener, and a
/// device family is never a cartridge's.
public final class LiveFeedProviders: @unchecked Sendable {
    private var entries: [(pattern: CSMediaUrn, provider: any LiveFeedProvider)] = []
    /// The live outputs a cartridge opens (13.2 §Live outputs): every
    /// reference a pattern accepts is a feed that takes its content.
    private var outputs: [(pattern: CSMediaUrn, contentUrn: String, opener: LiveOutputOpener)] = []
    private let lock = NSLock()
    /// Runtime-wide overrun total (heartbeat `overruns_total`).
    fileprivate let overrunCounter = OverrunCounter()

    /// A registry with no family: a cartridge registers its own.
    public init() {}

    /// Register a provider for a live family of the cartridge's own. Refused,
    /// naming why, when `pattern` is no live reference, when it covers a
    /// reference a device family covers (the host opens those), and when a
    /// registered provider or live output covers a reference it covers: one
    /// reference has one opener. (matches Rust `LiveFamilies::register`)
    public func register(pattern: String, provider: any LiveFeedProvider) throws {
        let patternUrn = try Self.checkedFamily(pattern)
        lock.lock()
        defer { lock.unlock() }
        let registered = entries.map { $0.pattern } + outputs.map { $0.pattern }
        if let existing = registered.first(where: { Self.overlaps($0, patternUrn) }) {
            throw CartridgeRuntimeError.handlerError(
                "live family '\(pattern)' covers references '\(existing.toString())', registered already, "
                + "covers too: one reference has one opener"
            )
        }
        entries.append((pattern: patternUrn, provider: provider))
    }

    /// `pattern` parsed, when it may name a family of a cartridge's own: a
    /// live reference no device family overlaps.
    private static func checkedFamily(_ pattern: String) throws -> CSMediaUrn {
        let patternUrn: CSMediaUrn
        do {
            patternUrn = try CSMediaUrn.fromString(pattern)
        } catch {
            throw CartridgeRuntimeError.handlerError("live family '\(pattern)' is not a valid media URN: \(error)")
        }
        guard CSMediaUrnIsLiveFeed(patternUrn.toString()) else {
            throw CartridgeRuntimeError.handlerError(
                "live family '\(pattern)' does not carry the `live` marker: only a live reference names a family"
            )
        }
        for device in DEVICE_FAMILIES {
            guard let family = try? CSMediaUrn.fromString(device) else {
                preconditionFailure("BUG: device family constant '\(device)' is an invalid media URN")
            }
            if overlaps(family, patternUrn) {
                throw CartridgeRuntimeError.handlerError(
                    "live family '\(pattern)' covers references the built-in device family '\(device)' covers, "
                    + "which the host that runs the plan opens"
                )
            }
        }
        return patternUrn
    }

    private static func overlaps(_ a: CSMediaUrn, _ b: CSMediaUrn) -> Bool {
        a.conforms(to: b) || b.conforms(to: a)
    }

    /// Register a live output: every reference `pattern` accepts is a feed
    /// that takes `contentUrn`, written by `opener`. Refused, naming why,
    /// when `pattern` is no live reference, when `contentUrn` is one, and
    /// when a provider or another output covers a reference it covers: one
    /// reference has one opener.
    public func registerOutput(pattern: String, contentUrn: String, opener: @escaping LiveOutputOpener) throws {
        let patternUrn = try Self.checkedFamily(pattern)
        let content: CSMediaUrn
        do {
            content = try CSMediaUrn.fromString(contentUrn)
        } catch {
            throw CartridgeRuntimeError.handlerError(
                "live family '\(pattern)' takes '\(contentUrn)', which is not a valid media URN: \(error)"
            )
        }
        if CSMediaUrnIsLiveFeed(content.toString()) {
            throw CartridgeRuntimeError.handlerError(
                "live family '\(pattern)' takes '\(contentUrn)', which is itself a live reference: a feed carries content"
            )
        }
        lock.lock()
        defer { lock.unlock() }
        let registered = entries.map { $0.pattern } + outputs.map { $0.pattern }
        if let existing = registered.first(where: { Self.overlaps($0, patternUrn) }) {
            throw CartridgeRuntimeError.handlerError(
                "live family '\(pattern)' covers references '\(existing.toString())', registered already, "
                + "covers too: one reference has one opener"
            )
        }
        outputs.append((pattern: patternUrn, contentUrn: contentUrn, opener: opener))
    }

    /// Whether `reference` is a live output this runtime registered: a run
    /// writes to it, so it is never opened as a source.
    public func isOutput(_ reference: CSMediaUrn) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return outputs.contains { reference.conforms(to: $0.pattern) }
    }

    /// The opener of the live output `reference` names, and the content it
    /// takes; nil when no registered output covers it.
    public func output(for reference: CSMediaUrn) -> (opener: LiveOutputOpener, contentUrn: String)? {
        lock.lock()
        defer { lock.unlock() }
        return outputs.first { reference.conforms(to: $0.pattern) }.map { ($0.opener, $0.contentUrn) }
    }

    fileprivate func find(_ reference: CSMediaUrn) -> (any LiveFeedProvider)? {
        lock.lock()
        defer { lock.unlock() }
        // pattern.accepts(reference) == reference.conforms(to: pattern).
        return entries.first { reference.conforms(to: $0.pattern) }?.provider
    }

    /// The CONTENT urn the provider matching `reference` delivers, if a
    /// provider is registered for it — never for a device reference, which
    /// only the host opens. Used by main-input resolution: the content urn
    /// must conform to the consuming arg's declared urn.
    public func contentUrn(for reference: CSMediaUrn) -> String? {
        find(reference)?.contentUrn
    }

    /// Runtime-wide overrun total (rides heartbeat meta).
    public var overrunsTotal: UInt64 {
        overrunCounter.total
    }
}

// MARK: - Opening a feed

/// The consumer end of an open feed. Its deinit is the receiver-drop
/// signal the Rust reference gets from a dropped channel: when the
/// handler releases the `InputStream`, the tap closes and the provider
/// stops capturing.
private final class FeedReceiver {
    let delivery: Delivery
    private let shared: FeedShared

    init(delivery: Delivery, shared: FeedShared) {
        self.delivery = delivery
        self.shared = shared
    }

    deinit {
        // Consumer gone: refuse further delivery and close the tap so the
        // provider stops capturing.
        delivery.finish()
        shared.discard()
    }
}

/// Everything `openFeed` returns to the demux: the item iterator the
/// `InputStream` consumes, the stream-level meta for STREAM_START, and the
/// handle the runtime registers for stop.
public struct OpenedFeed {
    public let items: AnyIterator<Result<(CBOR, StreamMeta?), StreamError>>
    public let streamMeta: StreamMeta?
    public let handle: LiveFeedHandle
}

/// What a live feed delivered: the run's record of the source it was (13.2
/// §Reference Media). The runtime that opened the feed reports it to the host
/// before the request's terminal, as an `info` LOG whose meta carries it under
/// `LiveFeedTally.metaKey`; the host records it on the run's source.
public struct LiveFeedTally: Equatable {
    /// The LOG meta key the tally rides under.
    public static let metaKey = "live_feed"

    /// The reference the feed was opened for.
    public let referenceUrn: String
    /// The device the feed's stream meta names, when its provider names one.
    public let device: String?
    /// Items handed to the consumer.
    public let items: UInt64
    /// Their payload bytes.
    public let bytes: UInt64
    /// Items lost at the capture edge (12.5 §Overrun).
    public let overruns: UInt64

    public init(referenceUrn: String, device: String?, items: UInt64, bytes: UInt64, overruns: UInt64) {
        self.referenceUrn = referenceUrn
        self.device = device
        self.items = items
        self.bytes = bytes
        self.overruns = overruns
    }

    /// The tally as the value of `metaKey`.
    public var metaValue: CBOR {
        var entries: [CBOR: CBOR] = [
            .utf8String("reference"): .utf8String(referenceUrn),
            .utf8String("items"): .unsignedInt(items),
            .utf8String("bytes"): .unsignedInt(bytes),
            .utf8String("overruns"): .unsignedInt(overruns),
        ]
        if let device {
            entries[.utf8String("device")] = .utf8String(device)
        }
        return .map(entries)
    }

    /// The tally a LOG's meta carries, nil when it carries none. A
    /// `live_feed` entry that is not a whole tally is an error naming what is
    /// wrong with it.
    public static func from(meta: [String: CBOR]) throws -> LiveFeedTally? {
        guard let value = meta[metaKey] else { return nil }
        guard case .map(let entries) = value else {
            throw CartridgeRuntimeError.protocolError("LOG meta `\(metaKey)` is not a map: \(value)")
        }
        func count(_ name: String) throws -> UInt64 {
            guard case .unsignedInt(let n)? = entries[.utf8String(name)] else {
                throw CartridgeRuntimeError.protocolError(
                    "LOG meta `\(metaKey).\(name)` is not a count: \(String(describing: entries[.utf8String(name)]))"
                )
            }
            return n
        }
        guard case .utf8String(let reference)? = entries[.utf8String("reference")] else {
            throw CartridgeRuntimeError.protocolError(
                "LOG meta `\(metaKey).reference` is not text: \(String(describing: entries[.utf8String("reference")]))"
            )
        }
        var device: String? = nil
        if let named = entries[.utf8String("device")] {
            guard case .utf8String(let text) = named else {
                throw CartridgeRuntimeError.protocolError("LOG meta `\(metaKey).device` is not text: \(named)")
            }
            device = text
        }
        return LiveFeedTally(
            referenceUrn: reference,
            device: device,
            items: try count("items"),
            bytes: try count("bytes"),
            overruns: try count("overruns")
        )
    }

    /// The LOG that reports it on request `id`: level `info`, a message a
    /// person reads, and the tally in its meta.
    public func logFrame(id: MessageId) -> Frame {
        let from = device.map { " from '\($0)'" } ?? ""
        var frame = Frame.log(
            id: id,
            level: "info",
            attributionClass: .internal,
            message: "live feed \(referenceUrn) ended\(from): \(items) item(s), \(bytes) byte(s), \(overruns) lost to overrun"
        )
        frame.meta?[LiveFeedTally.metaKey] = metaValue
        return frame
    }
}

/// Resolve a live-feed reference of a cartridge's own family: find the
/// provider, open the feed, and bridge it → bounded delivery through the
/// ring + feeder thread. A device reference is refused: the host that runs
/// the plan opens it. (matches Rust `LiveFamilies::open`)
public func openFeed(
    providers: LiveFeedProviders,
    referenceUrn: String,
    selector: LiveFeedSelector
) throws -> OpenedFeed {
    let reference: CSMediaUrn
    do {
        reference = try CSMediaUrn.fromString(referenceUrn)
    } catch {
        throw CartridgeRuntimeError.handlerError(
            "live-feed reference URN '\(referenceUrn)' is not a valid media URN: \(error)"
        )
    }
    if isDeviceReference(reference) {
        throw CartridgeRuntimeError.handlerError(deviceFeedRefused(referenceUrn))
    }
    if providers.isOutput(reference) {
        throw CartridgeRuntimeError.handlerError(
            "live reference '\(referenceUrn)' is a live output: a run writes to it, and it is never opened as a source"
        )
    }
    guard let provider = providers.find(reference) else {
        throw CartridgeRuntimeError.handlerError(
            "live reference '\(referenceUrn)' is in no live family this cartridge registered"
        )
    }

    let ringCap = selector.paramUInt("ring").map { Int(max($0, 1)) } ?? DEFAULT_RING_CAP
    let delivery = Delivery(capacity: DELIVERY_QUEUE_CAP)
    let shared = FeedShared(
        ringCap: ringCap,
        policy: selector.onOverrun,
        runtimeOverruns: providers.overrunCounter,
        delivery: delivery
    )

    let sink = LiveFeedSink(shared: shared, maxItems: selector.stop.maxItems)
    let streamMeta = try provider.open(selector: selector, sink: sink)

    let receiver = FeedReceiver(delivery: delivery, shared: shared)

    // The feeder: ring → bounded delivery. Blocking pushes give the real
    // backpressure — when the op lags, the feeder blocks, the ring fills,
    // and the capture edge applies the overrun policy. A `durationMs` stop
    // condition is enforced here (uniformly across providers).
    let deadline = selector.stop.durationMs.map {
        Date().addingTimeInterval(TimeInterval($0) / 1000.0)
    }
    Thread.detachNewThread {
        var lastDeliveredPts: UInt64? = nil
        while true {
            switch shared.take(deadline: deadline) {
            case .done:
                // Done, or closed → the stream ends.
                delivery.finish()
                return
            case .failed(let message):
                // An overrun failure preempts remaining ring items: the
                // feed declared on_overrun=fail, so the loss IS the
                // outcome — surface it as the stream's terminal error.
                _ = delivery.push(.failure(.protocolError(message)))
                delivery.finish()
                return
            case .item(let item, let seq, let dropped):
                var meta: StreamMeta = [:]
                meta["seq"] = .unsignedInt(seq)
                meta["pts_us"] = .unsignedInt(item.ptsUs)
                meta["capture_ts_us"] = .unsignedInt(item.captureTsUs)
                if dropped > 0 {
                    let durationUs = lastDeliveredPts.map { item.ptsUs >= $0 ? item.ptsUs - $0 : 0 } ?? 0
                    meta["gap"] = .map([
                        .utf8String("dropped"): .unsignedInt(dropped),
                        .utf8String("duration_us"): .unsignedInt(durationUs),
                    ])
                }
                lastDeliveredPts = item.ptsUs
                let bytes = UInt64(item.payload.count)
                if !delivery.push(.success((.byteString(item.payload), meta))) {
                    // Consumer gone (the handler released the stream):
                    // close the tap so the provider stops capturing.
                    shared.discard()
                    return
                }
                shared.recordDelivered(bytes: bytes)
            }
        }
    }

    // The iterator holds the receiver: when the handler releases the
    // InputStream, `FeedReceiver.deinit` closes the tap.
    let items = AnyIterator<Result<(CBOR, StreamMeta?), StreamError>> {
        receiver.delivery.dequeue()
    }
    return OpenedFeed(items: items, streamMeta: streamMeta, handle: LiveFeedHandle(shared: shared))
}

// MARK: - Synthetic provider

/// The built-in deterministic feed (`media:live;synthetic`): a logical
/// clock emitting `items` payloads of `item_bytes` bytes every
/// `interval_ms` (params, all optional; defaults 10 × 32B × 10ms).
/// `pts_us` is the LOGICAL clock (i × interval), so tests are
/// deterministic; `capture_ts_us` is wall clock. `interval_ms = 0` emits
/// as fast as possible — with a small `ring` and a slow consumer this
/// exercises real overruns without hardware.
/// The content urn the synthetic feed delivers: opaque test frames.
public let MEDIA_FEED_FRAMES: String = "media:feed-frames"

public struct SyntheticFeedProvider: LiveFeedProvider {
    public init() {}

    public var name: String { "synthetic" }

    public var contentUrn: String { MEDIA_FEED_FRAMES }

    public func open(selector: LiveFeedSelector, sink: LiveFeedSink) throws -> StreamMeta? {
        let items = selector.paramUInt("items") ?? 10
        let intervalMs = selector.paramUInt("interval_ms") ?? 10
        let itemBytes = Int(max(selector.paramUInt("item_bytes") ?? 32, 1))

        Thread.detachNewThread {
            let start = UInt64(Date().timeIntervalSince1970 * 1_000_000)
            var i: UInt64 = 0
            while i < items {
                if sink.isClosed {
                    break
                }
                // Deterministic payload: the item index repeated.
                let payload = [UInt8](repeating: UInt8(i % 256), count: itemBytes)
                let pushed = sink.push(LiveFeedItem(
                    payload: payload,
                    ptsUs: i * intervalMs * 1000,
                    captureTsUs: start + i * intervalMs * 1000
                ))
                if !pushed {
                    break
                }
                if intervalMs > 0 {
                    Thread.sleep(forTimeInterval: TimeInterval(intervalMs) / 1000.0)
                }
                i += 1
            }
            sink.finish()
        }

        return [
            "feed": .utf8String("synthetic"),
            "interval_ms": .unsignedInt(intervalMs),
        ]
    }
}

// MARK: - Runtime-side resolution

/// Runtime-side context for LIVE-FEED reference resolution (13.2 §Reference
/// Media, live family) — the live sibling of the file-path transport
/// resolution. An incoming stream whose media URN carries the `live` marker
/// is a reference: the demux accumulates its selector value, opens the feed
/// through the registered providers, and delivers an UNBOUNDED SEQUENCE
/// `InputStream` labeled with the arg's stdin content URN. Opened feeds
/// register their handles so a stop (non-force Cancel on a feed-bearing
/// request) can close the tap and let the run drain (15.2 §Runs Stop).
internal final class LiveFeedContext: @unchecked Sendable {
    /// The CANONICAL rendering of this request's cap URN, so the manifest
    /// lookup compares canonical-to-canonical, independent of the caller's
    /// surface spelling (tag order, quoting).
    private let capUrn: String
    private let manifest: Manifest
    private let providers: LiveFeedProviders
    /// This request's open feed handles, shared with the runtime's per-rid
    /// registry (the stop path closes through the same object).
    private let handles: LiveFeedHandles

    /// Build the context for one request. The cap URN is stored CANONICAL so
    /// the manifest lookup compares canonical-to-canonical, independent of
    /// the caller's surface spelling (tag order, quoting).
    init(
        capUrn: String,
        manifest: Manifest,
        providers: LiveFeedProviders,
        handles: LiveFeedHandles
    ) throws {
        let parsedCap: CSCapUrn
        do {
            parsedCap = try CSCapUrn.fromString(capUrn)
        } catch {
            throw CartridgeRuntimeError.handlerError(
                "live-feed context: cap URN '\(capUrn)' does not parse: \(error)"
            )
        }
        self.capUrn = parsedCap.toString()
        self.manifest = manifest
        self.providers = providers
        self.handles = handles
    }

    /// Whether an incoming stream's media URN is a live-feed reference —
    /// delegated to the canonical family predicate `CSMediaUrnIsLiveFeed`.
    /// The URN arrives off the wire, so it is parse-guarded first: an
    /// unparseable URN is simply not a live reference (the demux's own
    /// validation rejects it downstream), never a raised exception.
    /// A live output's reference is its selector record, which the
    /// output's opener cap is given as an argument (13.2 §Live outputs): it
    /// is no reference opened as a source.
    func isLiveFeed(_ mediaUrn: String) -> Bool {
        guard let parsed = try? CSMediaUrn.fromString(mediaUrn) else { return false }
        return CSMediaUrnIsLiveFeed(parsed.toString()) && !providers.isOutput(parsed)
    }

    /// The cap's arg declaring this reference — matched by the encapsulated
    /// URN-equivalence predicate, never by string compare.
    private func findArg(_ incoming: CSMediaUrn) -> CapArg? {
        // Canonical-to-canonical: the manifest's declared spelling and the
        // dispatched cap URN may differ in tag order or quoting and still be
        // the same cap.
        guard let capDef = manifest.allCaps().first(where: { candidate in
            guard let parsed = try? CSCapUrn.fromString(candidate.urn) else { return false }
            return parsed.toString() == capUrn
        }) else { return nil }
        return capDef.args.first { arg in
            guard let argUrn = try? CSMediaUrn.fromString(arg.mediaUrn) else { return false }
            return argUrn.isEquivalent(to: incoming)
        }
    }

    /// The cap's MAIN INPUT arg (the stdin-sourced arg carrying `in=`, via
    /// the encapsulated `CapArg.isMainInput` predicate) — the arg a
    /// transport-blind cap consumes a live feed's CONTENT through.
    private func findMainInputArg() -> CapArg? {
        guard let capDef = manifest.allCaps().first(where: { candidate in
            guard let parsed = try? CSCapUrn.fromString(candidate.urn) else { return false }
            return parsed.toString() == capUrn
        }) else { return nil }
        guard let parsedCap = try? CSCapUrn.fromString(capUrn),
              let inSpec = try? CSMediaUrn.fromString(parsedCap.getInSpec()) else { return nil }
        return capDef.args.first { $0.isMainInput(inSpec: inSpec) }
    }

    /// Resolve the live reference into an open feed and the InputStream
    /// delivering it, by one of two arg matches (13.2 §Reference Media):
    /// an EXPLICIT reference arg (urn equivalent to the reference; content
    /// label = its stdin urn), else the cap's MAIN INPUT — the registered
    /// provider's `contentUrn` must conform to it, and labels the
    /// delivered stream. Hard errors on: no matching arg, no stdin source,
    /// `isSequence=false`, non-conforming provider content, an unparseable
    /// selector, or a provider failure; and first on a device reference,
    /// which the host that runs the plan opens, never a cartridge. (matches
    /// Rust `LiveFeedContext::resolve`)
    func resolve(streamId: String, referenceUrn: String, selectorBytes: Data) throws -> InputStream {
        guard let incoming = try? CSMediaUrn.fromString(referenceUrn) else {
            throw StreamError.protocolError("invalid live-feed reference URN: \(referenceUrn)")
        }
        if isDeviceReference(incoming) {
            throw StreamError.protocolError(deviceFeedRefused(referenceUrn))
        }
        let arg: CapArg
        let contentUrn: String
        if let explicit = findArg(incoming) {
            var stdinUrn: String? = nil
            for source in explicit.sources {
                if case .stdin(let target) = source {
                    stdinUrn = target
                    break
                }
            }
            guard let stdinUrn = stdinUrn else {
                throw StreamError.protocolError(
                    "live-feed arg '\(explicit.mediaUrn)' on cap '\(capUrn)' declares no stdin source — a live "
                    + "reference must resolve to piped content (13.2 §Reference Media)"
                )
            }
            arg = explicit
            contentUrn = stdinUrn
        } else {
            guard let main = findMainInputArg() else {
                throw StreamError.protocolError(
                    "cap '\(capUrn)' declares no arg matching live-feed reference '\(referenceUrn)' "
                    + "and no stdin-sourced main input to resolve it against"
                )
            }
            guard let providerContent = providers.contentUrn(for: incoming) else {
                throw StreamError.protocolError(
                    "live reference '\(referenceUrn)' is in no live family this cartridge registered "
                    + "(13.2 §Reference Media)"
                )
            }
            guard let content = try? CSMediaUrn.fromString(providerContent) else {
                throw StreamError.protocolError(
                    "provider for '\(referenceUrn)' declares an invalid content urn '\(providerContent)'"
                )
            }
            guard let mainUrn = try? CSMediaUrn.fromString(main.mediaUrn) else {
                throw StreamError.protocolError(
                    "main input urn '\(main.mediaUrn)' on cap '\(capUrn)' is not a valid media URN"
                )
            }
            // What a provider delivers is what its items are: a complete thing,
            // read with `satisfies`.
            guard content.satisfies(mainUrn) else {
                throw StreamError.protocolError(
                    "live-feed reference '\(referenceUrn)' delivers '\(providerContent)' which does not "
                    + "fit cap '\(capUrn)' main input '\(main.mediaUrn)' — this machine cannot "
                    + "consume that feed"
                )
            }
            arg = main
            contentUrn = providerContent
        }
        if !arg.isSequence {
            throw StreamError.protocolError(
                "live-feed arg '\(arg.mediaUrn)' on cap '\(capUrn)' must declare is_sequence=true — a live "
                + "feed is an unbounded SEQUENCE of items"
            )
        }
        let selector: LiveFeedSelector
        do {
            selector = try LiveFeedSelector.parse(selectorBytes)
        } catch {
            throw StreamError.protocolError("\(error.localizedDescription)")
        }
        let opened: OpenedFeed
        do {
            opened = try openFeed(providers: providers, referenceUrn: referenceUrn, selector: selector)
        } catch {
            throw StreamError.protocolError("\(error.localizedDescription)")
        }
        opened.handle.bind(streamId: streamId)
        opened.handle.bind(referenceUrn: referenceUrn, streamMeta: opened.streamMeta)
        handles.add(opened.handle)
        // A sequence input that streams is fed the feed live. One that does
        // not reads the feed whole (decision 23): its items are spooled as
        // they arrive, and given as one bounded sequence once the feed ends —
        // by its stop condition, its source's end, or a close.
        if arg.streaming {
            return InputStream(
                mediaUrn: contentUrn,
                streamMeta: opened.streamMeta,
                rx: opened.items,
                unbounded: true,
                grants: nil
            )
        }
        return InputStream(
            mediaUrn: contentUrn,
            streamMeta: opened.streamMeta,
            rx: spoolFeedWhole(opened.items, referenceUrn: referenceUrn),
            unbounded: false,
            grants: nil
        )
    }
}

/// The items of live feed `feed`, given whole once it has ended: each item is
/// written to a spool file as it arrives, never held in memory (L16), and when
/// the feed ends they are delivered in order, as one bounded sequence, and the
/// file removed. A feed that fails delivers its failure, and none of its items.
func spoolFeedWhole(
    _ feed: AnyIterator<Result<(CBOR, StreamMeta?), StreamError>>,
    referenceUrn: String
) -> AnyIterator<Result<(CBOR, StreamMeta?), StreamError>> {
    let whole = BlockingQueue<Result<(CBOR, StreamMeta?), StreamError>>(capacity: DELIVERY_QUEUE_CAP)
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("capdag-live-spool-\(UUID().uuidString)")
    Thread.detachNewThread {
        defer { try? FileManager.default.removeItem(at: path) }
        let failed = { (what: String) -> StreamError in
            .protocolError("the live feed '\(referenceUrn)', read whole, could not be spooled to '\(path.path)': \(what)")
        }
        let end = { (failure: StreamError?) in
            if let failure { whole.push(.failure(failure)) }
            whole.finish()
        }
        guard FileManager.default.createFile(atPath: path.path, contents: nil),
              let writer = FileHandle(forWritingAtPath: path.path) else {
            return end(failed("the spool file could not be created"))
        }
        var count = 0
        do {
            while let item = feed.next() {
                switch item {
                case .failure(let failure):
                    try? writer.close()
                    return end(failure)
                case .success(let (value, meta)):
                    let metaValue: CBOR = meta.map { entries in
                        CBOR.map(Dictionary(uniqueKeysWithValues: entries.map { (CBOR.utf8String($0.key), $0.value) }))
                    } ?? .null
                    let bytes = CBOR.array([value, metaValue]).encode()
                    var length = UInt32(bytes.count).bigEndian
                    try writer.write(contentsOf: Data(bytes: &length, count: 4))
                    try writer.write(contentsOf: Data(bytes))
                    count += 1
                }
            }
            try writer.close()
        } catch {
            try? writer.close()
            return end(failed("\(error)"))
        }
        guard let reader = FileHandle(forReadingAtPath: path.path) else {
            return end(failed("the spool file could not be read"))
        }
        defer { try? reader.close() }
        for _ in 0..<count {
            do {
                guard let header = try reader.read(upToCount: 4), header.count == 4 else {
                    return end(failed("the spool file ends before its items do"))
                }
                let length = header.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                guard let body = try reader.read(upToCount: Int(length)), body.count == Int(length),
                      let entry = try CBOR.decode([UInt8](body)),
                      case .array(let parts) = entry, parts.count == 2 else {
                    return end(failed("a spooled item is no [value, meta] pair"))
                }
                let meta: StreamMeta?
                switch parts[1] {
                case .null:
                    meta = nil
                case .map(let entries):
                    var decoded: StreamMeta = [:]
                    for (key, value) in entries {
                        guard case .utf8String(let name) = key else {
                            return end(failed("a spooled meta key is \(key), not text"))
                        }
                        decoded[name] = value
                    }
                    meta = decoded
                default:
                    return end(failed("a spooled meta is \(parts[1]), not a map"))
                }
                // A consumer that released the stream wants nothing more.
                if !whole.push(.success((parts[0], meta))) { return }
            } catch {
                return end(failed("\(error)"))
            }
        }
        end(nil)
    }
    return AnyIterator { whole.dequeue() }
}
