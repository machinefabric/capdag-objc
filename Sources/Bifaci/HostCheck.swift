//
//  HostCheck.swift
//  Bifaci
//
//  The identity check a relay switch makes of a host's cartridges, until it is
//  known whether the host is ready (`HostCheck`).
//  (matches Rust `host_check`, `relay_switch::Opening` and `FailedChecks`)
//

import Foundation

/// How long a host is asked one cartridge at a time, in seconds, from its first
/// check. Past it every attached cartridge not yet asked is asked at once, so
/// cartridges that say nothing cost their host this long and no longer, however
/// many there are. A cartridge that works is started and answers in far less, so
/// a host whose first one works starts no other for its check.
/// (matches Rust `HOST_PATIENCE`)
let HOST_PATIENCE: TimeInterval = 2.0

private func nanos(_ seconds: TimeInterval) -> UInt64 { UInt64(seconds * 1_000_000_000) }

/// What a switch does next about a host.
enum HostNext: Equatable {
    /// Check these cartridges, side by side.
    case check([CartridgeAddress])
    /// Wait for a frame, at most until then (monotonic nanoseconds,
    /// `DispatchTime.now().uptimeNanoseconds`).
    case wait(untilNanos: UInt64)
    case ready
    /// The host answered no check at all, with why for each.
    case unanswered(String)
}

/// A cartridge that did not pass its check, and why.
struct CheckFailure: Equatable {
    let cartridge: CartridgeAddress
    let why: String
}

/// The checks made of one host. The switch calls the identity cap of the host's
/// cartridges and compares the echoes. Which cartridge is checked next, and when
/// the host is ready, is the proved model's (`HostStep`); this keeps what that
/// is decided from: the checks made, what each came to, and the time. It sends
/// and reads nothing: a host being joined is checked on its connection, one
/// already joined through the switch's routing, and both say here which probe
/// was sent and which frame came. (matches Rust `HostCheck`)
struct HostCheck {
    struct Check {
        let cartridge: CartridgeAddress
        let key: RequestKey
        let askedNanos: UInt64
        var echo = IdentityEcho()
        var standing = HostStanding.asked
    }

    private let now: () -> UInt64
    var checks: [Check] = []
    private var reasons: [String] = []

    init(now: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
        self.now = now
    }

    /// What to do next, of a host that holds `cartridges` now. A record that
    /// cannot be addressed throws, naming it.
    func next(_ cartridges: [InstalledCartridgeRecord]) throws -> HostNext {
        let patienceEnds = checks.first.map { $0.askedNanos + nanos(HOST_PATIENCE) }
        let spent = patienceEnds.map { $0 <= now() } ?? false
        // Each cartridge the host lists, and then each checked that it no longer
        // lists: its check still ends, and still says of the host whether it
        // answers.
        let addresses = try cartridges.map { try CartridgeAddress.of($0) }
        var standings: [HostStanding] = zip(cartridges, addresses).map { record, address in
            if let check = checks.first(where: { $0.cartridge == address }) { return check.standing }
            return record.attachmentError == nil ? .unasked : .refused
        }
        standings += checks.filter { !addresses.contains($0.cartridge) }.map(\.standing)
        switch HostStep.next(spent: spent, standings) {
        case .ready: return .ready
        case .unanswered: return .unanswered(reasons.joined(separator: "; "))
        case .check(let places): return .check(places.map { addresses[$0] })
        case .wait:
            var limits = underWay.map { checks[$0].askedNanos + nanos(IDENTITY_PROBE_TIMEOUT) }
            if let patienceEnds, !spent { limits.append(patienceEnds) }
            guard let until = limits.min() else {
                preconditionFailure("BUG: a switch waits only for a check it made")
            }
            return .wait(untilNanos: until)
        }
    }

    /// `cartridge` is asked, by the request `key`.
    mutating func asked(_ cartridge: CartridgeAddress, key: RequestKey) {
        checks.append(Check(cartridge: cartridge, key: key, askedNanos: now()))
    }

    /// A frame came: the failure it says of the check it answers, if any. One
    /// that answers none under way says nothing.
    mutating func answered(_ frame: Frame) -> [CheckFailure] {
        guard let place = underWay.first(where: { checks[$0].key.rid == frame.id }) else { return [] }
        do {
            if try checks[place].echo.accept(frame) { checks[place].standing = .passed }
            return []
        } catch {
            checks[place].standing = .failed
            return [failed(place, "identity verification failed: \(error)")]
        }
    }

    /// End the checks nothing has answered in time.
    mutating func overdue() -> [CheckFailure] {
        let moment = now()
        var failures: [CheckFailure] = []
        for place in underWay where checks[place].askedNanos + nanos(IDENTITY_PROBE_TIMEOUT) <= moment {
            checks[place].standing = .silent
            failures.append(failed(place, "identity verification timed out after \(Int(IDENTITY_PROBE_TIMEOUT)) s"))
        }
        return failures
    }

    /// The requests of the checks nothing has answered yet.
    var unanswered: [RequestKey] { underWay.map { checks[$0].key } }

    private var underWay: [Int] { checks.indices.filter { checks[$0].standing == .asked } }

    private mutating func failed(_ place: Int, _ why: String) -> CheckFailure {
        reasons.append(why)
        return CheckFailure(cartridge: checks[place].cartridge, why: why)
    }
}

/// The cartridges of a master that did not pass the switch's identity check,
/// with why. Their host may go on listing one as attached — it can start a
/// cartridge that then answers no call — so each inventory the host sends is
/// read with these over it, for as long as it lists them.
struct FailedChecks {
    private var failed: [CartridgeAddress: CartridgeAttachmentError] = [:]

    mutating func add(_ cartridge: CartridgeAddress, why: String) {
        failed[cartridge] = .now(kind: .identityRejected, message: why)
    }

    /// Take the cartridges that did not pass, and answer `cartridges`, what
    /// their host holds, with them marked.
    mutating func take(
        _ failures: [CheckFailure], _ cartridges: [InstalledCartridgeRecord]
    ) throws -> [InstalledCartridgeRecord] {
        for failure in failures {
            // In the log; the inventory carries the same reason to who looks
            // at the cartridges.
            fputs("[RelaySwitch] cartridge \(failure.cartridge.id) did not pass its identity check and is not attached; its host goes on without it: \(failure.why)\n", stderr)
            add(failure.cartridge, why: failure.why)
        }
        return try marked(cartridges)
    }

    /// `cartridges` with those that failed marked: not attached, with no caps
    /// to route to. The host's own reason for one stands. One the host no
    /// longer lists is forgotten.
    mutating func marked(_ cartridges: [InstalledCartridgeRecord]) throws -> [InstalledCartridgeRecord] {
        guard !failed.isEmpty else { return cartridges }
        let addresses = try cartridges.map { try CartridgeAddress.of($0) }
        let listed = Set(addresses)
        failed = failed.filter { listed.contains($0.key) }
        return zip(cartridges, addresses).map { record, address in
            guard record.attachmentError == nil, let error = failed[address] else { return record }
            return InstalledCartridgeRecord(
                registryURL: record.registryURL,
                id: record.id,
                channel: record.channel,
                version: record.version,
                sha256: record.sha256,
                capGroups: [],
                attachmentError: error,
                runtimeStats: record.runtimeStats,
                lifecycle: record.lifecycle
            )
        }
    }
}

/// What a host has said of itself as its connection opens, and what the checks
/// made on that connection found.
final class HostOpening {
    private(set) var manifest: Data
    private(set) var limits: Limits
    private(set) var installedCartridges: [InstalledCartridgeRecord]
    private(set) var hostProtocolStats: HostProtocolStats?
    private(set) var failed = FailedChecks()

    init(_ notify: Frame) throws {
        manifest = try notify.relayNotifyManifest()
        limits = try notify.relayNotifyLimits()
        let payload = try RelaySwitch.parseRelayNotifyPayload(manifest)
        installedCartridges = payload.installedCartridges
        hostProtocolStats = payload.hostProtocolStats
    }

    var caps: [String] {
        RelayNotifyCapabilitiesPayload(installedCartridges: installedCartridges, hostProtocolStats: nil).capUrns()
    }

    /// Check the host's cartridges until it is known whether it is ready
    /// (`HostCheck`). An error says why it is not. Answers the checks made that
    /// nothing has answered yet.
    func checkHost(
        reader: FrameReader, writer: FrameWriter, seqAssigner: SeqAssigner, nextXid: () -> MessageId
    ) throws -> [RequestKey] {
        var check = HostCheck()
        while true {
            let until: UInt64
            switch try check.next(installedCartridges) {
            case .ready: return check.unanswered
            case .unanswered(let why): throw RelaySwitchError.protocolError(why)
            case .wait(let untilNanos): until = untilNanos
            case .check(let targets):
                for target in targets {
                    let key = RequestKey(xid: nextXid(), rid: MessageId.newUUID())
                    var probe = identityProbeFrames(rid: key.rid, xid: key.xid)
                    target.stamp(&probe[0])
                    for var frame in probe {
                        seqAssigner.assign(&frame)
                        try writer.write(frame)
                    }
                    seqAssigner.remove(FlowKey(rid: key.rid, xid: key.xid))
                    check.asked(target, key: key)
                }
                continue
            }
            var failures: [CheckFailure] = []
            if try reader.waitReadable(untilNanos: until) {
                guard let frame = try reader.read() else {
                    throw RelaySwitchError.protocolError("connection closed during identity verification")
                }
                // The host says again what it holds when a start it made for a
                // check changed it, and says so before it answers the check.
                if frame.frameType == .relayNotify {
                    let again = try HostOpening(frame)
                    (manifest, limits, hostProtocolStats) = (again.manifest, again.limits, again.hostProtocolStats)
                    installedCartridges = again.installedCartridges
                } else {
                    failures = check.answered(frame)
                }
            } else {
                failures = check.overdue()
            }
            installedCartridges = try failed.take(failures, installedCartridges)
        }
    }
}
