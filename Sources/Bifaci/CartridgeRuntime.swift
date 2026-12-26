//
//  CartridgeRuntime.swift
//  Bifaci
//
//  Cartridge-side runtime for CBOR-based cartridge communication.
//
//  This is the ONLY supported way for a cartridge to communicate with the host.
//  Swift cartridges use this runtime to:
//  1. Perform HELLO handshake with the host
//  2. Register handlers for caps they provide
//  3. Process incoming REQ frames
//  4. Send CHUNK/END/ERR responses
//  5. Respond to HEARTBEAT for health monitoring
//  6. Invoke caps on the host via PeerInvoker (bidirectional communication)
//
//  Usage:
//  ```swift
//  let runtime = CartridgeRuntime(manifest: manifestData)
//  runtime.register(capUrn: "cap:my-op") { payload, emitter, peer in
//      emitter.emitStatus(operation: "processing", details: "Working...")
//      // Optionally invoke host caps via peer.invoke()
//      emitter.emit(chunk: someData)
//      return finalResult
//  }
//  try runtime.run()  // Blocks until stdin closes
//  ```

import Foundation
import os
import CapDAG
import TaggedUrn
@preconcurrency import SwiftCBOR
import Glob
import Ops

/// OSLog handle for cartridge-runtime diagnostic events. Visible to
/// `log stream --subsystem com.machinefabric.bifaci --category
/// CartridgeRuntime`, and to mfmon's predicate (which already covers
/// the bifaci subsystem).
private let cartridgeRuntimeLog = OSLog(
    subsystem: "com.machinefabric.bifaci",
    category: "CartridgeRuntime"
)

// MARK: - Error Types

/// Errors specific to CartridgeRuntime operations
public enum CartridgeRuntimeError: Error, LocalizedError, @unchecked Sendable {
    case handshakeFailed(String)
    case noHandler(String)
    case handlerError(String)
    case deserializationError(String)
    case serializationError(String)
    case ioError(String)
    case protocolError(String)
    case peerRequestError(String)
    case peerResponseError(String)
    case cliError(String)
    case missingArgument(String)
    case unknownSubcommand(String)
    case manifestError(String)
    case capUrnError(String)
    /// A handler asked for an output the cap it serves does not declare
    /// (`CborRequest.output(for:)`). A defect in the cartridge: the definition
    /// and the handler disagree about what the cap produces.
    case unknownOutput(capUrn: String, output: String)

    public var errorDescription: String? {
        switch self {
        case .handshakeFailed(let msg): return "Handshake failed: \(msg)"
        case .noHandler(let cap): return "No handler registered for cap: \(cap)"
        case .handlerError(let msg): return "Handler error: \(msg)"
        case .deserializationError(let msg): return "Deserialization error: \(msg)"
        case .serializationError(let msg): return "Serialization error: \(msg)"
        case .ioError(let msg): return "I/O error: \(msg)"
        case .protocolError(let msg): return "Protocol error: \(msg)"
        case .peerRequestError(let msg): return "Peer request error: \(msg)"
        case .peerResponseError(let msg): return "Peer response error: \(msg)"
        case .cliError(let msg): return "CLI error: \(msg)"
        case .missingArgument(let arg): return "Missing required argument: \(arg)"
        case .unknownSubcommand(let cmd): return "Unknown subcommand: \(cmd)"
        case .manifestError(let msg): return "Manifest error: \(msg)"
        case .capUrnError(let msg): return "Cap URN error: \(msg)"
        case .unknownOutput(let capUrn, let output): return "Cap '\(capUrn)' declares no output '\(output)'"
        }
    }
}

// MARK: - Stream Abstractions
// Stream abstractions hide the frame protocol from handlers.
// Handlers work with streams of CBOR values, not raw frames.

/// Errors that can occur during stream operations.
public enum StreamError: Error {
    /// The peer's ERR frame, kept STRUCTURAL: its machine-readable code, the
    /// failure class the peer's frame declared (docs/failure-taxonomy.md),
    /// its message — never folded into prose — and the media URN of the
    /// argument the peer's frame attributed the failure to (nil when the
    /// frame carried no attribution), and its hint (nil when it gave none).
    /// A handler that cannot go on without the peer's answer throws this
    /// error as it came, so its own ERR is the peer's.
    case remoteError(code: String, attributionClass: AttributionClass, message: String, argUrn: String?, hint: String?)
    case closed
    case decode(String)
    case io(String)
    case protocolError(String)
    /// Frames stopped before their END: a request's input, finished by the
    /// runtime because the request was cancelled or the connection ended, or
    /// a peer's response, cut short the same way. Every stream still open
    /// errors with this — a stream cut short never looks like one that
    /// finished, so a handler cannot answer with whatever part had arrived.
    case abandoned
}

/// Allows sending frames directly through the output channel.
/// Internal to the runtime — handlers never see this.
protocol FrameSender: Sendable {
    func send(_ frame: Frame) throws
}

/// Emits CREDIT grants for one input stream as the handler consumes it (L10).
/// Grants are batched: one CREDIT once half the window has been consumed, at
/// least 1. When a grant is due, and for how much, is the proved model's
/// decision (`CreditWindow`).
final class InputGrantEmitter: @unchecked Sendable {
    private let sender: any FrameSender
    private let rid: MessageId
    private let xid: MessageId?
    /// The stream these grants credit, by name.
    private let streamId: String
    /// Which side's stream these grants credit (routing discriminator, L11):
    /// `.request` for handler-input consumption, `.response` for peer-response
    /// consumption.
    private let direction: CreditDirection
    /// Shared with the demux's violation accounting: granting extends the
    /// window the demux checks arriving chunks against.
    private let window: CreditWindow

    init(sender: any FrameSender, rid: MessageId, xid: MessageId?, streamId: String, direction: CreditDirection, window: CreditWindow) {
        self.sender = sender
        self.rid = rid
        self.xid = xid
        self.streamId = streamId
        self.direction = direction
        self.window = window
    }

    /// Record one consumed chunk; emit a batched CREDIT grant when due.
    func consumed() {
        send(window.consumed())
    }

    /// Record a chunk that only continues an item, and grant it back at once.
    /// Immediate granting is load-bearing: the demux only runs when frames
    /// arrive, so a batched (held) grant while the producer is stalled on
    /// exactly that credit would deadlock the stream mid-item (L10 has no
    /// other flush point inside the demux).
    func continued() {
        send(window.continued())
    }

    /// Emit any pending (sub-batch) grant immediately.
    ///
    /// Deadlock-freedom rule (L10): a receiver MUST flush pending grants
    /// before blocking on an empty input. Batching is a latency optimization
    /// negotiated per link — the sender's window may come from a DIFFERENT
    /// link's negotiation, so a sender can legally stall below this
    /// receiver's batch threshold. Flushing at the block point guarantees
    /// progress under any window/batch mismatch.
    func flush() {
        send(window.flush())
    }

    private func send(_ n: UInt64) {
        guard n > 0 else { return }
        var frame = Frame.credit(targetRid: rid, streamId: streamId, credits: n, direction: direction)
        frame.routingId = xid
        // A failed grant send means the runtime is shutting down; the
        // sender-side gate will be closed by the terminal path (counted
        // at the ChannelFrameSender).
        try? sender.send(frame)
    }
}

/// Everything the demux needs to credit a request's input streams:
/// grant plumbing for the handler side and per-stream violation windows.
struct InputCreditContext {
    let sender: any FrameSender
    let rid: MessageId
    let xid: MessageId?
    let initialCredit: UInt64
}

/// Stream/item metadata carried on STREAM_START (whole-stream) and CHUNK
/// (per-item) frames — the wire shape mirrors the reference's
/// `StreamMeta = BTreeMap<String, Value>`.
public typealias StreamMeta = [String: CBOR]

/// A single input stream — yields decoded CBOR values with optional per-item
/// metadata from CHUNK frames.
/// Handler never sees Frame, STREAM_START, STREAM_END, checksum, seq, or index.
///
/// Metadata semantics depend on mode (mirrors the reference `InputStream`):
/// - Non-sequence: `streamMeta` carries the STREAM_START metadata (whole-stream).
/// - Sequence: iteration delivers per-item metadata from CHUNK frames (an
///   item's FIRST fragment carries it).
///
/// Streams are delivered INCREMENTALLY (L16): items arrive from
/// a live channel as the producer emits them — never buffered to completion.
/// Consumption replenishes the sender's flow-control window (L10) — a slow
/// handler naturally throttles the producer.
public final class InputStream: Sequence, @unchecked Sendable {
    private let _mediaUrn: String
    private let _streamMeta: StreamMeta?
    private let rx: UnsafeTransfer<AnyIterator<Result<(CBOR, StreamMeta?), StreamError>>>
    /// Whether the sender declared this stream unbounded (no length promise).
    /// Buffering collectors refuse unbounded streams (L16).
    private let _unbounded: Bool
    /// Grant emitter: consuming chunks replenishes the sender's window (L10).
    /// nil = uncredited context (in-process host, CLI mode, tests).
    private let grants: InputGrantEmitter?

    init(
        mediaUrn: String,
        streamMeta: StreamMeta? = nil,
        rx: AnyIterator<Result<(CBOR, StreamMeta?), StreamError>>,
        unbounded: Bool = false,
        grants: InputGrantEmitter? = nil
    ) {
        self._mediaUrn = mediaUrn
        self._streamMeta = streamMeta
        self.rx = UnsafeTransfer(rx)
        self._unbounded = unbounded
        self.grants = grants
    }

    /// Media URN of this stream (from STREAM_START).
    public var mediaUrn: String {
        _mediaUrn
    }

    /// Stream-level metadata from STREAM_START (non-sequence mode).
    public var streamMeta: StreamMeta? {
        _streamMeta
    }

    /// Whether the sender declared this stream unbounded — no length promise;
    /// consume incrementally via iteration, never with the `collect*`
    /// buffering helpers (L16).
    public var isUnbounded: Bool {
        _unbounded
    }

    /// Refuse buffering on unbounded streams (L16) — buffering an unbounded
    /// stream is unbounded memory; the failure must be explicit, not an OOM.
    private func checkBounded(_ method: String) throws {
        if _unbounded {
            throw StreamError.protocolError(
                "\(method) refused: stream is unbounded (no length promise) — consume incrementally (L16)"
            )
        }
    }

    /// Collect each item separately with its per-item metadata.
    /// For sequence streams (is_sequence=true), each delivered value is one item.
    /// Returns an array of (raw_bytes, optional_per_item_meta), CBOR-unwrapped.
    ///
    /// Fails hard on streams declared unbounded (L16).
    public func collectItems() throws -> [(bytes: Data, meta: StreamMeta?)] {
        try checkBounded("collectItems")
        var items: [(bytes: Data, meta: StreamMeta?)] = []
        for itemResult in self {
            let (item, meta) = try itemResult.get()
            switch item {
            case .byteString(let bytes):
                items.append((bytes: Data(bytes), meta: meta))
            case .utf8String(let str):
                items.append((bytes: str.data(using: .utf8) ?? Data(), meta: meta))
            default:
                let encoded = Data(item.encode())
                items.append((bytes: encoded, meta: meta))
            }
        }
        return items
    }

    /// Collect all chunks into a single byte vector (scalar path).
    /// Extracts inner bytes from .byteString/.utf8String and concatenates.
    /// Use this for scalar (non-list) streams.
    ///
    /// Fails hard on streams declared unbounded (L16) — there is no finite
    /// buffer for a stream with no length promise.
    public func collectBytes() throws -> Data {
        try checkBounded("collectBytes")
        var result = Data()
        for itemResult in self {
            let (item, _) = try itemResult.get()
            switch item {
            case .byteString(let bytes):
                result.append(contentsOf: bytes)
            case .utf8String(let str):
                result.append(str.data(using: .utf8) ?? Data())
            default:
                // For non-byte types, CBOR-encode them
                let encoded = Data(item.encode())
                result.append(encoded)
            }
        }
        return result
    }

    /// Collect all chunks as a raw CBOR sequence (list path).
    ///
    /// Each chunk's CBOR-encoded payload is appended as-is — the result is an
    /// RFC 8742 CBOR sequence where each self-delimiting CBOR value is one list
    /// item. Use `splitCborSequence()` to iterate the items.
    ///
    /// Use this for list-tagged streams (where `CSMediaUrnIsList(mediaUrn)` is true).
    ///
    /// Fails hard on streams declared unbounded (L16).
    public func collectCborSequence() throws -> Data {
        try checkBounded("collectCborSequence")
        var result = Data()
        for itemResult in self {
            let (item, _) = try itemResult.get()
            // Re-encode the CBOR value — this preserves the self-delimiting structure
            let encoded = Data(item.encode())
            result.append(encoded)
        }
        return result
    }

    /// Collect a single CBOR value (expects exactly one chunk).
    /// Per-item metadata is discarded.
    ///
    /// Fails hard on streams declared unbounded (L16).
    public func collectValue() throws -> CBOR {
        try checkBounded("collectValue")
        guard let first = makeIterator().next() else {
            throw StreamError.closed
        }
        return try first.get().0
    }

    public func makeIterator() -> AnyIterator<Result<(CBOR, StreamMeta?), StreamError>> {
        let base = rx.value
        let grants = self.grants
        return AnyIterator {
            let item = base.next()
            // Consumption replenishes the sender's window (L10): a slow
            // handler naturally throttles the producer.
            if case .some(.success) = item {
                grants?.consumed()
            }
            return item
        }
    }
}

/// A single item from a peer response — either decoded data or a LOG frame.
///
/// `PeerResponse.recv()` yields these interleaved in arrival order. Handlers
/// match on each variant to decide how to react (e.g., forward progress, accumulate data).
public enum PeerResponseItem {
    /// A decoded CBOR data chunk of the peer's MAIN output, with optional
    /// per-chunk metadata (mirrors the reference's `Data(Result, Option<StreamMeta>)`).
    case data(Result<CBOR, StreamError>, StreamMeta?)
    /// A decoded CBOR data chunk of another output the peer's cap declares,
    /// tagged with that output's media URN as its stream named it. A caller
    /// that wants only the cap's answer ignores these.
    case output(output: String, item: Result<CBOR, StreamError>, meta: StreamMeta?)
    /// A LOG frame from the peer (progress, status messages, etc.).
    case log(Frame)
}

/// Response from a peer call — yields both data items and LOG frames from a single collection.
///
/// The handler drains this with `recv()` and reacts to each `PeerResponseItem` as it arrives.
/// Collection helpers reject LOG frames so source diagnostics cannot be
/// silently discarded. Callers that accept diagnostics must drain `recv()`.
public final class PeerResponse: @unchecked Sendable {
    /// Each item with the grants of the stream it came on (L10/L14). nil for a
    /// LOG item and in an uncredited context (in-process host, synthetic test
    /// responses).
    private let items: UnsafeTransfer<AnyIterator<(PeerResponseItem, InputGrantEmitter?)>>

    init(items: AnyIterator<(PeerResponseItem, InputGrantEmitter?)>) {
        self.items = UnsafeTransfer(items)
    }

    /// A response made of `items`, none of them credited.
    convenience init(uncredited items: AnyIterator<PeerResponseItem>) {
        self.init(items: AnyIterator { items.next().map { ($0, nil) } })
    }

    /// Receive the next item (data or LOG) from the peer response.
    /// Returns nil when the response ends.
    ///
    /// Consumption replenishes the responding peer's output windows — a slow
    /// consumer naturally throttles the producer (L10).
    public func recv() -> PeerResponseItem? {
        guard let (item, grants) = items.value.next() else { return nil }
        // An item of any output was consumed from its stream: that stream's
        // window is what is replenished.
        switch item {
        case .data(.success, _), .output(_, .success, _):
            grants?.consumed()
        default:
            break
        }
        return item
    }

    /// Collect finite peer data while preserving every peer side-channel frame.
    ///
    /// `collectBytes` REJECTS a peer LOG because silently discarding a callee's
    /// diagnostics loses the only record of what the callee said. This is the
    /// method its error message points at: progress is mapped into the caller's
    /// declared range so a nested cap advances the caller's bar proportionally
    /// rather than resetting it, and non-progress LOGs keep the SOURCE's class
    /// and argument attribution — a diagnostic is never re-classified as it
    /// passes through a caller (docs/failure-taxonomy.md).
    ///
    /// Mirrors the reference `PeerResponse::collect_bytes_forwarding`.
    public func collectBytesForwarding(
        output: OutputStream,
        progressBase: Float,
        progressWeight: Float
    ) throws -> Data {
        var result = Data()
        while let item = recv() {
            switch item {
            case .data(let dataResult, _):
                let value = try dataResult.get()
                switch value {
                case .byteString(let bytes):
                    result.append(contentsOf: bytes)
                case .utf8String(let str):
                    result.append(str.data(using: .utf8) ?? Data())
                default:
                    result.append(Data(value.encode()))
                }
            case .output(_, let item, _):
                // Another output of the peer's cap: not what this caller asked
                // for — but what went wrong on it went wrong in the response.
                _ = try item.get()
            case .log(let frame):
                let record: LogRecord
                do {
                    record = try frame.logRecord()
                } catch FrameError.protocolError(let detail) {
                    throw StreamError.protocolError("the peer sent \(detail)")
                }
                switch record {
                case .progress(let progress, let message):
                    // logRecord holds the value within [0, 1].
                    try output.progress(progressBase + progress * progressWeight, message: message)
                case .diagnostic(let level, let message, let attributionClass, let argUrn):
                    output.log(
                        level: level,
                        attributionClass: attributionClass,
                        message: message,
                        argUrn: argUrn
                    )
                }
            }
        }
        return result
    }

    /// Collect all data chunks into a single byte vector, rejecting unhandled
    /// LOG frames.
    public func collectBytes() throws -> Data {
        var result = Data()
        while let item = recv() {
            switch item {
            case .data(let dataResult, _):
                let value = try dataResult.get()
                switch value {
                case .byteString(let bytes):
                    result.append(contentsOf: bytes)
                case .utf8String(let str):
                    result.append(str.data(using: .utf8) ?? Data())
                default:
                    let encoded = Data(value.encode())
                    result.append(encoded)
                }
            case .output(_, let item, _):
                _ = try item.get()
            case .log:
                throw StreamError.protocolError(
                    "peer response emitted a LOG frame; collect with explicit diagnostic forwarding"
                        + " — use collectBytesForwarding(output:progressBase:progressWeight:)"
                )
            }
        }
        return result
    }

    /// Require exactly one data value and no LOG frames in the response.
    public func collectValue() throws -> CBOR {
        var value: CBOR?
        while let item = recv() {
            switch item {
            case .data(let dataResult, _):
                if value != nil {
                    throw StreamError.protocolError("peer response contained more than one value")
                }
                value = try dataResult.get()
            case .output(_, let item, _):
                _ = try item.get()
            case .log:
                // No `collectValueForwarding` exists (nor does the reference have
                // one): a caller that wants the peer's diagnostics drains the
                // response with `recv()` and forwards each `.log` itself.
                throw StreamError.protocolError(
                    "peer response emitted a LOG frame; collect with explicit diagnostic forwarding"
                )
            }
        }
        guard let value else { throw StreamError.closed }
        return value
    }
}

/// The bundle of all input arg streams for one request.
/// Yields InputStream objects as STREAM_START frames arrive from the wire.
/// Returns nil after END frame (all args delivered).
public final class InputPackage: Sequence, @unchecked Sendable {
    private let rx: UnsafeTransfer<AnyIterator<Result<InputStream, StreamError>>>

    init(rx: AnyIterator<Result<InputStream, StreamError>>) {
        self.rx = UnsafeTransfer(rx)
    }

    /// Get the next input stream. Returns nil when all streams delivered (after END).
    public func nextStream() -> Result<InputStream, StreamError>? {
        rx.value.next()
    }

    /// Collect all streams' bytes into a single Data.
    public func collectAllBytes() throws -> Data {
        var all = Data()
        for streamResult in self {
            let stream = try streamResult.get()
            all.append(try stream.collectBytes())
        }
        return all
    }

    /// Collect each stream individually into an array of (mediaUrn, bytes) pairs.
    /// Each stream's bytes are accumulated separately — NOT concatenated.
    /// `meta` is the STREAM_START (whole-stream) metadata, mirroring the
    /// reference's `collect_streams`.
    public func collectStreams() throws -> [(mediaUrn: String, bytes: Data, meta: StreamMeta?)] {
        var result: [(mediaUrn: String, bytes: Data, meta: StreamMeta?)] = []
        for streamResult in self {
            let stream = try streamResult.get()
            let urn = stream.mediaUrn
            let meta = stream.streamMeta
            let bytes = try stream.collectBytes()
            result.append((mediaUrn: urn, bytes: bytes, meta: meta))
        }
        return result
    }

    public func makeIterator() -> AnyIterator<Result<InputStream, StreamError>> {
        rx.value
    }
}

/// Find a stream's bytes by exact URN equivalence (order-independent tag matching).
/// Uses CSMediaUrn.isEquivalentTo — matches only if both URNs have the exact same tag set.
///
/// Use this when the cap-arg URN you are matching is a single canonical
/// constant (`MEDIA_LLM_GENERATION_REQUEST`, `CSMediaModelSpecMlxLlm`,
/// etc.) and the planner emits exactly that URN on the stream.
///
/// For cap-args declared in TOML with rich dim profiles (e.g.
/// `media:max-tokens;inference;limit;user;task;numeric` —
/// richer than the bare `media:max-tokens;numeric` shape the
/// handler thinks about), use `findStreamConforming` instead. Equality
/// matching against the bare form silently misses the rich form, and
/// any conforming-but-unmatched stream then falls through to a
/// downstream `media:enc=utf8` catch-all and overwrites the prompt
/// body — that's the gibberish-output bug.
public func findStream(_ streams: [(mediaUrn: String, bytes: Data, meta: StreamMeta?)], mediaUrn: String) -> Data? {
    guard let target = try? CSMediaUrn.fromString(mediaUrn) else { return nil }
    for (urnStr, bytes, _) in streams {
        guard let urn = try? CSMediaUrn.fromString(urnStr) else { continue }
        if target.isEquivalent(to: urn) {
            return bytes
        }
    }
    return nil
}

/// Like findStream but returns a UTF-8 string.
public func findStreamStr(_ streams: [(mediaUrn: String, bytes: Data, meta: StreamMeta?)], mediaUrn: String) -> String? {
    guard let data = findStream(streams, mediaUrn: mediaUrn) else { return nil }
    return String(data: data, encoding: .utf8)
}

/// Find the stream-level metadata (from STREAM_START) for a stream by exact
/// URN equivalence. Mirrors the reference's `find_stream_meta`.
public func findStreamMeta(_ streams: [(mediaUrn: String, bytes: Data, meta: StreamMeta?)], mediaUrn: String) -> StreamMeta? {
    guard let target = try? CSMediaUrn.fromString(mediaUrn) else { return nil }
    for (urnStr, _, meta) in streams {
        guard let urn = try? CSMediaUrn.fromString(urnStr) else { continue }
        if target.isEquivalent(to: urn) {
            return meta
        }
    }
    return nil
}

/// Find a stream whose URN *conforms to* the given pattern. The
/// pattern is the broad form the handler knows about (e.g.
/// `media:max-tokens;numeric`); any stream URN with at
/// least those tags (more tags = more specific) matches. This is
/// the right matcher for cap-args whose TOML URN is a refinement
/// of the bare handler form — see `findStream` for the equality
/// case and the rationale.
public func findStreamConforming(_ streams: [(mediaUrn: String, bytes: Data, meta: StreamMeta?)], pattern: String) -> Data? {
    guard let target = try? CSMediaUrn.fromString(pattern) else { return nil }
    for (urnStr, bytes, _) in streams {
        guard let urn = try? CSMediaUrn.fromString(urnStr) else { continue }
        if urn.conforms(to: target) {
            return bytes
        }
    }
    return nil
}

/// Like findStreamConforming but returns a UTF-8 string.
public func findStreamStrConforming(_ streams: [(mediaUrn: String, bytes: Data, meta: StreamMeta?)], pattern: String) -> String? {
    guard let data = findStreamConforming(streams, pattern: pattern) else { return nil }
    return String(data: data, encoding: .utf8)
}

/// Like findStream but fails hard if not found.
public func requireStream(_ streams: [(mediaUrn: String, bytes: Data, meta: StreamMeta?)], mediaUrn: String) throws -> Data {
    guard let data = findStream(streams, mediaUrn: mediaUrn) else {
        throw StreamError.protocolError("Missing required arg: \(mediaUrn)")
    }
    return data
}

/// Like requireStream but returns a UTF-8 string.
public func requireStreamStr(_ streams: [(mediaUrn: String, bytes: Data, meta: StreamMeta?)], mediaUrn: String) throws -> String {
    let data = try requireStream(streams, mediaUrn: mediaUrn)
    guard let str = String(data: data, encoding: .utf8) else {
        throw StreamError.decode("Arg '\(mediaUrn)' is not valid UTF-8")
    }
    return str
}

/// A handler's terminal status override, carried in END terminal metadata
/// (L3/L5). Declared via `OutputStream.finish(progress:message:)`.
public struct FinalStatus: Sendable {
    public let progress: Double
    public let message: String?

    public init(progress: Double, message: String?) {
        self.progress = progress
        self.message = message
    }
}

/// Thread-safe holder for the handler-declared terminal status. Shared
/// between the handler's `OutputStream` and the runtime, which reads it after
/// the handler returns to stamp the END frame's terminal metadata.
final class FinalStatusHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var status: FinalStatus?

    func set(_ s: FinalStatus) {
        lock.lock()
        status = s
        lock.unlock()
    }

    func take() -> FinalStatus? {
        lock.lock()
        defer { lock.unlock() }
        let s = status
        status = nil
        return s
    }
}

/// Writable stream handle for handler output or peer call arguments.
/// Manages STREAM_START/CHUNK/STREAM_END framing automatically.
///
/// Mirrors Rust's OutputStream:
/// - `start(isSequence:)` / `startUnbounded(isSequence:)` must be called
///   exactly once before any output.
/// - `write()` / `emitCbor()` require write mode (`isSequence: false`).
/// - `emitListItem()` requires sequence mode (`isSequence: true`).
/// - `close()` is idempotent. No-op if `start()` was never called. Unbounded
///   streams close with a STREAM_END that carries no chunk_count (L16).
///
/// Flow control (L9): when constructed with a credit router,
/// every CHUNK acquires one credit before it is sent — the async variants
/// await an exhausted window; `blockingWrite`/`blockingEmitListItem` block
/// the calling thread instead (FFI threads, non-async contexts). Uncredited
/// streams (CLI mode, tests, in-process host) never wait.
/// Scalar-stream write coalescing: cap on BYTES buffered before a write
/// forces a flush. Mirrors the reference (`COALESCE_MAX_BYTES`).
let COALESCE_MAX_BYTES = 4096

/// Scalar-stream write coalescing: oldest buffered byte AGE that forces a
/// flush on the next write. Mirrors the reference (`COALESCE_MAX_AGE`).
let COALESCE_MAX_AGE_NANOS: UInt64 = 20_000_000

/// Shared write-coalescing buffer for one SCALAR stream (mirrors the Rust
/// `CoalesceBuf`).
///
/// Chunk boundaries on a scalar stream are non-semantic — every receiver
/// decodes each CHUNK payload as one CBOR byteString and concatenates the
/// inner bytes — so folding many small writes into one chunk is invisible to
/// consumers while dividing frame count, credit traffic, and the relay's
/// per-frame work by the batch factor. Sequence streams are NEVER coalesced:
/// their chunk runs delimit items (per-item meta rides the first chunk), and
/// mode exclusivity keeps this buffer empty in sequence mode by construction.
/// Nothing is ever dropped: `close()` flushes before STREAM_END, and every
/// non-byteString emission flushes first so ordering within the stream is
/// preserved.
final class CoalesceBuf {
    private let lock = NSLock()
    private var buf: [UInt8] = []
    private var oldestNanos: UInt64? = nil

    /// Append `data`; returns a batch that is DUE (size or age threshold
    /// crossed) and must be sent now, or nil while still accumulating.
    func append(_ data: [UInt8]) -> [UInt8]? {
        lock.lock()
        defer { lock.unlock() }
        if buf.isEmpty {
            oldestNanos = DispatchTime.now().uptimeNanoseconds
        }
        buf.append(contentsOf: data)
        let aged: Bool
        if let oldest = oldestNanos {
            aged = DispatchTime.now().uptimeNanoseconds &- oldest >= COALESCE_MAX_AGE_NANOS
        } else {
            aged = false
        }
        if buf.count >= COALESCE_MAX_BYTES || aged {
            oldestNanos = nil
            let batch = buf
            buf = []
            return batch
        }
        return nil
    }

    /// Take whatever is buffered, unconditionally. The flush/close/ordering
    /// barrier primitive.
    func take() -> [UInt8]? {
        lock.lock()
        defer { lock.unlock() }
        if buf.isEmpty {
            return nil
        }
        oldestNanos = nil
        let batch = buf
        buf = []
        return batch
    }
}

/// How often `runWithKeepalive` emits its progress frame, in seconds: short
/// enough to survive thread suspension under memory pressure while resetting
/// the engine's 120-second activity timer with a wide margin (Rust's
/// `KEEPALIVE_INTERVAL`).
public let KEEPALIVE_INTERVAL_SECONDS: Int = 5

/// What a handler may state of what an output stream gave (13.2 §Response
/// media labeling): the rule `OutputStream.label(_:)` holds a stated label to.
/// The runtime opens every response stream with a default label; a handler may
/// narrow it, inside what the output declares, before the stream starts.
/// (matches Rust LabelRule)
enum LabelRule: Sendable {
    /// The stream's type is fixed by its input: the main output of an
    /// effect=none or effect=patch cap, an output that carries the input, and a
    /// stream that is no response (a peer call's argument). It takes no stated
    /// label.
    case fixed
    /// The main output of the declared cap `capUrn`: a stated label is inside
    /// the declared out= read complete, as the proved model's audit decides
    /// (`CSCapUrn.declaredOutputHolds`).
    case declared(capUrn: String)
    /// An output other than the main one, `output` its media URN: a stated
    /// label, read complete, is inside it read complete
    /// (`CSMediaUrn.withinComplete`). An output does not give what it does
    /// not mention.
    case within(output: String)

    /// The rule for the main output of `cap`. `?effect` says nothing of what
    /// the cap gives, so no response is labelled for it at all
    /// (`deriveResponseMedia` refuses it).
    static func forMainOutput(_ cap: CSCapUrn) -> LabelRule {
        cap.effect() == .declared ? .declared(capUrn: cap.toString()) : .fixed
    }

    /// Throw, naming both labels, unless `stated` may label a stream whose
    /// default label is `defaultLabel`.
    func check(defaultLabel: String, stated: CSMediaUrn) throws {
        func refused(_ why: String) -> CartridgeRuntimeError {
            .handlerError("the stream labelled '\(defaultLabel)' cannot be labelled '\(stated.toString())': \(why)")
        }
        switch self {
        case .fixed:
            throw refused("this output's type is fixed by its input")
        case .declared(let capUrn):
            let holds: Bool
            do {
                let cap = try CSCapUrn.fromString(capUrn)
                holds = try cap.declaredOutputHolds(stated)
                if !holds {
                    throw refused("it is not inside the declared output '\(cap.getOutSpec())'")
                }
            } catch let refusal as CartridgeRuntimeError {
                throw refusal
            } catch {
                throw refused(error.localizedDescription)
            }
        case .within(let output):
            let declared: CSMediaUrn
            do {
                declared = try CSMediaUrn.fromString(output)
            } catch {
                throw refused("its output '\(output)' is not a media URN: \(error.localizedDescription)")
            }
            if !stated.withinComplete(declared) {
                throw refused("it is not inside the output '\(output)'")
            }
        }
    }
}

public final class OutputStream: @unchecked Sendable {
    private let sender: any FrameSender
    private let streamId: String
    private let _mediaUrn: String
    private let requestId: MessageId
    private let routingId: MessageId?
    private let maxChunk: Int

    /// None = not started, Some(false) = write mode, Some(true) = sequence mode
    private let streamModeLock = NSLock()
    private var _streamMode: Bool? = nil
    /// Whether this stream was started unbounded (no length promise, L16).
    /// Guarded by `streamModeLock`.
    private var _unbounded = false

    private let chunkStateLock = NSLock()
    private var _chunkIndex: UInt64 = 0
    private var _chunkCount: UInt64 = 0

    private let closedLock = NSLock()
    private var _closed = false

    /// The output this stream is, when it is not the cap's main one: that
    /// output's media URN, which its STREAM_START names. nil for the main
    /// output's stream. Set once, before the stream is handed to a handler.
    private var namedOutput: String?

    /// What the handler may state of what this stream gave (`label(_:)`). Set
    /// once, before the stream is handed to a handler.
    private var labelRule: LabelRule = .fixed
    /// The label the handler stated, which the STREAM_START carries in place
    /// of the default `mediaUrn`. Guarded by `streamModeLock`.
    private var stated: String?

    /// Per-stream flow-control window (L9). One credit is acquired per CHUNK
    /// before it is sent; the receiver replenishes via CREDIT frames.
    /// nil = uncredited context — writes never wait.
    private let creditGate: CreditGate?
    /// Router the gate registers with on `start()` so inbound CREDIT frames
    /// find it. Present iff `creditGate` is.
    private let creditRouter: CreditRouter?

    /// Handler-declared terminal status (progress + message), delivered in
    /// the END frame's terminal metadata (L3/L5). Unset means the runtime
    /// stamps the default: progress 1.0 on success.
    let finalStatusHolder = FinalStatusHolder()

    /// Write-coalescing buffer for scalar byte emissions (see `CoalesceBuf`).
    private let coalesce = CoalesceBuf()

    init(
        sender: any FrameSender,
        streamId: String,
        mediaUrn: String,
        requestId: MessageId,
        routingId: MessageId?,
        maxChunk: Int,
        initialCredit: UInt64 = 0,
        creditRouter: CreditRouter? = nil
    ) {
        self.sender = sender
        self.streamId = streamId
        self._mediaUrn = mediaUrn
        self.requestId = requestId
        self.routingId = routingId
        self.maxChunk = maxChunk
        if let router = creditRouter {
            self.creditGate = CreditGate(initialCredit: initialCredit)
            self.creditRouter = router
        } else {
            self.creditGate = nil
            self.creditRouter = nil
        }
    }

    /// Media URN of this stream.
    public var mediaUrn: String {
        _mediaUrn
    }

    /// Make this the stream of an output other than the cap's main one: the
    /// declared output `output` identifies. Its STREAM_START names it.
    /// (matches Rust OutputStream::naming_output)
    func namingOutput(_ output: String) -> OutputStream {
        namedOutput = output
        return self
    }

    /// Hold what the handler states of this stream to `rule`.
    func withLabelRule(_ rule: LabelRule) -> OutputStream {
        labelRule = rule
        return self
    }

    /// State what this stream gives, more exactly than its default label: for
    /// example what detection reads back from the file a save wrote. The
    /// STREAM_START carries it in place of the default, and the engine audits
    /// it and carries it on as the value's type (13.2 §Response media
    /// labeling).
    ///
    /// Throws `handlerError`, naming the default label and `media`, once the
    /// stream has started; for an output whose type is fixed by its input (the
    /// main output of an effect=none or effect=patch cap, an output that
    /// carries the input); for the main output of a declared cap, unless
    /// `media` is inside the declared out= read complete; and for another
    /// output, unless `media` is inside its media URN. A sequence output
    /// carries one label for the whole stream: the least type holding every
    /// item. (matches Rust OutputStream::label)
    public func label(_ media: CSMediaUrn) throws {
        // Held while the label is checked and kept, so a concurrent start
        // either sees it or this call sees the stream started.
        streamModeLock.lock()
        defer { streamModeLock.unlock() }
        if _streamMode != nil {
            throw CartridgeRuntimeError.handlerError(
                "the stream labelled '\(_mediaUrn)' cannot be labelled '\(media.toString())': the label is stated before the stream starts")
        }
        try labelRule.check(defaultLabel: _mediaUrn, stated: media)
        stated = media.toString()
    }

    /// The label STREAM_START carries: the stated one, else the default.
    private func startLabel() -> String {
        streamModeLock.lock()
        defer { streamModeLock.unlock() }
        return stated ?? _mediaUrn
    }

    /// The output this stream names: nil for the main output's stream.
    public var outputUrn: String? {
        namedOutput
    }

    /// Whether the handler has written to this stream (its STREAM_START is sent).
    public var isStarted: Bool {
        startedMode() != nil
    }

    /// Acquire one chunk of credit, waiting if the window is exhausted.
    /// Uncredited streams return immediately. A closed gate (request
    /// terminated/cancelled) fails the write — the producer must stop (L13).
    private func acquireCredit() async throws {
        if let gate = creditGate {
            do {
                try await gate.acquire(1)
            } catch {
                throw CartridgeRuntimeError.handlerError("\(error.localizedDescription)")
            }
        }
    }

    /// Blocking-context counterpart of `acquireCredit` (FFI threads,
    /// non-async contexts).
    private func blockingAcquireCredit() throws {
        if let gate = creditGate {
            do {
                try gate.blockingAcquire(1)
            } catch {
                throw CartridgeRuntimeError.handlerError("\(error.localizedDescription)")
            }
        }
    }

    /// Declare the request's terminal status (final progress + message),
    /// delivered in the END frame's terminal metadata when the handler
    /// completes successfully (L3/L5). Optional — without a call, a
    /// successful END carries progress 1.0. The last call before the handler
    /// returns wins. Do NOT emit a trailing 100% progress LOG frame; the END
    /// terminal metadata IS the final progress event and cannot race END.
    public func finish(progress: Float, message: String) {
        finalStatusHolder.set(FinalStatus(
            progress: Double(progress),
            message: message.isEmpty ? nil : message
        ))
    }

    /// Common start bookkeeping: set the mode exactly once and register the
    /// credit gate so inbound CREDIT frames find it.
    private func markStarted(isSequence: Bool, unbounded: Bool) throws {
        streamModeLock.lock()
        let alreadyStarted = _streamMode != nil
        if !alreadyStarted {
            _streamMode = isSequence
            _unbounded = unbounded
        }
        streamModeLock.unlock()

        if alreadyStarted {
            throw CartridgeRuntimeError.handlerError("stream already started")
        }

        // Register this stream's credit gate so inbound CREDIT frames find it.
        if let gate = creditGate, let router = creditRouter {
            router.register(rid: requestId, streamId: streamId, gate: gate)
        }
    }

    /// Send STREAM_START with the given mode. Must be called exactly once
    /// before any write/emitListItem/emitCbor calls.
    ///
    /// - `isSequence = false` — write mode: each chunk is a complete CBOR value
    /// - `isSequence = true`  — sequence mode: chunks are CBOR fragments (RFC 8742)
    ///
    /// `meta` is whole-stream metadata carried on STREAM_START (provenance,
    /// titles, …) — mirrors the reference's `start(is_sequence, meta)`.
    /// Handlers propagate their input's `streamMeta` here so provenance
    /// survives the hop.
    public func start(isSequence: Bool, meta: StreamMeta? = nil) throws {
        try markStarted(isSequence: isSequence, unbounded: false)

        var startFrame = Frame.streamStart(
            reqId: requestId,
            streamId: streamId,
            mediaUrn: startLabel(),
            isSequence: isSequence
        )
        startFrame.output = namedOutput
        startFrame.meta = meta
        startFrame.routingId = routingId
        try sender.send(startFrame)
    }

    /// Send STREAM_START for an UNBOUNDED stream — one that makes no length
    /// promise (L16). The receiver must consume it incrementally; buffering
    /// collectors refuse it. `close()` on an unbounded stream sends
    /// STREAM_END without a chunkCount. Otherwise identical to `start()`.
    public func startUnbounded(isSequence: Bool) throws {
        try markStarted(isSequence: isSequence, unbounded: true)

        var startFrame = Frame.streamStartUnbounded(
            reqId: requestId,
            streamId: streamId,
            mediaUrn: startLabel(),
            isSequence: isSequence
        )
        startFrame.output = namedOutput
        startFrame.routingId = routingId
        try sender.send(startFrame)
    }

    private func checkMode(_ isSequence: Bool) throws {
        streamModeLock.lock()
        let mode = _streamMode
        streamModeLock.unlock()

        guard let existing = mode else {
            throw CartridgeRuntimeError.handlerError(
                "stream not started: call start() before write/emitListItem"
            )
        }
        if existing != isSequence {
            let existingName = existing ? "sequence" : "write"
            let calledName = isSequence ? "sequence" : "write"
            throw CartridgeRuntimeError.handlerError(
                "stream mode conflict: started as \(existingName) but called with \(calledName)"
            )
        }
    }

    private func sendChunk(_ value: CBOR) throws {
        let cborPayload = Data(value.encode())

        chunkStateLock.lock()
        let currentChunkIndex = _chunkIndex
        _chunkIndex += 1
        _chunkCount += 1
        chunkStateLock.unlock()

        let checksum = Frame.computeChecksum(cborPayload)
        var frame = Frame.chunk(
            reqId: requestId,
            streamId: streamId,
            seq: 0, // seq assigned by writer thread SeqAssigner
            payload: cborPayload,
            chunkIndex: currentChunkIndex,
            checksum: checksum
        )
        frame.routingId = routingId
        try sender.send(frame)
    }

    /// Write raw bytes. Splits into maxChunk pieces, each wrapped as CBOR byteString.
    /// Requires `start(isSequence: false)` to have been called first.
    ///
    /// Awaits per chunk when the flow-control window is exhausted (L9); the
    /// receiver's consumption replenishes it. Use `blockingWrite` from
    /// non-async contexts.
    public func write(_ data: Data) async throws {
        try checkMode(false)
        if data.isEmpty {
            return
        }
        // Coalesce: small writes accumulate and ship as one CHUNK once the
        // size or age threshold is crossed (see `CoalesceBuf`); `close()`
        // flushes the tail. Chunk boundaries on a scalar stream are
        // non-semantic, so this is invisible to every consumer.
        if let batch = coalesce.append([UInt8](data)) {
            try await writeBatch(batch)
        }
    }

    /// Ship one coalesced batch: split at `maxChunk`, one credit per CHUNK.
    private func writeBatch(_ data: [UInt8]) async throws {
        var offset = 0
        while offset < data.count {
            let chunkSize = min(data.count - offset, maxChunk)
            let chunkBytes = Array(data[offset..<(offset + chunkSize)])
            try await acquireCredit()
            try sendChunk(.byteString(chunkBytes))
            offset += chunkSize
        }
    }

    /// Flush any coalesced-but-unsent bytes to the wire now. `close()` calls
    /// this; handlers only need it for explicit mid-stream latency barriers.
    public func flush() async throws {
        if let batch = coalesce.take() {
            try await writeBatch(batch)
        }
    }

    /// Blocking-context counterpart of `flush()`.
    public func blockingFlush() throws {
        if let batch = coalesce.take() {
            try blockingWriteBatch(batch)
        }
    }

    /// Blocking-context counterpart of `write(_:)` — for FFI threads and
    /// non-async contexts. Identical framing; the credit wait blocks the
    /// calling thread instead of yielding.
    public func blockingWrite(_ data: Data) throws {
        try checkMode(false)
        if data.isEmpty {
            return
        }
        if let batch = coalesce.append([UInt8](data)) {
            try blockingWriteBatch(batch)
        }
    }

    /// Blocking-context counterpart of `writeBatch(_:)`.
    private func blockingWriteBatch(_ data: [UInt8]) throws {
        var offset = 0
        while offset < data.count {
            let chunkSize = min(data.count - offset, maxChunk)
            let chunkBytes = Array(data[offset..<(offset + chunkSize)])
            try blockingAcquireCredit()
            try sendChunk(.byteString(chunkBytes))
            offset += chunkSize
        }
    }

    /// Send one raw sequence-item chunk (payload = raw CBOR fragment bytes).
    /// `meta` is per-item metadata, placed on the item's FIRST fragment only.
    private func sendItemChunk(_ chunkPayload: Data, meta: StreamMeta? = nil) throws {
        chunkStateLock.lock()
        let currentChunkIndex = _chunkIndex
        _chunkIndex += 1
        _chunkCount += 1
        chunkStateLock.unlock()

        let checksum = Frame.computeChecksum(chunkPayload)
        var frame = Frame.chunk(
            reqId: requestId,
            streamId: streamId,
            seq: 0,
            payload: chunkPayload,
            chunkIndex: currentChunkIndex,
            checksum: checksum
        )
        frame.meta = meta
        frame.routingId = routingId
        try sender.send(frame)
    }

    /// Emit a single CBOR value as one item in an RFC 8742 CBOR sequence.
    ///
    /// For list outputs: the receiver concatenates raw frame payloads and stores
    /// the result as a CBOR sequence. This method CBOR-encodes the value, then
    /// splits the encoded bytes across chunk frames at `maxChunk` boundaries.
    /// The receiver's concatenation reconstructs the original CBOR encoding,
    /// producing exactly one self-delimiting CBOR value in the sequence per call.
    ///
    /// Unlike `emitCbor` (which re-wraps each piece as a separate CBOR value),
    /// this sends raw CBOR bytes as frame payloads directly.
    /// Requires `start(isSequence: true)` to have been called first.
    ///
    /// Awaits per chunk when the flow-control window is exhausted (L9). Use
    /// `blockingEmitListItem` from non-async contexts.
    public func emitListItem(_ value: CBOR, meta: StreamMeta? = nil) async throws {
        try checkMode(true)
        let cborBytes = Data(value.encode())

        var offset = 0
        var firstChunk = true
        while offset < cborBytes.count {
            let chunkSize = min(cborBytes.count - offset, maxChunk)
            let chunkPayload = cborBytes.subdata(in: offset..<(offset + chunkSize))
            try await acquireCredit()
            try sendItemChunk(chunkPayload, meta: firstChunk ? meta : nil)
            firstChunk = false
            offset += chunkSize
        }
    }

    /// Blocking-context counterpart of `emitListItem(_:meta:)`.
    public func blockingEmitListItem(_ value: CBOR, meta: StreamMeta? = nil) throws {
        try checkMode(true)
        let cborBytes = Data(value.encode())

        var offset = 0
        var firstChunk = true
        while offset < cborBytes.count {
            let chunkSize = min(cborBytes.count - offset, maxChunk)
            let chunkPayload = cborBytes.subdata(in: offset..<(offset + chunkSize))
            try blockingAcquireCredit()
            try sendItemChunk(chunkPayload, meta: firstChunk ? meta : nil)
            firstChunk = false
            offset += chunkSize
        }
    }

    /// Emit a CBOR value. Handles byteString/utf8String/array/map chunking.
    /// Uses write mode (isSequence=false) — each chunk is a complete CBOR value.
    /// Requires `start(isSequence: false)` to have been called first.
    ///
    /// Awaits per chunk when the flow-control window is exhausted (L9).
    public func emitCbor(_ value: CBOR) async throws {
        try checkMode(false)
        switch value {
        case .byteString(let bytes):
            // Byte emissions coalesce exactly like `write` — on a scalar
            // stream a byteString chunk is pure byte-stream continuation.
            if bytes.isEmpty {
                return
            }
            if let batch = coalesce.append(bytes) {
                try await writeBatch(batch)
            }

        case .utf8String(let text):
            // ORDERING BARRIER: a non-byteString value must not overtake
            // bytes still sitting in the coalescing buffer.
            try await flush()
            let textBytes = Data(text.utf8)
            var offset = 0
            while offset < textBytes.count {
                var chunkSize = min(textBytes.count - offset, maxChunk)
                // Ensure we don't split UTF-8 mid-character
                while chunkSize > 0 {
                    let chunkData = textBytes.subdata(in: offset..<(offset + chunkSize))
                    if String(data: chunkData, encoding: .utf8) != nil {
                        break
                    }
                    chunkSize -= 1
                }
                if chunkSize == 0 {
                    throw CartridgeRuntimeError.handlerError("Cannot split text on character boundary")
                }
                let chunkData = textBytes.subdata(in: offset..<(offset + chunkSize))
                let chunkText = String(data: chunkData, encoding: .utf8)!
                try await acquireCredit()
                try sendChunk(.utf8String(chunkText))
                offset += chunkSize
            }

        case .array(let elements):
            try await flush()
            for element in elements {
                try await acquireCredit()
                try sendChunk(element)
            }

        case .map(let entries):
            try await flush()
            for (key, val) in entries {
                let entry = CBOR.array([key, val])
                try await acquireCredit()
                try sendChunk(entry)
            }

        default:
            // Other types (int, float, bool, null): send as single chunk
            try await flush()
            try await acquireCredit()
            try sendChunk(value)
        }
    }

    /// Emit a log message.
    public func log(
        level: String,
        attributionClass: AttributionClass,
        message: String,
        argUrn: String? = nil
    ) {
        var frame = Frame.log(
            id: requestId,
            level: level,
            attributionClass: attributionClass,
            message: message,
            argUrn: argUrn
        )
        frame.routingId = routingId
        try? sender.send(frame)
    }

    /// Emit a diagnostic attributed to ONE argument by media URN — the
    /// emit-source declaration that this record is about that argument
    /// (docs/failure-taxonomy.md). Equivalent to `log(level:attributionClass:
    /// message:argUrn:)` with a non-nil `argUrn`; named to match the reference's
    /// `OutputStream::log_for_argument` so the two read alike at call sites.
    public func logForArgument(
        level: String,
        attributionClass: AttributionClass,
        message: String,
        argUrn: String
    ) {
        log(level: level, attributionClass: attributionClass, message: message, argUrn: argUrn)
    }

    /// Emit a progress update with a human-readable status message, which may
    /// be empty. The value is clamped to [0, 1]; NaN is refused, naming it,
    /// and nothing is sent.
    public func progress(_ progress: Float, message: String) throws {
        var frame = Frame.progress(id: requestId, progress: try wireProgress(progress), message: message)
        frame.routingId = routingId
        try? sender.send(frame)
    }

    /// Run an async operation while emitting keepalive progress frames every 5 seconds
    /// (`KEEPALIVE_INTERVAL_SECONDS`).
    ///
    /// Model loading (MLX LLM, VLM, embeddings) can take minutes for large models.
    /// The engine's 120s activity timeout kills the task if no frames arrive.
    /// This method spawns a background Task that re-emits the given progress value
    /// every 5 seconds, keeping the timeout reset. The keepalive Task is cancelled when
    /// the operation completes.
    ///
    /// Each keepalive reports `progressValue`, clamped to [0, 1]; a NaN is
    /// refused before `operation` runs.
    public func runWithKeepalive<T>(progress progressValue: Float, message: String, operation: () async throws -> T) async throws -> T {
        let progressValue = try wireProgress(progressValue)
        let keepalive = Task { [self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(KEEPALIVE_INTERVAL_SECONDS))
                if !Task.isCancelled {
                    // Already clamped and checked: it cannot be refused.
                    try? self.progress(progressValue, message: message)
                }
            }
        }
        do {
            let result = try await operation()
            keepalive.cancel()
            return result
        } catch {
            keepalive.cancel()
            throw error
        }
    }

    /// Create a detached progress/log emitter that can be used from any thread.
    ///
    /// The returned `ProgressSender` is `Sendable` and can be moved into background
    /// threads or `Task` closures. It emits LOG frames independently of the
    /// `OutputStream` — no stream start/close semantics.
    ///
    /// Use this when you need to emit progress from inside a blocking operation
    /// (e.g., model loading on a background thread).
    public func progressSender() -> ProgressSender {
        ProgressSender(sender: sender, requestId: requestId, routingId: routingId)
    }

    /// Close the output stream (sends STREAM_END). Idempotent.
    /// If `start()` was never called, this is a no-op (no STREAM_START was sent,
    /// so no STREAM_END is needed — the handler produced no output).
    /// Unbounded streams made no length promise — their STREAM_END carries
    /// no chunkCount (L16).
    /// Atomically mark the stream closed, reporting whether it already was.
    /// A SYNCHRONOUS helper by necessity: `NSLock.lock()` is lexically
    /// unavailable inside async function bodies, but a sync method called
    /// FROM one is the sanctioned pattern (same as `checkMode`/`sendChunk`).
    private func markClosed() -> Bool {
        closedLock.lock()
        let alreadyClosed = _closed
        if !alreadyClosed {
            _closed = true
        }
        closedLock.unlock()
        return alreadyClosed
    }

    /// Read the started stream mode (nil = never started). Sync helper for
    /// the same lexical-lock reason as `markClosed()`.
    private func startedMode() -> Bool? {
        streamModeLock.lock()
        let mode = _streamMode
        streamModeLock.unlock()
        return mode
    }

    public func close() async throws {
        if markClosed() {
            return // Already closed
        }
        if startedMode() == nil {
            return // Never started — no output produced, nothing to close
        }

        // Coalesced tail bytes ship BEFORE the STREAM_END that promises the
        // chunk count — flushing here is what makes coalescing lossless.
        try await flush()
        try sendStreamEnd()
    }

    /// Blocking-context counterpart of `close()` — FFI threads and non-async
    /// contexts. The credit wait for the flushed tail blocks the calling
    /// thread instead of yielding.
    public func blockingClose() throws {
        if markClosed() {
            return
        }
        if startedMode() == nil {
            return
        }

        try blockingFlush()
        try sendStreamEnd()
    }

    /// Build and send this stream's STREAM_END (chunk_count only for bounded
    /// streams, L16). Shared tail of both close variants.
    private func sendStreamEnd() throws {
        streamModeLock.lock()
        let unbounded = _unbounded
        streamModeLock.unlock()

        var frame: Frame
        if unbounded {
            frame = Frame.streamEndUnbounded(reqId: requestId, streamId: streamId)
        } else {
            chunkStateLock.lock()
            let finalChunkCount = _chunkCount
            chunkStateLock.unlock()
            frame = Frame.streamEnd(
                reqId: requestId,
                streamId: streamId,
                chunkCount: finalChunkCount
            )
        }
        frame.routingId = routingId
        try sender.send(frame)
    }
}

/// Detached progress/log emitter that can be used from any thread.
///
/// Holds a `FrameSender` and the request routing info needed to construct
/// LOG frames. `Sendable` by construction — safe to move into background
/// threads or `Task` closures.
///
/// Use `OutputStream.progressSender()` to create one.
/// The progress value a sender puts on a progress LOG: `progress` clamped to
/// [0, 1], as a handler's own arithmetic can land a hair outside it. NaN is
/// refused: it is no amount of progress, and a receiver refuses it. Mirrors the
/// reference's `wire_progress`.
func wireProgress(_ progress: Float) throws -> Float {
    guard !progress.isNaN else {
        throw CartridgeRuntimeError.handlerError(
            "the handler reported a progress of NaN: progress is a number within [0, 1]"
        )
    }
    return min(max(progress, 0), 1)
}

public final class ProgressSender: @unchecked Sendable {
    private let sender: any FrameSender
    private let requestId: MessageId
    private let routingId: MessageId?

    init(sender: any FrameSender, requestId: MessageId, routingId: MessageId?) {
        self.sender = sender
        self.requestId = requestId
        self.routingId = routingId
    }

    /// Emit a progress update with a human-readable status message, which may
    /// be empty. The value is clamped to [0, 1]; NaN is refused, naming it,
    /// and nothing is sent.
    public func progress(_ progress: Float, message: String) throws {
        var frame = Frame.progress(id: requestId, progress: try wireProgress(progress), message: message)
        frame.routingId = routingId
        try? sender.send(frame)
    }

    /// Emit a log message.
    public func log(
        level: String,
        attributionClass: AttributionClass,
        message: String,
        argUrn: String? = nil
    ) {
        var frame = Frame.log(
            id: requestId,
            level: level,
            attributionClass: attributionClass,
            message: message,
            argUrn: argUrn
        )
        frame.routingId = routingId
        try? sender.send(frame)
    }

    /// Emit a diagnostic attributed to ONE argument by media URN — the
    /// emit-source declaration that this record is about that argument
    /// (docs/failure-taxonomy.md). Equivalent to `log(level:attributionClass:
    /// message:argUrn:)` with a non-nil `argUrn`; named to match the reference's
    /// `OutputStream::log_for_argument` so the two read alike at call sites.
    public func logForArgument(
        level: String,
        attributionClass: AttributionClass,
        message: String,
        argUrn: String
    ) {
        log(level: level, attributionClass: attributionClass, message: message, argUrn: argUrn)
    }
}

/// Handle for an in-progress peer invocation.
/// Handler creates arg streams with `arg()`, writes data, then calls `finish()`
/// to get the single response InputStream.
public final class PeerCall: @unchecked Sendable {
    private let sender: any FrameSender
    private let requestId: MessageId
    private let maxChunk: Int
    private var responseRx: AnyIterator<Frame>?
    private let lock = NSLock()
    /// Router delivering inbound CREDIT grants to this cartridge's outgoing
    /// peer-argument streams (L14 — peer args are credited too). nil =
    /// uncredited context.
    private let creditRouter: CreditRouter?
    private let initialCredit: UInt64
    /// Consumption grants for the responding peer's output windows (L10/L14),
    /// one per response stream, created by the caller alongside the response
    /// iterator so the iterator can flush pending grants before blocking (L10
    /// deadlock-freedom rule). nil = uncredited context.
    private let responseGrants: PeerGrantSource?

    init(
        sender: any FrameSender,
        requestId: MessageId,
        maxChunk: Int,
        responseRx: AnyIterator<Frame>,
        creditRouter: CreditRouter? = nil,
        initialCredit: UInt64 = DEFAULT_INITIAL_CREDIT,
        responseGrants: PeerGrantSource? = nil
    ) {
        self.sender = sender
        self.requestId = requestId
        self.maxChunk = maxChunk
        self.responseRx = responseRx
        self.creditRouter = creditRouter
        self.initialCredit = initialCredit
        self.responseGrants = responseGrants
    }

    /// Create a new arg OutputStream for this peer call.
    /// Each arg is an independent stream (own stream_id, no routing_id),
    /// flow-controlled by the callee's consumption (L14).
    public func arg(mediaUrn: String) -> OutputStream {
        let streamId = UUID().uuidString
        return OutputStream(
            sender: sender,
            streamId: streamId,
            mediaUrn: mediaUrn,
            requestId: requestId,
            routingId: nil, // No routing_id for peer requests
            maxChunk: maxChunk,
            initialCredit: initialCredit,
            creditRouter: creditRouter
        )
    }

    /// Finish sending args and get the peer response.
    /// Sends END for the peer request, spawns Demux on response channel.
    ///
    /// Returns a `PeerResponse` that yields `PeerResponseItem.data` and
    /// `PeerResponseItem.log` interleaved in arrival order. The handler
    /// decides how to react to each (e.g., forward progress, accumulate data).
    public func finish() throws -> PeerResponse {
        // Send END frame for the peer request
        CartridgeLog.debug("PeerCall finish: sending END for peer_rid=\(requestId)")
        let endFrame = Frame.end(id: requestId, finalPayload: nil)
        try sender.send(endFrame)

        // Take the response receiver
        lock.lock()
        guard let rx = responseRx else {
            lock.unlock()
            throw CartridgeRuntimeError.peerRequestError("PeerCall already finished")
        }
        responseRx = nil
        lock.unlock()

        // Start demux — returns immediately so LOG frames can be consumed
        // before data arrives (critical for keeping activity timer alive).
        // Consumption grants keep each of the responding peer's output windows
        // replenished, by stream (L10/L14). The grant source was created
        // alongside the response iterator by the caller (PeerInvokerImpl.call)
        // so the iterator flushes pending grants before it blocks on an empty
        // response channel (L10).
        let peerResponse = demuxPeerResponse(responseRx: rx, grants: responseGrants)
        CartridgeLog.debug("PeerCall finish: demux started for peer_rid=\(requestId)")
        return peerResponse
    }
}

/// Wrapper to transfer non-Sendable types across concurrency boundaries.
/// Use with extreme caution — ensures external synchronization.
private final class UnsafeTransfer<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) {
        self.value = value
    }
}

/// Thread-safe blocking queue for bridging async streams to sync iterators.
/// Used to stream frames from AsyncStream to handler threads.
///
/// Unbounded by default. A queue created with a `capacity` is BOUNDED: a
/// push that would exceed it blocks until the consumer drains one item —
/// the backpressure the live-feed delivery path depends on (12.5 §Overrun),
/// where the elastic stage is the capture ring, never this queue.
public final class BlockingQueue<T>: @unchecked Sendable {
    private var queue: [T] = []
    private let condition = NSCondition()
    private var finished = false
    /// nil = unbounded; N = at most N undelivered items.
    private let capacity: Int?

    public init(capacity: Int? = nil) {
        self.capacity = capacity
    }

    /// Enqueue one item, blocking while a bounded queue is full. Returns
    /// false when the queue was finished (the consumer is gone) — a
    /// producer that sees false must stop producing.
    @discardableResult
    public func push(_ item: T) -> Bool {
        condition.lock()
        while let capacity = capacity, queue.count >= capacity, !finished {
            condition.wait(until: Date().addingTimeInterval(0.05))
        }
        if finished {
            condition.unlock()
            return false
        }
        queue.append(item)
        condition.broadcast()
        condition.unlock()
        return true
    }

    @discardableResult
    public func enqueue(_ item: T) -> Bool {
        push(item)
    }

    public func dequeue() -> T? {
        condition.lock()
        defer { condition.unlock() }

        while queue.isEmpty && !finished {
            condition.wait()
        }

        if !queue.isEmpty {
            let item = queue.removeFirst()
            // Wake a producer blocked on a bounded queue's capacity.
            condition.broadcast()
            return item
        }
        return nil
    }

    public func tryPop(timeout: TimeInterval) -> T? {
        condition.lock()
        defer { condition.unlock() }

        let deadline = Date().addingTimeInterval(timeout)
        while queue.isEmpty && !finished {
            guard condition.wait(until: deadline) else {
                return nil  // Timeout
            }
        }

        if !queue.isEmpty {
            let item = queue.removeFirst()
            condition.broadcast()
            return item
        }
        return nil
    }

    public func isEmpty() -> Bool {
        condition.lock()
        defer { condition.unlock() }
        return queue.isEmpty
    }

    /// How many items wait to be dequeued.
    public var count: Int {
        condition.lock()
        defer { condition.unlock() }
        return queue.count
    }

    public func finish() {
        condition.lock()
        finished = true
        condition.broadcast()
        condition.unlock()
    }
}

/// Reassembly state for one sequence-mode input stream (`isSequence = true`
/// on STREAM_START). Sequence producers (`emitListItem`) CBOR-encode each
/// item once and split the encoded bytes across CHUNK frames at `maxChunk`
/// boundaries — a frame payload is a raw RFC 8742 fragment, NOT a
/// self-contained CBOR value. The demux must therefore buffer fragments and
/// decode at item granularity; decoding per frame fails on any item larger
/// than `maxChunk` (mirrors the Rust reference's `SeqReassembly`).
internal final class SeqReassembly {
    /// Raw fragment bytes of the item currently being received.
    var buf: [UInt8] = []
    /// Per-item metadata — carried on the item's FIRST fragment frame only
    /// (the emitListItem contract), held until the item completes.
    var itemMeta: StreamMeta?
    /// Immediate-flush grant emitter for fragment continuation frames.
    /// Credit is frame-granular on the wire but the handler consumes (and
    /// grants) per ITEM; every fragment after an item's first frame is
    /// credited back here on arrival, so an item spanning more frames than
    /// the credit window can still finish arriving. `nil` in uncredited
    /// contexts.
    let fragmentGrants: InputGrantEmitter?

    init(fragmentGrants: InputGrantEmitter?) {
        self.fragmentGrants = fragmentGrants
    }
}

/// Try to decode one self-delimiting CBOR item from the front of `buf`.
///
/// - Returns `(value, consumed)` for one complete item (`consumed` bytes used —
///   measured by re-encoding, the same canonical-round-trip assumption
///   `splitCborSequence` relies on).
/// - Returns `nil` when `buf` holds only a prefix of an item; wait for more
///   frames. (CBOR definite-length encoding is prefix-free, so a truncated
///   item can never mis-decode as a complete one.)
/// - Throws when the bytes are not valid CBOR at all.
internal func tryDecodeSequenceItem(_ buf: [UInt8]) throws -> (CBOR, Int)? {
    if buf.isEmpty {
        return nil
    }
    let decoder = CBORDecoder(input: buf)
    do {
        guard let value = try decoder.decodeItem() else {
            return nil
        }
        let consumed = value.encode().count
        return (value, consumed)
    } catch CBORError.unfinishedSequence {
        return nil
    }
}

/// Demux a single response stream from frame channel.
/// Used by PeerCall.finish() to convert response frames into PeerResponse.
///
/// LOG frames are delivered as PeerResponseItem.log alongside data items.
/// Wraps the raw frame iterator into a PeerResponse that yields PeerResponseItems
/// one at a time as they arrive. Returns immediately — LOG frames are delivered
/// in real-time, not buffered until data starts. This is critical for keeping
/// the engine's activity timer alive during long peer calls (e.g., model downloads).
/// Who ends a request: its handler or a cancel — exactly one of them.
///
/// A request has one terminal frame. Its handler's completion sends END (or its
/// ERR); a cancel's ERR is sent once the handler has exited. Without a decision
/// both were sent: a handler that finished just as a cancel arrived had its END
/// followed by the cancel's ERR, and a handler that noticed the cancel and
/// failed had its own ERR followed by the cancel's. Whichever claims first
/// ends the request; the other sends nothing.
final class TerminalClaim: @unchecked Sendable {
    private enum State { case open, byHandler, byCancel }
    private let lock = NSLock()
    private var state = State.open

    /// The handler finished: may it send its terminal?
    func forHandler() -> Bool { claim(.byHandler) }

    /// A cancel arrived: will its ERR be the terminal?
    func forCancel() -> Bool { claim(.byCancel) }

    private func claim(_ by: State) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard state == .open else { return false }
        state = by
        return true
    }
}

/// Where a peer response's consumption grants come from: one emitter per
/// response stream, made as the stream starts, each crediting that stream by
/// name — a grant that names no stream reaches a callee with several only by
/// guessing.
final class PeerGrantSource: @unchecked Sendable {
    private let sender: any FrameSender
    private let rid: MessageId
    private let initialCredit: UInt64
    private let lock = NSLock()
    private var emitters: [InputGrantEmitter] = []

    init(sender: any FrameSender, rid: MessageId, initialCredit: UInt64) {
        self.sender = sender
        self.rid = rid
        self.initialCredit = initialCredit
    }

    /// The grants of the response stream `streamId`.
    func forStream(_ streamId: String) -> InputGrantEmitter {
        let emitter = InputGrantEmitter(
            sender: sender,
            rid: rid,
            xid: nil,
            streamId: streamId,
            // Peer-response consumption credits the CALLEE's output streams —
            // response direction, routed toward the handler (L11).
            direction: .response,
            // The callee's send window was negotiated on ITS link, which this
            // side cannot see: arriving chunks are not checked against this
            // window, which only paces the grants for what is consumed.
            window: CreditWindow(initialCredit: initialCredit)
        )
        lock.lock()
        emitters.append(emitter)
        lock.unlock()
        return emitter
    }

    /// Flush every stream's pending grants (L10): before the receiver blocks,
    /// since the responding peer may be stalled on exactly this credit, on any
    /// of its streams.
    func flushAll() {
        lock.lock()
        let all = emitters
        lock.unlock()
        for emitter in all {
            emitter.flush()
        }
    }
}

/// One stream of a peer response.
private final class PeerStream {
    /// The output the stream named. nil: the main output's stream.
    let output: String?
    /// Sequence reassembly, for a stream started with isSequence=true.
    /// Sequence frame payloads are RFC 8742 fragments — decoded at item
    /// granularity.
    var seq: SeqReassembly?
    let grants: InputGrantEmitter?

    init(output: String?, seq: SeqReassembly?, grants: InputGrantEmitter?) {
        self.output = output
        self.seq = seq
        self.grants = grants
    }

    func item(_ item: Result<CBOR, StreamError>, _ meta: StreamMeta?) -> (PeerResponseItem, InputGrantEmitter?) {
        guard let output else { return (.data(item, meta), grants) }
        return (.output(output: output, item: item, meta: meta), grants)
    }

    /// The error of a sequence item the stream ended inside, if it did.
    func endMidItem() -> (PeerResponseItem, InputGrantEmitter?)? {
        guard let held = seq else { return nil }
        seq = nil
        guard !held.buf.isEmpty else { return nil }
        return item(.failure(.decode(
            "sequence stream ended mid-item: \(held.buf.count) trailing bytes do not form a complete CBOR item"
        )), nil)
    }
}

/// Demux for a peer call's response.
///
/// A response has one stream per output the callee's cap answers on. The
/// stream that names no output is its MAIN output: its items are the
/// response's `PeerResponseItem.data`. A stream that names an output yields
/// `PeerResponseItem.output` items tagged with it, so a caller that never
/// heard of the callee's other outputs still reads the cap's answer and
/// nothing else. The response ends at the request's END or ERR — not at a
/// stream's end, which only ends that stream.
///
/// Returns immediately — LOG frames are delivered as they arrive, not held
/// until the first data frame. This is critical for keeping the engine's
/// activity timer alive during long peer calls (e.g., model downloads).
internal func demuxPeerResponse(responseRx: AnyIterator<Frame>, grants: PeerGrantSource? = nil) -> PeerResponse {
    var streams: [String: PeerStream] = [:]
    // Items already decoded but not yet yielded (one fragment frame can
    // complete zero or several items; END can end several streams mid-item).
    var pendingItems: [(PeerResponseItem, InputGrantEmitter?)] = []
    // Whether the response reached its END — or the error that ends it has
    // been reported, which also ends it.
    var ended = false
    // The response's frames are checked in order with the proved model
    // (12.4); a violation is the response's protocol error.
    var flow = ReceivedFlow()

    func protocolError(_ message: String) -> (PeerResponseItem, InputGrantEmitter?) {
        ended = true
        return (.data(.failure(.protocolError(message)), nil), nil)
    }

    let iterator = AnyIterator<(PeerResponseItem, InputGrantEmitter?)> {
        if !pendingItems.isEmpty {
            return pendingItems.removeFirst()
        }
        if ended {
            return nil
        }
        while let frame = responseRx.next() {
            if let violation = flow.receive(frame) {
                return protocolError(violation)
            }
            switch frame.frameType {
            case .streamStart:
                guard let streamId = frame.streamId else {
                    return protocolError("STREAM_START missing stream_id")
                }
                // Fragment crediting for sequence-mode streams (same scheme as
                // `demuxMultiStream`): the caller grants one frame per consumed
                // ITEM, so continuation fragments are credited back on arrival.
                let emitter = grants?.forStream(streamId)
                let seq = frame.isSequence == true ? SeqReassembly(fragmentGrants: emitter) : nil
                if streams[streamId] != nil {
                    return protocolError("a second STREAM_START for stream '\(streamId)'")
                }
                streams[streamId] = PeerStream(output: frame.outputUrn, seq: seq, grants: emitter)
                continue

            case .chunk:
                guard let streamId = frame.streamId, let stream = streams[streamId] else {
                    return protocolError("CHUNK for a stream that was not started ('\(frame.streamId ?? "")')")
                }
                guard let payload = frame.payload else {
                    return stream.item(.failure(.protocolError("CHUNK frame missing payload")), nil)
                }
                guard let expectedChecksum = frame.checksum else {
                    return stream.item(.failure(.protocolError("CHUNK frame missing required checksum field")), nil)
                }
                let actualChecksum = Frame.computeChecksum(payload)
                if actualChecksum != expectedChecksum {
                    return stream.item(.failure(.protocolError("Checksum mismatch: expected=\(expectedChecksum), actual=\(actualChecksum) (payload \(payload.count) bytes)")), nil)
                }

                if let seq = stream.seq {
                    // Sequence stream: raw RFC 8742 fragment — buffer and
                    // deliver at ITEM granularity (see `SeqReassembly`).
                    if seq.buf.isEmpty {
                        // First fragment of a new item carries the per-item
                        // metadata (emitListItem contract).
                        seq.itemMeta = frame.meta
                    } else {
                        seq.fragmentGrants?.continued()
                    }
                    seq.buf.append(contentsOf: payload)
                    decodeLoop: while true {
                        do {
                            guard let (value, consumed) = try tryDecodeSequenceItem(seq.buf) else {
                                break decodeLoop // prefix — need more frames
                            }
                            seq.buf.removeFirst(consumed)
                            let meta = seq.itemMeta
                            seq.itemMeta = nil
                            pendingItems.append(stream.item(.success(value), meta))
                            if seq.buf.isEmpty {
                                break decodeLoop
                            }
                        } catch {
                            pendingItems.append(stream.item(.failure(.decode("Failed to decode CBOR sequence item: \(error)")), nil))
                            seq.buf.removeAll()
                            break decodeLoop
                        }
                    }
                    if pendingItems.isEmpty {
                        continue // fragment only — no complete item yet
                    }
                    return pendingItems.removeFirst()
                }

                // Scalar stream: every frame payload is a self-contained
                // CBOR value with optional per-chunk metadata.
                do {
                    guard let value = try CBOR.decode([UInt8](payload)) else {
                        return stream.item(.failure(.decode("Failed to decode CBOR chunk - decode returned nil")), nil)
                    }
                    return stream.item(.success(value), frame.meta)
                } catch {
                    return stream.item(.failure(.decode("Failed to decode CBOR chunk: \(error)")), nil)
                }

            case .log:
                return (.log(frame), nil)

            case .streamEnd:
                // The end of one stream. The response goes on until END.
                if let streamId = frame.streamId, let stream = streams[streamId], let cut = stream.endMidItem() {
                    return cut
                }
                continue

            case .end:
                // Every stream has ended by now: END with one open is refused
                // by the order check above.
                ended = true
                return nil

            case .err:
                guard let code = frame.errorCode, let message = frame.errorMessage else {
                    return protocolError("ERR frame missing required code or message")
                }
                let attributionClass: AttributionClass
                do { attributionClass = try frame.attributionClass() }
                catch { return protocolError("\(error)") }
                let argUrn: String?
                do { argUrn = try frame.attributionArgUrn() }
                catch { return protocolError("\(error)") }
                let hint: String?
                do { hint = try frame.errorHint() }
                catch { return protocolError("\(error)") }
                ended = true
                return (.data(.failure(.remoteError(code: code, attributionClass: attributionClass, message: message, argUrn: argUrn, hint: hint)), nil), nil)

            default:
                return protocolError("Unexpected frame type in response: \(frame.frameType)")
            }
        }
        // The response's frames stopped before its END: the peer call was
        // cancelled, or the connection ended. A cut-short response never
        // reads as complete.
        ended = true
        return (.data(.failure(.abandoned), nil), nil)
    }

    return PeerResponse(items: iterator)
}

/// Demux multiple input streams from a frame iterator into an InputPackage.
/// Groups frames by stream_id, yields an InputStream for each stream.
/// Used for incoming requests (cartridge receiving from host).
///
/// The dispatch regime (L16): the demux runs on its own thread and feeds each
/// stream's queue LIVE as frames arrive from the iterator — the handler
/// observes items incrementally while the producer is still emitting; input
/// is never buffered to completion. When `credit` is supplied, the demux
/// keeps per-stream credit windows (initialCredit + grants) and surfaces an
/// over-window chunk as a CREDIT_VIOLATION error of that stream alone, the
/// request going on (L12); every frame is checked in order with the proved
/// model first (`ReceivedFlow`, 12.4); handler
/// consumption emits batched grants (window/2) via each stream's
/// `InputGrantEmitter` (L10).
///
/// When a `liveFeedCtx` is supplied, incoming streams whose media URN is a
/// live-feed REFERENCE (13.2 §Reference Media) are intercepted here: their
/// small selector value is accumulated by the demux and never reaches the
/// handler, and on STREAM_END the feed is opened through the registered
/// providers and delivered as an UNBOUNDED SEQUENCE stream labeled with the
/// arg's stdin CONTENT urn — the live sibling of file-path resolution.
internal func demuxMultiStream(
    frameIterator: AnyIterator<Frame>,
    liveFeedCtx: LiveFeedContext? = nil,
    credit: InputCreditContext? = nil
) -> InputPackage {
    let streamsQueue = BlockingQueue<Result<InputStream, StreamError>>()

    Thread.detachNewThread {
        // Per-stream live channels: streamId → chunk queue.
        var streamChannels: [String: BlockingQueue<Result<(CBOR, StreamMeta?), StreamError>>] = [:]
        // Live-feed reference accumulators: streamId → (referenceUrn,
        // accumulated selector-value payloads). Resolved on STREAM_END: the
        // value is a small reference, never the data.
        var lfAccumulators: [String: (referenceUrn: String, chunks: [Data])] = [:]
        // Per-stream remaining credit windows (L10/L12). The window starts at
        // the negotiated initialCredit; handler consumption (grants) extends
        // it; a chunk arriving with the window at zero is a CREDIT_VIOLATION
        // that breaks that stream, and the request goes on. The demux itself
        // never blocks — accounting keeps control frames flowing regardless
        // of data pressure.
        var streamWindows: [String: CreditWindow] = [:]
        // Sequence-mode streams: streamId → item reassembly state (see
        // `SeqReassembly` — frame payloads are RFC 8742 fragments, decoded
        // at item granularity).
        var seqReassembly: [String: SeqReassembly] = [:]

        func finishAll() {
            for (_, queue) in streamChannels {
                queue.finish()
            }
            streamChannels.removeAll()
            streamsQueue.finish()
        }

        // Whether the frames stopped before END: the runtime finished the
        // request's queue because the request was cancelled, or the
        // connection ended. Every other way out of the loop is END, an ERR,
        // or an error already delivered.
        var cutShort = false
        // The call's frames are checked in order with the proved model (12.4).
        var flow = ReceivedFlow()
        loop: while true {
            guard let frame = frameIterator.next() else {
                cutShort = true
                break loop
            }
            if let violation = flow.receive(frame) {
                for (_, queue) in streamChannels {
                    queue.push(.failure(.protocolError(violation)))
                }
                streamsQueue.push(.failure(.protocolError(violation)))
                break loop
            }
            switch frame.frameType {
            case .streamStart:
                guard let streamId = frame.streamId else {
                    streamsQueue.push(.failure(.protocolError("STREAM_START missing stream_id")))
                    break loop
                }
                // A request stream is an argument, identified by its media URN
                // alone. One that names an output is a response stream where an
                // argument belongs: nothing of it is read as an argument.
                if let named = frame.outputUrn {
                    streamsQueue.push(.failure(.protocolError(
                        "request stream '\(streamId)' names an output ('\(named)'): an argument is identified by its media URN alone")))
                    break loop
                }
                let mediaUrn = frame.mediaUrn ?? "media:"
                // A live-feed reference: accumulate the selector value here
                // (it never reaches the handler) and resolve at STREAM_END.
                if let ctx = liveFeedCtx, ctx.isLiveFeed(mediaUrn) {
                    lfAccumulators[streamId] = (referenceUrn: mediaUrn, chunks: [])
                    continue
                }
                let chunkQueue = BlockingQueue<Result<(CBOR, StreamMeta?), StreamError>>()
                streamChannels[streamId] = chunkQueue

                var grants: InputGrantEmitter? = nil
                if let ctx = credit {
                    let window = CreditWindow(initialCredit: ctx.initialCredit)
                    streamWindows[streamId] = window
                    grants = InputGrantEmitter(
                        sender: ctx.sender,
                        rid: ctx.rid,
                        xid: ctx.xid,
                        streamId: streamId,
                        direction: .request,
                        window: window
                    )
                }
                if frame.isSequence == true {
                    seqReassembly[streamId] = SeqReassembly(fragmentGrants: grants)
                }

                // Try-then-flush-then-block (L10 deadlock-freedom rule): a
                // consumer about to block on an empty queue flushes its
                // pending sub-batch grants first — the producer may be
                // stalled waiting for exactly this credit.
                let streamGrants = grants
                let iterator = AnyIterator<Result<(CBOR, StreamMeta?), StreamError>> {
                    if let item = chunkQueue.tryPop(timeout: 0) {
                        return item
                    }
                    streamGrants?.flush()
                    return chunkQueue.dequeue()
                }
                let inputStream = InputStream(
                    mediaUrn: mediaUrn,
                    streamMeta: frame.meta,
                    rx: iterator,
                    unbounded: frame.isUnbounded,
                    grants: grants
                )
                streamsQueue.push(.success(inputStream))

            case .chunk:
                guard let streamId = frame.streamId else {
                    continue
                }
                // Live-feed reference accumulation: the demux consumes the
                // small selector value; it never reaches the handler.
                if lfAccumulators[streamId] != nil {
                    if let payload = frame.payload {
                        lfAccumulators[streamId]?.chunks.append(payload)
                    }
                    continue
                }
                guard let queue = streamChannels[streamId],
                      let payload = frame.payload else {
                    continue
                }

                // Credit-violation check (L12): a chunk arriving with nothing
                // left of its window is a CREDIT_VIOLATION: that stream is
                // broken and delivers the error to whoever reads it; the
                // request goes on.
                if let window = streamWindows[streamId], !window.arrive() {
                    queue.push(.failure(.protocolError(
                        "CREDIT_VIOLATION: chunk received beyond the granted window on stream \(streamId) (L12)"
                    )))
                    continue
                }

                // Verify checksum (MANDATORY)
                guard let expectedChecksum = frame.checksum else {
                    queue.push(.failure(.protocolError("CHUNK frame missing required checksum field")))
                    continue
                }
                let actualChecksum = Frame.computeChecksum(payload)
                if actualChecksum != expectedChecksum {
                    queue.push(.failure(.protocolError("Checksum mismatch: expected=\(expectedChecksum), actual=\(actualChecksum)")))
                    continue
                }

                if let seq = seqReassembly[streamId] {
                    // Sequence stream: the payload is a raw RFC 8742
                    // fragment. Buffer it and deliver at ITEM granularity
                    // (see `SeqReassembly`).
                    if seq.buf.isEmpty {
                        // First fragment of a new item carries the per-item
                        // metadata (emitListItem contract).
                        seq.itemMeta = frame.meta
                    } else {
                        // Continuation fragment: credit it back immediately —
                        // the handler grants one frame per consumed ITEM, so
                        // without this an item spanning more frames than the
                        // credit window could never finish arriving.
                        seq.fragmentGrants?.continued()
                    }
                    seq.buf.append(contentsOf: payload)
                    decodeLoop: while true {
                        do {
                            guard let (value, consumed) = try tryDecodeSequenceItem(seq.buf) else {
                                break decodeLoop // prefix — need more frames
                            }
                            seq.buf.removeFirst(consumed)
                            let meta = seq.itemMeta
                            seq.itemMeta = nil
                            queue.push(.success((value, meta)))
                            if seq.buf.isEmpty {
                                break decodeLoop
                            }
                        } catch {
                            queue.push(.failure(.decode("Failed to decode CBOR sequence item: \(error)")))
                            seq.buf.removeAll()
                            break decodeLoop
                        }
                    }
                } else {
                    // Scalar stream: every frame payload is a self-contained
                    // CBOR value (`write` wraps each piece as its own
                    // byteString) with optional per-chunk metadata.
                    do {
                        guard let value = try CBOR.decode([UInt8](payload)) else {
                            queue.push(.failure(.decode("Failed to decode CBOR chunk - decode returned nil")))
                            continue
                        }
                        queue.push(.success((value, frame.meta)))
                    } catch {
                        queue.push(.failure(.decode("Failed to decode CBOR chunk: \(error)")))
                    }
                }

            case .streamEnd:
                guard let streamId = frame.streamId else {
                    continue
                }
                // Live-feed reference ended — resolve: open the device
                // through the registered provider and deliver the unbounded
                // sequence stream (13.2 §Reference Media). A resolution
                // failure is fatal for the request: the op must never see a
                // mislabeled or silently-absent feed.
                if let accumulated = lfAccumulators.removeValue(forKey: streamId) {
                    guard let ctx = liveFeedCtx else { continue }
                    // Decode the accumulated payloads → selector bytes (the
                    // same value-decode contract as file paths).
                    var selectorBytes = Data()
                    for chunkPayload in accumulated.chunks {
                        if let value = try? CBOR.decode([UInt8](chunkPayload)) {
                            switch value {
                            case .byteString(let bytes): selectorBytes.append(contentsOf: bytes)
                            case .utf8String(let text): selectorBytes.append(Data(text.utf8))
                            default: selectorBytes.append(Data(value.encode()))
                            }
                        } else {
                            selectorBytes.append(chunkPayload)
                        }
                    }
                    do {
                        let feedStream = try ctx.resolve(
                            streamId: streamId,
                            referenceUrn: accumulated.referenceUrn,
                            selectorBytes: selectorBytes
                        )
                        streamsQueue.push(.success(feedStream))
                    } catch let error as StreamError {
                        streamsQueue.push(.failure(error))
                        break loop
                    } catch {
                        streamsQueue.push(.failure(.protocolError("\(error)")))
                        break loop
                    }
                    continue
                }
                // Sequence stream ending mid-item is a truncation — surface
                // it, never silently drop the partial item.
                if let seq = seqReassembly.removeValue(forKey: streamId), !seq.buf.isEmpty {
                    streamChannels[streamId]?.push(.failure(.decode(
                        "sequence stream ended mid-item: \(seq.buf.count) trailing bytes do not form a complete CBOR item"
                    )))
                }
                // Regular stream ended — close its live channel so the
                // handler's iteration completes.
                if let queue = streamChannels.removeValue(forKey: streamId) {
                    queue.finish()
                }

            case .end:
                // All streams done
                break loop

            case .err:
                // Error frame — propagate to all open streams AND the package.
                // Keep the peer's declared code/class/message structural
                // (docs/failure-taxonomy.md).
                guard let code = frame.errorCode, let message = frame.errorMessage else {
                    let failure = StreamError.protocolError("ERR frame missing required code or message")
                    for (_, queue) in streamChannels { queue.push(.failure(failure)) }
                    streamsQueue.push(.failure(failure))
                    break loop
                }
                let attributionClass: AttributionClass
                do { attributionClass = try frame.attributionClass() }
                catch {
                    let failure = StreamError.protocolError("\(error)")
                    for (_, queue) in streamChannels { queue.push(.failure(failure)) }
                    streamsQueue.push(.failure(failure))
                    break loop
                }
                let argUrn: String?
                do { argUrn = try frame.attributionArgUrn() }
                catch {
                    let failure = StreamError.protocolError("\(error)")
                    for (_, queue) in streamChannels { queue.push(.failure(failure)) }
                    streamsQueue.push(.failure(failure))
                    break loop
                }
                let hint: String?
                do { hint = try frame.errorHint() }
                catch {
                    let failure = StreamError.protocolError("\(error)")
                    for (_, queue) in streamChannels { queue.push(.failure(failure)) }
                    streamsQueue.push(.failure(failure))
                    break loop
                }
                let remote = StreamError.remoteError(code: code, attributionClass: attributionClass, message: message, argUrn: argUrn, hint: hint)
                for (_, queue) in streamChannels {
                    queue.push(.failure(remote))
                }
                streamsQueue.push(.failure(remote))
                break loop

            default:
                break // Ignore LOG, HEARTBEAT, etc.
            }
        }

        if cutShort {
            // Every open stream errors rather than ending, and so does the
            // package — finishing the queues alone reads as completion.
            for (_, queue) in streamChannels { queue.push(.failure(.abandoned)) }
            streamsQueue.push(.failure(.abandoned))
        }
        finishAll()
    }

    let streamsIterator = AnyIterator<Result<InputStream, StreamError>> {
        streamsQueue.dequeue()
    }
    return InputPackage(rx: streamsIterator)
}

// MARK: - Stream Chunk Type - REMOVED
// StreamChunk wrapper removed - handlers now receive bare Frame objects directly

// MARK: - Argument Types

/// Unified argument for cap invocation - arguments are identified by media_urn.
public struct CapArgumentValue: Sendable {
    /// Semantic identifier, e.g., "media:enc=utf8;model-spec"
    public let mediaUrn: String
    /// Value bytes (UTF-8 for text, raw for binary)
    public let value: Data

    public init(mediaUrn: String, value: Data) {
        self.mediaUrn = mediaUrn
        self.value = value
    }

    /// Create from a string value
    public static func fromString(mediaUrn: String, value: String) -> CapArgumentValue {
        guard let data = value.data(using: .utf8) else {
            fatalError("Failed to encode string as UTF-8: \(value)")
        }
        return CapArgumentValue(mediaUrn: mediaUrn, value: data)
    }

    /// Get the value as a UTF-8 string (fails for binary data)
    public func valueAsString() throws -> String {
        guard let str = String(data: value, encoding: .utf8) else {
            throw CartridgeRuntimeError.deserializationError("Value is not valid UTF-8")
        }
        return str
    }
}


// MARK: - PeerInvoker Protocol

/// Allows handlers to invoke caps on the peer (host).
///
/// This protocol enables bidirectional communication where a cartridge handler can
/// invoke caps on the host while processing a request.
///
/// The `call` method starts a peer invocation and returns a `PeerCall`.
/// The handler creates arg streams with `call.arg()`, writes data, then
/// calls `call.finish()` to get a `PeerResponse` with data + LOG frames.
public protocol PeerInvoker: Sendable {
    /// Start a peer call. Sends REQ, registers response channel.
    func call(capUrn: String) throws -> PeerCall

    /// Convenience: open call, write each arg's bytes, finish, return response.
    ///
    /// Returns a `PeerResponse`. Use `recv()` when the peer may emit
    /// diagnostics; plain collectors reject LOG frames.
    func callWithBytes(capUrn: String, args: [(mediaUrn: String, data: Data)]) throws -> PeerResponse
}

// Default implementation of callWithBytes
extension PeerInvoker {
    public func callWithBytes(capUrn: String, args: [(mediaUrn: String, data: Data)]) throws -> PeerResponse {
        let call = try self.call(capUrn: capUrn)
        for (mediaUrn, data) in args {
            let arg = call.arg(mediaUrn: mediaUrn)
            try arg.start(isSequence: false)
            // Blocking credit acquisition — this convenience is a sync API
            // used from handler threads (L9).
            try arg.blockingWrite(data)
            try arg.blockingClose()
        }
        return try call.finish()
    }
}

/// A no-op PeerInvoker that always returns an error.
/// Used when peer invocation is not supported (e.g., CLI mode).
public struct NoPeerInvoker: PeerInvoker {
    public init() {}

    public func call(capUrn: String) throws -> PeerCall {
        throw CartridgeRuntimeError.peerRequestError("Peer invocation not supported in this context")
    }
}

// MARK: - CliFrameSender

/// CLI-mode frame sender that extracts and writes raw content to stdout.
/// Used by OutputStream in CLI mode.
///
/// Supports NDJSON mode (default: true) which adds newlines after each emit,
/// matching Rust's CliStreamEmitter behavior.
final class CliFrameSender: FrameSender, @unchecked Sendable {
    private let stdoutHandle: FileHandle

    /// Whether to add newlines after each emit (NDJSON style)
    let ndjson: Bool

    /// The streams whose data is not printed: a command line has one standard
    /// output, and it carries the cap's main output. A stream that names an
    /// output is another output — recognised by naming it, not by what it
    /// carries, which may be the same type.
    private let unprintedLock = NSLock()
    private(set) var unprinted: Set<String> = []

    /// Create a new CLI sender with NDJSON formatting (newline after each emit)
    init() {
        self.stdoutHandle = FileHandle.standardOutput
        self.ndjson = true
    }

    /// Create a CLI sender with explicit ndjson setting
    init(ndjson: Bool) {
        self.stdoutHandle = FileHandle.standardOutput
        self.ndjson = ndjson
    }

    /// Create a CLI sender without NDJSON formatting
    static func withoutNdjson() -> CliFrameSender {
        return CliFrameSender(ndjson: false)
    }

    /// Whether `frame` opens a stream whose data is not printed: the stream
    /// of an output other than the cap's main one.
    func isUnprintedStart(_ frame: Frame) -> Bool {
        frame.frameType == .streamStart && frame.outputUrn != nil
    }

    func send(_ frame: Frame) throws {
        if isUnprintedStart(frame), let streamId = frame.streamId {
            unprintedLock.lock()
            unprinted.insert(streamId)
            unprintedLock.unlock()
            return
        }
        // In CLI mode, only handle CHUNK frames with payload
        // STREAM_START, STREAM_END are ignored
        guard frame.frameType == .chunk, let payload = frame.payload else {
            return
        }
        // A chunk of another output's stream is consumed without being
        // decoded or printed.
        if let streamId = frame.streamId {
            unprintedLock.lock()
            let skip = unprinted.contains(streamId)
            unprintedLock.unlock()
            if skip { return }
        }

        // Decode CBOR value from payload
        guard let value = try CBOR.decode([UInt8](payload)) else {
            throw CartridgeRuntimeError.protocolError("Failed to decode CBOR chunk payload")
        }

        // Extract and write raw content
        try extractAndWrite(value, to: stdoutHandle)

        // Add newline in NDJSON mode
        if ndjson {
            stdoutHandle.write(Data("\n".utf8))
        }
    }

    /// Recursively extract and write raw content from CBOR values
    /// Throws on unsupported types - no fallbacks
    private func extractAndWrite(_ value: CBOR, to handle: FileHandle) throws {
        switch value {
        case .byteString(let bytes):
            handle.write(Data(bytes))

        case .utf8String(let text):
            handle.write(Data(text.utf8))

        case .array(let items):
            // Emit each element's raw content
            for item in items {
                try extractAndWrite(item, to: handle)
            }

        case .map(let m):
            // Extract "value" field if present
            if let val = m[.utf8String("value")] {
                try extractAndWrite(val, to: handle)
            } else {
                // No value field - fail hard (no fallback)
                throw CartridgeRuntimeError.handlerError("Map in CLI output has no 'value' field")
            }

        default:
            // Unsupported type - fail hard (no fallback)
            throw CartridgeRuntimeError.handlerError("CLI output does not support CBOR type")
        }
    }
}


// MARK: - Process Memory Self-Reporting

/// Get this process's own physical memory footprint and RSS in MB.
/// Uses `proc_pid_rusage(getpid(), RUSAGE_INFO_V4)` which is always permitted,
/// even inside a macOS sandbox (the sandbox only blocks querying OTHER processes).
/// Returns `(footprintMb, rssMb)` or `nil` on failure.
func getOwnMemoryMb() -> (footprintMb: UInt64, rssMb: UInt64)? {
    var usage = rusage_info_v4()
    let result = withUnsafeMutablePointer(to: &usage) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
        }
    }
    guard result == 0 else { return nil }
    let footprintMb = UInt64(usage.ri_phys_footprint) / (1024 * 1024)
    let rssMb = UInt64(usage.ri_resident_size) / (1024 * 1024)
    return (footprintMb: footprintMb, rssMb: rssMb)
}

// MARK: - Frame Reader

/// What a heartbeat reply is made from. All of it is shared state behind
/// locks, so a reply can be built on any thread. (matches Rust
/// HeartbeatResponder)
struct HeartbeatResponder: @unchecked Sendable {
    let poolsCell: PoolsCell
    let dropCounters: DropCounters
    let stragglerCounters: StragglerCounters
    let liveFeedProviders: LiveFeedProviders

    /// The reply to one heartbeat probe — or the ERR that refuses it.
    func answer(_ frame: Frame) -> Frame {
        // The heartbeat is the capacity CONFIG channel: a probe may carry the
        // operator's desired `configured` values. The whole batch is
        // validated first — an unknown pool refuses it all with an ERR naming
        // it, and the probe gets that ERR instead of a reply, so the host's
        // awaited apply fails precisely rather than silently.
        if let desiredBytes = frame.desiredCapacityBytes {
            do {
                let desired = try decodeDesired(desiredBytes)
                poolsCell.lock.lock()
                defer { poolsCell.lock.unlock() }
                try poolsCell.pools!.applyDesired(desired)
            } catch {
                var errFrame = Frame.err(
                    id: frame.id,
                    code: "UNKNOWN_POOL",
                    attributionClass: .internal,
                    message: "desired capacities refused: \(error)"
                )
                errFrame.routingId = frame.routingId
                return errFrame
            }
        }
        // The host's stats pump combines this self-reported footprint with
        // its own measurement. `proc_pid_rusage(getpid())` works under the
        // cartridge sandbox, which blocks queries against *other* pids only.
        var response = Frame.heartbeat(id: frame.id)
        var meta: [String: CBOR] = [:]
        if let mem = getOwnMemoryMb() {
            meta["footprint_mb"] = .unsignedInt(mem.footprintMb)
            meta["rss_mb"] = .unsignedInt(mem.rssMb)
        } else {
            os_log(.error, log: cartridgeRuntimeLog,
                   "Cartridge pid %{public}d failed to self-sample memory (proc_pid_rusage returned non-zero) — heartbeat response will omit memory meta",
                   getpid())
        }
        // Protocol observability (L8): the dropped-frame total rides every
        // heartbeat so the host can surface it without a stats round-trip.
        // The benign straggler total rides alongside, under its own name —
        // stragglers are not drops. Capture-edge overruns (12.5 §Overrun)
        // ride under theirs — an overrun is declared loss at the capture
        // edge, never a dropped frame.
        meta["drops_total"] = .unsignedInt(dropCounters.total)
        meta["stragglers_total"] = .unsignedInt(stragglerCounters.total)
        meta["overruns_total"] = .unsignedInt(liveFeedProviders.overrunsTotal)
        // Mandatory: the host hard-errors on a reply without it (see
        // Pools.swift).
        poolsCell.lock.lock()
        let poolSnapshot = poolsCell.pools!.snapshot()
        poolsCell.lock.unlock()
        meta[metaPools] = .byteString([UInt8](encodePoolStates(poolSnapshot)))
        response.meta = meta
        return response
    }
}

/// One thing the frame reader passes to the main loop.
enum FrameReaderEvent: Sendable {
    /// A frame the host sent, in the order it was sent.
    case frame(Frame)
    /// The end of input: the host closed its end.
    case eof
    /// The input ended any other way: a read failed, or the writer a
    /// heartbeat reply went to was gone.
    case failed(Error)
}

/// The running frame reader: `stop()` tells it the main loop is gone.
final class FrameReaderHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    /// The main loop is gone: the reader stops at its next frame, answering
    /// nothing more.
    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }
}

/// Read the host's frames on a thread of their own, and answer its
/// heartbeats from there.
///
/// A HEARTBEAT ASKS WHETHER THE CARTRIDGE IS THERE, and the host gives it ten
/// seconds to say so. The reader queued each frame for the main loop, and the
/// main loop answered the probe when it reached it — after everything queued
/// ahead of it, and only while nothing the loop did kept it waiting.
///
/// The reader answers a heartbeat itself, straight to the writer, and passes
/// every frame — heartbeats included — to the main loop in the order it
/// arrived. `deliver` must never make the reader wait. Nothing between the
/// probe arriving and the reply leaving waits on the main loop or on a
/// handler.
///
/// What this does NOT claim: that the handlers are making progress. That is
/// what a request's own activity and stall tracking say. A heartbeat says the
/// process is alive and reading its input. (matches Rust spawn_frame_reader)
@discardableResult
func spawnFrameReader(
    reader: FrameReader,
    responder: HeartbeatResponder,
    output: FrameSender,
    deliver: @escaping @Sendable (FrameReaderEvent) -> Void
) -> FrameReaderHandle {
    let handle = FrameReaderHandle()
    let thread = Thread {
        while true {
            let frame: Frame
            do {
                guard let read = try reader.read() else {
                    deliver(.eof)
                    return
                }
                frame = read
            } catch {
                deliver(.failed(error))
                return
            }
            if handle.isStopped {
                return // The main loop is gone — shutting down
            }
            if frame.frameType == .heartbeat {
                do {
                    try output.send(responder.answer(frame))
                } catch {
                    deliver(.failed(error)) // The writer is gone — shutting down
                    return
                }
            }
            deliver(.frame(frame))
        }
    }
    thread.name = "capdag-frame-reader"
    thread.start()
    return handle
}

// MARK: - Payload Extraction

/// Extract the effective payload from a REQ frame.
///
/// If the content_type is "application/cbor", the payload is expected to be
/// CBOR arguments: `[{media_urn: string, value: bytes}, ...]`
/// The function extracts the value whose media_urn matches the cap's input type.
///
/// For other content types (or if content_type is nil), returns the raw payload.
///
/// - Parameters:
///   - payload: Raw payload bytes from the REQ frame
///   - contentType: Content-Type header from the REQ frame
///   - capUrn: The cap URN being invoked (used to determine expected input type)
/// - Returns: The effective payload bytes
/// - Throws: CartridgeRuntimeError if parsing fails or no matching argument found
/// Extract the effective payload from a REQ frame.
///
/// Mirrors capdag/src/bifaci/cartridge_runtime.rs::extract_effective_payload.
///
/// When `contentType` is "application/cbor", decode the CBOR arguments,
/// perform file-path auto-conversion (reading file bytes and relabeling
/// the arg's media_urn to the stdin source's target URN), validate that
/// at least one argument matches the cap's declared in= spec (unless the
/// cap takes media:void), and return the re-serialized CBOR array.
public func extractEffectivePayload(payload: Data, contentType: String?, cap: CapDefinition, isCliMode: Bool) throws -> Data {
    // Not CBOR arguments - return raw payload.
    guard contentType == "application/cbor" else {
        return payload
    }

    // Parse cap URN to get expected input media URN.
    let capUrnParsed: CSCapUrn
    do {
        capUrnParsed = try CSCapUrn.fromString(cap.urn)
    } catch {
        throw CartridgeRuntimeError.capUrnError("Invalid cap URN: \(error.localizedDescription)")
    }
    let expectedInput = capUrnParsed.getInSpec()
    let expectedMediaUrn = try? CSMediaUrn.fromString(expectedInput)

    // Build arg-definition lookup: parsed CSMediaUrn -> (stdin_target, is_sequence).
    struct ArgDefInfo {
        let urn: CSMediaUrn
        let stdinTarget: String?
        let isSequence: Bool
    }
    var argDefs: [ArgDefInfo] = []
    for a in cap.args {
        guard let parsed = try? CSMediaUrn.fromString(a.mediaUrn) else { continue }
        var stdinTarget: String? = nil
        for s in a.sources {
            if case .stdin(let target) = s {
                stdinTarget = target
                break
            }
        }
        argDefs.append(ArgDefInfo(urn: parsed, stdinTarget: stdinTarget, isSequence: a.isSequence))
    }

    // Parse the CBOR payload as an array of argument maps.
    guard let decoded = try CBOR.decode([UInt8](payload)) else {
        throw CartridgeRuntimeError.deserializationError("Failed to parse CBOR arguments")
    }
    guard case .array(var arguments) = decoded else {
        throw CartridgeRuntimeError.deserializationError("CBOR arguments must be an array")
    }

    // File-path auto-conversion.
    let filePathBase = try CSMediaUrn.fromString("media:file-path")

    for (idx, arg) in arguments.enumerated() {
        guard case .map(var argMap) = arg else { continue }
        var urnStr: String? = nil
        var value: CBOR? = nil
        for (k, v) in argMap {
            if case .utf8String(let key) = k {
                if key == "media_urn", case .utf8String(let s) = v { urnStr = s }
                else if key == "value" { value = v }
            }
        }
        guard let urnStr = urnStr, let value = value else { continue }
        let argUrn: CSMediaUrn
        do {
            argUrn = try CSMediaUrn.fromString(urnStr)
        } catch {
            throw CartridgeRuntimeError.handlerError("Invalid argument media URN '\(urnStr)': \(error.localizedDescription)")
        }
        // An arg that arrived is a value: it satisfies the file-path type, or not.
        if !argUrn.satisfies(filePathBase) { continue }

        // Look up the cap's arg definition by URN equivalence (NOT string compare).
        var matched: ArgDefInfo? = nil
        for ad in argDefs {
            if ad.urn.isEquivalent(to: argUrn) {
                matched = ad
                break
            }
        }
        guard let matchedInfo = matched else { continue }
        guard let stdinTarget = matchedInfo.stdinTarget else { continue }

        let paths = try expandFilePathValue(value: value, urnStr: urnStr, isCliMode: isCliMode)

        if !matchedInfo.isSequence {
            if paths.count != 1 {
                throw CartridgeRuntimeError.handlerError(
                    "File-path arg '\(urnStr)' declared is_sequence=false resolved to \(paths.count) files; "
                    + "expected exactly 1. CLI-mode dispatch should have iterated the handler "
                    + "across the expanded files before calling the runtime."
                )
            }
            let url = URL(fileURLWithPath: paths[0])
            let fileBytes: Data
            do {
                fileBytes = try Data(contentsOf: url)
            } catch {
                throw CartridgeRuntimeError.handlerError("Failed to read file '\(paths[0])': \(error.localizedDescription)")
            }
            replaceArgValue(&argMap, newValue: .byteString([UInt8](fileBytes)), newUrn: stdinTarget)
        } else {
            var items: [CBOR] = []
            for p in paths {
                let url = URL(fileURLWithPath: p)
                do {
                    let data = try Data(contentsOf: url)
                    items.append(.byteString([UInt8](data)))
                } catch {
                    throw CartridgeRuntimeError.handlerError("Failed to read file '\(p)': \(error.localizedDescription)")
                }
            }
            replaceArgValue(&argMap, newValue: .array(items), newUrn: stdinTarget)
        }
        arguments[idx] = .map(argMap)
    }

    // Validate: at least ONE argument must match the cap's declared in=spec,
    // unless the cap takes no input (in=media:void).
    let voidUrn = try CSMediaUrn.fromString("media:void")
    let isVoidInput: Bool = {
        guard let exp = expectedMediaUrn else { return false }
        return exp.isEquivalent(to: voidUrn)
    }()

    if !isVoidInput {
        var validTargets: [CSMediaUrn] = []
        if let exp = expectedMediaUrn {
            validTargets.append(exp)
        }
        for ad in argDefs {
            if let t = ad.stdinTarget, let parsed = try? CSMediaUrn.fromString(t) {
                validTargets.append(parsed)
            }
        }

        var foundMatchingArg = false
        outer: for arg in arguments {
            guard case .map(let argMap) = arg else { continue }
            for (k, v) in argMap {
                if case .utf8String(let key) = k, key == "media_urn", case .utf8String(let s) = v {
                    guard let argUrn = try? CSMediaUrn.fromString(s) else { continue }
                    for target in validTargets {
                        if argUrn.isComparable(to: target) {
                            foundMatchingArg = true
                            break outer
                        }
                    }
                }
            }
        }

        if !foundMatchingArg {
            throw CartridgeRuntimeError.deserializationError(
                "No argument found matching expected input media type '\(expectedInput)' in CBOR arguments"
            )
        }
    }

    // After file-path conversion and validation, return the full CBOR array.
    let modified = CBOR.array(arguments)
    return Data(modified.encode())
}

/// Replace an argument map's "value" and "media_urn" entries in place.
///
/// Mirrors capdag/src/bifaci/cartridge_runtime.rs::replace_arg_value.
func replaceArgValue(_ argMap: inout [CBOR: CBOR], newValue: CBOR, newUrn: String) {
    argMap[.utf8String("value")] = newValue
    argMap[.utf8String("media_urn")] = .utf8String(newUrn)
}

/// Expand a file-path arg value into a concrete list of filesystem paths.
///
/// Mirrors capdag/src/bifaci/cartridge_runtime.rs::expand_file_path_value.
///
/// The incoming value may be:
///   - byteString/utf8String containing a single path or a single glob pattern
///   - array of byteString/utf8String items, each a path or a glob (CBOR mode only)
///
/// Globs (detected via `*`, `?`, or `[`) are expanded and the results filtered
/// to regular files. Literal paths must exist and point at a regular file.
/// Returns at least one path on success; empty matches fail hard so the caller
/// never has to guard against a silently-empty list.
func expandFilePathValue(value: CBOR, urnStr: String, isCliMode: Bool) throws -> [String] {
    var rawPaths: [String] = []
    switch value {
    case .byteString(let bytes):
        rawPaths = [String(decoding: bytes, as: UTF8.self)]
    case .utf8String(let s):
        rawPaths = [s]
    case .array(let arr):
        if isCliMode {
            throw CartridgeRuntimeError.handlerError(
                "File-path arg '\(urnStr)' received a CBOR Array value in CLI mode; "
                + "CLI dispatch must expand globs before calling into the runtime"
            )
        }
        for item in arr {
            switch item {
            case .utf8String(let s): rawPaths.append(s)
            case .byteString(let b): rawPaths.append(String(decoding: b, as: UTF8.self))
            default:
                throw CartridgeRuntimeError.handlerError(
                    "File-path arg '\(urnStr)' array contained an unsupported CBOR item"
                )
            }
        }
    default:
        throw CartridgeRuntimeError.handlerError(
            "File-path arg '\(urnStr)' value must be Bytes, Text, or (CBOR mode) Array"
        )
    }

    let fileManager = FileManager.default
    var resolved: [String] = []
    for raw in rawPaths {
        let isGlob = raw.contains("*") || raw.contains("?") || raw.contains("[")
        if isGlob {
            // Validate bracket balance.
            var bracketCount = 0
            for ch in raw {
                if ch == "[" { bracketCount += 1 }
                else if ch == "]" {
                    bracketCount -= 1
                    if bracketCount < 0 {
                        throw CartridgeRuntimeError.handlerError("Invalid glob pattern '\(raw)': unmatched ']'")
                    }
                }
            }
            if bracketCount != 0 {
                throw CartridgeRuntimeError.handlerError("Invalid glob pattern '\(raw)': unclosed '['")
            }
            let matches = Glob(pattern: raw)
            let before = resolved.count
            for m in matches {
                var isDir: ObjCBool = false
                if fileManager.fileExists(atPath: m, isDirectory: &isDir), !isDir.boolValue {
                    resolved.append(m)
                }
            }
            if resolved.count == before {
                throw CartridgeRuntimeError.handlerError("No files matched glob pattern '\(raw)'")
            }
        } else {
            var isDir: ObjCBool = false
            if !fileManager.fileExists(atPath: raw, isDirectory: &isDir) {
                throw CartridgeRuntimeError.handlerError("File not found: '\(raw)'")
            }
            if isDir.boolValue {
                throw CartridgeRuntimeError.handlerError("Path is not a regular file: '\(raw)'")
            }
            resolved.append(raw)
        }
    }
    return resolved
}

/// Compute per-iteration CBOR argument payloads for a CLI invocation.
///
/// Mirrors capdag/src/bifaci/cartridge_runtime.rs::build_cli_foreach_iterations.
public func buildCliForeachIterations(rawPayload: Data, cap: CapDefinition) throws -> [Data] {
    let filePathBase = try CSMediaUrn.fromString("media:file-path")

    guard let decoded = try CBOR.decode([UInt8](rawPayload)) else {
        throw CartridgeRuntimeError.deserializationError("Failed to parse CBOR arguments")
    }
    guard case .array(let arguments) = decoded else {
        throw CartridgeRuntimeError.deserializationError("CBOR arguments must be an array")
    }

    struct ArgDefShort {
        let urn: CSMediaUrn
        let isSequence: Bool
    }
    var argDefs: [ArgDefShort] = []
    for a in cap.args {
        if let parsed = try? CSMediaUrn.fromString(a.mediaUrn) {
            argDefs.append(ArgDefShort(urn: parsed, isSequence: a.isSequence))
        }
    }

    var iterable: (Int, [String])? = nil
    for (idx, arg) in arguments.enumerated() {
        guard case .map(let argMap) = arg else { continue }
        var urnStr: String? = nil
        var value: CBOR? = nil
        for (k, v) in argMap {
            if case .utf8String(let key) = k {
                if key == "media_urn", case .utf8String(let s) = v { urnStr = s }
                else if key == "value" { value = v }
            }
        }
        guard let urnStr = urnStr, let value = value else { continue }
        let argUrn: CSMediaUrn
        do {
            argUrn = try CSMediaUrn.fromString(urnStr)
        } catch {
            throw CartridgeRuntimeError.handlerError("Invalid argument media URN '\(urnStr)': \(error.localizedDescription)")
        }
        if !argUrn.satisfies(filePathBase) { continue }

        var isSeq = false
        for ad in argDefs {
            if ad.urn.isEquivalent(to: argUrn) {
                isSeq = ad.isSequence
                break
            }
        }
        if isSeq { continue }

        let paths = try expandFilePathValue(value: value, urnStr: urnStr, isCliMode: true)
        if paths.count <= 1 { continue }

        if iterable != nil {
            throw CartridgeRuntimeError.handlerError(
                "Multiple file-path arguments with is_sequence=false each resolved to more than one file; "
                + "the ForEach axis is ambiguous. Declare at most one such arg as scalar, or mark "
                + "additional args as is_sequence=true."
            )
        }
        iterable = (idx, paths)
    }

    guard let (idx, paths) = iterable else {
        return [rawPayload]
    }

    var out: [Data] = []
    for path in paths {
        var argsForIter = arguments
        if case .map(var m) = argsForIter[idx] {
            m[.utf8String("value")] = .utf8String(path)
            argsForIter[idx] = .map(m)
        }
        let wrapped = CBOR.array(argsForIter)
        out.append(Data(wrapped.encode()))
    }
    return out
}


// MARK: - Handler Type

/// Handler function type for Frame-based streaming.
///
/// Handlers receive bare CBOR Frame objects for both input arguments and peer responses.
/// No wrapper types - frames are delivered directly as they arrive.
/// Handler has full streaming control - decides when to consume frames and when to produce output.
///
/// Input frames: STREAM_START, CHUNK, STREAM_END, END (request arguments)
/// Peer response frames: STREAM_START, CHUNK, STREAM_END, END, ERR (from PeerInvoker)
///
/// Handler processes frames and emits output via CborStreamEmitter.
/// Handler signature for cap invocations.
// =============================================================================
// OP-BASED HANDLER SYSTEM — handlers implement Ops.Op<Void>
// =============================================================================

/// Bundles capdag I/O for WetContext. Op handlers extract this from WetContext
/// to access streaming input, output, and peer invocation.
public final class CborRequest: @unchecked Sendable {
    private let _inputLock = NSLock()
    private var _inputPackage: InputPackage?
    let outputs: ResponseOutputs
    private let _peer: any PeerInvoker
    private let _network: NetworkAccess

    /// A request that has the one output `output` is: nothing is known of the
    /// cap it is for.
    public convenience init(input: InputPackage, output: OutputStream, peer: any PeerInvoker, network: NetworkAccess) {
        self.init(input: input, outputs: .undeclared(output), peer: peer, network: network)
    }

    /// A request that answers on the declared outputs of its cap.
    init(input: InputPackage, outputs: ResponseOutputs, peer: any PeerInvoker, network: NetworkAccess) {
        _inputPackage = input
        self.outputs = outputs
        _peer = peer
        _network = network
    }

    /// Take the input package. Can only be called once — second call throws.
    public func takeInput() throws -> InputPackage {
        _inputLock.lock()
        defer { _inputLock.unlock() }
        guard let pkg = _inputPackage else {
            throw CartridgeRuntimeError.protocolError("Input already consumed")
        }
        _inputPackage = nil
        return pkg
    }

    /// The main output's stream: the output whose media URN is the cap URN's `out=`.
    public func output() -> OutputStream { outputs.main.stream }

    /// The stream of the declared output `mediaUrn` identifies (tagged-URN
    /// equivalence). The main output's URN gives the same stream as
    /// `output()`. A URN the cap does not declare is
    /// `CartridgeRuntimeError.unknownOutput`.
    public func output(for mediaUrn: String) throws -> OutputStream {
        try outputs.stream(for: mediaUrn)
    }

    public func peer() -> any PeerInvoker { _peer }

    /// The host's live network policy (12.2 §Policy). Code that reaches the
    /// network asks it before every call; it reads the runtime's current
    /// policy, never one taken when this request was dispatched.
    public func network() -> NetworkAccess { _network }
}

// MARK: - Response Outputs

/// The outputs a request answers on (13.2 §Outputs), before any stream is
/// open: for each, what it is, the label its STREAM_START carries, the output
/// it names, and whether it is sent when the handler never wrote to it.
///
/// A cap answers with one stream per output its definition declares. The
/// stream of its main output names none — it is the cap's answer; the stream
/// of another output names the output it is (STREAM_START key 21).
struct ResponseOutputPlan: Sendable {
    struct Output: Sendable {
        /// The output's media URN: its identity, and — for an output other
        /// than the main one — what its STREAM_START names.
        let urn: String
        /// What its STREAM_START carries as the data's type, unless its
        /// handler states a narrower label.
        let label: String
        /// What a label its handler states is held to.
        let rule: LabelRule
        /// The output it names: nil for the main output.
        let names: String?
        /// What a failure names the output by: its declared name, or its
        /// media URN for the void `out=` of a cap that declares no output.
        let name: String
        /// Whether the cap requires this output. When the handler returns
        /// without writing to it, a required sequence is sent empty (a
        /// sequence of no items); a required single value fails the request,
        /// since an empty value is not known to be of the output's type; an
        /// optional output is not sent — it did not fire.
        let required: Bool
        /// The declared cardinality: whether a required output never written
        /// is an empty sequence or a missing value.
        let isSequence: Bool
    }

    let capUrn: String
    /// What a failure names the cartridge serving the cap by: its manifest's
    /// name.
    let implementation: String
    let main: Output
    let others: [Output]

    /// The outputs of `capUrn` as `definition` declares them: the definition
    /// the runtime serves the request's cap with (`definitionFor`), the
    /// runtime's own for its built-in caps and the manifest's for every other.
    /// `implementation` is what a failure names the cartridge by.
    ///
    /// The main output's default label is the one the cap URN's effect derives
    /// (`deriveResponseMedia`) and it names no output; another output's is its
    /// own media URN, or the cap's declared input when it carries the input,
    /// and it names itself. Each holds what its handler states of it to its
    /// `LabelRule`. A cap whose `out=` is void has no output: its main stream
    /// exists for progress and logs, and is never opened on the handler's
    /// behalf.
    static func forCap(_ capUrn: String, definition: CapDefinition, implementation: String) throws -> ResponseOutputPlan {
        let cap: CSCapUrn
        do {
            cap = try CSCapUrn.fromString(capUrn)
        } catch {
            throw CartridgeRuntimeError.capUrnError("'\(capUrn)': \(error.localizedDescription)")
        }
        func parse(_ urn: String) throws -> CSMediaUrn {
            do {
                return try CSMediaUrn.fromString(urn)
            } catch {
                throw CartridgeRuntimeError.handlerError(
                    "cap '\(capUrn)' declares an output that is not a media URN ('\(urn)'): \(error.localizedDescription)")
            }
        }
        let declaredMain = definition.mainOutput()
        let outSpec = cap.getOutSpec()
        let outIsVoid = try parse(outSpec).isEquivalent(to: try parse("media:void"))

        let main: Output
        if let declaredMain {
            _ = try parse(declaredMain.mediaUrn)
            main = Output(
                urn: declaredMain.mediaUrn,
                label: try deriveResponseMedia(capUrn: capUrn),
                rule: LabelRule.forMainOutput(cap),
                names: nil,
                name: declaredMain.name,
                required: !declaredMain.optional,
                isSequence: declaredMain.isSequence
            )
        } else if outIsVoid {
            main = Output(
                urn: outSpec,
                label: try deriveResponseMedia(capUrn: capUrn),
                rule: LabelRule.forMainOutput(cap),
                names: nil,
                name: outSpec,
                required: false,
                isSequence: false
            )
        } else {
            throw CartridgeRuntimeError.handlerError(
                "the definition of cap '\(definition.urn)' declares no output for its out= '\(outSpec)'")
        }

        var others: [Output] = []
        for output in definition.outputs {
            if let declaredMain, declaredMain.mediaUrn == output.mediaUrn { continue }
            _ = try parse(output.mediaUrn)
            let carriesInput = output.carries == .input
            others.append(Output(
                urn: output.mediaUrn,
                label: carriesInput ? cap.getInSpec() : output.mediaUrn,
                rule: carriesInput ? .fixed : .within(output: output.mediaUrn),
                names: output.mediaUrn,
                name: output.name,
                required: !output.optional,
                isSequence: output.isSequence
            ))
        }
        return ResponseOutputPlan(capUrn: capUrn, implementation: implementation, main: main, others: others)
    }

    /// The outputs with a stream each: `open` builds one stream from the label
    /// its STREAM_START carries.
    func open(_ makeStream: (String) -> OutputStream) -> ResponseOutputs {
        func opened(_ output: Output) -> ResponseOutputs.Output {
            var stream = makeStream(output.label).withLabelRule(output.rule)
            if let names = output.names {
                stream = stream.namingOutput(names)
            }
            return ResponseOutputs.Output(
                urn: try! CSMediaUrn.fromString(output.urn),
                name: output.name,
                required: output.required,
                isSequence: output.isSequence,
                stream: stream
            )
        }
        return ResponseOutputs(capUrn: capUrn, implementation: implementation, main: opened(main), others: others.map(opened))
    }
}

/// The outputs of the cap a request is for: its main output and every other
/// output its definition declares, each with a stream of its own.
final class ResponseOutputs: @unchecked Sendable {
    final class Output: @unchecked Sendable {
        let urn: CSMediaUrn
        let name: String
        let required: Bool
        let isSequence: Bool
        let stream: OutputStream

        init(urn: CSMediaUrn, name: String, required: Bool, isSequence: Bool, stream: OutputStream) {
            self.urn = urn
            self.name = name
            self.required = required
            self.isSequence = isSequence
            self.stream = stream
        }
    }

    let capUrn: String
    /// What a failure names the cartridge serving the cap by.
    let implementation: String
    let main: Output
    let others: [Output]

    init(capUrn: String, implementation: String, main: Output, others: [Output]) {
        self.capUrn = capUrn
        self.implementation = implementation
        self.main = main
        self.others = others
    }

    /// The outputs of `capUrn` as `definition` declares them, each on the
    /// stream `open` builds from its label.
    static func forCap(_ capUrn: String, definition: CapDefinition, implementation: String, open: (String) -> OutputStream) throws -> ResponseOutputs {
        try ResponseOutputPlan.forCap(capUrn, definition: definition, implementation: implementation).open(open)
    }

    /// One undeclared output on a stream built elsewhere: what a request has
    /// when it is made from a bare stream. Nothing is known of the output, so
    /// nothing is sent for it unless the handler writes.
    static func undeclared(_ stream: OutputStream) -> ResponseOutputs {
        ResponseOutputs(
            capUrn: "",
            implementation: "",
            main: Output(urn: try! CSMediaUrn.fromString("media:"), name: "media:", required: false, isSequence: false, stream: stream),
            others: []
        )
    }

    /// The stream of the output `mediaUrn` identifies, by tagged-URN
    /// equivalence — the way an input stream is found.
    func stream(for mediaUrn: String) throws -> OutputStream {
        let unknown = CartridgeRuntimeError.unknownOutput(capUrn: capUrn, output: mediaUrn)
        guard let wanted = try? CSMediaUrn.fromString(mediaUrn) else { throw unknown }
        guard let output = ([main] + others).first(where: { $0.urn.isEquivalent(to: wanted) }) else { throw unknown }
        return output.stream
    }

    /// End every output once the handler has returned successfully: a stream
    /// the handler wrote to is closed; a required sequence it never wrote to
    /// is opened and closed empty; an optional output it never wrote to sends
    /// nothing. A required single value it never wrote to fails the request,
    /// before any output is closed: an empty value is not known to be of the
    /// output's type.
    func finish() throws {
        if let missing = ([main] + others).first(where: { $0.required && !$0.isSequence && !$0.stream.isStarted }) {
            throw CartridgeRuntimeError.handlerError(
                "\(implementation) did not give its output '\(missing.name)', which \(capUrn) requires as one value")
        }
        for output in [main] + others {
            if !output.stream.isStarted {
                if !output.required { continue }
                try output.stream.start(isSequence: true)
            }
            try output.stream.blockingClose()
        }
    }
}

/// WetContext key for the CborRequest object.
public let WET_KEY_REQUEST: String = "request"

/// Factory that creates a fresh AnyOp<Void> per invocation.
/// Matches Rust's `Arc<dyn Fn() -> Box<dyn Op<()>> + Send + Sync>`.
public typealias OpFactory = @Sendable () -> AnyOp<Void>

/// Standard identity handler — pure passthrough. Forwards all input chunks to output.
public struct IdentityOp: Op, Sendable {
    public typealias Output = Void
    public init() {}
    public func perform(dry: DryContext, wet: WetContext) async throws {
        let req = try wet.getRequired(CborRequest.self, for: WET_KEY_REQUEST)
        let input = try req.takeInput()
        try req.output().start(isSequence: false)
        for streamResult in input {
            let stream = try streamResult.get()
            for chunkResult in stream {
                let (chunk, _) = try chunkResult.get()
                try await req.output().emitCbor(chunk)
            }
        }
    }
    public func metadata() -> OpMetadata {
        OpMetadata.builder("IdentityOp").description("Pure passthrough — forwards all input to output").build()
    }
}

/// The handler of a live output's `opened_by` cap (13.2 §Live outputs): its
/// call is given the output's selector record under the output's reference
/// and the content to write on its main input. The output is opened with the
/// selector, given each item of the main input as it comes, and the call
/// gives nothing (`media:void`); an output that fails fails the call, naming
/// it. (matches Rust LiveOutputOp)
public struct LiveOutputOp: Op, Sendable {
    public typealias Output = Void
    let reference: String
    let opener: LiveOutputOpener

    public init(reference: String, opener: @escaping LiveOutputOpener) {
        self.reference = reference
        self.opener = opener
    }

    private func failed(_ what: String) -> CartridgeRuntimeError {
        .handlerError("live output '\(reference)': \(what)")
    }

    public func perform(dry: DryContext, wet: WetContext) async throws {
        let req = try wet.getRequired(CborRequest.self, for: WET_KEY_REQUEST)
        let input = try req.takeInput()
        // The selector and the content come as two streams, in either order;
        // the content is held, unread, until the selector has come. The
        // selector is the stream labelled with a live reference: what a live
        // output takes is never one.
        var content: InputStream?
        var selector: LiveFeedSelector?
        while content == nil || selector == nil {
            guard let next = input.nextStream() else {
                throw failed("its call ended before both its selector and its content came")
            }
            let stream: InputStream
            do {
                stream = try next.get()
            } catch {
                throw failed("\(error)")
            }
            let urn = try CSMediaUrn.fromString(stream.mediaUrn)
            if CSMediaUrnIsLiveFeed(urn.toString()) {
                if selector != nil {
                    throw failed("its call gives a second selector, under '\(urn.toString())'")
                }
                let record: Data
                switch try stream.collectValue() {
                case .utf8String(let text): record = Data(text.utf8)
                case .byteString(let bytes): record = Data(bytes)
                case let other: throw failed("its selector is \(other), not a selector record")
                }
                do {
                    selector = try LiveFeedSelector.parse(record)
                } catch {
                    throw failed("\(error)")
                }
            } else if content != nil {
                throw failed("its call gives a second content stream, '\(urn.toString())'")
            } else {
                content = stream
            }
        }
        var chunks = content!.makeIterator()
        var broken: Error?
        let items = AnyIterator<[UInt8]> {
            guard broken == nil, let next = chunks.next() else { return nil }
            switch next {
            case .failure(let error):
                broken = error
                return nil
            case .success(let (value, _)):
                switch value {
                case .byteString(let bytes): return bytes
                case .utf8String(let text): return Array(text.utf8)
                default: return value.encode()
                }
            }
        }
        do {
            try opener(selector!, items)
        } catch {
            throw failed("\(error)")
        }
        if let broken {
            throw failed("\(broken)")
        }
    }

    public func metadata() -> OpMetadata {
        OpMetadata.builder("LiveOutputOp").description("Writes the items a run gives to a live output the cartridge opens").build()
    }
}

/// Standard discard handler — terminal morphism. Drains all input, produces nothing.
public struct DiscardOp: Op, Sendable {
    public typealias Output = Void
    public init() {}
    public func perform(dry: DryContext, wet: WetContext) async throws {
        let req = try wet.getRequired(CborRequest.self, for: WET_KEY_REQUEST)
        let input = try req.takeInput()
        for streamResult in input {
            let stream = try streamResult.get()
            for chunkResult in stream {
                _ = try chunkResult.get()
            }
        }
    }
    public func metadata() -> OpMetadata {
        OpMetadata.builder("DiscardOp").description("Terminal morphism — drains all input, produces nothing").build()
    }
}

/// Default adapter selection handler — claims nothing, and ends with an empty
/// END.
///
/// This is the standard default for cartridges that do not inspect file content.
/// Cartridges that provide content inspection override this by registering their
/// own handler for CSCapAdapterSelection.
///
/// The cap's output is optional, and an empty END (the output not fired) is the
/// one way to say "no claim". An answer that fires names at least one claim: a
/// stream with no body, `{"media_urns": []}`, or anything that is not
/// `{"media_urns": [...]}` holding strings is an error to the host.
public struct AdapterSelectionOp: Op, Sendable {
    public typealias Output = Void
    public init() {}
    public func perform(dry: DryContext, wet: WetContext) async throws {
        let req = try wet.getRequired(CborRequest.self, for: WET_KEY_REQUEST)
        let input = try req.takeInput()
        // Drain all input — we don't inspect it in the default handler
        for streamResult in input {
            let stream = try streamResult.get()
            for chunkResult in stream {
                _ = try chunkResult.get()
            }
        }
        // No claim: the optional output does not fire, and the request ends
        // with an empty END.
    }
    public func metadata() -> OpMetadata {
        OpMetadata.builder("AdapterSelectionOp").description("Default adapter selection — claims nothing, ending with an empty END").build()
    }
}

/// Whether a request is the host's identity check (CAP_IDENTITY), the one
/// request a cartridge serves before it has a policy (12.3).
func isIdentityRequest(_ capUrn: String) -> Bool {
    guard let identity = try? CSCapUrn.fromString(CSCapIdentity) else {
        fatalError("BUG: CAP_IDENTITY constant '\(CSCapIdentity)' is invalid")
    }
    guard let requested = try? CSCapUrn.fromString(capUrn) else { return false }
    return identity.isEquivalent(requested)
}

/// Dispatch an AnyOp<Void> with a CborRequest via WetContext.
/// Bridges sync handler threads to async Op.perform via DispatchSemaphore + Task.
/// On success, ends every output (`ResponseOutputs.finish`); a handler that
/// failed gets nothing sent on its behalf.
func dispatchOp(op: AnyOp<Void>, input: InputPackage, outputs: ResponseOutputs, peer: any PeerInvoker, network: NetworkAccess) throws {
    let req = CborRequest(input: input, outputs: outputs, peer: peer, network: network)
    let dry = DryContext()
    let wet = WetContext()
    wet.insertRef(req, for: WET_KEY_REQUEST)

    // Use a class wrapper so Task can capture it as @Sendable (Swift 6 requirement)
    final class ErrorHolder: @unchecked Sendable { var error: Error? = nil }
    let holder = ErrorHolder()
    let sema = DispatchSemaphore(value: 0)
    // What the handler logs, and the child tasks it starts, is this
    // request's LOG frames (CartridgeLog.swift).
    let logs = req.output().progressSender()
    Task { [holder, sema] in
        do {
            _ = try await CartridgeLog.$request.withValue(logs) {
                try await op.perform(dry: dry, wet: wet)
            }
        } catch {
            holder.error = error
        }
        sema.signal()
    }
    sema.wait()

    if let err = holder.error {
        throw err
    }
    // End every output on success — each flushes any coalesced tail before
    // its STREAM_END (blocking variant: dispatchOp is a sync bridge). A
    // required single value the handler never wrote to fails the request.
    try outputs.finish()
}

// MARK: - Internal: Pending Peer Request

/// Internal struct to track pending peer requests (cartridge invoking host caps).
/// Now uses AsyncStream continuation to forward frames instead of condition variables.
private struct PendingPeerRequest {
    let continuation: AsyncStream<Frame>.Continuation
    var isComplete: Bool
    let originRequestId: MessageId
}

// MARK: - Internal: PeerInvokerImpl

/// Implementation of PeerInvoker that sends REQ frames to the host.
/// Spawns a background task that forwards response frames via FrameQueue.
@available(macOS 10.15.4, iOS 13.4, *)
/// ChannelFrameSender implementation for sending frames from PeerInvokerImpl and OutputStream.
/// This is the runtime's single output serialization point — the Swift
/// counterpart of the Rust writer thread. It applies SeqAssigner to every
/// outbound frame and, per L4, enforces the WRITER TERMINAL
/// GATE: once a flow's END/ERR has been written, any later flow frame for the
/// same FlowKey is post-terminal — dropped and counted, never written. Gating
/// at the single point where wire order is decided deterministically closes
/// every detached-sender race (ProgressSender, keepalive tickers).
///
/// A send on a closed/dead writer is a counted channel_closed drop (L8),
/// never a silent loss.
@available(macOS 10.15.4, iOS 13.4, *)
final class ChannelFrameSender: FrameSender, @unchecked Sendable {
    private let writer: FrameWriter
    private let writerLock: NSLock
    private let seqAssigner: SeqAssigner
    /// Flows whose terminal has been written (L4). Guarded by writerLock.
    private let terminated: TerminatedFlows
    /// Process-wide dropped-frame accounting (L8). Drops mean something
    /// went wrong.
    private let drops: DropCounters
    /// Benign post-terminal stragglers suppressed by the gate (L4) — the
    /// expected teardown race, never drops.
    private let stragglers: StragglerCounters

    init(
        writer: FrameWriter,
        writerLock: NSLock,
        seqAssigner: SeqAssigner,
        drops: DropCounters,
        stragglers: StragglerCounters
    ) {
        self.writer = writer
        self.writerLock = writerLock
        self.seqAssigner = seqAssigner
        self.terminated = TerminatedFlows(cap: 1024)
        self.drops = drops
        self.stragglers = stragglers
    }

    func send(_ frame: Frame) throws {
        writerLock.lock()
        defer { writerLock.unlock() }
        var mutableFrame = frame

        // WRITER TERMINAL GATE (L4): a flow frame for a flow whose END/ERR
        // is already on the wire is a BENIGN straggler — suppressed and
        // counted as such (never a drop, nothing went wrong); it never
        // reaches the wire. Non-flow frames (heartbeat, credit) always pass.
        //
        // Whether the frame is written, and whether writing it ends the flow,
        // is the proved model's decision (formal/CapDAG/Bifaci/Request.lean).
        let key = FlowKey.fromFrame(mutableFrame)
        let ends: Bool
        switch ProtocolModel.write(over: terminated.contains(key), mutableFrame.frameType) {
        case .send(let endsFlow):
            ends = endsFlow
        case .suppress:
            // Counted, never logged: a log made here, inside a request, would
            // be a LOG frame on the flow that just ended, through this writer.
            stragglers.record(mutableFrame.frameType)
            return
        }

        seqAssigner.assign(&mutableFrame)
        do {
            try writer.write(mutableFrame)
        } catch {
            // The writer is gone (relay/host side closed). Counted drop —
            // never silent (L8) — surfaced to callers that check.
            // Never logged: a failure to send a frame never makes one.
            drops.record(.channelClosed, mutableFrame.frameType)
            throw CartridgeRuntimeError.handlerError("Output channel closed")
        }
        if ends {
            seqAssigner.remove(key)
            terminated.insert(key)
        }
    }
}

@available(macOS 10.15.4, iOS 13.4, *)
final class PeerInvokerImpl: PeerInvoker, @unchecked Sendable {
    private let sender: ChannelFrameSender
    private let pendingRequests: NSMutableDictionary // [MessageId: PendingPeerRequest]
    private let pendingRequestsLock: NSLock
    private let originRequestId: MessageId
    private let maxChunk: Int
    /// Router that delivers inbound CREDIT grants to this cartridge's
    /// outgoing peer-argument streams (L14 — peer args are credited too).
    private let creditRouter: CreditRouter
    private let initialCredit: UInt64

    init(
        sender: ChannelFrameSender,
        pendingRequests: NSMutableDictionary,
        pendingRequestsLock: NSLock,
        originRequestId: MessageId,
        maxChunk: Int,
        creditRouter: CreditRouter,
        initialCredit: UInt64
    ) {
        self.sender = sender
        self.pendingRequests = pendingRequests
        self.pendingRequestsLock = pendingRequestsLock
        self.originRequestId = originRequestId
        self.maxChunk = maxChunk
        self.creditRouter = creditRouter
        self.initialCredit = initialCredit
    }

    func call(capUrn: String) throws -> PeerCall {
        // Generate a new message ID for this request
        let requestId = MessageId.newUUID()
        CartridgeLog.debug("PEER_CALL: cap='\(capUrn)' peer_rid=\(requestId)")

        // Create AsyncStream and continuation for response frames
        let (stream, continuation) = AsyncStream<Frame>.makeStream()

        // Create pending request tracking
        let pending = PendingPeerRequest(
            continuation: continuation,
            isComplete: false,
            originRequestId: originRequestId
        )

        // Register the pending request before sending REQ
        pendingRequestsLock.lock()
        pendingRequests[requestId] = pending
        pendingRequestsLock.unlock()

        // Send REQ with empty payload, stamped with parent_rid for cancel cascade
        do {
            var reqFrame = Frame.req(id: requestId, capUrn: capUrn, payload: Data(), contentType: "application/cbor")
            var meta = reqFrame.meta ?? [:]
            switch originRequestId {
            case .uuid(let data):
                meta["parent_rid"] = .byteString([UInt8](data))
            case .uint(let n):
                meta["parent_rid"] = .unsignedInt(n)
            }
            reqFrame.meta = meta
            try sender.send(reqFrame)
        } catch {
            pendingRequestsLock.lock()
            pendingRequests.removeObject(forKey: requestId)
            pendingRequestsLock.unlock()
            continuation.finish()
            throw CartridgeRuntimeError.peerRequestError("Failed to send peer REQ: \(error)")
        }

        // Convert AsyncStream to AnyIterator for PeerCall
        // Use thread-safe queue with @unchecked Sendable wrappers to bridge async→sync
        final class FrameQueue: @unchecked Sendable {
            private var frames: [Frame] = []
            private let lock = NSLock()
            private let semaphore = DispatchSemaphore(value: 0)
            private var completed = false

            func add(_ frame: Frame) {
                lock.lock()
                frames.append(frame)
                lock.unlock()
                semaphore.signal()
            }

            func complete() {
                lock.lock()
                completed = true
                lock.unlock()
                semaphore.signal()
            }

            func next() -> Frame? {
                semaphore.wait()
                lock.lock()
                defer { lock.unlock() }

                if !frames.isEmpty {
                    return frames.removeFirst()
                } else if completed {
                    return nil
                } else {
                    return nil // Should not happen
                }
            }

            /// Non-blocking probe: returns the next frame if one is queued,
            /// nil when the queue is momentarily empty (or completed). Used
            /// by the try-then-flush-then-block consumption pattern (L10).
            func tryNext() -> Frame? {
                if semaphore.wait(timeout: .now()) == .timedOut {
                    return nil
                }
                lock.lock()
                defer { lock.unlock() }
                if !frames.isEmpty {
                    return frames.removeFirst()
                }
                // We consumed the completion signal — re-post it so a later
                // blocking next() still returns promptly.
                if completed {
                    semaphore.signal()
                }
                return nil
            }
        }

        let queue = FrameQueue()

        // Spawn background task to drain AsyncStream
        Task.detached {
            for await frame in stream {
                queue.add(frame)
            }
            queue.complete()
        }

        // Consumption grants for the responding peer's output windows
        // (L10/L14): one per response stream, each naming it; direction
        // `.response` (we are crediting the handler's output streams, L11).
        let responseGrants = PeerGrantSource(sender: sender, rid: requestId, initialCredit: initialCredit)

        // Try-then-flush-then-block (L10 deadlock-freedom rule): before
        // blocking on an empty response channel, flush every stream's pending
        // sub-batch grants — the responding peer may be stalled on exactly
        // this credit, on any of its streams.
        let frameIterator = AnyIterator<Frame> {
            if let frame = queue.tryNext() {
                return frame
            }
            responseGrants.flushAll()
            return queue.next()
        }

        // Return PeerCall with response iterator. Arg streams share the
        // runtime's single serialization point (sender) and are credited by
        // the callee's consumption (L14).
        return PeerCall(
            sender: sender,
            requestId: requestId,
            maxChunk: maxChunk,
            responseRx: frameIterator,
            creditRouter: creditRouter,
            initialCredit: initialCredit,
            responseGrants: responseGrants
        )
    }
}

// MARK: - Manifest Types (for CLI mode)

/// A JSON object key as written, so a wire type can see every key it was
/// given — the keys it does not know among them.
private struct WireKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

/// Refuse a key the wire type `Keys` does not know, naming it, as the
/// reference's `deny_unknown_fields` does: a key this capdag does not know is
/// a fabric newer than it, and dropping the key would advertise a contract the
/// fabric never made.
private func refuseUnknownKeys<Keys: CodingKey & CaseIterable>(_ decoder: Decoder, _ keys: Keys.Type, in what: String) throws {
    let known = Set(Keys.allCases.map(\.stringValue))
    let container = try decoder.container(keyedBy: WireKey.self)
    if let unknown = container.allKeys.map(\.stringValue).sorted().first(where: { !known.contains($0) }) {
        throw DecodingError.dataCorrupted(DecodingError.Context(
            codingPath: decoder.codingPath + [WireKey(stringValue: unknown)],
            debugDescription: "unknown field `\(unknown)` in \(what), expected one of \(known.sorted().joined(separator: ", "))"))
    }
}

/// Source for extracting argument values in CLI mode.
public enum ArgSource: Codable, Sendable, Equatable {
    case cliFlag(String)
    case positional(Int)
    case stdin(String)  // Media URN for stdin input

    enum CodingKeys: String, CodingKey, CaseIterable {
        case cliFlag = "cli_flag"
        case position
        case stdin
    }

    /// The format is a single-key object: {"stdin": "..."}, {"position": 0}, or
    /// {"cli_flag": "..."}. A key this capdag does not know, or two kinds in
    /// one source, is refused, as the reference refuses them.
    public init(from decoder: Decoder) throws {
        try refuseUnknownKeys(decoder, CodingKeys.self, in: "an argument source")
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard container.allKeys.count == 1, let kind = container.allKeys.first else {
            throw DecodingError.dataCorrupted(DecodingError.Context(
                codingPath: decoder.codingPath,
                debugDescription: "an argument source has exactly one of 'cli_flag', 'position' or 'stdin'; this one has \(container.allKeys.map(\.stringValue).sorted())"))
        }
        switch kind {
        case .cliFlag:
            self = .cliFlag(try container.decode(String.self, forKey: .cliFlag))
        case .position:
            self = .positional(try container.decode(Int.self, forKey: .position))
        case .stdin:
            self = .stdin(try container.decode(String.self, forKey: .stdin))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        // Encode as single-key object: {"stdin": "..."}, {"position": 0}, or {"cli_flag": "..."}
        switch self {
        case .cliFlag(let flag):
            try container.encode(flag, forKey: .cliFlag)
        case .positional(let pos):
            try container.encode(pos, forKey: .position)
        case .stdin(let mediaUrn):
            try container.encode(mediaUrn, forKey: .stdin)
        }
    }
}

/// Argument definition in a cap.
public enum JSONValue: Codable, Sendable, Equatable {
    case string(String)
    case integer(Int64)
    case double(Double)
    case bool(Bool)
    case null
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .integer(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.typeMismatch(
                JSONValue.self,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Unsupported JSON value"
                )
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value):
            try container.encode(value)
        case .integer(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        case .bool(let value):
            try container.encode(value)
        case .null:
            try container.encodeNil()
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }

    fileprivate func lexicalBytes() throws -> Data {
        switch self {
        case .string(let value):
            return Data(value.utf8)
        case .integer(let value):
            return Data(String(value).utf8)
        case .double(let value):
            return Data(String(value).utf8)
        case .bool(let value):
            return Data((value ? "true" : "false").utf8)
        case .null:
            return Data()
        case .array, .object:
            return try JSONEncoder().encode(self)
        }
    }
}

public struct CapArg: Codable, Sendable, Equatable {
    /// The argument's identity: its media URN, unique within the cap (RULE1).
    public let mediaUrn: String
    /// The argument's name in the cap definition: required, unique within the
    /// cap (RULE17), a label and nothing more — never the argument's identity,
    /// and never related to its URN.
    public let name: String
    /// The type the argument's stream must conform to, when that is not its
    /// own URN. The main input says it through its stdin source instead, and an
    /// argument has one or the other, never both (RULE18).
    public let accepts: String?
    public let required: Bool
    /// Whether this argument carries a sequence of items (isSequence=true)
    /// or a single item (isSequence=false, the default). Drives
    /// file-path expansion cardinality: scalar args see one file per
    /// invocation; sequence args see a CBOR array of file bytes.
    public let isSequence: Bool
    /// Whether the Op consumes this argument as it arrives — item by item or
    /// chunk by chunk (streaming=true) — or only as a complete value
    /// (streaming=false, the default).
    ///
    /// Part of the manifest every mirror emits, and it was missing here: this
    /// type simply had no such field, so a manifest encoded from Swift left
    /// the key out entirely while Rust and Python wrote `false`. The stub
    /// suite compares one cap's manifest across every language and reported
    /// `python=False swift=None` for exactly that reason.
    public let streaming: Bool
    public let sources: [ArgSource]
    public let argDescription: String?
    public let defaultValue: JSONValue?
    /// Arbitrary metadata as a JSON value.
    public let metadata: JSONValue?

    enum CodingKeys: String, CodingKey, CaseIterable {
        case mediaUrn = "media_urn"
        case name
        case accepts
        case required
        case isSequence = "is_sequence"
        case streaming
        case sources
        case argDescription = "arg_description"
        case defaultValue = "default_value"
        case metadata
    }

    public init(mediaUrn: String, name: String, required: Bool, isSequence: Bool = false, streaming: Bool = false, sources: [ArgSource], argDescription: String? = nil, defaultValue: JSONValue? = nil, accepts: String? = nil, metadata: JSONValue? = nil) {
        self.mediaUrn = mediaUrn
        self.name = name
        self.accepts = accepts
        self.required = required
        self.isSequence = isSequence
        self.streaming = streaming
        self.sources = sources
        self.argDescription = argDescription
        self.defaultValue = defaultValue
        self.metadata = metadata
    }

    /// Reads an argument as the reference does: `required` and `sources` are
    /// required, and a key this capdag does not know is refused, naming it.
    public init(from decoder: Decoder) throws {
        try refuseUnknownKeys(decoder, CodingKeys.self, in: "a cap argument")
        let container = try decoder.container(keyedBy: CodingKeys.self)
        mediaUrn = try container.decode(String.self, forKey: .mediaUrn)
        // Every argument is named (RULE17); a definition without one is not a
        // definition this library reads.
        name = try container.decode(String.self, forKey: .name)
        accepts = try container.decodeIfPresent(String.self, forKey: .accepts)
        required = try container.decode(Bool.self, forKey: .required)
        isSequence = try container.decodeIfPresent(Bool.self, forKey: .isSequence) ?? false
        streaming = try container.decodeIfPresent(Bool.self, forKey: .streaming) ?? false
        sources = try container.decode([ArgSource].self, forKey: .sources)
        argDescription = try container.decodeIfPresent(String.self, forKey: .argDescription)
        defaultValue = try container.decodeIfPresent(JSONValue.self, forKey: .defaultValue)
        metadata = try container.decodeIfPresent(JSONValue.self, forKey: .metadata)
    }

    /// Whether this arg is the cap's MAIN INPUT for the given `in=` spec:
    /// it declares a `stdin` source whose URN is tagged-URN-equivalent to
    /// `inSpec`. Mirrors Rust `CapArg::is_main_input` (and the ObjC
    /// `CSCapArg` predicate) — compared by URN equivalence, never strings.
    public func isMainInput(inSpec: CSMediaUrn) -> Bool {
        for source in sources {
            if case .stdin(let stdin) = source {
                if let stdinUrn = try? CSMediaUrn.fromString(stdin),
                   stdinUrn.isEquivalent(to: inSpec) {
                    return true
                }
            }
        }
        return false
    }
}

/// Cap definition in the manifest.
/// The canonical Identity `CapDefinition` — byte-for-byte the contract the
/// fabric publishes for `cap:effect=none` and the one the Rust reference's
/// `standard::caps::identity_cap()` builds. The identity cap declares one
/// wildcard input arg (`media:`, required, stdin-sourced) that any concrete
/// media URN conforms to; a cartridge manifest that declares identity WITHOUT
/// this arg advertises a different argument contract than the fabric promises,
/// which the publish pipeline's cap-drift guard rejects. Every Swift cartridge
/// composes its manifest with THIS definition — never a hand-built one.
/// The default label of a cap's main response STREAM_START, derived from the
/// cap's declared effect over its declared main input — the label every
/// engine-fed input stream carries (spec 13.2):
///
/// - `effect=declared` → the declared `out=`
/// - `effect=none`     → the declared `in=` (the type passes through)
/// - `effect=patch`    → the declared `in=` with the declared delta applied
///
/// This is `CSCapUrn.inferRuntimeOutputMedia` over the declared input — the
/// SAME inference the engine's effect audit checks emissions against
/// (`CSCapUrn.isConformantRuntimeOutput`), so a response the handler does not
/// label is conformant by construction. A handler narrows it only by its own
/// statement, inside the declared output (`OutputStream.label(_:)`), and the
/// engine audits what it states. (matches Rust derive_response_media)
public func deriveResponseMedia(capUrn: String) throws -> String {
    let cap = try CSCapUrn.fromString(capUrn)
    let declaredIn = try CSMediaUrn.fromString(cap.inSpec)
    let inferred = try cap.inferRuntimeOutputMedia(declaredIn)
    return inferred.toString()
}

public func identityCapDefinition() -> CapDefinition {
    CapDefinition(
        urn: CSCapIdentity as String,
        title: "Identity",
        aliases: ["identity"],
        capDescription:
            "The categorical identity morphism. Echoes input as output unchanged. Mandatory in every capability set.",
        args: [
            CapArg(
                mediaUrn: "media:",
                name: "input",
                required: true,
                sources: [.stdin("media:")]
            )
        ],
        outputs: [
            CapOutput(mediaUrn: "media:", name: "output", outputDescription: "The input data, unchanged")
        ]
    )
}

/// The canonical discard cap definition: the terminal morphism, which accepts
/// any input and declares no output (`out=media:void`, RULE21).
public func discardCapDefinition() -> CapDefinition {
    CapDefinition(
        urn: CSCapDiscard as String,
        title: "Discard",
        aliases: ["discard"],
        capDescription:
            "The terminal morphism. Accepts any input and produces void output. Standard but not mandatory.",
        args: [
            CapArg(
                mediaUrn: "media:",
                name: "input",
                required: true,
                sources: [.stdin("media:")]
            )
        ],
        outputs: []
    )
}

/// The canonical adapter-selection cap definition. It takes any file content
/// (`media:`) and answers a JSON record whose `media_urns` lists the media
/// URNs the cartridge claims the file is, at least one. The output is
/// optional: a cartridge with nothing to claim gives no answer, and the
/// request ends with an empty END. The runtime serves the cap with this
/// definition whether or not a cartridge's manifest declares it.
public func adapterSelectionCapDefinition() -> CapDefinition {
    CapDefinition(
        urn: CSCapAdapterSelection as String,
        title: "Adapter Selection",
        aliases: ["adapter-selection"],
        capDescription:
            "Content inspection adapter. Inspects file content and answers the media URNs it claims the file is; with no claim it gives no answer, and its output does not fire.",
        args: [
            CapArg(
                mediaUrn: "media:",
                name: "input",
                required: true,
                sources: [.stdin("media:")]
            )
        ],
        outputs: [
            CapOutput(
                mediaUrn: CSMediaAdapterSelection as String,
                name: "output",
                outputDescription:
                    "JSON object whose media_urns array names the kinds the file is claimed as, at least one; absent when the cartridge claims nothing",
                optional: true
            )
        ]
    )
}

/// The definitions of the caps the runtime serves itself — identity, discard
/// and adapter selection — which it holds whether or not a manifest declares
/// them.
let runtimeDefinitions: [CapDefinition] = [
    identityCapDefinition(),
    discardCapDefinition(),
    adapterSelectionCapDefinition(),
]

/// The definition `cap` is served with: the runtime's own for one of its
/// built-in caps, else the manifest's. nil for a cap with neither, which no
/// handler serves.
func definitionFor(_ manifest: Manifest, _ cap: CSCapUrn) -> CapDefinition? {
    func serves(_ definition: CapDefinition) -> Bool {
        guard let urn = try? CSCapUrn.fromString(definition.urn) else { return false }
        return urn.isEquivalent(cap)
    }
    if let own = runtimeDefinitions.first(where: serves) { return own }
    return manifest.allCaps().first(where: serves)
}

/// What a failure names the cartridge by: its manifest's name.
func implementationName(_ manifest: Manifest) -> String {
    manifest.name
}

/// An output's contract, as a person reads it.
func outputContract(_ output: CapOutput) -> String {
    "'\(output.name)' (\(output.mediaUrn)), \(output.optional ? "optional" : "required") "
        + "\(output.isSequence ? "as a sequence" : "as one value")"
        + (output.carries == .input ? ", carrying the input" : "")
}

/// Why `declared`, a manifest's definition of one of the runtime's built-in
/// caps, does not have the output contract of `own`, the runtime's: nil when
/// it does.
func anotherOutputContract(own: CapDefinition, declared: CapDefinition) -> String? {
    func sameUrn(_ a: String, _ b: String) -> Bool {
        guard let left = try? CSMediaUrn.fromString(a), let right = try? CSMediaUrn.fromString(b) else { return false }
        return left.isEquivalent(to: right)
    }
    for output in own.outputs {
        guard let found = declared.outputs.first(where: { sameUrn($0.mediaUrn, output.mediaUrn) }) else {
            return "without the output \(outputContract(output))"
        }
        if found.optional != output.optional || found.isSequence != output.isSequence || found.carries != output.carries {
            return "with the output \(outputContract(found)), where the runtime serves it as \(outputContract(output))"
        }
    }
    if let extra = declared.outputs.first(where: { candidate in !own.outputs.contains { sameUrn($0.mediaUrn, candidate.mediaUrn) } }) {
        return "with the output \(outputContract(extra)), which the runtime's definition does not have"
    }
    return nil
}

/// Why a manifest is refused for declaring one of the runtime's built-in caps
/// with another output contract than the runtime serves it with, naming the
/// cap and the output; nil when it declares none so. The runtime refuses such
/// a manifest when it is made.
func builtInContractError(_ manifest: Manifest) -> String? {
    for own in runtimeDefinitions {
        guard let ownUrn = try? CSCapUrn.fromString(own.urn) else { continue }
        for declared in manifest.allCaps() {
            guard let declaredUrn = try? CSCapUrn.fromString(declared.urn), declaredUrn.isEquivalent(ownUrn) else { continue }
            if let why = anotherOutputContract(own: own, declared: declared) {
                return "the manifest of '\(manifest.name)' declares the runtime's cap '\(own.urn)' \(why); "
                    + "the runtime serves it with its own definition"
            }
        }
    }
    return nil
}

/// What a cap produces. Mirrors the reference `capdag::cap::definition::CapOutput`
/// field for field, because this is a WIRE type: a cartridge's manifest is read
/// by the Rust host, and a Swift cartridge that could not declare its output
/// produced a manifest the other four implementations could not round-trip.
public struct CapOutput: Codable, Sendable, Equatable {
    /// Media URN referencing a media definition, e.g. "media:enc=utf8;tag":
    /// the output's identity, unique within the cap (RULE20).
    public let mediaUrn: String
    /// The output's name in the cap definition: required, unique within the
    /// cap (RULE19), a label and nothing more.
    public let name: String
    public let outputDescription: String
    /// Whether this output may not fire: the cap ends without opening its
    /// stream, and whatever it would have fed sees it as absent. `false` (the
    /// default) is a contract: the output always has a stream.
    public let optional: Bool
    /// What a non-main output carries when that is not its own `mediaUrn`
    /// (RULE22). nil on the main output, whose type the cap URN's effect
    /// decides.
    public let carries: OutputCarries?
    /// Whether this output produces a sequence of items (isSequence=true) or a
    /// single item (isSequence=false, the default).
    public let isSequence: Bool
    /// Whether a consumer may read this output as it is produced
    /// (streaming=true) or only once complete (streaming=false, the default).
    ///
    /// Missing from this type entirely, which is what made a Swift-encoded
    /// manifest differ from every other mirror's for the identical cap — the
    /// key was absent where Rust and Python wrote `false`. The docstring above
    /// says this type mirrors the reference field for field; now it does.
    public let streaming: Bool
    /// Arbitrary metadata as a JSON object.
    public let metadata: JSONValue?

    enum CodingKeys: String, CodingKey, CaseIterable {
        case mediaUrn = "media_urn"
        case name
        case outputDescription = "output_description"
        case optional
        case carries
        case isSequence = "is_sequence"
        case streaming
        case metadata
    }

    public init(mediaUrn: String, name: String, outputDescription: String, optional: Bool = false, carries: OutputCarries? = nil, isSequence: Bool = false, streaming: Bool = false, metadata: JSONValue? = nil) {
        self.mediaUrn = mediaUrn
        self.name = name
        self.outputDescription = outputDescription
        self.optional = optional
        self.carries = carries
        self.isSequence = isSequence
        self.streaming = streaming
        self.metadata = metadata
    }

    public init(from decoder: Decoder) throws {
        try refuseUnknownKeys(decoder, CodingKeys.self, in: "a cap output")
        let container = try decoder.container(keyedBy: CodingKeys.self)
        mediaUrn = try container.decode(String.self, forKey: .mediaUrn)
        // Every output is named (RULE19).
        name = try container.decode(String.self, forKey: .name)
        outputDescription = try container.decode(String.self, forKey: .outputDescription)
        optional = try container.decodeIfPresent(Bool.self, forKey: .optional) ?? false
        carries = try container.decodeIfPresent(OutputCarries.self, forKey: .carries)
        isSequence = try container.decodeIfPresent(Bool.self, forKey: .isSequence) ?? false
        streaming = try container.decodeIfPresent(Bool.self, forKey: .streaming) ?? false
        metadata = try container.decodeIfPresent(JSONValue.self, forKey: .metadata)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(mediaUrn, forKey: .mediaUrn)
        try container.encode(name, forKey: .name)
        try container.encode(outputDescription, forKey: .outputDescription)
        // `optional` is written even when false and `carries` only when
        // present, as the reference does.
        try container.encode(optional, forKey: .optional)
        try container.encodeIfPresent(carries, forKey: .carries)
        // `is_sequence` is written even when false, because the reference does
        // (`#[serde(default)]` with no skip_serializing_if). Metadata is
        // omitted when absent, because the reference skips it. A manifest is
        // compared across implementations, so each field follows Rust's
        // serialization exactly rather than what looks tidier here.
        try container.encode(isSequence, forKey: .isSequence)
        try container.encode(streaming, forKey: .streaming)
        try container.encodeIfPresent(metadata, forKey: .metadata)
    }
}

/// What an output's stream carries, when not its own media URN.
public enum OutputCarries: String, Codable, Sendable {
    /// The main input's runtime type, unchanged: what a router's outputs carry.
    case input
}

/// One dim a definition was built from, and the value chosen from it: an entry
/// of a cap's `dims`. Mirrors the reference `capdag::DimRef`, unknown keys
/// refused as it refuses them.
public struct DimRef: Codable, Sendable, Equatable, Hashable {
    /// The dim's name.
    public let dim: String
    /// The name of the value chosen from that dim.
    public let value: String

    enum CodingKeys: String, CodingKey, CaseIterable {
        case dim
        case value
    }

    public init(dim: String, value: String) {
        self.dim = dim
        self.value = value
    }

    public init(from decoder: Decoder) throws {
        try refuseUnknownKeys(decoder, CodingKeys.self, in: "a dim reference")
        let container = try decoder.container(keyedBy: CodingKeys.self)
        dim = try container.decode(String.self, forKey: .dim)
        value = try container.decode(String.self, forKey: .value)
    }
}

/// Who registered a cap, and when. Mirrors the reference `capdag::RegisteredBy`.
public struct RegisteredBy: Codable, Sendable, Equatable {
    /// Username of the user who registered the cap.
    public let username: String
    /// ISO 8601 timestamp of when the cap was registered.
    public let registeredAt: String

    enum CodingKeys: String, CodingKey {
        case username
        case registeredAt = "registered_at"
    }

    public init(username: String, registeredAt: String) {
        self.username = username
        self.registeredAt = registeredAt
    }
}

/// A cap definition as a manifest carries it. Mirrors the reference
/// `capdag::Cap` field for field and key for key, because a Swift cartridge
/// builds its manifest by decoding the fabric's snapshot of its caps into this
/// type and encoding it again: a field missing here is a field missing from the
/// manifest the host and the publisher read.
public struct CapDefinition: Codable, Sendable, Equatable {
    public let urn: String
    /// Per-definition version; 0 is the implicit pre-versioning state.
    /// Absent in the wire form ⇒ 0.
    public let version: UInt32
    public let title: String
    /// Globally-unique names selecting this cap in both CLIs (replaces the
    /// former non-unique `command`). At least one; uniqueness enforced at publish.
    public let aliases: [String]
    /// Generic-input dispatch umbrella flag (never backed by a cartridge, never
    /// a runnable graph edge). Absent in the wire form ⇒ false.
    public let isAbstract: Bool
    public let capDescription: String?
    /// Long-form markdown documentation: only what is specific to this cap.
    public let documentation: String?
    /// The dims this cap was built from, and the value chosen from each, in
    /// the order its source references them. Empty when it was built from no
    /// dim. Descriptive only: matching and dispatch never read it.
    public let dims: [DimRef]
    /// Key-value metadata.
    public let metadata: [String: String]
    public let args: [CapArg]
    /// Every output the cap declares. Exactly one is the main output, the one
    /// whose URN is the cap URN's `out=` (RULE21); a cap whose `out=` is void
    /// declares none.
    public let outputs: [CapOutput]
    /// Arbitrary metadata as a JSON value.
    public let metadataJSON: JSONValue?
    public let registeredBy: RegisteredBy?
    /// Architectures (HuggingFace `model_type` values) the cap can run; empty
    /// means any.
    public let supportedModelTypes: [String]

    enum CodingKeys: String, CodingKey {
        case urn
        case version
        case title
        case aliases
        case isAbstract = "abstract"
        case capDescription = "cap_description"
        case documentation
        case dims
        case metadata
        case args
        case outputs
        case metadataJSON = "metadata_json"
        case registeredBy = "registered_by"
        case supportedModelTypes = "supported_model_types"
    }

    /// Why a cap's model-spec argument cannot be told. Mirrors Rust
    /// `ModelSpecArgError`.
    public enum ModelSpecArgError: Error, CustomStringConvertible {
        case twoModelSpecArgs(cap: String, first: String, second: String)
        case unparseableArg(cap: String, arg: String)
        case defaultNotAString(cap: String, arg: String)

        public var description: String {
            switch self {
            case let .twoModelSpecArgs(cap, first, second):
                return "cap '\(cap)' declares two model-spec arguments, '\(first)' and '\(second)'"
            case let .unparseableArg(cap, arg):
                return "cap '\(cap)' argument '\(arg)' has a media URN that does not parse"
            case let .defaultNotAString(cap, arg):
                return "cap '\(cap)' model-spec argument '\(arg)' declares a default that is not a string"
            }
        }
    }

    /// The cap's model-spec argument: the one whose media URN conforms to
    /// `CSMediaModelSpec`, or nil when the cap takes no model spec. Mirrors
    /// Rust `Cap::model_spec_arg`.
    public func modelSpecArg() throws -> CapArg? {
        let modelSpec = try CSMediaUrn.fromString(CSMediaModelSpec)
        var found: CapArg?
        for arg in args {
            guard let urn = try? CSMediaUrn.fromString(arg.mediaUrn) else {
                throw ModelSpecArgError.unparseableArg(cap: self.urn, arg: arg.mediaUrn)
            }
            guard urn.conforms(to: modelSpec) else { continue }
            if let first = found {
                throw ModelSpecArgError.twoModelSpecArgs(cap: self.urn, first: first.mediaUrn, second: arg.mediaUrn)
            }
            found = arg
        }
        return found
    }

    /// The model a run of this cap uses when none is named: its model-spec
    /// argument's default, the value a run applies; nil when the cap takes no
    /// model spec or the argument declares no default. Mirrors Rust
    /// `Cap::default_model_spec`.
    public func defaultModelSpec() throws -> String? {
        guard let arg = try modelSpecArg(), let value = arg.defaultValue else { return nil }
        switch value {
        case .null:
            return nil
        case let .string(spec):
            return spec
        default:
            throw ModelSpecArgError.defaultNotAString(cap: urn, arg: arg.mediaUrn)
        }
    }

    /// The primary (first) alias — single-name display. A cap always has one.
    public var primaryAlias: String { aliases.first ?? "" }

    /// Whether `name` is one of this cap's aliases (exact match).
    public func hasAlias(_ name: String) -> Bool { aliases.contains(name) }

    /// The definition `cap` declares, exactly as it declares it: every arg and
    /// output with its name, read through the wire form a cartridge manifest
    /// and this type share. A host advertising a cap advertises this — a
    /// summary without its args and outputs is not a definition, and a reader
    /// holds what it is given to the definition rules.
    public init(declaredBy cap: CSCap) throws {
        let data = try JSONSerialization.data(withJSONObject: cap.toDictionary())
        self = try JSONDecoder().decode(CapDefinition.self, from: data)
    }

    public init(urn: String, title: String, aliases: [String], isAbstract: Bool = false, capDescription: String? = nil, args: [CapArg] = [], outputs: [CapOutput] = [], version: UInt32 = 0, documentation: String? = nil, dims: [DimRef] = [], metadata: [String: String] = [:], metadataJSON: JSONValue? = nil, registeredBy: RegisteredBy? = nil, supportedModelTypes: [String] = []) {
        self.urn = urn
        self.version = version
        self.title = title
        self.aliases = aliases
        self.isAbstract = isAbstract
        self.capDescription = capDescription
        self.documentation = documentation
        self.dims = dims
        self.metadata = metadata
        self.args = args
        self.outputs = outputs
        self.metadataJSON = metadataJSON
        self.registeredBy = registeredBy
        self.supportedModelTypes = supportedModelTypes
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        urn = try container.decode(String.self, forKey: .urn)
        version = try container.decodeIfPresent(UInt32.self, forKey: .version) ?? 0
        title = try container.decode(String.self, forKey: .title)
        aliases = try container.decode([String].self, forKey: .aliases)
        // A cap must declare at least one alias — how it is selected in both CLIs.
        if aliases.isEmpty {
            throw DecodingError.dataCorruptedError(
                forKey: .aliases, in: container,
                debugDescription: "cap '\(urn)' must declare at least one alias (the 'aliases' field is required and non-empty)")
        }
        isAbstract = try container.decodeIfPresent(Bool.self, forKey: .isAbstract) ?? false
        capDescription = try container.decodeIfPresent(String.self, forKey: .capDescription)
        documentation = try container.decodeIfPresent(String.self, forKey: .documentation)
        dims = try container.decodeIfPresent([DimRef].self, forKey: .dims) ?? []
        // A dim is named at most once, by a dim name and with a value: a
        // definition cannot have been built with two values of one dim. The
        // rule is CapDAG's own (`CSCheckDimRefs`), the one CSCap holds to.
        var refusal: NSError?
        if !CSCheckDimRefs(dims.map { CSDimRef(dim: $0.dim, value: $0.value) }, &refusal) {
            throw DecodingError.dataCorruptedError(
                forKey: .dims, in: container,
                debugDescription: "cap '\(urn)' dims: \(refusal?.localizedDescription ?? "refused without a reason")")
        }
        metadata = try container.decodeIfPresent([String: String].self, forKey: .metadata) ?? [:]
        args = try container.decodeIfPresent([CapArg].self, forKey: .args) ?? []
        outputs = try container.decodeIfPresent([CapOutput].self, forKey: .outputs) ?? []
        metadataJSON = try container.decodeIfPresent(JSONValue.self, forKey: .metadataJSON)
        registeredBy = try container.decodeIfPresent(RegisteredBy.self, forKey: .registeredBy)
        supportedModelTypes = try container.decodeIfPresent([String].self, forKey: .supportedModelTypes) ?? []
    }

    /// Writes each key exactly when the reference does: defaulted and empty
    /// fields are left out, so a Swift manifest's cap is the bytes any other
    /// implementation writes for it.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(urn, forKey: .urn)
        // Omit `version` when 0 (absent ⇒ 0 in the wire form).
        if version != 0 {
            try container.encode(version, forKey: .version)
        }
        try container.encode(title, forKey: .title)
        try container.encode(aliases, forKey: .aliases)
        // Omit `abstract` when false (absent ⇒ false in the wire form).
        if isAbstract {
            try container.encode(true, forKey: .isAbstract)
        }
        try container.encodeIfPresent(capDescription, forKey: .capDescription)
        try container.encodeIfPresent(documentation, forKey: .documentation)
        // Omit `dims` when the cap was built from none, as the registry does.
        if !dims.isEmpty {
            try container.encode(dims, forKey: .dims)
        }
        if !metadata.isEmpty {
            try container.encode(metadata, forKey: .metadata)
        }
        if !args.isEmpty {
            try container.encode(args, forKey: .args)
        }
        if !outputs.isEmpty {
            try container.encode(outputs, forKey: .outputs)
        }
        try container.encodeIfPresent(metadataJSON, forKey: .metadataJSON)
        try container.encodeIfPresent(registeredBy, forKey: .registeredBy)
        if !supportedModelTypes.isEmpty {
            try container.encode(supportedModelTypes, forKey: .supportedModelTypes)
        }
    }

    /// The main output: the one whose media URN is the cap URN's `out=`, by
    /// tagged-URN equivalence. nil for a cap whose `out=` is void, which
    /// declares none (RULE21).
    public func mainOutput() -> CapOutput? {
        guard let capUrn = try? CSCapUrn.fromString(urn) else { return nil }
        return output(byUrn: capUrn.getOutSpec())
    }

    /// The output a media URN identifies, by tagged-URN equivalence.
    public func output(byUrn mediaUrn: String) -> CapOutput? {
        guard let wanted = try? CSMediaUrn.fromString(mediaUrn) else { return nil }
        return outputs.first { output in
            guard let held = try? CSMediaUrn.fromString(output.mediaUrn) else { return false }
            return held.isEquivalent(to: wanted)
        }
    }

    /// The output a machine names (`name = node`).
    public func output(named name: String) -> CapOutput? {
        outputs.first { $0.name == name }
    }

    /// The argument a machine names (`name = source`).
    public func arg(named name: String) -> CapArg? {
        args.first { $0.name == name }
    }

    /// Check if this cap accepts stdin input.
    public func acceptsStdin() -> Bool {
        for arg in args {
            for source in arg.sources {
                if case .stdin(_) = source {
                    return true
                }
            }
        }
        return false
    }
}

/// Cartridge manifest structure.
/// A cap group bundles caps and adapter URNs as an atomic registration unit.
public struct CapGroup: Codable, Sendable, Equatable {
    public let name: String
    public let caps: [CapDefinition]
    public let adapterUrns: [String]

    enum CodingKeys: String, CodingKey {
        case name
        case caps
        case adapterUrns = "adapter_urns"
    }

    public init(name: String, caps: [CapDefinition], adapterUrns: [String] = []) {
        self.name = name
        self.caps = caps
        self.adapterUrns = adapterUrns
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        caps = try container.decodeIfPresent([CapDefinition].self, forKey: .caps) ?? []
        adapterUrns = try container.decodeIfPresent([String].self, forKey: .adapterUrns) ?? []
    }

    /// Written by hand rather than synthesized: the synthesized encoder emits
    /// `"adapter_urns": []` for a group that claims none, and the reference
    /// omits the key entirely (`skip_serializing_if = "Vec::is_empty"`). Most
    /// cartridges declare no adapters, so the synthesized form put an extra key
    /// in nearly every Swift manifest.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(caps, forKey: .caps)
        if !adapterUrns.isEmpty {
            try container.encode(adapterUrns, forKey: .adapterUrns)
        }
    }
}

/// Why bytes another program wrote are not a manifest this library reads.
public enum AdvertisedManifestError: Error, LocalizedError, Equatable {
    /// The bytes are no manifest.
    case unparseable(String)
    /// A manifest whose definition breaks a definition rule; the message names
    /// the cap and the rule.
    case invalidDefinition(String)

    public var errorDescription: String? {
        switch self {
        case .unparseable(let message): return "not a manifest: \(message)"
        case .invalidDefinition(let message): return message
        }
    }
}

/// The definition rule (RULE1–RULE22) a manifest's definitions break, naming
/// the cap and the rule; nil when every definition keeps them, or when the
/// bytes are no manifest at all. The rules are the cap library's
/// (`CSCapValidator`): this library holds a definition to them, it does not
/// restate them.
func definitionRuleError(_ data: Data) -> String? {
    do {
        _ = try CSCapManifest(fromAdvertisedData: data)
        return nil
    } catch let error as NSError where error.domain == CSManifestLoadErrorDomain && error.code == CSManifestLoadErrorCode.invalidDefinition.rawValue {
        return error.localizedDescription
    } catch {
        return nil
    }
}

/// Read a manifest from bytes another program wrote: parse it, and hold every
/// definition it declares to the definition rules, in one step. This is the
/// one way a reader gets a `Manifest` from such bytes, so no reader routes by
/// a definition nobody checked. (matches Rust CapManifest::from_advertised)
public func advertisedManifest(_ data: Data) throws -> Manifest {
    let manifest: Manifest
    do {
        manifest = try JSONDecoder().decode(Manifest.self, from: data)
    } catch {
        throw AdvertisedManifestError.unparseable(String(describing: error))
    }
    if let ruleError = definitionRuleError(data) {
        throw AdvertisedManifestError.invalidDefinition(ruleError)
    }
    return manifest
}

public struct Manifest: Codable, Sendable {
    public let name: String
    public let version: String
    /// Distribution channel ("release" or "nightly"). Part of the
    /// cartridge's identity. The Swift cartridge SDK reads this
    /// from `MFR_CARTRIDGE_CHANNEL` at compile time.
    public let channel: String
    /// Verbatim registry URL the cartridge was built for. `nil` ⇔
    /// dev build (cartridge.sh was invoked without `--registry`).
    /// Part of the cartridge's identity — `(name, version, channel,
    /// registryURL)` is the full four-tuple. The Swift cartridge
    /// SDK reads this from a generated `BuildIdentity.generated.swift`
    /// file under `Sources/<cartridge>/Generated/` (mirror of Rust's
    /// `option_env!("MFR_CARTRIDGE_REGISTRY_URL")`).
    public let registryURL: String?
    public let description: String
    /// All caps must be in cap groups. Groups without adapter URNs are valid.
    public let capGroups: [CapGroup]
    /// Concurrency-pool declarations (see Pools.swift): shared-pool
    /// memberships and declared capacities. `nil` = nothing declared
    /// (every pool unlimited). (matches Rust CapManifest.pool_declarations)
    public var poolDeclarations: PoolDeclarations?

    enum CodingKeys: String, CodingKey {
        case name
        case version
        case channel
        case registryURL = "registry_url"
        case description
        case capGroups = "cap_groups"
        case poolDeclarations = "pool_declarations"
    }

    public init(name: String, version: String, channel: String, registryURL: String?, description: String, capGroups: [CapGroup], poolDeclarations: PoolDeclarations? = nil) {
        self.name = name
        self.version = version
        self.channel = channel
        self.registryURL = registryURL
        self.description = description
        self.capGroups = capGroups
        self.poolDeclarations = poolDeclarations
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // `registry_url` is required-but-nullable on the wire.
        // Missing key (vs. null value) means the cartridge SDK
        // emitting this manifest predates the registry-aware
        // schema; refuse to accept it.
        guard c.contains(.registryURL) else {
            throw DecodingError.keyNotFound(
                CodingKeys.registryURL,
                DecodingError.Context(
                    codingPath: c.codingPath,
                    debugDescription:
                        "Manifest is missing required `registry_url` field. "
                        + "It must be present, with value null for dev builds or "
                        + "a URL string for registry builds."
                )
            )
        }
        self.name = try c.decode(String.self, forKey: .name)
        self.version = try c.decode(String.self, forKey: .version)
        self.channel = try c.decode(String.self, forKey: .channel)
        self.registryURL = try c.decode(String?.self, forKey: .registryURL)
        self.description = try c.decode(String.self, forKey: .description)
        self.capGroups = try c.decode([CapGroup].self, forKey: .capGroups)
        self.poolDeclarations = try c.decodeIfPresent(PoolDeclarations.self, forKey: .poolDeclarations)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        try c.encode(version, forKey: .version)
        try c.encode(channel, forKey: .channel)
        // Always emit `registry_url` — even null is explicit so the
        // decoder's "required-but-nullable" check passes round-trip.
        try c.encode(registryURL, forKey: .registryURL)
        try c.encode(description, forKey: .description)
        try c.encode(capGroups, forKey: .capGroups)
        if let poolDeclarations, !poolDeclarations.isEmpty {
            try c.encode(poolDeclarations, forKey: .poolDeclarations)
        }
    }

    /// Validate the pool declarations against this manifest's caps,
    /// canonicalize them, and attach them. Hard error on any illegal shape
    /// (see `PoolDeclarations.validated`). (matches Rust
    /// CapManifest::with_pool_declarations)
    public func withPoolDeclarations(_ declarations: PoolDeclarations) throws -> Manifest {
        var manifest = self
        manifest.poolDeclarations = try declarations.validated(
            declaredCaps: allCaps().map { $0.urn })
        return manifest
    }

    /// Materialize the manifest's declared pool-state map: one singleton
    /// pool per cap, every declared shared pool, and `all` (see
    /// Pools.swift). (matches Rust declared_pool_states)
    public func declaredPoolStates() -> PoolStates {
        (poolDeclarations ?? PoolDeclarations()).declaredStates(
            declaredCaps: allCaps().map { $0.urn })
    }

    /// Returns all caps from all cap groups.
    public func allCaps() -> [CapDefinition] {
        var result: [CapDefinition] = []
        for group in capGroups {
            result.append(contentsOf: group.caps)
        }
        return result
    }
}

// MARK: - CartridgeRuntime

/// Cartridge-side runtime for CBOR protocol communication.
///
/// Cartridges create a runtime, register handlers for their caps, then call `run()`.
/// The runtime handles all I/O mechanics:
/// - HELLO handshake for limit negotiation (includes manifest in response)
/// - Frame encoding/decoding
/// - Request routing to handlers
/// - Streaming response support
/// - HEARTBEAT health monitoring
/// - Bidirectional peer invocation (cartridge can call host caps)
///
/// **Multiplexed execution**: Multiple requests can be processed concurrently.
/// Each request handler runs in its own thread, allowing the runtime to:
/// - Respond to heartbeats while handlers are running
/// - Accept new requests while previous ones are still processing
/// - Route response frames to handlers that invoked peer caps
///
/// **This is the ONLY supported way for cartridges to communicate with the host.**
/// The manifest MUST be provided - cartridges without a manifest will fail handshake.
@available(macOS 10.15.4, iOS 13.4, *)
/// A request waiting on its cap's singleton-pool queue (see Pools.swift).
struct PoolQueuedRequest {
    let factory: OpFactory
    let capUrn: String
    /// The registered handler pattern (canonical) serving this request —
    /// the singleton pool it queues on and the key of its pool chain.
    let pattern: String
    /// The request's place in the order of arrival, given by the model when
    /// it joins the line.
    var ticket: UInt64
    let routingId: MessageId?
    let requestId: MessageId
    /// The outputs the request answers on, planned when it arrived.
    let outputs: ResponseOutputPlan
    let frames: BlockingQueue<Frame>
}

/// The three numbers a pool carries on the wire, and its members.
final class PoolMeta {
    var declared: UInt64
    var configured: UInt64
    /// Cartridge self-report; `nil` = static (the normal case). Written
    /// only through `PoolHandle.set`.
    var available: UInt64?
    /// Member patterns (shared pools and `all`); singletons empty.
    var members: [String]

    init(declared: UInt64, members: [String] = []) {
        self.declared = declared
        self.configured = declared
        self.members = members
    }

    func effective() -> UInt64 {
        effectiveCapacity(configured: configured, available: available)
    }
}

/// What became of a request that arrived.
enum PoolArrived {
    /// Its chain had room: it holds its slots, and is handed back to be run.
    case admitted(PoolQueuedRequest)
    /// It is in line, at this position (from 1) among the requests waiting
    /// on its own cap.
    case queued(position: Int)
}

/// The runtime's materialized concurrency pools (see Pools.swift): one
/// singleton pool per registered handler pattern, every declared shared
/// pool from the manifest, and `all`.
///
/// Who is admitted, and when, is the proved model's decision
/// (`formal/CapDAG/Bifaci/Pools.lean`): `state` is its picture of this
/// cartridge — each pool's limit and how many requests hold a slot in it, and
/// the line of waiters in order of arrival. A request is admitted through
/// EVERY pool in its chain or it waits, never half-admitted; and whenever
/// anything changes, the first waiter whose whole chain has room goes next.
/// This class keeps what the model has no use for: the three numbers each
/// pool carries on the wire, and the queued requests themselves. The owning
/// `PoolsCell`'s lock guards it all, so admission is one atomic decision.
/// (matches Rust RuntimePools)
final class RuntimePools {
    private(set) var state: ProtocolModel.Pools
    /// Each pool's wire numbers and members, by pool name.
    var meta: [String: PoolMeta] = [:]
    /// Registered handler pattern (canonical) → its pool chain in
    /// admission order: singleton, declared pools containing it, `all`.
    var chains: [String: [String]] = [:]
    /// The requests in line, by the ticket the model gave each.
    private(set) var waiting: [UInt64: PoolQueuedRequest] = [:]

    /// Materialize the pools from the registered handler patterns and the
    /// manifest's declarations. Hard errors, never coercion: an invalid
    /// registered pattern, or a declaration cap that matches no registered
    /// pattern, is a cartridge-author bug named precisely.
    /// (matches Rust RuntimePools::init)
    init(handlerPatterns: [String], declarations: PoolDeclarations) throws {
        var patterns: [String] = []
        for raw in handlerPatterns {
            let canon: String
            do {
                canon = try CSCapUrn.fromString(raw).toString()
            } catch {
                throw PoolError.invalid(
                    "registered handler pattern '\(raw)' is not a valid cap URN: \(error)")
            }
            if patterns.contains(canon) {
                throw PoolError.invalid("handler pattern '\(canon)' is registered twice")
            }
            patterns.append(canon)
        }

        func resolve(_ declaredCap: String) throws -> String {
            let canon: String
            do {
                canon = try CSCapUrn.fromString(declaredCap).toString()
            } catch {
                throw PoolError.invalid(
                    "pool declaration cap '\(declaredCap)' is not a valid cap URN: \(error)")
            }
            guard patterns.contains(canon) else {
                throw PoolError.invalid(
                    "pool declaration references cap '\(canon)' but no handler is registered under it — pool declarations bind to the caps the runtime actually serves"
                )
            }
            return canon
        }

        // Singletons in registration order, declared pools in name order,
        // then `all`: the order the pools are listed in everywhere after.
        var order: [String] = []
        for pattern in patterns {
            let declared = declarations.capacities[pattern] ?? capacityUnlimited
            meta[pattern] = PoolMeta(declared: declared)
            order.append(pattern)
        }
        var shared: [(String, [String])] = []
        for name in declarations.pools.keys.sorted() {
            var resolved: [String] = []
            for member in declarations.pools[name]! {
                resolved.append(try resolve(member))
            }
            let declared = declarations.capacities[name] ?? capacityUnlimited
            meta[name] = PoolMeta(declared: declared, members: resolved)
            order.append(name)
            shared.append((name, resolved))
        }
        for key in declarations.capacities.keys {
            if key == poolAll || meta[key] != nil { continue }
            if let parsed = try? CSCapUrn.fromString(key), patterns.contains(parsed.toString()) {
                continue
            }
            throw PoolError.invalid(
                "declared capacity for '\(key)' names neither a registered cap, a declared pool, nor '\(poolAll)'"
            )
        }
        let allDeclared = declarations.capacities[poolAll] ?? capacityUnlimited
        meta[poolAll] = PoolMeta(declared: allDeclared, members: patterns)
        order.append(poolAll)

        var pools = ProtocolModel.poolsEmpty()
        for name in order {
            pools = ProtocolModel.setCapacity(pools, name, meta[name]!.effective())
        }
        state = pools

        for pattern in patterns {
            chains[pattern] = ProtocolModel.chain(cap: pattern, shared: shared)
        }
    }

    func chain(_ pattern: String) -> [String] {
        guard let chain = chains[pattern] else {
            fatalError("no pool chain for registered pattern '\(pattern)'")
        }
        return chain
    }

    /// A request arrives: admitted at once through its cap's whole chain
    /// when every pool of it has room and nobody in line could go instead,
    /// and otherwise in line.
    func arrive(_ request: PoolQueuedRequest) -> PoolArrived {
        switch ProtocolModel.arrive(state, chain: chain(request.pattern)) {
        case .admitted(let pools):
            state = pools
            return .admitted(request)
        case .queued(let pools, let ticket, let position):
            state = pools
            var queued = request
            queued.ticket = ticket
            waiting[ticket] = queued
            return .queued(position: position)
        case .unknownPool(let name):
            fatalError("BUG: a registered pattern's chain names only this runtime's pools, not '\(name)'")
        }
    }

    /// Release one dispatch of `pattern` across its chain.
    func release(_ pattern: String) {
        let chain = chain(pattern)
        let active = Dictionary(uniqueKeysWithValues: ProtocolModel.active(state).map { ($0.name, $0.active) })
        for pool in chain {
            precondition(active[pool]! > 0, "pool '\(pool)' released below zero active")
        }
        state = ProtocolModel.release(state, chain: chain)
    }

    /// Remove a queued (not-yet-admitted) request by its request id — the
    /// Cancel path. A queued request holds no chain slots, so nothing is
    /// released. Returns the removed request, or nil when the id is not
    /// queued (it is running, or unknown).
    func removeQueued(requestId: MessageId) -> PoolQueuedRequest? {
        guard let ticket = waiting.first(where: { $0.value.requestId == requestId })?.key else {
            return nil
        }
        state = ProtocolModel.leave(state, ticket: ticket)
        return waiting.removeValue(forKey: ticket)
    }

    /// Admit whoever is next: the request that has waited longest among
    /// those whose whole chain has room — in order of arrival across all
    /// caps, never cap-biased. nil when nobody in line can be admitted.
    func admitNext() -> PoolQueuedRequest? {
        guard let next = ProtocolModel.admitNext(state) else { return nil }
        state = next.pools
        guard let request = waiting.removeValue(forKey: next.ticket) else {
            fatalError("BUG: ticket \(next.ticket) is in line but its request is not held")
        }
        return request
    }

    /// Apply an operator's desired `configured` values (heartbeat probe).
    /// The whole batch is validated first — an unknown pool refuses it all.
    func applyDesired(_ desired: DesiredCapacities) throws {
        for name in desired.keys where meta[name] == nil {
            throw PoolError.invalid("unknown pool '\(name)'")
        }
        for name in desired.keys.sorted() {
            meta[name]!.configured = desired[name]!
            limitChanged(name)
        }
    }

    /// Cartridge self-report for one pool (see `PoolHandle`).
    func setAvailable(pool: String, available: UInt64) throws {
        guard let slot = meta[pool] else {
            throw PoolError.invalid("unknown pool '\(pool)'")
        }
        slot.available = available
        limitChanged(pool)
    }

    /// One of a pool's numbers changed: tell the model its new limit.
    private func limitChanged(_ pool: String) {
        state = ProtocolModel.setCapacity(state, pool, meta[pool]!.effective())
    }

    /// The full wire-shaped state map. `queued` counts each waiting
    /// request on its own singleton pool and on every chain pool that
    /// currently lacks room (its blockers) — so a shared pool's queued
    /// figure is the number of waiters it is actually holding back.
    func snapshot() -> PoolStates {
        var states: PoolStates = [:]
        for pool in ProtocolModel.active(state) {
            let meta = meta[pool.name]!
            states[pool.name] = PoolState(
                declared: meta.declared,
                configured: meta.configured,
                available: meta.available,
                active: pool.active,
                queued: ProtocolModel.heldBack(state, pool.name),
                caps: meta.members
            )
        }
        return states
    }
}

/// Owns the runtime's pools behind one lock — limits, active counts, and the
/// line change together so admission is one atomic decision. `pools` is nil
/// until the run loop materializes it at startup.
public final class PoolsCell: @unchecked Sendable {
    let lock = NSLock()
    var pools: RuntimePools?
    /// Wakes the run loop, which starts whoever in line can now go. Set by
    /// the running runtime; nil before `run`. Called WITHOUT `lock` held.
    var changed: (() -> Void)?
}

/// Shared handle for a pool's cartridge SELF-REPORT (`available` — see
/// Pools.swift). Obtained from `CartridgeRuntime.poolHandle(_:)` with a
/// pool name (a registered cap URN for a single cap, a declared pool
/// name, or `all`). `set(_:)` reports what the cartridge can serve right
/// now from its OWN state (0 = unlimited); it never touches the
/// operator's `configured` or the manifest's `declared`. A cartridge that
/// never calls it is fully static — the normal case.
/// (matches Rust PoolHandle)
public final class PoolHandle: @unchecked Sendable {
    private let cell: PoolsCell
    private let name: String

    init(cell: PoolsCell, name: String) {
        self.cell = cell
        self.name = name
    }

    /// Report the pool's current self-limit. Errors name the defect: an
    /// unmaterialized runtime (`set` before `run`) or an unknown pool name.
    /// A limit that rises may let a request in line go: the run loop is
    /// woken to start it, rather than at the host's next frame.
    public func set(_ available: UInt64) throws {
        cell.lock.lock()
        guard let pools = cell.pools else {
            cell.lock.unlock()
            throw PoolError.invalid(
                "pool handle '\(name)' used before the runtime materialized its pools (call run first)")
        }
        do {
            try pools.setAvailable(pool: name, available: available)
        } catch {
            cell.lock.unlock()
            throw error
        }
        let changed = cell.changed
        cell.lock.unlock()
        changed?()
    }
}

public final class CartridgeRuntime: @unchecked Sendable {

    // MARK: - Properties

    /// Registered Op factories, in registration order: of handlers that rank
    /// alike for a request, the first registered serves.
    private(set) var handlers: [(cap: CSCapUrn, factory: OpFactory)] = []
    private let handlersLock = NSLock()

    private var limits = Limits()

    /// The host's latest policy (12.2 §Policy): empty until the first Policy
    /// frame, replaced by every later one, read live by every handler through
    /// `CborRequest.network()`.
    let livePolicy = LivePolicy()

    /// Cartridge manifest JSON data - sent in HELLO response.
    /// This is REQUIRED - cartridges must provide their manifest.
    let manifestData: Data

    /// The parsed manifest: never absent. A runtime is refused at
    /// construction when its manifest does not parse or is invalid
    /// (`checkedManifest`).
    let parsedManifest: Manifest

    /// The runtime's concurrency-pool state (see Pools.swift; nil inside
    /// until the run loop materializes it). One lock guards admission
    /// atomically.
    private let poolsCell = PoolsCell()

    /// Routes inbound CREDIT frames to the gates of streams local senders are
    /// writing (flow control). Senders register a `CreditGate` per
    /// (rid, streamId); unmatched grants are correct no-ops.
    public let creditRouter = CreditRouter()

    /// Process-wide dropped-frame accounting (L8): closed-channel sends and
    /// other genuine losses. Drops mean something went wrong.
    let dropCounters = DropCounters()

    /// Benign post-terminal stragglers suppressed by the writer's terminal
    /// gate (L4): late frames that crossed their flow's END/ERR — the
    /// expected teardown race, indicated as benign, never as drops.
    let stragglerCounters = StragglerCounters()

    /// The live families this cartridge resolves itself (13.2 §Reference
    /// Media), registered via `registerLiveFeedProvider`. A device reference
    /// is never one: the host that runs the plan opens every device feed.
    let liveFeedProviders = LiveFeedProviders()

    /// Register the provider of a live family this cartridge resolves itself
    /// (e.g. `media:live;market-quotes`). Refused, naming why, when the
    /// pattern does not carry the `live` marker, when it covers a device
    /// family (the host opens those, never a cartridge), and when a family
    /// or live output registered already covers a reference it covers.
    public func registerLiveFeedProvider(pattern: String, provider: any LiveFeedProvider) throws {
        try liveFeedProviders.register(pattern: pattern, provider: provider)
    }

    /// Register a live output this cartridge opens (13.2 §Live outputs):
    /// every reference `pattern` accepts is a feed that takes `contentUrn`,
    /// written by `opener`, and `openerCapUrn` — the output's `opened_by`
    /// cap — is served by handing the opener the selector record its call is
    /// given as its reference argument and the items of its main input as
    /// they come. Refused, naming why, when `pattern` is no live reference,
    /// when `contentUrn` is one, and when a provider or another output
    /// covers a reference the pattern covers.
    /// (matches Rust CartridgeRuntime::register_live_output)
    public func registerLiveOutput(
        pattern: String,
        contentUrn: String,
        openerCapUrn: String,
        opener: @escaping LiveOutputOpener
    ) throws {
        try liveFeedProviders.registerOutput(pattern: pattern, contentUrn: contentUrn, opener: opener)
        try registerFactory(capUrn: openerCapUrn, factory: { AnyOp(LiveOutputOp(reference: pattern, opener: opener)) })
    }

    /// Capture-edge overruns across every feed this runtime opened (12.5
    /// §Overrun). Rides heartbeat meta as `overruns_total` — never counted
    /// as drops.
    public func protocolOverrunsTotal() -> UInt64 {
        return liveFeedProviders.overrunsTotal
    }

    /// Snapshot of this runtime's dropped-frame counters (L8).
    public func protocolDrops() -> DropSnapshot {
        return dropCounters.snapshot()
    }

    /// Benign post-terminal straggler snapshot (L4), per frame type.
    /// Separate from drops — nothing went wrong.
    public func protocolStragglers() -> StragglerSnapshot {
        return stragglerCounters.snapshot()
    }

    // MARK: - Initialization

    /// Create a cartridge runtime with the required manifest.
    ///
    /// The manifest is JSON-encoded cartridge metadata including:
    /// - name: Cartridge name
    /// - version: Cartridge version
    /// - caps: Array of capability definitions with args and sources
    ///
    /// This manifest is sent in the HELLO response to the host (CBOR mode)
    /// and used for CLI argument parsing (CLI mode).
    /// **Cartridges MUST provide a manifest - there is no fallback.**
    ///
    /// The runtime automatically registers:
    /// - CAP_IDENTITY handler (mandatory) - passes input through unchanged
    /// - CAP_DISCARD handler (standard, optional) - consumes input, produces void
    ///
    /// - Parameter manifest: JSON-encoded manifest data
    ///
    /// Stops the process, before anything is sent, with "the cartridge's
    /// manifest is invalid: <reason>" when the manifest does not parse, lacks
    /// a required field, or is invalid (`checkedManifest`).
    public init(manifest: Data) {
        do {
            self.parsedManifest = try CartridgeRuntime.checkedManifest(manifest)
        } catch CartridgeRuntimeError.manifestError(let refusal) {
            preconditionFailure(refusal)
        } catch {
            preconditionFailure("the cartridge's manifest is invalid: \(error)")
        }
        self.manifestData = manifest

        // Auto-register standard capability handlers
        autoRegisterStandardCaps()
    }

    /// The manifest a runtime is built with: parsed and held to the rules, or
    /// refused with `CartridgeRuntimeError.manifestError`, naming the fault.
    /// A manifest that does not parse, lacks a required field, has no
    /// CAP_IDENTITY or breaks a definition rule is "the cartridge's manifest
    /// is invalid: <reason>"; one declaring a built-in cap with another
    /// output contract is refused saying so. The initializers stop the
    /// process with this refusal.
    public static func checkedManifest(_ data: Data) throws -> Manifest {
        func invalid(_ reason: String) -> CartridgeRuntimeError {
            .manifestError("the cartridge's manifest is invalid: \(reason)")
        }
        let parsed: Manifest
        do {
            parsed = try JSONDecoder().decode(Manifest.self, from: data)
        } catch {
            throw invalid(String(describing: error))
        }
        // The identity cap, by equivalence, never by string equality.
        let identityUrn = try CSCapUrn.fromString(CSCapIdentity)
        let hasIdentity = parsed.allCaps().contains { cap in
            guard let capUrn = try? CSCapUrn.fromString(cap.urn) else { return false }
            return capUrn.isEquivalent(identityUrn)
        }
        guard hasIdentity else {
            throw invalid("Manifest missing required CAP_IDENTITY (\(CSCapIdentity))")
        }
        // A cartridge holds its definitions to the definition rules before it
        // advertises them, as the reader does before it believes them.
        if let ruleError = definitionRuleError(data) {
            throw invalid(ruleError)
        }
        if let contractError = builtInContractError(parsed) {
            throw CartridgeRuntimeError.manifestError(contractError)
        }
        return parsed
    }

    /// Create a cartridge runtime with manifest JSON string.
    /// - Parameter manifestJSON: JSON string of the manifest
    public convenience init(manifestJSON: String) {
        guard let data = manifestJSON.data(using: .utf8) else {
            fatalError("Failed to encode manifest JSON as UTF-8")
        }
        self.init(manifest: data)
    }

    /// Register the runtime's handlers for its built-in caps: identity,
    /// discard and adapter selection, each served with the library's own
    /// definition (`runtimeDefinitions`) whether or not the manifest declares
    /// it. Cartridge authors can override any of them after construction.
    private func autoRegisterStandardCaps() {
        // CAP_IDENTITY: "cap:effect=none" (mandatory)
        if !hasStandardHandler(CSCapIdentity) {
            register_op_type(capUrn: CSCapIdentity, make: IdentityOp.init)
        }
        // CAP_DISCARD: "cap:out=media:void" (standard, optional)
        if !hasStandardHandler(CSCapDiscard) {
            register_op_type(capUrn: CSCapDiscard, make: DiscardOp.init)
        }
        // CAP_ADAPTER_SELECTION: content inspection adapter (standard, optional)
        if !hasStandardHandler(CSCapAdapterSelection) {
            register_op_type(capUrn: CSCapAdapterSelection, make: AdapterSelectionOp.init)
        }
    }

    private func hasStandardHandler(_ capUrn: String) -> Bool {
        do {
            return try findHandler(capUrn: capUrn) != nil
        } catch {
            fatalError("standard cap URN '\(capUrn)' does not parse: \(error)")
        }
    }

    // MARK: - Concurrency pools

    /// A self-report handle for one pool (a registered cap URN, a declared
    /// pool name, or `all` — see Pools.swift). `set(_:)` on it writes the
    /// pool's `available` only — for example, dropping a "gpu" pool to 1
    /// during a model load, then clearing it (0) once resources allow.
    /// (matches Rust CartridgeRuntime::pool_handle)
    public func poolHandle(_ pool: String) -> PoolHandle {
        PoolHandle(cell: poolsCell, name: pool)
    }

    // MARK: - Handler Registration

    /// Register an Op factory for a cap URN.
    /// The factory creates a fresh AnyOp<Void> per invocation.
    ///
    /// Fails hard (fatalError) if `capUrn` does not parse. Registering a cap
    /// equivalent to one already registered replaces its handler.
    public func register_op(capUrn: String, factory: @escaping OpFactory) {
        do {
            try registerFactory(capUrn: capUrn, factory: factory)
        } catch {
            fatalError("cannot register a handler for '\(capUrn)': \(error)")
        }
    }

    /// Add `factory` under `capUrn`, or replace the factory of a registered
    /// cap equivalent to it, keeping that cap's place in registration order.
    /// Throws when `capUrn` does not parse.
    func registerFactory(capUrn: String, factory: @escaping OpFactory) throws {
        let cap = try CSCapUrn.fromString(capUrn)
        handlersLock.lock()
        defer { handlersLock.unlock() }
        if let i = handlers.firstIndex(where: { $0.cap.isEquivalent(cap) }) {
            handlers[i].factory = factory
        } else {
            handlers.append((cap, factory))
        }
    }

    /// Convenience: register an Op type for a cap URN using a no-arg factory closure.
    /// Call as: register_op_type(capUrn: "cap:...", make: { MyOp() })
    /// Or shorthand: register_op_type(capUrn: "cap:...", make: MyOp.init)
    public func register_op_type<T: Op>(capUrn: String, make: @escaping @Sendable () -> T) where T.Output == Void {
        register_op(capUrn: capUrn, factory: { AnyOp(make()) })
    }

    /// Find an Op factory for a cap URN: nil when no registered cap serves
    /// it; throws when `capUrn` does not parse. See `findHandlerWithPattern`.
    /// (matches Rust find_handler)
    func findHandler(capUrn: String) throws -> OpFactory? {
        try findHandlerWithPattern(capUrn: capUrn)?.factory
    }

    /// Find the best handler for a cap URN and return it together with the
    /// CANONICAL registered pattern that won — the request's singleton pool
    /// and pool-chain key.
    ///
    /// The proved ranking chooses (`CSCapUrn.selectFromCandidates`) among the
    /// registered caps that serve the request; of handlers that rank alike,
    /// the first registered serves. Only a cap with a definition is served —
    /// the runtime's own for its built-in caps, the manifest's for every other
    /// (`definitionFor`): a handler registered for a cap with neither is never
    /// chosen, and a request only it would serve has no handler. Throws when
    /// `capUrn` does not parse. (matches Rust find_handler_with_pattern)
    func findHandlerWithPattern(capUrn: String) throws -> (factory: OpFactory, pattern: String)? {
        let request = try CSCapUrn.fromString(capUrn)
        handlersLock.lock()
        defer { handlersLock.unlock() }
        let served = handlers.filter { definitionFor(parsedManifest, $0.cap) != nil }
        let i = CSCapUrn.selectFromCandidates(served.map { $0.cap }, forRequest: request)
        guard i != NSNotFound else { return nil }
        return (served[Int(i)].factory, served[Int(i)].cap.toString())
    }

    // MARK: - Main Run Loop

    /// Run the cartridge runtime.
    ///
    /// **Mode Detection**:
    /// - No CLI arguments: Cartridge CBOR mode (stdin/stdout binary frames)
    /// - Any CLI arguments: CLI mode (parse args from cap definitions)
    ///
    /// **CLI Mode**:
    /// - `manifest` subcommand: output manifest JSON
    /// - `<command>` subcommand: find cap by command, parse args, invoke handler
    /// - `--help`: show available subcommands
    ///
    /// **Cartridge CBOR Mode** (no CLI args):
    /// 1. Receive HELLO from host
    /// 2. Send HELLO back with manifest (handshake)
    /// 3. Main loop reads frames, dispatches handlers
    /// 4. When stdin closes, or the host's process ends: discard every live
    ///    feed, cancel every running handler, wait at most `hostGoneGrace`
    ///    for them, and exit the process with status 0
    ///
    /// - Throws: CartridgeRuntimeError on fatal errors
    public func run() throws {
        let args = CommandLine.arguments
        // What the cartridge logs through CartridgeLog while it handles a
        // request becomes that request's LOG frames, at the level the host
        // named (CartridgeLog.swift). A level that names nothing stops it
        // here, before its handshake; nothing is written on stderr.
        CartridgeLog.setLevel(try CartridgeLogLevel.fromEnvironment())

        // No CLI arguments at all → Cartridge CBOR mode
        if args.count == 1 {
            try runCborMode()
            return
        }

        // Any CLI arguments → CLI mode
        // For CLI mode, we need to bridge async runCliMode to sync run()
        // Use a simple blocking approach with explicit Sendable conformance

        // Create a container class marked as @unchecked Sendable (safe because we use locks)
        final class ResultContainer: @unchecked Sendable {
            private let lock = NSLock()
            private var _result: Result<Void, Error>?

            func set(_ result: Result<Void, Error>) {
                lock.lock()
                _result = result
                lock.unlock()
            }

            func get() -> Result<Void, Error>? {
                lock.lock()
                defer { lock.unlock() }
                return _result
            }
        }

        let container = ResultContainer()
        let semaphore = DispatchSemaphore(value: 0)

        Task.detached { [container, semaphore] in
            let result: Result<Void, Error>
            do {
                try self.runCliMode(args)
                result = .success(())
            } catch {
                result = .failure(error)
            }
            container.set(result)
            semaphore.signal()
        }

        semaphore.wait()

        switch container.get() {
        case .success:
            return
        case .failure(let error):
            throw error
        case .none:
            throw CartridgeRuntimeError.cliError("CLI mode failed to complete")
        }
    }

    // MARK: - CLI Mode

    /// Run in CLI mode - parse arguments and invoke handler.
    private func runCliMode(_ args: [String]) throws {
        let manifest = parsedManifest

        // Handle --help at top level
        if args.count == 2 && (args[1] == "--help" || args[1] == "-h") {
            printHelp(manifest: manifest)
            return
        }

        let subcommand = args[1]

        // Special subcommand: manifest
        if subcommand == "manifest" {
            // Output the raw manifest JSON to stdout
            FileHandle.standardOutput.write(manifestData)
            FileHandle.standardOutput.write(Data("\n".utf8))
            return
        }

        // Find cap by command name
        guard let cap = findCapByAlias(manifest: manifest, alias: subcommand) else {
            throw CartridgeRuntimeError.unknownSubcommand("Unknown command '\(subcommand)'. Run with --help to see available commands.")
        }

        // Handle --help for specific command
        if args.count == 3 && (args[2] == "--help" || args[2] == "-h") {
            printCapHelp(cap: cap)
            return
        }

        // Find Op factory
        let found: OpFactory?
        do {
            found = try findHandler(capUrn: cap.urn)
        } catch {
            throw CartridgeRuntimeError.capUrnError("'\(cap.urn)': \(error)")
        }
        guard let factory = found else {
            throw CartridgeRuntimeError.noHandler("No handler registered for cap '\(cap.urn)'")
        }

        // Build raw CBOR arguments payload (file-path values still raw strings).
        let cliArgs = Array(args.dropFirst(2))
        let rawPayload = try buildPayloadFromCli(cap: cap, cliArgs: cliArgs)

        // CLI-mode foreach iteration. If any file-path arg with is_sequence=false
        // resolved to multiple files, this returns one per-iteration payload per
        // resolved file. Otherwise it returns the single original payload.
        let iterations = try buildCliForeachIterations(rawPayload: rawPayload, cap: cap)
        for perIter in iterations {
            let payload = try extractEffectivePayload(payload: perIter, contentType: "application/cbor", cap: cap, isCliMode: true)
            try dispatchCliPayload(cap: cap, factory: factory, payload: payload)
        }
    }

    /// Dispatch one CLI-mode invocation: take the (already file-path-resolved)
    /// CBOR arguments payload, build input frames, and run the handler.
    ///
    /// Mirrors capdag/src/bifaci/cartridge_runtime.rs::dispatch_cli_payload.
    private func dispatchCliPayload(cap: CapDefinition, factory: OpFactory, payload: Data) throws {
        let (stream, continuation) = AsyncStream<Frame>.makeStream()
        let requestId = MessageId.newUUID()

        if !payload.isEmpty {
            if let cborValue = try? CBOR.decode([UInt8](payload)),
               case .array(let arguments) = cborValue {
                for (i, arg) in arguments.enumerated() {
                    guard case .map(let argMap) = arg else { continue }

                    var mediaUrn: String?
                    var value: CBOR?
                    for (key, val) in argMap {
                        if case .utf8String(let keyStr) = key {
                            if keyStr == "media_urn", case .utf8String(let urnStr) = val { mediaUrn = urnStr }
                            else if keyStr == "value" { value = val }
                        }
                    }
                    guard let mediaUrn = mediaUrn, let value = value else { continue }

                    let streamId = "arg-\(i)"
                    continuation.yield(Frame.streamStart(reqId: requestId, streamId: streamId, mediaUrn: mediaUrn))

                    let cborBytes = Data(value.encode())
                    let checksum = Frame.computeChecksum(cborBytes)
                    continuation.yield(Frame.chunk(
                        reqId: requestId, streamId: streamId, seq: 0,
                        payload: cborBytes, chunkIndex: 0, checksum: checksum
                    ))

                    continuation.yield(Frame.streamEnd(reqId: requestId, streamId: streamId, chunkCount: 1))
                }
            }
        }

        continuation.yield(Frame.end(id: requestId))
        continuation.finish()

        // Collect all frames synchronously using DispatchGroup.
        final class FrameCollector: @unchecked Sendable {
            var frames: [Frame] = []
            let lock = NSLock()
            func add(_ frame: Frame) { lock.lock(); frames.append(frame); lock.unlock() }
            func getAll() -> [Frame] { lock.lock(); defer { lock.unlock() }; return frames }
        }
        let collector = FrameCollector()
        let group = DispatchGroup()
        group.enter()
        Task.detached {
            for await frame in stream { collector.add(frame) }
            group.leave()
        }
        group.wait()
        let allFrames = collector.getAll()

        var frameIndex = 0
        let frameIterator = AnyIterator<Frame> {
            guard frameIndex < allFrames.count else { return nil }
            let frame = allFrames[frameIndex]
            frameIndex += 1
            return frame
        }

        // Demux frames into InputPackage. Live-feed references resolve in
        // CLI mode exactly as on the wire (13.2 §Reference Media):
        // `mic-selector | cartridge cap` is the standalone form of the same
        // contract. Handles are per-invocation; a direct CLI run stops via
        // its own process lifecycle.
        let cliFeedHandles = LiveFeedHandles()
        let cliLiveFeedCtx = try? LiveFeedContext(
            capUrn: cap.urn,
            manifest: parsedManifest,
            providers: liveFeedProviders,
            handles: cliFeedHandles
        )
        let inputPackage = demuxMultiStream(frameIterator: frameIterator, liveFeedCtx: cliLiveFeedCtx)

        // Create CLI-mode OutputStream (writes to stdout). Same derived
        // response label as the wire path: the CLI mode is a debugging
        // surface for the same contract, not a wildcard-labeled side channel.
        let cliSender = CliFrameSender()
        var cliStreams = 0
        let outputs = try ResponseOutputs.forCap(cap.urn, definition: cap, implementation: implementationName(parsedManifest)) { label in
            cliStreams += 1
            return OutputStream(
                sender: cliSender,
                streamId: "cli-output-\(cliStreams)",
                mediaUrn: label,
                requestId: requestId,
                routingId: nil,
                maxChunk: DEFAULT_MAX_CHUNK
            )
        }

        // Create no-op peer invoker (CLI mode doesn't support peer calls)
        let peer = NoPeerInvoker()

        // No host: the person running the command decides for themselves
        // (12.2 §Policy), so a cartridge run from a command line is under `full`.
        livePolicy.set(HostPolicy(network: .full))

        // Invoke Op handler — dispatchOp ends every output on success
        let op = factory()
        try dispatchOp(op: op, input: inputPackage, outputs: outputs, peer: peer, network: NetworkAccess(livePolicy))
    }

    /// Find a cap by one of its aliases (the CLI subcommand). Aliases are
    /// globally unique, so at most one cap matches.
    private func findCapByAlias(manifest: Manifest, alias: String) -> CapDefinition? {
        return manifest.allCaps().first { $0.hasAlias(alias) }
    }

    /// Build the raw CBOR arguments payload from CLI args.
    /// Internal for testing purposes.
    func buildPayloadFromCli(cap: CapDefinition, cliArgs: [String]) throws -> Data {
        var arguments: [CapArgumentValue] = []

        // Check for stdin data if cap accepts stdin
        let stdinData: Data?
        if cap.acceptsStdin() {
            stdinData = try readStdinIfAvailable()
        } else {
            stdinData = nil
        }

        // Process each argument definition. File-path values stay as raw
        // path/glob strings here — file reading and glob expansion happen
        // later in extractEffectivePayload (after CLI-mode foreach iteration
        // via buildCliForeachIterations).
        for argDef in cap.args {
            let (value, cameFromStdin) = try extractArgValue(argDef: argDef, cliArgs: cliArgs, stdinData: stdinData)

            if let v = value {
                // Determine media_urn: if value came from stdin source, use stdin's media_urn.
                // Otherwise use arg's media_urn as-is (file-path conversion happens later).
                var mediaUrn = argDef.mediaUrn
                if cameFromStdin {
                    for source in argDef.sources {
                        if case .stdin(let stdinMediaUrn) = source {
                            mediaUrn = stdinMediaUrn
                            break
                        }
                    }
                }
                arguments.append(CapArgumentValue(mediaUrn: mediaUrn, value: v))
            } else if argDef.required {
                let sources = argDef.sources.map { source -> String in
                    switch source {
                    case .cliFlag(let flag): return flag
                    case .positional(let pos): return "<pos \(pos)>"
                    case .stdin(_): return "<stdin>"
                    }
                }.joined(separator: " or ")
                throw CartridgeRuntimeError.missingArgument("Required argument '\(argDef.mediaUrn)' not provided. Use: \(sources)")
            }
        }

        // If no arguments are defined but stdin data exists, use it as raw payload.
        if cap.args.isEmpty {
            if let stdin = stdinData { return stdin }
            return Data()
        }

        // Build CBOR arguments array (same format as CBOR mode).
        if !arguments.isEmpty {
            var cborArgs: [CBOR] = []
            for arg in arguments {
                let argMap: CBOR = .map([
                    .utf8String("media_urn"): .utf8String(arg.mediaUrn),
                    .utf8String("value"): .byteString([UInt8](arg.value))
                ])
                cborArgs.append(argMap)
            }
            let cborArray = CBOR.array(cborArgs)
            return Data(cborArray.encode())
        }

        return Data()
    }

    /// Extract a single argument value from CLI args or stdin.
    ///
    /// Mirrors capdag/src/bifaci/cartridge_runtime.rs::extract_arg_value.
    ///
    /// Returns (value, cameFromStdin). RAW values only — file-path
    /// auto-conversion happens later in extractEffectivePayload, after
    /// CLI-mode foreach iteration.
    func extractArgValue(argDef: CapArg, cliArgs: [String], stdinData: Data?) throws -> (Data?, Bool) {
        for source in argDef.sources {
            switch source {
            case .cliFlag(let flag):
                if let value = getCliFlagValue(args: cliArgs, flag: flag) {
                    return (Data(value.utf8), false)
                }
            case .positional(let position):
                let positional = getPositionalArgs(args: cliArgs)
                if position < positional.count {
                    return (Data(positional[position].utf8), false)
                }
            case .stdin(_):
                if let data = stdinData {
                    return (data, true)
                }
            }
        }

        if let defaultValue = argDef.defaultValue {
            return (try defaultValue.lexicalBytes(), false)
        }

        return (nil, false)
    }

    /// Get value for a CLI flag (e.g., --model "value")
    private func getCliFlagValue(args: [String], flag: String) -> String? {
        var iter = args.makeIterator()
        while let arg = iter.next() {
            if arg == flag {
                return iter.next()
            }
            // Handle --flag=value format
            if arg.hasPrefix("\(flag)=") {
                return String(arg.dropFirst(flag.count + 1))
            }
        }
        return nil
    }

    /// Get positional arguments (non-flag arguments)
    private func getPositionalArgs(args: [String]) -> [String] {
        var positional: [String] = []
        var skipNext = false

        for arg in args {
            if skipNext {
                skipNext = false
                continue
            }
            if arg.hasPrefix("-") {
                // This is a flag - skip its value too if not using =
                if !arg.contains("=") {
                    skipNext = true
                }
            } else {
                positional.append(arg)
            }
        }
        return positional
    }

    /// Read stdin if data is available (non-blocking check).
    private func readStdinIfAvailable() throws -> Data? {
        let stdin = FileHandle.standardInput

        // Check if stdin is a terminal (interactive)
        if isatty(stdin.fileDescriptor) != 0 {
            return nil
        }

        // Non-blocking check: use poll() with 0 timeout to see if data is ready
        var pollfd = Darwin.pollfd(fd: stdin.fileDescriptor, events: Int16(POLLIN), revents: 0)
        let pollResult = Darwin.poll(&pollfd, 1, 0)  // 0 timeout = non-blocking

        if pollResult < 0 {
            throw CartridgeRuntimeError.ioError("poll() failed")
        }

        // No data ready - return nil immediately without blocking
        if pollResult == 0 || (pollfd.revents & Int16(POLLIN)) == 0 {
            return nil
        }

        // Data is ready - read it
        let data = stdin.readDataToEndOfFile()
        return data.isEmpty ? nil : data
    }

    /// Build payload from streaming reader (testable version).
    ///
    /// This simulates the CBOR chunked request flow for CLI piped stdin:
    /// - Pure binary chunks from reader
    /// - Accumulated in chunks (respecting maxChunk size)
    /// - Built into CBOR arguments array (same format as CBOR mode)
    ///
    /// This makes all 4 modes use the SAME payload format:
    /// - CLI file path → read file → payload
    /// - CLI piped binary → chunk reader → payload
    /// - CBOR chunked → payload
    /// - CBOR file path → auto-convert → payload
    func buildPayloadFromStreamingReader(cap: CapDefinition, reader: Foundation.InputStream, maxChunk: Int) throws -> Data {
        // Accumulate chunks
        var chunks: [Data] = []
        var totalBytes = 0

        reader.open()
        defer { reader.close() }

        while reader.hasBytesAvailable {
            var buffer = [UInt8](repeating: 0, count: maxChunk)
            let bytesRead = reader.read(&buffer, maxLength: maxChunk)
            if bytesRead < 0 {
                throw CartridgeRuntimeError.ioError("Stream read error: \(reader.streamError?.localizedDescription ?? "unknown")")
            }
            if bytesRead == 0 {
                break
            }
            let chunk = Data(buffer.prefix(bytesRead))
            chunks.append(chunk)
            totalBytes += bytesRead
        }

        // Concatenate chunks
        var completePayload = Data()
        for chunk in chunks {
            completePayload.append(chunk)
        }

        // Build CBOR arguments array (same format as CBOR mode)
        let capUrn = try CSCapUrn.fromString(cap.urn)
        let expectedMediaUrn = capUrn.inSpec

        let arg = CapArgumentValue(mediaUrn: expectedMediaUrn, value: completePayload)

        // Encode as CBOR array
        let cborArgs: [CBOR] = [
            CBOR.map([
                CBOR.utf8String("media_urn"): CBOR.utf8String(arg.mediaUrn),
                CBOR.utf8String("value"): CBOR.byteString([UInt8](arg.value)),
            ])
        ]

        let cborArray = CBOR.array(cborArgs)
        return Data(cborArray.encode())
    }

    /// Print help message showing all available subcommands.
    private func printHelp(manifest: Manifest) {
        let stderr = FileHandle.standardError
        stderr.write(Data("\(manifest.name) v\(manifest.version)\n".utf8))
        stderr.write(Data("\(manifest.description)\n\n".utf8))
        stderr.write(Data("USAGE:\n".utf8))
        stderr.write(Data("    \(manifest.name.lowercased()) <COMMAND> [OPTIONS]\n\n".utf8))
        stderr.write(Data("COMMANDS:\n".utf8))
        stderr.write(Data("    manifest    Output the cartridge manifest as JSON\n".utf8))

        for cap in manifest.allCaps() {
            let desc = cap.capDescription ?? cap.title
            let paddedCommand = cap.primaryAlias.padding(toLength: 12, withPad: " ", startingAt: 0)
            let line = "    \(paddedCommand)\(desc)\n"
            stderr.write(Data(line.utf8))
        }

        stderr.write(Data("\nRun '\(manifest.name.lowercased()) <COMMAND> --help' for more information on a command.\n".utf8))
    }

    /// Print help for a specific cap.
    private func printCapHelp(cap: CapDefinition) {
        let stderr = FileHandle.standardError
        stderr.write(Data("\(cap.title)\n".utf8))
        if let desc = cap.capDescription {
            stderr.write(Data("\(desc)\n".utf8))
        }
        stderr.write(Data("\nUSAGE:\n".utf8))
        stderr.write(Data("    cartridge \(cap.primaryAlias) [OPTIONS]\n\n".utf8))

        if !cap.args.isEmpty {
            stderr.write(Data("OPTIONS:\n".utf8))
            for arg in cap.args {
                let requiredStr = arg.required ? " (required)" : ""
                let desc = arg.argDescription ?? ""

                for source in arg.sources {
                    switch source {
                    case .cliFlag(let flag):
                        let paddedFlag = flag.padding(toLength: 16, withPad: " ", startingAt: 0)
                        let line = "    \(paddedFlag)\(desc)\(requiredStr)\n"
                        stderr.write(Data(line.utf8))
                    case .positional(let pos):
                        let argName = "<arg\(pos)>"
                        let paddedArg = argName.padding(toLength: 16, withPad: " ", startingAt: 0)
                        let line = "    \(paddedArg)\(desc)\(requiredStr)\n"
                        stderr.write(Data(line.utf8))
                    case .stdin(_):
                        let line = "    <stdin>          \(desc)\(requiredStr)\n"
                        stderr.write(Data(line.utf8))
                    }
                }
            }
        }
    }

    // MARK: - CBOR Mode

    /// Run in CBOR mode - binary protocol over stdin/stdout.
    private func runCborMode() throws {
        // The host this cartridge was started by, when one says so: its end
        // is this cartridge's end, as its closing stdin is (docs 13.1). Until
        // the main loop serves (during the handshake) no handler runs, and
        // the process exits at once.
        let hostGone = HostGoneSignal()
        if let hostPid = try HostWatch.hostPidFromEnvironment() {
            HostWatch.watch(pid: hostPid) { hostGone.fire() }
        }
        let stdinHandle = FileHandle.standardInput

        // Duplicate stdout so CBOR frame I/O is immune to anything that
        // writes to or closes the original FD 1 (e.g. Metal shader
        // compilation in MLX, Swift print(), C printf()).  The duplicated FD
        // points to the same pipe but lives at a different descriptor number.
        let safeFd = dup(STDOUT_FILENO)
        guard safeFd >= 0 else {
            throw CartridgeRuntimeError.ioError("dup(STDOUT_FILENO) failed: \(String(cString: strerror(errno)))")
        }
        // Redirect FD 1 → stderr so any stray stdout writes end up in the
        // log instead of injecting non-CBOR bytes into the frame pipe.
        dup2(STDERR_FILENO, STDOUT_FILENO)
        let stdoutHandle = FileHandle(fileDescriptor: safeFd, closeOnDealloc: true)

        let frameReader = FrameReader(handle: stdinHandle, limits: limits)
        let frameWriter = FrameWriter(handle: stdoutHandle, limits: limits)
        let writerLock = NSLock()
        let seqAssigner = SeqAssigner()

        // Perform handshake
        try performHandshake(reader: frameReader, writer: frameWriter)

        // Shared output sender — all outbound frames go through this.
        // The runtime's single output serialization point: applies SeqAssigner,
        // enforces the writer terminal gate (L4: post-terminal flow frames
        // are suppressed as benign counted stragglers, never written), and
        // counts closed-channel sends as genuine drops.
        let outputSender = ChannelFrameSender(
            writer: frameWriter,
            writerLock: writerLock,
            seqAssigner: seqAssigner,
            drops: dropCounters,
            stragglers: stragglerCounters
        )

        // Track pending peer requests (cartridge invoking host caps)
        // Maps request ID to AsyncStream.Continuation for forwarding response frames
        let pendingPeerRequests = NSMutableDictionary()
        let pendingPeerRequestsLock = NSLock()

        // Track pending incoming requests (host invoking cartridge caps)
        // Maps request ID to (capUrn, frame queue) — forwards request frames
        // to the handler LIVE (the dispatch regime: the handler starts
        // at REQ and its InputStreams yield items as they arrive). Created on
        // REQ even for queued requests, so frames accumulate in the queue
        // until the handler thread is spawned and the demux drains them.
        struct PendingIncomingRequest {
            let capUrn: String
            let frames: BlockingQueue<Frame>
        }
        var pendingIncoming: [MessageId: PendingIncomingRequest] = [:]
        let pendingIncomingLock = NSLock()

        var cancelledRequests: [MessageId: CancelReason] = [:]
        // Each running handler's terminal claim (see `TerminalClaim`), until it
        // reports done.
        var terminalClaims: [MessageId: TerminalClaim] = [:]
        var handlerRoutingIds: [MessageId: MessageId?] = [:]
        // The registered pattern serving each running request — the pool
        // chain released when its handler finishes (see Pools.swift).
        var handlerPatterns: [MessageId: String] = [:]

        // Event queue: both incoming frames and handler-done signals arrive here.
        // This unblocks the main loop when a handler finishes even if no frames
        // are arriving on stdin — without this, queued requests would never be
        // dequeued after all input frames have been sent.
        enum LoopEvent {
            case frame(Frame)
            case readError(Error)
            case eof
            case handlerDone(MessageId)
            /// A handler changed what one of its pools can serve: look at
            /// the line again (the top of the loop admits whoever can go).
            case poolsChanged
        }
        let eventQueue = BlockingQueue<LoopEvent>()
        poolsCell.lock.lock()
        poolsCell.changed = { eventQueue.push(.poolsChanged) }
        poolsCell.lock.unlock()
        defer {
            poolsCell.lock.lock()
            poolsCell.changed = nil
            poolsCell.lock.unlock()
        }

        // The host's frames are read on a thread of their own, which also
        // answers heartbeats: see `spawnFrameReader` for why neither may wait
        // on this loop. A loop that ends, however it ends, stops the reader
        // too: nothing is left answering for a runtime that has stopped.
        let readerEventQueue = eventQueue
        let frameReaderHandle = spawnFrameReader(
            reader: frameReader,
            responder: HeartbeatResponder(
                poolsCell: poolsCell,
                dropCounters: dropCounters,
                stragglerCounters: stragglerCounters,
                liveFeedProviders: self.liveFeedProviders
            ),
            output: outputSender
        ) { event in
            switch event {
            case .frame(let frame):
                readerEventQueue.push(.frame(frame))
            case .eof:
                readerEventQueue.push(.eof)
            case .failed(let error):
                readerEventQueue.push(.readError(error))
            }
        }
        defer { frameReaderHandle.stop() }
        // The host's end is taken as the end of input from here on.
        hostGone.serve { _ = eventQueue.push(.eof) }

        // Every handler thread still running, so the end of input can wait
        // for them, a while.
        let runningHandlers = HandlerThreads()

        // Helper: spawn a handler thread for a request. The handler receives
        // input INCREMENTALLY: dispatch begins at REQ and its
        // InputStreams yield items as they arrive on the live frame queue —
        // never buffered to completion (L16).
        let initialCredit = self.limits.initialCredit
        let creditRouter = self.creditRouter
        let liveFeedProviders = self.liveFeedProviders
        let liveFeedManifest = self.parsedManifest
        // Per-request open live feeds (13.2 §Reference Media): a stop
        // (non-force Cancel) closes these taps so the run drains, and a
        // finished handler's remaining feeds are closed on reap.
        var liveFeedHandlesByRid: [MessageId: LiveFeedHandles] = [:]
        func spawnHandler(
            requestId: MessageId,
            capUrn: String,
            routingId: MessageId?,
            outputs outputPlan: ResponseOutputPlan,
            factory: @escaping OpFactory,
            frames: BlockingQueue<Frame>,
            outputSender: ChannelFrameSender,
            pendingPeerRequests: NSMutableDictionary,
            pendingPeerRequestsLock: NSLock,
            maxChunk: Int,
            eventQueue: BlockingQueue<LoopEvent>,
            feedHandles: LiveFeedHandles,
            terminal: TerminalClaim
        ) {
            runningHandlers.enter()
            Thread.detachNewThread {
                defer { runningHandlers.leave() }
                CartridgeLog.debug("handler started: cap='\(capUrn)' rid=\(requestId)")
                let frameIterator = AnyIterator<Frame> {
                    return frames.dequeue()
                }

                // Live-feed reference resolution for this request (13.2
                // §Reference Media): built per handler because it resolves
                // against THIS cap's declared args.
                let liveFeedCtx = try? LiveFeedContext(
                    capUrn: capUrn,
                    manifest: liveFeedManifest,
                    providers: liveFeedProviders,
                    handles: feedHandles
                )

                // Input streams are credited (L14): the handler's consumption
                // grants the engine's sender window; over-window chunks are
                // CREDIT_VIOLATION (L12).
                let inputPackage = demuxMultiStream(
                    frameIterator: frameIterator,
                    liveFeedCtx: liveFeedCtx,
                    credit: InputCreditContext(
                        sender: outputSender,
                        rid: requestId,
                        xid: routingId,
                        initialCredit: initialCredit
                    )
                )

                // One stream per output the cap answers on, each credited.
                let outputs = outputPlan.open { label in
                    OutputStream(
                        sender: outputSender,
                        streamId: UUID().uuidString,
                        mediaUrn: label,
                        requestId: requestId,
                        routingId: routingId,
                        maxChunk: maxChunk,
                        initialCredit: initialCredit,
                        creditRouter: creditRouter
                    )
                }
                // The request's terminal status is declared on its main output.
                let finalStatus = outputs.main.stream.finalStatusHolder

                let peer = PeerInvokerImpl(
                    sender: outputSender,
                    pendingRequests: pendingPeerRequests,
                    pendingRequestsLock: pendingPeerRequestsLock,
                    originRequestId: requestId,
                    maxChunk: maxChunk,
                    creditRouter: creditRouter,
                    initialCredit: initialCredit
                )

                // What each live feed the request opened delivered, said
                // before the terminal, which ends what the host reads of the
                // request: the run records it as the source the feed was
                // (13.2 §Reference Media).
                func reportFeeds() {
                    for tally in feedHandles.all().compactMap({ $0.tally }) {
                        var log = tally.logFrame(id: requestId)
                        log.routingId = routingId
                        try? outputSender.send(log)
                    }
                }

                do {
                    let op = factory()
                    try dispatchOp(op: op, input: inputPackage, outputs: outputs, peer: peer, network: NetworkAccess(self.livePolicy))
                    // A cancel that claimed the request first ends it with its
                    // own ERR, sent by the main loop once this reports done.
                    guard terminal.forHandler() else {
                        CartridgeLog.debug("request was cancelled first — the handler's END is not sent: rid=\(requestId)")
                        eventQueue.push(.handlerDone(requestId))
                        return
                    }
                    reportFeeds()

                    CartridgeLog.debug("handler completed OK: cap='\(capUrn)' rid=\(requestId)")
                    // The END frame carries the terminal metadata (L3/L5): the
                    // handler's declared final status, or the 1.0 default.
                    // Final progress rides IN the terminal frame — it cannot
                    // race it.
                    let declared = finalStatus.take()
                    var endFrame = Frame.endOkWith(
                        id: requestId,
                        finalPayload: nil,
                        progress: declared?.progress ?? 1.0,
                        message: declared?.message
                    )
                    endFrame.routingId = routingId
                    try? outputSender.send(endFrame)
                } catch {
                    guard terminal.forHandler() else {
                        CartridgeLog.debug("request was cancelled first — the handler's ERR is not sent: rid=\(requestId) error=\(error)")
                        eventQueue.push(.handlerDone(requestId))
                        return
                    }
                    reportFeeds()
                    CartridgeLog.warn("handler FAILED: cap='\(capUrn)' rid=\(requestId) error=\(error)")
                    var errFrame = handlerErrFrame(id: requestId, error: error)
                    errFrame.routingId = routingId
                    try? outputSender.send(errFrame)
                }
                // Notify the main loop that a handler slot is free.
                eventQueue.push(.handlerDone(requestId))
            }
        }

        // Main loop: dequeue events (frames or handler-done signals).
        mainLoop: while true {
            // Drain: admit the oldest queued request whose whole pool chain
            // has room (global arrival order, see Pools.swift) into each
            // freed slot.
            while true {
                poolsCell.lock.lock()
                let queued = poolsCell.pools!.admitNext()
                poolsCell.lock.unlock()
                guard let queued else { break }

                CartridgeLog.debug("dequeuing request: cap='\(queued.capUrn)' rid=\(queued.requestId)")

                // Notify the caller that this request has been dequeued and is
                // starting. The "dequeued" level is the counterpart to "queued":
                // on the pipeline side, ActivityTimer unpauses and resets the
                // timeout clock, and the stall tracker is touched.
                var dequeuedLog = Frame.log(
                    id: queued.requestId,
                    level: "dequeued",
                    attributionClass: .internal,
                    message: "Request dequeued, handler starting"
                )
                dequeuedLog.routingId = queued.routingId
                try? outputSender.send(dequeuedLog)

                let queuedFeedHandles = LiveFeedHandles()
                liveFeedHandlesByRid[queued.requestId] = queuedFeedHandles
                spawnHandler(
                    requestId: queued.requestId,
                    capUrn: queued.capUrn,
                    routingId: queued.routingId,
                    outputs: queued.outputs,
                    factory: queued.factory,
                    frames: queued.frames,
                    outputSender: outputSender,
                    pendingPeerRequests: pendingPeerRequests,
                    pendingPeerRequestsLock: pendingPeerRequestsLock,
                    maxChunk: self.limits.maxChunk,
                    eventQueue: eventQueue,
                    feedHandles: queuedFeedHandles,
                    terminal: {
                        let claim = TerminalClaim()
                        terminalClaims[queued.requestId] = claim
                        return claim
                    }()
                )
                handlerRoutingIds[queued.requestId] = queued.routingId
                handlerPatterns[queued.requestId] = queued.pattern
            }

            guard let event = eventQueue.dequeue() else {
                break // Queue finished (should not happen)
            }

            let frame: Frame
            switch event {
            case .handlerDone(let rid):
                // Release the request's whole pool chain — the loop-top
                // drain admits the oldest admissible queued request next
                // iteration.
                if let pattern = handlerPatterns.removeValue(forKey: rid) {
                    poolsCell.lock.lock()
                    poolsCell.pools!.release(pattern)
                    poolsCell.lock.unlock()
                }
                // Release credit waiters for this request's output streams
                // promptly (L13) — a sender blocked on credit must not hang.
                creditRouter.closeRequest(rid: rid, reason: "END")
                // A finished handler's feeds are over — close any the
                // provider hasn't observed as ended yet, and forget them.
                if let feeds = liveFeedHandlesByRid.removeValue(forKey: rid) {
                    feeds.discardAll()
                }
                terminalClaims.removeValue(forKey: rid)
                if let reason = cancelledRequests.removeValue(forKey: rid) {
                    let routingId = handlerRoutingIds.removeValue(forKey: rid) ?? nil
                    var err = Frame.err(id: rid, code: reason.terminalCode, attributionClass: reason.terminalClass, message: reason.terminalMessage)
                    err.routingId = routingId
                    try? outputSender.send(err)
                    CartridgeLog.debug("Cancelled handler finished, sent ERR: rid=\(rid)")
                } else {
                    handlerRoutingIds.removeValue(forKey: rid)
                }
                continue
            case .poolsChanged:
                continue
            case .frame(let f):
                frame = f
            case .eof:
                break mainLoop
            case .readError(let error):
                throw CartridgeRuntimeError.ioError("\(error)")
            }

            switch frame.frameType {
            case .req:
                // Extract routing_id (XID) FIRST — all error paths must include it
                let routingIdForErrors = frame.routingId

                guard let capUrn = frame.cap else {
                    var err = Frame.err(id: frame.id, code: "INVALID_REQUEST", attributionClass: .internal, message: "Request missing cap URN")
                    err.routingId = routingIdForErrors
                    try? outputSender.send(err)
                    continue
                }

                // No routed request before the host's first policy: a
                // cartridge never serves work without knowing what it may do.
                // The host's identity check belongs to the handshake and
                // comes before any policy (12.3).
                if livePolicy.current == nil && !isIdentityRequest(capUrn) {
                    var err = Frame.err(
                        id: frame.id,
                        code: "PROTOCOL_VIOLATION",
                        attributionClass: .internal,
                        message: "request for '\(capUrn)' arrived before the host sent its policy; a host sends Policy before it routes anything to a cartridge"
                    )
                    err.routingId = routingIdForErrors
                    try? outputSender.send(err)
                    continue
                }

                let rawPayload = frame.payload ?? Data()

                // Protocol v2: REQ must have empty payload — arguments come as streams
                if !rawPayload.isEmpty {
                    var err = Frame.err(
                        id: frame.id,
                        code: "PROTOCOL_ERROR",
                        attributionClass: .internal,
                        message: "REQ frame must have empty payload — use STREAM_START for arguments"
                    )
                    err.routingId = routingIdForErrors
                    try? outputSender.send(err)
                    continue
                }

                // Find Op factory (using pattern matching to support
                // wildcards) and the registered pattern that won — the
                // request's singleton pool and pool-chain key.
                let found: (factory: OpFactory, pattern: String)?
                do {
                    found = try findHandlerWithPattern(capUrn: capUrn)
                } catch {
                    var err = Frame.err(id: frame.id, code: "INVALID_REQUEST", attributionClass: .internal, message: "Request cap URN '\(capUrn)' does not parse: \(error)")
                    err.routingId = routingIdForErrors
                    try? outputSender.send(err)
                    continue
                }
                guard let (factory, pattern) = found else {
                    // A dispatched cap this binary doesn't handle is a
                    // deployment/manifest mismatch — Environment.
                    var err = Frame.err(id: frame.id, code: "NO_HANDLER", attributionClass: .environment, message: "No handler registered for cap: \(capUrn)")
                    err.routingId = routingIdForErrors
                    try? outputSender.send(err)
                    continue
                }

                // The outputs the request answers on, one stream each. The
                // main output's label is DERIVED from the cap's declared
                // effect — not chosen by the op — so an honest lib-runtime
                // cartridge satisfies the engine's effect audit by
                // construction (this also parses the cap URN; an unparseable
                // or underivable declaration fails the request here, before
                // it is registered — never falls back).
                let outputPlan: ResponseOutputPlan
                do {
                    // The handler was chosen for a cap with a definition
                    // (findHandlerWithPattern): the one its outputs are
                    // made from.
                    guard let chosen = try? CSCapUrn.fromString(pattern),
                          let definition = definitionFor(self.parsedManifest, chosen) else {
                        fatalError("BUG: a handler was chosen for '\(pattern)', which has no definition")
                    }
                    outputPlan = try ResponseOutputPlan.forCap(
                        capUrn, definition: definition, implementation: implementationName(self.parsedManifest))
                } catch {
                    CartridgeLog.error("response media derivation FAILED: cap='\(capUrn)' rid=\(frame.id) error=\(error)")
                    var err = Frame.err(
                        id: frame.id,
                        code: "HANDLER_ERROR",
                        attributionClass: .internal,
                        message: "response media derivation failed for cap '\(capUrn)': \(error.localizedDescription)"
                    )
                    err.routingId = routingIdForErrors
                    try? outputSender.send(err)
                    continue
                }

                // Create a live frame queue for forwarding frames to the
                // handler. Always created immediately so subsequent frames
                // are routed here even if the handler isn't spawned yet
                // (queued) — they accumulate until the demux drains them.
                let framesQueue = BlockingQueue<Frame>()

                // Register pending request
                pendingIncomingLock.lock()
                pendingIncoming[frame.id] = PendingIncomingRequest(
                    capUrn: capUrn,
                    frames: framesQueue
                )
                pendingIncomingLock.unlock()

                let requestId = frame.id
                let routingId = frame.routingId

                // Pool-chain admission (see Pools.swift): when every pool
                // in the request's chain has room, its handler spawns
                // immediately; otherwise it queues on its cap's singleton
                // queue with a "queued" LOG frame — frames keep arriving
                // into framesQueue regardless (L16).
                poolsCell.lock.lock()
                let arrived = poolsCell.pools!.arrive(PoolQueuedRequest(
                    factory: factory,
                    capUrn: capUrn,
                    pattern: pattern,
                    ticket: 0, // the model's, once in line
                    routingId: routingId,
                    requestId: requestId,
                    outputs: outputPlan,
                    frames: framesQueue
                ))
                poolsCell.lock.unlock()
                if case .queued(let queuePos) = arrived {
                    var logFrame = Frame.log(
                        id: requestId,
                        level: "queued",
                        attributionClass: .internal,
                        message: "Request queued (position \(queuePos) on pool '\(pattern)')"
                    )
                    logFrame.routingId = routingId
                    try? outputSender.send(logFrame)

                    CartridgeLog.debug("request queued: cap='\(capUrn)' rid=\(requestId) queue_pos=\(queuePos) pool='\(pattern)'")
                } else {
                    // Chain has room — spawn handler immediately.
                    let feedHandles = LiveFeedHandles()
                    liveFeedHandlesByRid[requestId] = feedHandles
                    spawnHandler(
                        requestId: requestId,
                        capUrn: capUrn,
                        routingId: routingId,
                        outputs: outputPlan,
                        factory: factory,
                        frames: framesQueue,
                        outputSender: outputSender,
                        pendingPeerRequests: pendingPeerRequests,
                        pendingPeerRequestsLock: pendingPeerRequestsLock,
                        maxChunk: self.limits.maxChunk,
                        eventQueue: eventQueue,
                        feedHandles: feedHandles,
                        terminal: {
                            let claim = TerminalClaim()
                            terminalClaims[requestId] = claim
                            return claim
                        }()
                    )
                    handlerRoutingIds[requestId] = routingId
                    handlerPatterns[requestId] = pattern
                }
                continue

            case .heartbeat:
                // ALREADY ANSWERED, by the reader's own thread (see
                // `spawnFrameReader`). It is passed on only so this loop
                // turns: a probe may have raised a pool's capacity, and the
                // admission at the top of the loop is what lets a waiting
                // request in.
                continue

            case .hello:
                // Unexpected HELLO after handshake - protocol error
                try outputSender.send(Frame.err(id: frame.id, code: "PROTOCOL_ERROR", attributionClass: .internal, message: "Unexpected HELLO after handshake"))

            // case .res: REMOVED - old single-response protocol no longer supported

            case .chunk:
                // Forward frame to appropriate stream

                // Check if this is a chunk for an incoming request
                pendingIncomingLock.lock()
                if let pendingReq = pendingIncoming[frame.id] {
                    pendingReq.frames.push(frame)
                    pendingIncomingLock.unlock()
                    continue
                }
                pendingIncomingLock.unlock()

                // Not an incoming request chunk - must be a peer response chunk
                pendingPeerRequestsLock.lock()
                if let pending = pendingPeerRequests[frame.id] as? PendingPeerRequest {
                    pending.continuation.yield(frame)
                }
                pendingPeerRequestsLock.unlock()

            case .end:
                // Forward frame to appropriate stream and finish it

                // Check if this is the end of an incoming request
                pendingIncomingLock.lock()
                if let pendingReq = pendingIncoming.removeValue(forKey: frame.id) {
                    CartridgeLog.debug("END routed to active_request rid=\(frame.id)")
                    pendingReq.frames.push(frame)
                    pendingReq.frames.finish()
                    pendingIncomingLock.unlock()
                    continue
                }
                pendingIncomingLock.unlock()

                // Not an incoming request end - must be a peer response end
                pendingPeerRequestsLock.lock()
                if let pending = pendingPeerRequests[frame.id] as? PendingPeerRequest {
                    CartridgeLog.debug("PEER_END received: peer_rid=\(frame.id)")
                    pending.continuation.yield(frame)
                    pending.continuation.finish()
                    pendingPeerRequests.removeObject(forKey: frame.id)
                } else {
                    CartridgeLog.warn("END for unknown rid=\(frame.id)")
                }
                pendingPeerRequestsLock.unlock()

            case .err:
                // Error frame from host — forward to the active request's
                // demux (which errors all its open streams) or to the pending
                // peer request, then finish the stream.
                CartridgeLog.debug("ERR received: rid=\(frame.id) code=\(frame.errorCode ?? "?") msg=\(frame.errorMessage ?? "?")")
                pendingIncomingLock.lock()
                if let pendingReq = pendingIncoming.removeValue(forKey: frame.id) {
                    pendingReq.frames.push(frame)
                    pendingReq.frames.finish()
                    pendingIncomingLock.unlock()
                    continue
                }
                pendingIncomingLock.unlock()

                pendingPeerRequestsLock.lock()
                if let pending = pendingPeerRequests[frame.id] as? PendingPeerRequest {
                    pending.continuation.yield(frame)
                    pending.continuation.finish()
                    pendingPeerRequests.removeObject(forKey: frame.id)
                }
                pendingPeerRequestsLock.unlock()

            case .log:
                // Log frames from peer responses — forward to the pending peer request
                // so demuxPeerResponse delivers them as PeerResponseItem.log items.
                pendingPeerRequestsLock.lock()
                if let pending = pendingPeerRequests[frame.id] as? PendingPeerRequest {
                    pending.continuation.yield(frame)
                }
                pendingPeerRequestsLock.unlock()

            case .streamStart:
                // Forward frame to appropriate stream

                // Check if this is for an incoming request
                pendingIncomingLock.lock()
                if let pendingReq = pendingIncoming[frame.id] {
                    pendingReq.frames.push(frame)
                    pendingIncomingLock.unlock()
                    continue
                }
                pendingIncomingLock.unlock()

                // Not an incoming request - must be a peer response stream
                pendingPeerRequestsLock.lock()
                if let pending = pendingPeerRequests[frame.id] as? PendingPeerRequest {
                    pending.continuation.yield(frame)
                }
                pendingPeerRequestsLock.unlock()

            case .streamEnd:
                // Forward frame to appropriate stream

                // Check if this is for an incoming request
                pendingIncomingLock.lock()
                if let pendingReq = pendingIncoming[frame.id] {
                    pendingReq.frames.push(frame)
                    pendingIncomingLock.unlock()
                    continue
                }
                pendingIncomingLock.unlock()

                // Not an incoming request - must be a peer response stream
                pendingPeerRequestsLock.lock()
                if let pending = pendingPeerRequests[frame.id] as? PendingPeerRequest {
                    pending.continuation.yield(frame)
                }
                pendingPeerRequestsLock.unlock()

            case .closeStream:
                // The tap-off (15.2 §Runs Stop): close the request's live
                // feed taps — the feeds end, the handler drains its input,
                // and the request ends NATURALLY with END and complete
                // outputs. Nothing is cancelled; host-side request state is
                // untouched. A CloseStream for a request holding no open feed
                // is a caller's mistake, logged and ignored — it never turns
                // into an abort. `streamId` names one feed; nil closes them all.
                let targetRid = frame.id
                let closed = liveFeedHandlesByRid[targetRid]?.close(streamId: frame.streamId) ?? 0
                if closed == 0 {
                    CartridgeLog.debug("CloseStream for a request with no matching open live feed — nothing to close, request continues: rid=\(targetRid) stream=\(frame.streamId ?? "*")")
                } else {
                    CartridgeLog.debug("CloseStream: closed \(closed) live feed(s) — the run drains and ends naturally: rid=\(targetRid)")
                }

            case .cancel:
                let targetRid = frame.id
                // The attribution rides in meta like an ERR's; a Cancel with
                // none is still a cancel (unattributed).
                guard let reason = frame.cancelReason() else {
                    preconditionFailure("a Cancel frame always yields a reason")
                }
                CartridgeLog.debug("Cancel received: rid=\(targetRid) code=\(reason.terminalCode) class=\(reason.terminalClass.rawValue) forceKill=\(reason.forceKill)")

                // Close any live feeds the request holds so a capture source
                // does not keep producing for a request that is ending with
                // ERR.
                if let feeds = liveFeedHandlesByRid.removeValue(forKey: targetRid) {
                    feeds.discardAll()
                }

                // Case 1: Queued on its singleton pool — remove it (it
                // holds no chain slots) and send ERR.
                poolsCell.lock.lock()
                let removedQueued = poolsCell.pools!.removeQueued(requestId: targetRid)
                poolsCell.lock.unlock()
                if let queued = removedQueued {
                    pendingIncomingLock.lock()
                    if let pending = pendingIncoming.removeValue(forKey: targetRid) {
                        pending.frames.finish()
                    }
                    pendingIncomingLock.unlock()
                    var err = Frame.err(id: targetRid, code: reason.terminalCode, attributionClass: reason.terminalClass, message: "\(reason.terminalMessage) (while queued)")
                    err.routingId = queued.routingId
                    try? outputSender.send(err)
                    CartridgeLog.debug("Cancelled queued request: rid=\(targetRid)")
                    continue
                }

                // Case 2: its handler is running — a cooperative cancel. The
                // handler may already have ended the request and not yet
                // reported done: then a cancel's ERR would be a second
                // terminal, and the cancel adds nothing. Otherwise the cancel
                // ends it: its input stops (a reader of it gets `.abandoned`),
                // its credit waiters and peer calls are released, and its ERR
                // is sent when the handler reports done. A handler whose input
                // has already ended is still running, and still cancelled.
                guard let terminal = terminalClaims[targetRid] else {
                    // Case 3: unknown — already ended, or never seen.
                    CartridgeLog.warn("Cancel for unknown rid=\(targetRid) — ignoring")
                    continue
                }
                guard terminal.forCancel() else {
                    CartridgeLog.debug("Cancel for rid=\(targetRid) whose handler already ended it — nothing to send")
                    continue
                }
                cancelledRequests[targetRid] = reason
                pendingIncomingLock.lock()
                let pending = pendingIncoming.removeValue(forKey: targetRid)
                pendingIncomingLock.unlock()
                // Finishing the queue ends the handler's frame iterator.
                pending?.frames.finish()
                // Release any credit-blocked writers immediately (L13,
                // L17) — a cancelled producer must not hang on credit.
                creditRouter.closeRequest(rid: targetRid, reason: reason.terminalCode)

                // Cancel peer calls originating from this request
                pendingPeerRequestsLock.lock()
                var peerRidsToCancel: [MessageId] = []
                for key in pendingPeerRequests.allKeys {
                    if let rid = key as? MessageId,
                       let peerCall = pendingPeerRequests[rid] as? PendingPeerRequest,
                       peerCall.originRequestId == targetRid {
                        peerRidsToCancel.append(rid)
                        peerCall.continuation.finish()
                    }
                }
                for rid in peerRidsToCancel {
                    pendingPeerRequests.removeObject(forKey: rid)
                    // Peer calls end under the SAME reason — a peer of an
                    // aborted request is collateral of the same failure.
                    let cancel = Frame.cancel(targetRid: rid, reason: reason)
                    try? outputSender.send(cancel)
                }
                pendingPeerRequestsLock.unlock()

                CartridgeLog.info("Cancelled in-flight request (cooperative): rid=\(targetRid)")

            case .credit:
                // Flow-control grant for a stream a local sender is writing.
                // Route to the matching CreditGate; an unmatched grant (request
                // already finished, or the sender is not credit-registered) is
                // a correct no-op, since grants only unblock.
                creditRouter.grant(frame)

            case .relayNotify, .relayState:
                // Relay frame types should NEVER reach the cartridge runtime — they are
                // intercepted by the relay layer. If one arrives here, it's a
                // protocol violation.
                throw CartridgeRuntimeError.protocolError("Relay frame type \(frame.frameType) must not reach cartridge runtime")

            case .policy:
                // The host's new policy (12.2 §Policy): every handler's
                // network() reads it at its next check, running ones too.
                let policy: HostPolicy?
                do {
                    policy = try frame.hostPolicy()
                } catch {
                    throw CartridgeRuntimeError.protocolError("\(error)")
                }
                guard let policy else {
                    fatalError("BUG: a Policy frame always answers hostPolicy()")
                }
                livePolicy.set(policy)
            }
        }

        // The host has closed stdin, or its process has ended (docs 13.1,
        // "When the host goes"): nothing more will ask this cartridge for
        // anything, and nothing it writes will be read. Every live feed is
        // closed and what it still holds is dropped, as an abort's is, and every
        // running handler is cancelled as a Cancel does, writing no frame:
        // its input ends, a writer waiting for credit is released, and its
        // peer calls go unanswered. A handler that reads a feed whole ends
        // with the feed; one that does not end within the grace is not
        // waited for, and the process exits.
        let grace = Date().addingTimeInterval(CartridgeRuntime.hostGoneGrace)
        for feeds in liveFeedHandlesByRid.values {
            feeds.discardAll()
        }
        pendingIncomingLock.lock()
        let ending = pendingIncoming.values.map { $0.frames }
        pendingIncoming.removeAll()
        pendingIncomingLock.unlock()
        for frames in ending {
            frames.finish()
        }
        creditRouter.closeAll(reason: "CANCELLED")
        pendingPeerRequestsLock.lock()
        for value in pendingPeerRequests.allValues {
            (value as? PendingPeerRequest)?.continuation.finish()
        }
        pendingPeerRequests.removeAllObjects()
        pendingPeerRequestsLock.unlock()
        runningHandlers.waitUntilNone(before: grace)
        // Exits here rather than returning: a handler still running past the
        // grace would go on running in whatever the cartridge does next.
        exit(0)
    }

    /// How long a cartridge whose host has gone (its stdin closed, or the
    /// host's process ended) waits for its cancelled handlers to return
    /// before it exits (docs 13.1, "When the host goes"). (matches the
    /// reference's HOST_GONE_GRACE)
    public static let hostGoneGrace: TimeInterval = 2

    // MARK: - Handshake

    private func performHandshake(reader: FrameReader, writer: FrameWriter) throws {
        // Delegate to the wire layer's cartridge-side handshake: it enforces
        // the protocol-version match (L1), requires all limit fields, and
        // negotiates the element-wise minimum of every limit including
        // initial_credit. It also sends our HELLO with the
        // manifest — the ONLY way to communicate cartridge capabilities.
        // Materialize the concurrency pools BEFORE the handshake — the
        // HELLO carries the full pool-state map (see Pools.swift), and a
        // declaration that does not resolve against the registered handlers
        // is a cartridge-author bug surfaced right here, at startup.
        handlersLock.lock()
        let patterns = handlers.map { $0.cap.toString() }
        handlersLock.unlock()
        let declarations = parsedManifest.poolDeclarations ?? PoolDeclarations()
        let materialized: RuntimePools
        do {
            materialized = try RuntimePools(handlerPatterns: patterns, declarations: declarations)
        } catch {
            throw CartridgeRuntimeError.handshakeFailed("concurrency pools: \(error)")
        }
        poolsCell.lock.lock()
        poolsCell.pools = materialized
        let poolSnapshot = materialized.snapshot()
        poolsCell.lock.unlock()

        do {
            let negotiated = try acceptHandshakeWithManifest(
                reader: reader,
                writer: writer,
                manifest: manifestData,
                poolStates: poolSnapshot
            )
            self.limits = negotiated
        } catch let error as FrameError {
            throw CartridgeRuntimeError.handshakeFailed("\(error)")
        }
    }

    // MARK: - Accessors

    /// Get the negotiated protocol limits
    public var negotiatedLimits: Limits {
        return limits
    }
}


/// What the watch of the host does when the host's process ends: before the
/// main loop serves, the process exits (no handler runs yet); once it serves,
/// the loop takes it as the end of input.
private final class HostGoneSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (() -> Void)?

    /// The main loop serves: the host's end is `action` from now on.
    func serve(_ action: @escaping () -> Void) {
        lock.lock()
        self.action = action
        lock.unlock()
    }

    /// The host's process has ended.
    func fire() {
        lock.lock()
        let action = self.action
        lock.unlock()
        guard let action else {
            exit(0)
        }
        action()
    }
}

/// The handler threads still running.
private final class HandlerThreads: @unchecked Sendable {
    private let condition = NSCondition()
    private var count = 0

    func enter() {
        condition.lock()
        count += 1
        condition.unlock()
    }

    func leave() {
        condition.lock()
        count -= 1
        condition.broadcast()
        condition.unlock()
    }

    /// Wait until none runs, or until `deadline`.
    func waitUntilNone(before deadline: Date) {
        condition.lock()
        defer { condition.unlock() }
        while count > 0 {
            if !condition.wait(until: deadline) {
                return
            }
        }
    }
}
