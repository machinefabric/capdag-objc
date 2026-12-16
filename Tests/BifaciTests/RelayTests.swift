import XCTest
@testable import Bifaci

@available(macOS 10.15.4, iOS 13.4, *)
class CborRelayTests: XCTestCase {

    // MARK: - Helpers

    /// Create a pipe pair for relay testing.
    /// Returns (reader FileHandle, writer FileHandle).
    private func createPipe() -> (read: FileHandle, write: FileHandle) {
        let pipe = Pipe()
        return (pipe.fileHandleForReading, pipe.fileHandleForWriting)
    }

    // MARK: - TEST404: Slave sends RelayNotify on connect

    // TEST404: Slave sends RelayNotify on connect (initial_notify parameter)
    func test404_slaveSendsRelayNotifyOnConnect() throws {
        let manifest = "{\"caps\":[\"cap:test\"]}".data(using: .utf8)!
        let limits = Limits()

        // Socket: slave writes -> master reads
        let socket = createPipe()
        let socketWriter = FrameWriter(handle: socket.write)
        let socketReader = FrameReader(handle: socket.read)

        // Send notify
        try RelaySlave.sendNotify(
            socketWriter: socketWriter,
            manifest: manifest,
            limits: limits
        )
        // Close write end so reader gets frame then EOF
        socket.write.closeFile()

        // Master reads the frame
        let frame = try socketReader.read()
        XCTAssertNotNil(frame)
        XCTAssertEqual(frame!.frameType, .relayNotify)
        XCTAssertEqual(try frame!.relayNotifyManifest(), manifest)
        let extractedLimits = try frame!.relayNotifyLimits()
        XCTAssertEqual(extractedLimits.maxFrame, limits.maxFrame)
        XCTAssertEqual(extractedLimits.maxChunk, limits.maxChunk)
    }

    // MARK: - TEST405: Master reads RelayNotify and extracts manifest + limits

    // TEST405: Master reads RelayNotify and extracts manifest + limits
    func test405_masterReadsRelayNotify() throws {
        let manifest = "{\"caps\":[\"cap:convert\"]}".data(using: .utf8)!
        let limits = Limits(maxFrame: 1_000_000, maxChunk: 64_000)

        let socket = createPipe()
        let socketWriter = FrameWriter(handle: socket.write)
        let socketReader = FrameReader(handle: socket.read)

        // Slave sends RelayNotify
        let frame = Frame.relayNotify(
            manifest: manifest,
            limits: limits
        )
        try socketWriter.write(frame)
        socket.write.closeFile()

        // Master connects
        let master = try RelayMaster.connect(socketReader: socketReader)
        XCTAssertEqual(master.manifest, manifest)
        XCTAssertEqual(master.limits.maxFrame, 1_000_000)
        XCTAssertEqual(master.limits.maxChunk, 64_000)
    }

    // MARK: - TEST406: Slave stores RelayState from master

    // TEST406: Slave stores RelayState from master
    func test406_slaveStoresRelayState() throws {
        let resources = "{\"memory_mb\":4096}".data(using: .utf8)!

        // Socket: master writes -> slave reads
        let socketPipe = createPipe()
        // Local: slave writes -> runtime reads (and local read not used by slave in this test)
        let localReadPipe = createPipe()
        let localWritePipe = createPipe()

        let slave = RelaySlave(localRead: localReadPipe.read, localWrite: localWritePipe.write)

        let socketWriter = FrameWriter(handle: socketPipe.write)

        // Master sends RelayState
        try RelayMaster.sendState(socketWriter: socketWriter, resources: resources)
        socketPipe.write.closeFile()

        // Slave reads frame directly (not via run() since that requires bidirectional)
        let socketReader = FrameReader(handle: socketPipe.read)
        let frame = try socketReader.read()
        XCTAssertNotNil(frame)
        XCTAssertEqual(frame!.frameType, .relayState)
        XCTAssertEqual(frame!.payload, resources)
    }

    // MARK: - TEST407: Protocol frames pass through transparently

    // TEST407: Protocol frames pass through slave transparently (both directions)
    func test407_protocolFramesPassThrough() throws {
        // Socket pair: master <-> slave
        let masterToSlave = createPipe()
        let slaveToMaster = createPipe()
        // Local pair: slave <-> host runtime
        let slaveToRuntime = createPipe()
        let runtimeToSlave = createPipe()

        let reqId = MessageId.newUUID()

        // Slave relay: manually forward one frame each direction
        let masterWriter = FrameWriter(handle: masterToSlave.write)
        let slaveSocketReader = FrameReader(handle: masterToSlave.read)
        let slaveSocketWriter = FrameWriter(handle: slaveToMaster.write)
        let slaveLocalReader = FrameReader(handle: runtimeToSlave.read)
        let slaveLocalWriter = FrameWriter(handle: slaveToRuntime.write)

        // Master sends a REQ through the socket
        let req = Frame.req(id: reqId, capUrn: "cap:test", payload: "hello".data(using: .utf8)!, contentType: "text/plain")
        try masterWriter.write(req)
        masterToSlave.write.closeFile()

        // Runtime sends a CHUNK through the local write
        let chunkId = MessageId.newUUID()
        let chunkPayload = "response".data(using: .utf8)!
        let chunk = Frame.chunk(reqId: chunkId, streamId: "stream-1", seq: 0, payload: chunkPayload, chunkIndex: 0, checksum: Frame.computeChecksum(chunkPayload))
        let runtimeWriter = FrameWriter(handle: runtimeToSlave.write)
        try runtimeWriter.write(chunk)
        runtimeToSlave.write.closeFile()

        // Socket -> local: read REQ, forward to local
        let fromSocket = try slaveSocketReader.read()!
        XCTAssertEqual(fromSocket.frameType, .req)
        try slaveLocalWriter.write(fromSocket)
        slaveToRuntime.write.closeFile()

        // Local -> socket: read CHUNK, forward to socket
        let fromLocal = try slaveLocalReader.read()!
        XCTAssertEqual(fromLocal.frameType, .chunk)
        try slaveSocketWriter.write(fromLocal)
        slaveToMaster.write.closeFile()

        // Runtime reads the forwarded REQ
        let runtimeReader = FrameReader(handle: slaveToRuntime.read)
        let runtimeFrame = try runtimeReader.read()!
        XCTAssertEqual(runtimeFrame.frameType, .req)
        XCTAssertEqual(runtimeFrame.cap, "cap:test")
        XCTAssertEqual(runtimeFrame.payload, "hello".data(using: .utf8)!)

        // Master reads the forwarded CHUNK
        let masterReader = FrameReader(handle: slaveToMaster.read)
        let masterFrame = try masterReader.read()!
        XCTAssertEqual(masterFrame.frameType, .chunk)
        XCTAssertEqual(masterFrame.payload, "response".data(using: .utf8)!)
    }

    // MARK: - TEST408: RelayNotify/RelayState are NOT forwarded

    // TEST408: RelayNotify/RelayState are NOT forwarded through relay
    func test408_relayFramesNotForwarded() throws {
        // Master sends RelayState then a normal REQ
        let socketPipe = createPipe()
        let localWritePipe = createPipe()

        let masterWriter = FrameWriter(handle: socketPipe.write)
        let socketReader = FrameReader(handle: socketPipe.read)
        let localWriter = FrameWriter(handle: localWritePipe.write)

        // Send RelayState (should be intercepted)
        let state = Frame.relayState(resources: "{\"memory\":1024}".data(using: .utf8)!)
        try masterWriter.write(state)

        // Send normal REQ (should pass through)
        let req = Frame.req(id: .newUUID(), capUrn: "cap:test", payload: Data(), contentType: "text/plain")
        try masterWriter.write(req)
        socketPipe.write.closeFile()

        // Read first frame — RelayState, should NOT be forwarded
        let frame1 = try socketReader.read()!
        XCTAssertEqual(frame1.frameType, .relayState)
        // Store it (as slave would)
        let storedResources = frame1.payload!
        XCTAssertEqual(storedResources, "{\"memory\":1024}".data(using: .utf8)!)

        // Read second frame — REQ, should be forwarded
        let frame2 = try socketReader.read()!
        XCTAssertEqual(frame2.frameType, .req)
        try localWriter.write(frame2)
    }

    // MARK: - TEST409: Slave injects RelayNotify mid-stream

    // TEST409: Slave can inject RelayNotify mid-stream (cap change)
    func test409_slaveInjectsRelayNotifyMidstream() throws {
        let socketPipe = createPipe()
        let socketWriter = FrameWriter(handle: socketPipe.write)
        let socketReader = FrameReader(handle: socketPipe.read)
        let limits = Limits()

        // Send initial RelayNotify
        let initial = "{\"caps\":[\"cap:test\"]}".data(using: .utf8)!
        try RelaySlave.sendNotify(socketWriter: socketWriter, manifest: initial, limits: limits)

        // Forward a normal CHUNK frame
        let chunkPay = "data".data(using: .utf8)!
        let chunk = Frame.chunk(reqId: .newUUID(), streamId: "stream-1", seq: 0, payload: chunkPay, chunkIndex: 0, checksum: Frame.computeChecksum(chunkPay))
        try socketWriter.write(chunk)

        // Inject updated RelayNotify (new cap discovered)
        let updated = "{\"caps\":[\"cap:test\",\"cap:convert\"]}".data(using: .utf8)!
        try RelaySlave.sendNotify(socketWriter: socketWriter, manifest: updated, limits: limits)
        socketPipe.write.closeFile()

        // Read initial RelayNotify
        let f1 = try socketReader.read()!
        XCTAssertEqual(f1.frameType, .relayNotify)
        XCTAssertEqual(try f1.relayNotifyManifest(), initial)

        // Read CHUNK (passed through)
        let f2 = try socketReader.read()!
        XCTAssertEqual(f2.frameType, .chunk)

        // Read updated RelayNotify
        let f3 = try socketReader.read()!
        XCTAssertEqual(f3.frameType, .relayNotify)
        XCTAssertEqual(try f3.relayNotifyManifest(), updated)
    }

    // MARK: - TEST410: Master receives updated RelayNotify

    // TEST410: Master receives updated RelayNotify (cap change callback via read_frame)
    func test410_masterReceivesUpdatedRelayNotify() throws {
        let socketPipe = createPipe()
        let socketWriter = FrameWriter(handle: socketPipe.write)
        let socketReader = FrameReader(handle: socketPipe.read)

        let limits = Limits(maxFrame: 2_000_000, maxChunk: 100_000)

        // Initial RelayNotify
        let initialManifest = "{\"caps\":[{\"urn\":\"cap:effect=none\",\"title\":\"Identity\",\"aliases\":[\"identity\"]},{\"urn\":\"cap:in=media:;a;out=media:\",\"title\":\"A\",\"aliases\":[\"a\"]}]}".data(using: .utf8)!
        let initial = Frame.relayNotify(manifest: initialManifest, limits: limits)
        try socketWriter.write(initial)

        // Normal frame
        let end1 = Frame.end(id: .newUUID())
        try socketWriter.write(end1)

        // Updated RelayNotify with new limits
        let updatedManifest = "{\"caps\":[{\"urn\":\"cap:effect=none\",\"title\":\"Identity\",\"aliases\":[\"identity\"]},{\"urn\":\"cap:in=media:;a;out=media:\",\"title\":\"A\",\"aliases\":[\"a\"]},{\"urn\":\"cap:in=media:;b;out=media:\",\"title\":\"B\",\"aliases\":[\"b\"]}]}".data(using: .utf8)!
        let updatedLimits = Limits(maxFrame: 3_000_000, maxChunk: 200_000, maxReorderBuffer: 64)
        let updated = Frame.relayNotify(manifest: updatedManifest, limits: updatedLimits)
        try socketWriter.write(updated)

        // Another normal frame
        let end2 = Frame.end(id: .newUUID())
        try socketWriter.write(end2)
        socketPipe.write.closeFile()

        // Master connects
        let master = try RelayMaster.connect(socketReader: socketReader)
        XCTAssertEqual(master.manifest, initialManifest)
        XCTAssertEqual(master.limits.maxFrame, 2_000_000)

        // First non-relay frame
        let f1 = try master.readFrame(socketReader: socketReader)!
        XCTAssertEqual(f1.frameType, .end)

        // readFrame should have intercepted the updated RelayNotify
        let f2 = try master.readFrame(socketReader: socketReader)!
        XCTAssertEqual(f2.frameType, .end)

        // Manifest and limits should be updated
        XCTAssertEqual(master.manifest, updatedManifest)
        XCTAssertEqual(master.limits.maxFrame, 3_000_000)
        XCTAssertEqual(master.limits.maxChunk, 200_000)
    }

    // MARK: - TEST411: Socket close detection

    // TEST411: Socket close detection (both directions)
    func test411_socketCloseDetection() throws {
        // Master -> slave: master closes, slave detects
        let pipe1 = createPipe()
        pipe1.write.closeFile() // Close immediately
        let reader1 = FrameReader(handle: pipe1.read)
        let result1 = try reader1.read()
        XCTAssertNil(result1, "closed socket must return nil")

        // Slave -> master: slave sends RelayNotify then closes
        let pipe2 = createPipe()
        let writer2 = FrameWriter(handle: pipe2.write)
        let reader2 = FrameReader(handle: pipe2.read)

        let notify = Frame.relayNotify(manifest: "[]".data(using: .utf8)!, limits: Limits())
        try writer2.write(notify)
        pipe2.write.closeFile()

        let master = try RelayMaster.connect(socketReader: reader2)
        XCTAssertNotNil(master)
        let result2 = try master.readFrame(socketReader: reader2)
        XCTAssertNil(result2, "closed socket must return nil")
    }

    // MARK: - TEST412: Bidirectional concurrent frame flow

    // TEST412: Bidirectional concurrent frame flow through relay
    func test412_bidirectionalConcurrentFlow() throws {
        // Socket pair
        let masterToSlave = createPipe()
        let slaveToMaster = createPipe()

        let reqId1 = MessageId.newUUID()
        let reqId2 = MessageId.newUUID()
        let respId = MessageId.newUUID()

        let masterWriter = FrameWriter(handle: masterToSlave.write)
        let slaveSocketReader = FrameReader(handle: masterToSlave.read)
        let slaveSocketWriter = FrameWriter(handle: slaveToMaster.write)
        let masterReader = FrameReader(handle: slaveToMaster.read)

        // Master writes 2 REQ frames
        let req1 = Frame.req(id: reqId1, capUrn: "cap:a", payload: "data-a".data(using: .utf8)!, contentType: "text/plain")
        let req2 = Frame.req(id: reqId2, capUrn: "cap:b", payload: "data-b".data(using: .utf8)!, contentType: "text/plain")
        try masterWriter.write(req1)
        try masterWriter.write(req2)
        masterToSlave.write.closeFile()

        // Read REQs at slave
        let f1 = try slaveSocketReader.read()!
        let f2 = try slaveSocketReader.read()!
        XCTAssertEqual(f1.frameType, .req)
        XCTAssertEqual(f2.frameType, .req)
        XCTAssertEqual(f1.id, reqId1)
        XCTAssertEqual(f2.id, reqId2)

        // Slave writes response frames
        let respPayload = "resp-a".data(using: .utf8)!
        let chunk = Frame.chunk(reqId: respId, streamId: "s1", seq: 0, payload: respPayload, chunkIndex: 0, checksum: Frame.computeChecksum(respPayload))
        let end = Frame.end(id: respId)
        try slaveSocketWriter.write(chunk)
        try slaveSocketWriter.write(end)
        slaveToMaster.write.closeFile()

        // Master reads responses
        let r1 = try masterReader.read()!
        XCTAssertEqual(r1.frameType, .chunk)
        XCTAssertEqual(r1.payload, "resp-a".data(using: .utf8)!)
        let r2 = try masterReader.read()!
        XCTAssertEqual(r2.frameType, .end)
    }

    // TEST414: RelaySlave forwards a host-originated RelayNotify (local→socket),
    // dropping only RelayState. The CartridgeHost publishes capability updates
    // — the installed-cartridge inventory the engine routes by — as RelayNotify
    // frames through the slave's local→socket path; the slave MUST forward
    // them. Regression lock for the drift (reproduced in the go mirror) where
    // Task 2 dropped RelayNotify alongside RelayState, stranding the host's
    // inventory so the engine never learned the cartridge existed. Unlike
    // test407/test408 (which hand-roll the forwarding), this drives the real
    // RelaySlave.run() loop.
    func test414_relaySlaveForwardsHostRelayNotify() throws {
        let masterToSlave = createPipe()   // master → slave (socketRead)
        let slaveToMaster = createPipe()   // slave → master (socketWrite)
        let runtimeToSlave = createPipe()  // host → slave (localRead)
        let slaveToRuntime = createPipe()  // slave → host (localWrite, unused here)

        let slave = RelaySlave(localRead: runtimeToSlave.read, localWrite: slaveToRuntime.write)
        let limits = Limits()
        let initial = "{\"installed_cartridges\":[]}".data(using: .utf8)!

        // run() blocks (spawns its own forwarding threads), so drive it on a
        // background queue and observe the socket side from the test thread.
        DispatchQueue.global(qos: .userInitiated).async {
            try? slave.run(
                socketRead: masterToSlave.read,
                socketWrite: slaveToMaster.write,
                initialNotify: (manifest: initial, limits: limits)
            )
        }

        let masterReader = FrameReader(handle: slaveToMaster.read)

        // Frame 1: the initial RelayNotify the slave emits on start.
        let f1 = try masterReader.read()!
        XCTAssertEqual(f1.frameType, .relayNotify)

        // Host writes a RelayState (must be DROPPED) then a populated
        // RelayNotify (must be FORWARDED).
        let hostWriter = FrameWriter(handle: runtimeToSlave.write)
        try hostWriter.write(Frame.relayState(resources: "{\"memory\":1}".data(using: .utf8)!))
        let manifest = "{\"installed_cartridges\":[{\"id\":\"CartA\"}]}".data(using: .utf8)!
        try hostWriter.write(Frame.relayNotify(manifest: manifest, limits: limits))

        // The next frame the master sees MUST be the RelayNotify — proving the
        // RelayState was dropped and the RelayNotify forwarded (not the reverse).
        let f2 = try masterReader.read()!
        XCTAssertEqual(f2.frameType, .relayNotify,
                       "RelayState must be dropped, RelayNotify forwarded")
        XCTAssertEqual(try f2.relayNotifyManifest(), manifest)

        // Terminate the slave: EOF its local + socket readers so run() returns.
        runtimeToSlave.write.closeFile()
        masterToSlave.write.closeFile()
    }

    // TEST23740: A relay master reading a flow whose slave left a gap, and a
    // relay slave reading a flow whose master left one, each end with a
    // protocol error naming the flow and the missing seq when the gap's
    // deadline comes, though no further frame arrives and the other side stays
    // open: no relay waits on a gap forever.
    func test23740_masterAndSlaveEndOnAGapPastItsDeadline() throws {
        let deadline = reorderGapDeadlineNanos()
        // The model's clock counts whole milliseconds since the buffer began,
        // so a deadline comes up to a millisecond before the frame's arrival
        // plus the deadline.
        func endsAtTheDeadline(_ waited: UInt64) -> Bool {
            waited + 1_000_000 >= deadline && waited < deadline + 1_000_000_000
        }
        func assertGapError(_ error: Error?, rid: UInt64, _ who: String) {
            guard case FrameError.protocolError(let message)? = error else {
                return XCTFail("\(who): a protocol error, got \(String(describing: error))")
            }
            XCTAssertTrue(message.contains("Reorder gap past its deadline"), "\(who): \(message)")
            XCTAssertTrue(message.contains("flow rid=\(rid)"), "\(who) names the flow: \(message)")
            XCTAssertTrue(message.contains("missing seq 0"), "\(who) names the missing seq: \(message)")
        }
        func gapped(_ rid: UInt64) -> Frame {
            // Seq 1 of the flow, with seq 0 never sent.
            var log = Frame(frameType: .log, id: .uint(rid))
            log.seq = 1
            return log
        }

        // The slave: its master sends seq 1 of flow 42 and nothing more. The
        // slave's socket→local direction ends at the deadline, closing its
        // local side; the host here then closes its own, as CartridgeHost
        // does, and run() throws the slave's first error.
        let masterToSlave = createPipe()
        let slaveToMaster = createPipe()
        let runtimeToSlave = createPipe()
        let slaveToRuntime = createPipe()
        let slave = RelaySlave(localRead: runtimeToSlave.read, localWrite: slaveToRuntime.write)
        /// What a relay's thread saw, read by the test once it signals.
        final class Outcome: @unchecked Sendable {
            private let lock = NSLock()
            private var _error: Error?
            private var _waited: UInt64 = 0
            var error: Error? {
                get { lock.lock(); defer { lock.unlock() }; return _error }
                set { lock.lock(); _error = newValue; lock.unlock() }
            }
            var waited: UInt64 {
                get { lock.lock(); defer { lock.unlock() }; return _waited }
                set { lock.lock(); _waited = newValue; lock.unlock() }
            }
        }
        let slaveOutcome = Outcome()
        let slaveEnded = DispatchSemaphore(value: 0)
        let hostSawEnd = DispatchSemaphore(value: 0)
        let slaveStarted = DispatchTime.now().uptimeNanoseconds
        try FrameWriter(handle: masterToSlave.write).write(gapped(42))
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try slave.run(socketRead: masterToSlave.read, socketWrite: slaveToMaster.write)
            } catch {
                slaveOutcome.error = error
            }
            slaveEnded.signal()
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let hostReader = FrameReader(handle: slaveToRuntime.read)
            while (try? hostReader.read()) != nil {}
            slaveOutcome.waited = DispatchTime.now().uptimeNanoseconds - slaveStarted
            hostSawEnd.signal()
            runtimeToSlave.write.closeFile()
        }

        // The master: its slave sends seq 1 of flow 41 and nothing more.
        let fromSlave = createPipe()
        let slaveWriter = FrameWriter(handle: fromSlave.write)
        try slaveWriter.write(Frame.relayNotify(manifest: "{\"caps\":[]}".data(using: .utf8)!, limits: Limits()))
        let socketReader = FrameReader(handle: fromSlave.read)
        let master = try RelayMaster.connect(socketReader: socketReader)
        let masterOutcome = Outcome()
        let masterEnded = DispatchSemaphore(value: 0)
        let masterStarted = DispatchTime.now().uptimeNanoseconds
        try slaveWriter.write(gapped(41))
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let frame = try master.readFrame(socketReader: socketReader)
                masterOutcome.error = FrameError.invalidFrame("the master read \(String(describing: frame)) where its gap should have ended it")
            } catch {
                masterOutcome.error = error
            }
            masterOutcome.waited = DispatchTime.now().uptimeNanoseconds - masterStarted
            masterEnded.signal()
        }

        let longEnough = DispatchTime.now() + .nanoseconds(Int(deadline)) + .seconds(5)
        XCTAssertEqual(masterEnded.wait(timeout: longEnough), .success, "the master ends at the deadline")
        assertGapError(masterOutcome.error, rid: 41, "the master")
        XCTAssertTrue(endsAtTheDeadline(masterOutcome.waited), "the master ends when the deadline comes, not before and not long after: \(masterOutcome.waited) ns")

        XCTAssertEqual(hostSawEnd.wait(timeout: .now() + 5), .success, "the slave ends its local side at the deadline")
        // What still waits — a relay that did not end — ends on its socket's end.
        fromSlave.write.closeFile()
        masterToSlave.write.closeFile()
        XCTAssertEqual(slaveEnded.wait(timeout: .now() + 5), .success, "run() returns once both directions have ended")
        assertGapError(slaveOutcome.error, rid: 42, "the slave")
        XCTAssertTrue(endsAtTheDeadline(slaveOutcome.waited), "the slave ends when the deadline comes, not before and not long after: \(slaveOutcome.waited) ns")
    }
}
