//
//  HostCheck.swift
//  Bifaci
//
//  The identity check a relay switch makes of a host: its cartridges in turn,
//  until it is known whether the host is ready (`hostReadiness`).
//  (matches Rust `relay_switch::Opening` and `FailedChecks`)
//

import Foundation

/// A cartridge did not pass its identity check; its host goes on. Any other
/// error of a check is the host's.
struct CartridgeCheckFailure: Error {
    let outcome: CheckOutcome
    let why: String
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

/// Check a host's cartridges until it is known whether it is ready. `holds`
/// gives the cartridges the host holds now, `check` checks one, and `fail`
/// takes one that did not pass. An error says why the host is not ready.
func checkCartridgesInTurn(
    holds: () throws -> [InstalledCartridgeRecord],
    check: (CartridgeAddress) throws -> Void,
    fail: (CartridgeAddress, String) throws -> Void
) throws {
    var checked: [CheckOutcome] = []
    var reasons: [String] = []
    while true {
        let target: CartridgeAddress
        switch try hostReadiness(try holds(), checked: checked) {
        case .ready: return
        case .unanswered: throw RelaySwitchError.protocolError(reasons.joined(separator: "; "))
        case .check(let next): target = next
        }
        do {
            try check(target)
            checked.append(.passed)
        } catch let failure as CartridgeCheckFailure {
            // In the log; the inventory carries the same reason to who looks
            // at the cartridges.
            fputs("[RelaySwitch] cartridge \(target.id) did not pass its identity check and is not attached; its host goes on without it: \(failure.why)\n", stderr)
            try fail(target, failure.why)
            checked.append(failure.outcome)
            reasons.append(failure.why)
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

    /// Check the host's cartridges until it is known whether it is ready.
    func checkHost(
        reader: FrameReader, writer: FrameWriter, seqAssigner: SeqAssigner, nextXid: () -> MessageId
    ) throws {
        try checkCartridgesInTurn(
            holds: { installedCartridges },
            check: { try checkCartridge($0, reader: reader, writer: writer, seqAssigner: seqAssigner, xid: nextXid()) },
            fail: { target, why in
                failed.add(target, why: why)
                installedCartridges = try failed.marked(installedCartridges)
            }
        )
    }

    /// Check that `target` answers a call made of it over this connection.
    private func checkCartridge(
        _ target: CartridgeAddress, reader: FrameReader, writer: FrameWriter, seqAssigner: SeqAssigner, xid: MessageId
    ) throws {
        let rid = MessageId.newUUID()
        var probe = identityProbeFrames(rid: rid, xid: xid)
        target.stamp(&probe[0])
        for var frame in probe {
            seqAssigner.assign(&frame)
            try writer.write(frame)
        }
        seqAssigner.remove(FlowKey(rid: rid, xid: xid))

        var echo = IdentityEcho()
        while true {
            guard let frame = try reader.read() else {
                throw RelaySwitchError.protocolError("connection closed during identity verification")
            }
            // The host says again what it holds when a start it made for the
            // check changed it, and says so before it answers the check.
            if frame.frameType == .relayNotify {
                let again = try HostOpening(frame)
                (manifest, limits, hostProtocolStats) = (again.manifest, again.limits, again.hostProtocolStats)
                installedCartridges = try failed.marked(again.installedCartridges)
                continue
            }
            // What answers an earlier check, too late, says nothing of this one.
            guard frame.id == rid else { continue }
            do {
                if try echo.accept(frame) { return }
            } catch {
                throw CartridgeCheckFailure(outcome: .failed, why: "identity verification failed: \(error)")
            }
        }
    }
}
