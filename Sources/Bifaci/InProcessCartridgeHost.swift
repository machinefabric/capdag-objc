//
//  InProcessCartridgeHost.swift
//  In-Process Cartridge Host — Direct dispatch to FrameHandler protocols
//
//  Sits where CartridgeHost sits (connected to RelaySlave via local socket pair),
//  but routes requests to `FrameHandler` protocol conformers instead of cartridge binaries.
//
//  ## Architecture
//
//  RelaySlave ←→ InProcessCartridgeHost ←→ Handler A (streaming frames)
//                                    ←→ Handler B (streaming frames)
//                                    ←→ Handler C (streaming frames)
//
//  ## Design
//
//  The host does NOT accumulate data. On REQ, it spawns a handler with
//  channels for frame I/O. All continuation frames (STREAM_START, CHUNK, STREAM_END,
//  END) are forwarded to the handler. The handler processes frames natively —
//  streaming or accumulating as it sees fit.
//
//  This matches how real cartridges work: CartridgeRuntime forwards frames to handlers,
//  and each handler decides how to consume/produce data.

import Foundation
import CapDAG
import SwiftCBOR

// MARK: - FrameHandler Protocol

/// Handler for streaming frame-based requests.
///
/// Handlers receive input frames (STREAM_START, CHUNK, STREAM_END, END) via a
/// channel and send response frames via a ResponseWriter. The host never
/// accumulates — handlers decide how to process input (stream or accumulate).
///
/// For handlers that don't need streaming, use `accumulateInput()` to collect
/// all input streams into `[CapArgumentValue]`.
public protocol FrameHandler: Sendable {
    /// Handle a streaming request.
    ///
    /// Called in a dedicated thread for each incoming request. The handler reads
    /// input frames from `inputStream` and sends response frames via `output`.
    ///
    /// The REQ frame has already been consumed by the host. `inputStream` receives:
    /// STREAM_START, CHUNK, STREAM_END (per argument stream), then END.
    ///
    /// The handler MUST send a complete response: either response frames
    /// (STREAM_START + CHUNK(s) + STREAM_END + END) or an error (via `output.emitError()`).
    func handleRequest(capUrn: String, inputStream: AsyncStream<Frame>, output: ResponseWriter, network: NetworkAccess) async
}

// MARK: - ResponseWriter

/// Wraps an output channel with automatic request_id and routing_id stamping.
///
/// All frames sent via ResponseWriter get the correct request_id and routing_id
/// for relay routing. Seq is left at 0 — the wire writer's SeqAssigner handles it.
///
/// A response is labelled as a cartridge runtime labels it (13.2 §Response
/// media labeling): by default with what the served cap's effect derives, and
/// with a label the handler states only when it is inside the cap's declared
/// output.
public final class ResponseWriter: @unchecked Sendable {
    private let requestId: MessageId
    private let routingId: MessageId?
    private let sendFrame: @Sendable (Frame) -> Void
    private let maxChunkSize: Int
    /// The cap the request is served with.
    private let served: CSCapUrn

    init(requestId: MessageId, routingId: MessageId?, sendFrame: @escaping @Sendable (Frame) -> Void, maxChunk: Int, served: CSCapUrn) {
        self.requestId = requestId
        self.routingId = routingId
        self.sendFrame = sendFrame
        self.maxChunkSize = maxChunk
        self.served = served
    }

    /// The label a response opens with: the default the served cap's effect
    /// derives, or `label` when the cap lets a handler state it. Throws why it
    /// may not, naming both labels.
    private func responseLabel(_ label: CSMediaUrn?) throws -> String {
        let defaultLabel = try deriveResponseMedia(capUrn: served.toString())
        guard let label else { return defaultLabel }
        try LabelRule.forMainOutput(served).check(defaultLabel: defaultLabel, stated: label)
        return label.toString()
    }

    /// The label to open with, or nil once ERR HANDLER_ERROR has been sent in
    /// the response's place.
    private func openingLabel(_ label: CSMediaUrn?) -> String? {
        do {
            return try responseLabel(label)
        } catch {
            emitError(code: "HANDLER_ERROR", message: "\(error)")
            return nil
        }
    }

    /// Send a frame, stamping it with the request_id and routing_id.
    public func send(_ frame: Frame) {
        var stamped = frame
        stamped.id = requestId
        stamped.routingId = routingId
        stamped.seq = 0 // SeqAssigner handles this
        sendFrame(stamped)
    }

    /// Max chunk size for this connection.
    public func maxChunk() -> Int {
        return maxChunkSize
    }

    /// Send a complete data response: STREAM_START + CBOR-encoded CHUNK(s) + STREAM_END + END.
    ///
    /// `label` is what the handler states the data is; nil sends the label the
    /// served cap's effect derives. A label the cap does not let the handler
    /// state (outside a declared cap's out=, or any label for an effect=none or
    /// effect=patch cap) sends ERR HANDLER_ERROR naming both labels, in place
    /// of the response.
    public func emitResponse(label: CSMediaUrn?, data: Data) {
        guard let mediaUrn = openingLabel(label) else { return }
        let streamId = "result"

        send(Frame.streamStart(reqId: MessageId.uint(0), streamId: streamId, mediaUrn: mediaUrn, isSequence: false))

        if data.isEmpty {
            // Empty data: single chunk with CBOR-encoded empty bytes
            let cborPayload = Data(CBOR.byteString([UInt8](Data())).encode())
            let checksum = Frame.computeChecksum(cborPayload)
            send(Frame.chunk(reqId: MessageId.uint(0), streamId: streamId, seq: 0, payload: cborPayload, chunkIndex: 0, checksum: checksum))
            send(Frame.streamEnd(reqId: MessageId.uint(0), streamId: streamId, chunkCount: 1))
        } else {
            let chunks = stride(from: 0, to: data.count, by: maxChunkSize).map {
                data[$0..<min($0 + maxChunkSize, data.count)]
            }
            let chunkCount = UInt64(chunks.count)

            for (index, chunkData) in chunks.enumerated() {
                let cborPayload = Data(CBOR.byteString([UInt8](chunkData)).encode())
                let checksum = Frame.computeChecksum(cborPayload)
                send(Frame.chunk(reqId: MessageId.uint(0), streamId: streamId, seq: 0, payload: cborPayload, chunkIndex: UInt64(index), checksum: checksum))
            }
            send(Frame.streamEnd(reqId: MessageId.uint(0), streamId: streamId, chunkCount: chunkCount))
        }

        send(Frame.endOk(id: MessageId.uint(0)))
    }

    /// Send a list response: STREAM_START + one CHUNK per item + STREAM_END + END.
    ///
    /// Each item is CBOR-encoded and sent as a raw chunk payload (matching
    /// `OutputStream.emitListItem` semantics). The receiver concatenates
    /// payloads to produce an RFC 8742 CBOR sequence — one self-delimiting
    /// CBOR value per item.
    ///
    /// This differs from `emitResponse`, which wraps each chunk in `Bytes()`.
    /// `emitListResponse` is for list-typed cap outputs where the executor's
    /// list path expects a CBOR sequence without transport wrapping.
    ///
    /// `label` as `emitResponse`: one label for the whole sequence, the least
    /// type holding every item.
    public func emitListResponse(label: CSMediaUrn?, items: [CBOR]) {
        emitListResponseWithMetas(label: label, items: items, itemMetas: [])
    }

    /// Emit a sequence response with optional per-item metadata.
    /// Each entry in `itemMetas` corresponds to the item at the same index.
    /// If `itemMetas` is shorter than `items`, remaining items get no meta.
    public func emitListResponseWithMetas(label: CSMediaUrn?, items: [CBOR], itemMetas: [[String: CBOR]?]) {
        guard let mediaUrn = openingLabel(label) else { return }
        let streamId = "result"

        send(Frame.streamStart(reqId: MessageId.uint(0), streamId: streamId, mediaUrn: mediaUrn, isSequence: true))

        for (index, item) in items.enumerated() {
            let cborPayload = Data(item.encode())
            let checksum = Frame.computeChecksum(cborPayload)
            var chunk = Frame.chunk(reqId: MessageId.uint(0), streamId: streamId, seq: 0, payload: cborPayload, chunkIndex: UInt64(index), checksum: checksum)
            if index < itemMetas.count, let meta = itemMetas[index] {
                chunk.meta = meta
            }
            send(chunk)
        }

        send(Frame.streamEnd(reqId: MessageId.uint(0), streamId: streamId, chunkCount: UInt64(items.count)))
        send(Frame.endOk(id: MessageId.uint(0)))
    }

    /// Send an error response.
    public func emitError(code: String, message: String) {
        send(Frame.err(id: MessageId.uint(0), code: code, attributionClass: .internal, message: message))
    }
}

// MARK: - Input Accumulation Utility

/// Accumulate all input streams from a frame channel into CapArgumentValues.
///
/// Reads frames until END. CBOR-decodes chunk payloads to extract raw bytes.
/// For handlers that don't need streaming — they accumulate all input, process,
/// then emit a response.
///
/// Returns error on CBOR decode failure (protocol violation).
public func accumulateInput(inputStream: AsyncStream<Frame>) async throws -> [CapArgumentValue] {
    var streams: [(streamId: String, mediaUrn: String, data: Data)] = []
    var active: [String: Int] = [:]

    for await frame in inputStream {
        switch frame.frameType {
        case .streamStart:
            let sid = frame.streamId ?? ""
            let mediaUrn = frame.mediaUrn ?? ""
            let idx = streams.count
            streams.append((sid, mediaUrn, Data()))
            active[sid] = idx

        case .chunk:
            let sid = frame.streamId ?? ""
            if let idx = active[sid], let payload = frame.payload {
                // CBOR-decode chunk payload to extract raw bytes
                guard let cbor = try? CBOR.decode([UInt8](payload)) else {
                    throw NSError(domain: "accumulateInput", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: "chunk payload is not valid CBOR (stream=\(sid), \(payload.count) bytes)"
                    ])
                }

                switch cbor {
                case .byteString(let bytes):
                    streams[idx].data.append(contentsOf: bytes)
                case .utf8String(let str):
                    streams[idx].data.append(contentsOf: str.data(using: String.Encoding.utf8) ?? Data())
                default:
                    throw NSError(domain: "accumulateInput", code: 2, userInfo: [
                        NSLocalizedDescriptionKey: "unexpected CBOR type in chunk payload: \(cbor)"
                    ])
                }
            }

        case .streamEnd:
            break // nothing to do

        case .end:
            return streams.map { CapArgumentValue(mediaUrn: $0.mediaUrn, value: $0.data) }

        case .err:
            throw InProcessInputError.failedUpstream(code: frame.errorCode ?? "ERR", message: frame.errorMessage ?? "")

        default:
            break // ignore unexpected frame types
        }
    }

    // The input stopped before its END: the host finished it because the
    // request was cancelled or its connection ended. Its arguments are
    // incomplete, and answering them would answer a request that no longer
    // exists.
    throw InProcessInputError.endedWithoutEnd
}

/// Why a request's input did not reach its END.
public enum InProcessInputError: Error, LocalizedError, Equatable {
    /// The host finished the input: the request was cancelled or its connection closed.
    case endedWithoutEnd
    /// An ERR arrived from upstream while the input was still arriving.
    case failedUpstream(code: String, message: String)

    public var errorDescription: String? {
        switch self {
        case .endedWithoutEnd:
            return "the request's input ended before its END: the request was cancelled or its connection closed"
        case let .failedUpstream(code, message):
            return "the request failed upstream before its input was complete: \(code): \(message)"
        }
    }
}

// MARK: - Built-in Identity Handler

/// Identity handler: raw byte passthrough (no CBOR decode/encode).
///
/// Echoes all accumulated chunk payloads back as-is. This is the protocol-level
/// identity verification — it proves the transport works end-to-end.
final class IdentityHandler: FrameHandler {
    func handleRequest(capUrn: String, inputStream: AsyncStream<Frame>, output: ResponseWriter, network: NetworkAccess) async {
        // Accumulate raw payload bytes (no CBOR decode — identity is raw passthrough)
        var data = Data()
        for await frame in inputStream {
            switch frame.frameType {
            case .chunk:
                if let payload = frame.payload {
                    data.append(payload)
                }
            case .end:
                // Echo back as a single stream (raw bytes, no CBOR encode)
                let streamId = "identity"
                output.send(Frame.streamStart(reqId: MessageId.uint(0), streamId: streamId, mediaUrn: "media:", isSequence: false))

                let checksum = Frame.computeChecksum(data)
                output.send(Frame.chunk(reqId: MessageId.uint(0), streamId: streamId, seq: 0, payload: data, chunkIndex: 0, checksum: checksum))

                output.send(Frame.streamEnd(reqId: MessageId.uint(0), streamId: streamId, chunkCount: 1))
                output.send(Frame.endOk(id: MessageId.uint(0)))
                return

            default:
                break // STREAM_START, STREAM_END — skip
            }
        }
    }
}

// MARK: - In-Process Cartridge Host

/// Entry for a registered in-process handler.
struct HandlerEntry {
    let name: String
    let caps: [CSCap]
    let handler: FrameHandler
}

/// Identity values an `InProcessCartridgeHost` advertises in its
/// RelayNotify payload. The host has no on-disk cartridge directory,
/// so the embedding application must supply the same four-tuple
/// identity (`registryURL`, `channel`, `id`, `version`) it would
/// have read from a cartridge.json — plus a content-derived `sha256`
/// so the engine treats the in-process cartridge indistinguishably
/// from any other installed cartridge.
///
/// Engine-side consumers (`CapService.get_installed_cartridges`)
/// require non-empty `sha256` and a stable id+version pair; feeding
/// real values via this struct keeps the in-process entry compatible
/// with every assertion an on-disk install satisfies.
public struct InProcessHostIdentity {
    public let registryURL: String?
    public let channel: String
    public let id: String
    public let version: String
    public let sha256: String

    public init(
        registryURL: String?,
        channel: String,
        id: String,
        version: String,
        sha256: String
    ) {
        self.registryURL = registryURL
        self.channel = channel
        self.id = id
        self.version = version
        self.sha256 = sha256
    }

    /// Whether `target` names this host: an in-process host is one
    /// cartridge, addressed by this identity.
    /// (matches Rust `InProcessHostIdentity::address`)
    public func isAddressed(by target: CartridgeAddress) -> Bool {
        target.registryURL == registryURL
            && target.channel.asString == channel
            && target.id == id
            && target.version == version
            && target.sha256 == sha256
    }

    /// Identity values for unit/integration tests. Carries a
    /// fixed-bytes sha256 so engine-side non-empty-hash assertions
    /// pass; tests that need to distinguish multiple in-process
    /// hosts pass distinct ids via this builder.
    public static func forTest(id: String) -> InProcessHostIdentity {
        return InProcessHostIdentity(
            registryURL: nil,
            channel: "release",
            id: id,
            version: "0.0.0-test",
            sha256: String(repeating: "0", count: 64)
        )
    }
}

/// A cartridge host that dispatches to in-process FrameHandler implementations.
///
/// Speaks the Frame protocol to a RelaySlave, but routes requests to
/// `FrameHandler` protocol conformers via frame channels — no accumulation
/// at the host level, handlers own the streaming.
public final class InProcessCartridgeHost {
    private let identity: InProcessHostIdentity
    private let handlers: [HandlerEntry]

    /// The identity cap, recognised by equivalence wherever a request or a
    /// manifest names it.
    private static var identityUrn: CSCapUrn {
        guard let urn = try? CSCapUrn.fromString(CSCapIdentity) else {
            fatalError("BUG: CAP_IDENTITY constant '\(CSCapIdentity)' is invalid")
        }
        return urn
    }

    /// Create a new in-process cartridge host with the given handlers.
    ///
    /// `identity` declares the host's on-the-wire identity. The
    /// embedding binary supplies it, mirroring an on-disk cartridge's
    /// `(registryURL, channel, id, version, sha256)` — see
    /// `InProcessHostIdentity` for the rationale.
    /// Each handler is a tuple of (name, caps, handler).
    public init(
        identity: InProcessHostIdentity,
        handlers: [(name: String, caps: [CSCap], handler: FrameHandler)]
    ) {
        self.identity = identity
        self.handlers = handlers.map { HandlerEntry(name: $0.name, caps: $0.caps, handler: $0.handler) }
    }

    /// Build the aggregate RelayNotify payload.
    ///
    /// Wraps the handler set in a single `InstalledCartridgeRecord`
    /// whose values come from the `InProcessHostIdentity` the embedder
    /// supplied at construction. The wire format is symmetric with
    /// out-of-process hosts: the engine reads `cap_groups` from
    /// `installed_cartridges` and derives the flat cap list.
    internal func buildManifest() throws -> Data {
        var caps: [CapDefinition] = [
            // The canonical identity definition — its argument contract must
            // match what the fabric publishes (cap-drift guard).
            identityCapDefinition(),
        ]
        for entry in handlers {
            for cap in entry.caps {
                if !cap.capUrn.isEquivalent(Self.identityUrn) {
                    caps.append(try CapDefinition(declaredBy: cap))
                }
            }
        }
        let capUrnList = caps.map { $0.urn }
        let cartridge = InstalledCartridgeRecord(
            registryURL: identity.registryURL,
            id: identity.id,
            channel: identity.channel,
            version: identity.version,
            sha256: identity.sha256,
            capGroups: [CapGroup(name: identity.id, caps: caps, adapterUrns: [])],
            runtimeStats: CartridgeRuntimeStats(
                running: true,
                // In-process handlers are task-backed and have no fixed
                // concurrency ceiling: every pool is unlimited, at rest at
                // manifest-build time (see Pools.swift).
                pools: Self.inProcessPoolStates(capUrns: capUrnList, configured: [:]),
                pid: UInt32(ProcessInfo.processInfo.processIdentifier),
                activeRequestCount: 0,
                peerRequestCount: 0,
                memoryFootprintMb: 0,
                memoryRssMb: 0,
                restartCount: 0
            ),
            // In-process cartridges have no on-disk presence to
            // inspect and no registry to verify against — the
            // embedder constructed them directly. Operational from
            // the moment the host advertises them.
            lifecycle: .operational
        )
        let payload = RelayNotifyCapabilitiesPayload(installedCartridges: [cartridge])
        return try! JSONEncoder().encode(payload)
    }

    /// The host's full pool-state map: one at-rest singleton per advertised
    /// cap plus the mandatory `all` pool. In-process handlers are
    /// task-backed with no fixed concurrency ceiling, so every capacity is
    /// 0 (unlimited) and nothing ever queues; `configured` carries the
    /// operator overlay delivered via heartbeat probes (the ENGINE's
    /// admission enforces it). (matches Rust pool_states_snapshot)
    internal static func inProcessPoolStates(
        capUrns: [String], configured: [String: UInt64]
    ) -> PoolStates {
        var states: PoolStates = [:]
        for capUrn in capUrns {
            states[capUrn] = PoolState(configured: configured[capUrn] ?? 0)
        }
        states[poolAll] = PoolState(configured: configured[poolAll] ?? 0, caps: capUrns)
        return states
    }

    /// Every handler's caps as parsed values, in handler order and then each
    /// handler's cap order, with the owning handler's index at the same
    /// position.
    static func registeredCaps(handlers: [HandlerEntry]) -> (caps: [CSCapUrn], owners: [Int]) {
        var caps: [CSCapUrn] = []
        var owners: [Int] = []
        for (idx, entry) in handlers.enumerated() {
            for cap in entry.caps {
                caps.append(cap.capUrn)
                owners.append(idx)
            }
        }
        return (caps, owners)
    }

    /// The index of the handler that serves `request` and the cap it serves it
    /// with, or nil.
    ///
    /// The proved selection (`CSCapUrn.selectFromCandidates(_:forRequest:)`):
    /// least ranking key; of equal keys, the first registered.
    static func findHandlerForCap(caps: [CSCapUrn], owners: [Int], request: CSCapUrn) -> (index: Int, served: CSCapUrn)? {
        let i = CSCapUrn.selectFromCandidates(caps, forRequest: request)
        return i == NSNotFound ? nil : (owners[Int(i)], caps[Int(i)])
    }

    /// Run the host. Blocks until the local connection closes.
    ///
    /// `localRead` / `localWrite` connect to the RelaySlave's local side.
    public func run(localRead: FileHandle, localWrite: FileHandle) throws {
        let reader = FrameReader(handle: localRead)

        // Writer runs with SeqAssigner
        let writeContinuation: AsyncStream<Frame>.Continuation
        let writeStream: AsyncStream<Frame>
        (writeStream, writeContinuation) = AsyncStream<Frame>.makeStream()

        let writerTask = Task {
            let writer = FrameWriter(handle: localWrite)
            let seqAssigner = SeqAssigner()
            // The cartridge runtime's terminal gate: whether a frame is
            // written, and whether it ends its flow, is the proved model's
            // decision (L4). A handler still emitting after a Cancel's ERR, or
            // a Cancel arriving after the handler's END, produces post-terminal
            // frames, and those are suppressed, never written.
            let terminated = TerminatedFlows(cap: 1024)
            let stragglers = StragglerCounters()

            for await var frame in writeStream {
                let key = FlowKey.fromFrame(frame)
                let ends: Bool
                switch ProtocolModel.write(over: terminated.contains(key), frame.frameType) {
                case .send(let endsFlow):
                    ends = endsFlow
                case .suppress:
                    let total = stragglers.record(frame.frameType)
                    fputs("[InProcessHost] post-terminal frame suppressed — END/ERR already written for this flow (L4) type=\(frame.frameType.asString) rid=\(frame.id) straggler_total=\(total)\n", stderr)
                    continue
                }
                seqAssigner.assign(&frame)
                try? writer.write(frame)
                if ends {
                    seqAssigner.remove(key)
                    terminated.insert(key)
                }
            }
        }

        // Send initial RelayNotify with aggregate caps
        let manifest = try buildManifest()
        let notify = Frame.relayNotify(manifest: manifest, limits: Limits())
        writeContinuation.yield(notify)

        let (registeredCaps, owners) = Self.registeredCaps(handlers: handlers)

        // Advertised caps (canonical URNs) — the singleton pool roster —
        // and the operator `configured` overlay delivered via heartbeat
        // probes (see Pools.swift).
        var advertisedCaps: [String] = [CSCapIdentity]
        for entry in handlers {
            for cap in entry.caps {
                let capUrn = cap.capUrn.toString()
                if !advertisedCaps.contains(capUrn) {
                    advertisedCaps.append(capUrn)
                }
            }
        }
        var configuredOverlay: DesiredCapacities = [:]

        // Active request channels: request_id → AsyncStream.Continuation for forwarding frames to handler
        var active: [MessageId: AsyncStream<Frame>.Continuation] = [:]
        // Every handler still running, so a cancel can stop it and the end of
        // input can wait for it.
        let running = RunningHandlers()

        // Built-in identity handler
        let identityHandler = IdentityHandler()
        // The switch's latest policy (12.2 §Policy), read live by every
        // handler; empty until the switch sends the first.
        let policy = LivePolicy()

        // A Policy that names no policy ends the host once its handlers and
        // writer are done; the error is thrown then.
        var policyError: Error?

        // Main read loop — forward frames to handlers, no accumulation
        readLoop: while let frame = try? reader.read() {
            switch frame.frameType {
            case .req:
                let rid = frame.id
                let xid = frame.routingId
                guard let capUrn = frame.cap else {
                    var err = Frame.err(id: rid, code: "PROTOCOL_ERROR", attributionClass: .internal, message: "REQ missing cap URN")
                    err.routingId = xid
                    writeContinuation.yield(err)
                    continue
                }

                let parsedCap: CSCapUrn
                do {
                    parsedCap = try CSCapUrn.fromString(capUrn)
                } catch {
                    var err = Frame.err(
                        id: rid, code: "INVALID_REQUEST", attributionClass: .internal,
                        message: "REQ cap '\(capUrn)' is no cap URN: \(error.localizedDescription)"
                    )
                    err.routingId = xid
                    writeContinuation.yield(err)
                    continue
                }

                // The switch addresses every call to a cartridge, the
                // identity probe included; this host is one, and serves only
                // calls addressed to it. A REQ naming none, or naming one in
                // words that are no address, did not come from a switch.
                var addressed = frame
                let refusal: (code: String, attributionClass: AttributionClass, message: String)?
                do {
                    if let target = try takeTargetCartridge(&addressed) {
                        if identity.isAddressed(by: target) {
                            refusal = nil
                        } else {
                            refusal = ("CARTRIDGE_NOT_FOUND", .environment, "Cartridge '\(target)' not found on this host")
                        }
                    } else {
                        refusal = (
                            "PROTOCOL_VIOLATION", .internal,
                            "request for '\(capUrn)' names no cartridge ('\(targetCartridgeMeta)'): the switch addresses every call to its cartridge"
                        )
                    }
                } catch {
                    refusal = (
                        "PROTOCOL_VIOLATION", .internal,
                        "request for '\(capUrn)' \(error.localizedDescription): the switch addresses every call to its cartridge"
                    )
                }
                if let refusal {
                    var err = Frame.err(id: rid, code: refusal.code, attributionClass: refusal.attributionClass, message: refusal.message)
                    err.routingId = xid
                    writeContinuation.yield(err)
                    continue
                }

                // The identity cap, by equivalence.
                let isIdentity = parsedCap.isEquivalent(Self.identityUrn)

                // Nothing but the identity check is served before the switch's
                // policy (12.2 §Policy): the switch sends one before anything
                // it routes.
                if !isIdentity && policy.current == nil {
                    var err = Frame.err(
                        id: rid, code: "PROTOCOL_VIOLATION", attributionClass: .internal,
                        message: "request for '\(capUrn)' arrived before the switch sent its policy"
                    )
                    err.routingId = xid
                    writeContinuation.yield(err)
                    continue
                }

                let handler: FrameHandler
                // The cap the request is served with, which labels its response.
                let served: CSCapUrn
                if isIdentity {
                    handler = identityHandler
                    served = Self.identityUrn
                } else if let found = Self.findHandlerForCap(caps: registeredCaps, owners: owners, request: parsedCap) {
                    handler = handlers[found.index].handler
                    served = found.served
                } else {
                    // No registered handler for a dispatched cap is a
                    // deployment mismatch — Environment.
                    var err = Frame.err(id: rid, code: "NO_HANDLER", attributionClass: .environment, message: "no handler for cap: \(capUrn)")
                    err.routingId = xid
                    writeContinuation.yield(err)
                    continue
                }

                // Create channel for forwarding frames to handler
                let inputContinuation: AsyncStream<Frame>.Continuation
                let inputStream: AsyncStream<Frame>
                (inputStream, inputContinuation) = AsyncStream<Frame>.makeStream()
                active[rid] = inputContinuation

                // Spawn handler task
                let output = ResponseWriter(
                    requestId: rid,
                    routingId: xid,
                    sendFrame: { writeContinuation.yield($0) },
                    maxChunk: Limits().maxChunk,
                    served: served
                )

                let network = NetworkAccess(policy)
                let task = Task.detached {
                    await handler.handleRequest(capUrn: capUrn, inputStream: inputStream, output: output, network: network)
                    running.finished(rid)
                }
                running.started(rid, task)

            // Continuation frames: forward to handler
            case .streamStart, .chunk, .streamEnd:
                if let continuation = active[frame.id] {
                    continuation.yield(frame)
                }

            case .end:
                // Forward END to handler, then remove from active
                if let continuation = active.removeValue(forKey: frame.id) {
                    continuation.yield(frame)
                    continuation.finish()
                }

            case .heartbeat:
                // The heartbeat is the capacity CONFIG channel (see the
                // cartridge runtime): a probe may carry the operator's
                // desired `configured` values. Validate the whole batch
                // against the pool roster first — an unknown pool refuses
                // it all with an ERR naming it.
                if let desiredBytes = frame.desiredCapacityBytes {
                    do {
                        let desired = try decodeDesired(desiredBytes)
                        if let unknown = desired.keys.first(where: {
                            $0 != poolAll && !advertisedCaps.contains($0)
                        }) {
                            throw PoolError.invalid("unknown pool '\(unknown)'")
                        }
                        for (name, value) in desired {
                            configuredOverlay[name] = value
                        }
                    } catch {
                        let errFrame = Frame.err(
                            id: frame.id,
                            code: "UNKNOWN_POOL",
                            attributionClass: .internal,
                            message: "desired capacities refused: \(error)"
                        )
                        writeContinuation.yield(errFrame)
                        continue
                    }
                }
                var response = Frame.heartbeat(id: frame.id)
                response.meta = [
                    metaPools: .byteString([UInt8](encodePoolStates(
                        Self.inProcessPoolStates(capUrns: advertisedCaps, configured: configuredOverlay))))
                ]
                writeContinuation.yield(response)

            case .err:
                // Error from relay for a pending request — forward it, then close
                // the handler's input.
                if let continuation = active.removeValue(forKey: frame.id) {
                    continuation.yield(frame)
                    continuation.finish()
                }

            case .policy:
                // The switch's policy: every handler reads it live. One that
                // does not read is a protocol violation, and the host ends.
                do {
                    guard let newPolicy = try frame.hostPolicy() else {
                        fatalError("BUG: a Policy frame always answers hostPolicy()")
                    }
                    policy.set(newPolicy)
                } catch {
                    policyError = error
                    break readLoop
                }

            case .closeStream:
                // An in-process handler holds no live feed taps: a CloseStream
                // has nothing to close and never aborts the request — it is
                // logged and the request continues.
                fputs("[InProcessHost] CloseStream for request \(frame.id) with no live feed — nothing to close, request continues\n", stderr)

            case .cancel:
                let targetRid = frame.id
                let xid = frame.routingId
                // The attribution rides in meta like an ERR's; an unattributed
                // Cancel is still a cancel.
                guard let reason = frame.cancelReason() else {
                    preconditionFailure("a Cancel frame always yields a reason")
                }
                // Terminal ERR in the cancel's own attribution, queued BEFORE
                // the handler learns of the cancel: a handler that saw its
                // input close first could fail and queue its own ERR ahead of
                // this one, and the cancel's attribution would be the frame
                // suppressed. Whatever the stopping handler emits after it —
                // or the whole ERR, when the handler had already sent its END
                // — is a post-terminal frame the writer suppresses (L4).
                var err = Frame.err(id: targetRid, code: reason.terminalCode, attributionClass: reason.terminalClass, message: reason.terminalMessage)
                err.routingId = xid
                writeContinuation.yield(err)
                // Then stop the handler: cooperatively, by cancelling its task
                // and finishing its input.
                if let continuation = active.removeValue(forKey: targetRid) {
                    continuation.finish()
                }
                running.cancel(targetRid)

            default:
                // RelayNotify, RelayState, etc. — not expected from relay side
                break
            }
        }

        // Drop all active channels to signal handlers to exit
        for (_, continuation) in active {
            continuation.finish()
        }
        active.removeAll()

        // And WAIT for them, then for the writer to write everything they and
        // this loop queued. Cancelling the writer instead ended its loop with
        // frames still queued: a cancel's ERR queued just before the input
        // ended never reached the wire. (as the Go host: handlers, then writer)
        Self.wait { await running.all() }
        writeContinuation.finish()
        Self.wait { await writerTask.value }
        if let policyError { throw policyError }
    }

    /// Block this thread until `work` is done. `run` is synchronous — it reads
    /// its input with blocking reads, on a thread of its own.
    private static func wait(_ work: @escaping @Sendable () async -> Void) {
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            await work()
            done.signal()
        }
        done.wait()
    }
}

/// The handlers still running, by request: a cancel stops one, and the end of
/// input waits for all. A handler leaves when it finishes. One that finishes
/// before it is registered — its task can run to completion before `started`
/// is reached — is remembered so it is never registered at all.
final class RunningHandlers: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [MessageId: Task<Void, Never>] = [:]
    private var finishedEarly: Set<MessageId> = []

    func started(_ rid: MessageId, _ task: Task<Void, Never>) {
        lock.lock(); defer { lock.unlock() }
        if finishedEarly.remove(rid) == nil {
            tasks[rid] = task
        }
    }

    func finished(_ rid: MessageId) {
        lock.lock(); defer { lock.unlock() }
        if tasks.removeValue(forKey: rid) == nil {
            finishedEarly.insert(rid)
        }
    }

    func cancel(_ rid: MessageId) {
        lock.lock()
        let task = tasks[rid]
        lock.unlock()
        task?.cancel()
    }

    /// Wait for every handler running now.
    func all() async {
        for task in now() {
            await task.value
        }
    }

    private func now() -> [Task<Void, Never>] {
        lock.lock(); defer { lock.unlock() }
        return Array(tasks.values)
    }
}
