import Foundation
import XCTest
import CapDAG
@testable import Bifaci

/// A host and its cartridges' real processes: what a start, a roster and a
/// refusal do to the calls around them (docs 14.1).
final class HostedCartridgeTests: XCTestCase {

    private var productsDirectory: URL {
        for bundle in Bundle.allBundles where bundle.bundlePath.hasSuffix(".xctest") {
            return bundle.bundleURL.deletingLastPathComponent()
        }
        return Bundle.main.bundleURL
    }

    /// A cartridge on disk whose start the test paces by files beside its
    /// entry: while `wait` is there it starts only once `go` is, and with
    /// `broken` or `worse` it ends at once, saying which. Each start is noted in `started`.
    private final class Paced {
        let id: String
        let dir: URL
        let root: URL

        init(_ id: String, runs program: URL) throws {
            self.id = id
            root = FileManager.default.temporaryDirectory.appendingPathComponent("hosted-\(UUID().uuidString)")
            dir = root.appendingPathComponent("1.0.0")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("""
            {"name":"\(id)","version":"1.0.0","channel":"release","registry_url":null,"entry":"bin","installed_at":"2026-01-01T00:00:00Z"}
            """.utf8).write(to: dir.appendingPathComponent("cartridge.json"))
            try Data("""
            #!/bin/sh
            at='\(dir.path)'
            echo $$ >> "$at/started"
            [ -e "$at/worse" ] && { echo "it is worse" >&2; exit 3; }
            [ -e "$at/broken" ] && { echo "it is broken" >&2; exit 3; }
            while [ -e "$at/wait" ] && ! [ -e "$at/go" ]; do sleep 0.02; done
            exec '\(program.path)'
            """.utf8).write(to: dir.appendingPathComponent("bin"))
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.appendingPathComponent("bin").path)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func mark(_ name: String) throws { try Data().write(to: dir.appendingPathComponent(name)) }
        func unmark(_ name: String) throws { try FileManager.default.removeItem(at: dir.appendingPathComponent(name)) }

        /// The processes it was started as.
        var started: [pid_t] {
            let text = (try? String(contentsOf: dir.appendingPathComponent("started"), encoding: .utf8)) ?? ""
            return text.split(separator: "\n").compactMap { pid_t($0) }
        }

        /// As discovery hands it over, with `content` for the hash of its bytes.
        func found(_ content: String = "a") -> RegisteredDirSpec {
            RegisteredDirSpec(
                entryPoint: dir.appendingPathComponent("bin").path, versionDir: dir.path, address: address(content),
                capGroups: [CapGroup(name: "default", caps: [identityCapDefinition()])], bundled: false)
        }

        func address(_ content: String = "a") -> CartridgeAddress {
            CartridgeAddress(registryURL: nil, channel: .release, id: id, version: "1.0.0", sha256: content)
        }

        func refused(_ kind: CartridgeAttachmentErrorKind, _ message: String) -> RefusedDirSpec {
            RefusedDirSpec(versionDir: dir.path, record: InstalledCartridgeRecord(
                registryURL: nil, id: id, channel: "release", version: "1.0.0", sha256: "a",
                attachmentError: .now(kind: kind, message: message), declaredCaps: [], runtimeStats: nil))
        }
    }

    private func paced(_ id: String) throws -> Paced {
        let program = productsDirectory.appendingPathComponent("capdag-lifecycle-cartridge")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: program.path), "the test cartridge is built: \(program.path)")
        return try Paced(id, runs: program)
    }

    /// A host that runs, and the switch's side of its relay.
    private final class Running: @unchecked Sendable {
        let host: CartridgeHost
        private let toHost = Pipe()
        private let fromHost = Pipe()
        private let writer: FrameWriter
        private let lock = NSLock()
        private var announcedStorage: [RelayNotifyCapabilitiesPayload] = []
        private var endedStorage: [(rid: MessageId, err: Frame?)] = []
        private var lastStorage: [MessageId: UInt64] = [:]
        private var serial: UInt64 = 0

        init(_ host: CartridgeHost = .withFullPolicy()) {
            self.host = host
            writer = FrameWriter(handle: toHost.fileHandleForWriting)
            let reader = FrameReader(handle: fromHost.fileHandleForReading)
            let (read, write) = (toHost.fileHandleForReading, fromHost.fileHandleForWriting)
            Thread.detachNewThread { try? host.run(relayRead: read, relayWrite: write) { Data() } }
            Thread.detachNewThread { [self] in
                while let frame = try? reader.read() {
                    lock.lock()
                    switch frame.frameType {
                    case .relayNotify:
                        do {
                            announcedStorage.append(try RelaySwitch.parseRelayNotifyPayload(try frame.relayNotifyManifest()))
                        } catch {
                            XCTFail("the host announced something that cannot be read: \(error)")
                        }
                    case .end: endedStorage.append((frame.id, nil))
                    case .err: endedStorage.append((frame.id, frame))
                    default: lastStorage[frame.id] = frame.seq
                    }
                    lock.unlock()
                }
            }
        }

        deinit { try? toHost.fileHandleForWriting.close() }

        var announced: [RelayNotifyCapabilitiesPayload] { lock.lock(); defer { lock.unlock() }; return announcedStorage }
        /// The number of the last frame answered to a call that has not ended.
        func last(of rid: MessageId) -> UInt64? { lock.lock(); defer { lock.unlock() }; return lastStorage[rid] }
        /// The calls that ended, in order, with the ERR of one that failed.
        var ended: [(rid: MessageId, err: Frame?)] { lock.lock(); defer { lock.unlock() }; return endedStorage }
        func end(of rid: MessageId) -> (rid: MessageId, err: Frame?)? { ended.first { $0.rid == rid } }

        /// Call the identity of `target`; without `whole`, its body stays open.
        func call(_ target: CartridgeAddress, whole: Bool = true) throws -> (rid: MessageId, xid: MessageId) {
            serial += 1
            let call = (rid: MessageId.newUUID(), xid: MessageId.uint(serial))
            var frames = identityProbeFrames(rid: call.rid, xid: call.xid)
            target.stamp(&frames[0])
            for frame in whole ? frames : Array(frames.dropLast(2)) { try writer.write(frame) }
            return call
        }

        func finish(_ call: (rid: MessageId, xid: MessageId)) throws {
            for frame in identityProbeFrames(rid: call.rid, xid: call.xid).suffix(2) { try writer.write(frame) }
        }

        func send(_ frame: Frame) throws { try writer.write(frame) }
    }

    private func isAlive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }

    // TEST25221: a cartridge disabled while it starts is stopped and stays disabled: the calls that waited for it are told so, its process ends, and no later call starts it again
    func test25221_disabledWhileItStartsItStaysDisabled() throws {
        let cartridge = try paced("one")
        try cartridge.mark("wait")
        let running = Running()
        running.host.syncRoster(Roster(attached: [cartridge.found()], refused: []))
        let waiting = try running.call(cartridge.address())
        eventually("it is being started") { cartridge.started.count == 1 }

        running.host.syncRoster(Roster(attached: [], refused: [cartridge.refused(.disabled, "one is disabled")]))
        eventually("the call that waited is told") { running.end(of: waiting.rid) != nil }
        XCTAssertEqual(running.end(of: waiting.rid)?.err?.errorCode, "CARTRIDGE_REFUSED")
        XCTAssertEqual(running.end(of: waiting.rid)?.err?.errorMessage, "one is disabled")
        try cartridge.mark("go")
        eventually("its process has ended") { !isAlive(cartridge.started[0]) }

        let later = try running.call(cartridge.address())
        eventually("a later call is told too") { running.end(of: later.rid) != nil }
        XCTAssertEqual(running.end(of: later.rid)?.err?.errorMessage, "one is disabled")
        XCTAssertEqual(cartridge.started.count, 1)
        let last = try XCTUnwrap(running.announced.last?.installedCartridges)
        XCTAssertEqual(last.map(\.attachmentError?.kind), [.disabled])
    }

    // TEST25222: another cartridge of the host answers while one is starting for long, and the calls that waited are answered in the order they came, each with every frame that followed it
    func test25222_aLongStartHoldsUpNoOtherCartridge() throws {
        let slow = try paced("slow")
        let quick = try paced("quick")
        try slow.mark("wait")
        let running = Running()
        running.host.syncRoster(Roster(attached: [slow.found(), quick.found()], refused: []))
        let first = try running.call(slow.address(), whole: false)
        let second = try running.call(slow.address())
        eventually("the slow one is being started") { slow.started.count == 1 }

        let other = try running.call(quick.address())
        eventually("the quick one answers meanwhile") { running.end(of: other.rid) != nil }
        XCTAssertNil(running.end(of: other.rid)?.err)
        XCTAssertNil(running.end(of: first.rid))
        XCTAssertNil(running.end(of: second.rid))

        try running.finish(first)
        try slow.mark("go")
        eventually("both calls that waited are answered") { running.end(of: first.rid) != nil && running.end(of: second.rid) != nil }
        XCTAssertNil(running.end(of: first.rid)?.err)
        XCTAssertNil(running.end(of: second.rid)?.err)
        XCTAssertEqual(slow.started.count, 1, "one process, however many calls waited")
        XCTAssertEqual(running.host.protocolStats().drops.total, 0)
    }

    // TEST25223: the same version installed with other bytes is another cartridge: the old one takes no new call and finishes the one it serves, then ends, and the new one is started for its own calls
    func test25223_theSameVersionWithOtherBytesIsAnotherCartridge() throws {
        let cartridge = try paced("one")
        let running = Running()
        running.host.syncRoster(Roster(attached: [cartridge.found("old bytes")], refused: []))
        let open = try running.call(cartridge.address("old bytes"), whole: false)
        eventually("the old one runs") { running.host.runningCartridges().count == 1 }
        let old = running.host.runningCartridges()[0].pid

        running.host.syncRoster(Roster(attached: [cartridge.found("new bytes")], refused: []))
        let toNew = try running.call(cartridge.address("new bytes"))
        eventually("the new one answers") { running.end(of: toNew.rid) != nil }
        XCTAssertNil(running.end(of: toNew.rid)?.err)
        XCTAssertTrue(isAlive(old), "the old one still serves its call")
        let toOld = try running.call(cartridge.address("old bytes"))
        eventually("a new call to the old one is told") { running.end(of: toOld.rid) != nil }
        XCTAssertEqual(running.end(of: toOld.rid)?.err?.errorCode, "CARTRIDGE_RETIRED")
        XCTAssertEqual(
            running.end(of: toOld.rid)?.err?.errorMessage,
            "Cartridge '\(cartridge.address("old bytes"))' is no longer among what its host holds")

        try running.finish(open)
        eventually("its call is answered") { running.end(of: open.rid) != nil }
        XCTAssertNil(running.end(of: open.rid)?.err)
        eventually("and then it ends") { !isAlive(old) }
        XCTAssertEqual(running.announced.last?.installedCartridges.map(\.sha256), ["new bytes"])
    }

    // TEST25224: the frames that follow a call the host refused are not counted as lost
    func test25224_aRefusedCallsFramesAreNotLost() throws {
        let cartridge = try paced("one")
        let running = Running()
        running.host.syncRoster(Roster(attached: [], refused: [cartridge.refused(.notListed, "one is not listed")]))
        let call = try running.call(cartridge.address())
        eventually("the call is refused") { running.end(of: call.rid) != nil }
        XCTAssertEqual(running.end(of: call.rid)?.err?.errorMessage, "one is not listed")
        eventually("its frames have all come") { running.host.protocolStats().stragglers.total == 4 }
        XCTAssertEqual(running.host.protocolStats().drops.total, 0)
    }

    /// Call `cartridge`, which could not be started: the call is told what its
    /// start said, and the host announces the same.
    private func isToldItIsBroken(_ running: Running, _ address: CartridgeAddress, _ at: String, line: UInt = #line) throws {
        let call = try running.call(address)
        eventually("the call is told why (\(at))") { running.end(of: call.rid) != nil }
        let err = running.end(of: call.rid)?.err
        XCTAssertEqual(err?.errorCode, "CARTRIDGE_UNAVAILABLE", at, line: line)
        XCTAssertTrue(err?.errorMessage?.contains("it is broken") == true, "\(at): \(err?.errorMessage ?? "it was answered")", line: line)
        let said = running.announced.last?.installedCartridges.first { address.names($0) }
        XCTAssertEqual(said?.attachmentError?.kind, .handshakeFailed, at, line: line)
        XCTAssertEqual(said?.attachmentError?.message, err?.errorMessage, at, line: line)
    }

    // TEST25225: a cartridge that could not be started is refused with what it said, and stays so through every later roster that brings the same install, also once it would work: no call and no roster starts it again, and no announcement calls it in use
    func test25225_aFailedStartStaysSaidThroughEveryRoster() throws {
        let cartridge = try paced("one")
        let other = try paced("two")
        try cartridge.mark("broken")
        let running = Running()
        running.host.syncRoster(Roster(attached: [cartridge.found()], refused: []))
        for _ in 0..<2 { try isToldItIsBroken(running, cartridge.address(), "at first") }
        let refused = try XCTUnwrap(running.announced.last?.installedCartridges.first)
        XCTAssertEqual(refused.declaredCaps, [CSCapIdentity as String], "what it would have served is known")
        let before = running.announced.count

        try cartridge.unmark("broken")
        for attached in [[cartridge.found()], [cartridge.found(), other.found()], [cartridge.found()]] {
            running.host.syncRoster(Roster(attached: attached, refused: []))
            try isToldItIsBroken(running, cartridge.address(), "a roster of \(attached.count)")
        }
        XCTAssertEqual(cartridge.started.count, 1)
        for announcement in running.announced.dropFirst(before) {
            XCTAssertEqual(
                announcement.installedCartridges.first { $0.id == "one" }?.attachmentError, refused.attachmentError,
                "it is never said to be in use, and the failure keeps its words and its time")
        }
    }

    // TEST25341: a cartridge that could not be started and is then refused for another reason (a twin of it, or what its roster says) is told by that reason while it lasts, and by its failed start again once it has gone: it is not started
    func test25341_aFailedStartOutlastsARefusal() throws {
        let refusals: [(CartridgeAttachmentErrorKind, (Paced) -> Roster)] = [
            (.duplicate, { cartridge in
                let (it, address) = (cartridge.found(), cartridge.address())
                return Roster(attached: [it, RegisteredDirSpec(
                    entryPoint: "/elsewhere/one/1.0.0/bin", versionDir: "/elsewhere/one/1.0.0", address: address, capGroups: it.capGroups,
                    bundled: false)], refused: [])
            }),
            (.notListed, { Roster(attached: [], refused: [$0.refused(.notListed, "one is not listed")]) }),
            (.disabled, { Roster(attached: [], refused: [$0.refused(.disabled, "one is disabled")]) }),
        ]
        for (kind, roster) in refusals {
            let cartridge = try paced("one")
            try cartridge.mark("broken")
            let running = Running()
            running.host.syncRoster(Roster(attached: [cartridge.found()], refused: []))
            try isToldItIsBroken(running, cartridge.address(), "before it is \(kind.rawValue)")
            try cartridge.unmark("broken")

            running.host.syncRoster(roster(cartridge))
            eventually("it is \(kind.rawValue)") {
                running.announced.last?.installedCartridges.first?.attachmentError?.kind == kind
            }
            let meanwhile = try running.call(cartridge.address())
            eventually("a call meanwhile is told") { running.end(of: meanwhile.rid) != nil }
            XCTAssertEqual(
                running.end(of: meanwhile.rid)?.err?.errorMessage,
                running.announced.last?.installedCartridges.first?.attachmentError?.message, kind.rawValue)

            running.host.syncRoster(Roster(attached: [cartridge.found()], refused: []))
            try isToldItIsBroken(running, cartridge.address(), "after it was \(kind.rawValue)")
            XCTAssertEqual(cartridge.started.count, 1, kind.rawValue)
        }
    }

    // TEST25343: asked to try again, a host starts what could not be started at once and without a call: until that start has ended the cartridge is not in use, with what the last one said, and the calls to it are kept; then it is in use and they are answered. One that fails again is refused with what it says now. Only the one that is meant is started, one that works keeps its process, and none is started from a folder that holds other bytes
    func test25343_triedAgainItIsStartedAtOnce() throws {
        let cartridge = try paced("one")
        let (other, sound) = (try paced("two"), try paced("three"))
        for broken in [cartridge, other] { try broken.mark("broken") }
        let running = Running()
        running.host.syncRoster(Roster(attached: [cartridge.found(), other.found(), sound.found()], refused: []))
        for broken in [cartridge, other] { try isToldItIsBroken(running, broken.address(), "at first") }
        let served = try running.call(sound.address())
        eventually("the sound one answers") { running.end(of: served.rid) != nil }
        func said(_ id: String) -> CartridgeAttachmentError? {
            running.announced.last?.installedCartridges.first { $0.id == id }?.attachmentError
        }
        let first = try XCTUnwrap(said("one"))

        // It fails again: in the words of this start.
        try cartridge.mark("worse")
        running.host.tryAgain(only: cartridge.address())
        eventually("it is refused anew") { said("one")?.message.contains("it is worse") == true }
        XCTAssertEqual(cartridge.started.count, 2)

        try cartridge.unmark("worse")
        try cartridge.unmark("broken")
        try cartridge.mark("wait")
        running.host.tryAgain(only: cartridge.address())
        eventually("it is started without a call") { cartridge.started.count == 3 }
        running.host.syncRoster(Roster(attached: [cartridge.found(), other.found(), sound.found()], refused: []))
        let waiting = try running.call(cartridge.address())
        // Answered after the host has taken the call before it.
        let beside = try running.call(sound.address())
        eventually("the host has taken the calls") { running.end(of: beside.rid) != nil }
        XCTAssertNil(running.end(of: waiting.rid), "the call is kept")
        XCTAssertTrue(said("one")?.message.contains("it is worse") == true, "not in use until it has started")
        XCTAssertNotEqual(said("one")?.message, first.message)
        try cartridge.mark("go")
        eventually("the call is answered") { running.end(of: waiting.rid) != nil }
        XCTAssertNil(running.end(of: waiting.rid)?.err)
        XCTAssertNil(said("one"))
        XCTAssertEqual(cartridge.started.count, 3)
        XCTAssertEqual(other.started.count, 1, "the other was not meant")

        // While its folder holds other bytes nothing is started from it.
        try other.unmark("broken")
        let (it, last) = (other.found(), said("two"))
        running.host.syncRoster(Roster(attached: [cartridge.found(), sound.found(), RegisteredDirSpec(
            entryPoint: it.entryPoint, versionDir: it.versionDir, address: it.address, capGroups: it.capGroups, bundled: false, replaced: true)], refused: []))
        running.host.tryAgain(only: nil)
        try isToldItIsBroken(running, other.address(), "while its folder holds other bytes")
        XCTAssertEqual(said("two"), last)
        XCTAssertEqual(other.started.count, 1)

        running.host.syncRoster(Roster(attached: [cartridge.found(), other.found(), sound.found()], refused: []))
        running.host.tryAgain(only: nil)
        eventually("everyone is tried") { said("two") == nil }
        XCTAssertEqual([cartridge, other, sound].map(\.started.count), [3, 2, 1])
    }

    // TEST25342: a failed start is said of the bytes that failed: the same version with other bytes is started by its first call, and the bytes that failed are still not in use when they come back
    func test25342_aFailedStartIsOfItsBytes() throws {
        let cartridge = try paced("one")
        try cartridge.mark("broken")
        let running = Running()
        running.host.syncRoster(Roster(attached: [cartridge.found("old bytes")], refused: []))
        try isToldItIsBroken(running, cartridge.address("old bytes"), "the old bytes")
        try cartridge.unmark("broken")

        running.host.syncRoster(Roster(attached: [cartridge.found("new bytes")], refused: []))
        let call = try running.call(cartridge.address("new bytes"))
        eventually("the new bytes answer") { running.end(of: call.rid) != nil }
        XCTAssertNil(running.end(of: call.rid)?.err)
        XCTAssertEqual(running.announced.last?.installedCartridges.map(\.attachmentError), [nil])

        running.host.syncRoster(Roster(attached: [cartridge.found("old bytes")], refused: []))
        try isToldItIsBroken(running, cartridge.address("old bytes"), "the old bytes again")
        XCTAssertEqual(cartridge.started.count, 2, "once with the old bytes, once with the new")
    }

    // TEST25226: a host that has not looked yet announces that, with nothing installed, and each later announcement is everything at once: a roster applied while a cartridge runs never leaves one out, and leaves the running one the capabilities it stated itself
    func test25226_aHostAnnouncesEverythingAtOnce() throws {
        let one = try paced("one")
        let two = try paced("two")
        let host = CartridgeHost(discovered: false)
        host.setPolicy(HostPolicy(network: .full))
        let running = Running(host)
        eventually("it has announced") { !running.announced.isEmpty }
        XCTAssertEqual(running.announced[0].discovered, false)
        XCTAssertTrue(running.announced[0].installedCartridges.isEmpty)

        host.syncRoster(Roster(attached: [one.found(), two.found()], refused: []))
        let call = try running.call(one.address())
        eventually("one runs") { running.end(of: call.rid) != nil }
        let pid = try XCTUnwrap(host.runningCartridges().first?.pid)
        for _ in 0..<3 { host.syncRoster(Roster(attached: [one.found(), two.found()], refused: [])) }
        let after = try running.call(one.address())
        eventually("it still answers") { running.end(of: after.rid) != nil }
        XCTAssertEqual(host.runningCartridges().map(\.pid), [pid], "a look keeps a live process")
        let looked = running.announced.drop { !$0.discovered }
        XCTAssertFalse(looked.isEmpty)
        for announcement in looked {
            XCTAssertEqual(announcement.installedCartridges.map(\.id), ["one", "two"])
        }
        // What a running one said it can do stands over what a look knows of it.
        let said = try XCTUnwrap(running.announced.last?.installedCartridges.first).capUrns()
        XCTAssertTrue(said.contains { $0.contains("test-drain") }, "\(said)")
    }

    // TEST25227: a call cancelled while its cartridge starts ends at once in the cancel's words, and the calls that wait with it are answered
    func test25227_aCallCancelledWhileItWaitsEndsAtOnce() throws {
        let cartridge = try paced("one")
        try cartridge.mark("wait")
        let running = Running()
        running.host.syncRoster(Roster(attached: [cartridge.found()], refused: []))
        let cancelled = try running.call(cartridge.address())
        let other = try running.call(cartridge.address())
        eventually("it is being started") { cartridge.started.count == 1 }
        var cancel = Frame.cancel(targetRid: cancelled.rid, reason: .host(.internal, "nobody wants it"))
        cancel.routingId = cancelled.xid
        try running.send(cancel)
        eventually("it has ended") { running.end(of: cancelled.rid) != nil }
        XCTAssertEqual(running.end(of: cancelled.rid)?.err?.errorCode, "ABORTED")
        try cartridge.mark("go")
        eventually("the other is answered") { running.end(of: other.rid) != nil }
        XCTAssertNil(running.end(of: other.rid)?.err)
        XCTAssertEqual(running.ended.filter { $0.rid == cancelled.rid }.count, 1)
    }

    // TEST25228: a cartridge is asked for its heartbeat every 30 seconds, as the other hosts ask
    func test25228_theHeartbeatIsEveryThirtySeconds() {
        XCTAssertEqual(HEARTBEAT_INTERVAL, 30)
    }

    // TEST25234: reading a frame from a handle that was closed is an error of the read, which ends that reader and not the process with every other cartridge in it
    func test25234_aClosedHandleIsAnErrorOfTheRead() throws {
        let pipe = Pipe()
        let reader = FrameReader(handle: pipe.fileHandleForReading)
        try pipe.fileHandleForReading.close()
        XCTAssertThrowsError(try reader.read()) { error in
            guard case FrameError.ioError = error else { return XCTFail("\(error)") }
        }
    }

    /// A Python cartridge installed from its project: its entry needs a module
    /// that is only in the environment of an interpreter `python(_:)` makes.
    private final class Scripted {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("scripted-\(UUID().uuidString)")
        private var dir: URL { root.appendingPathComponent("cartridges/dev/v\(CSBakedCartridgeRegistryVersion)/release/scripted/1.0.0") }

        init(runs program: URL) throws {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let modules = root.appendingPathComponent("modules")
            try FileManager.default.createDirectory(at: modules, withIntermediateDirectories: true)
            try "program = '\(program.path)'\n".write(to: modules.appendingPathComponent("only_in_the_venv.py"), atomically: true, encoding: .utf8)
            for name in ["cartridge.py", "other.py"] {
                let entry = dir.appendingPathComponent(name)
                try "#!/usr/bin/env python3\nimport os\nimport only_in_the_venv\nos.execv(only_in_the_venv.program, [only_in_the_venv.program])\n"
                    .write(to: entry, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: entry.path)
            }
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        /// An interpreter with the module in its environment; it notes each start.
        func python(_ name: String) throws -> String {
            let path = root.appendingPathComponent(name)
            try """
            #!/bin/sh
            echo \(name) >> '\(root.path)/started'
            basename "$1" >> '\(root.path)/entries'
            PYTHONDONTWRITEBYTECODE=1 PYTHONPATH='\(root.path)/modules' exec python3 "$@"
            """.write(to: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path.path)
            return path.path
        }

        var started: [String] {
            ((try? String(contentsOf: root.appendingPathComponent("started"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }

        /// The entry of each start.
        var entries: [String] {
            ((try? String(contentsOf: root.appendingPathComponent("entries"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }

        /// Look at it, with `interpreter` and `entry` recorded.
        func look(_ interpreter: String?, _ greetings: Greetings, entry: String = "cartridge.py") throws -> Roster {
            try CartridgeJson(
                name: "scripted", version: "1.0.0", channel: .release, registryURL: nil, entry: entry,
                installedAt: "2026-01-01T00:00:00Z", installedFrom: .dev, fabricManifestVersion: 1, interpreter: interpreter).writeToDir(dir.path)
            return Roster.of(try discoverCartridges(
                root.appendingPathComponent("cartridges").path,
                identity: DiscoveryIdentity(
                    channel: .release, registryURL: nil, fabricManifestVersion: 1, cartridgeRegistryVersion: CSBakedCartridgeRegistryVersion,
                    bundle: .none("none is bundled here")),
                greetings: greetings))
        }
    }

    // TEST25114: a script whose module is only in the environment of the interpreter its install recorded greets and answers a call under it, and does not greet with none recorded
    func test25114_aScriptRunsUnderTheInterpreterItsInstallRecorded() throws {
        let scripted = try Scripted(runs: productsDirectory.appendingPathComponent("capdag-lifecycle-cartridge"))
        XCTAssertEqual(try scripted.look(nil, Greetings()).refused.map(\.record.attachmentError?.kind), [.handshakeFailed])
        let roster = try scripted.look(try scripted.python("venv"), Greetings())
        XCTAssertEqual(roster.refused.map(\.record.attachmentError?.message), [])
        let running = Running()
        running.host.syncRoster(roster)
        let call = try running.call(try XCTUnwrap(roster.attached.first).address)
        eventually("it answers") { running.end(of: call.rid) != nil }
        XCTAssertNil(running.end(of: call.rid)?.err)
        XCTAssertEqual(scripted.started, ["venv", "venv"], "greeted under it, and started under it")
    }

    // TEST25115: the same bytes with another interpreter recorded are greeted again, and a later start is under the one recorded last
    func test25115_anotherInterpreterIsGreetedAgain() throws {
        let scripted = try Scripted(runs: productsDirectory.appendingPathComponent("capdag-lifecycle-cartridge"))
        let (one, two) = (try scripted.python("one"), try scripted.python("two"))
        let greetings = Greetings()
        let running = Running()
        for interpreter in [one, one, two] { running.host.syncRoster(try scripted.look(interpreter, greetings)) }
        XCTAssertEqual(scripted.started, ["one", "two"])
        let call = try running.call(try XCTUnwrap(scripted.look(two, greetings).attached.first).address)
        eventually("it answers") { running.end(of: call.rid) != nil }
        XCTAssertNil(running.end(of: call.rid)?.err)
        XCTAssertEqual(scripted.started, ["one", "two", "two"])
    }

    // TEST25168: the same bytes installed again with another entry and interpreter are the same cartridge: its running process is left alone and answers, and its next start is by the entry and interpreter recorded now
    func test25168_theNextStartIsByTheRecordAsItIsNow() throws {
        let scripted = try Scripted(runs: productsDirectory.appendingPathComponent("capdag-lifecycle-cartridge"))
        let (one, two) = (try scripted.python("one"), try scripted.python("two"))
        let greetings = Greetings()
        let running = Running()
        let first = try scripted.look(one, greetings)
        running.host.syncRoster(first)
        let address = try XCTUnwrap(first.attached.first).address
        func answers() throws {
            let call = try running.call(address)
            eventually("it answers") { running.end(of: call.rid) != nil }
            XCTAssertNil(running.end(of: call.rid)?.err)
        }
        try answers()
        let pid = try XCTUnwrap(running.host.runningCartridges().first?.pid)

        let second = try scripted.look(two, greetings, entry: "other.py")
        XCTAssertEqual(second.attached.map(\.address), [address])
        running.host.syncRoster(second)
        try answers()
        XCTAssertEqual(running.host.runningCartridges().map(\.pid), [pid], "its process is left alone")
        let before = scripted.started.count
        XCTAssertTrue(running.host.killCartridge(pid: pid))
        eventually("its process has ended") { running.host.runningCartridges().isEmpty }
        try answers()
        XCTAssertEqual(Array(scripted.started.dropFirst(before)), ["two"])
        XCTAssertEqual(scripted.entries.last, "other.py")
    }

    // TEST25324: an attached cartridge that runs, with a copy of it in another folder, is refused with its own record when its operator disables it, and is stopped at once, whichever folder comes first; the copy keeps its own, and both are announced
    func test25324_aRefusedCartridgeIsToldByTheRecordOfItsOwnFolder() throws {
        for copyFirst in [true, false] {
            let cartridge = try paced("one")
            let (original, address) = (cartridge.found(), cartridge.address())
            func refused(_ dir: String, _ kind: CartridgeAttachmentErrorKind, _ why: String) -> DiscoveredCartridge {
                .incompatible(
                    versionDir: dir, id: address.id, channel: address.channel, registryURL: nil, version: address.version,
                    sha256: address.sha256, declaredCaps: [], error: .now(kind: kind, message: why))
            }
            func roster(_ it: DiscoveredCartridge) -> Roster {
                let copy = refused("/elsewhere/one-again/1.0.0", .duplicate, "a copy of it")
                return .of(copyFirst ? [copy, it] : [it, copy])
            }
            let running = Running()
            running.host.syncRoster(roster(.directory(
                entryPoint: original.entryPoint, interpreter: nil, versionDir: original.versionDir, id: address.id, channel: address.channel,
                registryURL: nil, version: address.version, capGroups: original.capGroups, sha256: address.sha256, bundled: false)))
            let served = try running.call(address, whole: false)
            eventually("it runs") { running.host.runningCartridges().count == 1 }
            let pid = running.host.runningCartridges()[0].pid

            running.host.syncRoster(roster(refused(original.versionDir, .disabled, "one is disabled")))
            eventually("it is stopped at once") { !isAlive(pid) && running.end(of: served.rid) != nil }
            let later = try running.call(address)
            eventually("a later call is told") { running.end(of: later.rid) != nil }
            XCTAssertEqual(running.end(of: later.rid)?.err?.errorMessage, "one is disabled")
            let said = try XCTUnwrap(running.announced.last?.installedCartridges).compactMap(\.attachmentError)
            XCTAssertEqual(Set(said.map { "\($0.kind.rawValue): \($0.message)" }), ["disabled: one is disabled", "duplicate: a copy of it"])
            XCTAssertEqual(said.count, 2)
        }
    }

    // TEST25169: the calls a running cartridge serves, and those it had made, end as CARTRIDGE_RETIRED of the environment when its host stops it because it may no longer be used: one disabled at once, one refused otherwise or gone when its time to finish is over. Each says why, and a call that comes after is told the refusal itself
    func test25169_theCallsOfACartridgeItsHostStopsEndAsRetired() throws {
        let retired = "retired: it is no longer in the host's desired roster."
        for (kind, why) in [(CartridgeAttachmentErrorKind?.some(.disabled), "one is disabled"), (.some(.notListed), "one is not listed"), (nil, retired)] {
            let cartridge = try paced("one")
            let running = Running()
            running.host.syncRoster(Roster(attached: [cartridge.found()], refused: []))
            let served = try running.call(cartridge.address(), whole: false)
            eventually("it runs") { running.host.runningCartridges().count == 1 }
            let made = MessageId.newUUID()
            running.host.handleCartridgeFrameForTest(
                cartridgeIdx: 0, frame: Frame.req(id: made, capUrn: CSCapIdentity as String, payload: Data(), contentType: "text/plain"))

            running.host.syncRoster(Roster(attached: [], refused: kind.map { [cartridge.refused($0, why)] } ?? []))
            let later = try running.call(cartridge.address())
            eventually("a later call is told") { running.end(of: later.rid) != nil }
            XCTAssertEqual(running.end(of: later.rid)?.err?.errorCode, kind == nil ? "CARTRIDGE_RETIRED" : "CARTRIDGE_REFUSED", why)
            if kind != .disabled {
                XCTAssertNil(running.end(of: served.rid), "\(why): it is given time to finish")
                running.host.endDrainForTest(0)
            }
            for rid in [served.rid, made] {
                eventually("\(why): its call is told") { running.end(of: rid) != nil }
                let err = try XCTUnwrap(running.end(of: rid)?.err)
                XCTAssertEqual(err.errorCode, "CARTRIDGE_RETIRED", why)
                XCTAssertEqual(try err.attributionClass(), .environment, why)
                let entry = cartridge.found().entryPoint
                XCTAssertEqual(err.errorMessage, kind == nil ? "Cartridge \(entry) \(why)" : "Cartridge \(entry) was stopped: \(why)")
            }
            XCTAssertTrue(running.host.runningCartridges().isEmpty, why)
        }
    }

    /// Cartridges that do not end, or whose pipes do not, when they are asked to:
    /// each a script, what it is to be refused with, and whether what it started
    /// is out of its host's reach.
    private static let unending: [(name: String, script: String, leavesItsGroup: Bool)] = [
        ("a child holds its output", "sleep 60 2>/dev/null &\necho $! >> \"$at/children\"\nsleep 60", false),
        ("a child holds its error output", "sleep 60 >/dev/null &\necho $! >> \"$at/children\"\nsleep 60", false),
        ("a child that left its group holds both", "python3 -c 'import os,time; os.setsid(); time.sleep(60)' &\necho $! >> \"$at/children\"\nsleep 60", true),
        ("it answers wrongly and heeds no request to end", "trap '' TERM\nprintf '\\000\\000\\000\\001x'\nwhile :; do sleep 1; done", false),
    ]

    private func unending(_ script: String) throws -> Paced {
        let cartridge = try paced("one")
        let entry = cartridge.dir.appendingPathComponent("bin")
        try "#!/bin/sh\nat='\(cartridge.dir.path)'\necho $$ >> \"$at/started\"\n\(script)\n".write(to: entry, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: entry.path)
        return cartridge
    }

    private func children(_ cartridge: Paced) -> [pid_t] {
        ((try? String(contentsOf: cartridge.dir.appendingPathComponent("children"), encoding: .utf8)) ?? "").split(separator: "\n").compactMap { pid_t($0) }
    }

    /// Once `cartridge` has failed: it is gone, and so is what it started, unless
    /// that left its group, when the test ends it.
    private func isGone(_ cartridge: Paced, _ name: String, leavesItsGroup: Bool) {
        for pid in cartridge.started { eventually("\(name): it is gone") { !isAlive(pid) } }
        for pid in children(cartridge) {
            if leavesItsGroup { kill(pid, SIGKILL) } else { eventually("\(name): what it started is gone") { !isAlive(pid) } }
        }
    }

    // TEST25250: a greeting ends at its limit, or as soon as it has failed, whatever the cartridge does: a process it started holds its output or its error output, also out of its group, or it heeds no request to end; it is ended with everything in its group
    func test25250_noGreetingEndsOnlyWhenTheCartridgeLetsIt() throws {
        for (name, script, leavesItsGroup) in Self.unending {
            let cartridge = try unending(script)
            let began = Date()
            XCTAssertThrowsError(try probeCartridgeCapGroups(path: cartridge.dir.appendingPathComponent("bin").path, limit: 1), name)
            XCTAssertLessThan(Date().timeIntervalSince(began), 5, name)
            isGone(cartridge, name, leavesItsGroup: leavesItsGroup)
        }
    }

    // TEST25251: a start ends in the same way, and its call is told
    func test25251_noStartEndsOnlyWhenTheCartridgeLetsIt() throws {
        for (name, script, leavesItsGroup) in Self.unending {
            let cartridge = try unending(script)
            let host = CartridgeHost(startLimit: 1)
            host.setPolicy(HostPolicy(network: .full))
            let running = Running(host)
            host.syncRoster(Roster(attached: [cartridge.found()], refused: []))
            let began = Date()
            let call = try running.call(cartridge.address())
            eventually("\(name): its call is told") { running.end(of: call.rid) != nil }
            XCTAssertLessThan(Date().timeIntervalSince(began), 9, name)
            XCTAssertEqual(running.end(of: call.rid)?.err?.errorCode, "CARTRIDGE_UNAVAILABLE", name)
            isGone(cartridge, name, leavesItsGroup: leavesItsGroup)
        }
    }

    // TEST25258: one whose folder holds other bytes by now is called while its process runs; once that has ended a call that needs a start is refused in plain words and nothing is started, until the new one is attached
    func test25258_nothingIsStartedFromAFolderThatHoldsOtherFiles() throws {
        let cartridge = try paced("one")
        let running = Running()
        func replaced() -> RegisteredDirSpec {
            let found = cartridge.found("old bytes")
            return RegisteredDirSpec(
                entryPoint: found.entryPoint, versionDir: found.versionDir, address: found.address, capGroups: found.capGroups, bundled: false,
                replaced: true)
        }
        let old = cartridge.address("old bytes")
        running.host.syncRoster(Roster(attached: [cartridge.found("old bytes")], refused: []))
        let first = try running.call(old)
        eventually("it answers") { running.end(of: first.rid) != nil }
        XCTAssertTrue(running.host.runs(old))

        running.host.syncRoster(Roster(attached: [replaced()], refused: []))
        let second = try running.call(old)
        eventually("its process serves on") { running.end(of: second.rid) != nil }
        XCTAssertNil(running.end(of: second.rid)?.err)
        XCTAssertEqual(cartridge.started.count, 1)

        kill(cartridge.started[0], SIGKILL)
        eventually("its process has ended") { !running.host.runs(old) }
        let third = try running.call(old)
        eventually("the call is told") { running.end(of: third.rid) != nil }
        let told = running.end(of: third.rid)?.err
        XCTAssertEqual(told?.errorCode, "CARTRIDGE_UNAVAILABLE")
        XCTAssertEqual(try told?.attributionClass(), .environment)
        XCTAssertEqual(told?.errorMessage, "one 1.0.0 is being replaced by an update. Try again in a moment.")
        XCTAssertEqual(cartridge.started.count, 1, "nothing is started")
        XCTAssertNil(running.announced.last?.installedCartridges.first?.attachmentError, "it stands as it did")

        running.host.syncRoster(Roster(attached: [cartridge.found("new bytes")], refused: []))
        let fourth = try running.call(cartridge.address("new bytes"))
        eventually("the new one answers") { running.end(of: fourth.rid) != nil }
        XCTAssertNil(running.end(of: fourth.rid)?.err)
    }

    // TEST25274: a call to a cartridge that has not greeted yet is refused as one that cannot be used now, in its record's words
    func test25274_aCallToOneThatHasNotGreeted() throws {
        let cartridge = try paced("one")
        let running = Running()
        running.host.syncRoster(Roster(attached: [], refused: [cartridge.refused(.awaitsGreeting, "it is being started")]))
        let call = try running.call(cartridge.address())
        eventually("it is told") { running.end(of: call.rid) != nil }
        XCTAssertEqual(running.end(of: call.rid)?.err?.errorCode, "CARTRIDGE_UNAVAILABLE")
        XCTAssertEqual(running.end(of: call.rid)?.err?.errorMessage, "it is being started")
        XCTAssertEqual(cartridge.started, [])
    }

    // TEST25283: a call whose cartridge dies is told with the next number of its answer: the first where nothing was answered, and the one after the last frame where something was. A relay hands a flow on in order, and would hold any other back for good
    func test25283_aDeathIsToldWithTheNextNumberOfTheAnswer() throws {
        let cartridge = try paced("one")
        let running = Running()
        running.host.syncRoster(Roster(attached: [cartridge.found()], refused: []))
        let first = try running.call(cartridge.address())
        eventually("it answers") { running.end(of: first.rid) != nil }

        // Halted, it can answer nothing before it dies.
        kill(cartridge.started[0], SIGSTOP)
        let unanswered = try running.call(cartridge.address())
        eventually("its host has given it the call") { running.host.protocolStats().incomingRxids == 1 }
        kill(cartridge.started[0], SIGKILL)
        eventually("the call is told") { running.end(of: unanswered.rid) != nil }
        XCTAssertEqual(running.end(of: unanswered.rid)?.err?.errorCode, "CARTRIDGE_DIED")
        XCTAssertNil(running.last(of: unanswered.rid))
        XCTAssertEqual(running.end(of: unanswered.rid)?.err?.seq, 0)

        let begun = try running.call(cartridge.address(), whole: false)
        eventually("it has begun to answer") { running.last(of: begun.rid) != nil }
        kill(cartridge.started[1], SIGKILL)
        eventually("the call is told") { running.end(of: begun.rid) != nil }
        XCTAssertEqual(running.end(of: begun.rid)?.err?.seq, running.last(of: begun.rid).map { $0 + 1 })
    }
}
