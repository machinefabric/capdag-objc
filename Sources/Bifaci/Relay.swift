/// RelaySlave — Slave endpoint of the CBOR frame relay.
///
/// Sits inside the cartridge host process (e.g., XPC service). Bridges between a socket
/// connection (to the RelayMaster in the engine) and local I/O (to/from CartridgeHost).
///
/// Two relay-specific frame types are intercepted and never leaked through:
/// - RelayNotify (slave -> master): Capability advertisement, injected by the host runtime
/// - RelayState (master -> slave): Host system resources, stored for the host runtime
///
/// All other frames pass through transparently in both directions.

import Foundation
import os
#if canImport(PotentCBOR)
import PotentCBOR
#endif

/// Errors specific to relay operations.
public enum RelayError: Error, Sendable {
    case socketClosed
    case localClosed
    case ioError(String)
    case protocolError(String)
}

/// The relays' clock: monotonic nanoseconds, as a `ReorderBuffer` reads them.
func relayNowNanos() -> UInt64 {
    DispatchTime.now().uptimeNanoseconds
}

/// Wait until `reader` has a frame to read — or its end — or until a flow of
/// `reorderBuffer` has held a gap past its deadline, which throws the protocol
/// error naming the flow and the missing seq. Returns at once while no flow
/// holds a gap. A relay calls it before each read, so a gap that never fills
/// ends the relay when its deadline comes, whether or not another frame
/// arrives.
func awaitFrameOrOverdueGap(_ reader: FrameReader, _ reorderBuffer: ReorderBuffer) throws {
    guard let due = reorderBuffer.nextDue() else {
        return
    }
    if try reader.waitReadable(untilNanos: due) {
        return
    }
    // waitReadable returns false only once `due` has come.
    let now = relayNowNanos()
    try reorderBuffer.expire(nowNanos: now)
    fatalError("BUG: a flow is overdue once its deadline has come (Flow.overdue_iff_due), yet none is at \(now) with \(due) due")
}

/// Run `body`, which waits for as long as a connection lasts or for somebody
/// else's work, on a thread of its own. The shared queues have a fixed number of
/// threads: once as many wait there, nothing that is put on one is ever run.
func onThreadOfItsOwn(_ name: String, _ body: @escaping @Sendable () -> Void) {
    let thread = Thread(block: body)
    thread.name = name
    thread.qualityOfService = .userInitiated
    thread.start()
}

/// The first error either direction of a relay ended with.
private final class FirstError: @unchecked Sendable {
    private let lock = NSLock()
    private var first: Error?
    func note(_ error: Error) { lock.withLock { first = first ?? error } }
    var error: Error? { lock.withLock { first } }
}

/// Slave relay endpoint. Manages bidirectional frame forwarding between
/// a socket (master/engine side) and local streams (CartridgeHostRuntime side).
@available(macOS 10.15.4, iOS 13.4, *)
public final class RelaySlave: @unchecked Sendable {
    private static let log = OSLog(subsystem: "com.machinefabric.bifaci", category: "RelaySlave")

    /// Read from CartridgeHostRuntime
    private let localReader: FrameReader
    /// Write to CartridgeHostRuntime
    private let localWriter: FrameWriter
    /// Latest RelayState payload from master (thread-safe)
    private let resourceStateLock = NSLock()
    private var _resourceState: Data = Data()
    /// Invoked on every RelayState received from the master, with the raw
    /// payload — the master→slave CONTROL channel (e.g. the engine
    /// delivering desired pool capacities; see Pools.swift). The stored
    /// `resourceState` snapshot is kept regardless. Set before `run`.
    private var onRelayState: ((Data) -> Void)?

    /// Create a relay slave with local I/O streams (to/from CartridgeHostRuntime).
    ///
    /// - Parameters:
    ///   - localRead: FileHandle to read frames from (CartridgeHostRuntime output)
    ///   - localWrite: FileHandle to write frames to (CartridgeHostRuntime input)
    public init(localRead: FileHandle, localWrite: FileHandle) {
        self.localReader = FrameReader(handle: localRead)
        self.localWriter = FrameWriter(handle: localWrite)
    }

    /// Get the latest resource state payload received from the master.
    public var resourceState: Data {
        resourceStateLock.lock()
        defer { resourceStateLock.unlock() }
        return _resourceState
    }

    /// Register a handler invoked with every RelayState payload received
    /// from the master (the master→slave control channel). Call before
    /// `run`.
    public func setRelayStateHandler(_ handler: @escaping (Data) -> Void) {
        onRelayState = handler
    }

    /// Run the relay. Blocks until one side closes or an error occurs.
    ///
    /// Uses two concurrent threads for true bidirectional forwarding:
    /// - Thread 1 (socket -> local): ReorderBuffer validates seq, RelayState is stored (not forwarded); all other frames pass through
    /// - Thread 2 (local -> socket): ReorderBuffer validates seq, RelayNotify forwarded (cap updates), RelayState dropped; all others pass through
    ///
    /// When either direction closes, the other is shut down by closing the
    /// corresponding write handle, causing the blocked read to return EOF.
    ///
    /// A gap either direction holds past its deadline ends that direction
    /// when the deadline comes, whether or not another frame arrives, and
    /// `run` throws the protocol error naming the flow and the missing seq.
    ///
    /// - Parameters:
    ///   - socketRead: FileHandle for the socket read end (from master)
    ///   - socketWrite: FileHandle for the socket write end (to master)
    ///   - initialNotify: If provided, sends a RelayNotify frame to the master before starting the loop
    public func run(
        socketRead: FileHandle,
        socketWrite: FileHandle,
        initialNotify: (manifest: Data, limits: Limits)? = nil
    ) throws {
        let socketReader = FrameReader(handle: socketRead)
        let socketWriter = FrameWriter(handle: socketWrite)

        // Send initial RelayNotify if provided
        if let notify = initialNotify {
            let frame = Frame.relayNotify(
                manifest: notify.manifest,
                limits: notify.limits
            )
            try socketWriter.write(frame)
        }

        let group = DispatchGroup()
        let ended = FirstError()

        // Thread 1: Socket -> Local (master -> slave direction)
        // Uses ReorderBuffer to validate and reorder incoming frames from master.
        //
        // The per-iteration `autoreleasepool` is essential. Both
        // socketReader.read() and localWriter.write() funnel into
        // NSConcreteFileHandle, which returns autoreleased
        // NSConcreteData on every read. A thread has no autorelease
        // pool that is drained while it runs, so without
        // the inner pool every chunk-sized payload would accumulate
        // for the lifetime of the relay session — the root cause of
        // the multi-GB NSConcreteData heap growth confirmed by
        // mfmon's diag counters (15 KB total Frame.payload routed,
        // yet ~10 GB NSConcreteData on heap).
        group.enter()
        onThreadOfItsOwn("RelaySlave.toLocal") { [self] in
            // Create reorder buffer for socket -> local direction
            // Use negotiated limit from initialNotify, or default
            let maxReorderBuffer = initialNotify?.limits.maxReorderBuffer ?? DEFAULT_MAX_REORDER_BUFFER
            let reorderBuffer = ReorderBuffer(maxBufferPerFlow: maxReorderBuffer, originNanos: relayNowNanos())

            defer {
                group.leave()
                // Close local writer to signal CartridgeHost that relay
                // is gone. This causes the host's relay reader thread
                // to get EOF -> relayClosed. Closing through the
                // writer (rather than `handle.close()`) is mandatory:
                // the writer caches the underlying fd at construction
                // and must transition to the closed state in lockstep
                // with the handle, otherwise a concurrent `write(...)`
                // would call POSIX `write(2)` on a closed/recycled fd.
                localWriter.close()
            }
            // Pump-loop step result — the autoreleasepool closure
            // returns this, and the loop acts on it.
            enum PumpStep {
                case keepGoing
                case stop
                case stopWithError(Error)
            }
            while true {
                let step: PumpStep = autoreleasepool {
                    do {
                        try awaitFrameOrOverdueGap(socketReader, reorderBuffer)
                        guard let frame = try socketReader.read() else {
                            return .stop // Socket closed by master
                        }

                        // Intercept RelayState frames
                        if frame.frameType == .relayState {
                            if let payload = frame.payload {
                                resourceStateLock.lock()
                                _resourceState = payload
                                resourceStateLock.unlock()
                                onRelayState?(payload)
                            }
                            return .keepGoing
                        }

                        // RelayNotify from master is a protocol error — ignore
                        if frame.frameType == .relayNotify {
                            return .keepGoing
                        }

                        // Pass through reorder buffer
                        let readyFrames = try reorderBuffer.accept(frame, nowNanos: relayNowNanos())
                        for readyFrame in readyFrames {
                            // Cleanup flow state after terminal frames
                            if readyFrame.frameType.isTerminal {
                                let key = FlowKey.fromFrame(readyFrame)
                                reorderBuffer.cleanupFlow(key)
                            }
                            if readyFrame.frameType != .log {
                                os_log(.debug, log: RelaySlave.log, "[t1 socket→local] %{public}@ id=%{public}@ xid=%{public}@", String(describing: readyFrame.frameType), String(describing: readyFrame.id), String(describing: readyFrame.routingId))
                            }
                            try localWriter.write(readyFrame)
                        }
                        return .keepGoing
                    } catch {
                        os_log(.error, log: RelaySlave.log, "[t1 socket→local] error: %{public}@", String(describing: error))
                        return .stopWithError(error)
                    }
                }
                switch step {
                case .keepGoing:
                    continue
                case .stop:
                    return
                case .stopWithError(let error):
                    ended.note(error)
                    return
                }
            }
        }

        // Thread 2: Local -> Socket (slave -> master direction).
        // Same autoreleasepool reasoning as Thread 1 above.
        group.enter()
        onThreadOfItsOwn("RelaySlave.toSocket") { [self] in
            // Create reorder buffer for local -> socket direction
            let maxReorderBuffer = initialNotify?.limits.maxReorderBuffer ?? DEFAULT_MAX_REORDER_BUFFER
            let reorderBuffer = ReorderBuffer(maxBufferPerFlow: maxReorderBuffer, originNanos: relayNowNanos())

            defer {
                group.leave()
                // Close socket write to signal master that slave is
                // gone. Going through `socketWriter.close()` is
                // mandatory for the same reason as `localWriter` above:
                // the writer's cached fd and the handle must
                // transition to closed atomically.
                socketWriter.close()
            }
            enum PumpStep {
                case keepGoing
                case stop
                case stopWithError(Error)
            }
            while true {
                let step: PumpStep = autoreleasepool {
                    do {
                        try awaitFrameOrOverdueGap(localReader, reorderBuffer)
                        guard let frame = try localReader.read() else {
                            return .stop // Local side closed (host shut down)
                        }

                        // Forward all frames, including RelayNotify (capability updates from CartridgeHost)
                        // RelayState from local is dropped (deprecated/unused)
                        if frame.frameType == .relayState {
                            return .keepGoing
                        }
                        // A policy travels only toward cartridges (12.2
                        // §Policy); one coming from the host side is a defect,
                        // and the relay ends on it.
                        if frame.frameType == .policy {
                            throw FrameError.protocolError("Policy frame sent toward the switch; a policy travels only toward cartridges")
                        }

                        // Pass through reorder buffer to validate seq
                        let readyFrames = try reorderBuffer.accept(frame, nowNanos: relayNowNanos())
                        for readyFrame in readyFrames {
                            // Cleanup flow state after terminal frames
                            if readyFrame.frameType.isTerminal {
                                let key = FlowKey.fromFrame(readyFrame)
                                reorderBuffer.cleanupFlow(key)
                            }
                            if readyFrame.frameType != .log {
                                os_log(.debug, log: RelaySlave.log, "[t2 local→socket] %{public}@ id=%{public}@ xid=%{public}@", String(describing: readyFrame.frameType), String(describing: readyFrame.id), String(describing: readyFrame.routingId))
                            }
                            try socketWriter.write(readyFrame)
                        }
                        return .keepGoing
                    } catch {
                        os_log(.error, log: RelaySlave.log, "[t2 local→socket] error: %{public}@", String(describing: error))
                        return .stopWithError(error)
                    }
                }
                switch step {
                case .keepGoing:
                    continue
                case .stop:
                    return
                case .stopWithError(let error):
                    ended.note(error)
                    return
                }
            }
        }

        group.wait()

        if let error = ended.error { throw error }
    }


    /// Send a RelayNotify frame directly to the socket writer.
    /// Used when capabilities change (cartridge discovered, cartridge died).
    ///
    /// - Parameters:
    ///   - socketWriter: Writer connected to the master relay socket
    ///   - manifest: Aggregate manifest JSON of all available cartridge capabilities
    ///   - limits: Negotiated protocol limits
    public static func sendNotify(
        socketWriter: FrameWriter,
        manifest: Data,
        limits: Limits
    ) throws {
        let frame = Frame.relayNotify(
            manifest: manifest,
            limits: limits
        )
        try socketWriter.write(frame)
    }
}

/// Master relay endpoint. Sits in the engine process.
///
/// - Reads frames from the socket (from slave): RelayNotify -> update internal state; others -> return to caller (via reorder buffer)
/// - Can send RelayState frames to the slave
@available(macOS 10.15.4, iOS 13.4, *)
public final class RelayMaster: @unchecked Sendable {
    /// Latest manifest from slave's RelayNotify
    private(set) public var manifest: Data
    /// Latest limits from slave's RelayNotify
    private(set) public var limits: Limits
    /// Reorder buffer for validating incoming seq from slave
    private let reorderBuffer: ReorderBuffer
    /// Internal queue of ready frames (when reorder buffer returns multiple frames)
    private var readyQueue: [Frame] = []
    private let stateLock = NSLock()

    private init(manifest: Data, limits: Limits) {
        self.manifest = manifest
        self.limits = limits
        self.reorderBuffer = ReorderBuffer(maxBufferPerFlow: limits.maxReorderBuffer, originNanos: relayNowNanos())
    }

    /// Connect to a relay slave by reading the initial RelayNotify frame.
    ///
    /// The slave MUST send a RelayNotify as its first frame after connection.
    /// This extracts the manifest and limits from that frame.
    ///
    /// - Parameter socketReader: Reader connected to the slave relay socket
    /// - Returns: A connected RelayMaster with manifest and limits from the slave
    public static func connect(socketReader: FrameReader) throws -> RelayMaster {
        guard let frame = try socketReader.read() else {
            throw RelayError.socketClosed
        }

        guard frame.frameType == .relayNotify else {
            throw RelayError.protocolError("expected RelayNotify, got \(frame.frameType)")
        }

        let manifest: Data
        let limits: Limits
        do {
            manifest = try frame.relayNotifyManifest()
            limits = try frame.relayNotifyLimits()
        } catch {
            throw RelayError.protocolError("\(error)")
        }

        return RelayMaster(manifest: manifest, limits: limits)
    }

    /// Send a RelayState frame to the slave with host system resource info.
    ///
    /// - Parameters:
    ///   - socketWriter: Writer connected to the slave relay socket
    ///   - resources: Opaque resource payload (CBOR or JSON encoded by the host)
    public static func sendState(
        socketWriter: FrameWriter,
        resources: Data
    ) throws {
        let frame = Frame.relayState(resources: resources)
        try socketWriter.write(frame)
    }

    /// Read the next non-relay frame from the socket.
    ///
    /// RelayNotify frames are intercepted: manifest and limits are updated.
    /// All other frames pass through reorder buffer for seq validation.
    /// When reorder buffer returns multiple frames (gap filled), they are queued
    /// and returned one at a time on subsequent calls.
    ///
    /// A gap the slave leaves unfilled past its deadline is a protocol error
    /// naming the flow and the missing seq, thrown when the deadline comes,
    /// whether or not another frame arrives.
    ///
    /// - Parameter socketReader: Reader connected to the slave relay socket
    /// - Returns: The next protocol frame (reordered), or nil on EOF
    public func readFrame(socketReader: FrameReader) throws -> Frame? {
        stateLock.lock()

        // First, check if we have buffered frames from previous reordering
        if !readyQueue.isEmpty {
            let frame = readyQueue.removeFirst()
            stateLock.unlock()
            return frame
        }
        stateLock.unlock()

        // No buffered frames - read from socket and process through reorder buffer
        while true {
            try awaitFrameOrOverdueGap(socketReader, reorderBuffer)
            guard let frame = try socketReader.read() else {
                return nil // Socket closed
            }

            if frame.frameType == .relayNotify {
                // Intercept: update manifest and limits. Both are read
                // before either is kept: a RelayNotify missing one throws and
                // leaves what was last said.
                let manifest = try frame.relayNotifyManifest()
                let limits = try frame.relayNotifyLimits()
                stateLock.lock()
                self.manifest = manifest
                self.limits = limits
                stateLock.unlock()
                continue // Don't return relay frames to caller
            } else if frame.frameType == .relayState {
                // RelayState from slave? Protocol error - ignore
                continue
            } else if frame.frameType == .policy {
                throw FrameError.protocolError("Policy frame from a relay slave; a policy travels only toward cartridges")
            }

            // Pass through reorder buffer
            let readyFrames = try reorderBuffer.accept(frame, nowNanos: relayNowNanos())

            if readyFrames.isEmpty {
                // Frame buffered out-of-order, keep reading
                continue
            }

            // Process all ready frames
            for readyFrame in readyFrames {
                // Cleanup flow state after terminal frames
                if readyFrame.frameType.isTerminal {
                    let key = FlowKey.fromFrame(readyFrame)
                    reorderBuffer.cleanupFlow(key)
                }
            }

            stateLock.lock()
            // Add all ready frames to queue
            readyQueue.append(contentsOf: readyFrames)
            // Return first frame
            let result = readyQueue.removeFirst()
            stateLock.unlock()

            return result
        }
    }
}
