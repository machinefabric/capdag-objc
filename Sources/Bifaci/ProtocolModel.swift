import Foundation
import CapDAGFormal
import LungoKit

// =============================================================================
// The decisions of the wire protocol's state machines — flow control, the
// order of a flow's frames, a request's lifecycle, admission through
// concurrency pools — are code generated from the proved model in ../../formal
// (CapDAG/Bifaci). This file is where this package's own types meet the
// model's; everything else here keeps what the model has no use for: the keyed
// containers, the waiting and waking, the I/O.
// =============================================================================

/// The model's answer, or a trap: a call into the generated program fails only
/// when its runtime does, never on a value this package built.
private func decided<T>(_ ask: () throws -> T) -> T {
    do {
        return try ask()
    } catch {
        fatalError("bifaci: the model could not decide: \(error)")
    }
}

/// A number out of the model that was put in as a `UInt64`, or counts
/// something this process holds in memory.
private func count(_ n: LungoNat) -> UInt64 {
    guard let value = n.uint64 else {
        fatalError("bifaci: the model's count \(n) does not fit a UInt64")
    }
    return value
}

extension FrameType {
    /// The model's frame type for this one; `init(model:)` is its exact
    /// inverse.
    fileprivate var model: CapDAGFormal.FrameType {
        switch self {
        case .hello: return .hello
        case .req: return .req
        case .chunk: return .chunk
        case .end: return .fin
        case .log: return .log
        case .err: return .err
        case .heartbeat: return .heartbeat
        case .streamStart: return .streamStart
        case .streamEnd: return .streamEnd
        case .relayNotify: return .relayNotify
        case .relayState: return .relayState
        case .cancel: return .cancel
        case .credit: return .credit
        case .closeStream: return .closeStream
        case .policy: return .policy
        }
    }

    /// Whether frames of this type are part of a request's flow: numbered in
    /// order, reordered at a relay boundary, and gated behind the flow's end.
    /// HELLO, HEARTBEAT, the relay frames, CANCEL, CREDIT and CLOSE_STREAM are
    /// not — CREDIT in particular must never wait behind a gap in the flow it
    /// is unblocking. The model's decision.
    public var isFlow: Bool { ProtocolModel.facts[self]!.flow }

    /// Whether a frame of this type ends its flow: END or ERR. The model's
    /// decision.
    public var isTerminal: Bool { ProtocolModel.facts[self]!.terminal }

    /// The frame type the model names.
    fileprivate init(model: CapDAGFormal.FrameType) {
        switch model {
        case .hello: self = .hello
        case .req: self = .req
        case .chunk: self = .chunk
        case .fin: self = .end
        case .log: self = .log
        case .err: self = .err
        case .heartbeat: self = .heartbeat
        case .streamStart: self = .streamStart
        case .streamEnd: self = .streamEnd
        case .relayNotify: self = .relayNotify
        case .relayState: self = .relayState
        case .cancel: self = .cancel
        case .credit: self = .credit
        case .closeStream: self = .closeStream
        case .policy: self = .policy
        }
    }

    /// The frame type a wire number names, by the model's `FrameType.ofCode`;
    /// nil for a number that names none.
    public static func fromCode(_ code: UInt64) -> FrameType? {
        decided { try CapDAGFormal.ofCode(LungoNat(code)) }.map(FrameType.init(model:))
    }

    /// This frame type's wire number, by the model's `FrameType.code`.
    public var code: UInt64 { ProtocolModel.facts[self]!.code }
}

/// The order of one call's frames as a receiver takes them in, checked frame
/// by frame with the proved model (`formal/CapDAG/Bifaci/Request.lean`,
/// `Emission.step`; stepping is `check`, `step_is_check`): a stream started
/// twice, a chunk or an end for a stream that is not open, a `chunk_index`
/// other than the number of chunks received on its stream, a `chunk_count`
/// that differs from it, END with a stream open, and any frame after END or
/// ERR are each refused, naming what is wrong. Frames that are not of the
/// flow (`FrameType.isFlow`) are not passed to the model. Mirrors the Rust
/// reference's `ReceivedFlow`.
struct ReceivedFlow {
    private var state = ProtocolModel.emissionStart()

    /// Take in the next frame of the call: nil when it is in order, otherwise
    /// what is wrong. On a violation the flow is broken, and the state is
    /// left where the last frame in order put it.
    mutating func receive(_ frame: Frame) -> String? {
        guard frame.frameType.isFlow else { return nil }
        let emitted: ProtocolModel.Emitted
        switch frame.frameType {
        case .streamStart, .chunk, .streamEnd:
            guard let stream = frame.streamId else {
                return "\(frame.frameType) frame names no stream"
            }
            switch frame.frameType {
            case .streamStart:
                emitted = .streamStart(stream: stream)
            case .chunk:
                guard let index = frame.chunkIndex else {
                    return "chunk on stream \(stream) carries no chunk_index"
                }
                emitted = ProtocolModel.emittedChunk(stream: stream, index: index)
            default:
                emitted = ProtocolModel.emittedStreamEnd(stream: stream, count: frame.chunkCount)
            }
        case .end:
            emitted = .fin
        case .err:
            emitted = .err
        default:
            emitted = .other
        }
        switch ProtocolModel.step(state, emitted) {
        case .ok(let next):
            state = next
            return nil
        case .error(let violation):
            return Self.describe(violation)
        }
    }

    private static func describe(_ violation: ProtocolModel.Violation) -> String {
        switch violation {
        case .afterEnd:
            return "a frame after the call's END or ERR"
        case .streamRestarted(let stream):
            return "stream \(stream) started twice"
        case .streamNotOpen(let stream):
            return "a chunk or end for stream \(stream), which is not open"
        case .chunkOutOfPlace(let stream, let expected, let got):
            return "chunk out of place on stream \(stream): expected \(expected), got \(got)"
        case .chunkCountWrong(let stream, let sent, let said):
            return "chunk count wrong on stream \(stream): sent \(sent), said \(said)"
        case .endWithOpenStream(let stream):
            return "END with stream \(stream) still open"
        }
    }
}

/// The proved model's decisions, in this package's own types.
enum ProtocolModel {
    typealias Gate = CapDAGFormal.Gate
    typealias Window = CapDAGFormal.Window
    typealias Reorder = CapDAGFormal.Reorder
    typealias Pools = CapDAGFormal.State
    typealias Emitted = CapDAGFormal.Emitted
    typealias Violation = CapDAGFormal.Violation

    // MARK: Frame types

    /// What the model says of each frame type, asked once: it is asked of
    /// every frame that moves.
    fileprivate static let facts: [FrameType: (flow: Bool, terminal: Bool, code: UInt64)] = {
        var facts: [FrameType: (flow: Bool, terminal: Bool, code: UInt64)] = [:]
        for frameType in FrameType.all {
            facts[frameType] = (
                flow: decided { try CapDAGFormal.isFlow(frameType.model) },
                terminal: decided { try CapDAGFormal.isTerminal(frameType.model) },
                code: count(decided { try CapDAGFormal.code(frameType.model) })
            )
        }
        return facts
    }()

    // MARK: Credit

    /// The window two ends start every stream with: the smaller proposal; nil
    /// when it would be zero.
    static func negotiate(ours: UInt64, theirs: UInt64) -> UInt64? {
        decided { try CapDAGFormal.negotiate(LungoNat(ours), LungoNat(theirs)) }.map(count)
    }

    static func gateOpened(_ window: UInt64) -> Gate {
        decided { try CapDAGFormal.gateOpened(LungoNat(window)) }
    }

    enum Acquired {
        case acquired(Gate)
        case wait
        case closed(reason: String)
    }

    static func acquire(_ gate: Gate, _ n: UInt64) -> Acquired {
        switch decided({ try CapDAGFormal.acquire(gate, LungoNat(n)) }) {
        case .acquired(let gate): return .acquired(gate)
        case .wait: return .wait
        case .closed(let reason): return .closed(reason: reason)
        }
    }

    static func grant(_ gate: Gate, _ n: UInt64) -> Gate {
        decided { try CapDAGFormal.grant(gate, LungoNat(n)) }
    }

    static func close(_ gate: Gate, reason: String) -> Gate {
        decided { try CapDAGFormal.close(gate, reason) }
    }

    /// A gate's available credit. It may have been granted past a `UInt64`:
    /// the largest `UInt64` then.
    static func available(_ gate: Gate) -> UInt64 {
        gate.available.uint64 ?? UInt64.max
    }

    /// Which of a request's streams a grant is for: the one it names, or —
    /// naming none — the only one there is. The outer nil: none.
    static func grantTarget(streams: [String?], named: String?) -> String?? {
        decided { try CapDAGFormal.grantTarget(streams, named) }
    }

    static func windowOpened(_ window: UInt64) -> Window {
        decided { try CapDAGFormal.windowOpened(LungoNat(window)) }
    }

    /// The window after one more chunk arrived; nil when the chunk is beyond
    /// what was granted.
    static func arrive(_ window: Window) -> Window? {
        switch decided({ try CapDAGFormal.windowArrive(window) }) {
        case .accepted(let window): return window
        case .violation: return nil
        }
    }

    private static func granted(_ step: CapDAGFormal.Granted) -> (Window, UInt64) {
        (step.window, count(step.grant))
    }

    static func consume(_ window: Window) -> (Window, UInt64) {
        granted(decided { try CapDAGFormal.consume(window) })
    }

    static func flush(_ window: Window) -> (Window, UInt64) {
        granted(decided { try CapDAGFormal.flush(window) })
    }

    static func continued(_ window: Window) -> (Window, UInt64) {
        granted(decided { try CapDAGFormal.continued(window) })
    }

    static func remaining(_ window: Window) -> UInt64 {
        window.remaining.uint64 ?? UInt64.max
    }

    static func pending(_ window: Window) -> UInt64 {
        count(window.pending)
    }

    // MARK: Flow order

    static func reorderStart() -> Reorder {
        decided { try CapDAGFormal.reorderStart() }
    }

    static func expected(_ order: Reorder) -> UInt64 {
        count(order.expected)
    }

    enum Arrived {
        /// In order: these numbers are handed on, in this order.
        case deliver(Reorder, seqs: [UInt64])
        case hold(Reorder)
        case stale
        case duplicate
        case overflow
        /// The flow waited for this number past the deadline: it is over.
        case expired(missing: UInt64)
    }

    /// How long a flow waits for a missing frame while frames behind it are
    /// held, in milliseconds (`gapDeadline`).
    static func gapDeadlineMillis() -> UInt64 {
        count(decided { try CapDAGFormal.gapDeadline() })
    }

    /// `now` is milliseconds on the buffer's clock.
    static func accept(_ order: Reorder, seq: UInt64, limit: Int, now: UInt64) -> Arrived {
        switch decided({ try CapDAGFormal.accept(order, LungoNat(seq), LungoNat(UInt64(limit)), LungoNat(now)) }) {
        case .deliver(let flow, let seqs): return .deliver(flow, seqs: seqs.map(count))
        case .hold(let flow): return .hold(flow)
        case .stale: return .stale
        case .duplicate: return .duplicate
        case .overflow: return .overflow
        case .expired(let missing): return .expired(missing: count(missing))
        }
    }

    /// When the flow's wait for its missing frame runs out, in milliseconds on
    /// the buffer's clock; nil when it holds nothing.
    static func due(_ order: Reorder) -> UInt64? {
        decided { try CapDAGFormal.due(order) }.map(count)
    }

    /// The number the flow has waited for past the deadline at `now`, if any.
    static func overdue(_ order: Reorder, now: UInt64) -> UInt64? {
        decided { try CapDAGFormal.overdue(order, LungoNat(now)) }.map(count)
    }

    /// The first thing wrong with a flow's frames, in order; nil when they
    /// are in order.
    static func check(_ frames: [Emitted]) -> Violation? {
        decided { try CapDAGFormal.check(frames) }
    }

    static func emittedChunk(stream: String, index: UInt64) -> Emitted {
        .chunk(stream: stream, index: LungoNat(index))
    }

    static func emittedStreamEnd(stream: String, count: UInt64?) -> Emitted {
        .streamEnd(stream: stream, count: count.map { LungoNat($0) })
    }

    static func emissionStart() -> CapDAGFormal.Emission {
        decided { try CapDAGFormal.emissionStart() }
    }

    static func step(_ emission: CapDAGFormal.Emission, _ frame: Emitted) -> LungoExcept<Violation, CapDAGFormal.Emission> {
        decided { try CapDAGFormal.step(emission, frame) }
    }

    // MARK: Request lifecycle

    enum Writing {
        /// The frame is written; `ends`: writing it ends its flow.
        case send(ends: Bool)
        /// The flow is over: the frame is a benign straggler.
        case suppress
    }

    static func write(over: Bool, _ frameType: FrameType) -> Writing {
        switch decided({ try CapDAGFormal.write(over, frameType.model) }) {
        case .send(let ends): return .send(ends: ends)
        case .suppress: return .suppress
        }
    }

    static func terminalKind(of frameType: FrameType) -> TerminalKind? {
        switch decided({ try CapDAGFormal.terminalOf(frameType.model) }) {
        case .none: return nil
        case .some(.finished): return .end
        case .some(.failed): return .err
        case .some(.cancelled): return .cancelled
        case .some(.masterDied): return .masterDied
        }
    }

    static func disposition(live: Bool, endedLately: Bool) -> Disposition {
        switch decided({ try CapDAGFormal.dispose(live, endedLately) }) {
        case .route: return .route
        case .straggler: return .straggler
        case .noRoute: return .noRoute
        }
    }

    static func phase(after phase: RequestPhase, frame frameType: FrameType) -> RequestPhase {
        let before: CapDAGFormal.Phase = phase == .streaming ? .streaming : .created
        switch decided({ try CapDAGFormal.after(before, frameType.model) }) {
        case .created: return .created
        case .streaming: return .streaming
        }
    }

    /// A stream's credit ledger after a frame: one less for a chunk, more by
    /// a grant, and by nothing else.
    static func ledger(remaining: Int64, frame frameType: FrameType, granted: UInt64) -> Int64 {
        let after = decided {
            try CapDAGFormal.ledger(LungoInt(remaining), frameType.model, LungoNat(granted))
        }
        guard let value = after.int64 else {
            fatalError("bifaci: stream credit ledger \(after) does not fit an Int64")
        }
        return value
    }

    // MARK: Pools

    static func effective(configured: UInt64, available: UInt64?) -> UInt64 {
        count(decided {
            try CapDAGFormal.effective(LungoNat(configured), available.map { LungoNat($0) })
        })
    }

    static func advertised(running: Bool, pool: String, configured: UInt64, available: UInt64?) -> UInt64 {
        count(decided {
            try CapDAGFormal.advertised(
                running, pool, LungoNat(configured), available.map { LungoNat($0) })
        })
    }

    /// A cap's chain: its own pool, the shared pools it is a member of (in the
    /// order given), then `all`.
    static func chain(cap: String, shared: [(String, [String])]) -> [String] {
        decided { try CapDAGFormal.chain(cap, shared) }
    }

    static func poolsEmpty() -> Pools {
        decided { try CapDAGFormal.empty() }
    }

    static func setCapacity(_ pools: Pools, _ name: String, _ capacity: UInt64) -> Pools {
        decided { try CapDAGFormal.setCapacity(pools, name, LungoNat(capacity)) }
    }

    enum Arrival {
        case admitted(Pools)
        case queued(Pools, ticket: UInt64, position: Int)
        case unknownPool(String)
    }

    private static func arrival(_ arrival: CapDAGFormal.PoolsArrival) -> Arrival {
        switch arrival {
        case .admitted(let state): return .admitted(state)
        case .queued(let state, let ticket, let position):
            return .queued(state, ticket: count(ticket), position: Int(count(position)))
        case .unknownPool(let name): return .unknownPool(name)
        }
    }

    /// A request arrives: admitted at once when its whole chain has room and
    /// nobody in line could go instead, and in line otherwise.
    static func arrive(_ pools: Pools, chain: [String]) -> Arrival {
        arrival(decided { try CapDAGFormal.stateArrive(pools, chain) })
    }

    /// A request arrives and waits its turn, whatever room there is.
    static func join(_ pools: Pools, chain: [String]) -> Arrival {
        arrival(decided { try CapDAGFormal.join(pools, chain) })
    }

    /// Admit this ticket, if it is the one that is next.
    static func admit(_ pools: Pools, ticket: UInt64) -> Pools? {
        decided { try CapDAGFormal.admit(pools, LungoNat(ticket)) }
    }

    /// Admit whoever is next, if anyone can be: its ticket, and the pools
    /// after.
    static func admitNext(_ pools: Pools) -> (ticket: UInt64, pools: Pools)? {
        decided { try CapDAGFormal.admitNext(pools) }.map { (ticket: count($0.0.ticket), pools: $0.1) }
    }

    static func leave(_ pools: Pools, ticket: UInt64) -> Pools {
        decided { try CapDAGFormal.leave(pools, LungoNat(ticket)) }
    }

    static func release(_ pools: Pools, chain: [String]) -> Pools {
        decided { try CapDAGFormal.release(pools, chain) }
    }

    static func heldBack(_ pools: Pools, _ name: String) -> UInt64 {
        count(decided { try CapDAGFormal.heldBack(pools, name) })
    }

    /// Each pool and how many requests hold a slot in it, in the pools' order.
    static func active(_ pools: Pools) -> [(name: String, active: UInt64)] {
        pools.pools.map { (name: $0.name, active: count($0.active)) }
    }

    /// The tickets in line, in order of arrival.
    static func waiting(_ pools: Pools) -> [UInt64] {
        pools.queue.map { count($0.ticket) }
    }

    enum Patience {
        case unbounded
        case atMost(milliseconds: UInt64)
        case exhausted
    }

    /// How much longer a request may wait, given how long its cartridge has
    /// been unavailable (nil: it is available) and how long an outage is
    /// waited out — both in milliseconds.
    static func patience(unavailableFor: UInt64?, grace: UInt64) -> Patience {
        switch decided({
            try CapDAGFormal.patience(unavailableFor.map { LungoNat($0) }, LungoNat(grace))
        }) {
        case .unbounded: return .unbounded
        case .atMost(let remaining): return .atMost(milliseconds: count(remaining))
        case .exhausted: return .exhausted
        }
    }

    // MARK: Peer holds

    typealias HoldBound = CapDAGFormal.Bound
    typealias HoldState = CapDAGFormal.Held
    typealias Bringing = CapDAGFormal.Bringing

    static func holdBound(frames: UInt64, bytes: UInt64) -> HoldBound {
        HoldBound(frames: LungoNat(frames), bytes: LungoNat(bytes))
    }

    /// Whether a peer request no master serves is held.
    static func holds(canProvide: Bool, replayed: Bool) -> Bool {
        switch decided({ try CapDAGFormal.whenUnrouted(canProvide, replayed) }) {
        case .hold: return true
        case .refuse: return false
        }
    }

    /// A hold before its REQ is kept.
    static func holdInitial() -> HoldState {
        decided { try CapDAGFormal.initial() }
    }

    enum HoldArrived {
        /// Kept: this is the hold now.
        case keep(HoldState)
        /// Keeping it would take the hold past its bound: the request ends.
        case overflow
        /// The caller cancelled the request: it ends, and nothing is replayed.
        case cancel
    }

    /// A frame of `size` payload bytes arriving for a held request.
    static func holdArrive(_ bound: HoldBound, _ held: HoldState, _ frameType: FrameType, size: UInt64) -> HoldArrived {
        switch decided({ try CapDAGFormal.holdArrive(bound, held, frameType.model, LungoNat(size)) }) {
        case .keep(let held): return .keep(held)
        case .overflow: return .overflow
        case .cancel: return .cancel
        }
    }

    /// Whether a held request is replayed when bringing its provider ended
    /// so; it fails otherwise.
    static func replays(_ bringing: Bringing) -> Bool {
        switch decided({ try CapDAGFormal.fateOf(bringing) }) {
        case .replay: return true
        case .fail: return false
        }
    }
}

/// Which installed version of a registry cartridge a host takes, by the model's
/// `CapDAG.Registry.Held`.
enum InstalledVersionModel {
    /// The place of the version a host reading fabric manifest `pin` takes among
    /// versions given newest first, each by the manifest it was built for, nil
    /// for one whose record cannot be read; nil when there is none.
    static func taken(_ builtFor: [UInt32?], pin: UInt32) -> Int? {
        let versions = builtFor.map { manifest -> CapDAGFormal.InstalledVersion in
            guard let manifest else { return .unreadable }
            return .builtFor(manifest: LungoNat(UInt64(manifest)))
        }
        switch decided({ try CapDAGFormal.takeVersion(versions, LungoNat(UInt64(pin))) }) {
        case .runs(let at), .unreadable(let at), .otherManifest(let at):
            return Int(count(at))
        case .nothing:
            return nil
        }
    }
}

/// What a switch makes of what one host announces, by the model's
/// `CapDAG.Bifaci.Announce`: which of its cartridges calls go to, whether the
/// host answers, and which cartridge to ask next. A cartridge is named by its
/// `CartridgeAddress` in its text.
struct HostView {
    private var view = decided { try CapDAGFormal.hostOpened() }

    private mutating func take(_ step: CapDAGFormal.HostStep) -> String? {
        view = step.view
        return step.ask
    }

    /// The host announced: it attaches these, in its order, and no other. The
    /// cartridge to ask now, if there is one.
    mutating func announced(_ attached: [String]) -> String? {
        take(decided { try CapDAGFormal.hostAnnounced(view, attached) })
    }

    /// The host announced something that cannot be read.
    mutating func malformed() {
        view = decided { try CapDAGFormal.hostMalformed(view) }
    }

    /// What came of the question put to `cartridge`; the one to ask now.
    mutating func answered(_ cartridge: String, _ answered: Bool) -> String? {
        take(decided { try CapDAGFormal.hostAnswered(view, cartridge, answered) })
    }

    /// Time passed without an answer; the one to ask now.
    mutating func tick() -> String? {
        take(decided { try CapDAGFormal.hostTick(view) })
    }

    /// Whether calls go to the host.
    var isReady: Bool { decided { try CapDAGFormal.hostReady(view) } }

    /// Whether time counts for it: the clock to the next question runs.
    var isTimed: Bool { decided { try CapDAGFormal.hostTimed(view) } }

    /// Whether every attached cartridge was asked and none answered.
    var isSilent: Bool { decided { try CapDAGFormal.hostSilent(view) } }

    /// The cartridges calls go to.
    var routes: [String] { decided { try CapDAGFormal.hostRoutes(view) } }

    /// Whether an answer of `cartridge` still counts.
    func waitsFor(_ cartridge: String) -> Bool {
        view.asked.contains { $0.cartridge == cartridge && $0.opened }
    }

    /// Whether an error with this code is a host's answer: its refusal of the
    /// one cartridge asked.
    static func proves(_ code: String) -> Bool { decided { try CapDAGFormal.provesHost(code) } }
}

/// Where an installed cartridge stands with its host, by the model's
/// `CapDAG.Registry.Standing`.
enum StandingModel {
    typealias Facts = CapDAGFormal.CartridgeFacts
    typealias Standing = CapDAGFormal.Standing
    typealias Voucher = CapDAGFormal.CartridgeVoucher
    typealias Greeting = CapDAGFormal.CartridgeGreeting
    typealias Listing = CapDAGFormal.RegistryListing

    static func of(_ facts: CapDAGFormal.CartridgeFacts) -> CapDAGFormal.Standing {
        decided { try CapDAGFormal.standingOf(facts) }
    }

    /// Whether `former`, what stood of a cartridge, goes on standing beside what it
    /// would stand as `now`. `same`: that was of the same artifact. `callable`: it
    /// can still be called, for its process runs or its bytes are where they were.
    static func formerStays(
        _ former: CapDAGFormal.Standing?, same: Bool, callable: Bool, now: CapDAGFormal.Standing
    ) -> Bool {
        decided { try CapDAGFormal.formerStays(former, same, callable, now) }
    }

    /// What a registry's answer says of one version: whether it `lists` it, and
    /// whether it was given `since` the cartridge was installed.
    static func listing(lists: Bool, since: Bool) -> CapDAGFormal.RegistryAnswer {
        decided { try CapDAGFormal.listingOf(lists, since) }
    }

    /// What is held of a registry's word after a check of it.
    static func verdict(held: CapDAGFormal.RegistryListing?, _ answer: CapDAGFormal.RegistryAnswer) -> CapDAGFormal.RegistryListing? {
        decided { try CapDAGFormal.verdictAfter(held, answer) }
    }

    /// The places of the artifacts that share their full identity with another.
    static func twins(_ identities: [String]) -> [Int] {
        decided { try CapDAGFormal.twinsOf(identities) }.map { Int(count($0)) }
    }
}

/// One cartridge at its host — where it stands, whether its last start failed,
/// its process and the calls it serves — by the model's `CapDAG.Bifaci.Hosted`.
struct HostedCartridge {
    private(set) var state: CapDAGFormal.Hosted

    /// A cartridge the host has just taken up: attached, or refused.
    init(attached: Bool) {
        state = decided { try CapDAGFormal.hostedTaken(attached) }
    }

    /// One that came connected: attached, and its process runs.
    static func connected() -> HostedCartridge {
        var hosted = HostedCartridge(attached: true)
        hosted.state = CapDAGFormal.Hosted(place: .attached, failed: false, process: .running, serving: LungoNat(0))
        return hosted
    }

    /// One event; what the host does.
    mutating func on(_ event: CapDAGFormal.HostedEvent) -> CapDAGFormal.HostedAct {
        let turn = decided { try CapDAGFormal.hostedOn(state, event) }
        state = turn.next
        return turn.act
    }

    /// Its process started and is ready, and `kept` calls waited for it.
    mutating func started(kept: Int) -> CapDAGFormal.HostedAct { on(.started(kept: LungoNat(UInt64(kept)))) }

    var isRunning: Bool { if case .running = state.process { return true } else { return false } }
    var isStarting: Bool { if case .starting = state.process { return true } else { return false } }
    /// Whether it is announced as one that may be called: attached, and its last
    /// start did not fail.
    var isInUse: Bool { decided { try CapDAGFormal.inUse(state) } }
    var isAttached: Bool { if case .attached = state.place { return true } else { return false } }
    var isRetired: Bool { if case .retired = state.place { return true } else { return false } }
    /// The calls its running process serves.
    var serving: UInt64 { count(state.serving) }
}
