/// RelaySwitch — Cap-aware routing multiplexer for multiple RelayMasters.
///
/// The RelaySwitch sits above multiple RelayMasters and provides deterministic
/// request routing based on cap URN matching. It plays the same role for RelayMasters
/// that CartridgeHost plays for cartridges.
///
/// ## Architecture
///
/// ```
/// ┌─────────────────────────────┐
/// │   Test Engine / API Client  │
/// └──────────────┬──────────────┘
///                │
/// ┌──────────────▼──────────────┐
/// │       RelaySwitch           │
/// │  • Aggregates capabilities  │
/// │  • Routes REQ by cap URN    │
/// │  • Routes frames by (XID,RID) │
/// │  • Tracks peer requests     │
/// └─┬───┬───┬───┬──────────────┘
///   │   │   │   │
///   ▼   ▼   ▼   ▼
///  RM  RM  RM  RM   (Relay Masters - via socket pairs)
/// ```
///
/// ## Routing Semantics
///
/// XID (routing ID) distinguishes direction:
/// - HAS XID → response flowing back toward origin
/// - NO XID  → request flowing forward toward destination
///
/// Origin tracking:
/// - nil = external caller (via sendToMaster)
/// - Some(masterIdx) = peer request from another master

import Foundation
import CommonCrypto
@preconcurrency import SwiftCBOR
import CapDAG

// MARK: - Helper Extensions

extension MessageId {
    /// Convert message ID to string for use as dictionary key
    func toString() -> String {
        switch self {
        case .uuid(let data):
            return data.base64EncodedString()
        case .uint(let value):
            return String(value)
        }
    }
}

// MARK: - Error Types

/// Errors specific to RelaySwitch operations
public enum RelaySwitchError: Error, LocalizedError, Sendable {
    case noHandler(String)
    case unknownRequest(String)
    case protocolError(String)
    case allMastersUnhealthy
    /// The cartridge that would serve this request left its host's inventory
    /// and did not come back within the admission grace window. Distinct from
    /// `protocolError` because nothing violated the protocol — the deployment
    /// changed under a valid request, which is an `environment` failure, not an
    /// engine defect (docs/failure-taxonomy.md).
    case cartridgeUnavailable(String)
    /// A request, or the cap it prefers, names no cap URN: the request is
    /// malformed, never one that nothing serves.
    case invalidRequest(String)

    public var errorDescription: String? {
        switch self {
        case .invalidRequest(let msg): return msg
        case .noHandler(let cap): return "No handler for cap: \(cap)"
        case .unknownRequest(let reqId): return "Unknown request ID: \(reqId)"
        case .protocolError(let msg): return "Protocol violation: \(msg)"
        case .allMastersUnhealthy: return "All relay masters are unhealthy"
        case .cartridgeUnavailable(let msg): return "Cartridge unavailable: \(msg)"
        }
    }
}

// MARK: - Data Structures

/// Socket pair for master connection.
///
/// `id` is the stable identity of the cardinality slot this socket
/// fills. The relay's `addMaster` reattach-by-id contract uses it
/// on subsequent reconnects to find the slot to reattach to —
/// preserving slot indices across the death-and-reconnect cycle.
/// Re-adding the same id while the slot is still healthy is a
/// wiring bug and is rejected.
public struct SocketPair: Sendable {
    public let id: String
    public let read: FileHandle
    public let write: FileHandle

    public init(id: String, read: FileHandle, write: FileHandle) {
        self.id = id
        self.read = read
        self.write = write
    }
}

/// The socket of a host's connection, which the switch has to itself.
private final class MasterSocket: @unchecked Sendable {
    /// Held as long as their descriptors are used here.
    private let handles: [FileHandle]
    private let descriptors: [Int32]

    init(_ socket: SocketPair) {
        handles = [socket.read, socket.write]
        descriptors = handles.map(\.fileDescriptor)
    }

    /// End the connection: the host reads its end, and a thread that reads from it
    /// or writes to it here waits no longer. The descriptors close with their
    /// handles, once no thread uses them. A connection its host has ended is
    /// no longer connected, which is what is wanted.
    func end() {
        for descriptor in descriptors { _ = Darwin.shutdown(descriptor, SHUT_RDWR) }
    }
}

/// Composite routing key: (XID, RID) — uniquely identifies a request flow.
/// Alias onto the unified request table's key type (L7).
typealias RoutingKey = RequestKey

/// What a host announces of itself: everything installed on it, each with where
/// it stands, whole. The latest announcement replaces the one before.
public struct RelayNotifyCapabilitiesPayload: Codable {
    /// Whether the host has looked at what is installed. One that joins before
    /// its first look has ended says so and lists nothing: nobody waits for
    /// the look, and nobody takes the empty list for an empty folder.
    public let discovered: Bool
    public let installedCartridges: [InstalledCartridgeRecord]
    /// Host-level protocol observability (L8): drop counters, routing-table
    /// sizes, GC totals. Refreshed with each stats republish so the engine
    /// can surface the state of communications per host. Absent on initial
    /// capability advertisements — a per-republish refresh, not a requirement.
    public let hostProtocolStats: HostProtocolStats?

    enum CodingKeys: String, CodingKey {
        case discovered
        case installedCartridges = "installed_cartridges"
        case hostProtocolStats = "host_protocol_stats"
    }

    public init(
        discovered: Bool, installedCartridges: [InstalledCartridgeRecord], hostProtocolStats: HostProtocolStats? = nil
    ) {
        self.discovered = discovered
        self.installedCartridges = installedCartridges
        self.hostProtocolStats = hostProtocolStats
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.discovered = try c.decode(Bool.self, forKey: .discovered)
        self.installedCartridges = try c.decode([InstalledCartridgeRecord].self, forKey: .installedCartridges)
        self.hostProtocolStats = try c.decodeIfPresent(HostProtocolStats.self, forKey: .hostProtocolStats)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(discovered, forKey: .discovered)
        try c.encode(installedCartridges, forKey: .installedCartridges)
        // Omitted when nil, mirroring Rust's skip_serializing_if.
        try c.encodeIfPresent(hostProtocolStats, forKey: .hostProtocolStats)
    }

    /// Flat cap-URN union across every cartridge in the payload,
    /// deduplicated while preserving first-seen order. Computed view —
    /// not stored on the wire.
    public func capUrns() -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for cart in installedCartridges {
            for urn in cart.capUrns() {
                if seen.insert(urn).inserted {
                    out.append(urn)
                }
            }
        }
        return out
    }
}

/// Sentinel value for engine-initiated requests (used in origin tracking)
private let ENGINE_SOURCE = Int.max

/// The switch's protocol observability snapshot (L8): live request state,
/// recent terminations, and per-reason drop counters. Serializable; field
/// names are the mirror contract. Mirrors Rust `RelaySwitchProtocolStats`.
public struct RelaySwitchProtocolStats: Codable, Sendable {
    public let requests: RequestTableSnapshot
    public let drops: DropSnapshot
    /// Benign post-terminal stragglers — the expected teardown crossing,
    /// counted per frame type. Indicated separately from `drops` because
    /// nothing went wrong.
    public let stragglers: StragglerSnapshot
    /// Per-master host protocol stats, keyed by master id, as reported in
    /// each host's latest RelayNotify. A master that has not yet advertised
    /// host stats is absent (never a zeroed placeholder). Decodes to empty
    /// when absent, mirroring Rust's `serde(default)`.
    public let hosts: [String: HostProtocolStats]

    enum CodingKeys: String, CodingKey {
        case requests
        case drops
        case stragglers
        case hosts
    }

    public init(
        requests: RequestTableSnapshot,
        drops: DropSnapshot,
        stragglers: StragglerSnapshot = StragglerSnapshot(),
        hosts: [String: HostProtocolStats] = [:]
    ) {
        self.requests = requests
        self.drops = drops
        self.stragglers = stragglers
        self.hosts = hosts
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.requests = try c.decode(RequestTableSnapshot.self, forKey: .requests)
        self.drops = try c.decode(DropSnapshot.self, forKey: .drops)
        self.stragglers = try c.decodeIfPresent(StragglerSnapshot.self, forKey: .stragglers) ?? StragglerSnapshot()
        self.hosts = try c.decodeIfPresent([String: HostProtocolStats].self, forKey: .hosts) ?? [:]
    }
}

// MARK: - Master Connection

/// Connection to a single RelayMaster.
///
/// `id` is the stable identity of this slot. Reattach-by-id matches
/// against it on subsequent reconnects so the slot index stays
/// constant across the death-and-reconnect cycle. Once set at slot
/// creation `id` is never overwritten; the writer / seqAssigner /
/// reorderBuffer / caps are replaced wholesale on reattach.
@available(macOS 10.15.4, iOS 13.4, *)
private final class MasterConnection: @unchecked Sendable {
    let id: String
    var socketWriter: FrameWriter
    /// SeqAssigner for outbound frames to this master (output stage).
    /// Reset on reattach (new session restarts sequence numbering).
    var seqAssigner: SeqAssigner
    /// ReorderBuffer for inbound frames from this master.
    /// Reset on reattach.
    var reorderBuffer: ReorderBuffer
    var limits: Limits
    /// What the host last announced that could be read, as it gave it.
    var installedCartridges: [InstalledCartridgeRecord] = []
    /// Whether the host has looked at what is installed on it.
    var discovered = false
    /// Host protocol stats carried by this master's latest RelayNotify
    /// (L8). `nil` until a RelayNotify advertises them — initial
    /// capability advertisements typically omit the field. Retained (not
    /// parsed-and-discarded) so `protocolStats().hosts` can surface them.
    var hostProtocolStats: HostProtocolStats?
    /// What the host's last announcement attaches, and whether the host
    /// answers: all the switch decides of it, and nothing about a cartridge.
    var view = HostView()
    /// Why the host's last announcement could not be read.
    var unreadable: String?
    /// Why each cartridge asked gave no answer, in the order they were asked,
    /// until the host is heard.
    var unanswered: [(cartridge: String, why: String)] = []
    /// Which connection of this slot this is: a clock started on one before
    /// says nothing of it.
    var connection: UInt64 = 0
    /// Whether the time to the next question is running.
    var clockRuns = false
    /// Counts the times it was set or stopped, so that one that was stopped and
    /// rings all the same says nothing.
    var clockTurn: UInt64 = 0
    /// True once the slot's CONNECTION is gone — its reader exited
    /// (EOF/error) or `handleMasterDeath` declared it dead — and false
    /// while a socket is attached, ready or not. Attachment is decided
    /// by this, never by readiness: a host not yet heard is not ready, yet
    /// attached, and reattaching over it would strand the host on the other
    /// end. Mirrors the Rust reference, which decides by the reader task's
    /// liveness. Guarded by the switch lock.
    var detached: Bool = false
    /// True once the end of the connection has been handled: its requests are
    /// ended and nothing is routed to it.
    var dead = false
    /// What ended the connection, when an error did.
    var deathError: String?

    /// Whether calls go to this host.
    var healthy: Bool { !dead && view.isReady }

    /// Why the host is not ready; nil when it is.
    var lastError: String? {
        if dead { return deathError ?? "the connection of host '\(id)' closed" }
        if let unreadable { return unreadable }
        guard !view.isReady else { return nil }
        let asked = unanswered.map(\.why).joined(separator: "; ")
        guard view.isSilent else {
            return "waiting for host '\(id)' to answer" + (asked.isEmpty ? "" : "; so far: \(asked)")
        }
        return "host '\(id)' did not answer: \(asked)"
    }

    init(id: String, socketWriter: FrameWriter, limits: Limits) {
        self.id = id
        self.socketWriter = socketWriter
        self.seqAssigner = SeqAssigner()
        self.limits = limits
        self.reorderBuffer = ReorderBuffer(maxBufferPerFlow: limits.maxReorderBuffer, originNanos: relayNowNanos())
    }

    /// Take a new connection in this slot: nothing of the former one counts.
    func reattach(socketWriter: FrameWriter, limits: Limits) {
        self.socketWriter = socketWriter
        seqAssigner = SeqAssigner()
        reorderBuffer = ReorderBuffer(maxBufferPerFlow: limits.maxReorderBuffer, originNanos: relayNowNanos())
        self.limits = limits
        installedCartridges = []
        discovered = false
        hostProtocolStats = nil
        view = HostView()
        unreadable = nil
        unanswered = []
        connection += 1
        clockRuns = false
        detached = false
        dead = false
        deathError = nil
    }

    var caps: [String] {
        RelayNotifyCapabilitiesPayload(discovered: discovered, installedCartridges: installedCartridges).capUrns()
    }
}

// MARK: - Master Health Status

/// Snapshot of a single master's health, mirroring Rust
/// `MasterHealthStatus`. Surfaced via `RelaySwitch.getMasterHealth()`
/// so callers (and parity tests) can observe routability gating and
/// the `last_error` an identity-probe failure stamps without reaching
/// into the switch's private master list.
public struct MasterHealthStatus: Sendable {
    public let index: Int
    public let healthy: Bool
    public let capCount: Int
    public let lastError: String?
    /// Whether the host has looked at what is installed on it.
    public let discovered: Bool

    public init(index: Int, healthy: Bool, capCount: Int, lastError: String?, discovered: Bool) {
        self.index = index
        self.healthy = healthy
        self.capCount = capCount
        self.discovered = discovered
        self.lastError = lastError
    }
}

// MARK: - Watch (Rust tokio::sync::watch parity)

/// Single-producer / multi-consumer value cell with change notification.
///
/// Mirrors the subset of `tokio::sync::watch` that `RelaySwitch` relies
/// on: the latest value is stored centrally (so it persists across
/// windows with zero receivers — the `send_replace` semantics Rust
/// depends on at construction time, before the engine-facing relay has
/// subscribed), and a monotonically increasing version lets receivers
/// block until the next change.
///
/// `sendReplace` takes only this cell's own `NSCondition`, never the
/// `RelaySwitch` lock, so it is safe to call from inside a
/// `RelaySwitch`-locked region (e.g. `rebuildCapabilities`).
final class Watch<Value: Sendable>: @unchecked Sendable {
    private let cond = NSCondition()
    private var current: Value
    private var version: UInt64 = 0

    init(_ initial: Value) {
        self.current = initial
    }

    func currentValue() -> Value {
        cond.lock(); defer { cond.unlock() }
        return current
    }

    func currentVersion() -> UInt64 {
        cond.lock(); defer { cond.unlock() }
        return version
    }

    /// Store a new value and wake all waiters. Always stores (never a
    /// no-op), matching `watch::Sender::send_replace`.
    func sendReplace(_ value: Value) {
        cond.lock()
        current = value
        version &+= 1
        cond.broadcast()
        cond.unlock()
    }

    /// Block until `version` advances past `lastSeen` or `deadline`
    /// passes. Returns the fresh `(value, version)` on change, or `nil`
    /// on timeout.
    func waitForChange(after lastSeen: UInt64, deadline: Date) -> (Value, UInt64)? {
        cond.lock(); defer { cond.unlock() }
        while version == lastSeen {
            if !cond.wait(until: deadline) {
                return nil
            }
        }
        return (current, version)
    }
}

/// Receiver handle for a `Watch`. Mirrors `tokio::sync::watch::Receiver`:
/// `value()` is `borrow().clone()`, `changed(timeout:)` is
/// `changed().await` followed by `borrow().clone()`. A freshly created
/// receiver treats the current value as already seen, so `changed`
/// waits for the NEXT update — exactly like `subscribe()`.
public final class WatchReceiver<Value: Sendable>: @unchecked Sendable {
    private let watch: Watch<Value>
    private var lastSeen: UInt64

    fileprivate init(_ watch: Watch<Value>) {
        self.watch = watch
        self.lastSeen = watch.currentVersion()
    }

    /// Current snapshot. Always the latest stored value, regardless of
    /// whether this receiver existed when it was stored.
    public func value() -> Value {
        return watch.currentValue()
    }

    /// Block until the watched value changes or `timeout` elapses.
    /// Returns the new value, or `nil` on timeout.
    @discardableResult
    public func changed(timeout: TimeInterval) -> Value? {
        let deadline = Date().addingTimeInterval(timeout)
        guard let (value, version) = watch.waitForChange(after: lastSeen, deadline: deadline) else {
            return nil
        }
        lastSeen = version
        return value
    }
}

// MARK: - Questions to a host

/// A question the switch has put to a host and may still be answered: a call of
/// the identity capability of one cartridge the host attaches.
private final class HostQuestion {
    let masterIdx: Int
    /// The cartridge asked, by its address's text.
    let cartridge: String
    var echo = IdentityEcho()

    init(masterIdx: Int, cartridge: String) {
        self.masterIdx = masterIdx
        self.cartridge = cartridge
    }
}

/// WHAT A HOST ANNOUNCES, READ WHOLE BEFORE ANYTHING OF IT IS TAKEN: one that
/// says something a switch cannot use changes nothing of what the host said
/// before.
struct Announcement {
    let payload: RelayNotifyCapabilitiesPayload
    let limits: Limits
    /// Each cartridge it attaches, in its order, with the pools calls to it are
    /// admitted by.
    let attached: [(record: InstalledCartridgeRecord, address: CartridgeAddress, pools: [String: UInt64])]

    /// Read `notify`; the error says what is wrong with it.
    static func read(_ notify: Frame) throws -> Announcement {
        try read(manifest: notify.relayNotifyManifest(), limits: notify.relayNotifyLimits())
    }

    static func read(manifest: Data, limits: Limits) throws -> Announcement {
        let payload = try RelaySwitch.parseRelayNotifyPayload(manifest)
        var addresses = Set<String>()
        let attached = try payload.installedCartridges.filter { $0.attachmentError == nil }.map { record in
            let address = try CartridgeAddress.of(record)
            guard let stats = record.runtimeStats else {
                throw RelaySwitchError.protocolError("attaches '\(record.id)' with no runtime_stats")
            }
            guard addresses.insert(address.description).inserted else {
                throw RelaySwitchError.protocolError("attaches \(address) twice: a host refuses two artifacts of one identity")
            }
            return (record: record, address: address, pools: try RelaySwitch.poolCapacities(stats, cartridgeId: record.id))
        }
        return Announcement(payload: payload, limits: limits, attached: attached)
    }
}

/// How long a switch waits for a host: until it asks the next cartridge as
/// well, and until a question counts as unanswered.
struct HostPatience: Sendable {
    let next: TimeInterval
    let silence: TimeInterval

    static let standard = HostPatience(next: HOST_QUESTION_INTERVAL, silence: IDENTITY_PROBE_TIMEOUT)
}

// MARK: - Relay Switch

/// Cap-aware routing multiplexer for multiple RelayMasters.
///
/// Routes requests based on cap URN matching and tracks bidirectional request/response flows.
/// Uses XID (routing ID) presence to distinguish response direction from request direction.
/// One cap of one attached cartridge in the switch's cap table: the cap, the
/// master that reaches the cartridge, and the cartridge's identity.
struct RouteEntry: Equatable {
    let cap: CSCapUrn
    let masterIdx: Int
    let cartridge: CartridgeAddress
}

/// Where a call goes: the cartridge chosen for it, the cap of that cartridge
/// that serves it, and the master that reaches the cartridge.
public struct Route: Equatable, Sendable {
    public let masterIdx: Int
    public let cap: String
    public let cartridge: CartridgeAddress
}

/// How long a switch waits for a host's answer before it asks the next of its
/// cartridges as well: one that hangs holds up no other for longer.
public let HOST_QUESTION_INTERVAL: TimeInterval = 10.0

/// How long a cartridge's answer to the identity probe is waited for once it
/// is running.
let IDENTITY_PROBE_ANSWER_TIMEOUT: TimeInterval = 10.0

/// How long the identity probe of a master waits for its echo. The probe is
/// addressed to a cartridge, and a host starts a cartridge that is not
/// running to answer it, so the probe waits as long as a host gives a start
/// (`CARTRIDGE_START_TIMEOUT`) and then for the answer. A start that fails is
/// answered at once, with the host's reason. Mirrors the reference
/// IDENTITY_PROBE_TIMEOUT.
public let IDENTITY_PROBE_TIMEOUT: TimeInterval = CARTRIDGE_START_TIMEOUT + IDENTITY_PROBE_ANSWER_TIMEOUT

@available(macOS 10.15.4, iOS 13.4, *)
public final class RelaySwitch: @unchecked Sendable {
    private var masters: [MasterConnection] = []
    /// Switch-side pool-chain admission (see Pools.swift): a dispatch is
    /// held against its cap's whole pool chain; a bounded pool limits how
    /// many requests the switch dispatches through it at a time. Mirrors
    /// the reference `RelaySwitch.admission`.
    internal let admission = AdmissionController()
    /// One entry per cap of every attached cartridge of every healthy
    /// master, in attach order: the cartridges a call can be routed to.
    private var capTable: [RouteEntry] = []

    /// Unified per-request state (L7): routing, origin, peer markers,
    /// cancel-cascade children, external response channel, per-stream flow
    /// stats, and the rid→xid index — one entry, one registration, one
    /// termination. Replaces the four parallel routing maps. Protected by
    /// `lock` (the table itself is unsynchronized, mirroring Rust's
    /// `RwLock<RequestTable>`).
    let requests = RequestTable()
    /// Dropped-frame accounting (L8): unroutable/post-terminal frames are
    /// counted drops, never silent losses and never protocol errors.
    let drops = DropCounters()
    /// Benign post-terminal stragglers — the expected teardown race,
    /// counted per frame type, never drops (nothing went wrong).
    let stragglers = StragglerCounters()
    /// XID counter for assigning unique routing IDs
    private var xidCounter: UInt64 = 0

    private var aggregateCapabilities: Data = Data()
    private var aggregateInstalledCartridges: [InstalledCartridgeRecord] = []
    private var negotiatedLimits: Limits = Limits()

    /// The destination master's negotiated initial credit — the ledger seed
    /// for requests routed to it (`RequestState.initialCredit`). When the
    /// slot has already detached (a resolve/attach race — the registration
    /// that follows will fail on delivery), the switch-level negotiated
    /// minimum is the correct window bound. Caller holds the switch lock.
    private func masterInitialCredit(_ destIdx: Int) -> UInt64 {
        guard masters.indices.contains(destIdx) else {
            return negotiatedLimits.initialCredit
        }
        return masters[destIdx].limits.initialCredit
    }
    private let lock = NSLock()
    /// One item of the switch's inbound stream.
    private enum Inbound {
        /// A frame from a master, or the end of its connection. `connection`
        /// is the one it came on: what an earlier one left behind says nothing
        /// of the slot's present one.
        case master(masterIdx: Int, connection: UInt64, frame: Frame?, error: Error?)
        /// Bringing the provider of held peer request `rid` ended.
        case settled(rid: MessageId, settlement: PeerSettlement)
    }
    /// The switch's inbound stream: frames from the master reader threads,
    /// and the end of bringing a held peer request's provider — one stream,
    /// handled in order, so a held request's replay is ordered with every
    /// frame its caller sends after.
    private var frameChannel: [Inbound] = []
    private let frameSemaphore = DispatchSemaphore(value: 0)

    /// What brings a provider for a peer request no master serves, and the
    /// requests held while it does (`setPeerProvider`). Nil: such a request is
    /// refused with NO_HANDLER. Guarded by `lock`.
    private var peerProviding: (provider: PeerProvider, holds: PeerHoldTable)?

    /// Serialises `addMaster` across the whole switch.
    /// `masterIdx` is the routing key for capTable / requestRouting;
    /// it must be decided once per slot and stay stable for the
    /// slot's lifetime. Concurrent addMaster calls would race on
    /// `masters.count` — two appenders could both decide they are
    /// slot N. The lock covers the I/O too (RelayNotify read +
    /// identity probe) so the reattach branch sees a stable view
    /// of `masters` for the duration; contention is bounded by the
    /// small slot count.
    private let addMasterLock = NSLock()

    /// What the engine allows the cartridges behind this switch to do (12.2
    /// §Policy). Given at construction, so no master is ever connected without
    /// one; sent to each master before anything else, and to every master on
    /// each change (`setPolicy`). Guarded by `addMasterLock`, so a change
    /// cannot fall between a new master's send and its joining.
    private var policy: HostPolicy

    /// Shutdown flag — when true, reader threads and whoever waits for a frame exit.
    ///
    /// Deliberately NOT guarded by `lock`, and read/written through its own
    /// tiny lock instead. The reference stores this as an `AtomicBool`
    /// (`background_pump_stop`) for exactly one reason: `Drop` must be able to
    /// signal shutdown WITHOUT acquiring the switch mutex. Guarding it with
    /// `lock` made `deinit` take that mutex, so a deallocation racing anything
    /// that holds it deadlocks the deallocating thread — which is precisely the
    /// hang this suite showed (`RelaySwitch.deinit` parked in
    /// `__psynch_mutexwait` while every other thread sat in `read()`).
    ///
    /// A dedicated lock rather than an atomic keeps the change dependency-free;
    /// what matters is that it is a DIFFERENT lock from `lock`, so setting the
    /// flag can never contend with the switch's own critical sections.
    private let shutdownLock = NSLock()
    private var shutdownFlag = false
    /// The socket of each slot's connection, by slot, until the switch ends. Guarded by
    /// `shutdownLock`, so that they are ended without waiting on `lock`.
    private var sockets: [Int: MasterSocket] = [:]

    /// The shutdown flag. Safe to read and write from any thread, including
    /// `deinit`, without holding `lock`.
    private var isShutdown: Bool {
        shutdownLock.lock()
        defer { shutdownLock.unlock() }
        return shutdownFlag
    }

    /// End every connection, once: each host reads the end of it, and each reader
    /// thread, and whoever waits for a frame, is done.
    private func end() {
        shutdownLock.lock()
        shutdownFlag = true
        let ended = sockets
        sockets = [:]
        shutdownLock.unlock()
        for socket in ended.values { socket.end() }
        frameSemaphore.signal()
    }

    /// Take `socket` as the one of slot `masterIdx`; the one before it there has
    /// ended, and is let go. False once the switch is shut down.
    private func take(_ socket: MasterSocket, for masterIdx: Int) -> Bool {
        shutdownLock.lock()
        let former = sockets[masterIdx]
        let taken = !shutdownFlag
        if taken { sockets[masterIdx] = socket }
        shutdownLock.unlock()
        if taken { former?.end() }
        return taken
    }

    /// End `socket`, whose host did not join.
    private func refuse(_ socket: MasterSocket, for masterIdx: Int) {
        shutdownLock.lock()
        if sockets[masterIdx] === socket { sockets[masterIdx] = nil }
        shutdownLock.unlock()
        socket.end()
    }

    /// The questions put to hosts that may still be answered, by the flow each
    /// is asked on. A frame of one of them is the switch's own and never the
    /// engine's.
    private var questions: [RoutingKey: HostQuestion] = [:]
    private let patience: HostPatience
    /// Where the waits for an answer end.
    private let clock = DispatchQueue(label: "capdag.relay-switch.questions", qos: .userInitiated)

    /// Watch broadcasting the latest *routable* capability bytes (the
    /// JSON array of cap URNs from HEALTHY masters only). Subscribers
    /// receive the current value on subscribe and a fresh value every
    /// time `rebuildCapabilities` changes the routable set — including
    /// when a deferred identity probe completes and a previously
    /// unhealthy master's caps become routable. This is the
    /// health-tied readiness signal. Mirrors `aggregate_capabilities_tx`.
    private let capabilitiesWatch = Watch<Data>(Data("[]".utf8))
    /// Watch broadcasting the latest installed-cartridge inventory
    /// aggregate. Deliberately NOT health-filtered. Mirrors
    /// `aggregate_installed_cartridges_tx`.
    private let installedCartridgesWatch = Watch<[InstalledCartridgeRecord]>([])

    /// Create a RelaySwitch from socket pairs, each joined as `addMaster` joins
    /// one. None is waited for to answer: a host is routed to once it does
    /// (`getMasterHealth`, `subscribeCapabilities`).
    ///
    /// - Parameter sockets: Array of socket pairs (one per master). Can be empty — use `addMaster` later.
    /// - Throws: RelaySwitchError if an id is given twice, or a connection does
    ///   not open with a host's announcement.
    public convenience init(sockets: [SocketPair], policy: HostPolicy) throws {
        try self.init(sockets: sockets, policy: policy, patience: .standard)
    }

    init(sockets: [SocketPair], policy: HostPolicy, patience: HostPatience) throws {
        self.policy = policy
        self.patience = patience
        aggregateCapabilities = Data("[]".utf8)
        // Reject duplicate ids up front: the second would be refused as
        // already attached, after the first had been joined.
        var seenIds: Set<String> = Set()
        for sp in sockets {
            if !seenIds.insert(sp.id).inserted {
                throw RelaySwitchError.protocolError(
                    "RelaySwitch.init: duplicate master id '\(sp.id)' in cardinality list — " +
                    "each slot must have a unique stable id"
                )
            }
        }
        for socket in sockets { _ = try addMaster(socket) }
    }

    // MARK: - Shutdown

    /// Shut the switch down: every host's connection ends, and with it its reader
    /// thread, and whoever waits for a frame is told that there is none.
    public func shutdown() {
        // The flag has its own lock, so signalling shutdown never waits on the
        // switch mutex — a caller must be able to stop a switch whose critical
        // sections are busy.
        end()
    }

    /// A switch that nobody holds any more ends as one that is shut down does,
    /// WITHOUT taking `lock`.
    ///
    /// Mirrors the reference's `Drop`, which stores into an `AtomicBool` and
    /// touches no mutex. Taking `lock` here meant deallocation could block on
    /// the switch's own critical sections, and a deallocation that blocks
    /// blocks the thread that happened to release the last reference — which
    /// is how this became a whole-suite hang with `deinit` parked in
    /// `__psynch_mutexwait`.
    deinit { end() }

    // MARK: - Reader Loop

    /// Read a host's connection until it ends, on a thread of its own: it waits
    /// for as long as the connection lasts. It holds no switch while it waits,
    /// so one that nobody holds any more goes, and ends the connection.
    private func startReader(masterIdx: Int, connection: UInt64, reader: FrameReader) {
        onThreadOfItsOwn("RelaySwitch.reader") { [weak self] in
            while autoreleasepool(invoking: { Self.readNext(masterIdx: masterIdx, connection: connection, reader: reader) { self } }) {}
            self?.connectionEnded(masterIdx: masterIdx, connection: connection)
        }
    }

    /// Wait for the next frame and hand it to the switch. Returns whether there is
    /// more to read.
    private static func readNext(masterIdx: Int, connection: UInt64, reader: FrameReader, _ owner: () -> RelaySwitch?) -> Bool {
        // A gap this master leaves unfilled past its deadline ends the master
        // when the deadline comes, though nothing more arrives.
        guard let waiting = owner()?.reorderBuffer(masterIdx: masterIdx) else { return false }
        let read = Result {
            try awaitFrameOrOverdueGap(reader, waiting)
            return try reader.read()
        }
        guard let owner = owner(), !owner.isShutdown else { return false }
        do {
            guard let frame = try read.get() else {
                owner.enqueueFrame(masterIdx: masterIdx, connection: connection, frame: nil, error: nil)
                return false
            }
            return try owner.take(frame, masterIdx: masterIdx, connection: connection)
        } catch {
            owner.enqueueFrame(masterIdx: masterIdx, connection: connection, frame: nil, error: error)
            return false
        }
    }

    /// Take in one frame a host sent. Returns false once the switch is shut down.
    private func take(_ frame: Frame, masterIdx: Int, connection: UInt64) throws -> Bool {
        // Intercept RelayNotify before sending to queue
        if frame.frameType == .relayNotify {
            // Read whole first. One that cannot be read leaves the host
            // its connection, the limits it had and the calls it
            // serves, and makes it not ready until it announces
            // something that can.
            let announced = Result { try Announcement.read(frame) }
            lock.lock()
            if !isShutdown { announcedLocked(masterIdx, announced) }
            lock.unlock()
            // Taken in; and handed on, for whoever shows what is
            // installed.
            enqueueFrame(masterIdx: masterIdx, connection: connection, frame: frame, error: nil)
            return true
        }

        // Pass through reorder buffer
        guard let buffer = reorderBuffer(masterIdx: masterIdx) else { return false }
        for readyFrame in try buffer.accept(frame, nowNanos: relayNowNanos()) {
            if readyFrame.frameType.isTerminal {
                buffer.cleanupFlow(FlowKey.fromFrame(readyFrame))
            }

            // An answer to a question of the switch's own is the
            // switch's, and never the engine's.
            lock.lock()
            let ours = answeredLocked(readyFrame)
            lock.unlock()
            if ours { continue }

            enqueueFrame(masterIdx: masterIdx, connection: connection, frame: readyFrame, error: nil)
        }
        return true
    }

    /// The slot is detached: the connection is gone whether or not the pump has
    /// processed its end yet, so a reattach for this id is legitimate from this
    /// moment.
    private func connectionEnded(masterIdx: Int, connection: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        if masters[masterIdx].connection == connection {
            masters[masterIdx].detached = true
        }
    }

    /// The master's reorder buffer, or nil once the switch is shut down.
    private func reorderBuffer(masterIdx: Int) -> ReorderBuffer? {
        lock.lock()
        defer { lock.unlock() }
        return isShutdown ? nil : masters[masterIdx].reorderBuffer
    }

    private func enqueueFrame(masterIdx: Int, connection: UInt64, frame: Frame?, error: Error?) {
        enqueue(.master(masterIdx: masterIdx, connection: connection, frame: frame, error: error))
    }

    private func enqueue(_ item: Inbound) {
        lock.lock()
        frameChannel.append(item)
        lock.unlock()
        frameSemaphore.signal()
    }

    // MARK: - Frame Output

    /// Write a frame to a master, assigning seq via the per-master SeqAssigner.
    /// Cleans up seq tracking on terminal frames (END/ERR).
    private func writeToMasterIdx(_ masterIdx: Int, _ frame: inout Frame) throws {
        // Checked, not subscripted. A routing decision and the write that acts
        // on it are not atomic — a master can detach in between — and the
        // reference returns `Protocol("selected master index N no longer
        // exists")` for exactly that. Subscripting instead TRAPS, taking the
        // whole process down (`Fatal error: Index out of range`) on a race the
        // contract says to report.
        guard masters.indices.contains(masterIdx) else {
            throw RelaySwitchError.protocolError(
                "selected master index \(masterIdx) no longer exists"
            )
        }
        let master = masters[masterIdx]
        master.seqAssigner.assign(&frame)
        try master.socketWriter.write(frame)
        if frame.frameType.isTerminal {
            master.seqAssigner.remove(FlowKey.fromFrame(frame))
        }
    }

    // MARK: - Dynamic Master Management

    /// The policy in force (12.2 §Policy).
    public var currentPolicy: HostPolicy {
        addMasterLock.lock()
        defer { addMasterLock.unlock() }
        return policy
    }

    /// Replace the policy and send it to every attached master, whose hosts
    /// pass it to their cartridges (12.2 §Policy). Setting the policy in force
    /// sends nothing. A master that is not attached is given the current
    /// policy when it attaches; the masters a send failed on are thrown.
    public func setPolicy(_ newPolicy: HostPolicy) throws {
        addMasterLock.lock()
        defer { addMasterLock.unlock() }
        guard newPolicy != policy else { return }
        policy = newPolicy
        lock.lock()
        let attached = masters.enumerated().filter { !$0.element.detached }
        lock.unlock()
        var failures: [String] = []
        for (idx, master) in attached {
            do {
                try master.socketWriter.write(Frame.policy(newPolicy))
            } catch {
                failures.append("master \(idx): \(error)")
            }
        }
        if !failures.isEmpty {
            throw RelaySwitchError.protocolError(
                "the policy '\(newPolicy.network.asString)' did not reach every master: \(failures.joined(separator: "; "))"
            )
        }
    }

    /// Add or reattach a master.
    ///
    /// `socket.id` is the stable identity of the cardinality slot:
    ///
    /// - Existing slot whose connection is gone → reattach in place at the
    ///   existing slot index. Routing entries keyed by `masterIdx` stay
    ///   coherent because the index does not change.
    /// - Existing slot whose connection is open, whether its host is ready or
    ///   not → caller bug (the same master must not be added twice). Throws
    ///   `RelaySwitchError.protocolError` so the wiring mistake is
    ///   fixed instead of silently growing zombie slots.
    /// - No existing slot with that id → append a fresh slot at
    ///   `masters.count`.
    ///
    /// The host's first announcement is read here and its first question asked.
    /// The answer is not waited for: a host that is not ready is joined all the
    /// same, so what it says of its cartridges is known, and calls go to it
    /// once it answers.
    ///
    /// The switch has the socket to itself from here on, and ends it when it is
    /// shut down or let go, or when the host does not join.
    ///
    /// Returns the slot index (stable across reattach).
    public func addMaster(_ socket: SocketPair) throws -> Int {
        addMasterLock.lock()
        defer { addMasterLock.unlock() }

        let socketReader = FrameReader(handle: socket.read)
        let socketWriter = FrameWriter(handle: socket.write)

        lock.lock()
        let existingIdx = masters.firstIndex { $0.id == socket.id }
        if let idx = existingIdx, !masters[idx].detached {
            let state = masters[idx].healthy ? "healthy" : "attached but unhealthy"
            lock.unlock()
            throw RelaySwitchError.protocolError(
                "addMaster: id '\(socket.id)' is already attached to a \(state) slot at index \(idx) — " +
                "cardinality violation (each id may only be attached once at a time)"
            )
        }
        // Decided once: `addMasterLock` keeps every other appender out.
        let masterIdx = existingIdx ?? masters.count
        lock.unlock()

        let held = MasterSocket(socket)
        var joined = false
        defer { if !joined { refuse(held, for: masterIdx) } }
        guard take(held, for: masterIdx) else {
            throw RelaySwitchError.protocolError("addMaster: the switch is shut down")
        }

        // Read initial RelayNotify (blocking)
        guard let notifyFrame = try socketReader.read() else {
            throw RelaySwitchError.protocolError("new master \(masterIdx): connection closed before RelayNotify")
        }
        guard notifyFrame.frameType == .relayNotify else {
            throw RelaySwitchError.protocolError("new master \(masterIdx): expected RelayNotify, got \(notifyFrame.frameType)")
        }
        // Without limits nothing can be said to it, so it does not join.
        // Whatever else of its announcement cannot be read, it joins, and is not
        // ready until it makes one that can.
        let limits: Limits
        do {
            limits = try notifyFrame.relayNotifyLimits()
        } catch {
            throw RelaySwitchError.protocolError("new master \(masterIdx): \(error)")
        }
        let announced = Result { try Announcement.read(notifyFrame) }

        // The current policy goes first, before a question or anything
        // routed: the host gives it to each cartridge it connects. `setPolicy`
        // holds `addMasterLock`, which this call holds.
        try socketWriter.write(Frame.policy(policy))

        lock.lock()
        defer { lock.unlock() }
        let connection: UInt64
        if let idx = existingIdx {
            // The end of the former connection may still be waiting its turn:
            // its requests are ended before the slot is anybody else's.
            if !masters[idx].dead { endConnectionLocked(idx, error: nil) }
            masters[idx].reattach(socketWriter: socketWriter, limits: limits)
            connection = masters[idx].connection
        } else {
            masters.append(MasterConnection(id: socket.id, socketWriter: socketWriter, limits: limits))
            connection = 0
        }
        announcedLocked(masterIdx, announced)

        joined = true
        startReader(masterIdx: masterIdx, connection: connection, reader: socketReader)
        return masterIdx
    }

    // MARK: - Public API

    /// Get aggregate capabilities (union of all masters)
    public func capabilities() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return aggregateCapabilities
    }

    /// Get negotiated limits (minimum across all masters)
    public func limits() -> Limits {
        lock.lock()
        defer { lock.unlock() }
        return negotiatedLimits
    }

    /// Per-master health snapshot, mirroring Rust `get_master_health`.
    /// Includes each master's `lastError` so callers can see why a
    /// master is unhealthy (e.g. a failed identity probe).
    public func getMasterHealth() -> [MasterHealthStatus] {
        lock.lock()
        defer { lock.unlock() }
        return masters.enumerated().map { (idx, m) in
            MasterHealthStatus(index: idx, healthy: m.healthy, capCount: m.caps.count, lastError: m.lastError, discovered: m.discovered)
        }
    }

    /// Whether `addMaster(id)` is legitimate RIGHT NOW: no slot carries
    /// this id, or the slot's connection is gone. A host that reconnects
    /// on every control-plane event must ask this BEFORE dialling —
    /// `addMaster` can only learn the answer after consuming a fresh
    /// socket, and a socket dialled into an attached slot is a duplicate
    /// connection the host side has to refuse. A slot that is merely
    /// UNHEALTHY (it has not answered yet, or did not) with its socket open
    /// is still attached. Mirrors Rust `slot_accepts_attach`.
    public func slotAcceptsAttach(_ id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let slot = masters.first(where: { $0.id == id }) else { return true }
        return slot.detached
    }

    /// Test seams (internal): the host of `idx` announces, time passes without
    /// an answer, and the open question put to cartridge `id` is answered, each
    /// at once, as the reader and the clock do it.
    internal func announcedForTest(_ idx: Int, _ manifest: Data) {
        lock.lock()
        defer { lock.unlock() }
        let limits = masters[idx].limits
        announcedLocked(idx, Result { try Announcement.read(manifest: manifest, limits: limits) })
    }

    internal func tickForTest(_ idx: Int) {
        lock.lock()
        defer { lock.unlock() }
        // Time goes by for a switch only while its clock runs.
        if masters[idx].clockRuns { clockRangLocked(idx) }
    }

    internal func answeredForTest(_ cartridge: String, _ frames: (_ rid: MessageId, _ xid: MessageId) -> [Frame]) {
        lock.lock()
        defer { lock.unlock() }
        guard let key = questions.first(where: { $0.value.cartridge == cartridge })?.key else { return }
        for frame in frames(key.rid, key.xid) { _ = answeredLocked(frame) }
    }

    /// The flows of the open questions, by the cartridge asked on each; the
    /// model's view of the host; the cartridges calls go to; and whether the clock
    /// to the next question runs.
    internal func viewForTest(_ idx: Int) -> (questions: [RequestKey: String], view: HostView, routes: [String], clockRuns: Bool) {
        lock.lock()
        defer { lock.unlock() }
        var routes: [String] = []
        for entry in capTable where entry.masterIdx == idx && !routes.contains(entry.cartridge.id) { routes.append(entry.cartridge.id) }
        return (questions.mapValues(\.cartridge), masters[idx].view, routes, masters[idx].clockRuns)
    }

    /// Count of healthy masters. Mirrors Rust `healthy_master_count`.
    public func healthyMasterCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return masters.filter { $0.healthy }.count
    }

    /// Diagnostic / test hook: which master (if any) a REQ for `capUrn`
    /// would route to right now. Goes through the real dispatch path
    /// (`findRouteForCap` → `isDispatchable` + specificity ranking over
    /// the HEALTHY-only cap table) — never a string comparison of URNs.
    /// Mirrors Rust's `find_master_for_cap(cap, preferred)` used by the
    /// parity tests to assert routability.
    func routableMaster(forCap capUrn: String, preferredCap: String? = nil) throws -> Int? {
        let request = try Self.requestCap(capUrn)
        let preferred = try Self.preferredCap(preferredCap)
        lock.lock()
        defer { lock.unlock() }
        return findRouteForCap(request, preferred: preferred)?.masterIdx
    }

    /// Subscribe to changes in the *routable* capability set. The
    /// returned receiver yields the current `aggregateCapabilities`
    /// bytes (a JSON array of cap URNs) immediately via `value()` and a
    /// fresh snapshot on every routable-set change — including when a
    /// deferred identity probe completes and a previously-unhealthy
    /// master's caps become routable. Mirrors Rust
    /// `subscribe_capabilities`.
    public func subscribeCapabilities() -> WatchReceiver<Data> {
        return WatchReceiver(capabilitiesWatch)
    }

    /// Subscribe to per-cartridge inventory changes. The returned
    /// receiver yields the current (NOT health-filtered) inventory
    /// aggregate immediately and a fresh snapshot on every change.
    /// Mirrors Rust `subscribe_installed_cartridges`.
    public func subscribeInstalledCartridges() -> WatchReceiver<[InstalledCartridgeRecord]> {
        return WatchReceiver(installedCartridgesWatch)
    }

    /// Send a frame to the appropriate master (engine → cartridge direction).
    ///
    /// REQ frames: Assigned XID if absent, routed by cap URN.
    /// Continuation frames: Routed by (XID, RID) pair.
    ///
    /// - Parameters:
    ///   - frame: The frame to send
    ///   - preferredCap: Optional capability URN for exact routing.
    ///                   When provided, uses comparable matching and prefers masters
    ///                   whose registered cap is equivalent to this URN.
    ///                   When nil, uses standard accepts + closest-specificity routing.
    /// Stable admission identity for one installed cartridge behind one master.
    /// Mirrors the reference `RelaySwitch::admission_key`.
    internal static func admissionKey(
        masterIdx: Int,
        record: InstalledCartridgeRecord
    ) -> AdmissionKey {
        AdmissionKey(
            masterIdx: masterIdx,
            registryURL: record.registryURL,
            channel: record.channel,
            id: record.id,
            version: record.version,
            sha256: record.sha256
        )
    }

    /// Refresh every admission slot this master advertises and mark the rest of
    /// its slots unavailable. Caller must hold `lock`. Mirrors
    /// `configure_master_admission`.
    ///
    /// A record the host did not attach is inventory, not a handler: nothing is
    /// admitted against it, and it costs the master none of its admission.
    private func configureMasterAdmissionLocked(_ masterIdx: Int, _ announcement: Announcement) {
        var available = Set<AdmissionKey>()
        for (record, _, pools) in announcement.attached {
            let key = Self.admissionKey(masterIdx: masterIdx, record: record)
            available.insert(key)
            admission.configurePools(key, pools: pools)
        }
        admission.reconcileMaster(masterIdx, available: available)
    }

    /// One record's advertised pool map as the admission controller's
    /// EFFECTIVE capacities. A NOT-RUNNING record's `all` pool is clamped
    /// to 1 — the cold-start canary: the first dispatch to a cold cartridge
    /// is a single body that proves the spawn before the advertised
    /// capacities apply (failure containment, not missing information). An
    /// EMPTY pool map on an operational record is a protocol error, never a
    /// free pass. (matches Rust pool_capacities)
    internal static func poolCapacities(
        _ stats: CartridgeRuntimeStats, cartridgeId: String
    ) throws -> [String: UInt64] {
        guard !stats.pools.isEmpty else {
            if stats.running {
                throw RelaySwitchError.protocolError(
                    "cartridge '\(cartridgeId)' is running but advertises no concurrency pools — the pool map is mandatory once HELLO has completed"
                )
            }
            // A cold record before its first HELLO legitimately has no pool
            // map yet (registered-dir cartridges spawn on first dispatch).
            // Admit through the canary alone: `all` clamped to 1, so the
            // first body proves the spawn before real capacities exist.
            return [poolAll: 1]
        }
        var capacities: [String: UInt64] = [:]
        for (name, state) in stats.pools {
            capacities[name] = advertisedCapacity(running: stats.running, pool: name, state: state)
        }
        return capacities
    }

    /// The cap's pool CHAIN over one record's advertised pool map — each
    /// admission domain paired with its effective capacity (0 = unlimited,
    /// with the not-running canary clamp on `all`). A cap the pool map does
    /// not cover is a protocol error, never a free pass. (matches Rust
    /// admission_chain)
    internal static func admissionChain(
        install: AdmissionKey,
        stats: CartridgeRuntimeStats,
        registeredCap: String,
        cartridgeId: String
    ) throws -> [(key: PoolKey, capacity: UInt64)] {
        if stats.pools.isEmpty {
            if stats.running {
                throw RelaySwitchError.protocolError(
                    "cartridge '\(cartridgeId)' is running but advertises no concurrency pools — the pool map is mandatory once HELLO has completed"
                )
            }
            // Cold record before its first HELLO: the whole dispatch is the
            // canary — one body through the clamped `all` pool, which is
            // what triggers the spawn and the real pool map.
            return [(PoolKey(install: install, pool: poolAll), 1)]
        }
        let canonical: String
        do {
            canonical = try CSCapUrn.fromString(registeredCap).toString()
        } catch {
            throw RelaySwitchError.protocolError(
                "registered cap '\(registeredCap)' is not a valid cap URN: \(error)")
        }
        let names: [String]
        do {
            names = try chainFromStates(stats.pools, cap: canonical)
        } catch {
            throw RelaySwitchError.protocolError(
                "cartridge '\(cartridgeId)' advertises cap '\(canonical)' with no pool coverage — \(error)"
            )
        }
        // The cold-start canary included — see poolCapacities.
        return names.map { name in
            (
                PoolKey(install: install, pool: name),
                advertisedCapacity(running: stats.running, pool: name, state: stats.pools[name]!)
            )
        }
    }

    /// The pool CHAIN a call routed by `route` is admitted against: the
    /// chosen cartridge's, for the cap of it that serves the call — each
    /// (install, pool) permit domain in order (singleton, declared pools,
    /// `all`), paired with per-pool effective capacities. Caller must hold
    /// `lock`. Mirrors `cap_admission_target`.
    internal func capAdmissionTargetLocked(_ route: Route) throws -> [(key: PoolKey, capacity: UInt64)] {
        let masterIdx = route.masterIdx
        guard masterIdx >= 0, masterIdx < masters.count else {
            throw RelaySwitchError.protocolError(
                "selected master index \(masterIdx) no longer exists")
        }
        guard let cartridge = masters[masterIdx].installedCartridges.first(where: {
            $0.attachmentError == nil && route.cartridge.names($0)
        }) else {
            throw RelaySwitchError.protocolError(
                "master \(masterIdx) no longer carries cartridge \(route.cartridge), chosen for cap '\(route.cap)'")
        }
        let key = Self.admissionKey(masterIdx: masterIdx, record: cartridge)
        guard let stats = cartridge.runtimeStats else {
            throw RelaySwitchError.protocolError(
                "cartridge '\(cartridge.id)' on master \(masterIdx) is missing mandatory runtime_stats")
        }
        admission.configurePools(
            key, pools: try Self.poolCapacities(stats, cartridgeId: cartridge.id))
        return try Self.admissionChain(
            install: key, stats: stats, registeredCap: route.cap, cartridgeId: cartridge.id)
    }

    /// Authoritative minimum effective capacity across the pool chain
    /// serving a cap (0 = every pool unlimited). A positive capacity is an
    /// execution boundary: callers must not pre-acquire that request as
    /// part of a multi-cap live pipeline, because the permit represents
    /// actively owned pool slots. Mirrors `admission_capacity_for_cap`.
    public func admissionCapacityForCap(_ capUrn: String) throws -> UInt64 {
        let request = try Self.requestCap(capUrn)
        lock.lock()
        defer { lock.unlock() }
        guard let route = findRouteForCap(request, preferred: nil) else {
            throw RelaySwitchError.noHandler(capUrn)
        }
        let chain = try capAdmissionTargetLocked(route)
        let bounded = chain.map(\.capacity).filter { $0 > 0 }
        return bounded.min() ?? 0
    }

    /// Choose the cartridge that will serve `capUrn` and take its admission
    /// slot, waiting for capacity. Returns the permit and the route it was
    /// taken for: the call goes to that cartridge. Called WITHOUT `lock`
    /// held: acquiring can block, and blocking under the switch lock would
    /// deadlock every path that must run for a slot to be released.
    internal func acquireCapAdmission(
        _ capUrn: String,
        preferredCap: String?
    ) throws -> (permit: AdmissionPermit, route: Route) {
        let request = try Self.requestCap(capUrn)
        let preferred = try Self.preferredCap(preferredCap)
        lock.lock()
        let route: Route
        let chain: [PoolKey]
        do {
            guard let chosen = findRouteForCap(request, preferred: preferred) else {
                // Thrown, not returned: the single `catch` below owns unlocking
                // on every failure path. Unlocking here too would double-unlock.
                throw RelaySwitchError.noHandler(capUrn)
            }
            route = chosen
            chain = try capAdmissionTargetLocked(chosen).map(\.key)
        } catch {
            lock.unlock()
            throw error
        }
        lock.unlock()

        do {
            return (try admission.acquire(chain), route)
        } catch let error as AdmissionError {
            throw RelaySwitchError.cartridgeUnavailable(error.reason)
        }
    }

    public func sendToMaster(_ frame: Frame, preferredCap: String? = nil) throws {
        // A REQ takes an admission permit BEFORE the switch lock: acquiring can
        // block waiting for a slot, and blocking under `lock` would deadlock
        // every path that must run for a slot to be released. Route resolution
        // needs the lock, so the sequence is resolve → unlock → acquire →
        // relock → register, exactly as the reference orders it.
        var permit: AdmissionPermit?
        var route: Route?
        if frame.frameType == .req, let cap = frame.cap {
            // The switch alone names the cartridge a call goes to.
            if frame.meta?[targetCartridgeMeta] != nil {
                throw RelaySwitchError.protocolError(
                    "REQ for '\(cap)' names its cartridge ('\(targetCartridgeMeta)'): the switch addresses every call itself")
            }
            let admitted = try acquireCapAdmission(cap, preferredCap: preferredCap)
            permit = admitted.permit
            route = admitted.route
        }
        // Any throw past this point must give the slot back, or a bounded
        // cartridge loses capacity permanently.
        var admitted = false
        defer { if !admitted { permit?.release() } }

        lock.lock()
        defer { lock.unlock() }

        var mutableFrame = frame

        switch frame.frameType {
        case .req:
            guard let route = route else {
                throw RelaySwitchError.noHandler("nil")
            }
            // The REQ goes to the cartridge it was admitted against, through
            // the master that reaches it, and names it.
            let destIdx = route.masterIdx
            guard destIdx >= 0, destIdx < masters.count else {
                throw RelaySwitchError.protocolError("selected master index \(destIdx) no longer exists")
            }
            route.cartridge.stamp(&mutableFrame)

            // Assign XID if absent (engine frames arrive without XID)
            let xid: MessageId
            if let existingXid = frame.routingId {
                xid = existingXid
            } else {
                xidCounter += 1
                xid = .uint(xidCounter)
                mutableFrame.routingId = xid
            }

            let rid = frame.id
            let key = RoutingKey(xid: xid, rid: rid)

            // Register the request: origin nil (external caller via
            // sendToMaster), no response channel — responses return via
            // readFromMasters (L7). Duplicate registration is a protocol
            // violation and fails hard.
            do {
                let state = RequestState(
                    routing: RoutingEntry(sourceMasterIdx: nil, destinationMasterIdx: destIdx),
                    origin: nil,
                    externalChannel: nil,
                    isPeer: false,
                    initialCredit: masterInitialCredit(destIdx)
                )
                state.capUrn = mutableFrame.cap
                // The request table owns the permit now: it is released when
                // the request terminates (End | Err | Cancelled | MasterDied).
                state.admissionPermit = permit
                try requests.register(key, state)
            } catch {
                throw RelaySwitchError.protocolError("\(error.localizedDescription)")
            }
            admitted = true

            // Forward to destination with XID
            try writeToMasterIdx(destIdx, &mutableFrame)

        case .streamStart, .chunk, .streamEnd, .end, .err, .credit:
            // Continuation/control frames from engine: look up XID from RID
            // if missing, then the destination — one table read. Unknown RID
            // is a hard error back to the caller: the engine is a direct API
            // client and must observe that the request no longer exists
            // (already terminated) so it stops sending.
            let xid: MessageId
            if let existingXid = frame.routingId {
                xid = existingXid
            } else {
                guard let lookedUpXid = requests.xidForRid(frame.id) else {
                    throw RelaySwitchError.unknownRequest(frame.id.toString())
                }
                xid = lookedUpXid
                mutableFrame.routingId = xid
            }

            let key = RoutingKey(xid: xid, rid: frame.id)

            guard let entry = requests.get(key) else {
                throw RelaySwitchError.unknownRequest(frame.id.toString())
            }

            // RECORD the outbound frame in the request's flow ledger.
            // Engine-originated grants and chunks are half of every stream's
            // credit arithmetic; skipping them made the snapshot ledger read
            // healthy streams as deep-negative.
            requests.recordFrame(key, direction: .outbound, frame: mutableFrame)

            let destIdx = entry.routing.destinationMasterIdx

            // Forward to destination
            try writeToMasterIdx(destIdx, &mutableFrame)

        case .cancel, .closeStream:
            // Cancel / CloseStream route like a continuation frame — look up XID from RID
            let xid: MessageId
            if let existingXid = frame.routingId {
                xid = existingXid
            } else {
                guard let lookedUpXid = requests.xidForRid(frame.id) else {
                    throw RelaySwitchError.unknownRequest(frame.id.toString())
                }
                xid = lookedUpXid
                mutableFrame.routingId = xid
            }

            let key = RoutingKey(xid: xid, rid: frame.id)
            guard let entry = requests.get(key) else {
                throw RelaySwitchError.unknownRequest(frame.id.toString())
            }
            try writeToMasterIdx(entry.routing.destinationMasterIdx, &mutableFrame)

        default:
            throw RelaySwitchError.protocolError("Unexpected frame type from engine: \(frame.frameType)")
        }
    }

    /// Read the next frame from any master (cartridge → engine direction).
    ///
    /// Blocks until a frame is available from any master. Returns nil when all masters have
    /// closed, and once the switch is shut down.
    /// Peer requests (cartridge → cartridge) are handled internally and not returned.
    public func readFromMasters() throws -> Frame? {
        while true {
            frameSemaphore.wait()
            if endedForReaders() { return nil }

            switch try handleNextInbound() {
            case .none: continue
            case .allMastersClosed: return nil
            case .forEngine(let frame): return frame
            }
        }
    }

    /// Whether the switch is shut down; whoever else waits for a frame is woken too.
    private func endedForReaders() -> Bool {
        guard isShutdown else { return false }
        frameSemaphore.signal()
        return true
    }

    /// What handling one item of the inbound stream came to.
    private enum InboundHandled {
        /// Nothing for the engine: the item was handled here, or the stream
        /// was empty.
        case none
        /// Every master has closed.
        case allMastersClosed
        /// A frame for the engine.
        case forEngine(Frame)
    }

    /// Take the next item of the inbound stream, if there is one, and handle
    /// it: a master's frame, its connection's end, or the end of bringing a
    /// held peer request's provider.
    private func handleNextInbound() throws -> InboundHandled {
        lock.lock()
        guard !frameChannel.isEmpty else {
            lock.unlock()
            return .none
        }
        let item = frameChannel.removeFirst()
        if case .master(let masterIdx, let connection, _, _) = item, masters[masterIdx].connection != connection {
            lock.unlock()
            return .none
        }
        lock.unlock()

        switch item {
        case .settled(let rid, let settlement):
            try releaseHeldRequest(rid: rid, settlement)
            return .none
        case .master(let masterIdx, _, _, .some(let error)):
            fputs("[RelaySwitch] Error reading from master \(masterIdx): \(error)\n", stderr)
            try handleMasterDeath(masterIdx, error: error)
            return .none
        case .master(let masterIdx, _, .none, .none):
            try handleMasterDeath(masterIdx)
            lock.lock()
            let allDead = masters.allSatisfy(\.dead)
            lock.unlock()
            return allDead ? .allMastersClosed : .none
        case .master(let masterIdx, _, .some(let frame), .none):
            if let resultFrame = try handleMasterFrame(sourceIdx: masterIdx, frame: frame) {
                return .forEngine(resultFrame)
            }
            return .none
        }
    }

    /// Read the next frame from any master with timeout.
    ///
    /// Like readFromMasters() but returns nil after timeout instead of blocking forever.
    public func readFromMasters(timeout: TimeInterval) throws -> Frame? {
        let deadline = Date().addingTimeInterval(timeout)

        while true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return nil }

            let result = frameSemaphore.wait(timeout: DispatchTime.now() + remaining)
            if result == .timedOut || endedForReaders() { return nil }

            switch try handleNextInbound() {
            case .none: continue
            case .allMastersClosed: return nil
            case .forEngine(let frame): return frame
            }
        }
    }

    // MARK: - Internal Routing

    /// The cartridge a call for `request` is routed to, chosen among the
    /// cap-table entries of every attached cartridge, in attach order, by the
    /// proved rule (`CSCapUrn.selectRouteFromCandidates`): the first entry
    /// whose cap serves the call and is equivalent to `preferred`, when it is
    /// given and one is there; otherwise the one the proved ranking chooses,
    /// of equals the first attached.
    ///
    /// `nil` when nothing serves the call. Caller must hold `lock`. Mirrors
    /// the reference `find_route_for_cap`.
    private func findRouteForCap(_ request: CSCapUrn, preferred: CSCapUrn?) -> Route? {
        // The position comes back as an NSUInteger; NSNotFound says none.
        let chosen = Int(CSCapUrn.selectRouteFromCandidates(capTable.map { $0.cap }, forRequest: request, preferred: preferred))
        guard chosen != NSNotFound else { return nil }
        let entry = capTable[chosen]
        return Route(masterIdx: entry.masterIdx, cap: entry.cap.toString(), cartridge: entry.cartridge)
    }

    /// The cap a request names, parsed where the request arrives: text that
    /// is no cap URN is a malformed request, never one that nothing serves.
    static func requestCap(_ text: String) throws -> CSCapUrn {
        do {
            return try CSCapUrn.fromString(text)
        } catch {
            throw RelaySwitchError.invalidRequest("'\(text)' is no cap URN: \(error.localizedDescription)")
        }
    }

    /// The cap a request prefers, parsed as `requestCap` parses its cap;
    /// `nil` when it prefers none.
    static func preferredCap(_ text: String?) throws -> CSCapUrn? {
        guard let text else { return nil }
        do {
            return try CSCapUrn.fromString(text)
        } catch {
            throw RelaySwitchError.invalidRequest("the preferred cap '\(text)' is no cap URN: \(error.localizedDescription)")
        }
    }

    // MARK: - Peer requests no master serves

    /// Bring a provider for the peer requests no master serves, holding each
    /// while it does, within `bound` (14.2 §Peer requests no master serves).
    /// Set once, before the switch routes anything that may need it; a second
    /// provider is refused.
    public func setPeerProvider(_ provider: PeerProvider, bound: PeerHoldBound) throws {
        lock.lock()
        defer { lock.unlock() }
        guard peerProviding == nil else {
            throw RelaySwitchError.protocolError("this switch already has a peer provider")
        }
        peerProviding = (provider: provider, holds: PeerHoldTable(bound: bound))
    }

    /// Hold peer REQ `frame` and start bringing the provider of its cap. The
    /// end of bringing it arrives on the inbound stream, in order with every
    /// frame the caller sends. Caller holds `lock`.
    private func holdPeerRequestLocked(sourceIdx: Int, frame: Frame, request: CSCapUrn) throws -> Frame? {
        guard let providing = peerProviding else {
            fatalError("BUG: only a switch with a peer provider holds requests")
        }
        if var err = providing.holds.hold(sourceIdx: sourceIdx, req: frame) {
            fputs("[RelaySwitch] peer REQ cap='\(frame.cap ?? "")' rid=\(frame.id) is more than a hold keeps — refused\n", stderr)
            try? writeToMasterIdx(sourceIdx, &err)
            return nil
        }
        fputs("[RelaySwitch] no master serves the peer REQ cap='\(frame.cap ?? "")' rid=\(frame.id) from_master=\(sourceIdx) — held while its provider is brought\n", stderr)
        let rid = frame.id
        let capUrn = frame.cap!
        let provider = providing.provider
        let deadline = providing.holds.bound.deadline
        // A cap URN does not change once it is parsed.
        nonisolated(unsafe) let request = request
        onThreadOfItsOwn("RelaySwitch.provider") { [weak self] in
            guard let self = self else { return }
            let settlement = self.bringProvider(provider, capUrn: capUrn, request: request, deadline: deadline)
            self.enqueue(.settled(rid: rid, settlement: settlement))
        }
        return nil
    }

    /// A frame from master `sourceIdx` for one of the requests it made that is
    /// held: kept, or the end of the request. Returns whether the frame was
    /// the hold's. Caller holds `lock`.
    private func arriveForHeldRequestLocked(sourceIdx: Int, frame: Frame) throws -> Bool {
        guard let providing = peerProviding, providing.holds.isHeld(sourceIdx: sourceIdx, rid: frame.id) else {
            return false
        }
        if var err = providing.holds.arrive(frame) {
            fputs("[RelaySwitch] held peer request rid=\(frame.id) ended: \(err.errorCode ?? "")\n", stderr)
            try? writeToMasterIdx(sourceIdx, &err)
        }
        return true
    }

    /// Bringing held request `rid`'s provider ended: replay its frames, in the
    /// order they came, or answer its caller with why not.
    private func releaseHeldRequest(rid: MessageId, _ settlement: PeerSettlement) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let providing = peerProviding else {
            fatalError("BUG: only a switch with a peer provider holds requests")
        }
        // Nil: cancelled, overflowed, or its caller's master died meanwhile.
        guard let (request, err) = providing.holds.settle(rid: rid, settlement) else { return }
        if var err = err {
            fputs("[RelaySwitch] held peer request cap='\(request.capUrn)' rid=\(rid): its provider was not brought — ended\n", stderr)
            try? writeToMasterIdx(request.sourceIdx, &err)
            return
        }
        fputs("[RelaySwitch] held peer request cap='\(request.capUrn)' rid=\(rid) replayed (\(request.frames.count) frames)\n", stderr)
        _ = try routePeerRequestLocked(sourceIdx: request.sourceIdx, frame: request.frames[0], replayed: true)
        for frame in request.frames.dropFirst() {
            // A peer request's own frames are routed internally; none is ever
            // handed to the engine.
            _ = try handleMasterFrameLocked(sourceIdx: request.sourceIdx, frame: frame)
        }
    }

    /// Bring the provider of `capUrn` for a held request, within `deadline`:
    /// find it, wait for it to be ready, then for a master to serve the cap.
    /// Bringing it goes on past the deadline — only the wait ends. Blocking;
    /// called without `lock`.
    private func bringProvider(_ provider: PeerProvider, capUrn: String, request: CSCapUrn, deadline: TimeInterval) -> PeerSettlement {
        let expiry = DispatchTime.now() + deadline

        let found = DispatchSemaphore(value: 0)
        let provisionBox = PeerHandoff<Result<PeerProvision, PeerRefusal>>()
        onThreadOfItsOwn("RelaySwitch.provision") {
            provisionBox.value = provider.provision(capUrn: capUrn)
            found.signal()
        }
        if found.wait(timeout: expiry) == .timedOut {
            return .expired(PeerRefusal(
                code: PEER_PROVIDER_TIMEOUT,
                attributionClass: .environment,
                message: "no cartridge providing \(capUrn) was found within \(Int(deadline)) s"
            ))
        }
        let provision: PeerProvision
        switch provisionBox.value! {
        case .failure(let refusal): return .refused(refusal)
        case .success(let p): provision = p
        }

        let readied = DispatchSemaphore(value: 0)
        let readyBox = PeerHandoff<PeerRefusal?>()
        onThreadOfItsOwn("RelaySwitch.ready") {
            readyBox.value = .some(provision.ready())
            readied.signal()
        }
        if readied.wait(timeout: expiry) == .timedOut {
            return .expired(provision.onExpiry)
        }
        if case .some(.some(let refusal)) = readyBox.value {
            return .refused(refusal)
        }

        while true {
            lock.lock()
            let served = findRouteForCap(request, preferred: nil) != nil
            lock.unlock()
            if served { return .provided }
            if DispatchTime.now() >= expiry { return .expired(provision.onExpiry) }
            Thread.sleep(forTimeInterval: 0.01)
        }
    }

    /// Route peer REQ `frame` from master `sourceIdx`, already given its
    /// routing id: to the master that serves its cap; or, when none does,
    /// held while the switch's `PeerProvider` brings one, or refused with
    /// NO_HANDLER — as the model decides (formal/CapDAG/Bifaci/Hold.lean).
    /// `replayed` is a REQ that was held before: it is never held again.
    /// Caller holds `lock`.
    private func routePeerRequestLocked(sourceIdx: Int, frame: Frame, replayed: Bool) throws -> Frame? {
        guard let cap = frame.cap, let xid = frame.routingId else {
            fatalError("BUG: a peer REQ names its cap and is given its routing id before it is routed")
        }
        var mutableFrame = frame

        // A cap that is no cap URN is a malformed request, answered as one:
        // never "no handler", and never held for a provider.
        let request: CSCapUrn
        do {
            request = try Self.requestCap(cap)
        } catch {
            fputs("[RelaySwitch] INVALID_REQUEST for peer REQ rid=\(frame.id) from_master=\(sourceIdx): \(error.localizedDescription)\n", stderr)
            var errFrame = Frame.err(id: frame.id, code: "INVALID_REQUEST", attributionClass: .internal, message: error.localizedDescription)
            errFrame.routingId = xid
            try? writeToMasterIdx(sourceIdx, &errFrame)
            return nil
        }

        // The cartridge that serves it (no preference for peer requests),
        // chosen as an engine call's is.
        guard let route = findRouteForCap(request, preferred: nil) else {
            if ProtocolModel.holds(canProvide: peerProviding != nil, replayed: replayed) {
                return try holdPeerRequestLocked(sourceIdx: sourceIdx, frame: frame, request: request)
            }
            // No handler registered for this cap. Rather than throwing
            // — which aborts the pump and leaves the caller hanging
            // until its activity timeout — send an ERR frame straight
            // back to the source master so the peer call fails fast
            // with a clear error. Stamp the synthetic XID assigned
            // above so the receiving cartridge host runtime accepts it
            // (path-C invariant). Mirrors Rust's route_peer_request
            // NO_HANDLER branch (Ok(None) + ERR to caller).
            fputs("[RelaySwitch] NO_HANDLER for peer REQ cap='\(cap)' rid=\(frame.id) from_master=\(sourceIdx) — sending ERR to caller\n", stderr)
            // No master serving this cap is a deployment/manifest
            // mismatch — Environment (docs/failure-taxonomy.md).
            let message = replayed
                ? "No handler found for cap: \(cap) — its provider was brought, and no master serves it even so"
                : "No handler found for cap: \(cap)"
            var errFrame = Frame.err(id: frame.id, code: "NO_HANDLER", attributionClass: .environment, message: message)
            errFrame.routingId = xid
            try? writeToMasterIdx(sourceIdx, &errFrame)
            return nil
        }

        let destIdx = route.masterIdx
        let rid = frame.id
        let key = RoutingKey(xid: xid, rid: rid)

        // Register the peer request and link it under its parent for
        // the cancel cascade — one table write (L7).
        fputs("[RelaySwitch] PEER_REQ: master \(sourceIdx) → master \(destIdx) cap='\(cap)' rid=\(rid) xid=\(xid)\n", stderr)
        do {
            let state = RequestState(
                routing: RoutingEntry(sourceMasterIdx: sourceIdx, destinationMasterIdx: destIdx),
                origin: sourceIdx,
                externalChannel: nil,
                isPeer: true,
                initialCredit: masterInitialCredit(destIdx)
            )
            state.capUrn = cap
            try requests.register(key, state)
        } catch {
            throw RelaySwitchError.protocolError("\(error.localizedDescription)")
        }

        // Track parent→child for cancel cascade
        if let meta = frame.meta, let parentRidCbor = meta["parent_rid"] {
            let parentRid: MessageId?
            switch parentRidCbor {
            case .byteString(let bytes) where bytes.count == 16:
                parentRid = .uuid(Data(bytes))
            case .unsignedInt(let n):
                parentRid = .uint(n)
            default:
                parentRid = nil
            }
            if let parentRid = parentRid, let parentXid = requests.xidForRid(parentRid) {
                requests.linkChild(parent: RoutingKey(xid: parentXid, rid: parentRid), child: key)
            }
        }

        // Forward to the chosen cartridge, named, with XID
        route.cartridge.stamp(&mutableFrame)
        try writeToMasterIdx(destIdx, &mutableFrame)

        // Do NOT return to engine (internal routing)
        return nil
    }

    /// Handle a frame arriving from a master (cartridge → engine direction).
    ///
    /// Returns Some(frame) if the frame should be forwarded to the engine.
    /// Returns nil if the frame was handled internally (peer request or request continuation).
    func handleMasterFrame(sourceIdx: Int, frame: Frame) throws -> Frame? {
        lock.lock()
        defer { lock.unlock() }
        return try handleMasterFrameLocked(sourceIdx: sourceIdx, frame: frame)
    }

    /// `handleMasterFrame`, with `lock` held.
    private func handleMasterFrameLocked(sourceIdx: Int, frame: Frame) throws -> Frame? {
        // A frame a cartridge sends for its own peer request that is held
        // (its argument streams, its grants, its cancel) is the hold's: kept
        // to be replayed after the REQ, or the request's end.
        let forOwnRequest: Bool
        switch frame.frameType {
        case .streamStart, .chunk, .streamEnd, .end, .err, .log, .credit:
            forOwnRequest = frame.routingId == nil
        case .cancel, .closeStream:
            forOwnRequest = true
        default:
            forOwnRequest = false
        }
        if forOwnRequest, try arriveForHeldRequestLocked(sourceIdx: sourceIdx, frame: frame) {
            return nil
        }

        var mutableFrame = frame

        switch frame.frameType {
        case .req:
            // Peer request: cartridge → cartridge via switch (no preference)
            guard frame.cap != nil else {
                throw RelaySwitchError.protocolError("REQ frame missing cap URN")
            }

            // Validate XID-absence and assign the XID FIRST, before any
            // dispatch-failure path: every frame the switch emits toward
            // a master must carry an XID (the host runtime's path-C
            // invariant), including the synthetic ERR we may produce
            // below for an unhandled cap. Assigning up-front lets the
            // failure-path ERR carry the same XID the request would have.
            //
            // REQs from cartridges should NOT have XID (per protocol spec).
            if frame.routingId != nil {
                throw RelaySwitchError.protocolError("REQ from cartridge should not have XID")
            }

            // Assign fresh XID
            xidCounter += 1
            mutableFrame.routingId = MessageId.uint(xidCounter)

            return try routePeerRequestLocked(sourceIdx: sourceIdx, frame: mutableFrame, replayed: false)

        case .streamStart, .chunk, .streamEnd, .end, .err, .log, .credit:
            // Branch based on XID presence to distinguish request vs response direction
            if frame.routingId != nil {
                // ========================================
                // HAS XID = RESPONSE CONTINUATION
                // ========================================
                // Frame already has XID, so it's a response flowing back to origin
                let xid = frame.routingId!
                let rid = frame.id
                let key = RoutingKey(xid: xid, rid: rid)

                let terminalKind = TerminalKind.of(frame: frame.frameType)
                let isTerminal = terminalKind != nil

                /// Where a response frame must go next.
                enum RouteBack {
                    case external(((Frame) -> Bool)?)
                    case master(Int)
                }

                // Record flow stats, resolve the return path, and — on
                // terminal — remove the whole entry atomically (L7). The
                // terminal is forwarded using the state `terminate` hands
                // back, so routing state release and terminal delivery
                // cannot disagree (L6). A frame for a released key is a
                // counted no_route drop, never a protocol error and never
                // silent (L8).
                requests.recordFrame(key, direction: .inbound, frame: frame)
                let route: RouteBack
                var capForLog: String? = nil
                if let kind = terminalKind {
                    guard let state = requests.terminate(key, kind: kind) else {
                        // Classify by the terminated ring: a frame for a
                        // request that JUST terminated is a benign
                        // straggler; only a RID the table never knew is a
                        // routing anomaly (`no_route` drop).
                        accountUnroutedFrame(
                            recentlyTerminated: requests.recentlyTerminatedRid(rid),
                            frame: frame,
                            context: "duplicate terminal for released request"
                        )
                        return nil
                    }
                    capForLog = state.capUrn
                    switch state.origin {
                    case nil: route = .external(state.externalChannel)
                    case .some(let idx): route = .master(idx)
                    }
                } else {
                    guard let state = requests.get(key) else {
                        accountUnroutedFrame(
                            recentlyTerminated: requests.recentlyTerminatedRid(rid),
                            frame: frame,
                            context: "response frame with no routing state"
                        )
                        return nil
                    }
                    capForLog = state.capUrn
                    switch state.origin {
                    case nil: route = .external(state.externalChannel)
                    case .some(let idx): route = .master(idx)
                    }
                }

                switch route {
                case .external(.some(let channel)):
                    // Deliver to the external response channel (keep XID).
                    if !channel(mutableFrame) {
                        let total = drops.record(.channelClosed, frame.frameType)
                        fputs("[RelaySwitch] response channel receiver gone (channel_closed) rid=\(rid) cap=\(capForLog ?? "?") channel_closed_total=\(total)\n", stderr)
                        // A dead consumer on a LIVE request means the caller
                        // abandoned it — cancel upstream so the cartridge
                        // stops producing for a dead channel (TEST7093).
                        // Dispatched off-lock: handleMasterFrame holds the
                        // switch lock for its whole body and cancelRequest
                        // re-acquires it (non-recursive NSLock).
                        if !isTerminal {
                            let cancelRid = rid
                            DispatchQueue.global(qos: .utility).async { [weak self] in
                                self?.cancelRequest(rid: cancelRid, reason: .host(.internal, "response channel receiver gone: the caller abandoned the request"))
                            }
                        }
                    }
                    return nil
                case .external(nil):
                    // No response channel (sent via sendToMaster, not an
                    // execute-style call). Strip XID and return to engine.
                    mutableFrame.routingId = nil
                    return mutableFrame
                case .master(let masterIdx):
                    // Route back to source master — KEEP XID.
                    if isTerminal {
                        fputs("[RelaySwitch] PEER_RESP: routing \(frame.frameType) back to master \(masterIdx) xid=\(xid) rid=\(rid)\n", stderr)
                    }
                    try writeToMasterIdx(masterIdx, &mutableFrame)
                    return nil
                }
            } else {
                // ========================================
                // NO XID = REQUEST CONTINUATION
                // ========================================
                // Frame has no XID, so it's a request continuation
                // (peer-call argument streams / grants) flowing to the
                // destination. An unknown RID means the request already
                // terminated: counted drop (L6), not an error.
                let rid = frame.id

                guard let xid = requests.xidForRid(rid) else {
                    accountUnroutedFrame(
                        recentlyTerminated: requests.recentlyTerminatedRid(rid),
                        frame: frame,
                        context: "continuation with no routing state"
                    )
                    return nil
                }

                let key = RoutingKey(xid: xid, rid: rid)
                requests.recordFrame(key, direction: .inbound, frame: frame)

                guard let entry = requests.get(key) else {
                    accountUnroutedFrame(
                        recentlyTerminated: requests.recentlyTerminatedRid(rid),
                        frame: frame,
                        context: "continuation with no routing state"
                    )
                    return nil
                }

                // Add XID to frame for forwarding
                mutableFrame.routingId = xid

                // Forward to destination master (keep XID)
                try writeToMasterIdx(entry.routing.destinationMasterIdx, &mutableFrame)
                return nil
            }

        case .relayNotify:
            // Taken in already by the reader of its connection, in order with
            // everything else there.
            return frame

        case .cancel, .closeStream:
            // Cancel / CloseStream from cartridge — route to destination like a
            // continuation frame. Cartridge is cancelling (or closing the live
            // input of) its own peer call. Unknown RID means the request already
            // completed: a well-defined no-op.
            let rid = frame.id
            let xid: MessageId
            if let existingXid = frame.routingId {
                xid = existingXid
            } else {
                guard let lookedUpXid = requests.xidForRid(rid) else {
                    // Unknown RID — silently ignore (request may already be completed)
                    return nil
                }
                xid = lookedUpXid
                mutableFrame.routingId = xid
            }

            let key = RoutingKey(xid: xid, rid: rid)
            guard let entry = requests.get(key) else {
                // Unknown routing — silently ignore
                return nil
            }

            fputs("[RelaySwitch] Routing Cancel from master \(sourceIdx) to master \(entry.routing.destinationMasterIdx) xid=\(xid) rid=\(rid)\n", stderr)
            try writeToMasterIdx(entry.routing.destinationMasterIdx, &mutableFrame)
            return nil

        default:
            return frame
        }
    }

    /// A death caused by an error reading the master (a RelayNotify that
    /// breaks the protocol, among others) records that error as the
    /// master's `lastError`, naming what was wrong.
    func handleMasterDeath(_ masterIdx: Int, error: Error? = nil) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !masters[masterIdx].dead else { return }
        endConnectionLocked(masterIdx, error: error)
    }

    /// The connection of `masterIdx` is over: nothing is routed to it, what
    /// was asked through it is ended, and its slot can be attached again.
    /// Caller holds `lock`.
    private func endConnectionLocked(_ masterIdx: Int, error: Error?) {
        // Every slot behind this master goes unavailable. Queued work is NOT
        // failed here: it rides the admission grace window in case the master
        // reconnects.
        admission.disableMaster(masterIdx)
        let master = masters[masterIdx]
        master.detached = true
        master.dead = true
        master.deathError = error.map { "\($0)" }
        for (key, question) in questions where question.masterIdx == masterIdx {
            dropQuestionLocked(key, kind: .masterDied)
        }

        // The requests held for its cartridges have nobody left to answer.
        if let providing = peerProviding {
            let forgotten = providing.holds.forgetSource(masterIdx)
            if forgotten > 0 {
                fputs("[RelaySwitch] master \(masterIdx) died: its \(forgotten) held peer requests dropped\n", stderr)
            }
        }

        fputs("[RelaySwitch] Master \(masterIdx) died\n", stderr)

        // Find all pending requests routed to this master.
        let deadKeys = requests.keysWhere { $0.routing.destinationMasterIdx == masterIdx }

        // Terminate each pending request (masterDied) and deliver a synthetic
        // ERR to whoever was waiting on it. terminate() atomically removes
        // ALL state for the key (L7) and hands back the origin + channel
        // needed for delivery.
        for key in deadKeys {
            guard let state = requests.terminate(key, kind: .masterDied) else {
                continue // raced another terminal — already fully cleaned
            }

            // A dead relay master is a runtime-environment failure —
            // Environment (docs/failure-taxonomy.md).
            var errFrame = Frame.err(
                id: key.rid,
                code: "MASTER_DIED",
                attributionClass: .environment,
                message: "Relay master \(masterIdx) connection closed"
            )
            errFrame.routingId = key.xid

            switch state.origin {
            case nil:
                // External caller — deliver on the response channel if any.
                if let channel = state.externalChannel {
                    _ = channel(errFrame)
                }
            case .some(let srcMasterIdx):
                if !masters[srcMasterIdx].dead {
                    try? writeToMasterIdx(srcMasterIdx, &errFrame)
                }
            }
        }

        rebuildTablesLocked()
    }

    // MARK: - Protocol Stats + Cancellation

    /// The switch's protocol observability snapshot (L8): live request state,
    /// recent terminations, and per-reason drop counters. Field names are the
    /// mirror contract.
    public func protocolStats() -> RelaySwitchProtocolStats {
        lock.lock()
        defer { lock.unlock() }
        // Per-master host protocol stats, keyed by master id, as reported
        // in each host's latest RelayNotify. A master that has not yet
        // advertised stats is absent — never a zeroed placeholder.
        var hosts: [String: HostProtocolStats] = [:]
        for master in masters {
            if let stats = master.hostProtocolStats {
                hosts[master.id] = stats
            }
        }
        return RelaySwitchProtocolStats(
            requests: requests.snapshot(),
            drops: drops.snapshot(),
            stragglers: stragglers.snapshot(),
            hosts: hosts
        )
    }

    /// Account a flow frame that found no routing state, for the narrow case
    /// it actually is: when the terminated ledger vouches the request JUST
    /// terminated, the frame is a benign post-terminal straggler — the
    /// expected teardown crossing, counted per frame type and logged as
    /// benign, never as a drop. Otherwise the RID is one the table never
    /// knew: a genuine routing anomaly, counted as a `no_route` drop.
    /// (matches Rust RelaySwitch::account_unrouted_frame)
    private func accountUnroutedFrame(recentlyTerminated: Bool, frame: Frame, context: String) {
        switch Disposition.of(live: false, endedLately: recentlyTerminated) {
        case .straggler:
            let total = stragglers.record(frame.frameType)
            fputs("[RelaySwitch] benign post-terminal straggler (\(context)): frame crossed its request's terminal in flight — expected teardown race, nothing lost. type=\(frame.frameType.asString) rid=\(frame.id) straggler_total=\(total)\n", stderr)
        case .noRoute:
            let total = drops.record(.noRoute, frame.frameType)
            fputs("[RelaySwitch] dropped \(context) — RID has no routing state and never terminated here (no_route). type=\(frame.frameType.asString) rid=\(frame.id) no_route_total=\(total)\n", stderr)
        case .route:
            fatalError("BUG: a frame with no routing state cannot be routed")
        }
    }

    /// STOP a feed-bearing request's live inputs (15.2 §Runs Stop): send a
    /// CloseStream FRAME to the request's destination WITHOUT touching
    /// host-side request state. The cartridge runtime closes the request's
    /// open taps and the request then ends NATURALLY — END after the drain.
    /// Not a cancel in any form: contrast `cancelRequest`, which terminates
    /// host state, cascades to children, and delivers a terminal ERR.
    ///
    /// Returns whether the request was live and the stop was sent. A request
    /// the switch does not know (already terminated) is not stopped, and the
    /// caller must not claim that it was. (matches Rust RelaySwitch::stop_request_feeds)
    @discardableResult
    public func stopRequestFeeds(rid: MessageId) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let xid = requests.xidForRid(rid),
              let state = requests.get(RoutingKey(xid: xid, rid: rid)) else {
            return false
        }
        var closeFrame = Frame.closeStream(targetRid: rid, streamId: nil)
        closeFrame.routingId = xid
        do {
            try writeToMasterIdx(state.routing.destinationMasterIdx, &closeFrame)
            return true
        } catch {
            return false
        }
    }

    /// Whether a RID is live in the request table.
    public func isRequestLive(rid: MessageId) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return requests.xidForRid(rid) != nil
    }

    /// How a recently terminated RID ended, or nil while it is live or once it
    /// has aged out of the terminated ring.
    public func recentTerminalOfRid(rid: MessageId) -> TerminatedSummary? {
        lock.lock()
        defer { lock.unlock() }
        return requests.recentTerminalOfRid(rid)
    }

    /// Cancel a specific in-flight request by RID, for a stated reason.
    ///
    /// 1. Terminates the request as cancelled WITH the reason FIRST — one
    ///    atomic removal yields the destination, the children for the cascade,
    ///    and the external channel for the final ERR (L7), and records the
    ///    attribution on the summary. A concurrent terminal for the same key
    ///    loses the race and becomes a counted no_route drop.
    /// 2. Sends the Cancel frame (attribution in meta, forceKill) to the
    ///    destination master
    /// 3. Recursively cancels the child peer calls recorded on the entry,
    ///    under the same reason
    /// 4. Sends the terminal ERR to the external response channel if present,
    ///    in the reason's own words: CANCELLED/user for an operator's cancel,
    ///    ABORTED_COLLATERAL with the originating failure's class for
    ///    collateral, ABORTED with the host's class for a host abort — so
    ///    "cancelled" is never said of an abort.
    ///
    /// The reason is optional attribution, never a precondition: an
    /// unattributed reason cancels all the same. Closing a live input without
    /// cancelling is `stopRequestFeeds`.
    public func cancelRequest(rid: MessageId, reason: CancelReason) {
        lock.lock()
        guard let xid = requests.xidForRid(rid) else {
            lock.unlock()
            return
        }
        let key = RoutingKey(xid: xid, rid: rid)
        guard let state = requests.terminateCancelled(key, reason: reason) else {
            lock.unlock()
            return
        }

        // Send Cancel frame to destination
        var cancelFrame = Frame.cancel(targetRid: rid, reason: reason)
        cancelFrame.routingId = xid
        try? writeToMasterIdx(state.routing.destinationMasterIdx, &cancelFrame)

        let children = state.children
        let externalChannel = state.externalChannel
        lock.unlock()

        // Recursively cancel children (outside the lock — each child cancel
        // re-acquires it), under the same reason.
        for child in children {
            cancelRequest(rid: child.rid, reason: reason)
        }

        // Send the terminal ERR to the external response channel if present
        if let channel = externalChannel {
            var errFrame = Frame.err(id: rid, code: reason.terminalCode, attributionClass: reason.terminalClass, message: reason.terminalMessage)
            errFrame.routingId = xid
            _ = channel(errFrame)
        }
    }

    /// Cancel all external-origin (engine-initiated) in-flight requests, for a
    /// stated reason. Returns the list of cancelled RIDs.
    @discardableResult
    public func cancelAllRequests(reason: CancelReason) -> [MessageId] {
        lock.lock()
        let rids = requests.keysWhere { $0.origin == nil }.map { $0.rid }
        lock.unlock()
        for rid in rids {
            cancelRequest(rid: rid, reason: reason)
        }
        return rids
    }

    // MARK: - What a host announces, and whether it answers

    /// Take in what the host of `masterIdx` announces: everything installed on
    /// it, whole, in place of what it announced before. Calls go to what it
    /// attaches once it has answered a question on this connection.
    ///
    /// An announcement that cannot be read makes the host not ready, with why,
    /// until it makes one that can: what it attaches now is not known, and what
    /// it said before, its limits too, is left as it was.
    ///
    /// Caller MUST hold `lock`.
    private func announcedLocked(_ masterIdx: Int, _ announced: Result<Announcement, Error>) {
        let announcement: Announcement
        switch announced {
        case .success(let read): announcement = read
        case .failure(let error): return unreadableLocked(masterIdx, error)
        }
        let master = masters[masterIdx]
        master.limits = announcement.limits
        master.unreadable = nil
        master.installedCartridges = announcement.payload.installedCartridges
        master.discovered = announcement.payload.discovered
        master.hostProtocolStats = announcement.payload.hostProtocolStats
        // Refresh admission from the fresh inventory: a cartridge that left it
        // goes unavailable (starting its grace window), one that returned is
        // configured again, which releases anything queued on it.
        configureMasterAdmissionLocked(masterIdx, announcement)
        let attached = announcement.attached.map(\.address.description)
        master.unanswered.removeAll { !attached.contains($0.cartridge) }
        let next = master.view.announced(attached)
        dropClosedQuestionsLocked(masterIdx)
        askLocked(masterIdx, next)
        rebuildTablesLocked()
    }

    /// The host of `masterIdx` announced something that cannot be read, for
    /// `error`. Caller holds `lock`.
    private func unreadableLocked(_ masterIdx: Int, _ error: Error) {
        let master = masters[masterIdx]
        let why: String
        switch error {
        case RelaySwitchError.protocolError(let malformed), FrameError.protocolError(let malformed): why = malformed
        default: why = "\(error)"
        }
        master.unreadable = "master '\(master.id)' \(why)"
        fputs("[RelaySwitch] \(master.unreadable!): it is not ready until it announces something that can be read\n", stderr)
        master.view.malformed()
        master.unanswered = []
        dropClosedQuestionsLocked(masterIdx)
        setClockLocked(masterIdx)
        rebuildTablesLocked()
    }

    /// Put the question to `cartridge`, if there is one to ask, and let the
    /// time to the next run while it counts. Caller holds `lock`.
    private func askLocked(_ masterIdx: Int, _ cartridge: String?) {
        let master = masters[masterIdx]
        var asking = cartridge
        while let cartridge = asking {
            guard let record = master.installedCartridges.first(where: {
                $0.attachmentError == nil && (try? CartridgeAddress.of($0))?.description == cartridge
            }), let address = try? CartridgeAddress.of(record) else {
                preconditionFailure("BUG: host '\(master.id)' is asked through \(cartridge), which it does not attach")
            }
            xidCounter += 1
            let xid = MessageId.uint(xidCounter)
            let rid = MessageId.newUUID()
            let key = RoutingKey(xid: xid, rid: rid)
            let state = RequestState(
                routing: RoutingEntry(sourceMasterIdx: nil, destinationMasterIdx: masterIdx),
                origin: nil,
                externalChannel: nil,
                isPeer: false,
                initialCredit: masterInitialCredit(masterIdx)
            )
            state.capUrn = CSCapIdentity as String
            do {
                try requests.register(key, state)
            } catch {
                preconditionFailure("BUG: a question's fresh id is already a request: \(error)")
            }
            questions[key] = HostQuestion(masterIdx: masterIdx, cartridge: cartridge)
            do {
                var probe = identityProbeFrames(rid: rid, xid: xid)
                address.stamp(&probe[0])
                for var frame in probe { try writeToMasterIdx(masterIdx, &frame) }
            } catch {
                dropQuestionLocked(key, kind: .err)
                asking = unansweredLocked(masterIdx, cartridge, why: "\(cartridge) could not be asked: \(error)")
                continue
            }
            clock.asyncAfter(deadline: .now() + patience.silence) { [weak self] in self?.silenceOf(key) }
            asking = nil
        }
        setClockLocked(masterIdx)
    }

    /// `cartridge` gave no answer, for `why`: the next to ask. Caller holds `lock`.
    private func unansweredLocked(_ masterIdx: Int, _ cartridge: String, why: String) -> String? {
        let master = masters[masterIdx]
        fputs("[RelaySwitch] host '\(master.id)' did not answer through a cartridge of it: \(why)\n", stderr)
        master.unanswered.removeAll { $0.cartridge == cartridge }
        master.unanswered.append((cartridge: cartridge, why: why))
        return master.view.answered(cartridge, false)
    }

    /// Take a frame that answers a question of the switch's own. Whether it was
    /// one; any other frame is somebody else's. Caller holds `lock`.
    private func answeredLocked(_ frame: Frame) -> Bool {
        guard let xid = frame.routingId else { return false }
        let key = RoutingKey(xid: xid, rid: frame.id)
        guard let question = questions[key] else { return false }
        let (masterIdx, cartridge) = (question.masterIdx, question.cartridge)
        let next: String?
        do {
            guard try question.echo.accept(frame) else { return true }
            next = heardLocked(masterIdx, cartridge)
        } catch {
            // The host's refusal of this cartridge is its answer: the whole
            // path to it works, and it says of the cartridge what it has to.
            if frame.frameType == .err, let code = frame.errorCode, HostView.proves(code) {
                next = heardLocked(masterIdx, cartridge)
            } else {
                next = unansweredLocked(masterIdx, cartridge, why: "\(cartridge): \(error)")
            }
        }
        dropQuestionLocked(key, kind: frame.frameType == .err ? .err : .end)
        dropClosedQuestionsLocked(masterIdx)
        askLocked(masterIdx, next)
        rebuildTablesLocked()
        return true
    }

    private func heardLocked(_ masterIdx: Int, _ cartridge: String) -> String? {
        masters[masterIdx].unanswered = []
        return masters[masterIdx].view.answered(cartridge, true)
    }

    /// The question on `key` has waited as long as one waits.
    private func silenceOf(_ key: RoutingKey) {
        lock.lock()
        defer { lock.unlock() }
        guard !isShutdown, let question = questions[key] else { return }
        let masterIdx = question.masterIdx
        let next = unansweredLocked(
            masterIdx, question.cartridge, why: "\(question.cartridge) did not answer within \(Int(patience.silence)) s")
        dropQuestionLocked(key, kind: .err)
        askLocked(masterIdx, next)
    }

    /// Let the time to the next question run exactly while the model counts it.
    /// Called after everything that changes its view. Caller holds `lock`.
    private func setClockLocked(_ masterIdx: Int) {
        let master = masters[masterIdx]
        let runs = !master.dead && master.view.isTimed
        guard runs != master.clockRuns else { return }
        master.clockRuns = runs
        // The one that was set before is not waited for any more.
        master.clockTurn += 1
        guard runs else { return }
        let (connection, turn) = (master.connection, master.clockTurn)
        clock.asyncAfter(deadline: .now() + patience.next) { [weak self] in self?.tick(masterIdx, connection, turn) }
    }

    /// Time has passed without an answer: the next cartridge is asked as well,
    /// if one is still to be.
    private func tick(_ masterIdx: Int, _ connection: UInt64, _ turn: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        let master = masters[masterIdx]
        guard !isShutdown, master.connection == connection, master.clockRuns, master.clockTurn == turn else { return }
        clockRangLocked(masterIdx)
    }

    /// Caller holds `lock`.
    private func clockRangLocked(_ masterIdx: Int) {
        masters[masterIdx].clockRuns = false
        guard !masters[masterIdx].dead else { return }
        let next = masters[masterIdx].view.tick()
        dropClosedQuestionsLocked(masterIdx)
        askLocked(masterIdx, next)
    }

    /// Drop the questions of a host whose answer no longer counts: it was heard,
    /// or the questions began again. One put to a cartridge that has left the
    /// announcement stays, for the host says that it refuses the cartridge
    /// before it says so to the call. An answer that still comes to a dropped
    /// one is a straggler of an ended request. Caller holds `lock`.
    private func dropClosedQuestionsLocked(_ masterIdx: Int) {
        let view = masters[masterIdx].view
        for (key, question) in questions where question.masterIdx == masterIdx && !view.waitsFor(question.cartridge) {
            questions.removeValue(forKey: key)
            requests.terminateCancelled(
                key, reason: .host(.internal, "the switch no longer waits for this answer of host '\(masters[masterIdx].id)'"))
        }
    }

    /// Termination is the single L7 cleanup point: zero state for the key
    /// remains afterwards. Caller holds `lock`.
    private func dropQuestionLocked(_ key: RoutingKey, kind: TerminalKind) {
        questions.removeValue(forKey: key)
        requests.terminate(key, kind: kind)
    }

    // MARK: - Capability Management

    /// Everything derived from what the hosts announced and whether they
    /// answer. Caller holds `lock`.
    private func rebuildTablesLocked() {
        rebuildCapTable()
        rebuildCapabilities()
        rebuildLimits()
    }

    private func rebuildCapTable() {
        capTable.removeAll()
        for (idx, master) in masters.enumerated() where !master.dead {
            // The model's word: what the host's last announcement attaches, on
            // a host that is ready.
            let routes = Set(master.view.routes)
            for cartridge in master.installedCartridges where cartridge.attachmentError == nil {
                // `parseRelayNotifyPayload` refused every record of a
                // channel the switch cannot address.
                let address: CartridgeAddress
                do {
                    address = try CartridgeAddress.of(cartridge)
                } catch {
                    preconditionFailure("BUG: master \(idx) carries a record RelayNotify parsing let through: \(error)")
                }
                guard routes.contains(address.description) else { continue }
                // Each cap was checked when the master's RelayNotify was
                // read: one that is no cap URN refuses it whole.
                for cap in cartridge.capUrns() {
                    let parsed: CSCapUrn
                    do {
                        parsed = try CSCapUrn.fromString(cap)
                    } catch {
                        preconditionFailure("BUG: master \(idx) carries a cap RelayNotify parsing let through: \(cap)")
                    }
                    capTable.append(RouteEntry(cap: parsed, masterIdx: idx, cartridge: address))
                }
            }
        }
    }

    private func rebuildCapabilities() {
        // Caps stay a Set<String> — strings are Hashable. Installed
        // cartridges, on the other hand, can no longer be Hashable
        // (their `capGroups` carry CapDefinitions whose URNs are
        // 3D mixed-variance partial orders — see capdag/docs/02-formal-foundations.md §18.5
        // on why Cap URNs intentionally have no total/Hashable order).
        // We dedupe by identity tuple manually using a dictionary
        // keyed by `(registryURL, channel, id, version, sha256)`,
        // matching the Rust relay's `dedup_by` rule.
        //
        // ROUTABLE caps are HEALTH-FILTERED (only healthy masters
        // contribute), but the installed-cartridge INVENTORY is NOT — it
        // is collected from ALL masters regardless of health. A master
        // held unhealthy by a failed identity probe (or a transient flap)
        // must still surface its installed cartridges to the engine's
        // inventory view; only ROUTING is gated. Filtering inventory by
        // master health caused the "all cartridges disappeared" symptom on
        // every transient flap. See the Rust rebuild_capabilities comment
        // (~3475-3490).
        var allCaps = Set<String>()
        var byIdentity: [String: InstalledCartridgeRecord] = [:]
        for master in masters {
            if master.healthy {
                allCaps.formUnion(master.caps)
            }
            // Inventory: collected unconditionally (NOT under the health gate).
            for cart in master.installedCartridges {
                byIdentity[Self.identityKey(cart)] = cart
            }
        }

        let capsArray = Array(allCaps).sorted()
        let newCapabilities = (try? JSONSerialization.data(withJSONObject: capsArray)) ?? Data()
        // Sort by the FULL identity tuple `(registryURL, channel, id,
        // version, sha256)`, matching Rust's `InstalledCartridgeRecord::
        // identity_cmp`. A nil registryURL (dev install) sorts before any
        // Some, matching Rust's `Option` ordering (None < Some). Sorting by
        // only id/version/sha256 left two installs that differ solely in
        // registry or channel in a non-deterministic order.
        let newInstalled = byIdentity.values.sorted { a, b in
            if a.registryURL != b.registryURL {
                switch (a.registryURL, b.registryURL) {
                case (nil, _): return true
                case (_, nil): return false
                case let (x?, y?): return x < y
                }
            }
            if a.channel != b.channel { return a.channel < b.channel }
            if a.id != b.id { return a.id < b.id }
            if a.version != b.version { return a.version < b.version }
            if a.sha256 != b.sha256 { return a.sha256 < b.sha256 }
            // The attached record of an identity first: it serves, and is
            // what a lookup by id finds.
            return a.attachmentError == nil && b.attachmentError != nil
        }

        // Detect changes BEFORE storing, then publish to the watches only
        // on an actual change — mirroring Rust's `changed` guard so a
        // deferred probe completing wakes subscribers without a notify
        // storm from unrelated rebuilds. `sendReplace` always stores the
        // new value (even with zero receivers), which is required because
        // `init` rebuilds capabilities before any subscriber exists.
        let capsChanged = newCapabilities != aggregateCapabilities
        let installedChanged = !Self.installedCartridgesEqual(aggregateInstalledCartridges, newInstalled)

        aggregateCapabilities = newCapabilities
        aggregateInstalledCartridges = newInstalled

        if capsChanged {
            capabilitiesWatch.sendReplace(newCapabilities)
        }
        if installedChanged {
            installedCartridgesWatch.sendReplace(newInstalled)
        }
    }

    /// Structural equality for the inventory aggregate. `InstalledCartridgeRecord`
    /// is deliberately not `Equatable` (its cap URNs have no total order),
    /// so we compare the canonical JSON encodings — which captures every
    /// field including `runtimeStats`, matching Rust's `Vec` `PartialEq`
    /// used to guard the change-notify. On encode failure we conservatively
    /// report "changed" so a subscriber is never starved of an update.
    private static func installedCartridgesEqual(_ a: [InstalledCartridgeRecord], _ b: [InstalledCartridgeRecord]) -> Bool {
        if a.count != b.count { return false }
        let encoder = JSONEncoder()
        guard let ea = try? encoder.encode(a), let eb = try? encoder.encode(b) else {
            return false
        }
        return ea == eb
    }

    /// Stable inventory key — the same five fields the Rust side
    /// uses for `dedup_by`. `\u{1F}` (US — Unit Separator) is the
    /// natural ASCII delimiter for combining fixed-position fields
    /// and never appears in any of the field values (URLs, IDs,
    /// version strings, SHA hex digests). One host may refuse a copy of a
    /// cartridge another host serves: whether it is refused is part of the
    /// key, so both records stay and the refusal is said.
    private static func identityKey(_ cart: InstalledCartridgeRecord) -> String {
        let registry = cart.registryURL ?? ""
        return "\(registry)\u{1F}\(cart.channel)\u{1F}\(cart.id)\u{1F}\(cart.version)\u{1F}\(cart.sha256)\u{1F}\(cart.attachmentError != nil)"
    }

    private func rebuildLimits() {
        // Element-wise min across all HEALTHY masters' proposals — including
        // initialCredit (the first-burst window). Mirrors the reference's
        // `rebuild_limits`: dropping a field here silently resets it to the
        // default, so a master proposing a smaller credit window would be
        // overrun by the switch's senders (credit violations at the master).
        var minFrame = Int.max
        var minChunk = Int.max
        var minInitialCredit = UInt64.max

        for master in masters {
            if master.healthy {
                if master.limits.maxFrame < minFrame {
                    minFrame = master.limits.maxFrame
                }
                if master.limits.maxChunk < minChunk {
                    minChunk = master.limits.maxChunk
                }
                if master.limits.initialCredit < minInitialCredit {
                    minInitialCredit = master.limits.initialCredit
                }
            }
        }

        if minFrame == Int.max { minFrame = DEFAULT_MAX_FRAME }
        if minChunk == Int.max { minChunk = DEFAULT_MAX_CHUNK }
        if minInitialCredit == UInt64.max { minInitialCredit = DEFAULT_INITIAL_CREDIT }

        negotiatedLimits = Limits(
            maxFrame: minFrame,
            maxChunk: minChunk,
            initialCredit: minInitialCredit
        )
    }

    // MARK: - Helper Functions

    public func installedCartridges() -> [InstalledCartridgeRecord] {
        lock.lock()
        defer { lock.unlock() }
        return aggregateInstalledCartridges
    }

    static func parseRelayNotifyPayload(_ manifest: Data) throws -> RelayNotifyCapabilitiesPayload {
        let payload: RelayNotifyCapabilitiesPayload
        do {
            payload = try JSONDecoder().decode(RelayNotifyCapabilitiesPayload.self, from: manifest)
        } catch {
            throw RelaySwitchError.protocolError("RelayNotify payload must contain installed_cartridges: \(error)")
        }

        // An attached cartridge is admitted against its pools, which its
        // runtime statistics carry.
        for record in payload.installedCartridges where record.attachmentError == nil && record.runtimeStats == nil {
            throw RelaySwitchError.protocolError(
                "RelayNotify lists cartridge '\(record.id)' \(record.version) as attached without its mandatory runtime_stats")
        }

        // Every record is addressable: its channel is one the switch names a
        // cartridge by. A record of another channel is a broken host, named,
        // as the reference refuses it when it decodes the record.
        for record in payload.installedCartridges where CartridgeChannel.from(record.channel) == nil {
            throw RelaySwitchError.protocolError(
                "RelayNotify lists cartridge '\(record.id)' \(record.version) with the unknown channel '\(record.channel)'")
        }

        // If the host advertises any caps, CAP_IDENTITY must be among them —
        // that is the contract that makes end-to-end identity verification
        // meaningful. The cap-urn list is computed from cap_groups inside
        // every installed cartridge; a non-empty list must include identity.
        // The identity is a definition, recognised by equivalence: a wider
        // pattern the identity refines (`cap:?effect`) is not the identity.
        // A cap that is no cap URN is a broken host, named.
        let capUrns = payload.capUrns()
        if !capUrns.isEmpty {
            let identity = try CSCapUrn.fromString(CSCapIdentity)
            var hasIdentity = false
            for capStr in capUrns {
                let capUrn: CSCapUrn
                do {
                    capUrn = try CSCapUrn.fromString(capStr)
                } catch {
                    throw RelaySwitchError.protocolError("RelayNotify advertises '\(capStr)', which is no cap URN: \(error.localizedDescription)")
                }
                if capUrn.isEquivalent(identity) {
                    hasIdentity = true
                }
            }

            guard hasIdentity else {
                throw RelaySwitchError.protocolError("RelayNotify advertised caps but none is the identity cap (cap:effect=none)")
            }
        }

        return payload
    }
}
/// Kinds of attachment failure for a cartridge. Matches the Rust
/// `CartridgeAttachmentErrorKind` and the `CartridgeAttachmentErrorKind` enum
/// in `cartridge.proto`.
public enum CartridgeAttachmentErrorKind: String, Codable, Hashable, Sendable {
    case incompatible
    case manifestInvalid = "manifest_invalid"
    case handshakeFailed = "handshake_failed"
    case identityRejected = "identity_rejected"
    case entryPointMissing = "entry_point_missing"
    case quarantined
    /// The on-disk install context (slug folder, channel folder,
    /// name/version directory components) disagrees with what
    /// `cartridge.json` declares. The cartridge is structurally
    /// well-formed but cannot be trusted because its placement on
    /// disk does not match what it claims to be. Hosts grace-period
    /// the offending directory and then delete it; the record is
    /// surfaced so the operator sees what landed where before it
    /// disappears. Distinct from `quarantined` (host decided after a
    /// crash) and from `manifestInvalid` (cartridge.json itself is
    /// unreadable or schema-broken).
    /// Recovery is "reinstall".
    ///
    /// This was `badInstallation` and meant two unrelated things: this one,
    /// and "the registry does not list this version" — now `.notListed`. One
    /// kind covering two situations with different remedies cannot state
    /// either of them.
    case misplaced
    /// The cartridge's registry verified, and does not list this
    /// (channel, id, version): the artefact says it came from somewhere that
    /// has never heard of it. Distinct from `.registryUnverified`, where the
    /// registry's answer could not be obtained or could not be trusted —
    /// there we do not know, here we do. Recovery is "wait for the publish,
    /// or rebuild as a dev cartridge".
    case notListed = "not_listed"
    /// Operator explicitly disabled this cartridge through the host
    /// UI. The cartridge is on disk and would otherwise have
    /// attached cleanly; the host treats it as if the binary were
    /// yanked out of the system. Re-enabling is a UI-driven
    /// operator action. Enforced at the host level (macfloom's
    /// XPC service); the engine doesn't act on it differently from
    /// any other failed attachment, but preserves the kind so
    /// consumers can render the right reason and offer the right
    /// recovery action.
    case disabled
    /// The cartridge declares a non-null `registry_url` and that registry's
    /// verdict does not permit attaching (`RegistryVerdictState.permitsAttachment`),
    /// so its provenance claim is unconfirmed and it is held back.
    ///
    /// WHY it is unconfirmed belongs to the REGISTRY, not to the cartridge: a
    /// `RegistryVerdict` is one fact per registry URL, shared by every
    /// cartridge from it, and consumers join on `registry_url` to state it
    /// once. This kind deliberately carries no reason of its own — the kind it
    /// replaces did, called itself `registryUnreachable`, and so reported a
    /// signature this build could not read as a network outage with "check
    /// your connection" as the remedy.
    ///
    /// Network fetch is performed by the main app (which has outbound network
    /// entitlement) and pushed to the XPC service as a verdict map; the XPC
    /// service is sandboxed and cannot fetch registries directly.
    case registryUnverified = "registry_unverified"
    /// Nothing refuses it, and it has not greeted its host yet: it is being
    /// started for the first time, to say what it can do, and is held back until
    /// it has. It is decided then, by itself, and no other cartridge waits for it.
    case awaitsGreeting = "awaits_greeting"
    /// The cartridge was built against a different fabric registry
    /// manifest version than this host is pinned to. Both host and
    /// cartridge bake their fabric manifest version at build time from
    /// `MFR_FABRIC_MANIFEST_VERSION` (sourced from
    /// `fabric/manifest-version.txt`); the host refuses to load any
    /// cartridge whose baked version does not match its own. Recovery
    /// action is "rebuild the cartridge against the host's fabric
    /// manifest version" — there is no in-host fallback because URN
    /// resolution between mismatched versions is fundamentally unsafe
    /// (cap and media definitions may have changed shape across manifest
    /// versions).
    case fabricManifestVersionMismatch = "fabric_manifest_version_mismatch"
    /// Another artifact of this cartridge's full identity (registry,
    /// channel, id, version and directory SHA-256) is on the same host. A
    /// call is addressed to a cartridge by its identity, so two of one
    /// identity cannot be addressed apart, and the host attaches neither:
    /// each carries this error, naming the identity and where both are.
    /// Recovery is "remove one of them".
    case duplicate
}

/// Structured per-cartridge attachment failure. Mirrors the Rust
/// `CartridgeAttachmentError` struct wire-for-wire over RelayNotify JSON.
public struct CartridgeAttachmentError: Codable, Hashable, Sendable {
    public let kind: CartridgeAttachmentErrorKind
    public let message: String
    public let detectedAtUnixSeconds: Int64

    enum CodingKeys: String, CodingKey {
        case kind
        case message
        case detectedAtUnixSeconds = "detected_at_unix_seconds"
    }

    public init(kind: CartridgeAttachmentErrorKind, message: String, detectedAtUnixSeconds: Int64) {
        self.kind = kind
        self.message = message
        self.detectedAtUnixSeconds = detectedAtUnixSeconds
    }

    public static func now(kind: CartridgeAttachmentErrorKind, message: String) -> CartridgeAttachmentError {
        let seconds = Int64(Date().timeIntervalSince1970)
        return CartridgeAttachmentError(kind: kind, message: message, detectedAtUnixSeconds: seconds)
    }
}

/// Live runtime statistics for an attached cartridge. Mirrors
/// `capdag::CartridgeRuntimeStats` wire-for-wire over RelayNotify JSON.
public struct CartridgeRuntimeStats: Codable, Hashable, Sendable {
    public let running: Bool
    /// The cartridge's full concurrency-pool state map (Pools.swift):
    /// declared/configured/available/active/queued per pool — singleton
    /// pools keyed by cap URN, declared shared pools, and `all`. This IS
    /// the capacity surface; there is no scalar.
    public let pools: PoolStates
    public let pid: UInt32?
    public let activeRequestCount: UInt64
    public let peerRequestCount: UInt64
    public let memoryFootprintMb: UInt64
    public let memoryRssMb: UInt64
    public let lastHeartbeatUnixSeconds: Int64?
    public let restartCount: UInt64
    /// Cumulative protocol drop count self-reported by the cartridge as
    /// `drops_total` in heartbeat response meta (writer-gate post-terminal
    /// drops, closed-channel sends, …). `nil` until the first heartbeat
    /// round-trip carries the counter — absent means "no reading yet",
    /// never a fabricated zero. Omitted from the wire when nil, mirroring
    /// Rust's `skip_serializing_if`.
    public let protocolDropsTotal: UInt64?

    enum CodingKeys: String, CodingKey {
        case running
        case pools
        case pid
        case activeRequestCount = "active_request_count"
        case peerRequestCount = "peer_request_count"
        case memoryFootprintMb = "memory_footprint_mb"
        case memoryRssMb = "memory_rss_mb"
        case lastHeartbeatUnixSeconds = "last_heartbeat_unix_seconds"
        case restartCount = "restart_count"
        case protocolDropsTotal = "protocol_drops_total"
    }

    public init(
        running: Bool,
        pools: PoolStates,
        pid: UInt32? = nil,
        activeRequestCount: UInt64,
        peerRequestCount: UInt64,
        memoryFootprintMb: UInt64,
        memoryRssMb: UInt64,
        lastHeartbeatUnixSeconds: Int64? = nil,
        restartCount: UInt64,
        protocolDropsTotal: UInt64? = nil
    ) {
        self.running = running
        self.pools = pools
        self.pid = pid
        self.activeRequestCount = activeRequestCount
        self.peerRequestCount = peerRequestCount
        self.memoryFootprintMb = memoryFootprintMb
        self.memoryRssMb = memoryRssMb
        self.lastHeartbeatUnixSeconds = lastHeartbeatUnixSeconds
        self.restartCount = restartCount
        self.protocolDropsTotal = protocolDropsTotal
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.running = try c.decode(Bool.self, forKey: .running)
        self.pools = try c.decode(PoolStates.self, forKey: .pools)
        self.pid = try c.decodeIfPresent(UInt32.self, forKey: .pid)
        self.activeRequestCount = try c.decode(UInt64.self, forKey: .activeRequestCount)
        self.peerRequestCount = try c.decode(UInt64.self, forKey: .peerRequestCount)
        self.memoryFootprintMb = try c.decode(UInt64.self, forKey: .memoryFootprintMb)
        self.memoryRssMb = try c.decode(UInt64.self, forKey: .memoryRssMb)
        self.lastHeartbeatUnixSeconds = try c.decodeIfPresent(Int64.self, forKey: .lastHeartbeatUnixSeconds)
        self.restartCount = try c.decode(UInt64.self, forKey: .restartCount)
        self.protocolDropsTotal = try c.decodeIfPresent(UInt64.self, forKey: .protocolDropsTotal)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(running, forKey: .running)
        try c.encode(pools, forKey: .pools)
        try c.encodeIfPresent(pid, forKey: .pid)
        try c.encode(activeRequestCount, forKey: .activeRequestCount)
        try c.encode(peerRequestCount, forKey: .peerRequestCount)
        try c.encode(memoryFootprintMb, forKey: .memoryFootprintMb)
        try c.encode(memoryRssMb, forKey: .memoryRssMb)
        try c.encodeIfPresent(lastHeartbeatUnixSeconds, forKey: .lastHeartbeatUnixSeconds)
        try c.encode(restartCount, forKey: .restartCount)
        try c.encodeIfPresent(protocolDropsTotal, forKey: .protocolDropsTotal)
    }
}

/// Order/Hash-theoretic note: this struct conforms to `Codable` and
/// `Sendable` but NOT to `Equatable` or `Hashable`. The reason: the
/// `capGroups` field carries `CapDefinition`s whose `urn` strings
/// represent Cap URNs — a 3-dimensional product `(in, out, y)` with
/// mixed variance (input contravariant, output covariant, y-tags
/// refinement). Cap URNs are intentionally NOT one-dimensional and
/// have no canonical structural equality or hash beyond exact byte
/// identity of the canonical form (which would conflate equivalent
/// URNs that differ only in tag order). See `capdag/docs/02-formal-foundations.md`
/// §18.5 — "treating Cap URNs as one-dimensional" is a documented
/// failure mode.
///
/// Code that needs to dedupe installs uses the identity tuple
/// `(registryURL, channel, id, version, sha256)` directly — five
/// flat strings/enums that DO have an unambiguous total order and
/// hash. See `RelaySwitch.identityKey(_:)` for the convention.
public struct InstalledCartridgeRecord: Codable, Sendable {
    /// Verbatim URL of the registry the cartridge was published from.
    /// `nil` ⇔ dev install (built locally without a registry URL).
    /// Compared byte-wise; never normalized. `(registryURL, channel,
    /// id, version)` is the install's full identity — installs of
    /// the same id from different registries × channels are
    /// independent records. Required-but-nullable on the wire:
    /// missing field is a parse error so an old-schema payload
    /// never silently passes; null means dev.
    public let registryURL: String?
    public let id: String
    public let channel: String
    public let version: String
    public let sha256: String
    /// Cap groups exactly as the cartridge declared them in its
    /// manifest. Each group bundles caps with the `adapter_urns` it
    /// volunteers to inspect. The flat cap snapshot is computed from these
    /// groups, not stored alongside them on the wire. Calls are routed by
    /// them, so a record with an `attachmentError` carries none.
    public let capGroups: [CapGroup]
    /// Why the host does not attach the cartridge; absent when it is attached.
    /// The kind `registryUnverified` says that it is held back for want of its
    /// registry's answer; every other kind is a refusal.
    public let attachmentError: CartridgeAttachmentError?
    /// The caps, as URNs, that the host knows of a cartridge it does not
    /// attach. Nothing is routed by them: they name the cartridge that would
    /// have served. An attached record carries none.
    public let declaredCaps: [String]
    /// Live runtime statistics from the host that owns this cartridge.
    /// `nil` only when attachment failed before a runtime could be established.
    /// In-process hosts publish unlimited capacity explicitly.
    public let runtimeStats: CartridgeRuntimeStats?

    enum CodingKeys: String, CodingKey {
        case registryURL = "registry_url"
        case id
        case channel
        case version
        case sha256
        case capGroups = "cap_groups"
        case attachmentError = "attachment_error"
        case declaredCaps = "declared_caps"
        case runtimeStats = "runtime_stats"
    }

    /// A field this record does not have, which a reader refuses by name.
    private enum RemovedKeys: String, CodingKey {
        case lifecycle
    }

    /// An attached cartridge, with the caps calls are routed to it by.
    public init(
        registryURL: String?,
        id: String,
        channel: String,
        version: String,
        sha256: String,
        capGroups: [CapGroup],
        runtimeStats: CartridgeRuntimeStats?
    ) {
        self.registryURL = registryURL
        self.id = id
        self.channel = channel
        self.version = version
        self.sha256 = sha256
        self.capGroups = capGroups
        self.attachmentError = nil
        self.declaredCaps = []
        self.runtimeStats = runtimeStats
    }

    /// A cartridge the host refuses or holds back, with why.
    public init(
        registryURL: String?,
        id: String,
        channel: String,
        version: String,
        sha256: String,
        attachmentError: CartridgeAttachmentError,
        declaredCaps: [String],
        runtimeStats: CartridgeRuntimeStats?
    ) {
        self.registryURL = registryURL
        self.id = id
        self.channel = channel
        self.version = version
        self.sha256 = sha256
        self.capGroups = []
        self.attachmentError = attachmentError
        self.declaredCaps = declaredCaps
        self.runtimeStats = runtimeStats
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // `registry_url` is required-but-nullable on the wire. The
        // key MUST be present; the value MAY be null. `decodeNil`
        // plus `contains` distinguishes "key absent" (parse error)
        // from "key present with null value" (dev install).
        guard c.contains(.registryURL) else {
            throw DecodingError.keyNotFound(
                CodingKeys.registryURL,
                DecodingError.Context(
                    codingPath: c.codingPath,
                    debugDescription:
                        "InstalledCartridgeRecord is missing required `registry_url` field. "
                        + "It must be present, with value null for dev installs or a URL "
                        + "string for registry installs."
                )
            )
        }
        self.registryURL = try c.decode(String?.self, forKey: .registryURL)
        self.id = try c.decode(String.self, forKey: .id)
        self.channel = try c.decode(String.self, forKey: .channel)
        self.version = try c.decode(String.self, forKey: .version)
        self.sha256 = try c.decode(String.self, forKey: .sha256)
        self.capGroups = try c.decodeIfPresent([CapGroup].self, forKey: .capGroups) ?? []
        self.attachmentError = try c.decodeIfPresent(CartridgeAttachmentError.self, forKey: .attachmentError)
        self.runtimeStats = try c.decodeIfPresent(CartridgeRuntimeStats.self, forKey: .runtimeStats)
        self.declaredCaps = try c.decodeIfPresent([String].self, forKey: .declaredCaps) ?? []
        func refuse(_ key: CodingKey, _ why: String) -> DecodingError {
            .dataCorrupted(DecodingError.Context(
                codingPath: c.codingPath + [key],
                debugDescription: "the record of cartridge '\(id)' \(version) \(why)"))
        }
        // A record says one thing: attached with its caps, or not attached
        // with why. One that says both, an empty list too, or a phase, is no
        // standing.
        if try decoder.container(keyedBy: RemovedKeys.self).contains(.lifecycle) {
            throw refuse(RemovedKeys.lifecycle, "carries `lifecycle`: a host announces only what it has decided")
        }
        if attachmentError != nil && c.contains(.capGroups) {
            throw refuse(CodingKeys.capGroups, "carries both `attachment_error` and `cap_groups`: it is either attached or not")
        }
        if attachmentError == nil && c.contains(.declaredCaps) {
            throw refuse(CodingKeys.declaredCaps, "carries `declared_caps` without an `attachment_error`: an attached cartridge's caps are its `cap_groups`")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        // Always emit `registry_url` — even for dev installs it
        // serializes as explicit null. `encodeIfPresent` would elide
        // the key for nil, which the decoder explicitly rejects.
        try c.encode(registryURL, forKey: .registryURL)
        try c.encode(id, forKey: .id)
        try c.encode(channel, forKey: .channel)
        try c.encode(version, forKey: .version)
        try c.encode(sha256, forKey: .sha256)
        if !capGroups.isEmpty {
            try c.encode(capGroups, forKey: .capGroups)
        }
        try c.encodeIfPresent(attachmentError, forKey: .attachmentError)
        if !declaredCaps.isEmpty {
            try c.encode(declaredCaps, forKey: .declaredCaps)
        }
        try c.encodeIfPresent(runtimeStats, forKey: .runtimeStats)
    }

    /// Flat cap-URN view across this cartridge's groups, deduplicated
    /// while preserving the order in which urns first appear. Computed
    /// — never stored on the wire.
    public func capUrns() -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for group in capGroups {
            for cap in group.caps {
                if seen.insert(cap.urn).inserted {
                    out.append(cap.urn)
                }
            }
        }
        return out
    }
}
