import XCTest
import Foundation
import SwiftCBOR
@testable import Bifaci

/// A hosted cartridge's life against its host's (docs 13.1, 14.1): it is in a
/// process group of its own, so a terminal's interrupt reaches only the host;
/// it ends when its stdin closes, whatever its handlers are reading; and it
/// ends when its host is killed, even with its stdin held open. (mirrors the
/// reference's tests/cartridge_lifecycle.rs)
///
/// The host is `capdag-lifecycle-host` (Tests/LifecycleHost), started by the
/// test in a group of its own: the test signals and kills that process, never
/// its own group. The cartridge is `capdag-lifecycle-cartridge`
/// (Tests/LifecycleCartridge), running this runtime.
final class CartridgeLifecycleTests: XCTestCase {
    private static let drainCap = #"cap:in="media:enc=utf8;chunk-stream";test-drain;out="media:void""#
    private static let ticksCap = #"cap:in="media:tick";test-ticks;out="media:void""#
    private static let slowTicksCap = #"cap:in="media:tick";test-slow-ticks;out="media:void""#

    /// Where SwiftPM put this package's built products: beside the test
    /// bundle.
    private var productsDirectory: URL {
        for bundle in Bundle.allBundles where bundle.bundlePath.hasSuffix(".xctest") {
            return bundle.bundleURL.deletingLastPathComponent()
        }
        return Bundle.main.bundleURL
    }

    private func product(_ name: String) -> String {
        let path = productsDirectory.appendingPathComponent(name).path
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: path), "the test program is built: \(path)")
        return path
    }

    /// A started process: its pid and this side of its stdin and stdout.
    private struct Started {
        let pid: pid_t
        let stdin: FileHandle
        let stdout: FileHandle
    }

    /// Start `path` with `arguments`, in a process group of its own when
    /// `ownGroup`, with its stdin and stdout pipes to this test.
    private func start(_ path: String, _ arguments: [String], ownGroup: Bool) throws -> Started {
        let input = Pipe()
        let output = Pipe()
        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_adddup2(&fileActions, input.fileHandleForReading.fileDescriptor, STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, output.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var flags = Int32(POSIX_SPAWN_CLOEXEC_DEFAULT)
        if ownGroup {
            flags |= Int32(POSIX_SPAWN_SETPGROUP)
            posix_spawnattr_setpgroup(&attributes, 0)
        }
        posix_spawnattr_setflags(&attributes, Int16(flags))
        // Stderr is this test's, so what the programs say is seen.
        posix_spawn_file_actions_adddup2(&fileActions, STDERR_FILENO, STDERR_FILENO)
        let argv: [UnsafeMutablePointer<CChar>?] = ([path] + arguments).map { strdup($0) } + [nil]
        defer { argv.compactMap { $0 }.forEach { free($0) } }
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: Launch.hostPidEnv)
        let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { envp.compactMap { $0 }.forEach { free($0) } }
        var pid: pid_t = 0
        let spawned = posix_spawn(&pid, path, &fileActions, &attributes, argv, envp)
        guard spawned == 0 else {
            throw NSError(domain: "posix_spawn", code: Int(spawned))
        }
        input.fileHandleForReading.closeFile()
        output.fileHandleForWriting.closeFile()
        return Started(pid: pid, stdin: input.fileHandleForWriting, stdout: output.fileHandleForReading)
    }

    /// Start the lifecycle host playing `role`; the pids it says once its
    /// cartridge runs.
    private func startHost(_ role: String) throws -> (Started, [pid_t]) {
        let host = try start(product("capdag-lifecycle-host"), [product("capdag-lifecycle-cartridge"), role], ownGroup: true)
        var line = Data()
        while true {
            let byte = host.stdout.readData(ofLength: 1)
            if byte.isEmpty || byte == Data("\n".utf8) {
                break
            }
            line.append(byte)
        }
        let words = String(decoding: line, as: UTF8.self).split(separator: " ")
        XCTAssertEqual(words.first, "ready", "the host says it is ready: \(words)")
        return (host, words.dropFirst().compactMap { pid_t($0) })
    }

    /// Whether `pid` names a process (a child of another process: never a
    /// zombie of this test's).
    private func exists(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno != ESRCH
    }

    private func endsWithin(_ pid: pid_t, _ limit: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(limit)
        while Date() < deadline {
            if !exists(pid) {
                return true
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return !exists(pid)
    }

    // TEST7490: a terminal's interrupt goes to its foreground process group,
    // the host's: the host lives through it, and so does its cartridge, which
    // is in a group of its own and is not sent it.
    func test7490_anInterruptToTheHostsGroupDoesNotReachItsCartridge() throws {
        let (host, pids) = try startHost("interrupted")
        XCTAssertEqual(killpg(host.pid, SIGINT), 0, "the interrupt is sent")
        Thread.sleep(forTimeInterval: 0.5)
        var status: Int32 = 0
        let hostRanOn = waitpid(host.pid, &status, WNOHANG) == 0
        host.stdin.closeFile()
        if hostRanOn {
            _ = waitpid(host.pid, &status, 0)
        }
        if let cartridge = pids.first, exists(cartridge) {
            kill(cartridge, SIGKILL)
        }
        XCTAssertTrue(hostRanOn, "the host lives through the interrupt")
        XCTAssertTrue(
            status & 0x7f == 0 && (status >> 8) & 0xff == 0,
            "the cartridge was sent the interrupt meant for its host's terminal, which ended it: it is in its host's process group (host status \(status))"
        )
    }

    // TEST7492: a cartridge whose host is killed ends within 5 s, though its
    // stdin is held open: by the watch of its host.
    func test7492_aCartridgeEndsWhenItsHostIsKilled() throws {
        let (host, pids) = try startHost("killed")
        XCTAssertEqual(pids.count, 2, "the host names its cartridge and the holder")
        let cartridge = pids[0]
        let holder = pids[1]
        // Its runtime is watching by now: the watch starts before its handshake.
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertTrue(exists(cartridge), "the cartridge runs while its host does")
        kill(host.pid, SIGKILL)
        var status: Int32 = 0
        _ = waitpid(host.pid, &status, 0)
        let ended = endsWithin(cartridge, 5)
        kill(holder, SIGKILL)
        if !ended {
            kill(cartridge, SIGKILL)
        }
        XCTAssertTrue(ended, "the cartridge outlived its killed host by 5 s")
    }

    /// Start the cartridge as this test's own, shake hands and send the
    /// host's policy (a runtime serves no routed request before it).
    private func startCartridge() throws -> (Started, FrameReader, FrameWriter) {
        let cartridge = try start(product("capdag-lifecycle-cartridge"), [], ownGroup: false)
        let reader = FrameReader(handle: cartridge.stdout)
        let writer = FrameWriter(handle: cartridge.stdin)
        _ = try performHandshakeWithManifest(reader: reader, writer: writer)
        try writer.write(Frame.policy(HostPolicy(network: .offline)))
        return (cartridge, reader, writer)
    }

    /// Close the cartridge's stdin and hold it to exiting with status 0
    /// within 3 s; how long it took, nil when it did not. What it still writes
    /// is read, as a host that closed its side reads to the end.
    @discardableResult
    private func closeStdinAndExpectExit(_ cartridge: Started) -> TimeInterval? {
        let stdout = cartridge.stdout
        Thread.detachNewThread { _ = stdout.readDataToEndOfFile() }
        cartridge.stdin.closeFile()
        let closed = Date()
        let deadline = closed.addingTimeInterval(3)
        var status: Int32 = 0
        while Date() < deadline {
            if waitpid(cartridge.pid, &status, WNOHANG) == cartridge.pid {
                XCTAssertTrue(status & 0x7f == 0 && (status >> 8) & 0xff == 0, "it exits with status 0: \(status)")
                return Date().timeIntervalSince(closed)
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        kill(cartridge.pid, SIGKILL)
        _ = waitpid(cartridge.pid, &status, 0)
        XCTFail("the cartridge outlived its closed stdin by 3 s")
        return nil
    }

    // TEST7491: a cartridge whose handler reads its input whole while the
    // host streams a feed into it, with no end, exits within 3 s of its stdin
    // closing, with status 0: the handler's input ends and it returns.
    func test7491_aHandlerReadingAFeedWholeDoesNotOutliveStdin() throws {
        let (cartridge, _, writer) = try startCartridge()
        let rid = MessageId.newUUID()
        let seq = SeqAssigner()
        func send(_ frame: Frame) throws {
            var frame = frame
            seq.assign(&frame)
            try writer.write(frame)
        }
        try send(Frame.req(id: rid, capUrn: Self.drainCap, payload: Data(), contentType: "application/cbor"))
        try send(Frame.streamStartUnbounded(reqId: rid, streamId: "input", mediaUrn: "media:enc=utf8;chunk-stream", isSequence: true))
        for index in UInt64(0)..<3 {
            let payload = Data(CBOR.byteString(Array(repeating: UInt8(index), count: 16)).encode())
            try send(Frame.chunk(reqId: rid, streamId: "input", seq: index, payload: payload, chunkIndex: index, checksum: Frame.computeChecksum(payload)))
        }
        // The runtime takes the request before it sees its stdin end (frames
        // are taken in order); the pause lets the handler be reading when it
        // does.
        Thread.sleep(forTimeInterval: 0.5)
        closeStdinAndExpectExit(cartridge)
    }

    // TEST7493: a cartridge whose handler reads a live feed it opened itself
    // (a family of its own, here endless ticks) with no stop condition exits
    // within 3 s of its stdin closing, with status 0: the feed is closed.
    func test7493_aHandlerReadingItsOwnLiveFeedDoesNotOutliveStdin() throws {
        let (cartridge, _, writer) = try startCartridge()
        let rid = MessageId.newUUID()
        let seq = SeqAssigner()
        func send(_ frame: Frame) throws {
            var frame = frame
            seq.assign(&frame)
            try writer.write(frame)
        }
        let selector = Data(CBOR.utf8String(#"{"params":{}}"#).encode())
        try send(Frame.req(id: rid, capUrn: Self.ticksCap, payload: Data(), contentType: "application/cbor"))
        try send(Frame.streamStart(reqId: rid, streamId: "ref", mediaUrn: "media:live;ticks"))
        try send(Frame.chunk(reqId: rid, streamId: "ref", seq: 0, payload: selector, chunkIndex: 0, checksum: Frame.computeChecksum(selector)))
        try send(Frame.streamEnd(reqId: rid, streamId: "ref", chunkCount: 1))
        try send(Frame.end(id: rid))
        // The feed is opened and drained by the handler, which answers
        // nothing until it ends: the pause lets it run.
        Thread.sleep(forTimeInterval: 0.5)
        closeStdinAndExpectExit(cartridge)
    }

    // TEST7494: what a feed kept for a handler that started late is dropped
    // when the host goes, not delivered: a handler with many seconds of it
    // still to read sees its input end at once, and the cartridge exits with
    // status 0 because the handler returned, before the grace for one that
    // does not is over.
    func test7494_whatAFeedKeptIsDroppedWhenTheHostGoes() throws {
        let (cartridge, reader, writer) = try startCartridge()
        let rid = MessageId.newUUID()
        let seq = SeqAssigner()
        func send(_ frame: Frame) throws {
            var frame = frame
            seq.assign(&frame)
            try writer.write(frame)
        }
        let selector = Data(CBOR.utf8String(#"{"params":{}}"#).encode())
        try send(Frame.req(id: rid, capUrn: Self.slowTicksCap, payload: Data(), contentType: "application/cbor"))
        try send(Frame.streamStart(reqId: rid, streamId: "ref", mediaUrn: "media:live;ticks"))
        try send(Frame.chunk(reqId: rid, streamId: "ref", seq: 0, payload: selector, chunkIndex: 0, checksum: Frame.computeChecksum(selector)))
        try send(Frame.streamEnd(reqId: rid, streamId: "ref", chunkCount: 1))
        try send(Frame.end(id: rid))
        // A second of ticks is kept by the time the handler reads its first.
        while true {
            let frame = try XCTUnwrap(try reader.read(), "the cartridge runs until its handler reads")
            if frame.frameType == .err {
                XCTFail("the handler reads: \(frame.errorMessage ?? "")")
                kill(cartridge.pid, SIGKILL)
                return
            }
            if frame.id == rid && frame.logMessage == "reading" {
                break
            }
        }
        let took = try XCTUnwrap(closeStdinAndExpectExit(cartridge))
        XCTAssertLessThan(
            took, CartridgeRuntime.hostGoneGrace * 0.75,
            "it exited only when the grace for a handler that does not return was over: what the feed kept was still being delivered"
        )
    }
}
