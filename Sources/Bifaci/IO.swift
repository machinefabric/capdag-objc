import Foundation
@preconcurrency import SwiftCBOR
import CapDAG

/// Errors that can occur during CBOR I/O
public enum FrameError: Error, @unchecked Sendable {
    case ioError(String)
    case encodeError(String)
    case decodeError(String)
    case frameTooLarge(size: Int, max: Int)
    case invalidFrame(String)
    case unexpectedEof
    case protocolError(String)
    case handshakeFailed(String)
}

extension FrameError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .ioError(let msg): return "I/O error: \(msg)"
        case .encodeError(let msg): return "CBOR encode error: \(msg)"
        case .decodeError(let msg): return "CBOR decode error: \(msg)"
        case .frameTooLarge(let size, let max): return "Frame too large: \(size) bytes (max \(max))"
        case .invalidFrame(let msg): return "Invalid frame: \(msg)"
        case .unexpectedEof: return "Unexpected end of stream"
        case .protocolError(let msg): return "Protocol error: \(msg)"
        case .handshakeFailed(let msg): return "Handshake failed: \(msg)"
        }
    }
}

// MARK: - Identity probe

/// The identity nonce — CBOR-encoded "bifaci" text, 7 bytes (Rust's
/// `identity_nonce`).
func identityNonce() -> Data {
    Data(CBOR.utf8String("bifaci").encode())
}

/// The identity probe for request `rid` on routing id `xid`: REQ(CAP_IDENTITY),
/// STREAM_START, one CHUNK carrying the nonce wrapped as one CBOR byte string,
/// STREAM_END(1) and END. The handshake's verification and every relay-switch
/// probe send exactly these; the caller assigns their seq.
func identityProbeFrames(rid: MessageId, xid: MessageId) -> [Frame] {
    let streamId = "identity-verify"
    let cborNonce = Data(CBOR.byteString([UInt8](identityNonce())).encode())
    var frames = [
        Frame.req(id: rid, capUrn: CSCapIdentity as String, payload: Data(), contentType: "application/cbor"),
        Frame.streamStart(reqId: rid, streamId: streamId, mediaUrn: "media:", isSequence: false),
        Frame.chunk(reqId: rid, streamId: streamId, seq: 0, payload: cborNonce, chunkIndex: 0, checksum: Frame.computeChecksum(cborNonce)),
        Frame.streamEnd(reqId: rid, streamId: streamId, chunkCount: 1),
        Frame.end(id: rid),
    ]
    for i in frames.indices {
        frames[i].routingId = xid
    }
    return frames
}

/// Judges an identity echo frame by frame: each CHUNK must carry a CBOR byte
/// string, their concatenation at END must be the nonce, and an ERR is the
/// probe failing. The handshake's verification and every relay-switch probe
/// judge the echo the same way.
struct IdentityEcho {
    private var bytes = Data()

    /// True when the echo is complete and right; throws naming what is wrong.
    mutating func accept(_ frame: Frame) throws -> Bool {
        switch frame.frameType {
        case .chunk:
            let value: CBOR
            do {
                guard let decoded = try CBOR.decode([UInt8](frame.payload ?? Data())) else {
                    throw FrameError.handshakeFailed("Failed to decode CBOR chunk: empty payload")
                }
                value = decoded
            } catch let error as FrameError {
                throw error
            } catch {
                throw FrameError.handshakeFailed("Failed to decode CBOR chunk: \(error)")
            }
            guard case .byteString(let piece) = value else {
                throw FrameError.handshakeFailed("Expected bytes chunk, got \(value)")
            }
            bytes.append(contentsOf: piece)
            return false
        case .end:
            let nonce = identityNonce()
            guard bytes == nonce else {
                throw FrameError.handshakeFailed(
                    "Identity verification failed: payload mismatch (expected \(nonce.count) bytes, got \(bytes.count))")
            }
            return true
        case .err:
            guard let code = frame.errorCode else {
                throw FrameError.handshakeFailed("ERR frame missing required text code")
            }
            guard let msg = frame.errorMessage else {
                throw FrameError.handshakeFailed("ERR frame missing required text message")
            }
            throw FrameError.handshakeFailed("Identity verification failed: [\(code)] \(msg)")
        case .streamStart, .streamEnd, .log, .credit, .heartbeat:
            // Control/side-channel frames are legal ANYWHERE during the probe
            // (12.4: LOG interleaves without affecting data flow; CREDIT and
            // HEARTBEAT are the control plane the writer gate itself exempts,
            // L4). A cartridge crediting its probe input as it consumes (L10)
            // must not fail identity verification.
            return false
        default:
            throw FrameError.handshakeFailed("Identity verification: unexpected frame type \(frame.frameType)")
        }
    }
}

// MARK: - Frame Encoding

/// The text of the negative integer CBOR writes as `n` (its value is -1 - n),
/// for every n, the largest included.
fileprivate func negativeIntegerText(_ n: UInt64) -> String {
    n == UInt64.max ? "-18446744073709551616" : "-\(n + 1)"
}

/// Encode a frame to CBOR bytes
public func encodeFrame(_ frame: Frame) throws -> Data {
    var map: [CBOR: CBOR] = [:]

    // Required fields
    map[.unsignedInt(FrameKey.version.rawValue)] = .unsignedInt(UInt64(frame.version))
    map[.unsignedInt(FrameKey.frameType.rawValue)] = .unsignedInt(frame.frameType.code)

    // Message ID
    switch frame.id {
    case .uuid(let data):
        map[.unsignedInt(FrameKey.id.rawValue)] = .byteString([UInt8](data))
    case .uint(let n):
        map[.unsignedInt(FrameKey.id.rawValue)] = .unsignedInt(n)
    }

    // Sequence number
    map[.unsignedInt(FrameKey.seq.rawValue)] = .unsignedInt(frame.seq)

    // Optional fields
    if let ct = frame.contentType {
        map[.unsignedInt(FrameKey.contentType.rawValue)] = .utf8String(ct)
    }

    if let meta = frame.meta {
        var metaMap: [CBOR: CBOR] = [:]
        for (k, v) in meta {
            metaMap[.utf8String(k)] = v
        }
        map[.unsignedInt(FrameKey.meta.rawValue)] = .map(metaMap)
    }

    if let payload = frame.payload {
        map[.unsignedInt(FrameKey.payload.rawValue)] = .byteString([UInt8](payload))
    }

    if let len = frame.len {
        map[.unsignedInt(FrameKey.len.rawValue)] = .unsignedInt(len)
    }

    if let offset = frame.offset {
        map[.unsignedInt(FrameKey.offset.rawValue)] = .unsignedInt(offset)
    }

    if let eof = frame.eof {
        map[.unsignedInt(FrameKey.eof.rawValue)] = .boolean(eof)
    }

    if let cap = frame.cap {
        map[.unsignedInt(FrameKey.cap.rawValue)] = .utf8String(cap)
    }

    if let streamId = frame.streamId {
        map[.unsignedInt(FrameKey.streamId.rawValue)] = .utf8String(streamId)
    }

    if let mediaUrn = frame.mediaUrn {
        map[.unsignedInt(FrameKey.mediaUrn.rawValue)] = .utf8String(mediaUrn)
    }

    if let routingId = frame.routingId {
        switch routingId {
        case .uuid(let data):
            map[.unsignedInt(FrameKey.routingId.rawValue)] = .byteString([UInt8](data))
        case .uint(let n):
            map[.unsignedInt(FrameKey.routingId.rawValue)] = .unsignedInt(n)
        }
    }

    if let chunkIndex = frame.chunkIndex {
        map[.unsignedInt(FrameKey.chunkIndex.rawValue)] = .unsignedInt(chunkIndex)
    }

    if let chunkCount = frame.chunkCount {
        map[.unsignedInt(FrameKey.chunkCount.rawValue)] = .unsignedInt(chunkCount)
    }

    if let checksum = frame.checksum {
        map[.unsignedInt(FrameKey.checksum.rawValue)] = .unsignedInt(checksum)
    }

    if let isSequence = frame.isSequence {
        map[.unsignedInt(FrameKey.isSequence.rawValue)] = .boolean(isSequence)
    }

    if let forceKill = frame.forceKill {
        map[.unsignedInt(FrameKey.forceKill.rawValue)] = .boolean(forceKill)
    }

    if let credit = frame.credit {
        map[.unsignedInt(FrameKey.credit.rawValue)] = .unsignedInt(credit)
    }

    if let unbounded = frame.unbounded {
        map[.unsignedInt(FrameKey.unbounded.rawValue)] = .boolean(unbounded)
    }

    // 21: output (a response stream that is not the cap's main output)
    if let output = frame.output {
        map[.unsignedInt(FrameKey.output.rawValue)] = .utf8String(output)
    }

    let cbor = CBOR.map(map)
    return Data(cbor.encode())
}

/// Collapse CBOR float widths to `.double`, recursively.
///
/// Parity with the reference decoder: ciborium decodes every float width
/// (half/single/double) into one in-memory representation
/// (`ciborium::Value::Float(f64)`), so a decoded frame always re-encodes
/// faithfully. SwiftCBOR instead preserves the wire width as `.half`/`.float`
/// — and its encoder cannot emit half-precision: it silently encodes `.half`
/// as `undefined` (SwiftCBOR `CBOREncodable`), which a ciborium peer reads as
/// null. The reference shrinks lossless floats to half on the wire, so any
/// relay hop that decodes and re-forwards a frame here would corrupt e.g. a
/// `progress` of 0.5 into null. Collapsing widths at the decode boundary
/// restores the reference invariant: frame meta in memory never holds
/// `.half`/`.float`.
func widthNormalized(_ value: CBOR) -> CBOR {
    switch value {
    case .half(let h): return .double(Double(h))
    case .float(let f): return .double(Double(f))
    case .array(let items): return .array(items.map(widthNormalized))
    case .map(let entries):
        var normalized: [CBOR: CBOR] = Dictionary(minimumCapacity: entries.count)
        for (k, v) in entries {
            normalized[widthNormalized(k)] = widthNormalized(v)
        }
        return .map(normalized)
    case .tagged(let tag, let inner): return .tagged(tag, widthNormalized(inner))
    default: return value
    }
}

/// Decode a frame from CBOR bytes
public func decodeFrame(_ data: Data) throws -> Frame {
    guard let cbor = try? CBOR.decode([UInt8](data)) else {
        throw FrameError.decodeError("Failed to parse CBOR")
    }

    guard case .map(let map) = cbor else {
        throw FrameError.invalidFrame("Expected map")
    }

    // Helper to get integer key value
    func getUInt(_ key: FrameKey) -> UInt64? {
        if case .unsignedInt(let n) = map[.unsignedInt(key.rawValue)] {
            return n
        }
        return nil
    }

    // Extract required fields. Every frame is of this protocol version: a
    // frame of any other is refused here, not read as one.
    let version: UInt8
    switch map[.unsignedInt(FrameKey.version.rawValue)] {
    case .unsignedInt(let versionRaw)?:
        guard let narrowed = UInt8(exactly: versionRaw) else {
            throw FrameError.invalidFrame("version: \(versionRaw) is not a protocol version")
        }
        guard narrowed == CBOR_PROTOCOL_VERSION else {
            throw FrameError.invalidFrame("protocol version mismatch: ours \(CBOR_PROTOCOL_VERSION), theirs \(versionRaw)")
        }
        version = narrowed
    case .negativeInt(let n)?:
        throw FrameError.invalidFrame("version: \(negativeIntegerText(n)) is not a protocol version")
    default:
        throw FrameError.invalidFrame("Missing version")
    }

    // The frame type is read whole and named by the model's numbering.
    let frameType: FrameType
    switch map[.unsignedInt(FrameKey.frameType.rawValue)] {
    case .unsignedInt(let frameTypeRaw)?:
        guard let named = FrameType.fromCode(frameTypeRaw) else {
            throw FrameError.invalidFrame("invalid frame_type: \(frameTypeRaw)")
        }
        frameType = named
    case .negativeInt(let n)?:
        throw FrameError.invalidFrame("invalid frame_type: \(negativeIntegerText(n))")
    default:
        throw FrameError.invalidFrame("Missing frame_type")
    }

    // Extract ID
    let id: MessageId
    if let idValue = map[.unsignedInt(FrameKey.id.rawValue)] {
        switch idValue {
        case .byteString(let bytes):
            if bytes.count == 16 {
                id = .uuid(Data(bytes))
            } else {
                // A present-but-malformed id is corruption — fail hard rather than
                // fabricate .uint(0), which would forge a routing key and misroute.
                throw FrameError.invalidFrame("id: byte string must be exactly 16 bytes for a UUID, got \(bytes.count)")
            }
        case .unsignedInt(let n):
            id = .uint(n)
        default:
            throw FrameError.invalidFrame("id: must be a 16-byte UUID or a uint")
        }
    } else {
        throw FrameError.invalidFrame("Missing id")
    }

    var frame = Frame(frameType: frameType, id: id)
    frame.version = version
    frame.seq = getUInt(.seq) ?? 0

    // Optional fields
    if case .utf8String(let s) = map[.unsignedInt(FrameKey.contentType.rawValue)] {
        frame.contentType = s
    }

    if case .map(let metaMap) = map[.unsignedInt(FrameKey.meta.rawValue)] {
        var meta: [String: CBOR] = [:]
        for (k, v) in metaMap {
            if case .utf8String(let key) = k {
                meta[key] = widthNormalized(v)
            }
        }
        frame.meta = meta
    }

    if case .byteString(let bytes) = map[.unsignedInt(FrameKey.payload.rawValue)] {
        frame.payload = Data(bytes)
    }

    if let len = getUInt(.len) {
        frame.len = len
    }

    if let offset = getUInt(.offset) {
        frame.offset = offset
    }

    if case .boolean(let b) = map[.unsignedInt(FrameKey.eof.rawValue)] {
        frame.eof = b
    }

    if case .utf8String(let s) = map[.unsignedInt(FrameKey.cap.rawValue)] {
        frame.cap = s
    }

    if case .utf8String(let s) = map[.unsignedInt(FrameKey.streamId.rawValue)] {
        frame.streamId = s
    }

    if case .utf8String(let s) = map[.unsignedInt(FrameKey.mediaUrn.rawValue)] {
        frame.mediaUrn = s
    }

    // Extract routingId — optional (absent ⇒ nil), but a present-but-malformed
    // routing_id is corruption: fail hard rather than silently drop the relay hint.
    if let routingIdValue = map[.unsignedInt(FrameKey.routingId.rawValue)] {
        switch routingIdValue {
        case .byteString(let bytes):
            if bytes.count == 16 {
                frame.routingId = .uuid(Data(bytes))
            } else {
                throw FrameError.invalidFrame("routing_id: byte string must be exactly 16 bytes, got \(bytes.count)")
            }
        case .unsignedInt(let n):
            frame.routingId = .uint(n)
        default:
            throw FrameError.invalidFrame("routing_id: must be a 16-byte UUID or a uint")
        }
    }

    if let chunkIndex = getUInt(.chunkIndex) {
        frame.chunkIndex = chunkIndex
    }

    if let chunkCount = getUInt(.chunkCount) {
        frame.chunkCount = chunkCount
    }

    // Checksum can be encoded as signed or unsigned (Rust uses signed i64 which may become negativeInt for large values)
    if let value = map[.unsignedInt(FrameKey.checksum.rawValue)] {
        switch value {
        case .unsignedInt(let n):
            frame.checksum = n
        case .negativeInt(let n):
            // Rust encodes checksum as i64, which becomes negativeInt for values > i64::MAX
            // Convert back using two's complement: negativeInt(n) represents -(n+1)
            frame.checksum = UInt64(bitPattern: Int64(-1 - Int64(n)))
        default:
            break
        }
    }

    if case .boolean(let b) = map[.unsignedInt(FrameKey.isSequence.rawValue)] {
        frame.isSequence = b
    }

    if case .boolean(let b) = map[.unsignedInt(FrameKey.forceKill.rawValue)] {
        frame.forceKill = b
    }

    if let credit = getUInt(.credit) {
        frame.credit = credit
    }

    if case .boolean(let b) = map[.unsignedInt(FrameKey.unbounded.rawValue)] {
        frame.unbounded = b
    }

    // 21: which output a response stream is. Present and not a text string is
    // a malformed frame, not an absent name: a stream that says which output
    // it is must be readable.
    if let outputValue = map[.unsignedInt(FrameKey.output.rawValue)] {
        guard case .utf8String(let output) = outputValue else {
            throw FrameError.protocolError("output (key \(FrameKey.output.rawValue)) must be a text string, got \(outputValue)")
        }
        frame.output = output
    }
    // Only a STREAM_START says which output it is; the stream's other frames
    // are tied to it by stream_id.
    if frame.output != nil && frame.frameType != .streamStart {
        throw FrameError.protocolError("\(frame.frameType) frame carries output (key \(FrameKey.output.rawValue)), which only STREAM_START may")
    }

    // Protocol validation: CHUNK frames MUST have chunkIndex and checksum
    if frame.frameType == .chunk {
        guard frame.chunkIndex != nil else {
            throw FrameError.protocolError("CHUNK frame missing required chunkIndex field")
        }
        guard frame.checksum != nil else {
            throw FrameError.protocolError("CHUNK frame missing required checksum field")
        }
    }

    // STREAM_END: chunkCount is optional on the wire — unbounded streams make
    // no length promise (L16). Bounded-stream receivers that want to verify
    // completeness check chunkCount when present.

    // Protocol validation: CREDIT frames MUST carry their credit count
    if frame.frameType == .credit {
        guard frame.credit != nil else {
            throw FrameError.protocolError("CREDIT frame missing required credit field")
        }
    }

    // A Policy that does not say a policy is refused here, so every decoded
    // Policy reads (12.2 §Policy).
    if frame.frameType == .policy {
        _ = try frame.hostPolicy()
    }

    return frame
}

// MARK: - Length-Prefixed I/O

/// Encode a frame and append its length-prefixed bytes to `buffer`,
/// then drain the buffer to `fd` via POSIX `write(2)`.
///
/// `fd` must be the cached file descriptor from a `FrameWriter` —
/// callers never derive `fd` from a `FileHandle` at write time, since
/// `FileHandle.fileDescriptor` raises `NSFileHandleOperationException`
/// when invoked on a closed handle and Swift cannot catch ObjC
/// exceptions, which crashes the entire process. `FrameWriter` snapshots
/// the fd once at construction (while the handle is guaranteed open)
/// and switches to `-1` on `close()`; passing `-1` here is a programming
/// error in the writer state machine and is rejected with a clean
/// `FrameError.ioError`.
@available(macOS 10.15.4, iOS 13.4, *)
public func writeFrame(_ frame: Frame, toFD fd: Int32, limits: Limits, buffer: inout Data) throws {
    if fd < 0 {
        throw FrameError.ioError("writer closed")
    }

    let data = try encodeFrame(frame)

    if data.count > limits.maxFrame {
        throw FrameError.frameTooLarge(size: data.count, max: limits.maxFrame)
    }

    if data.count > MAX_FRAME_HARD_LIMIT {
        throw FrameError.frameTooLarge(size: data.count, max: MAX_FRAME_HARD_LIMIT)
    }

    let length = UInt32(data.count)
    var lengthBytes = Data(count: 4)
    lengthBytes[0] = UInt8((length >> 24) & 0xFF)
    lengthBytes[1] = UInt8((length >> 16) & 0xFF)
    lengthBytes[2] = UInt8((length >> 8) & 0xFF)
    lengthBytes[3] = UInt8(length & 0xFF)

    // Accumulate length + data in buffer
    buffer.append(lengthBytes)
    buffer.append(data)

    // Use POSIX write() directly to bypass FileHandle buffering.
    // FileHandle.write() may internally buffer data, causing frames
    // to not reach the pipe reader immediately; POSIX write() is
    // unbuffered and writes directly to the file descriptor.
    try buffer.withUnsafeBytes { rawBuffer in
        guard let baseAddress = rawBuffer.baseAddress else { return }
        var totalWritten = 0
        while totalWritten < buffer.count {
            let result = Darwin.write(fd, baseAddress.advanced(by: totalWritten), buffer.count - totalWritten)
            if result < 0 {
                throw FrameError.ioError("write failed: \(String(cString: strerror(errno)))")
            }
            totalWritten += result
        }
    }
    buffer.removeAll(keepingCapacity: true)
}

/// `length` bytes of `handle`, or as many as there were before its end. A handle
/// that was closed while it was read is an error of the read: the call that
/// raises it as an exception would end the process, and with it every other
/// cartridge of a host that closes the output of one it has stopped.
private func readBytes(_ handle: FileHandle, _ length: Int) throws -> Data {
    do {
        return try handle.read(upToCount: length) ?? Data()
    } catch {
        throw FrameError.ioError("read failed: \(error.localizedDescription)")
    }
}

/// Read a length-prefixed CBOR frame
/// Returns nil on clean EOF
public func readFrame(from handle: FileHandle, limits: Limits) throws -> Frame? {
    // Read 4-byte length prefix
    let lengthData = try readBytes(handle, 4)

    if lengthData.isEmpty {
        return nil  // Clean EOF
    }

    guard lengthData.count == 4 else {
        throw FrameError.unexpectedEof
    }

    let bytes = [UInt8](lengthData)
    let length = Int(UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3]))

    // Validate length
    if length > limits.maxFrame || length > MAX_FRAME_HARD_LIMIT {
        throw FrameError.frameTooLarge(size: length, max: min(limits.maxFrame, MAX_FRAME_HARD_LIMIT))
    }

    // Read payload
    let payloadData = try readBytes(handle, length)
    guard payloadData.count == length else {
        throw FrameError.unexpectedEof
    }

    return try decodeFrame(payloadData)
}

// MARK: - Frame Reader/Writer Classes

/// CBOR frame reader with incremental decoding
public class FrameReader: @unchecked Sendable {
    private let handle: FileHandle
    private var limits: Limits
    private let lock = NSLock()

    public init(handle: FileHandle, limits: Limits = Limits()) {
        self.handle = handle
        self.limits = limits
    }

    /// Update limits (after handshake)
    public func setLimits(_ limits: Limits) {
        lock.lock()
        defer { lock.unlock() }
        self.limits = limits
    }

    /// Get current limits
    public func getLimits() -> Limits {
        lock.lock()
        defer { lock.unlock() }
        return limits
    }

    /// Read the next frame (blocking)
    public func read() throws -> Frame? {
        lock.lock()
        let currentLimits = limits
        lock.unlock()
        return try readFrame(from: handle, limits: currentLimits)
    }

    /// Wait until the handle has something to read — the next frame's first
    /// byte, or its end — or until `deadlineNanos` comes (monotonic
    /// nanoseconds, `DispatchTime.now().uptimeNanoseconds`). Returns true
    /// when there is something to read and false when the deadline came
    /// first. Reads nothing: the reader holds no bytes of its own between
    /// frames, so the descriptor alone says whether a frame has begun.
    public func waitReadable(untilNanos deadlineNanos: UInt64) throws -> Bool {
        let fd = handle.fileDescriptor
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= deadlineNanos {
                return false
            }
            // poll's timeout is whole milliseconds: round up, so it never
            // returns before the deadline only to wait again for nothing.
            let remainingMillis = (deadlineNanos - now + 999_999) / 1_000_000
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, Int32(min(remainingMillis, UInt64(Int32.max))))
            if ready < 0 {
                let code = errno
                if code == EINTR { continue }
                throw FrameError.ioError("poll failed on fd \(fd): \(String(cString: strerror(code)))")
            }
            if ready == 0 {
                continue
            }
            if pfd.revents & Int16(POLLNVAL) != 0 {
                throw FrameError.ioError("poll on fd \(fd): the descriptor is not open")
            }
            // Data, the end (POLLHUP) or an error (POLLERR): the read says which.
            return true
        }
    }
}

/// CBOR frame writer.
///
/// Owns a `FileHandle` and a cached POSIX file descriptor. The
/// descriptor is read **once** at construction, while the handle is
/// guaranteed open by the caller's lifetime contract; thereafter all
/// I/O uses the cached `Int32` directly. This is required to avoid
/// `NSFileHandleOperationException` from `-[NSConcreteFileHandle
/// fileDescriptor]` on a closed handle: that exception is an Objective-C
/// `NSException`, which Swift cannot catch — it tears down the entire
/// process. A single cartridge dying must never bring down the host,
/// so the writer must not invoke that accessor under any circumstance.
///
/// The writer has two states:
///   - **open**: `fd >= 0`, writes/flushes go through; `handle` is
///     retained but never accessed.
///   - **closed**: `fd == -1`, all writes/flushes throw
///     `FrameError.ioError("writer closed")` cleanly. Reaching the
///     closed state is irreversible.
///
/// `close()` transitions open → closed under the writer's lock; it
/// also closes the underlying handle exactly once. Callers must always
/// close the writer (not the handle directly) to keep the cached fd
/// and handle state consistent.
///
/// `deinit` does no I/O. A destructor must not write to file
/// descriptors because the descriptor's lifetime is no longer pinned
/// at that point (e.g. the peer pipe may have been closed under us).
/// Buffered data left at deinit is dropped — callers that care about
/// flush durability must call `flush()` before releasing the writer.
@available(macOS 10.15.4, iOS 13.4, *)
public class FrameWriter: @unchecked Sendable {
    /// Underlying handle, retained for the lifetime of the writer.
    /// Not exposed as `public` because callers must never invoke
    /// `.fileDescriptor` on it (that accessor raises an Objective-C
    /// exception on a closed handle and aborts the process). All I/O
    /// flows through the cached fd inside this class.
    private let handle: FileHandle
    private var cachedFD: Int32
    private var limits: Limits
    private let lock = NSLock()
    private var buffer: Data = Data()  // 8KB buffer matching Rust's BufWriter

    public init(handle: FileHandle, limits: Limits = Limits()) {
        self.handle = handle
        // Snapshot the descriptor while the handle is open. After this
        // point we never call `handle.fileDescriptor` again, so a
        // later close on the same handle (or the underlying fd) cannot
        // raise NSFileHandleOperationException through this writer.
        let fd = handle.fileDescriptor
        // Suppress SIGPIPE on this descriptor. A write() to a pipe
        // whose reader has closed (e.g. the peer cartridge OOM-died)
        // returns EPIPE — but by default the kernel also raises
        // SIGPIPE on the writer process, which would terminate the
        // host. With F_SETNOSIGPIPE the write just returns -1/EPIPE
        // and we surface a clean `FrameError.ioError("write failed:
        // ...")` to the caller, who can fail the in-flight request
        // and move on. This must be set per-fd at construction
        // because Foundation's FileHandle does not set it for
        // arbitrary descriptors and the global signal handler is
        // process-wide policy we don't want to impose.
        if fd >= 0 {
            _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        }
        self.cachedFD = fd
        self.limits = limits
    }

    /// Update limits (after handshake)
    public func setLimits(_ limits: Limits) {
        lock.lock()
        defer { lock.unlock() }
        self.limits = limits
    }

    /// Get current limits
    public func getLimits() -> Limits {
        lock.lock()
        defer { lock.unlock() }
        return limits
    }

    /// Whether the writer has been closed. Once closed, all writes
    /// and flushes fail with `FrameError.ioError("writer closed")`.
    public var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cachedFD < 0
    }

    /// Close the writer: drop any buffered data, close the underlying
    /// handle (best-effort), and transition to the closed state.
    /// Idempotent — second and subsequent calls are no-ops. After
    /// `close()`, all writes and flushes throw cleanly.
    ///
    /// Callers must use this in preference to closing the handle
    /// directly: closing the handle while the writer still believes
    /// its cached fd is valid invites a write into a closed (or
    /// recycled) descriptor, which is silent corruption rather than
    /// a clean error.
    public func close() {
        lock.lock()
        defer { lock.unlock() }
        if cachedFD < 0 {
            return
        }
        cachedFD = -1
        buffer.removeAll(keepingCapacity: false)
        try? handle.close()
    }

    /// Write a frame (buffered).
    /// Throws `FrameError.ioError("writer closed")` if the writer
    /// has been closed.
    public func write(_ frame: Frame) throws {
        lock.lock()
        defer { lock.unlock() }
        try writeFrame(frame, toFD: cachedFD, limits: limits, buffer: &buffer)
    }

    /// Flush buffered data.
    /// Throws `FrameError.ioError("writer closed")` if the writer
    /// has been closed; throws `FrameError.ioError("write failed: ...")`
    /// on POSIX write failure.
    public func flush() throws {
        lock.lock()
        defer { lock.unlock() }
        if buffer.isEmpty {
            // Even with nothing to flush, an explicit flush on a
            // closed writer is a programmer error worth surfacing.
            if cachedFD < 0 {
                throw FrameError.ioError("writer closed")
            }
            return
        }
        if cachedFD < 0 {
            throw FrameError.ioError("writer closed")
        }
        let fd = cachedFD
        try buffer.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var totalWritten = 0
            while totalWritten < buffer.count {
                let result = Darwin.write(fd, baseAddress.advanced(by: totalWritten), buffer.count - totalWritten)
                if result < 0 {
                    throw FrameError.ioError("write failed: \(String(cString: strerror(errno)))")
                }
                totalWritten += result
            }
        }
        buffer.removeAll(keepingCapacity: true)
    }

    /// Write a large payload as multiple chunks for multiplexed streaming.
    /// - Parameters:
    ///   - id: Request ID
    ///   - streamId: Stream ID for multiplexing
    ///   - contentType: Content type
    ///   - data: Data to chunk
    public func writeChunked(id: MessageId, streamId: String, contentType: String, data: Data) throws {
        lock.lock()
        defer { lock.unlock() }

        let totalLen = UInt64(data.count)
        let maxChunk = limits.maxChunk

        if data.isEmpty {
            // Empty payload - single chunk with eof
            let emptyData = Data()
            let checksum = Frame.computeChecksum(emptyData)
            var frame = Frame.chunk(reqId: id, streamId: streamId, seq: 0, payload: emptyData, chunkIndex: 0, checksum: checksum)
            frame.contentType = contentType
            frame.len = 0
            frame.offset = 0
            frame.eof = true
            try writeFrame(frame, toFD: cachedFD, limits: limits, buffer: &buffer)
            return
        }

        var chunkIndex: UInt64 = 0
        var offset = 0

        while offset < data.count {
            let chunkSize = min(maxChunk, data.count - offset)
            let isLast = offset + chunkSize >= data.count

            let chunkData = data.subdata(in: offset..<(offset + chunkSize))
            let checksum = Frame.computeChecksum(chunkData)

            // seq=0 for all chunks - SeqAssigner handles seq assignment at output stage
            var frame = Frame.chunk(reqId: id, streamId: streamId, seq: 0, payload: chunkData, chunkIndex: chunkIndex, checksum: checksum)
            frame.offset = UInt64(offset)

            // Set content_type and total len on first chunk (chunk_index-based, not seq-based)
            if chunkIndex == 0 {
                frame.contentType = contentType
                frame.len = totalLen
            }

            if isLast {
                frame.eof = true
            }

            try writeFrame(frame, toFD: cachedFD, limits: limits, buffer: &buffer)

            chunkIndex += 1
            offset += chunkSize
        }
    }
}

// MARK: - Handshake

/// Handshake result including manifest (host side - receives cartridge's HELLO with manifest)
public struct HandshakeResult: Sendable {
    /// Negotiated protocol limits
    public let limits: Limits
    /// Cartridge manifest JSON data (from cartridge's HELLO response)
    public let manifest: Data
    /// The cartridge's mandatory concurrency-pool state map (see
    /// Pools.swift). A missing or malformed map is a protocol violation,
    /// never a default.
    public let poolStates: PoolStates
}

/// Perform HELLO handshake and extract cartridge manifest (host side - sends first)
/// Returns HandshakeResult containing negotiated limits and cartridge manifest.
@available(macOS 10.15.4, iOS 13.4, *)
public func performHandshakeWithManifest(reader: FrameReader, writer: FrameWriter) throws -> HandshakeResult {
    // Send our HELLO with our current limits
    let ourLimits = writer.getLimits()
    let ourHello = Frame.hello(limits: ourLimits)
    try writer.write(ourHello)

    // Read their HELLO (should include manifest)
    guard let theirFrame = try reader.read() else {
        throw FrameError.handshakeFailed("Connection closed before receiving HELLO")
    }

    guard theirFrame.frameType == .hello else {
        throw FrameError.handshakeFailed("Expected HELLO, got \(theirFrame.frameType)")
    }

    // Protocol version must match exactly (L1). No cross-version operation.
    guard let theirVersion = theirFrame.helloVersion else {
        throw FrameError.handshakeFailed("HELLO missing required version")
    }
    guard theirVersion == UInt64(CBOR_PROTOCOL_VERSION) else {
        throw FrameError.handshakeFailed("protocol version mismatch: ours \(CBOR_PROTOCOL_VERSION), theirs \(theirVersion)")
    }

    // Extract manifest - REQUIRED for cartridges
    guard let manifest = theirFrame.helloManifest else {
        throw FrameError.handshakeFailed("Cartridge HELLO missing required manifest")
    }
    // The pool-state map is MANDATORY on a cartridge HELLO (see
    // Pools.swift): a missing or malformed map is a protocol violation,
    // never a default.
    guard let poolBytes = theirFrame.poolStateBytes else {
        throw FrameError.handshakeFailed("Cartridge HELLO missing required concurrency-pool state map")
    }
    let poolStates: PoolStates
    do {
        poolStates = try decodePoolStates(poolBytes)
    } catch {
        throw FrameError.handshakeFailed("Cartridge HELLO pool-state map: \(error)")
    }

    // Every negotiated field is required.
    guard let theirMaxFrame = theirFrame.helloMaxFrame else {
        throw FrameError.handshakeFailed("Protocol violation: HELLO missing max_frame")
    }
    guard let theirMaxChunk = theirFrame.helloMaxChunk else {
        throw FrameError.handshakeFailed("Protocol violation: HELLO missing max_chunk")
    }
    guard let theirMaxReorderBuffer = theirFrame.helloMaxReorderBuffer else {
        throw FrameError.handshakeFailed("Protocol violation: HELLO missing max_reorder_buffer")
    }
    guard let theirInitialCredit = theirFrame.helloInitialCredit else {
        throw FrameError.handshakeFailed("Protocol violation: HELLO missing initial_credit")
    }

    // Negotiate minimum of both sides
    let limits = try ourLimits.negotiate(with: Limits(
        maxFrame: theirMaxFrame,
        maxChunk: theirMaxChunk,
        maxReorderBuffer: theirMaxReorderBuffer,
        initialCredit: theirInitialCredit
    ))

    // Update both reader and writer with negotiated limits
    reader.setLimits(limits)
    writer.setLimits(limits)

    return HandshakeResult(limits: limits, manifest: manifest, poolStates: poolStates)
}

/// Accept HELLO handshake with manifest (cartridge side - receives first, sends manifest in response)
/// - Parameters:
///   - reader: Frame reader for incoming data
///   - writer: Frame writer for outgoing data
///   - manifest: Cartridge manifest JSON data to include in HELLO response
/// - Returns: Negotiated protocol limits
@available(macOS 10.15.4, iOS 13.4, *)
public func acceptHandshakeWithManifest(
    reader: FrameReader,
    writer: FrameWriter,
    manifest: Data,
    poolStates: PoolStates
) throws -> Limits {
    // Read their HELLO first (host initiates)
    guard let theirFrame = try reader.read() else {
        throw FrameError.handshakeFailed("Connection closed before receiving HELLO")
    }

    guard theirFrame.frameType == .hello else {
        throw FrameError.handshakeFailed("Expected HELLO, got \(theirFrame.frameType)")
    }

    // Protocol version must match exactly (L1). No cross-version operation.
    guard let theirVersion = theirFrame.helloVersion else {
        throw FrameError.handshakeFailed("HELLO missing required version")
    }
    guard theirVersion == UInt64(CBOR_PROTOCOL_VERSION) else {
        throw FrameError.handshakeFailed("protocol version mismatch: ours \(CBOR_PROTOCOL_VERSION), theirs \(theirVersion)")
    }

    // Every negotiated field is required.
    guard let theirMaxFrame = theirFrame.helloMaxFrame else {
        throw FrameError.handshakeFailed("Protocol violation: HELLO missing max_frame")
    }
    guard let theirMaxChunk = theirFrame.helloMaxChunk else {
        throw FrameError.handshakeFailed("Protocol violation: HELLO missing max_chunk")
    }
    guard let theirMaxReorderBuffer = theirFrame.helloMaxReorderBuffer else {
        throw FrameError.handshakeFailed("Protocol violation: HELLO missing max_reorder_buffer")
    }
    guard let theirInitialCredit = theirFrame.helloInitialCredit else {
        throw FrameError.handshakeFailed("Protocol violation: HELLO missing initial_credit")
    }

    // Negotiate minimum of both sides
    let ourLimits = writer.getLimits()
    let limits = try ourLimits.negotiate(with: Limits(
        maxFrame: theirMaxFrame,
        maxChunk: theirMaxChunk,
        maxReorderBuffer: theirMaxReorderBuffer,
        initialCredit: theirInitialCredit
    ))

    // Send our HELLO with manifest and negotiated limits
    let ourHello = Frame.helloWithManifest(
        limits: ourLimits,
        manifest: manifest,
        poolStates: poolStates
    )
    try writer.write(ourHello)

    // Update both reader and writer with negotiated limits
    reader.setLimits(limits)
    writer.setLimits(limits)

    return limits
}
