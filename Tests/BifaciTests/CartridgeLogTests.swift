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
            Log(level: $0.logLevel ?? "", attributionClass: try? $0.attributionClass(), message: $0.logMessage ?? "")
        }
    }

    var ids: [MessageId] {
        lock.lock()
        defer { lock.unlock() }
        return frames.map { $0.id }
    }
}

/// The thread the caller runs on.
private func currentThread() -> mach_port_t {
    pthread_mach_thread_np(pthread_self())
}

/// A task executor with one thread of its own: every job of a task that
/// prefers it runs on that thread, which is none of the cooperative pool's.
@available(macOS 15.0, iOS 18.0, *)
private final class OwnThreadExecutor: TaskExecutor, @unchecked Sendable {
    private let condition = NSCondition()
    private var jobs: [UnownedJob] = []
    private var stopped = false

    init() {
        let thread = Thread { [self] in serve() }
        thread.start()
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        condition.lock()
        jobs.append(job)
        condition.signal()
        condition.unlock()
    }

    /// End the thread once the jobs it has are run.
    func stop() {
        condition.lock()
        stopped = true
        condition.signal()
        condition.unlock()
    }

    private func serve() {
        while true {
            condition.lock()
            while jobs.isEmpty && !stopped {
                condition.wait()
            }
            if jobs.isEmpty {
                condition.unlock()
                return
            }
            let job = jobs.removeFirst()
            condition.unlock()
            job.runSynchronously(on: asUnownedTaskExecutor())
        }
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

    // TEST7289: a task the handler starts logs to the handler's request,
    // wherever it runs: here on a thread of its own, never the handler's, so
    // the request reaches it only as the task carries it.
    func test7289_aTaskTheHandlerStartsLogsToItsRequest() async throws {
        guard #available(macOS 15.0, iOS 18.0, *) else {
            throw XCTSkip("a task kept off the handler's thread needs a task executor (macOS 15, iOS 18)")
        }
        CartridgeLog.setLevel(.warn)
        let (sent, logs) = request(3)
        let ownThread = OwnThreadExecutor()
        defer { ownThread.stop() }
        let (handlerThread, taskThread) = await CartridgeLog.$request.withValue(logs) {
            let handlerThread = currentThread()
            let taskThread = await Task(executorPreference: ownThread) {
                CartridgeLog.warn("from the task")
                return currentThread()
            }.value
            return (handlerThread, taskThread)
        }
        XCTAssertNotEqual(handlerThread, taskThread, "the task runs on a thread other than the handler's")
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
        try CborRuntimeTests.writeWithXid(
            engineWriter,
            CborRuntimeTests.addressed(
                Frame.req(id: MessageId.newUUID(), capUrn: "cap:broken", payload: Data(), contentType: "text/plain"),
                to: try host.cartridgeAddressForTest(0)
            ),
            xid: MessageId.newUUID()
        )
        let frame = try CborRuntimeTests.readProtocolFrame(engineReader)
        XCTAssertEqual(frame?.frameType, .err)
        XCTAssertEqual(frame?.errorCode, "CARTRIDGE_UNAVAILABLE")
        let message = frame?.errorMessage ?? ""
        XCTAssertTrue(message.contains("HELLO failed"), message)
        XCTAssertTrue(message.contains("stderr:\nthe model file is missing"), "the failure quotes what the cartridge wrote: \(message)")

        engineToHost.fileHandleForWriting.closeFile()
        try? await hostTask.value
    }

    // TEST25066: a cartridge being started holds nothing else up. While one that
    // never greets its host is waited for, a request to another is answered; and
    // when the host ends, the one being started ends with it.
    func test25066_aCartridgeBeingStartedHoldsNoOtherRequestUp() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("test25066-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: dir) }
        let started = dir.appendingPathComponent("started")
        let host = CartridgeHost.withFullPolicy()
        for (name, script) in [
            ("silent", "echo $$ > '\(started.path)'\nexec sleep 300\n"), ("ending", "exit 3\n"),
        ] {
            let cartridgeDir = dir.appendingPathComponent(name)
            try fm.createDirectory(at: cartridgeDir, withIntermediateDirectories: true)
            try Data(#"{"name":"\#(name)","version":"0.0.1","channel":"release","registry_url":null,"entry":"bin","installed_at":"2026-01-01T00:00:00Z","installed_from":"dev"}"#.utf8)
                .write(to: cartridgeDir.appendingPathComponent("cartridge.json"))
            let entryPoint = cartridgeDir.appendingPathComponent("bin")
            try Data("#!/bin/sh\n\(script)".utf8).write(to: entryPoint)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: entryPoint.path)
            host.registerCartridge(path: entryPoint.path, cartridgeDir: cartridgeDir.path, capGroups: capGroupsFromUrns(["cap:\(name)"]), bundleSHA256: nil)
        }

        let engineToHost = Pipe()
        let hostToEngine = Pipe()
        let ended = expectation(description: "a host whose relay has closed does not wait for a start")
        Thread.detachNewThread {
            try? host.run(
                relayRead: engineToHost.fileHandleForReading,
                relayWrite: hostToEngine.fileHandleForWriting
            ) { Data() }
            ended.fulfill()
        }
        let engineWriter = FrameWriter(handle: engineToHost.fileHandleForWriting)
        let engineReader = FrameReader(handle: hostToEngine.fileHandleForReading)
        let ids = [MessageId.newUUID(), MessageId.newUUID()]
        for (n, cap) in ["cap:silent", "cap:ending"].enumerated() {
            try CborRuntimeTests.writeWithXid(
                engineWriter,
                CborRuntimeTests.addressed(
                    Frame.req(id: ids[n], capUrn: cap, payload: Data(), contentType: "text/plain"),
                    to: try host.cartridgeAddressForTest(n)
                ),
                xid: MessageId.newUUID()
            )
        }
        let limit = DispatchTime.now().uptimeNanoseconds + 10_000_000_000
        var answered: Frame?
        while answered == nil, try engineReader.waitReadable(untilNanos: limit), let frame = try engineReader.read() {
            if frame.frameType == .err { answered = frame }
        }
        XCTAssertEqual(answered?.id, ids[1], "answered while the first is waited for, whose own request goes on waiting")

        // The start writes its process id as it runs.
        var pid: pid_t?
        for _ in 0..<500 where pid == nil {
            pid = (try? String(contentsOf: started, encoding: .utf8)).flatMap {
                pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            if pid == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        }
        let process = try XCTUnwrap(pid, "the silent one was started")
        try engineToHost.fileHandleForWriting.close()
        await fulfillment(of: [ended], timeout: 10)
        // The start itself collects the process its host stopped.
        for _ in 0..<500 where kill(process, 0) == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNotEqual(kill(process, 0), 0, "the one being started ended with its host")
    }

    // TEST1714: a cartridge that ends while it starts, before it greets its
    // host, is said to have: the request that started it is answered
    // CARTRIDGE_UNAVAILABLE with how the process ended and what it wrote on
    // stderr, and the failure is recorded against the cartridge and advertised.
    func test1714_aCartridgeThatEndsWhileStartingAnswersItsRequestWithHow() async throws {
        let fm = FileManager.default
        let cartridgeDir = fm.temporaryDirectory.appendingPathComponent("test1714-\(UUID().uuidString)")
        try fm.createDirectory(at: cartridgeDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: cartridgeDir) }
        try Data(#"{"name":"ending","version":"0.0.1","channel":"release","registry_url":null,"entry":"bin","installed_at":"2026-01-01T00:00:00Z","installed_from":"dev"}"#.utf8)
            .write(to: cartridgeDir.appendingPathComponent("cartridge.json"))
        let entryPoint = cartridgeDir.appendingPathComponent("bin")
        try Data("#!/bin/sh\necho 'the model file is missing' >&2\nexit 3\n".utf8).write(to: entryPoint)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: entryPoint.path)

        let engineToHost = Pipe()
        let hostToEngine = Pipe()
        let host = CartridgeHost.withFullPolicy()
        host.registerCartridge(path: entryPoint.path, cartridgeDir: cartridgeDir.path, capGroups: capGroupsFromUrns(["cap:ending"]), bundleSHA256: nil)
        let hostTask = Task.detached { @Sendable in
            try host.run(
                relayRead: engineToHost.fileHandleForReading,
                relayWrite: hostToEngine.fileHandleForWriting
            ) { Data() }
        }
        let engineWriter = FrameWriter(handle: engineToHost.fileHandleForWriting)
        let engineReader = FrameReader(handle: hostToEngine.fileHandleForReading)
        try CborRuntimeTests.writeWithXid(
            engineWriter,
            CborRuntimeTests.addressed(
                Frame.req(id: MessageId.newUUID(), capUrn: "cap:ending", payload: Data(), contentType: "text/plain"),
                to: try host.cartridgeAddressForTest(0)
            ),
            xid: MessageId.newUUID()
        )
        let frame = try CborRuntimeTests.readProtocolFrame(engineReader)
        XCTAssertEqual(frame?.frameType, .err)
        XCTAssertEqual(frame?.errorCode, "CARTRIDGE_UNAVAILABLE")
        let message = frame?.errorMessage ?? ""
        XCTAssertTrue(message.contains("ended while starting (exit code 3)"), "how it ended is said: \(message)")
        XCTAssertTrue(message.contains("stderr:\nthe model file is missing"), "what it wrote is quoted: \(message)")
        let advertised = host.installedCartridgeRecordsForTest()
        XCTAssertEqual(advertised.count, 1)
        let error = try XCTUnwrap(advertised.first?.attachmentError, "the failure is advertised")
        XCTAssertEqual(error.kind, .handshakeFailed)
        XCTAssertEqual(error.message, message, "the inventory says what the request was told")

        engineToHost.fileHandleForWriting.closeFile()
        try? await hostTask.value
    }

    /// Where SwiftPM put this package's built products: beside the test
    /// bundle.
    private var productsDirectory: URL {
        for bundle in Bundle.allBundles where bundle.bundlePath.hasSuffix(".xctest") {
            return bundle.bundleURL.deletingLastPathComponent()
        }
        return Bundle.main.bundleURL
    }

    // TEST8086: a cartridge that dies while it handles a request is reported
    // with what it wrote on stderr as it went: here one that ends its process
    // as a native library's abort would (Tests/DyingCartridge).
    func test8086_aCartridgesDeathQuotesItsStderr() async throws {
        let dier = productsDirectory.appendingPathComponent("capdag-dying-cartridge")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: dier.path), "the test cartridge is built: \(dier.path)")

        let fm = FileManager.default
        let cartridgeDir = fm.temporaryDirectory.appendingPathComponent("test8086-\(UUID().uuidString)")
        try fm.createDirectory(at: cartridgeDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: cartridgeDir) }
        try Data(#"{"name":"dier","version":"1.0.0","channel":"release","registry_url":null,"entry":"bin","installed_at":"2026-01-01T00:00:00Z","installed_from":"dev"}"#.utf8)
            .write(to: cartridgeDir.appendingPathComponent("cartridge.json"))
        let entryPoint = cartridgeDir.appendingPathComponent("bin")
        try Data("#!/bin/sh\nexec '\(dier.path)'\n".utf8).write(to: entryPoint)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: entryPoint.path)

        let dieCap = "cap:in=media:;test-die;out=media:"
        let engineToHost = Pipe()
        let hostToEngine = Pipe()
        let host = CartridgeHost.withFullPolicy()
        host.registerCartridge(path: entryPoint.path, cartridgeDir: cartridgeDir.path, capGroups: capGroupsFromUrns([dieCap]), bundleSHA256: nil)
        let hostTask = Task.detached { @Sendable in
            try host.run(
                relayRead: engineToHost.fileHandleForReading,
                relayWrite: hostToEngine.fileHandleForWriting
            ) { Data() }
        }
        let engineWriter = FrameWriter(handle: engineToHost.fileHandleForWriting)
        let engineReader = FrameReader(handle: hostToEngine.fileHandleForReading)
        let requestId = MessageId.newUUID()
        let xid = MessageId.newUUID()
        try CborRuntimeTests.writeWithXid(
            engineWriter,
            CborRuntimeTests.addressed(
                Frame.req(id: requestId, capUrn: dieCap, payload: Data(), contentType: "application/cbor"),
                to: try host.cartridgeAddressForTest(0)
            ),
            xid: xid
        )
        try CborRuntimeTests.writeWithXid(engineWriter, Frame.end(id: requestId, finalPayload: nil), xid: xid)

        var died: Frame?
        while let frame = try CborRuntimeTests.readProtocolFrame(engineReader) {
            if frame.frameType == .err {
                died = frame
                break
            }
        }
        XCTAssertEqual(died?.errorCode, "CARTRIDGE_DIED")
        let message = died?.errorMessage ?? ""
        XCTAssertTrue(message.contains("the native library aborted"), "the death quotes the cartridge's stderr: \(message)")

        engineToHost.fileHandleForWriting.closeFile()
        try? await hostTask.value
    }
}
