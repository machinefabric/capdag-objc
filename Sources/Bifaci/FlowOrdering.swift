import Foundation

// MARK: - FlowKey

/// Composite key identifying a frame flow for seq ordering.
/// Absence of routingId (XID) is a valid separate flow from presence of routingId.
public struct FlowKey: Hashable, Sendable {
    public let rid: MessageId
    public let xid: MessageId?

    public init(rid: MessageId, xid: MessageId?) {
        self.rid = rid
        self.xid = xid
    }

    /// Extract flow key from a frame.
    public static func fromFrame(_ frame: Frame) -> FlowKey {
        return FlowKey(rid: frame.id, xid: frame.routingId)
    }
}

// MARK: - SeqAssigner

/// Assigns monotonically increasing seq numbers per request ID.
/// Used at output stages (writer threads) to ensure each flow's frames
/// carry a contiguous, gap-free seq sequence starting at 0.
///
/// Non-flow frames (Hello, Heartbeat, RelayNotify, RelayState) are skipped
/// and their seq stays at 0.
/// Assigns monotonically increasing seq numbers per FlowKey (RID + optional XID).
/// Keyed by FlowKey to match ReorderBuffer's key space exactly:
/// (RID=A, XID=nil) and (RID=A, XID=5) are separate flows with independent counters.
public final class SeqAssigner: @unchecked Sendable {
    private var counters: [FlowKey: UInt64] = [:]
    private let lock = NSLock()

    public init() {}

    /// Assign the next seq number to a frame.
    /// Non-flow frames are left unchanged (seq stays 0).
    public func assign(_ frame: inout Frame) {
        guard frame.isFlowFrame() else {
            return
        }

        lock.lock()
        defer { lock.unlock() }

        let key = FlowKey.fromFrame(frame)
        let counter = counters[key, default: 0]
        frame.seq = counter
        counters[key] = counter + 1
    }

    /// Remove tracking for a flow (call after END/ERR delivery).
    public func remove(_ key: FlowKey) {
        lock.lock()
        defer { lock.unlock() }
        counters.removeValue(forKey: key)
    }
}

// MARK: - ReorderBuffer

/// How long, in nanoseconds, a flow waits for a missing frame while frames
/// behind it are held, as the model states it (`gapDeadline`, 30 seconds). A
/// flow held past it ends with a protocol error naming the flow and the
/// missing seq.
public func reorderGapDeadlineNanos() -> UInt64 {
    ProtocolModel.gapDeadlineMillis() * 1_000_000
}

/// Per-flow state for the reorder buffer: the model's picture of the flow —
/// the number expected next, the numbers held, and when it began waiting for
/// the one expected — and the held frames themselves.
private class FlowState {
    var order = ProtocolModel.reorderStart()
    var buffer: [UInt64: Frame] = [:]
}

/// Reorder buffer for validating and reordering frames at relay boundaries.
/// Keyed by FlowKey (RID + optional XID). Each flow tracks expected seq
/// and buffers out-of-order frames until gaps are filled.
///
/// What an arriving frame does — delivered with those it releases, held, or
/// refused — and when a gap has been held too long is the proved model's
/// decision (`formal/CapDAG/Bifaci/Flow.lean`): frames are handed on in the
/// order they were written, none is lost, and no gap is held forever. This
/// keeps the frames and reads the clock: times are monotonic nanoseconds
/// (`DispatchTime.now().uptimeNanoseconds`), read by the model as whole
/// milliseconds since the buffer's origin.
///
/// Protocol errors:
/// - Stale/duplicate seq (frame.seq < expected_seq)
/// - Buffer overflow (buffered frames exceed max_buffer_per_flow)
/// - A gap held past the deadline (`reorderGapDeadlineNanos()`): found when a
///   frame arrives, or when the owner calls `expire` at the time `nextDue()`
///   names because nothing arrived
public final class ReorderBuffer: @unchecked Sendable {
    private var flows: [FlowKey: FlowState] = [:]
    private let maxBufferPerFlow: Int
    private let originNanos: UInt64
    private let lock = NSLock()

    /// A buffer holding at most `maxBufferPerFlow` frames per flow, whose
    /// clock starts at `originNanos`.
    public init(maxBufferPerFlow: Int, originNanos: UInt64) {
        self.maxBufferPerFlow = maxBufferPerFlow
        self.originNanos = originNanos
    }

    /// `nowNanos` on the model's clock: whole milliseconds since the origin.
    private func clock(_ nowNanos: UInt64) -> UInt64 {
        nowNanos > originNanos ? (nowNanos - originNanos) / 1_000_000 : 0
    }

    /// The flow's key as an error names it.
    private static func describe(_ key: FlowKey) -> String {
        if let xid = key.xid {
            return "rid=\(key.rid) xid=\(xid)"
        }
        return "rid=\(key.rid)"
    }

    /// The protocol error for a flow held past its deadline.
    private static func expired(_ key: FlowKey, _ state: FlowState, missing: UInt64) -> FrameError {
        FrameError.protocolError(
            "Reorder gap past its deadline: flow \(describe(key)) is missing seq \(missing) " +
            "after waiting \(ProtocolModel.gapDeadlineMillis()) ms with \(state.buffer.count) frames held behind it"
        )
    }

    /// Accept a frame arriving at `nowNanos` into the reorder buffer.
    /// Returns an array of frames ready for delivery (in seq order).
    /// Non-flow frames bypass reordering and are returned immediately.
    public func accept(_ frame: Frame, nowNanos: UInt64) throws -> [Frame] {
        // Non-flow frames bypass reordering
        if !frame.isFlowFrame() {
            return [frame]
        }

        lock.lock()
        defer { lock.unlock() }

        let key = FlowKey.fromFrame(frame)
        let state = flows[key] ?? FlowState()
        if flows[key] == nil {
            flows[key] = state
        }

        let expected = ProtocolModel.expected(state.order)
        switch ProtocolModel.accept(state.order, seq: frame.seq, limit: maxBufferPerFlow, now: clock(nowNanos)) {
        case .deliver(let order, let seqs):
            // In order: this frame, then every held frame it releases.
            state.buffer[frame.seq] = frame
            var ready: [Frame] = []
            for seq in seqs {
                guard let held = state.buffer.removeValue(forKey: seq) else {
                    fatalError("BUG: seq \(seq) is delivered but not held")
                }
                ready.append(held)
            }
            state.order = order
            return ready

        case .hold(let order):
            state.buffer[frame.seq] = frame
            state.order = order
            return []

        case .duplicate:
            throw FrameError.protocolError(
                "Stale/duplicate seq: seq \(frame.seq) already buffered (expected >= \(expected))"
            )

        case .overflow:
            throw FrameError.protocolError(
                "Reorder buffer overflow: flow has \(state.buffer.count) buffered frames (max \(maxBufferPerFlow)), " +
                "expected seq \(expected) but got seq \(frame.seq)"
            )

        case .stale:
            throw FrameError.protocolError(
                "Stale/duplicate seq: expected >= \(expected) but got \(frame.seq)"
            )

        case .expired(let missing):
            throw ReorderBuffer.expired(key, state, missing: missing)
        }
    }

    /// The earliest time (monotonic nanoseconds) a flow's wait for a missing
    /// frame runs out, or nil if no flow is waiting: the owner calls `expire`
    /// then if no frame has arrived to find it first.
    public func nextDue() -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        return flows.values
            .compactMap { ProtocolModel.due($0.order) }
            .map { originNanos + $0 * 1_000_000 }
            .min()
    }

    /// Look at every flow at `nowNanos`, with nothing arriving: a flow whose
    /// wait for a missing frame has run out is a protocol error naming the
    /// flow and the seq it is missing.
    public func expire(nowNanos: UInt64) throws {
        lock.lock()
        defer { lock.unlock() }
        let now = clock(nowNanos)
        for (key, state) in flows {
            if let missing = ProtocolModel.overdue(state.order, now: now) {
                throw ReorderBuffer.expired(key, state, missing: missing)
            }
        }
    }

    /// Remove flow state after terminal frame delivery (END/ERR).
    public func cleanupFlow(_ key: FlowKey) {
        lock.lock()
        defer { lock.unlock() }
        flows.removeValue(forKey: key)
    }
}
