import Foundation
@preconcurrency import SwiftCBOR

/// Protocol version 6: the host tells its cartridges what they may do with a
/// Policy frame (15), sent after the handshake and on every change. It keeps
/// version 5's streams per declared output (key 21), explicit diagnostic
/// attribution, cartridge handler capacity, credit-based flow control and
/// terminal metadata. Every other version is rejected during handshake.
public let CBOR_PROTOCOL_VERSION: UInt8 = 6

/// Default maximum frame size (3.5 MB) - safe margin below 3.75MB limit
/// Larger payloads automatically use CHUNK frames
public let DEFAULT_MAX_FRAME: Int = 3_670_016

/// Default maximum chunk size (256 KB)
public let DEFAULT_MAX_CHUNK: Int = 262_144

/// Default maximum reorder buffer size (per-flow frame count)
public let DEFAULT_MAX_REORDER_BUFFER: Int = 64

/// Default initial credit window per stream, in CHUNK frames.
/// A sender may emit this many CHUNKs per stream before it must wait for a
/// CREDIT grant. 32 chunks ≈ 8 MiB at the default max_chunk (256 KiB).
public let DEFAULT_INITIAL_CREDIT: UInt64 = 32

/// Hard limit for frame size (16 MB) - prevents memory exhaustion
public let MAX_FRAME_HARD_LIMIT: Int = 16 * 1024 * 1024

/// Frame type discriminator. A frame type's wire number is the proved model's
/// (`code` and `FrameType.fromCode`, ProtocolModel.swift); the cases carry none.
public enum FrameType: Sendable {
    /// Handshake frame for negotiating limits
    case hello
    /// Request to invoke a cap
    case req
    /// Streaming data chunk
    case chunk
    /// Stream complete marker
    case end
    /// Log/progress message
    case log
    /// Error message
    case err
    /// Health monitoring ping/pong - either side can send, receiver must respond with same ID
    case heartbeat
    /// Announce new stream for a request (multiplexed streaming)
    case streamStart
    /// End a specific stream (multiplexed streaming)
    case streamEnd
    /// Relay capability advertisement (slave → master). Carries aggregate manifest + limits.
    case relayNotify
    /// Relay host system resources + cap demands (master → slave). Carries opaque resource payload.
    case relayState
    /// Cancel a specific in-flight request by RID. Carries the optional force_kill
    /// flag and, like ERR, its attribution in `meta` (code / attribution_class /
    /// message) — all optional; an unattributed Cancel still cancels.
    case cancel
    /// Grant per-stream flow-control credit (in CHUNK units) to the sender of a
    /// stream. Non-flow: bypasses seq assignment and reorder buffers, and is
    /// forwarded end-to-end by intermediaries (never originated or absorbed).
    case credit
    /// Close a request's live input stream(s) — the tap-off (15.2 §Runs Stop).
    /// The receiving runtime closes the request's open feed taps; the request
    /// drains and ends NATURALLY with END and complete outputs. Not a cancel:
    /// host-side request state is untouched. `streamId` names one stream;
    /// absent means every live feed the request holds.
    case closeStream
    /// What the host allows its cartridges to do, as it stands now (12.2
    /// §Policy): host → cartridge only, after the handshake and on every
    /// change. Non-flow, id 0; `meta.network` is required.
    case policy

    /// All variants, for counter arrays and snapshot serialization
    /// (matches Rust FrameType::ALL).
    public static let all: [FrameType] = [
        .hello, .req, .chunk, .end, .log, .err, .heartbeat,
        .streamStart, .streamEnd, .relayNotify, .relayState, .cancel, .credit, .closeStream,
        .policy,
    ]

    /// Stable snake_case name (the snapshot contract for mirrors and
    /// traces; matches Rust FrameType::as_str).
    public var asString: String {
        switch self {
        case .hello: return "hello"
        case .req: return "req"
        case .chunk: return "chunk"
        case .end: return "end"
        case .log: return "log"
        case .err: return "err"
        case .heartbeat: return "heartbeat"
        case .streamStart: return "stream_start"
        case .streamEnd: return "stream_end"
        case .relayNotify: return "relay_notify"
        case .relayState: return "relay_state"
        case .cancel: return "cancel"
        case .credit: return "credit"
        case .closeStream: return "close_stream"
        case .policy: return "policy"
        }
    }
}

/// Message ID - either a 16-byte UUID or a simple integer
public enum MessageId: Equatable, Hashable, Sendable {
    case uuid(Data)
    case uint(UInt64)

    /// Create a new random UUID message ID
    public static func newUUID() -> MessageId {
        return .uuid(UUID().data)
    }

    /// Create from a UUID
    public init(uuid: UUID) {
        self = .uuid(uuid.data)
    }

    /// Create from a UUID string
    public init?(uuidString: String) {
        guard let uuid = UUID(uuidString: uuidString) else {
            return nil
        }
        self = .uuid(uuid.data)
    }

    /// Convert to UUID if this is a UUID
    public var uuid: UUID? {
        if case .uuid(let data) = self, data.count == 16 {
            return UUID(data: data)
        }
        return nil
    }

    /// Get the UUID string if this is a UUID
    public var uuidString: String? {
        return uuid?.uuidString
    }

    /// Get the byte representation of this message ID
    /// - For UUID: returns 16 bytes
    /// - For Uint: returns 8 bytes (big-endian)
    public func asBytes() -> Data {
        switch self {
        case .uuid(let data):
            return data
        case .uint(let n):
            var bytes = Data(count: 8)
            bytes[0] = UInt8((n >> 56) & 0xFF)
            bytes[1] = UInt8((n >> 48) & 0xFF)
            bytes[2] = UInt8((n >> 40) & 0xFF)
            bytes[3] = UInt8((n >> 32) & 0xFF)
            bytes[4] = UInt8((n >> 24) & 0xFF)
            bytes[5] = UInt8((n >> 16) & 0xFF)
            bytes[6] = UInt8((n >> 8) & 0xFF)
            bytes[7] = UInt8(n & 0xFF)
            return bytes
        }
    }
}

extension MessageId: CustomStringConvertible {
    public var description: String {
        switch self {
        case .uuid(let data):
            if let uuid = UUID(data: data) {
                return uuid.uuidString
            }
            return "<invalid-uuid>"
        case .uint(let n):
            return "\(n)"
        }
    }
}

/// Negotiated protocol limits
public struct Limits: Sendable {
    /// Maximum frame size in bytes
    public var maxFrame: Int
    /// Maximum chunk payload size in bytes
    public var maxChunk: Int
    /// Maximum reorder buffer size per flow (frame count)
    public var maxReorderBuffer: Int
    /// Initial per-stream credit window in CHUNK frames
    public var initialCredit: UInt64

    public init(maxFrame: Int = DEFAULT_MAX_FRAME, maxChunk: Int = DEFAULT_MAX_CHUNK, maxReorderBuffer: Int = DEFAULT_MAX_REORDER_BUFFER, initialCredit: UInt64 = DEFAULT_INITIAL_CREDIT) {
        self.maxFrame = maxFrame
        self.maxChunk = maxChunk
        self.maxReorderBuffer = maxReorderBuffer
        self.initialCredit = initialCredit
    }

    /// The limits two ends share: the smaller of each proposal. The credit
    /// window is the proved model's decision (`negotiateInitialCredit`): a
    /// window that negotiates to zero is refused, because no stream could ever
    /// move under it.
    public func negotiate(with other: Limits) throws -> Limits {
        guard let window = negotiateInitialCredit(ours: self.initialCredit, theirs: other.initialCredit) else {
            throw FrameError.handshakeFailed(
                "Protocol violation: initial_credit negotiates to zero (ours \(self.initialCredit), theirs \(other.initialCredit)) — a stream needs a window of at least one chunk"
            )
        }
        return Limits(
            maxFrame: min(self.maxFrame, other.maxFrame),
            maxChunk: min(self.maxChunk, other.maxChunk),
            maxReorderBuffer: min(self.maxReorderBuffer, other.maxReorderBuffer),
            initialCredit: window
        )
    }
}

/// What a LOG frame says, read by its wire contract: a progress LOG, or an
/// attributed diagnostic. Every receiver reads a LOG through
/// `Frame.logRecord()`, so each holds a LOG to the same contract. Mirrors the
/// reference's `LogRecord`.
public enum LogRecord: Equatable {
    /// Level "progress": the value the frame carries, within [0, 1], and its
    /// message, empty when the frame carries none.
    case progress(progress: Float, message: String)
    /// Any other level: what the source said, at that level, and whose problem
    /// it declared it to be.
    case diagnostic(level: String, message: String, attributionClass: AttributionClass, argUrn: String?)
}

/// A CBOR protocol frame
public struct Frame: @unchecked Sendable {
    /// Protocol version (always CBOR_PROTOCOL_VERSION)
    public var version: UInt8 = CBOR_PROTOCOL_VERSION
    /// Frame type
    public var frameType: FrameType
    /// Message ID for correlation (request ID)
    public var id: MessageId
    /// Routing ID assigned by RelaySwitch for routing decisions
    /// Separates logical request ID (id) from routing concerns
    /// RelaySwitch assigns this when REQ arrives, all response frames carry it
    public var routingId: MessageId?
    /// Stream ID for multiplexed streams (used in STREAM_START, CHUNK, STREAM_END)
    public var streamId: String?
    /// Media URN for stream type identification (used in STREAM_START)
    public var mediaUrn: String?
    /// Sequence number within a flow (per request ID).
    /// Assigned centrally by SeqAssigner at the output stage (writer thread).
    /// Monotonically increasing for all frame types within the same RID.
    public var seq: UInt64 = 0
    /// Content type of payload (MIME-like)
    public var contentType: String?
    /// Metadata map
    public var meta: [String: CBOR]?
    /// Binary payload
    public var payload: Data?
    /// Total length for chunked transfers (first chunk only)
    public var len: UInt64?
    /// Byte offset in chunked stream
    public var offset: UInt64?
    /// End of stream marker
    public var eof: Bool?
    /// Cap URN (for requests)
    public var cap: String?
    /// Chunk sequence index within stream (CHUNK frames only, starts at 0)
    public var chunkIndex: UInt64?
    /// Total chunk count (STREAM_END frames only, by source's reckoning)
    public var chunkCount: UInt64?
    /// FNV-1a checksum of payload (CHUNK frames only)
    public var checksum: UInt64?
    /// Whether the producer used emit_list_item (true) or write (false).
    /// Set on STREAM_START frames. nil means legacy producer that didn't set it.
    public var isSequence: Bool?
    /// Whether Cancel should force-kill the cartridge process (true) or cooperatively cancel (false).
    /// Present on Cancel frames only.
    public var forceKill: Bool?
    /// Flow-control credit grant in CHUNK units. Present on Credit frames only.
    public var credit: UInt64?
    /// Whether the stream makes no length promise (no chunk_count on STREAM_END,
    /// receivers must consume incrementally). Present on STREAM_START frames only.
    public var unbounded: Bool?
    /// Which output of the cap this response stream is, when it is not the
    /// main one: that output's media URN. The stream of a cap's MAIN output
    /// (the one the cap URN's `out=` states) carries none — it is the cap's
    /// answer, and whoever asked knows what they asked for without the cap's
    /// definition. A request stream is an argument and carries none either.
    /// `mediaUrn` says what the data is; two outputs may carry one type, and
    /// this says which of them the stream is. STREAM_START only (key 21).
    public var output: String?

    public init(frameType: FrameType, id: MessageId) {
        self.frameType = frameType
        self.id = id
    }

    // MARK: - Factory Methods

    /// Create a HELLO frame for handshake (host side - no manifest)
    public static func hello(limits: Limits) -> Frame {
        var frame = Frame(frameType: .hello, id: .uint(0))
        frame.meta = [
            "max_frame": .unsignedInt(UInt64(limits.maxFrame)),
            "max_chunk": .unsignedInt(UInt64(limits.maxChunk)),
            "max_reorder_buffer": .unsignedInt(UInt64(limits.maxReorderBuffer)),
            "initial_credit": .unsignedInt(limits.initialCredit),
            "version": .unsignedInt(UInt64(CBOR_PROTOCOL_VERSION))
        ]
        return frame
    }

    /// Create a HELLO frame for handshake with manifest (cartridge side).
    /// The manifest is JSON-encoded cartridge metadata including name,
    /// version, and caps. `poolStates` is the cartridge's mandatory
    /// concurrency-pool state map (see Pools.swift).
    public static func helloWithManifest(limits: Limits, manifest: Data, poolStates: PoolStates) -> Frame {
        var frame = Frame(frameType: .hello, id: .uint(0))
        frame.meta = [
            "max_frame": .unsignedInt(UInt64(limits.maxFrame)),
            "max_chunk": .unsignedInt(UInt64(limits.maxChunk)),
            "max_reorder_buffer": .unsignedInt(UInt64(limits.maxReorderBuffer)),
            "initial_credit": .unsignedInt(limits.initialCredit),
            "version": .unsignedInt(UInt64(CBOR_PROTOCOL_VERSION)),
            "manifest": .byteString([UInt8](manifest)),
            metaPools: .byteString([UInt8](encodePoolStates(poolStates)))
        ]
        return frame
    }

    /// A heartbeat PROBE carrying the operator's desired `configured`
    /// values (host→cartridge). The plain probe is `Frame.heartbeat`.
    /// (matches Rust Frame::heartbeat_with_desired)
    public static func heartbeatWithDesired(id: MessageId, desired: DesiredCapacities) -> Frame {
        var frame = Frame.heartbeat(id: id)
        frame.meta = [
            metaDesiredCapacities: .byteString([UInt8](encodeDesired(desired)))
        ]
        return frame
    }

    /// Create a REQ frame for invoking a cap
    public static func req(id: MessageId, capUrn: String, payload: Data, contentType: String) -> Frame {
        var frame = Frame(frameType: .req, id: id)
        frame.cap = capUrn
        frame.payload = payload
        frame.contentType = contentType
        return frame
    }

    // Frame.res() REMOVED - old single-response protocol no longer supported
    // Use stream multiplexing: STREAM_START + CHUNK + STREAM_END + END

    /// Create a CHUNK frame for multiplexed streaming.
    /// Each chunk belongs to a specific stream within a request.
    ///
    /// - Parameters:
    ///   - reqId: The request ID this chunk belongs to
    ///   - streamId: The stream ID this chunk belongs to
    ///   - seq: Sequence number within the stream
    ///   - payload: Chunk data
    ///   - chunkIndex: Chunk sequence index (starts at 0)
    ///   - checksum: FNV-1a checksum of payload
    public static func chunk(reqId: MessageId, streamId: String, seq: UInt64, payload: Data, chunkIndex: UInt64, checksum: UInt64) -> Frame {
        var frame = Frame(frameType: .chunk, id: reqId)
        frame.streamId = streamId
        frame.seq = seq
        frame.payload = payload
        frame.chunkIndex = chunkIndex
        frame.checksum = checksum
        return frame
    }

    /// Create a CHUNK frame with offset info (for large binary transfers).
    /// Used for multiplexed streaming with offset tracking.
    public static func chunkWithOffset(
        reqId: MessageId,
        streamId: String,
        seq: UInt64,
        payload: Data,
        offset: UInt64,
        totalLen: UInt64?,
        isLast: Bool,
        chunkIndex: UInt64,
        checksum: UInt64
    ) -> Frame {
        var frame = Frame(frameType: .chunk, id: reqId)
        frame.streamId = streamId
        frame.seq = seq
        frame.payload = payload
        frame.offset = offset
        frame.chunkIndex = chunkIndex
        frame.checksum = checksum
        if chunkIndex == 0 {
            frame.len = totalLen
        }
        if isLast {
            frame.eof = true
        }
        return frame
    }

    /// Create an END frame to mark stream completion.
    /// Does NOT set exit_code — absence of exit_code in meta means failure.
    /// Use `endOk` for successful completion (exit_code=0).
    public static func end(id: MessageId, finalPayload: Data? = nil) -> Frame {
        var frame = Frame(frameType: .end, id: id)
        frame.payload = finalPayload
        frame.eof = true
        return frame
    }

    /// Create an END frame with exit_code=0 (success).
    /// Only exit_code=0 means success. Absence of exit_code or any non-zero value means failure.
    public static func endOk(id: MessageId, finalPayload: Data? = nil) -> Frame {
        var frame = Frame(frameType: .end, id: id)
        frame.payload = finalPayload
        frame.eof = true
        frame.meta = ["exit_code": .unsignedInt(0)]
        return frame
    }

    /// Create an END frame with exit_code=0 (success) carrying terminal metadata.
    /// `progress` is the authoritative final progress value delivered with the
    /// terminal frame itself (so it can never race it); `message` is an optional
    /// final status message. A successful END without an explicit progress reads
    /// as 1.0 via `finalProgress()`.
    public static func endOkWith(id: MessageId, finalPayload: Data? = nil, progress: Double? = nil, message: String? = nil) -> Frame {
        var frame = Frame.endOk(id: id, finalPayload: finalPayload)
        var meta = frame.meta ?? [:]
        if let progress = progress {
            meta["progress"] = .double(progress)
        }
        if let message = message {
            meta["message"] = .utf8String(message)
        }
        frame.meta = meta
        return frame
    }

    /// Read the final progress from an END frame's terminal metadata.
    /// Returns the explicit `progress` meta value when present; a successful END
    /// (exit_code=0) without an explicit value reads as 1.0. Non-END frames and
    /// unsuccessful ENDs without a value return nil.
    public func finalProgress() -> Double? {
        guard frameType == .end else { return nil }
        if let value = meta?["progress"] {
            switch value {
            case .double(let d): return d
            case .float(let f): return Double(f)
            case .half(let h): return Double(h)
            case .unsignedInt(let n): return Double(n)
            case .negativeInt(let n): return Double(-1 - Int64(n))
            default: break
            }
        }
        if exitCode == 0 {
            return 1.0
        }
        return nil
    }

    /// Read the final status message from an END frame's terminal metadata.
    public func finalMessage() -> String? {
        guard frameType == .end, let meta = meta, case .utf8String(let s) = meta["message"] else {
            return nil
        }
        return s
    }

    /// Read exit_code from an END frame's meta. Returns nil if absent.
    public var exitCode: Int64? {
        guard let meta = meta, let value = meta["exit_code"] else { return nil }
        switch value {
        case .unsignedInt(let n): return Int64(n)
        case .negativeInt(let n): return -1 - Int64(n)
        default: return nil
        }
    }

    /// Create an attributed non-progress LOG frame.
    public static func log(
        id: MessageId,
        level: String,
        attributionClass: AttributionClass,
        message: String,
        argUrn: String? = nil
    ) -> Frame {
        precondition(!level.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "LOG level must be nonempty")
        precondition(level != "progress", "progress logs must use Frame.progress")
        precondition(!message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "LOG message must be nonempty")
        precondition(argUrn?.isEmpty != true, "LOG arg_urn must be nonempty when present")
        var frame = Frame(frameType: .log, id: id)
        var meta: [String: CBOR] = [
            "level": .utf8String(level),
            "message": .utf8String(message),
            "attribution_class": .utf8String(attributionClass.rawValue)
        ]
        if let argUrn { meta["arg_urn"] = .utf8String(argUrn) }
        frame.meta = meta
        return frame
    }

    /// Create a LOG frame with progress (0.0–1.0) and a human-readable status message.
    ///
    /// The value is encoded as a CBOR **double**, matching the reference
    /// (`Frame::progress` stores `ciborium::Value::Float(progress as f64)`) and
    /// matching this file's own END terminal-progress path (`endOkWith`), which
    /// has always used `.double`. This was the one place in the frame layer that
    /// wrote single-precision `.float`, and it was the one progress path that
    /// failed: the engine saw a `level="progress"` LOG whose numeric value it
    /// could not read, and rejected the frame. Progress is a fraction in [0,1] —
    /// double costs 4 bytes more per frame and removes an entire divergence.
    public static func progress(id: MessageId, progress: Float, message: String) -> Frame {
        var frame = Frame(frameType: .log, id: id)
        frame.meta = [
            "level": .utf8String("progress"),
            "message": .utf8String(message),
            "progress": .double(Double(progress))
        ]
        return frame
    }

    /// Create an ERR frame carrying the full failure identity: the emitter's
    /// machine-readable `code` (e.g. `CONTEXT_OVERFLOW`), the failure CLASS
    /// (whose problem it is — declared at the error's definition site, see
    /// `AttributionClass`), the human message, and — when the failure is
    /// attributed to a specific argument at the emit source — the media URN
    /// of that argument. ERR meta contract (docs/12.2 +
    /// docs/failure-taxonomy.md): `code` + `attribution_class` + `message`, all text,
    /// plus an OPTIONAL `arg_urn` entry that is ABSENT when there is no
    /// attribution (never an empty string).
    public static func err(id: MessageId, code: String, attributionClass: AttributionClass, message: String, argUrn: String? = nil) -> Frame {
        precondition(!code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "ERR code must be nonempty")
        precondition(!message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "ERR message must be nonempty")
        precondition(argUrn?.isEmpty != true, "ERR arg_urn must be nonempty when present")
        var frame = Frame(frameType: .err, id: id)
        var meta: [String: CBOR] = [
            "code": .utf8String(code),
            "attribution_class": .utf8String(attributionClass.rawValue),
            "message": .utf8String(message)
        ]
        if let argUrn = argUrn {
            meta["arg_urn"] = .utf8String(argUrn)
        }
        frame.meta = meta
        return frame
    }

    /// The same ERR frame with the emitter's `hint`: the next thing a person
    /// does about the failure, such as the command that installs what is
    /// missing. A hint is advice, not identity: it changes neither the code
    /// nor the class. The key is ABSENT when the emitter has none, never an
    /// empty string. (matches Rust `Frame::with_hint`)
    public func withHint(_ hint: String) -> Frame {
        precondition(frameType == .err, "only an ERR frame carries a hint")
        precondition(!hint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "ERR hint must be nonempty when present")
        var frame = self
        var meta = frame.meta ?? [:]
        meta["hint"] = .utf8String(hint)
        frame.meta = meta
        return frame
    }

    /// Create a HEARTBEAT frame for health monitoring.
    /// Either side can send; receiver must respond with HEARTBEAT using the same ID.
    public static func heartbeat(id: MessageId) -> Frame {
        return Frame(frameType: .heartbeat, id: id)
    }

    /// Create a STREAM_START frame to announce a new stream within a request.
    /// Used for multiplexed streaming - multiple streams can exist per request.
    ///
    /// - Parameters:
    ///   - reqId: The request ID this stream belongs to
    ///   - streamId: Unique ID for this stream (UUID generated by sender)
    ///   - mediaUrn: Media URN identifying the stream's data type
    ///   - isSequence: Whether the producer will use emit_list_item (true) or write (false).
    ///     nil for host/relay frames where the wire format isn't relevant.
    public static func streamStart(reqId: MessageId, streamId: String, mediaUrn: String, isSequence: Bool? = nil) -> Frame {
        var frame = Frame(frameType: .streamStart, id: reqId)
        frame.streamId = streamId
        frame.mediaUrn = mediaUrn
        frame.isSequence = isSequence
        return frame
    }

    /// Create a STREAM_START frame for an UNBOUNDED stream — one that makes no
    /// length promise. Its STREAM_END may omit chunk_count, and receivers must
    /// consume it incrementally (never buffer to completion).
    public static func streamStartUnbounded(reqId: MessageId, streamId: String, mediaUrn: String, isSequence: Bool? = nil) -> Frame {
        var frame = Frame.streamStart(reqId: reqId, streamId: streamId, mediaUrn: mediaUrn, isSequence: isSequence)
        frame.unbounded = true
        return frame
    }

    /// Whether this STREAM_START announces an unbounded stream.
    /// Absent flag means bounded.
    public var isUnbounded: Bool {
        return unbounded ?? false
    }

    /// This STREAM_START as the stream of an output other than the cap's main
    /// one: the output `output` identifies (that output's media URN).
    /// (matches Rust Frame::for_output)
    public func forOutput(_ output: String) -> Frame {
        var frame = self
        frame.output = output
        return frame
    }

    /// The output this STREAM_START names. nil on the main output's stream and
    /// on a request stream. (matches Rust Frame::output_urn)
    public var outputUrn: String? {
        return output
    }

    /// Create a STREAM_END frame to mark completion of a specific stream.
    /// After this, any CHUNK for this stream_id is a fatal protocol error.
    ///
    /// - Parameters:
    ///   - reqId: The request ID this stream belongs to
    ///   - streamId: The stream being ended
    ///   - chunkCount: Total number of chunks sent in this stream (by source's reckoning)
    public static func streamEnd(reqId: MessageId, streamId: String, chunkCount: UInt64) -> Frame {
        var frame = Frame(frameType: .streamEnd, id: reqId)
        frame.streamId = streamId
        frame.chunkCount = chunkCount
        return frame
    }

    /// Create a STREAM_END frame for an unbounded stream — no chunk_count promise.
    /// Valid only for streams announced with `streamStartUnbounded`.
    public static func streamEndUnbounded(reqId: MessageId, streamId: String) -> Frame {
        var frame = Frame(frameType: .streamEnd, id: reqId)
        frame.streamId = streamId
        return frame
    }

    /// Create a RELAY_NOTIFY frame for capability advertisement (slave → master).
    /// Carries the aggregate manifest and negotiated limits.
    public static func relayNotify(manifest: Data, limits: Limits) -> Frame {
        var frame = Frame(frameType: .relayNotify, id: .uint(0))
        frame.meta = [
            "manifest": CBOR.byteString([UInt8](manifest)),
            "max_frame": CBOR.unsignedInt(UInt64(limits.maxFrame)),
            "max_chunk": CBOR.unsignedInt(UInt64(limits.maxChunk)),
            "max_reorder_buffer": CBOR.unsignedInt(UInt64(limits.maxReorderBuffer)),
            "initial_credit": CBOR.unsignedInt(limits.initialCredit),
        ]
        return frame
    }

    /// Create a RELAY_STATE frame for host system resources + cap demands (master → slave).
    /// Carries an opaque resource payload.
    public static func relayState(resources: Data) -> Frame {
        var frame = Frame(frameType: .relayState, id: .uint(0))
        frame.payload = resources
        return frame
    }

    /// Create a CANCEL frame targeting a specific request by RID, for a stated
    /// reason: the attribution (`meta.code` / `meta.attribution_class` /
    /// `meta.message`, each written only when present) and the force-kill
    /// flag. A Cancel built from `CancelReason.unattributed` carries no meta
    /// and is still a cancel. (matches Rust Frame::cancel)
    public static func cancel(targetRid: MessageId, reason: CancelReason) -> Frame {
        var frame = Frame(frameType: .cancel, id: targetRid)
        frame.forceKill = reason.forceKill
        var meta: [String: CBOR] = [:]
        if let code = reason.code { meta["code"] = .utf8String(code) }
        if let klass = reason.attributionClass { meta["attribution_class"] = .utf8String(klass.rawValue) }
        if let message = reason.message { meta["message"] = .utf8String(message) }
        if !meta.isEmpty { frame.meta = meta }
        return frame
    }

    /// Create a CLOSE_STREAM frame — the tap-off for a request's live input
    /// (15.2 §Runs Stop). `streamId` names one stream; nil closes every live
    /// feed the request holds. The request is not cancelled: it drains and
    /// ends naturally. (matches Rust Frame::close_stream)
    public static func closeStream(targetRid: MessageId, streamId: String? = nil) -> Frame {
        var frame = Frame(frameType: .closeStream, id: targetRid)
        frame.streamId = streamId
        return frame
    }

    /// The reason this Cancel frame carries (nil for a non-Cancel frame). Read
    /// from `meta` exactly as an ERR's attribution is; a Cancel with no meta is
    /// an unattributed cancel, never an error.
    public func cancelReason() -> CancelReason? {
        guard frameType == .cancel else { return nil }
        func text(_ key: String) -> String? {
            if case .utf8String(let s)? = meta?[key], !s.isEmpty { return s }
            return nil
        }
        return CancelReason(
            attributionClass: text("attribution_class").flatMap { AttributionClass(rawValue: $0) },
            code: text("code"),
            message: text("message"),
            forceKill: forceKill ?? false
        )
    }

    /// Create a CREDIT frame granting per-stream flow-control credit to the
    /// sender of a stream.
    ///
    /// - Parameters:
    ///   - targetRid: The request whose stream is being credited
    ///   - streamId: The stream being credited (nil credits the request's
    ///     sole/default stream)
    ///   - credits: Number of additional CHUNK frames the sender may emit
    ///   - direction: Which side's stream is being credited. Hosts route
    ///     grants by this: a `request` grant travels toward the requester (the
    ///     sender of argument streams), a `response` grant toward the handler
    ///     (the sender of output streams). Required — the (xid, rid) key alone
    ///     is ambiguous for self-loop peer calls.
    public static func credit(targetRid: MessageId, streamId: String?, credits: UInt64, direction: CreditDirection) -> Frame {
        var frame = Frame(frameType: .credit, id: targetRid)
        frame.streamId = streamId
        frame.credit = credits
        frame.meta = ["credit_dir": .utf8String(direction.rawValue)]
        return frame
    }

    /// Read the credit grant from a CREDIT frame. nil for other frame types.
    public var creditCount: UInt64? {
        guard frameType == .credit else { return nil }
        return credit
    }

    /// Read the direction of a CREDIT frame's grant. nil for other frame
    /// types or a Credit frame without the mandatory direction (a protocol
    /// violation the receiving router treats as unroutable).
    public var creditDirection: CreditDirection? {
        guard frameType == .credit, let meta = meta,
              case .utf8String(let s) = meta["credit_dir"] else {
            return nil
        }
        return CreditDirection(rawValue: s)
    }

    // MARK: - Accessors

    /// Check if this is the final frame in a stream
    public var isEof: Bool {
        return eof ?? false
    }

    /// Get error code if this is an ERR frame
    public var errorCode: String? {
        guard frameType == .err, let meta = meta, case .utf8String(let s) = meta["code"] else {
            return nil
        }
        return s
    }

    /// Parse the mandatory attribution on ERR and non-progress LOG frames.
    public func attributionClass() throws -> AttributionClass {
        let attributedLog = frameType == .log && logLevel != "progress"
        guard frameType == .err || attributedLog else {
            throw FrameError.protocolError("\(frameType) frames do not carry attribution")
        }
        guard let meta, case .utf8String(let token) = meta["attribution_class"] else {
            throw FrameError.protocolError("frame missing required text attribution_class")
        }
        guard let parsed = AttributionClass(rawValue: token) else {
            throw FrameError.protocolError("unknown attribution_class '\(token)'")
        }
        return parsed
    }

    /// Source-declared argument attribution on ERR and non-progress LOG frames.
    public func attributionArgUrn() throws -> String? {
        let attributedLog = frameType == .log && logLevel != "progress"
        guard frameType == .err || attributedLog else {
            throw FrameError.protocolError("\(frameType) frames do not carry diagnostic argument attribution")
        }
        guard let meta, let value = meta["arg_urn"] else {
            return nil
        }
        guard case .utf8String(let argUrn) = value else {
            throw FrameError.protocolError("diagnostic arg_urn must be text when present")
        }
        guard !argUrn.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw FrameError.protocolError("diagnostic arg_urn must not be empty")
        }
        return argUrn
    }

    /// The emitter's hint on an ERR frame: what a person does next. nil when
    /// the emitter gave none; a hint that is not text, or is empty, is a
    /// protocol violation by the emitter, never read as no hint.
    /// (matches Rust `Frame::error_hint`)
    public func errorHint() throws -> String? {
        guard frameType == .err else {
            throw FrameError.protocolError("\(frameType) frames do not carry a hint")
        }
        guard let meta, let value = meta["hint"] else {
            return nil
        }
        guard case .utf8String(let hint) = value else {
            throw FrameError.protocolError("ERR hint must be text when present")
        }
        guard !hint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw FrameError.protocolError("ERR hint must not be empty")
        }
        return hint
    }

    /// Get error message if this is an ERR frame
    public var errorMessage: String? {
        guard frameType == .err, let meta = meta, case .utf8String(let s) = meta["message"] else {
            return nil
        }
        return s
    }

    /// Get log level if this is a LOG frame
    public var logLevel: String? {
        guard frameType == .log, let meta = meta, case .utf8String(let s) = meta["level"] else {
            return nil
        }
        return s
    }

    /// Get log message if this is a LOG frame
    public var logMessage: String? {
        guard frameType == .log, let meta = meta, case .utf8String(let s) = meta["message"] else {
            return nil
        }
        return s
    }

    /// Describe what the `progress` meta slot actually holds, for the protocol
    /// error a receiver raises when `logProgress` is nil on a `level="progress"`
    /// LOG.
    ///
    /// A violation must carry its own evidence: "absent" and "a text value" are
    /// different defects in the emitter, and an error that cannot tell them
    /// apart forces the reader to reproduce the failure to learn which one it
    /// is. Mirrors the reference `Frame::log_progress_slot_description`.
    public var logProgressSlotDescription: String {
        guard let meta else { return "absent (frame carries no meta)" }
        guard let value = meta["progress"] else { return "absent" }
        switch value {
        case .utf8String: return "a text value"
        case .byteString: return "a byte string"
        case .boolean: return "a boolean"
        case .null: return "null"
        case .array: return "an array"
        case .map: return "a map"
        case .tagged: return "a tagged value"
        case .float, .double, .half: return "a float (readable — not this error)"
        case .unsignedInt, .negativeInt: return "an integer (readable — not this error)"
        default: return "an unrecognized CBOR type"
        }
    }

    /// Get progress value (0.0–1.0) if this is a LOG frame with level="progress".
    /// Accepts float32, float64, and half-precision floats from CBOR encoding.
    public var logProgress: Float? {
        guard frameType == .log,
              let meta = meta,
              case .utf8String(let level) = meta["level"],
              level == "progress",
              let progressValue = meta["progress"]
        else { return nil }
        switch progressValue {
        case .float(let f): return f
        case .double(let d): return Float(d)
        case .half(let h): return h
        case .unsignedInt(let u): return Float(u)
        case .negativeInt(let n): return -1 - Float(n)
        default: return nil
        }
    }

    /// Read this LOG frame by its wire contract. A progress LOG carries a
    /// numeric `progress` value within [0, 1] and no attribution, and its
    /// message may be empty or absent (read as empty). Any other LOG carries a
    /// non-empty level and message, the attribution `attributionClass()` and
    /// `attributionArgUrn()` read, and no `progress` value. A frame that
    /// breaks the contract throws a protocol error that names the field, as
    /// "a ... LOG ...", for the receiver to name who sent it. Mirrors the
    /// reference's `Frame::log_record`.
    public func logRecord() throws -> LogRecord {
        guard frameType == .log else {
            throw FrameError.protocolError("a \(frameType) frame, which is not a LOG")
        }
        let meta = self.meta ?? [:]
        guard let level = logLevel else {
            throw FrameError.protocolError("a LOG frame with no text level")
        }
        guard !level.isEmpty else {
            throw FrameError.protocolError("a LOG frame whose level is empty")
        }
        let message = meta["message"]
        if level == "progress" {
            guard let progress = logProgress else {
                throw FrameError.protocolError(
                    "a progress LOG whose `progress` value is \(logProgressSlotDescription) "
                        + "— level is \"progress\", so a numeric value is required"
                )
            }
            guard progress >= 0, progress <= 1 else {
                let shown = progress.isNaN ? "NaN" : "\(progress)"
                throw FrameError.protocolError(
                    "a progress LOG whose `progress` value is \(shown), outside [0, 1]"
                )
            }
            for key in ["attribution_class", "arg_urn"] where meta[key] != nil {
                throw FrameError.protocolError(
                    "a progress LOG that carries `\(key)`: progress is never attributed"
                )
            }
            switch message {
            case nil:
                return .progress(progress: progress, message: "")
            case .utf8String(let text)?:
                return .progress(progress: progress, message: text)
            default:
                throw FrameError.protocolError(
                    "a progress LOG whose message is not text: a progress LOG's message is text, or absent"
                )
            }
        }
        guard case .utf8String(let text)? = message else {
            throw FrameError.protocolError("a LOG at level '\(level)' with no text message")
        }
        guard !text.isEmpty else {
            throw FrameError.protocolError("a LOG at level '\(level)' whose message is empty")
        }
        guard meta["progress"] == nil else {
            throw FrameError.protocolError(
                "a LOG at level '\(level)' that carries a `progress` value: only a progress LOG does"
            )
        }
        do {
            return .diagnostic(
                level: level,
                message: text,
                attributionClass: try attributionClass(),
                argUrn: try attributionArgUrn()
            )
        } catch FrameError.protocolError(let detail) {
            throw FrameError.protocolError(
                "a LOG at level '\(level)' with no valid attribution: \(detail)"
            )
        }
    }

    /// The manifest a RelayNotify carries. Every RelayNotify carries one: a
    /// frame of another type, a RelayNotify with no meta, no manifest, or a
    /// manifest that is not a byte string, throws a protocol error naming it.
    public func relayNotifyManifest() throws -> Data {
        let meta = try relayNotifyMeta()
        guard let value = meta["manifest"] else {
            throw FrameError.protocolError("RelayNotify carries no manifest")
        }
        guard case .byteString(let bytes) = value else {
            throw FrameError.protocolError("RelayNotify manifest is not a byte string")
        }
        return Data(bytes)
    }

    /// The four limits a RelayNotify carries. Every RelayNotify carries all
    /// four, each a positive integer: one missing, or one that is not a
    /// positive integer, throws a protocol error naming the key.
    public func relayNotifyLimits() throws -> Limits {
        let meta = try relayNotifyMeta()
        func positive(_ key: String) throws -> UInt64 {
            guard let value = meta[key] else {
                throw FrameError.protocolError("RelayNotify limits: '\(key)' is missing")
            }
            guard case .unsignedInt(let n) = value, n > 0, n <= UInt64(Int.max) else {
                throw FrameError.protocolError("RelayNotify limits: '\(key)' is \(value), not a positive integer")
            }
            return n
        }
        return Limits(
            maxFrame: Int(try positive("max_frame")),
            maxChunk: Int(try positive("max_chunk")),
            maxReorderBuffer: Int(try positive("max_reorder_buffer")),
            initialCredit: try positive("initial_credit")
        )
    }

    private func relayNotifyMeta() throws -> [String: CBOR] {
        guard frameType == .relayNotify else {
            throw FrameError.protocolError("a RelayNotify field read from a \(frameType) frame")
        }
        guard let meta = meta else {
            throw FrameError.protocolError("RelayNotify carries no meta")
        }
        return meta
    }

    /// Extract max_frame from HELLO metadata
    public var helloMaxFrame: Int? {
        guard frameType == .hello, let meta = meta, case .unsignedInt(let n) = meta["max_frame"] else {
            return nil
        }
        return Int(n)
    }

    /// Extract max_chunk from HELLO metadata
    public var helloMaxChunk: Int? {
        guard frameType == .hello, let meta = meta, case .unsignedInt(let n) = meta["max_chunk"] else {
            return nil
        }
        return Int(n)
    }

    /// Extract max_reorder_buffer from HELLO metadata
    /// Returns nil if missing (a protocol violation)
    public var helloMaxReorderBuffer: Int? {
        guard frameType == .hello, let meta = meta, case .unsignedInt(let n) = meta["max_reorder_buffer"] else {
            return nil
        }
        return Int(n)
    }

    /// Extract initial_credit from HELLO metadata
    public var helloInitialCredit: UInt64? {
        guard frameType == .hello, let meta = meta, case .unsignedInt(let n) = meta["initial_credit"], n > 0 else {
            return nil
        }
        return n
    }

    /// Extract the JSON-encoded pool-state map carried in this frame's
    /// meta — present on the cartridge's HELLO and on every heartbeat
    /// reply. `nil` when the frame carries no map; decoding is the
    /// caller's boundary and fails hard there. (matches Rust
    /// Frame::pool_state_bytes)
    public var poolStateBytes: Data? {
        guard let meta, case .byteString(let bytes) = meta[metaPools] else { return nil }
        return Data(bytes)
    }

    /// Extract the JSON-encoded desired-capacities map from a heartbeat
    /// PROBE's meta — the host delivering operator `configured` values.
    /// (matches Rust Frame::desired_capacity_bytes)
    public var desiredCapacityBytes: Data? {
        guard frameType == .heartbeat, let meta,
              case .byteString(let bytes) = meta[metaDesiredCapacities] else { return nil }
        return Data(bytes)
    }

    /// Extract the protocol version declared in HELLO metadata.
    /// The protocol version a HELLO declares in its metadata, whole: a number
    /// beyond a byte is not read as the byte it wraps to.
    public var helloVersion: UInt64? {
        guard frameType == .hello, let meta = meta, case .unsignedInt(let n) = meta["version"] else {
            return nil
        }
        return n
    }

    /// Extract manifest from HELLO metadata (cartridge side sends this)
    /// Returns nil if no manifest present (host HELLO) or not a HELLO frame.
    /// The manifest is JSON-encoded cartridge metadata.
    public var helloManifest: Data? {
        guard frameType == .hello, let meta = meta, case .byteString(let bytes) = meta["manifest"] else {
            return nil
        }
        return Data(bytes)
    }

    // MARK: - Checksum and Flow Control

    /// Compute FNV-1a 64-bit checksum of bytes.
    /// This is a simple, fast hash function suitable for detecting transmission errors.
    public static func computeChecksum(_ data: Data) -> UInt64 {
        let FNV_OFFSET_BASIS: UInt64 = 0xcbf29ce484222325
        let FNV_PRIME: UInt64 = 0x100000001b3

        var hash = FNV_OFFSET_BASIS
        for byte in data {
            hash ^= UInt64(byte)
            hash = hash &* FNV_PRIME  // wrapping multiply
        }
        return hash
    }

    /// Returns true if this frame type participates in flow ordering (seq tracking).
    /// Non-flow frames (Hello, Heartbeat, RelayNotify, RelayState, Cancel, Credit)
    /// bypass seq assignment and reorder buffers entirely — Credit in particular must
    /// never queue behind the data it is flow-controlling.
    public func isFlowFrame() -> Bool {
        return frameType.isFlow
    }
}

// MARK: - Progress Mapping

/// Map child progress [0.0, 1.0] into parent range [base, base + weight].
///
/// This is the canonical progress mapping formula. Every place in the system
/// that subdivides progress must use this function — no ad-hoc derivations.
/// Mirrors capdag (Rust) `map_progress()`.
public func mapProgress(_ childProgress: Float, base: Float, weight: Float) -> Float {
    base + min(max(childProgress, 0.0), 1.0) * weight
}

// MARK: - UUID Extension

extension UUID {
    var data: Data {
        return withUnsafeBytes(of: uuid) { Data($0) }
    }

    init?(data: Data) {
        guard data.count == 16 else { return nil }
        let bytes = [UInt8](data)
        let uuid = (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        )
        self.init(uuid: uuid)
    }
}

/// Integer keys for CBOR map fields (must match Rust side)
public enum FrameKey: UInt64 {
    case version = 0
    case frameType = 1
    case id = 2
    case seq = 3
    case contentType = 4
    case meta = 5
    case payload = 6
    case len = 7
    case offset = 8
    case eof = 9
    case cap = 10
    case streamId = 11
    case mediaUrn = 12
    case routingId = 13
    case chunkIndex = 14
    case chunkCount = 15
    case checksum = 16
    case isSequence = 17
    case forceKill = 18
    case credit = 19       // Flow-control credit grant in CHUNK units (Credit frames)
    case unbounded = 20    // Stream makes no length promise (STREAM_START frames)
    case output = 21       // The output a response stream is, when not the cap's main one (STREAM_START frames)
}

// MARK: - Cancel Reason

/// Terminal code of a cancel attributed to the operator.
public let CANCEL_CODE_CANCELLED = "CANCELLED"
/// Terminal code of a cancel that is collateral of a failure elsewhere in the run.
public let CANCEL_CODE_ABORTED_COLLATERAL = "ABORTED_COLLATERAL"
/// Terminal code of a cancel the host decided on its own.
public let CANCEL_CODE_ABORTED = "ABORTED"

/// WHY a request is being cancelled — the attribution a Cancel frame carries in
/// its `meta`, in the SAME vocabulary as an ERR frame (`code`,
/// `attribution_class`, `message`; docs/failure-taxonomy.md). Every part is
/// optional: an unattributed Cancel still cancels. (matches Rust CancelReason)
public struct CancelReason: Equatable, Sendable {
    /// Whose decision/fault the cancellation is: `.user` for an operator's
    /// cancel, the ORIGINATING failure's class for a collateral teardown,
    /// `.environment`/`.resource` for a host's own abort. nil = unattributed.
    public var attributionClass: AttributionClass?
    /// The terminal code the request ends with. nil = CANCELLED.
    public var code: String?
    /// The human reason: the failed step, the host's reason.
    public var message: String?
    /// Kill the cartridge process instead of cancelling cooperatively.
    public var forceKill: Bool

    public init(attributionClass: AttributionClass? = nil, code: String? = nil, message: String? = nil, forceKill: Bool = false) {
        self.attributionClass = attributionClass
        self.code = code
        self.message = message
        self.forceKill = forceKill
    }

    /// An unattributed cancel: it cancels, and its terminal says only that.
    public static func unattributed(forceKill: Bool = false) -> CancelReason {
        CancelReason(forceKill: forceKill)
    }
    /// The operator cancelled the run — the one reason that reads "cancelled".
    public static func user(forceKill: Bool = false) -> CancelReason {
        CancelReason(attributionClass: .user, code: CANCEL_CODE_CANCELLED, message: "Cancelled by user", forceKill: forceKill)
    }
    /// Another step of the same run failed; the cancel carries THAT failure's
    /// class and names it.
    public static func collateral(_ attributionClass: AttributionClass, _ detail: String) -> CancelReason {
        CancelReason(attributionClass: attributionClass, code: CANCEL_CODE_ABORTED_COLLATERAL, message: detail)
    }
    /// The host aborted the run for a reason of its own; the class is the
    /// host's attribution of that reason.
    public static func host(_ attributionClass: AttributionClass, _ detail: String, forceKill: Bool = false) -> CancelReason {
        CancelReason(attributionClass: attributionClass, code: CANCEL_CODE_ABORTED, message: detail, forceKill: forceKill)
    }

    public var isUser: Bool { attributionClass == .user }
    public var terminalCode: String { code ?? CANCEL_CODE_CANCELLED }
    public var terminalClass: AttributionClass { attributionClass ?? .internal }

    /// The terminal ERR message for a request cancelled under this reason.
    public var terminalMessage: String {
        switch (code, message) {
        case (nil, let m?): return "Request cancelled: \(m)"
        case (nil, nil): return "Request cancelled"
        case (CANCEL_CODE_ABORTED_COLLATERAL?, let m?): return "Request aborted as collateral of a failure elsewhere in the run: \(m)"
        case (CANCEL_CODE_ABORTED_COLLATERAL?, nil): return "Request aborted as collateral of a failure elsewhere in the run"
        case (CANCEL_CODE_ABORTED?, let m?): return "Request aborted by the host: \(m)"
        case (CANCEL_CODE_ABORTED?, nil): return "Request aborted by the host"
        case (CANCEL_CODE_CANCELLED?, let m?): return m
        case (let c?, let m?): return "\(c): \(m)"
        case (let c?, nil): return "Request cancelled (\(c))"
        }
    }
}

// MARK: - Credit Direction

/// Which side's stream a CREDIT frame credits (L11 routing discriminator).
/// `request` credits a request-direction stream (arguments flowing toward the
/// handler): the grant travels toward the REQUESTER. `response` credits a
/// response-direction stream (handler output): the grant travels toward the
/// HANDLER. Required on every CREDIT frame — (xid, rid) alone cannot
/// disambiguate grant direction for self-loop peer calls.
///
/// The raw values are the stable snake_case wire names carried in the
/// `credit_dir` meta entry (mirrors Rust `CreditDirection`).
public enum CreditDirection: String, CaseIterable, Hashable, Sendable, Codable {
    case request
    case response
}

// MARK: - Drop Reasons

/// Why a frame was dropped instead of delivered. The shared vocabulary for
/// counted drops across every runtime (cartridge writer, host, relay switch,
/// executor); every dropped frame increments exactly one of these counters,
/// observable via the protocol stats snapshots. Frames are never dropped
/// silently.
///
/// A DROP means something went wrong. The benign teardown crossing — a flow
/// frame that arrives after its request's terminal, which the protocol
/// expects (in-flight frames legally race END/ERR, L13) — is NOT a drop and
/// has no reason here: it is counted as a post-terminal STRAGGLER
/// (`StragglerCounters` in Stats.swift), indicated as benign in every stats
/// surface.
///
/// The raw values are the stable snake_case names — the wire/snapshot
/// contract mirrored from the Rust reference.
public enum DropReason: String, CaseIterable, Hashable, Sendable, Codable {
    /// Flow frame for a request with no routing state (never registered, or
    /// released for a reason the terminated-ledger cannot vouch for).
    case noRoute = "no_route"
    /// Send attempted on a closed channel (receiver gone).
    case channelClosed = "channel_closed"
    /// CHUNK received beyond the granted credit window.
    case creditViolation = "credit_violation"
    /// Frame discarded because its request was cancelled.
    case cancelled = "cancelled"
    /// Frame discarded because the owning master/host connection died.
    case masterDied = "master_died"

    /// All variants, for counter arrays and snapshot serialization.
    public static let all: [DropReason] = [
        .noRoute, .channelClosed, .creditViolation, .cancelled, .masterDied,
    ]

    /// Stable snake_case name (the wire/snapshot contract for mirrors).
    public var asString: String {
        return rawValue
    }
}
