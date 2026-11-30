import XCTest
import Foundation
@testable import Bifaci
import Ops

/// A request's LOG frames, as sent.
private final class SentLogs: FrameSender, @unchecked Sendable {
    struct Log: Equatable {
        let level: String
        let attributionClass: AttributionClass?
        let message: String
    }

    private let lock = NSLock()
    private var frames: [Frame] = []

    func send(_ frame: Frame) throws {
        lock.lock()
        frames.append(frame)
        lock.unlock()
    }

    var logs: [Log] {
        lock.lock()
        defer { lock.unlock() }
        return frames.filter { $0.frameType == .log }.map {
            Log(level: $0.logLevel ?? "", attributionClass: $0.attributionClass, message: $0.logMessage ?? "")
        }
    }

    var ids: [MessageId] {
        lock.lock()
        defer { lock.unlock() }
        return frames.map { $0.id }
    }
}

final class CartridgeLogTests: XCTestCase {
    private var levelBefore: CartridgeLogLevel = .default

    override func setUp() {
        super.setUp()
        levelBefore = CartridgeLog.level
    }

    override func tearDown() {
        CartridgeLog.setLevel(levelBefore)
        super.tearDown()
    }

    private func capGroupsFromUrns(_ urns: [String]) -> [CapGroup] {
        [CapGroup(name: "test", caps: urns.map { CapDefinition(urn: $0, title: "test", aliases: ["test"]) })]
    }

    private func request(_ id: UInt64) -> (SentLogs, ProgressSender) {
        let sent = SentLogs()
        return (sent, ProgressSender(sender: sent, requestId: .uint(id), routingId: nil))
    }

    // TEST7291: a call made while a request is handled is a LOG frame on that
    // request: its level, its message, and the internal class unless another
    // is given typed; calls below the level the host asked for are not sent.
    func test7291_aCallInARequestIsItsLogFrame() async {
        CartridgeLog.setLevel(.info)
        let (sent, logs) = request(7)
        await CartridgeLog.$request.withValue(logs) {
            CartridgeLog.warn("the copy is removed path=/m")
            CartridgeLog.info("fetched")
            CartridgeLog.warn("the registry did not answer", as: .environment)
            CartridgeLog.debug("not sent")
        }
        XCTAssertEqual(sent.logs, [
            .init(level: "warn", attributionClass: .internal, message: "the copy is removed path=/m"),
            .init(level: "info", attributionClass: .internal, message: "fetched"),
            .init(level: "warn", attributionClass: .environment, message: "the registry did not answer"),
        ])
        XCTAssertTrue(sent.ids.allSatisfy { $0 == .uint(7) }, "each is the request's own")
    }

    // TEST7287: a call under no request goes nowhere, and each request's calls
    // go to that request alone.
    func test7287_aCallOutsideARequestGoesNowhere() async {
        CartridgeLog.setLevel(.warn)
        let (first, firstLogs) = request(1)
        let (second, secondLogs) = request(2)
        CartridgeLog.warn("before any request")
        await CartridgeLog.$request.withValue(firstLogs) { CartridgeLog.warn("first") }
        await CartridgeLog.$request.withValue(secondLogs) { CartridgeLog.warn("second") }
        CartridgeLog.warn("after them")
        XCTAssertEqual(first.logs, [.init(level: "warn", attributionClass: .internal, message: "first")])
        XCTAssertEqual(second.logs, [.init(level: "warn", attributionClass: .internal, message: "second")])
    }

    // TEST7288: the level variable takes the six level words and nothing else,
    // and a host names its own level as one of them.
    func test7288_levelWords() throws {
        for word in ["off", "error", "warn", "info", "debug", "trace"] {
            XCTAssertEqual(try CartridgeLogLevel.fromEnvironment([cartridgeLogLevelEnv: word]).word, word)
        }
        XCTAssertEqual(try CartridgeLogLevel.fromEnvironment([:]), .warn)
        for wrong in ["WARN", "warning", ""] {
            XCTAssertThrowsError(try CartridgeLogLevel.fromEnvironment([cartridgeLogLevelEnv: wrong])) { error in
                XCTAssertTrue("\(error)".contains(cartridgeLogLevelEnv), "\(wrong) is refused naming the variable: \(error)")
            }
        }
        XCTAssertNotNil(CartridgeLogLevel(word: CartridgeHost.hostLogLevel.word))
    }

    // TEST7289: a task the handler starts logs to the handler's request.
    func test7289_aTaskTheHandlerStartsLogsToItsRequest() async {
        CartridgeLog.setLevel(.warn)
        let (sent, logs) = request(3)
        await CartridgeLog.$request.withValue(logs) {
            await Task { CartridgeLog.warn("from the task") }.value
        }
        XCTAssertEqual(sent.logs, [.init(level: "warn", attributionClass: .internal, message: "from the task")])
    }

    // TEST7290: a cartridge started with a level the variable does not name
    // stops before its handshake, naming the variable.
    func test7290_anUnknownLevelStopsTheCartridgeBeforeItsHandshake() throws {
        let runtime = CartridgeRuntime(manifest: CartridgeRuntimeTests.testManifestData)
        setenv(cartridgeLogLevelEnv, "loud", 1)
        defer { unsetenv(cartridgeLogLevelEnv) }
        XCTAssertThrowsError(try runtime.run()) { error in
            XCTAssertEqual(error as? CartridgeLogError, .unknownLevel("loud"))
            XCTAssertTrue("\(error)".contains(cartridgeLogLevelEnv))
        }
    }

    // TEST8085: a start that fails its handshake quotes what the cartridge
    // wrote on stderr: here a cartridge that says why and exits before its
    // HELLO.
    func test8085_aFailedHandshakeQuotesTheCartridgesStderr() async throws {
        let fm = FileManager.default
        let cartridgeDir = fm.temporaryDirectory.appendingPathComponent("test8085-\(UUID().uuidString)")
        try fm.createDirectory(at: cartridgeDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: cartridgeDir) }
        try Data(#"{"name":"broken","version":"0.0.1","channel":"release","registry_url":null,"entry":"bin","installed_at":"2026-01-01T00:00:00Z","installed_from":"dev"}"#.utf8)
            .write(to: cartridgeDir.appendingPathComponent("cartridge.json"))
        let entryPoint = cartridgeDir.appendingPathComponent("bin")
        try Data("#!/bin/sh\necho 'the model file is missing' >&2\nexit 3\n".utf8).write(to: entryPoint)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: entryPoint.path)

        let engineToHost = Pipe()
        let hostToEngine = Pipe()
        let host = CartridgeHost.withFullPolicy()
        host.registerCartridge(path: entryPoint.path, cartridgeDir: cartridgeDir.path, capGroups: capGroupsFromUrns(["cap:broken"]), bundleSHA256: nil)
        let hostTask = Task.detached { @Sendable in
            try host.run(
                relayRead: engineToHost.fileHandleForReading,
                relayWrite: hostToEngine.fileHandleForWriting
            ) { Data() }
        }
        let engineWriter = FrameWriter(handle: engineToHost.fileHandleForWriting)
        let engineReader = FrameReader(handle: hostToEngine.fileHandleForReading)
        try RuntimeTests.writeWithXid(
            engineWriter,
            Frame.req(id: MessageId.newUUID(), capUrn: "cap:broken", payload: Data(), contentType: "text/plain"),
            xid: MessageId.newUUID()
        )
        let frame = try RuntimeTests.readProtocolFrame(engineReader)
        XCTAssertEqual(frame?.frameType, .err)
        XCTAssertEqual(frame?.errorCode, "SPAWN_FAILED")
        let message = frame?.errorMessage ?? ""
        XCTAssertTrue(message.contains("HELLO failed"), message)
        XCTAssertTrue(message.contains("stderr:\nthe model file is missing"), "the failure quotes what the cartridge wrote: \(message)")

        engineToHost.fileHandleForWriting.closeFile()
        try? await hostTask.value
    }
}
