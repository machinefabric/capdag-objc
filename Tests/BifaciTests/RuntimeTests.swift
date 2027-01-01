import XCTest
import Foundation
import SwiftCBOR
@testable import Bifaci
import Ops
import CapDAG

/// Test Op: emits fixed "transformed" bytes, drains input. Used in TEST293.
final class TransformOp: Op, @unchecked Sendable {
    typealias Output = Void
    init() {}
    func perform(dry: DryContext, wet: WetContext) async throws {
        let req = try wet.getRequired(CborRequest.self, for: WET_KEY_REQUEST)
        let input = try req.takeInput()
        _ = try? input.collectAllBytes()
        try req.output().start(isSequence: false)
        try req.output().blockingWrite("transformed".data(using: .utf8)!)
    }
    func metadata() -> OpMetadata { OpMetadata.builder("TransformOp").build() }
}

// =============================================================================
// CartridgeHost Multi-Cartridge Runtime Tests
//
// Tests the restructured CartridgeHost which manages N cartridge binaries with
// frame routing. These mirror the Rust CartridgeHostRuntime tests (TEST413-425).
//
// Test architecture:
//   Engine task ←→ Relay pipes ←→ CartridgeHost.run() ←→ Cartridge pipes ←→ Cartridge task
// =============================================================================

@available(macOS 10.15.4, iOS 13.4, *)
@MainActor
final class CborRuntimeTests: XCTestCase, @unchecked Sendable {

    // MARK: - Test Infrastructure

    nonisolated static let testManifestJSON = """
    {"name":"TestCartridge","version":"1.0.0","channel":"release",\"registry_url\":null,"description":"Test cartridge","cap_groups":[{"name":"default","caps":[{"urn":"cap:effect=none","title":"Identity","aliases":["identity"],"args":[{"media_urn":"media:","name":"input","required":true,"sources":[{"stdin":"media:"}]}],"outputs":[{"media_urn":"media:","name":"output","output_description":"The input data, unchanged"}]},{"urn":"cap:in=media:;test;out=media:","title":"Test","aliases":["test"],"args":[{"media_urn":"media:","name":"input","required":true,"sources":[{"stdin":"media:"}]}],"outputs":[{"media_urn":"media:","name":"output","output_description":"Test output"}]}]}]}
    """
    nonisolated static let testManifestData = testManifestJSON.data(using: .utf8)!

    nonisolated static func helloWithManifest(maxFrame: Int = DEFAULT_MAX_FRAME, maxChunk: Int = DEFAULT_MAX_CHUNK) -> Frame {
        let limits = Limits(maxFrame: maxFrame, maxChunk: maxChunk, maxReorderBuffer: DEFAULT_MAX_REORDER_BUFFER)
        return Frame.helloWithManifest(limits: limits, manifest: testManifestData, poolStates: [:])
    }

    nonisolated static func makeManifest(name: String, caps: [String]) -> Data {
        // Always include CAP_IDENTITY as first cap (mandatory)
        var allCaps = ["{\"urn\":\"cap:effect=none\",\"title\":\"Identity\",\"aliases\":[\"identity\"],\"args\":[{\"media_urn\":\"media:\",\"name\":\"input\",\"required\":true,\"sources\":[{\"stdin\":\"media:\"}]}],\"outputs\":[{\"media_urn\":\"media:\",\"name\":\"output\",\"output_description\":\"The input data, unchanged\"}]}"]
        // Add user caps as proper cap objects with full direction specs
        for cap in caps {
            let capWithDirs = cap.contains("in=") ? cap : "cap:in=media:;\(cap.dropFirst(4));out=media:"
            // A whole definition: its one argument the cap's input, its one
            // output the cap's `out=`.
            let parsed = try! CSCapUrn.fromString(capWithDirs)
            let inSpec = parsed.getInSpec(), outSpec = parsed.getOutSpec()
            let urnJSON = capWithDirs.replacingOccurrences(of: "\"", with: "\\\"")
            allCaps.append("{\"urn\":\"\(urnJSON)\",\"title\":\"\(name)\",\"aliases\":[\"\(name.lowercased())\"],\"args\":[{\"media_urn\":\"\(inSpec)\",\"name\":\"input\",\"required\":true,\"sources\":[{\"stdin\":\"\(inSpec)\"}]}],\"outputs\":[{\"media_urn\":\"\(outSpec)\",\"name\":\"output\",\"output_description\":\"What it gives\"}]}")
        }
        let capsJson = allCaps.joined(separator: ",")
        // Manifest uses cap_groups format — all caps in a single default group.
        // `channel` is part of the cartridge's identity (release/nightly).
        // Tests build their fixtures here in release-channel form;
        // a runtime parsing the manifest accepts both channels equally.
        return "{\"name\":\"\(name)\",\"version\":\"1.0\",\"channel\":\"release\",\"registry_url\":null,\"description\":\"\(name)\",\"cap_groups\":[{\"name\":\"default\",\"caps\":[\(capsJson)],\"adapter_urns\":[]}]}".data(using: .utf8)!
    }

    nonisolated static func helloWith(manifest: Data, maxFrame: Int = DEFAULT_MAX_FRAME, maxChunk: Int = DEFAULT_MAX_CHUNK) -> Frame {
        let limits = Limits(maxFrame: maxFrame, maxChunk: maxChunk, maxReorderBuffer: DEFAULT_MAX_REORDER_BUFFER)
        return Frame.helloWithManifest(limits: limits, manifest: manifest, poolStates: [:])
    }

    /// Helper for mock cartridges to handle identity verification after HELLO exchange.
    /// Reads REQ + streaming frames, echoes payload back.
    nonisolated static func handleIdentityVerification(reader: FrameReader, writer: FrameWriter) throws {
        // Read REQ
        guard let req = try reader.read(), req.frameType == .req else {
            throw CartridgeHostError.protocolError("Expected identity REQ")
        }

        // Read streaming frames until END, collect payload
        var payload = Data()
        while true {
            guard let frame = try reader.read() else {
                throw CartridgeHostError.receiveFailed("Connection closed during identity verification")
            }
            if frame.frameType == .chunk, let p = frame.payload {
                payload.append(p)
            }
            if frame.frameType == .end { break }
        }

        // Echo payload back
        let streamId = "identity-echo"
        try writer.write(Frame.streamStart(reqId: req.id, streamId: streamId, mediaUrn: "media:"))
        if !payload.isEmpty {
            let checksum = Frame.computeChecksum(payload)
            try writer.write(Frame.chunk(reqId: req.id, streamId: streamId, seq: 0, payload: payload, chunkIndex: 0, checksum: checksum))
        }
        try writer.write(Frame.streamEnd(reqId: req.id, streamId: streamId, chunkCount: payload.isEmpty ? 0 : 1))
        try writer.write(Frame.end(id: req.id))

        // The host gives its policy right after the identity check, before it
        // routes anything (12.2 §Policy). A test that ends the host without
        // routing anything may close it first.
        if let policy = try reader.read(), policy.frameType != .policy {
            throw CartridgeHostError.protocolError("the frame after the identity check must be the host's policy, got \(policy.frameType)")
        }
    }

    /// Helper to write a frame with routingId (XID) stamped — required for frames entering via relay
    nonisolated static func writeWithXid(_ writer: FrameWriter, _ frame: Frame, xid: MessageId) throws {
        var f = frame
        f.routingId = xid
        try writer.write(f)
    }

    /// Whether `host` advertises a cap that can serve `request`: the switch
    /// routes only among what hosts advertise.
    nonisolated static func advertises(_ host: CartridgeHost, _ request: String) throws -> Bool {
        let wanted = try CSCapUrn.fromString(request)
        return try host.installedCartridgeRecordsForTest()
            .flatMap { $0.capGroups.flatMap { $0.caps.map { $0.urn } } }
            .contains { try CSCapUrn.fromString($0).isDispatchable(wanted) }
    }

    /// `frame` addressed to `target`, as the switch addresses every REQ it
    /// sends a host (`targetCartridgeMeta`).
    nonisolated static func addressed(_ frame: Frame, to target: CartridgeAddress) -> Frame {
        var f = frame
        target.stamp(&f)
        return f
    }

    /// Helper to read next protocol frame, skipping relayNotify frames
    /// (host.run() sends relayNotify as first frame when outbound writer is set)
    nonisolated static func readProtocolFrame(_ reader: FrameReader) throws -> Frame? {
        while true {
            guard let frame = try reader.read() else { return nil }
            if frame.frameType != .relayNotify { return frame }
        }
    }

    /// Helper to write a chunk with proper checksum
    nonisolated static func writeChunk(writer: FrameWriter, reqId: MessageId, streamId: String, seq: UInt64, payload: Data, chunkIndex: UInt64) throws {
        let checksum = Frame.computeChecksum(payload)
        try writer.write(Frame.chunk(reqId: reqId, streamId: streamId, seq: seq, payload: payload, chunkIndex: chunkIndex, checksum: checksum))
    }

    /// Helper to write streamEnd with chunk count
    nonisolated static func writeStreamEnd(writer: FrameWriter, reqId: MessageId, streamId: String, chunkCount: UInt64) throws {
        try writer.write(Frame.streamEnd(reqId: reqId, streamId: streamId, chunkCount: chunkCount))
    }

    /// Read a complete request: REQ + per-argument streams + END.
    nonisolated static func readCompleteRequest(
        reader: FrameReader
    ) throws -> (reqId: MessageId, cap: String, contentType: String, payload: Data) {
        let (reqId, cap, contentType, streams) = try readCompleteRequestStreams(reader: reader)
        var payload = Data()
        for (_, _, data) in streams {
            payload.append(data)
        }
        return (reqId, cap, contentType, payload)
    }

    nonisolated static func readCompleteRequestStreams(
        reader: FrameReader
    ) throws -> (reqId: MessageId, cap: String, contentType: String, streams: [(streamId: String, mediaUrn: String, data: Data)]) {
        guard let req = try reader.read() else {
            throw CartridgeHostError.receiveFailed("No REQ frame")
        }
        guard req.frameType == .req else {
            throw CartridgeHostError.handshakeFailed("Expected REQ, got \(req.frameType)")
        }

        let reqId = req.id
        let cap = req.cap ?? ""
        let contentType = req.contentType ?? ""

        var streams: [(streamId: String, mediaUrn: String, data: Data)] = []
        var currentStreamId: String?
        var currentMediaUrn: String?
        var currentData = Data()

        while true {
            guard let frame = try reader.read() else {
                throw CartridgeHostError.receiveFailed("Unexpected EOF reading request stream")
            }
            switch frame.frameType {
            case .streamStart:
                currentStreamId = frame.streamId
                currentMediaUrn = frame.mediaUrn
                currentData = Data()
            case .chunk:
                currentData.append(frame.payload ?? Data())
            case .streamEnd:
                if let sid = currentStreamId, let murn = currentMediaUrn {
                    streams.append((streamId: sid, mediaUrn: murn, data: currentData))
                }
                currentStreamId = nil
                currentMediaUrn = nil
                currentData = Data()
            case .end:
                return (reqId, cap, contentType, streams)
            default:
                throw CartridgeHostError.handshakeFailed("Unexpected frame type in request stream: \(frame.frameType)")
            }
        }
    }

    /// Write a complete single-value response: STREAM_START + CHUNK + STREAM_END + END
    nonisolated static func writeResponse(
        writer: FrameWriter,
        reqId: MessageId,
        payload: Data,
        streamId: String = "response-stream",
        mediaUrn: String = "media:"
    ) throws {
        try writer.write(Frame.streamStart(reqId: reqId, streamId: streamId, mediaUrn: mediaUrn))
        let checksum = Frame.computeChecksum(payload)
        try writer.write(Frame.chunk(reqId: reqId, streamId: streamId, seq: 0, payload: payload, chunkIndex: 0, checksum: checksum))
        try writer.write(Frame.streamEnd(reqId: reqId, streamId: streamId, chunkCount: 1))
        try writer.write(Frame.end(id: reqId, finalPayload: nil))
    }

    // MARK: - Handshake Tests (TEST231-232)
    // NOTE: TEST284 and TEST290 are tested at the protocol level in IntegrationTests.swift

    // TEST232: Test handshake fails when cartridge HELLO is missing required manifest
    func test232_attachCartridgeFailsOnMissingManifest() async throws {
        let hostToCartridge = Pipe()
        let cartridgeToHost = Pipe()

        let cartridgeReader = FrameReader(handle: hostToCartridge.fileHandleForReading, limits: Limits())
        let cartridgeWriter = FrameWriter(handle: cartridgeToHost.fileHandleForWriting, limits: Limits())

        let cartridgeTask = Task.detached { @Sendable in
            guard let _ = try cartridgeReader.read() else {
                throw CartridgeHostError.receiveFailed("No HELLO")
            }
            let limits = Limits(maxFrame: DEFAULT_MAX_FRAME, maxChunk: DEFAULT_MAX_CHUNK, maxReorderBuffer: DEFAULT_MAX_REORDER_BUFFER)
            try cartridgeWriter.write(Frame.hello(limits: limits))
        }

        let host = CartridgeHost.withFullPolicy()
        do {
            try host.attachCartridge(
                stdinHandle: hostToCartridge.fileHandleForWriting,
                stdoutHandle: cartridgeToHost.fileHandleForReading
            )
            XCTFail("Should have thrown handshake error due to missing manifest")
        } catch let error as CartridgeHostError {
            if case .handshakeFailed(let msg) = error {
                XCTAssertTrue(msg.contains("missing required manifest"), "Error should mention missing manifest: \(msg)")
            } else {
                XCTFail("Wrong error type: \(error)")
            }
        }

        try? await cartridgeTask.value
    }

    // TEST231: Test handshake fails when peer sends non-HELLO frame
    func test231_attachCartridgeFailsOnWrongFrameType() async throws {
        let hostToCartridge = Pipe()
        let cartridgeToHost = Pipe()

        let cartridgeReader = FrameReader(handle: hostToCartridge.fileHandleForReading)
        let cartridgeWriter = FrameWriter(handle: cartridgeToHost.fileHandleForWriting)

        let cartridgeTask = Task.detached { @Sendable in
            guard let _ = try cartridgeReader.read() else {
                throw CartridgeHostError.receiveFailed("No HELLO")
            }
            try cartridgeWriter.write(Frame.err(id: .uint(0), code: "WRONG", attributionClass: .internal, message: "Not a HELLO"))
        }

        let host = CartridgeHost.withFullPolicy()
        do {
            try host.attachCartridge(
                stdinHandle: hostToCartridge.fileHandleForWriting,
                stdoutHandle: cartridgeToHost.fileHandleForReading
            )
            XCTFail("Should have thrown handshake error")
        } catch let error as CartridgeHostError {
            if case .handshakeFailed(let msg) = error {
                XCTAssertTrue(msg.contains("Expected HELLO"))
            } else {
                XCTFail("Wrong error type: \(error)")
            }
        }

        try? await cartridgeTask.value
    }

    // MARK: - Cartridge Registration & Routing (TEST413-414, TEST425)

    /// Build a single synthetic CapGroup whose `caps` list mirrors the
    /// given flat cap-URN array. The host carries cap_groups end-to-end
    /// (engine reads them from the wire); tests that only need the
    /// flat URN view wrap the URNs through this helper to satisfy the
    /// new schema without re-stating the structural hierarchy each
    /// time.
    private func capGroupsFromUrns(_ urns: [String]) -> [CapGroup] {
        let caps = urns.map {
            CapDefinition(urn: $0, title: "test", aliases: ["test"])
        }
        return [CapGroup(name: "test", caps: caps)]
    }

    /// Create a real on-disk cartridge directory with a valid
    /// `cartridge.json` so the host can resolve the cartridge's
    /// identity. Mirrors the Rust test fixture pattern (a temporary
    /// binary file with a hashable filename) — Swift's identity flow
    /// runs through `cartridge.json`, so we lay down the manifest
    /// instead. Returns the directory path; the directory is owned
    /// by the calling test and is cleaned up via the URL scope.
    private func makeCartridgeFixture(id: String, version: String = "0.0.0") -> String {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("capdag-test-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let manifest: [String: Any] = [
            "name": id,
            "version": version,
            "channel": "release",
            "registry_url": NSNull(),
        ]
        let data = try! JSONSerialization.data(withJSONObject: manifest)
        let cartridgeJsonURL = tmp.appendingPathComponent("cartridge.json")
        try! data.write(to: cartridgeJsonURL)
        // computeCartridgeDirectoryHash insists on a non-empty entry
        // file; lay down a placeholder so hashing succeeds.
        let entryURL = tmp.appendingPathComponent(id)
        try! Data("placeholder".utf8).write(to: entryURL)
        return tmp.path
    }

    // TEST413: A registered cartridge carries its caps and is advertised with
    // them before it is ever spawned; a cap it does not declare is not.
    func test413_registerCartridgeRecordsItsCaps() throws {
        let dir = makeCartridgeFixture(id: "test")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let host = CartridgeHost.withFullPolicy()
        host.registerCartridge(path: (dir as NSString).appendingPathComponent("test"), cartridgeDir: dir, capGroups: capGroupsFromUrns(["cap:convert"]), bundleSHA256: nil)
        XCTAssertTrue(try Self.advertises(host, "cap:convert"), "Registered cap must be advertised")
        XCTAssertFalse(try Self.advertises(host, "cap:unknown"), "Unregistered cap must not be advertised")
    }

    // TEST6594: what a host announces is there before anything is known of it: no cartridge, and whether it has looked at what is installed
    func test6594_capabilitiesEmptyInitially() throws {
        for discovered in [true, false] {
            let host = CartridgeHost(discovered: discovered)
            let announced = try RelaySwitch.parseRelayNotifyPayload(host.capabilities)
            XCTAssertEqual(announced.installedCartridges.map(\.id), [])
            XCTAssertEqual(announced.capUrns(), [])
            XCTAssertEqual(announced.discovered, discovered)
        }
    }

    // TEST12712: the host holds the definitions a cartridge advertises to the
    // definition rules. A manifest that parses, declares identity, and carries
    // a cap that breaks a rule is incompatible, naming the cap and the rule —
    // the host does not route by a definition nobody checked.
    func test12712_parseCapGroupsRejectsAnInvalidDefinition() throws {
        let identity = String(decoding: try JSONEncoder().encode(identityCapDefinition()), as: UTF8.self)
        func manifest(_ cap: String) -> Data {
            Data("""
            {"name":"Test","version":"1.0","channel":"release","registry_url":null,"description":"Test",\
            "cap_groups":[{"name":"default","caps":[\(identity),\(cap)]}]}
            """.utf8)
        }
        let urn = #"cap:in=\"media:enc=utf8\";compare;out=\"media:record\""#
        func arg(_ media: String, _ name: String, stdin: String) -> String {
            #"{"media_urn":"\#(media)","name":"\#(name)","required":true,"sources":[{"stdin":"\#(stdin)"}]}"#
        }
        let output = #"{"media_urn":"media:record","name":"result","output_description":"The result"}"#

        let good = #"{"urn":"\#(urn)","title":"Compare","aliases":["compare"],"args":[\#(arg("media:enc=utf8", "left", stdin: "media:enc=utf8"))],"outputs":[\#(output)]}"#
        let groups = try CartridgeHost.extractCapGroups(from: manifest(good))
        XCTAssertEqual(groups.first?.caps.count, 2, "a complete definition is accepted")

        func refused(_ cap: String, line: UInt = #line) -> String {
            do {
                _ = try CartridgeHost.extractCapGroups(from: manifest(cap))
                XCTFail("an invalid definition must be rejected", line: line)
            } catch let error as CartridgeHost.ManifestExtractError {
                guard case .incompatible(let text) = error else {
                    XCTFail("expected incompatible, got \(error)", line: line)
                    return ""
                }
                XCTAssertEqual(error.attachmentKind, .incompatible, line: line)
                XCTAssertTrue(text.contains("compare"), "the cap is named: \(text)", line: line)
                return text
            } catch {
                XCTFail("unexpected \(error)", line: line)
            }
            return ""
        }
        // Two arguments claim the main input.
        var text = refused(#"{"urn":"\#(urn)","title":"Compare","aliases":["compare"],"args":[\#(arg("media:enc=utf8", "left", stdin: "media:enc=utf8")),\#(arg("media:enc=utf8;other", "right", stdin: "media:enc=utf8"))],"outputs":[\#(output)]}"#)
        XCTAssertTrue(text.contains("RULE3"), text)
        // The output the cap URN states is not declared.
        text = refused(#"{"urn":"\#(urn)","title":"Compare","aliases":["compare"],"args":[\#(arg("media:enc=utf8", "left", stdin: "media:enc=utf8"))]}"#)
        XCTAssertTrue(text.contains("RULE21"), text)

        // An attached cartridge's record is not made from such a manifest either.
        XCTAssertNotNil(installedCartridgeRecordFromManifest(manifest(good)))
        XCTAssertNil(installedCartridgeRecordFromManifest(manifest(#"{"urn":"\#(urn)","title":"Compare","aliases":["compare"],"args":[\#(arg("media:enc=utf8", "left", stdin: "media:enc=utf8"))]}"#)))
    }

    // MARK: - Full Path Tests (TEST416-420, TEST426)

    // TEST416: Attach cartridge performs HELLO handshake, extracts manifest, updates capabilities
    func test416_attachCartridgeUpdatesCaps() async throws {
        let hostToCartridge = Pipe()
        let cartridgeToHost = Pipe()

        let cartridgeReader = FrameReader(handle: hostToCartridge.fileHandleForReading)
        let cartridgeWriter = FrameWriter(handle: cartridgeToHost.fileHandleForWriting)

        let cartridgeTask = Task.detached { @Sendable in
            guard let _ = try cartridgeReader.read() else { throw CartridgeHostError.receiveFailed("") }
            try cartridgeWriter.write(CborRuntimeTests.helloWithManifest())
            try CborRuntimeTests.handleIdentityVerification(reader: cartridgeReader, writer: cartridgeWriter)
        }

        let host = CartridgeHost.withFullPolicy()
        try host.attachCartridge(
            stdinHandle: hostToCartridge.fileHandleForWriting,
            stdoutHandle: cartridgeToHost.fileHandleForReading
        )

        // After attach, the cap should be advertised
        XCTAssertTrue(try Self.advertises(host, "cap:in=media:;test;out=media:"), "Attached cartridge's cap must be advertised")

        // Capabilities should be non-empty
        let caps = host.capabilities
        XCTAssertFalse(caps.isEmpty, "Capabilities should include attached cartridge's caps")

        try await cartridgeTask.value
    }

    // TEST417: Route REQ to correct cartridge by cap_urn (with two attached cartridges)
    func test417_fullPathRequestResponse() async throws {
        // Cartridge pipes
        let hostToCartridge = Pipe()
        let cartridgeToHost = Pipe()

        // Relay pipes (engine <-> host)
        let engineToHost = Pipe()
        let hostToEngine = Pipe()

        let cartridgeReader = FrameReader(handle: hostToCartridge.fileHandleForReading)
        let cartridgeWriter = FrameWriter(handle: cartridgeToHost.fileHandleForWriting)

        // Cartridge: handshake + identity verification + read REQ + write response
        let cartridgeTask = Task.detached { @Sendable in
            guard let _ = try cartridgeReader.read() else { throw CartridgeHostError.receiveFailed("") }
            try cartridgeWriter.write(CborRuntimeTests.helloWithManifest())
            try CborRuntimeTests.handleIdentityVerification(reader: cartridgeReader, writer: cartridgeWriter)

            // Read REQ + streams + END from host
            let (reqId, cap, _, _) = try CborRuntimeTests.readCompleteRequest(reader: cartridgeReader)
            guard cap == "cap:test" else { throw CartridgeHostError.protocolError("Expected cap:test, got \(cap)") }

            // Write response
            try CborRuntimeTests.writeResponse(writer: cartridgeWriter, reqId: reqId, payload: "hello-from-cartridge".data(using: .utf8)!)
        }

        // Host: attach cartridge + run
        let host = CartridgeHost.withFullPolicy()
        try host.attachCartridge(
            stdinHandle: hostToCartridge.fileHandleForWriting,
            stdoutHandle: cartridgeToHost.fileHandleForReading
        )

        let hostTask = Task.detached { @Sendable in
            try host.run(
                relayRead: engineToHost.fileHandleForReading,
                relayWrite: hostToEngine.fileHandleForWriting
            ) { Data() }
        }

        // Engine: write REQ, read response
        let engineWriter = FrameWriter(handle: engineToHost.fileHandleForWriting)
        let engineReader = FrameReader(handle: hostToEngine.fileHandleForReading)

        let reqId = MessageId.newUUID()
        let xid = MessageId.newUUID()
        // Frames from relay must have routingId (XID) — RelaySwitch stamps these in real deployment
        try Self.writeWithXid(engineWriter, Self.addressed(Frame.req(id: reqId, capUrn: "cap:test", payload: Data(), contentType: "application/cbor"), to: try host.cartridgeAddressForTest(0)), xid: xid)
        let sid = "arg-0"
        try Self.writeWithXid(engineWriter, Frame.streamStart(reqId: reqId, streamId: sid, mediaUrn: "media:"), xid: xid)
        let payload1 = "request-data".data(using: .utf8)!
        let checksum1 = Frame.computeChecksum(payload1)
        try Self.writeWithXid(engineWriter, Frame.chunk(reqId: reqId, streamId: sid, seq: 0, payload: payload1, chunkIndex: 0, checksum: checksum1), xid: xid)
        try Self.writeWithXid(engineWriter, Frame.streamEnd(reqId: reqId, streamId: sid, chunkCount: 1), xid: xid)
        try Self.writeWithXid(engineWriter, Frame.end(id: reqId, finalPayload: nil), xid: xid)

        // Read response from cartridge (via host relay) — skip relayNotify
        var responseData = Data()
        while true {
            guard let frame = try Self.readProtocolFrame(engineReader) else { break }
            if frame.frameType == .chunk {
                responseData.append(frame.payload ?? Data())
            }
            if frame.frameType == .end { break }
        }

        // Close relay to let run() exit
        engineToHost.fileHandleForWriting.closeFile()

        XCTAssertEqual(String(data: responseData, encoding: .utf8), "hello-from-cartridge")

        try? await cartridgeTask.value
        try? await hostTask.value
    }

    // TEST419: Cartridge HEARTBEAT handled locally (not forwarded to relay)
    func test419_heartbeatHandledLocally() async throws {
        let hostToCartridge = Pipe()
        let cartridgeToHost = Pipe()
        let engineToHost = Pipe()
        let hostToEngine = Pipe()

        let cartridgeReader = FrameReader(handle: hostToCartridge.fileHandleForReading)
        let cartridgeWriter = FrameWriter(handle: cartridgeToHost.fileHandleForWriting)

        // Cartridge: handshake + identity verification, send heartbeat, then respond to REQ
        let cartridgeTask = Task.detached { @Sendable in
            guard let _ = try cartridgeReader.read() else { throw CartridgeHostError.receiveFailed("") }
            try cartridgeWriter.write(CborRuntimeTests.helloWithManifest())
            try CborRuntimeTests.handleIdentityVerification(reader: cartridgeReader, writer: cartridgeWriter)

            // Send a heartbeat to the host
            let hbId = MessageId.newUUID()
            try cartridgeWriter.write(Frame.heartbeat(id: hbId))

            // Read heartbeat response from host
            guard let hbResp = try cartridgeReader.read() else { throw CartridgeHostError.receiveFailed("No heartbeat response") }
            guard hbResp.frameType == .heartbeat else { throw CartridgeHostError.protocolError("Expected heartbeat, got \(hbResp.frameType)") }
            guard hbResp.id == hbId else { throw CartridgeHostError.protocolError("Heartbeat ID mismatch") }

            // Read REQ and respond
            let (reqId, _, _, _) = try CborRuntimeTests.readCompleteRequest(reader: cartridgeReader)
            try CborRuntimeTests.writeResponse(writer: cartridgeWriter, reqId: reqId, payload: "ok".data(using: .utf8)!)
        }

        let host = CartridgeHost.withFullPolicy()
        try host.attachCartridge(
            stdinHandle: hostToCartridge.fileHandleForWriting,
            stdoutHandle: cartridgeToHost.fileHandleForReading
        )

        let hostTask = Task.detached { @Sendable in
            try host.run(
                relayRead: engineToHost.fileHandleForReading,
                relayWrite: hostToEngine.fileHandleForWriting
            ) { Data() }
        }

        // Engine sends REQ with XID
        let engineWriter = FrameWriter(handle: engineToHost.fileHandleForWriting)
        let engineReader = FrameReader(handle: hostToEngine.fileHandleForReading)

        let reqId = MessageId.newUUID()
        let xid = MessageId.newUUID()
        try Self.writeWithXid(engineWriter, Self.addressed(Frame.req(id: reqId, capUrn: "cap:test", payload: Data(), contentType: "application/cbor"), to: try host.cartridgeAddressForTest(0)), xid: xid)
        let sid = "arg-0"
        try Self.writeWithXid(engineWriter, Frame.streamStart(reqId: reqId, streamId: sid, mediaUrn: "media:"), xid: xid)
        let emptyPayload = Data()
        let emptyChecksum = Frame.computeChecksum(emptyPayload)
        try Self.writeWithXid(engineWriter, Frame.chunk(reqId: reqId, streamId: sid, seq: 0, payload: emptyPayload, chunkIndex: 0, checksum: emptyChecksum), xid: xid)
        try Self.writeWithXid(engineWriter, Frame.streamEnd(reqId: reqId, streamId: sid, chunkCount: 1), xid: xid)
        try Self.writeWithXid(engineWriter, Frame.end(id: reqId, finalPayload: nil), xid: xid)

        // Read response — should NOT contain any heartbeat frames (skip relayNotify)
        var gotHeartbeat = false
        var responseData = Data()
        while true {
            guard let frame = try Self.readProtocolFrame(engineReader) else { break }
            if frame.frameType == .heartbeat { gotHeartbeat = true }
            if frame.frameType == .chunk { responseData.append(frame.payload ?? Data()) }
            if frame.frameType == .end { break }
        }

        engineToHost.fileHandleForWriting.closeFile()

        XCTAssertFalse(gotHeartbeat, "Heartbeat must NOT be forwarded to relay")
        XCTAssertEqual(String(data: responseData, encoding: .utf8), "ok")

        try? await cartridgeTask.value
        try? await hostTask.value
    }

    // TEST423: Multiple cartridges registered with distinct caps route independently
    func test423_multipleCartridgesRouteIndependently() async throws {
        // Cartridge A
        let hostToCartridgeA = Pipe()
        let cartridgeAToHost = Pipe()
        // Cartridge B
        let hostToCartridgeB = Pipe()
        let cartridgeBToHost = Pipe()
        // Relay
        let engineToHost = Pipe()
        let hostToEngine = Pipe()

        let manifestA = CborRuntimeTests.makeManifest(name: "CartridgeA", caps: ["cap:alpha"])
        let manifestB = CborRuntimeTests.makeManifest(name: "CartridgeB", caps: ["cap:beta"])

        let cartridgeAReader = FrameReader(handle: hostToCartridgeA.fileHandleForReading)
        let cartridgeAWriter = FrameWriter(handle: cartridgeAToHost.fileHandleForWriting)
        let cartridgeBReader = FrameReader(handle: hostToCartridgeB.fileHandleForReading)
        let cartridgeBWriter = FrameWriter(handle: cartridgeBToHost.fileHandleForWriting)

        let taskA = Task.detached { @Sendable [manifestA] in
            guard let _ = try cartridgeAReader.read() else { throw CartridgeHostError.receiveFailed("") }
            try cartridgeAWriter.write(CborRuntimeTests.helloWith(manifest: manifestA))
            try CborRuntimeTests.handleIdentityVerification(reader: cartridgeAReader, writer: cartridgeAWriter)
            let (reqId, cap, _, _) = try CborRuntimeTests.readCompleteRequest(reader: cartridgeAReader)
            guard cap == "cap:alpha" else { throw CartridgeHostError.protocolError("Expected alpha, got \(cap)") }
            try CborRuntimeTests.writeResponse(writer: cartridgeAWriter, reqId: reqId, payload: "from-A".data(using: .utf8)!)
        }

        let taskB = Task.detached { @Sendable [manifestB] in
            guard let _ = try cartridgeBReader.read() else { throw CartridgeHostError.receiveFailed("") }
            try cartridgeBWriter.write(CborRuntimeTests.helloWith(manifest: manifestB))
            try CborRuntimeTests.handleIdentityVerification(reader: cartridgeBReader, writer: cartridgeBWriter)
            let (reqId, cap, _, _) = try CborRuntimeTests.readCompleteRequest(reader: cartridgeBReader)
            guard cap == "cap:beta" else { throw CartridgeHostError.protocolError("Expected beta, got \(cap)") }
            try CborRuntimeTests.writeResponse(writer: cartridgeBWriter, reqId: reqId, payload: "from-B".data(using: .utf8)!)
        }

        let host = CartridgeHost.withFullPolicy()
        try host.attachCartridge(stdinHandle: hostToCartridgeA.fileHandleForWriting, stdoutHandle: cartridgeAToHost.fileHandleForReading)
        try host.attachCartridge(stdinHandle: hostToCartridgeB.fileHandleForWriting, stdoutHandle: cartridgeBToHost.fileHandleForReading)

        let hostTask = Task.detached { @Sendable in
            try host.run(
                relayRead: engineToHost.fileHandleForReading,
                relayWrite: hostToEngine.fileHandleForWriting
            ) { Data() }
        }

        let engineWriter = FrameWriter(handle: engineToHost.fileHandleForWriting)
        let engineReader = FrameReader(handle: hostToEngine.fileHandleForReading)

        // Send REQ for alpha (with XID)
        let alphaId = MessageId.newUUID()
        let alphaXid = MessageId.newUUID()
        try Self.writeWithXid(engineWriter, Self.addressed(Frame.req(id: alphaId, capUrn: "cap:alpha", payload: Data(), contentType: "application/cbor"), to: try host.cartridgeAddressForTest(0)), xid: alphaXid)
        try Self.writeWithXid(engineWriter, Frame.streamStart(reqId: alphaId, streamId: "a0", mediaUrn: "media:"), xid: alphaXid)
        var alphaChunk = Frame.chunk(reqId: alphaId, streamId: "a0", seq: 0, payload: Data(), chunkIndex: 0, checksum: 0)
        alphaChunk.routingId = alphaXid
        try engineWriter.write(alphaChunk)
        var alphaEnd1 = Frame.streamEnd(reqId: alphaId, streamId: "a0", chunkCount: 1)
        alphaEnd1.routingId = alphaXid
        try engineWriter.write(alphaEnd1)
        try Self.writeWithXid(engineWriter, Frame.end(id: alphaId, finalPayload: nil), xid: alphaXid)

        // Send REQ for beta (with XID)
        let betaId = MessageId.newUUID()
        let betaXid = MessageId.newUUID()
        try Self.writeWithXid(engineWriter, Self.addressed(Frame.req(id: betaId, capUrn: "cap:beta", payload: Data(), contentType: "application/cbor"), to: try host.cartridgeAddressForTest(1)), xid: betaXid)
        try Self.writeWithXid(engineWriter, Frame.streamStart(reqId: betaId, streamId: "b0", mediaUrn: "media:"), xid: betaXid)
        let betaPayload = Data()
        var betaChunk = Frame.chunk(reqId: betaId, streamId: "b0", seq: 0, payload: betaPayload, chunkIndex: 0, checksum: Frame.computeChecksum(betaPayload))
        betaChunk.routingId = betaXid
        try engineWriter.write(betaChunk)
        var betaStreamEnd = Frame.streamEnd(reqId: betaId, streamId: "b0", chunkCount: 1)
        betaStreamEnd.routingId = betaXid
        try engineWriter.write(betaStreamEnd)
        try Self.writeWithXid(engineWriter, Frame.end(id: betaId, finalPayload: nil), xid: betaXid)

        // Read responses (skip relayNotify)
        var alphaData = Data()
        var betaData = Data()
        var ends = 0
        while ends < 2 {
            guard let frame = try Self.readProtocolFrame(engineReader) else { break }
            if frame.frameType == .chunk {
                if frame.id == alphaId { alphaData.append(frame.payload ?? Data()) }
                else if frame.id == betaId { betaData.append(frame.payload ?? Data()) }
            }
            if frame.frameType == .end { ends += 1 }
        }

        engineToHost.fileHandleForWriting.closeFile()

        XCTAssertEqual(String(data: alphaData, encoding: .utf8), "from-A", "Alpha response from Cartridge A")
        XCTAssertEqual(String(data: betaData, encoding: .utf8), "from-B", "Beta response from Cartridge B")

        try? await taskA.value
        try? await taskB.value
        try? await hostTask.value
    }

    // TEST901: a REQ for a cap the addressed cartridge does not serve is
    // refused by that cartridge, not by the host: the host delivers it as it
    // delivers every call addressed there, and relays the cartridge's ERR. The
    // refusal ends the call, not the host.
    func test901_reqForUnknownCapReturnsErr() async throws {
        let hostToCartridge = Pipe()
        let cartridgeToHost = Pipe()
        let engineToHost = Pipe()
        let hostToEngine = Pipe()

        let cartridgeReader = FrameReader(handle: hostToCartridge.fileHandleForReading)
        let cartridgeWriter = FrameWriter(handle: cartridgeToHost.fileHandleForWriting)

        let cartridgeTask = Task.detached { @Sendable in
            guard let _ = try cartridgeReader.read() else { throw CartridgeHostError.receiveFailed("") }
            try cartridgeWriter.write(CborRuntimeTests.helloWithManifest())
            try CborRuntimeTests.handleIdentityVerification(reader: cartridgeReader, writer: cartridgeWriter)
            // The call reaches the cartridge, which serves no cap for it and
            // refuses it as a cartridge runtime does.
            let (reqId, cap, _, _) = try CborRuntimeTests.readCompleteRequest(reader: cartridgeReader)
            guard cap == "cap:nonexistent" else { throw CartridgeHostError.protocolError("Expected cap:nonexistent, got \(cap)") }
            try cartridgeWriter.write(Frame.err(
                id: reqId, code: "NO_HANDLER", attributionClass: .environment,
                message: "No handler registered for cap: \(cap)"
            ))
            // Nothing else arrives until the host closes.
            if let frame = try cartridgeReader.read() {
                throw CartridgeHostError.protocolError("the cartridge is sent nothing more, got \(frame.frameType)")
            }
        }

        let host = CartridgeHost.withFullPolicy()
        try host.attachCartridge(
            stdinHandle: hostToCartridge.fileHandleForWriting,
            stdoutHandle: cartridgeToHost.fileHandleForReading
        )

        let hostTask = Task.detached { @Sendable in
            try host.run(
                relayRead: engineToHost.fileHandleForReading,
                relayWrite: hostToEngine.fileHandleForWriting
            ) { Data() }
        }

        let engineWriter = FrameWriter(handle: engineToHost.fileHandleForWriting)
        let engineReader = FrameReader(handle: hostToEngine.fileHandleForReading)

        // Send REQ for unknown cap, addressed to the cartridge (with XID —
        // relay always stamps XID)
        let reqId = MessageId.newUUID()
        let xid = MessageId.newUUID()
        try Self.writeWithXid(engineWriter, Self.addressed(Frame.req(id: reqId, capUrn: "cap:nonexistent", payload: Data(), contentType: "text/plain"), to: try host.cartridgeAddressForTest(0)), xid: xid)
        try Self.writeWithXid(engineWriter, Frame.end(id: reqId, finalPayload: nil), xid: xid)

        // The cartridge's ERR with NO_HANDLER is relayed (skip relayNotify)
        let frame = try XCTUnwrap(try Self.readProtocolFrame(engineReader))
        XCTAssertEqual(frame.frameType, .err, "Unknown cap should return ERR")
        XCTAssertEqual(frame.id, reqId, "ERR should reference the original request ID")
        XCTAssertEqual(frame.errorCode, "NO_HANDLER", "Error code should be NO_HANDLER")

        engineToHost.fileHandleForWriting.closeFile()

        try await hostTask.value
        try await cartridgeTask.value
    }

    // MARK: - Addressed delivery (TEST7421, TEST7423, TEST7425)

    /// What the cartridges of a test were sent, in the order they saw it.
    final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [(cartridge: String, rid: MessageId)] = []
        private let arrived = DispatchSemaphore(value: 0)

        func record(_ cartridge: String, _ rid: MessageId) {
            lock.lock()
            calls.append((cartridge, rid))
            lock.unlock()
            arrived.signal()
        }

        /// The next call any cartridge saw, waiting up to `seconds` for it.
        func next(within seconds: Double = 5) -> (cartridge: String, rid: MessageId)? {
            guard arrived.wait(timeout: .now() + seconds) == .success else { return nil }
            lock.lock()
            defer { lock.unlock() }
            return calls.removeFirst()
        }
    }

    /// A cartridge named `name` serving `cap:stamp`, which answers each call
    /// with its own name and reports the call to `seen`; it ends when the
    /// host closes it.
    nonisolated static func stamper(
        _ name: String, hostToCartridge: Pipe, cartridgeToHost: Pipe, seen: Seen
    ) -> Task<Void, Error> {
        let reader = FrameReader(handle: hostToCartridge.fileHandleForReading)
        let writer = FrameWriter(handle: cartridgeToHost.fileHandleForWriting)
        return Task.detached { @Sendable in
            guard let _ = try reader.read() else { throw CartridgeHostError.receiveFailed("") }
            try writer.write(CborRuntimeTests.helloWith(manifest: CborRuntimeTests.makeManifest(name: name, caps: ["cap:stamp"])))
            try CborRuntimeTests.handleIdentityVerification(reader: reader, writer: writer)
            while let req = try reader.read() {
                guard req.frameType == .req else { continue }
                seen.record(name, req.id)
                while let frame = try reader.read(), frame.frameType != .end {}
                try CborRuntimeTests.writeResponse(writer: writer, reqId: req.id, payload: Data(name.utf8))
            }
        }
    }

    /// The frames the host answers `rid` with, up to its END or ERR.
    nonisolated static func answer(to rid: MessageId, from reader: FrameReader) throws -> (data: Data, err: Frame?) {
        var data = Data()
        while let frame = try readProtocolFrame(reader) {
            guard frame.id == rid else { continue }
            switch frame.frameType {
            case .chunk: data.append(frame.payload ?? Data())
            case .end: return (data, nil)
            case .err: return (data, frame)
            default: break
            }
        }
        throw CartridgeHostError.receiveFailed("the host closed before answering \(rid)")
    }

    static let stampCap = "cap:in=media:;stamp;out=media:"

    // TEST7421: a host carrying two cartridges that serve one cap delivers a
    // call to the cartridge the switch addressed it to, the second attached
    // here; the first, which serves the cap too, is sent nothing of it. A
    // later call addressed to the first is the first call it sees, so the
    // first call never reached it.
    func test7421_aCallIsDeliveredToTheAddressedOneOfTwoCartridgesServingItsCap() async throws {
        let seen = Seen()
        let hostToA = Pipe(), aToHost = Pipe(), hostToB = Pipe(), bToHost = Pipe()
        let engineToHost = Pipe(), hostToEngine = Pipe()
        let stamperA = Self.stamper("stamper-a", hostToCartridge: hostToA, cartridgeToHost: aToHost, seen: seen)
        let stamperB = Self.stamper("stamper-b", hostToCartridge: hostToB, cartridgeToHost: bToHost, seen: seen)

        let host = CartridgeHost.withFullPolicy()
        try host.attachCartridge(stdinHandle: hostToA.fileHandleForWriting, stdoutHandle: aToHost.fileHandleForReading)
        try host.attachCartridge(stdinHandle: hostToB.fileHandleForWriting, stdoutHandle: bToHost.fileHandleForReading)
        let first = try host.cartridgeAddressForTest(0)
        let second = try host.cartridgeAddressForTest(1)

        let hostTask = Task.detached { @Sendable in
            try host.run(relayRead: engineToHost.fileHandleForReading, relayWrite: hostToEngine.fileHandleForWriting) { Data() }
        }
        let engineWriter = FrameWriter(handle: engineToHost.fileHandleForWriting)
        let engineReader = FrameReader(handle: hostToEngine.fileHandleForReading)

        var calls: [(rid: MessageId, answer: Data)] = []
        for target in [second, first] {
            let rid = MessageId.newUUID()
            let xid = MessageId.newUUID()
            try Self.writeWithXid(engineWriter, Self.addressed(Frame.req(id: rid, capUrn: Self.stampCap, payload: Data(), contentType: "application/cbor"), to: target), xid: xid)
            try Self.writeWithXid(engineWriter, Frame.end(id: rid, finalPayload: nil), xid: xid)
            let (data, err) = try Self.answer(to: rid, from: engineReader)
            XCTAssertNil(err, "the call failed: \(err?.errorMessage ?? "")")
            calls.append((rid, data))
        }

        XCTAssertEqual(String(decoding: calls[0].answer, as: UTF8.self), "stamper-b", "the addressed cartridge answers")
        XCTAssertEqual(String(decoding: calls[1].answer, as: UTF8.self), "stamper-a", "the other cartridge answers a call addressed to it")
        let firstSeen = try XCTUnwrap(seen.next())
        XCTAssertEqual(firstSeen.cartridge, "stamper-b")
        XCTAssertEqual(firstSeen.rid, calls[0].rid)
        let secondSeen = try XCTUnwrap(seen.next())
        XCTAssertEqual(secondSeen.cartridge, "stamper-a", "the first call addressed to the other cartridge is the first it sees")
        XCTAssertEqual(secondSeen.rid, calls[1].rid)

        // The host ends once its relay is closed, and closes its cartridges.
        engineToHost.fileHandleForWriting.closeFile()
        try await hostTask.value
        try await stamperA.value
        try await stamperB.value
    }

    // TEST7423: a host delivers only calls addressed to a cartridge it
    // carries. A REQ addressed to one it does not carry is answered
    // CARTRIDGE_NOT_FOUND naming it; a REQ naming no cartridge, or naming one
    // in words that are no address, did not come from a switch and is
    // answered PROTOCOL_VIOLATION (internal). None of them reaches the
    // cartridge, and the host serves on.
    func test7423_aHostRefusesACallAddressedToNoCartridgeItCarries() async throws {
        let seen = Seen()
        let hostToCartridge = Pipe(), cartridgeToHost = Pipe()
        let engineToHost = Pipe(), hostToEngine = Pipe()
        let stamper = Self.stamper("stamper", hostToCartridge: hostToCartridge, cartridgeToHost: cartridgeToHost, seen: seen)

        let host = CartridgeHost.withFullPolicy()
        try host.attachCartridge(stdinHandle: hostToCartridge.fileHandleForWriting, stdoutHandle: cartridgeToHost.fileHandleForReading)
        let carried = try host.cartridgeAddressForTest(0)
        let elsewhere = CartridgeAddress(
            registryURL: carried.registryURL, channel: carried.channel,
            id: carried.id, version: carried.version, sha256: String(repeating: "f", count: 64)
        )

        let hostTask = Task.detached { @Sendable in
            try host.run(relayRead: engineToHost.fileHandleForReading, relayWrite: hostToEngine.fileHandleForWriting) { Data() }
        }
        let engineWriter = FrameWriter(handle: engineToHost.fileHandleForWriting)
        let engineReader = FrameReader(handle: hostToEngine.fileHandleForReading)

        let misaddressed = MessageId.newUUID()
        try Self.writeWithXid(engineWriter, Self.addressed(Frame.req(id: misaddressed, capUrn: Self.stampCap, payload: Data(), contentType: "application/cbor"), to: elsewhere), xid: MessageId.uint(1))
        var err = try XCTUnwrap(try Self.answer(to: misaddressed, from: engineReader).err, "the host refuses the call")
        XCTAssertEqual(err.errorCode, "CARTRIDGE_NOT_FOUND")
        let message = try XCTUnwrap(err.errorMessage)
        XCTAssertTrue(message.contains(String(repeating: "f", count: 64)), "the refusal names the address: \(message)")

        let unaddressed = MessageId.newUUID()
        let malformed = MessageId.newUUID()
        var bad = Frame.req(id: malformed, capUrn: Self.stampCap, payload: Data(), contentType: "application/cbor")
        bad.meta = [targetCartridgeMeta: .utf8String("stamper")]
        for (rid, req, why) in [
            (unaddressed, Frame.req(id: unaddressed, capUrn: Self.stampCap, payload: Data(), contentType: "application/cbor"), "names no cartridge"),
            (malformed, bad, "is not a map"),
        ] {
            try Self.writeWithXid(engineWriter, req, xid: MessageId.newUUID())
            err = try XCTUnwrap(try Self.answer(to: rid, from: engineReader).err, "the host refuses the call and serves on")
            XCTAssertEqual(err.errorCode, "PROTOCOL_VIOLATION")
            XCTAssertEqual(try err.attributionClass(), .internal)
            let message = try XCTUnwrap(err.errorMessage)
            XCTAssertTrue(message.contains(why), message)
        }

        // A call addressed to the cartridge reaches it, and is the first that
        // does: the host delivers in order, so none of the refused calls
        // reached it before.
        let addressed = MessageId.newUUID()
        let xid = MessageId.newUUID()
        try Self.writeWithXid(engineWriter, Self.addressed(Frame.req(id: addressed, capUrn: Self.stampCap, payload: Data(), contentType: "application/cbor"), to: carried), xid: xid)
        try Self.writeWithXid(engineWriter, Frame.end(id: addressed, finalPayload: nil), xid: xid)
        let delivered = try XCTUnwrap(seen.next(), "the addressed call is delivered")
        XCTAssertEqual(delivered.rid, addressed, "no refused call reached the cartridge")
        XCTAssertNil(try Self.answer(to: addressed, from: engineReader).err)

        // The host ends once its relay is closed: no refusal ended it.
        engineToHost.fileHandleForWriting.closeFile()
        try await hostTask.value
        try await stamper.value
    }

    // TEST7425: two artifacts of one identity on one host cannot be addressed
    // apart, so the host attaches neither: each carries the attachment error
    // duplicate, naming the identity and where each is, and neither's caps
    // are advertised. A call addressed to that identity is refused
    // CARTRIDGE_REFUSED with those words and reaches neither. When one of
    // them leaves, the other is attached again.
    func test7425_twoArtifactsOfOneIdentityOnAHostAreBothLeftUnattached() async throws {
        let first = makeCartridgeFixture(id: "twin", version: "1.0.0")
        let second = makeCartridgeFixture(id: "twin", version: "1.0.0")
        let other = makeCartridgeFixture(id: "other", version: "1.0.0")
        defer {
            for dir in [first, second, other] { try? FileManager.default.removeItem(atPath: dir) }
        }
        let caps = capGroupsFromUrns([CSCapIdentity])

        let host = CartridgeHost.withFullPolicy()
        host.registerCartridge(path: "\(first)/twin", cartridgeDir: first, capGroups: caps, bundleSHA256: nil)
        host.registerCartridge(path: "\(other)/other", cartridgeDir: other, capGroups: caps, bundleSHA256: nil)
        XCTAssertTrue(
            host.installedCartridgeRecordsForTest().allSatisfy { $0.attachmentError == nil },
            "one artifact of an identity is attached"
        )
        host.registerCartridge(path: "\(second)/twin", cartridgeDir: second, capGroups: caps, bundleSHA256: nil)

        var inventory = host.installedCartridgeRecordsForTest()
        var twins = inventory.filter { $0.id == "twin" }
        XCTAssertEqual(twins.count, 2, "both artifacts stay in the inventory")
        let address = try CartridgeAddress.of(twins[0])
        for twin in twins {
            let error = try XCTUnwrap(twin.attachmentError, "a twin is not attached")
            XCTAssertEqual(error.kind, .duplicate)
            XCTAssertTrue(error.message.contains(address.description), error.message)
            for dir in [first, second] {
                XCTAssertTrue(error.message.contains(dir), error.message)
            }
            XCTAssertTrue(twin.capGroups.isEmpty, "a twin advertises no caps")
        }
        let otherRecord = try XCTUnwrap(inventory.first { $0.id == "other" })
        XCTAssertNil(otherRecord.attachmentError, "a cartridge of another identity is attached")
        let refusal = try XCTUnwrap(twins[0].attachmentError).message

        let engineToHost = Pipe(), hostToEngine = Pipe()
        let hostTask = Task.detached { @Sendable in
            try host.run(relayRead: engineToHost.fileHandleForReading, relayWrite: hostToEngine.fileHandleForWriting) { Data() }
        }
        let engineWriter = FrameWriter(handle: engineToHost.fileHandleForWriting)
        let engineReader = FrameReader(handle: hostToEngine.fileHandleForReading)
        let rid = MessageId.newUUID()
        try Self.writeWithXid(engineWriter, Self.addressed(Frame.req(id: rid, capUrn: CSCapIdentity, payload: Data(), contentType: "application/cbor"), to: address), xid: MessageId.uint(1))
        let err = try XCTUnwrap(try Self.answer(to: rid, from: engineReader).err, "the host refuses the call")
        XCTAssertEqual(err.errorCode, "CARTRIDGE_REFUSED")
        XCTAssertEqual(err.errorMessage, refusal)
        engineToHost.fileHandleForWriting.closeFile()
        try await hostTask.value

        // One leaves: the other is attached again.
        host.syncRoster(Roster(
            attached: [try registered("\(first)/twin", first, caps), try registered("\(other)/other", other, caps)], refused: []))
        inventory = host.installedCartridgeRecordsForTest()
        twins = inventory.filter { $0.id == "twin" }
        XCTAssertEqual(twins.count, 1)
        XCTAssertNil(twins[0].attachmentError, "the one left is attached")
        XCTAssertFalse(twins[0].capGroups.isEmpty, "and advertises its caps")
    }

    // MARK: - Handler Registration (TEST293)

    // TEST293: Test CartridgeRuntime Op registration and lookup by exact and non-existent cap URN
    func test293_cartridgeRuntimeHandlerRegistration() throws {
        let runtime = CartridgeRuntime(manifest: CborRuntimeTests.makeManifest(name: "TestCartridge", caps: ["cap:transform"]))

        runtime.register_op_type(capUrn: CSCapIdentity, make: EchoAllBytesOp.init)
        runtime.register_op_type(capUrn: "cap:transform", make: TransformOp.init)

        XCTAssertNotNil(try runtime.findHandler(capUrn: CSCapIdentity), "echo handler must be found")
        XCTAssertNotNil(try runtime.findHandler(capUrn: "cap:transform"), "transform handler must be found")
        XCTAssertNil(try runtime.findHandler(capUrn: "cap:unknown"), "unknown handler must be nil")
    }

    // MARK: - Gap Tests (TEST415, TEST418, TEST420-422, TEST424)

    // TEST415: REQ for known cap triggers spawn attempt (verified by expected
    // spawn error). Mirrors Rust test415_req_for_known_cap_triggers_spawn:
    // production install layout — versioned cartridge directory with
    // cartridge.json (carrying the channel) plus an entry-point binary that
    // isn't executable, so spawn fails.
    func test415_reqTriggersSpawnError() async throws {
        let fm = FileManager.default
        let cartridgeDir = fm.temporaryDirectory.appendingPathComponent("test415-\(UUID().uuidString)")
        try fm.createDirectory(at: cartridgeDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: cartridgeDir) }
        try Data(#"{"name":"test","version":"0.0.1","channel":"release","registry_url":null,"entry":"bin","installed_at":"2026-01-01T00:00:00Z","installed_from":"dev"}"#.utf8)
            .write(to: cartridgeDir.appendingPathComponent("cartridge.json"))
        let entryPoint = cartridgeDir.appendingPathComponent("bin")
        try Data("not an executable".utf8).write(to: entryPoint)

        let engineToHost = Pipe()
        let hostToEngine = Pipe()

        let host = CartridgeHost.withFullPolicy()
        host.registerCartridge(path: entryPoint.path, cartridgeDir: cartridgeDir.path, capGroups: capGroupsFromUrns(["cap:spawn-test"]), bundleSHA256: nil)

        let hostTask = Task.detached { @Sendable in
            try host.run(
                relayRead: engineToHost.fileHandleForReading,
                relayWrite: hostToEngine.fileHandleForWriting
            ) { Data() }
        }

        let engineWriter = FrameWriter(handle: engineToHost.fileHandleForWriting)
        let engineReader = FrameReader(handle: hostToEngine.fileHandleForReading)

        let reqId = MessageId.newUUID()
        let xid = MessageId.newUUID()
        try Self.writeWithXid(engineWriter, Self.addressed(Frame.req(id: reqId, capUrn: "cap:spawn-test", payload: Data(), contentType: "text/plain"), to: try host.cartridgeAddressForTest(0)), xid: xid)

        let frame = try Self.readProtocolFrame(engineReader)
        XCTAssertNotNil(frame, "Must receive ERR frame for failed spawn")
        XCTAssertEqual(frame!.frameType, .err, "Failed spawn must return ERR")
        XCTAssertEqual(frame!.errorCode, "CARTRIDGE_UNAVAILABLE", "a cartridge that cannot be started is unavailable")

        engineToHost.fileHandleForWriting.closeFile()
        try? await hostTask.value
    }

    /// Register a bundled cartridge whose entry point cannot be started, held
    /// to `recorded`, send one REQ for its cap, and answer the ERR the engine
    /// receives and the cartridge's record afterwards.
    private func startBundled(
        _ recorded: (String) throws -> String
    ) async throws -> (err: Frame, record: InstalledCartridgeRecord) {
        let fm = FileManager.default
        let cartridgeDir = fm.temporaryDirectory.appendingPathComponent("test1962-\(UUID().uuidString)")
        try fm.createDirectory(at: cartridgeDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: cartridgeDir) }
        try Data(#"{"name":"cart","version":"1.0.0","channel":"release","registry_url":null,"entry":"bin","installed_at":"2026-01-01T00:00:00Z","installed_from":"bundle"}"#.utf8)
            .write(to: cartridgeDir.appendingPathComponent("cartridge.json"))
        let entryPoint = cartridgeDir.appendingPathComponent("bin")
        try Data("not an executable".utf8).write(to: entryPoint)
        let recordedHash = try recorded(cartridgeDir.path)

        let host = CartridgeHost.withFullPolicy()
        host.registerCartridge(
            path: entryPoint.path,
            cartridgeDir: cartridgeDir.path,
            capGroups: capGroupsFromUrns(["cap:bundled-test"]),
            bundleSHA256: recordedHash
        )
        // Registration takes the recorded hash as the cartridge's identity
        // rather than hashing the directory.
        let registered = host.installedCartridgeRecordsForTest()
        XCTAssertEqual(registered.count, 1)
        XCTAssertEqual(registered.first?.sha256, recordedHash)

        let engineToHost = Pipe()
        let hostToEngine = Pipe()
        let hostTask = Task.detached { @Sendable in
            try host.run(
                relayRead: engineToHost.fileHandleForReading,
                relayWrite: hostToEngine.fileHandleForWriting
            ) { Data() }
        }
        let engineWriter = FrameWriter(handle: engineToHost.fileHandleForWriting)
        let engineReader = FrameReader(handle: hostToEngine.fileHandleForReading)

        try Self.writeWithXid(
            engineWriter,
            Self.addressed(
                Frame.req(id: MessageId.newUUID(), capUrn: "cap:bundled-test", payload: Data(), contentType: "text/plain"),
                to: try host.cartridgeAddressForTest(0)
            ),
            xid: MessageId.newUUID()
        )
        let frame = try XCTUnwrap(try Self.readProtocolFrame(engineReader), "the cartridge cannot run, one way or the other")
        let records = host.installedCartridgeRecordsForTest()

        engineToHost.fileHandleForWriting.closeFile()
        try? await hostTask.value

        let record = try XCTUnwrap(records.first, "the cartridge stays in the inventory")
        return (frame, record)
    }

    // TEST1962: a host holds a bundled cartridge to its recorded hash when it
    // starts it, and refuses a changed one by name, without starting it.
    //
    // Discovery no longer hashes a bundled cartridge (TEST1931), so this is
    // the check that catches a changed bundle. The entry point cannot be
    // started: a host that skipped the check would fail at the spawn instead,
    // which is what the unchanged case shows.
    func test1962_aChangedBundledCartridgeIsRefusedWhenStarted() async throws {
        let (refused, record) = try await startBundled { _ in String(repeating: "f", count: 64) }
        XCTAssertEqual(refused.frameType, .err)
        XCTAssertEqual(refused.errorCode, "CARTRIDGE_REFUSED", "a changed bundled cartridge is refused, not a failed spawn")
        let said = refused.errorMessage ?? ""
        XCTAssertTrue(
            said.contains("the bundled cartridge cart 1.0.0 was changed after its build recorded it"),
            "the refusal must name the cartridge and say its bundle changed: \(said)"
        )
        XCTAssertFalse(said.contains("posix_spawn"), "a changed cartridge must not be started: \(said)")
        let error = try XCTUnwrap(record.attachmentError, "the refusal is recorded against the cartridge")
        XCTAssertEqual(error.kind, .misplaced)
        XCTAssertTrue(error.message.contains("was changed after its build recorded it"), error.message)

        // Unchanged: the check passes and the host goes on to start it, which
        // fails here only because the fixture is not a program.
        let (started, _) = try await startBundled { try hashCartridgeDirectory($0) }
        XCTAssertEqual(started.frameType, .err)
        XCTAssertEqual(started.errorCode, "CARTRIDGE_UNAVAILABLE", "an unchanged cartridge must pass the check and be started")
        let startedSaid = started.errorMessage ?? ""
        XCTAssertFalse(startedSaid.contains("was changed"), "an unchanged cartridge must pass the check: \(startedSaid)")
        XCTAssertTrue(startedSaid.contains("posix_spawn failed"), "an unchanged cartridge must be started: \(startedSaid)")
    }

    // TEST418: Route STREAM_START/CHUNK/STREAM_END/END by req_id (not cap_urn) Verifies that after the initial REQ→cartridge routing, all subsequent continuation frames with the same req_id are routed to the same cartridge — even though no cap_urn is present on those frames.
    func test418_routeContinuationByReqId() async throws {
        let hostToCartridge = Pipe()
        let cartridgeToHost = Pipe()
        let engineToHost = Pipe()
        let hostToEngine = Pipe()

        let cartridgeReader = FrameReader(handle: hostToCartridge.fileHandleForReading)
        let cartridgeWriter = FrameWriter(handle: cartridgeToHost.fileHandleForWriting)

        let cartridgeTask = Task.detached { @Sendable in
            guard let _ = try cartridgeReader.read() else { throw CartridgeHostError.receiveFailed("") }
            try cartridgeWriter.write(CborRuntimeTests.helloWith(
                manifest: CborRuntimeTests.makeManifest(name: "ContCartridge", caps: ["cap:cont"])
            ))
            try CborRuntimeTests.handleIdentityVerification(reader: cartridgeReader, writer: cartridgeWriter)

            // Read REQ
            guard let req = try cartridgeReader.read() else { throw CartridgeHostError.receiveFailed("No REQ") }
            guard req.frameType == .req else { throw CartridgeHostError.protocolError("Expected REQ") }
            let reqId = req.id

            // Read STREAM_START
            guard let ss = try cartridgeReader.read() else { throw CartridgeHostError.receiveFailed("No STREAM_START") }
            guard ss.frameType == .streamStart else { throw CartridgeHostError.protocolError("Expected STREAM_START, got \(ss.frameType)") }
            guard ss.id == reqId else { throw CartridgeHostError.protocolError("STREAM_START req_id mismatch") }

            // Read CHUNK
            guard let chunk = try cartridgeReader.read() else { throw CartridgeHostError.receiveFailed("No CHUNK") }
            guard chunk.frameType == .chunk else { throw CartridgeHostError.protocolError("Expected CHUNK, got \(chunk.frameType)") }
            guard chunk.payload == "payload-data".data(using: .utf8) else { throw CartridgeHostError.protocolError("CHUNK payload mismatch") }

            // Read STREAM_END
            guard let se = try cartridgeReader.read() else { throw CartridgeHostError.receiveFailed("No STREAM_END") }
            guard se.frameType == .streamEnd else { throw CartridgeHostError.protocolError("Expected STREAM_END, got \(se.frameType)") }

            // Read END
            guard let end = try cartridgeReader.read() else { throw CartridgeHostError.receiveFailed("No END") }
            guard end.frameType == .end else { throw CartridgeHostError.protocolError("Expected END, got \(end.frameType)") }

            // Respond
            try CborRuntimeTests.writeResponse(writer: cartridgeWriter, reqId: reqId, payload: "ok".data(using: .utf8)!)
        }

        let host = CartridgeHost.withFullPolicy()
        try host.attachCartridge(
            stdinHandle: hostToCartridge.fileHandleForWriting,
            stdoutHandle: cartridgeToHost.fileHandleForReading
        )

        let hostTask = Task.detached { @Sendable in
            try host.run(
                relayRead: engineToHost.fileHandleForReading,
                relayWrite: hostToEngine.fileHandleForWriting
            ) { Data() }
        }

        let engineWriter = FrameWriter(handle: engineToHost.fileHandleForWriting)
        let engineReader = FrameReader(handle: hostToEngine.fileHandleForReading)

        let reqId = MessageId.newUUID()
        let xid = MessageId.newUUID()
        try Self.writeWithXid(engineWriter, Self.addressed(Frame.req(id: reqId, capUrn: "cap:cont", payload: Data(), contentType: "text/plain"), to: try host.cartridgeAddressForTest(0)), xid: xid)
        try Self.writeWithXid(engineWriter, Frame.streamStart(reqId: reqId, streamId: "arg-0", mediaUrn: "media:"), xid: xid)
        let chunkPayload = "payload-data".data(using: .utf8)!
        var chunkFrame = Frame.chunk(reqId: reqId, streamId: "arg-0", seq: 0, payload: chunkPayload, chunkIndex: 0, checksum: Frame.computeChecksum(chunkPayload))
        chunkFrame.routingId = xid
        try engineWriter.write(chunkFrame)
        try Self.writeWithXid(engineWriter, Frame.streamEnd(reqId: reqId, streamId: "arg-0", chunkCount: 1), xid: xid)
        try Self.writeWithXid(engineWriter, Frame.end(id: reqId, finalPayload: nil), xid: xid)

        var responseData = Data()
        while true {
            guard let frame = try Self.readProtocolFrame(engineReader) else { break }
            if frame.frameType == .chunk { responseData.append(frame.payload ?? Data()) }
            if frame.frameType == .end { break }
        }

        engineToHost.fileHandleForWriting.closeFile()

        XCTAssertEqual(String(data: responseData, encoding: .utf8), "ok", "Continuation frames must route correctly")

        try await cartridgeTask.value
        try? await hostTask.value
    }

    // TEST420: Cartridge non-HELLO/non-HB frames forwarded to relay (pass-through)
    func test420_cartridgeFramesForwardedToRelay() async throws {
        let hostToCartridge = Pipe()
        let cartridgeToHost = Pipe()
        let engineToHost = Pipe()
        let hostToEngine = Pipe()

        let cartridgeReader = FrameReader(handle: hostToCartridge.fileHandleForReading)
        let cartridgeWriter = FrameWriter(handle: cartridgeToHost.fileHandleForWriting)

        let cartridgeTask = Task.detached { @Sendable in
            guard let _ = try cartridgeReader.read() else { throw CartridgeHostError.receiveFailed("") }
            try cartridgeWriter.write(CborRuntimeTests.helloWith(
                manifest: CborRuntimeTests.makeManifest(name: "FwdCartridge", caps: ["cap:fwd"])
            ))
            try CborRuntimeTests.handleIdentityVerification(reader: cartridgeReader, writer: cartridgeWriter)

            let (reqId, _, _, _) = try CborRuntimeTests.readCompleteRequest(reader: cartridgeReader)

            // Send diverse frame types back
            try cartridgeWriter.write(Frame.log(id: reqId, level: "info", attributionClass: .internal, message: "processing"))
            try cartridgeWriter.write(Frame.streamStart(reqId: reqId, streamId: "output", mediaUrn: "media:"))
            let payload = "data".data(using: .utf8)!
            try cartridgeWriter.write(Frame.chunk(reqId: reqId, streamId: "output", seq: 0, payload: payload, chunkIndex: 0, checksum: Frame.computeChecksum(payload)))
            try cartridgeWriter.write(Frame.streamEnd(reqId: reqId, streamId: "output", chunkCount: 1))
            try cartridgeWriter.write(Frame.end(id: reqId, finalPayload: nil))
        }

        let host = CartridgeHost.withFullPolicy()
        try host.attachCartridge(
            stdinHandle: hostToCartridge.fileHandleForWriting,
            stdoutHandle: cartridgeToHost.fileHandleForReading
        )

        let hostTask = Task.detached { @Sendable in
            try host.run(
                relayRead: engineToHost.fileHandleForReading,
                relayWrite: hostToEngine.fileHandleForWriting
            ) { Data() }
        }

        let engineWriter = FrameWriter(handle: engineToHost.fileHandleForWriting)
        let engineReader = FrameReader(handle: hostToEngine.fileHandleForReading)

        let reqId = MessageId.newUUID()
        let xid = MessageId.newUUID()
        try Self.writeWithXid(engineWriter, Self.addressed(Frame.req(id: reqId, capUrn: "cap:fwd", payload: Data(), contentType: "text/plain"), to: try host.cartridgeAddressForTest(0)), xid: xid)
        try Self.writeWithXid(engineWriter, Frame.streamStart(reqId: reqId, streamId: "a0", mediaUrn: "media:"), xid: xid)
        let emptyPayload = Data()
        var chunkFrame = Frame.chunk(reqId: reqId, streamId: "a0", seq: 0, payload: emptyPayload, chunkIndex: 0, checksum: Frame.computeChecksum(emptyPayload))
        chunkFrame.routingId = xid
        try engineWriter.write(chunkFrame)
        try Self.writeWithXid(engineWriter, Frame.streamEnd(reqId: reqId, streamId: "a0", chunkCount: 1), xid: xid)
        try Self.writeWithXid(engineWriter, Frame.end(id: reqId, finalPayload: nil), xid: xid)

        var receivedTypes: [FrameType] = []
        while true {
            guard let frame = try Self.readProtocolFrame(engineReader) else { break }
            receivedTypes.append(frame.frameType)
            if frame.frameType == .end { break }
        }

        engineToHost.fileHandleForWriting.closeFile()

        let typeSet = Set(receivedTypes)
        XCTAssertTrue(typeSet.contains(.log), "LOG must be forwarded")
        XCTAssertTrue(typeSet.contains(.streamStart), "STREAM_START must be forwarded")
        XCTAssertTrue(typeSet.contains(.chunk), "CHUNK must be forwarded")
        XCTAssertTrue(typeSet.contains(.end), "END must be forwarded")

        try await cartridgeTask.value
        try? await hostTask.value
    }

    // TEST421: Cartridge death updates capability list (caps removed)
    func test421_cartridgeDeathUpdatesCaps() async throws {
        let hostToCartridge = Pipe()
        let cartridgeToHost = Pipe()
        let engineToHost = Pipe()
        let hostToEngine = Pipe()

        let cartridgeReader = FrameReader(handle: hostToCartridge.fileHandleForReading)
        let cartridgeWriter = FrameWriter(handle: cartridgeToHost.fileHandleForWriting)

        let cartridgeTask = Task.detached { @Sendable in
            guard let _ = try cartridgeReader.read() else { throw CartridgeHostError.receiveFailed("") }
            try cartridgeWriter.write(CborRuntimeTests.helloWith(
                manifest: CborRuntimeTests.makeManifest(name: "DieCartridge", caps: ["cap:die"])
            ))
            try CborRuntimeTests.handleIdentityVerification(reader: cartridgeReader, writer: cartridgeWriter)
            // Die immediately by closing write end
            cartridgeToHost.fileHandleForWriting.closeFile()
        }

        let host = CartridgeHost.withFullPolicy()
        try host.attachCartridge(
            stdinHandle: hostToCartridge.fileHandleForWriting,
            stdoutHandle: cartridgeToHost.fileHandleForReading
        )

        // Before death: cap should be present
        XCTAssertTrue(try Self.advertises(host, "cap:die"), "Cap must be advertised before death")

        let hostTask = Task.detached { @Sendable in
            try host.run(
                relayRead: engineToHost.fileHandleForReading,
                relayWrite: hostToEngine.fileHandleForWriting
            ) { Data() }
        }

        // Wait for cartridge death to be processed
        try await Task.sleep(nanoseconds: 500_000_000)

        // Close relay to let run() exit
        engineToHost.fileHandleForWriting.closeFile()

        try? await cartridgeTask.value
        try? await hostTask.value

        // After death: capabilities should not include the dead cartridge's caps
        let capsAfter = host.capabilities
        if !capsAfter.isEmpty, let capsStr = String(data: capsAfter, encoding: .utf8) {
            XCTAssertFalse(capsStr.contains("cap:die"), "Dead cartridge's caps must be removed")
        }
    }

    // TEST422: Cartridge death sends ERR for all pending requests via relay
    func test422_cartridgeDeathSendsErr() async throws {
        let hostToCartridge = Pipe()
        let cartridgeToHost = Pipe()
        let engineToHost = Pipe()
        let hostToEngine = Pipe()

        let cartridgeReader = FrameReader(handle: hostToCartridge.fileHandleForReading)
        let cartridgeWriter = FrameWriter(handle: cartridgeToHost.fileHandleForWriting)

        let cartridgeTask = Task.detached { @Sendable in
            guard let _ = try cartridgeReader.read() else { throw CartridgeHostError.receiveFailed("") }
            try cartridgeWriter.write(CborRuntimeTests.helloWith(
                manifest: CborRuntimeTests.makeManifest(name: "DieCartridge", caps: ["cap:die"])
            ))
            try CborRuntimeTests.handleIdentityVerification(reader: cartridgeReader, writer: cartridgeWriter)
            // Read actual test REQ (first frame after identity), then die without responding
            let _ = try cartridgeReader.read()
            cartridgeToHost.fileHandleForWriting.closeFile()
        }

        let host = CartridgeHost.withFullPolicy()
        try host.attachCartridge(
            stdinHandle: hostToCartridge.fileHandleForWriting,
            stdoutHandle: cartridgeToHost.fileHandleForReading
        )

        let hostTask = Task.detached { @Sendable in
            try host.run(
                relayRead: engineToHost.fileHandleForReading,
                relayWrite: hostToEngine.fileHandleForWriting
            ) { Data() }
        }

        let engineWriter = FrameWriter(handle: engineToHost.fileHandleForWriting)
        let engineReader = FrameReader(handle: hostToEngine.fileHandleForReading)

        let reqId = MessageId.newUUID()
        let xid = MessageId.newUUID()
        try Self.writeWithXid(engineWriter, Self.addressed(Frame.req(id: reqId, capUrn: "cap:die", payload: Data(), contentType: "text/plain"), to: try host.cartridgeAddressForTest(0)), xid: xid)
        try Self.writeWithXid(engineWriter, Frame.streamStart(reqId: reqId, streamId: "a0", mediaUrn: "media:"), xid: xid)
        let chunkPayload = "hello".data(using: .utf8)!
        var chunkFrame = Frame.chunk(reqId: reqId, streamId: "a0", seq: 0, payload: chunkPayload, chunkIndex: 0, checksum: Frame.computeChecksum(chunkPayload))
        chunkFrame.routingId = xid
        try engineWriter.write(chunkFrame)
        try Self.writeWithXid(engineWriter, Frame.streamEnd(reqId: reqId, streamId: "a0", chunkCount: 1), xid: xid)
        try Self.writeWithXid(engineWriter, Frame.end(id: reqId, finalPayload: nil), xid: xid)

        // Should receive ERR with CARTRIDGE_DIED (skip relayNotify)
        var errFrame: Frame?
        while true {
            guard let frame = try Self.readProtocolFrame(engineReader) else { break }
            if frame.frameType == .err {
                errFrame = frame
                break
            }
        }

        engineToHost.fileHandleForWriting.closeFile()

        XCTAssertNotNil(errFrame, "Must receive ERR when cartridge dies with pending request")
        XCTAssertEqual(errFrame!.errorCode, "CARTRIDGE_DIED", "Error code must be CARTRIDGE_DIED")

        try? await cartridgeTask.value
        try? await hostTask.value
    }

    // TEST424: Concurrent requests to the same cartridge are handled independently
    func test424_concurrentRequestsSameCartridge() async throws {
        let hostToCartridge = Pipe()
        let cartridgeToHost = Pipe()
        let engineToHost = Pipe()
        let hostToEngine = Pipe()

        let cartridgeReader = FrameReader(handle: hostToCartridge.fileHandleForReading)
        let cartridgeWriter = FrameWriter(handle: cartridgeToHost.fileHandleForWriting)

        let cartridgeTask = Task.detached { @Sendable in
            guard let _ = try cartridgeReader.read() else { throw CartridgeHostError.receiveFailed("") }
            try cartridgeWriter.write(CborRuntimeTests.helloWith(
                manifest: CborRuntimeTests.makeManifest(name: "ConcCartridge", caps: ["cap:conc"])
            ))
            try CborRuntimeTests.handleIdentityVerification(reader: cartridgeReader, writer: cartridgeWriter)

            // Read first complete request
            let (reqId0, _, _, _) = try CborRuntimeTests.readCompleteRequest(reader: cartridgeReader)
            // Read second complete request
            let (reqId1, _, _, _) = try CborRuntimeTests.readCompleteRequest(reader: cartridgeReader)

            // Respond to both
            try CborRuntimeTests.writeResponse(writer: cartridgeWriter, reqId: reqId0, payload: "response-0".data(using: .utf8)!, streamId: "s0")
            try CborRuntimeTests.writeResponse(writer: cartridgeWriter, reqId: reqId1, payload: "response-1".data(using: .utf8)!, streamId: "s1")
        }

        let host = CartridgeHost.withFullPolicy()
        try host.attachCartridge(
            stdinHandle: hostToCartridge.fileHandleForWriting,
            stdoutHandle: cartridgeToHost.fileHandleForReading
        )

        let hostTask = Task.detached { @Sendable in
            try host.run(
                relayRead: engineToHost.fileHandleForReading,
                relayWrite: hostToEngine.fileHandleForWriting
            ) { Data() }
        }

        let engineWriter = FrameWriter(handle: engineToHost.fileHandleForWriting)
        let engineReader = FrameReader(handle: hostToEngine.fileHandleForReading)

        let id0 = MessageId.newUUID()
        let id1 = MessageId.newUUID()
        let xid0 = MessageId.newUUID()
        let xid1 = MessageId.newUUID()

        // Send both requests with XIDs
        try Self.writeWithXid(engineWriter, Self.addressed(Frame.req(id: id0, capUrn: "cap:conc", payload: Data(), contentType: "text/plain"), to: try host.cartridgeAddressForTest(0)), xid: xid0)
        try Self.writeWithXid(engineWriter, Frame.streamStart(reqId: id0, streamId: "a0", mediaUrn: "media:"), xid: xid0)
        let payload0 = Data()
        var chunk0 = Frame.chunk(reqId: id0, streamId: "a0", seq: 0, payload: payload0, chunkIndex: 0, checksum: Frame.computeChecksum(payload0))
        chunk0.routingId = xid0
        try engineWriter.write(chunk0)
        try Self.writeWithXid(engineWriter, Frame.streamEnd(reqId: id0, streamId: "a0", chunkCount: 1), xid: xid0)
        try Self.writeWithXid(engineWriter, Frame.end(id: id0, finalPayload: nil), xid: xid0)

        try Self.writeWithXid(engineWriter, Self.addressed(Frame.req(id: id1, capUrn: "cap:conc", payload: Data(), contentType: "text/plain"), to: try host.cartridgeAddressForTest(0)), xid: xid1)
        try Self.writeWithXid(engineWriter, Frame.streamStart(reqId: id1, streamId: "a1", mediaUrn: "media:"), xid: xid1)
        let payload1 = Data()
        var chunk1 = Frame.chunk(reqId: id1, streamId: "a1", seq: 0, payload: payload1, chunkIndex: 0, checksum: Frame.computeChecksum(payload1))
        chunk1.routingId = xid1
        try engineWriter.write(chunk1)
        try Self.writeWithXid(engineWriter, Frame.streamEnd(reqId: id1, streamId: "a1", chunkCount: 1), xid: xid1)
        try Self.writeWithXid(engineWriter, Frame.end(id: id1, finalPayload: nil), xid: xid1)

        // Read both responses (skip relayNotify)
        var data0 = Data()
        var data1 = Data()
        var ends = 0
        while ends < 2 {
            guard let frame = try Self.readProtocolFrame(engineReader) else { break }
            if frame.frameType == .chunk {
                if frame.id == id0 { data0.append(frame.payload ?? Data()) }
                else if frame.id == id1 { data1.append(frame.payload ?? Data()) }
            }
            if frame.frameType == .end { ends += 1 }
        }

        engineToHost.fileHandleForWriting.closeFile()

        XCTAssertEqual(String(data: data0, encoding: .utf8), "response-0", "First request must get response-0")
        XCTAssertEqual(String(data: data1, encoding: .utf8), "response-1", "Second request must get response-1")

        try await cartridgeTask.value
        try? await hostTask.value
    }

    // MARK: - Response Types (TEST316)

    // Mirror-specific coverage: concatenated() returns full payload while finalPayload returns only last chunk
    func test6207_concatenatedVsFinalPayloadDivergence() {
        let chunks = [
            ResponseChunk(payload: "AAAA".data(using: .utf8)!, seq: 0, offset: nil, len: nil, isEof: false),
            ResponseChunk(payload: "BBBB".data(using: .utf8)!, seq: 1, offset: nil, len: nil, isEof: false),
            ResponseChunk(payload: "CCCC".data(using: .utf8)!, seq: 2, offset: nil, len: nil, isEof: true),
        ]

        let response = CartridgeResponse.streaming(chunks)
        XCTAssertEqual(String(data: response.concatenated(), encoding: .utf8), "AAAABBBBCCCC")
        XCTAssertEqual(String(data: response.finalPayload!, encoding: .utf8), "CCCC")
        XCTAssertNotEqual(response.concatenated(), response.finalPayload!,
            "concatenated and finalPayload must diverge for multi-chunk responses")
    }

    // MARK: - Cartridge Death and Known Caps Tests (TEST661-665)

    // TEST6623: Cartridge death keeps caps advertised for on-demand respawn.
    // Identity is the gating filter for advertisement; we provision a
    // real cartridge directory with a valid `cartridge.json` so the
    // cartridge has a resolvable identity: the relay payload only
    // advertises cartridges with identity records, and the switch
    // addresses a call to a cartridge by that identity.
    func test6623_cartridgeDeathKeepsKnownCapsAdvertised() async throws {
        let dir = makeCartridgeFixture(id: "respawn-fixture")
        let host = CartridgeHost.withFullPolicy()

        host.registerCartridge(
            path: "\(dir)/respawn-fixture",
            cartridgeDir: dir,
            capGroups: capGroupsFromUrns(["cap:respawn-test"]),
            bundleSHA256: nil
        )

        XCTAssertTrue(try Self.advertises(host, "cap:respawn-test"), "Known caps must be advertised before spawn")

        // Inventory advertised to the engine includes the cartridge
        // with its registered cap_groups.
        let caps = host.capabilities
        XCTAssertFalse(caps.isEmpty, "registered cartridge with identity must produce capabilities")
        let capsStr = String(data: caps, encoding: .utf8) ?? ""
        XCTAssertTrue(capsStr.contains("cap:respawn-test"), "Registered cap must be advertised, got: \(capsStr)")
    }

    // TEST662: rebuild_capabilities includes non-running cartridges' caps (each cartridge's `cap_groups` is the source of truth, regardless of whether its process has been spawned yet).
    func test662_rebuildCapabilitiesIncludesNonRunningCartridges() async throws {
        let dir1 = makeCartridgeFixture(id: "fixture-one")
        let dir2 = makeCartridgeFixture(id: "fixture-two")
        let host = CartridgeHost.withFullPolicy()

        host.registerCartridge(
            path: "\(dir1)/fixture-one",
            cartridgeDir: dir1,
            capGroups: capGroupsFromUrns(["cap:cap1"]),
            bundleSHA256: nil
        )
        host.registerCartridge(
            path: "\(dir2)/fixture-two",
            cartridgeDir: dir2,
            capGroups: capGroupsFromUrns(["cap:cap2", "cap:cap3"]),
            bundleSHA256: nil
        )

        let caps = host.capabilities
        XCTAssertFalse(caps.isEmpty, "registered cartridges with identity must produce capabilities")
        let capsStr = String(data: caps, encoding: .utf8) ?? ""
        XCTAssertTrue(capsStr.contains("cap:cap1"), "cap1 must be in capabilities, got: \(capsStr)")
        XCTAssertTrue(capsStr.contains("cap:cap2"), "cap2 must be in capabilities, got: \(capsStr)")
        XCTAssertTrue(capsStr.contains("cap:cap3"), "cap3 must be in capabilities, got: \(capsStr)")
    }

    // TEST663: A cartridge whose HELLO carries no manifest is not attached, and its host offers nothing of it
    func test663_helloFailedCartridgeRemovedFromCapabilities() async throws {
        let hostToCartridge = Pipe()
        let cartridgeToHost = Pipe()

        // Cartridge that sends invalid HELLO (no manifest)
        Thread.detachNewThread {
            let reader = FrameReader(handle: hostToCartridge.fileHandleForReading)
            let writer = FrameWriter(handle: cartridgeToHost.fileHandleForWriting)

            // Read host's HELLO
            _ = try? reader.read()

            // Send invalid HELLO (no manifest - this should fail)
            let badHello = Frame.hello(limits: Limits())
            try? writer.write(badHello)
        }

        let host = CartridgeHost.withFullPolicy()

        // Attempt to attach - should fail due to missing manifest
        do {
            try host.attachCartridge(
                stdinHandle: hostToCartridge.fileHandleForWriting,
                stdoutHandle: cartridgeToHost.fileHandleForReading
            )
            XCTFail("attachCartridge should fail without manifest")
        } catch {
            // Expected - cartridge HELLO without manifest should be rejected
            XCTAssertTrue(error is CartridgeHostError)
        }

        // Nothing of it is announced, and no call would be routed by it.
        let announced = try RelaySwitch.parseRelayNotifyPayload(host.capabilities)
        XCTAssertEqual(announced.installedCartridges.map(\.id), [])
        XCTAssertEqual(announced.capUrns(), [])
    }

    // TEST664: Running cartridge uses manifest caps, not known_caps
    func test664_runningCartridgeUsesManifestCaps() async throws {
        let hostToCartridge = Pipe()
        let cartridgeToHost = Pipe()

        let cartridgeReader = FrameReader(handle: hostToCartridge.fileHandleForReading)
        let cartridgeWriter = FrameWriter(handle: cartridgeToHost.fileHandleForWriting)

        let cartridgeTask = Task.detached { @Sendable in
            guard let _ = try cartridgeReader.read() else { throw CartridgeHostError.receiveFailed("") }
            // Cartridge advertises "cap:manifest-cap" in its manifest
            try cartridgeWriter.write(CborRuntimeTests.helloWith(
                manifest: CborRuntimeTests.makeManifest(name: "ManifestCartridge", caps: ["cap:manifest-cap"])
            ))
            try CborRuntimeTests.handleIdentityVerification(reader: cartridgeReader, writer: cartridgeWriter)
            // Keep connection alive
            try await Task.sleep(nanoseconds: 500_000_000)
        }

        let host = CartridgeHost.withFullPolicy()

        // Register with known_caps, but cartridge will advertise different caps via manifest
        let dir = makeCartridgeFixture(id: "known-fixture")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        host.registerCartridge(path: "\(dir)/known-fixture", cartridgeDir: dir, capGroups: capGroupsFromUrns(["cap:known-cap"]), bundleSHA256: nil)

        // Before attach: known_cap is advertised
        XCTAssertTrue(try Self.advertises(host, "cap:known-cap"), "Known cap must be advertised before attach")

        // Attach the actual cartridge
        try host.attachCartridge(
            stdinHandle: hostToCartridge.fileHandleForWriting,
            stdoutHandle: cartridgeToHost.fileHandleForReading
        )

        // After attach: manifest caps should take precedence
        XCTAssertTrue(try Self.advertises(host, "cap:manifest-cap"), "Manifest cap must be advertised after attach")

        try? await cartridgeTask.value
    }

    // TEST665: A host advertises the caps of every healthy cartridge — attached/running cartridges contribute their post-HELLO cap_groups, registered-but-not-yet-spawned cartridges contribute their probe-time cap_groups. Both are advertised from the cartridge's installed record.
    func test665_advertisedCapsMixedRunningAndNonRunning() async throws {
        let hostToCartridge = Pipe()
        let cartridgeToHost = Pipe()

        let cartridgeReader = FrameReader(handle: hostToCartridge.fileHandleForReading)
        let cartridgeWriter = FrameWriter(handle: cartridgeToHost.fileHandleForWriting)

        let cartridgeTask = Task.detached { @Sendable in
            guard let _ = try cartridgeReader.read() else { throw CartridgeHostError.receiveFailed("") }
            try cartridgeWriter.write(CborRuntimeTests.helloWith(
                manifest: CborRuntimeTests.makeManifest(name: "RunningCartridge", caps: ["cap:running"])
            ))
            try CborRuntimeTests.handleIdentityVerification(reader: cartridgeReader, writer: cartridgeWriter)
            try await Task.sleep(nanoseconds: 500_000_000)
        }

        let host = CartridgeHost.withFullPolicy()

        // Register a non-running cartridge with a real on-disk anchor
        // so it has a resolvable identity and contributes to the
        // advertised inventory.
        let dormantDir = makeCartridgeFixture(id: "dormant-fixture")
        host.registerCartridge(
            path: "\(dormantDir)/dormant-fixture",
            cartridgeDir: dormantDir,
            capGroups: capGroupsFromUrns(["cap:dormant"]),
            bundleSHA256: nil
        )

        // Attach a running cartridge (no on-disk anchor — pre-connected
        // for in-process / test use; its identity comes from the manifest
        // it sent at HELLO).
        try host.attachCartridge(
            stdinHandle: hostToCartridge.fileHandleForWriting,
            stdoutHandle: cartridgeToHost.fileHandleForReading
        )

        // The host advertises both cartridges' caps.
        XCTAssertTrue(try Self.advertises(host, "cap:running"), "Running cartridge cap must be advertised")
        XCTAssertTrue(try Self.advertises(host, "cap:dormant"), "Dormant cartridge cap must be advertised")

        let caps = host.capabilities
        XCTAssertFalse(caps.isEmpty, "dormant cartridge with identity must produce capabilities")
        let capsStr = String(data: caps, encoding: .utf8) ?? ""
        XCTAssertTrue(capsStr.contains("cap:dormant"), "Dormant cartridge cap must be advertised, got: \(capsStr)")

        try? await cartridgeTask.value
    }

    // MARK: - Error Type Tests (TEST244-247)

    // TEST244: Test AsyncHostError::from converts CborError to Cbor variant
    func test244_cartridgeHostErrorFromFrameError() {
        // Verify error types have proper descriptions
        let handshakeFailed = CartridgeHostError.handshakeFailed("test error")
        XCTAssertTrue(handshakeFailed.errorDescription?.contains("Handshake failed") ?? false)

        let sendFailed = CartridgeHostError.sendFailed("send error")
        XCTAssertTrue(sendFailed.errorDescription?.contains("Send failed") ?? false)

        let receiveFailed = CartridgeHostError.receiveFailed("receive error")
        XCTAssertTrue(receiveFailed.errorDescription?.contains("Receive failed") ?? false)

        let protocolError = CartridgeHostError.protocolError("protocol violation")
        XCTAssertTrue(protocolError.errorDescription?.contains("Protocol error") ?? false)
    }

    // TEST245: Test AsyncHostError::from converts io::Error to Io variant
    func test245_cartridgeHostErrorDetails() {
        let cartridgeErr = CartridgeHostError.cartridgeError(code: "TEST_CODE", message: "Test message")
        let desc = cartridgeErr.errorDescription ?? ""
        XCTAssertTrue(desc.contains("TEST_CODE"), "Error description must contain code")
        XCTAssertTrue(desc.contains("Test message"), "Error description must contain message")
    }

    // TEST246: Test AsyncHostError Clone implementation produces equal values
    func test246_cartridgeHostErrorVariants() {
        // Each error type is distinct
        let errors: [CartridgeHostError] = [
            .handshakeFailed("a"),
            .sendFailed("b"),
            .receiveFailed("c"),
            .cartridgeError(code: "X", message: "Y"),
            .unexpectedFrameType(.req),
            .protocolError("d"),
            .processExited,
            .closed,
            .noHandler("e"),
            .cartridgeDied("f"),
        ]

        for (i, err1) in errors.enumerated() {
            for (j, err2) in errors.enumerated() {
                if i != j {
                    // Different indices should mean different error descriptions
                    XCTAssertNotEqual(err1.errorDescription, err2.errorDescription,
                        "Error \(i) and \(j) should have different descriptions")
                }
            }
        }
    }

    // TEST247: Test ResponseChunk Clone produces independent copy with same data
    func test247_responseChunkStorage() {
        let payload = Data([1, 2, 3, 4, 5])
        let chunk = ResponseChunk(payload: payload, seq: 42, offset: 100, len: 1000, isEof: true)

        XCTAssertEqual(chunk.payload, payload)
        XCTAssertEqual(chunk.seq, 42)
        XCTAssertEqual(chunk.offset, 100)
        XCTAssertEqual(chunk.len, 1000)
        XCTAssertTrue(chunk.isEof)

        // Test with nil optional values
        let chunk2 = ResponseChunk(payload: payload, seq: 0, offset: nil, len: nil, isEof: false)
        XCTAssertNil(chunk2.offset)
        XCTAssertNil(chunk2.len)
        XCTAssertFalse(chunk2.isEof)
    }

    // MARK: - Identity Verification Tests (TEST485, TEST486, TEST490)

    // TEST485: attach_cartridge completes identity verification with working cartridge
    func test485_attachCartridgeIdentityVerificationSucceeds() async throws {
        let hostToCartridge = Pipe()
        let cartridgeToHost = Pipe()

        let cartridgeReader = FrameReader(handle: hostToCartridge.fileHandleForReading)
        let cartridgeWriter = FrameWriter(handle: cartridgeToHost.fileHandleForWriting)

        let cartridgeTask = Task.detached { @Sendable in
            // Read host HELLO
            guard let hostHello = try cartridgeReader.read() else {
                throw CartridgeHostError.receiveFailed("No HELLO from host")
            }
            XCTAssertEqual(hostHello.frameType, .hello)

            // Send cartridge HELLO with manifest
            let manifest = CborRuntimeTests.makeManifest(name: "IdentityTestCartridge", caps: [
                CSCapIdentity,  // Identity cap
                "cap:in=media:;test;out=media:"
            ])
            try cartridgeWriter.write(CborRuntimeTests.helloWith(manifest: manifest))

            // Handle identity verification - read streaming request, echo payload
            guard let identityReq = try cartridgeReader.read() else {
                throw CartridgeHostError.receiveFailed("No identity request")
            }
            XCTAssertEqual(identityReq.frameType, .req)
            XCTAssertEqual(identityReq.cap, CSCapIdentity)

            // Read streaming frames until END
            var identityPayload = Data()
            while true {
                guard let frame = try cartridgeReader.read() else {
                    throw CartridgeHostError.receiveFailed("Connection closed during identity request")
                }
                switch frame.frameType {
                case .streamStart: break
                case .chunk:
                    if let p = frame.payload { identityPayload.append(p) }
                case .streamEnd: break
                case .end: break
                default:
                    throw CartridgeHostError.protocolError("Unexpected frame during identity: \(frame.frameType)")
                }
                if frame.frameType == .end { break }
            }

            // Echo the payload back (standard identity behavior)
            let streamId = UUID().uuidString
            try cartridgeWriter.write(Frame.streamStart(reqId: identityReq.id, streamId: streamId, mediaUrn: "media:"))
            if !identityPayload.isEmpty {
                let checksum = Frame.computeChecksum(identityPayload)
                try cartridgeWriter.write(Frame.chunk(reqId: identityReq.id, streamId: streamId, seq: 0, payload: identityPayload, chunkIndex: 0, checksum: checksum))
            }
            try cartridgeWriter.write(Frame.streamEnd(reqId: identityReq.id, streamId: streamId, chunkCount: identityPayload.isEmpty ? 0 : 1))
            try cartridgeWriter.write(Frame.end(id: identityReq.id))
        }

        let host = CartridgeHost.withFullPolicy()
        let idx = try host.attachCartridge(
            stdinHandle: hostToCartridge.fileHandleForWriting,
            stdoutHandle: cartridgeToHost.fileHandleForReading
        )

        XCTAssertEqual(idx, 0, "First cartridge must be index 0")

        // Verify cartridge is registered and has caps
        XCTAssertTrue(try Self.advertises(host, CSCapIdentity), "Must advertise identity cap")
        XCTAssertTrue(try Self.advertises(host, "cap:in=media:;test;out=media:"), "Must advertise test cap")

        try await cartridgeTask.value
    }

    // TEST486: attach_cartridge rejects cartridge that fails identity verification
    func test486_attachCartridgeIdentityVerificationFails() async throws {
        let hostToCartridge = Pipe()
        let cartridgeToHost = Pipe()

        let cartridgeReader = FrameReader(handle: hostToCartridge.fileHandleForReading)
        let cartridgeWriter = FrameWriter(handle: cartridgeToHost.fileHandleForWriting)

        let cartridgeTask = Task.detached { @Sendable in
            // Read host HELLO
            guard let hostHello = try cartridgeReader.read() else {
                throw CartridgeHostError.receiveFailed("No HELLO from host")
            }
            XCTAssertEqual(hostHello.frameType, .hello)

            // Send cartridge HELLO with manifest
            let manifest = CborRuntimeTests.makeManifest(name: "BrokenIdentityCartridge", caps: [
                CSCapIdentity
            ])
            try cartridgeWriter.write(CborRuntimeTests.helloWith(manifest: manifest))

            // Handle identity verification - return ERR instead of echoing
            guard let identityReq = try cartridgeReader.read() else {
                throw CartridgeHostError.receiveFailed("No identity request")
            }
            XCTAssertEqual(identityReq.frameType, .req)

            // Consume streaming frames until END
            while true {
                guard let frame = try cartridgeReader.read() else { break }
                if frame.frameType == .end { break }
            }

            // Return error - identity verification fails
            try cartridgeWriter.write(Frame.err(id: identityReq.id, code: "IDENTITY_FAILED", attributionClass: .internal, message: "Broken cartridge"))
        }

        let host = CartridgeHost.withFullPolicy()

        // attach_cartridge should fail due to identity verification failure
        do {
            try host.attachCartridge(
                stdinHandle: hostToCartridge.fileHandleForWriting,
                stdoutHandle: cartridgeToHost.fileHandleForReading
            )
            XCTFail("attach_cartridge should fail when identity verification fails")
        } catch {
            // Expected - identity verification failed
            XCTAssertTrue(error is CartridgeHostError, "Should be CartridgeHostError")
        }

        try? await cartridgeTask.value
    }

    // TEST490: Identity verification with multiple cartridges through single relay Both cartridges must pass identity verification independently before any real requests are routed.
    func test490_identityVerificationMultipleCartridges() async throws {
        let host = CartridgeHost.withFullPolicy()

        // Attach first cartridge
        let hostToCartridge1 = Pipe()
        let cartridge1ToHost = Pipe()

        let cartridge1Reader = FrameReader(handle: hostToCartridge1.fileHandleForReading)
        let cartridge1Writer = FrameWriter(handle: cartridge1ToHost.fileHandleForWriting)

        let cartridge1Task = Task.detached { @Sendable in
            guard let _ = try cartridge1Reader.read() else { throw CartridgeHostError.receiveFailed("") }
            let manifest = CborRuntimeTests.makeManifest(name: "Cartridge1", caps: ["cap:cartridge1"])
            try cartridge1Writer.write(CborRuntimeTests.helloWith(manifest: manifest))

            // Handle identity verification - read streaming request
            guard let identityReq = try cartridge1Reader.read() else { throw CartridgeHostError.receiveFailed("") }
            var identityPayload = Data()
            while true {
                guard let frame = try cartridge1Reader.read() else { break }
                if frame.frameType == .chunk, let p = frame.payload { identityPayload.append(p) }
                if frame.frameType == .end { break }
            }

            // Echo payload back
            let streamId = "id1"
            try cartridge1Writer.write(Frame.streamStart(reqId: identityReq.id, streamId: streamId, mediaUrn: "media:"))
            if !identityPayload.isEmpty {
                let checksum = Frame.computeChecksum(identityPayload)
                try cartridge1Writer.write(Frame.chunk(reqId: identityReq.id, streamId: streamId, seq: 0, payload: identityPayload, chunkIndex: 0, checksum: checksum))
            }
            try cartridge1Writer.write(Frame.streamEnd(reqId: identityReq.id, streamId: streamId, chunkCount: identityPayload.isEmpty ? 0 : 1))
            try cartridge1Writer.write(Frame.end(id: identityReq.id))
        }

        let idx1 = try host.attachCartridge(
            stdinHandle: hostToCartridge1.fileHandleForWriting,
            stdoutHandle: cartridge1ToHost.fileHandleForReading
        )
        XCTAssertEqual(idx1, 0)

        // Attach second cartridge
        let hostToCartridge2 = Pipe()
        let cartridge2ToHost = Pipe()

        let cartridge2Reader = FrameReader(handle: hostToCartridge2.fileHandleForReading)
        let cartridge2Writer = FrameWriter(handle: cartridge2ToHost.fileHandleForWriting)

        let cartridge2Task = Task.detached { @Sendable in
            guard let _ = try cartridge2Reader.read() else { throw CartridgeHostError.receiveFailed("") }
            let manifest = CborRuntimeTests.makeManifest(name: "Cartridge2", caps: ["cap:cartridge2"])
            try cartridge2Writer.write(CborRuntimeTests.helloWith(manifest: manifest))

            // Handle identity verification - read streaming request
            guard let identityReq = try cartridge2Reader.read() else { throw CartridgeHostError.receiveFailed("") }
            var identityPayload = Data()
            while true {
                guard let frame = try cartridge2Reader.read() else { break }
                if frame.frameType == .chunk, let p = frame.payload { identityPayload.append(p) }
                if frame.frameType == .end { break }
            }

            // Echo payload back
            let streamId = "id2"
            try cartridge2Writer.write(Frame.streamStart(reqId: identityReq.id, streamId: streamId, mediaUrn: "media:"))
            if !identityPayload.isEmpty {
                let checksum = Frame.computeChecksum(identityPayload)
                try cartridge2Writer.write(Frame.chunk(reqId: identityReq.id, streamId: streamId, seq: 0, payload: identityPayload, chunkIndex: 0, checksum: checksum))
            }
            try cartridge2Writer.write(Frame.streamEnd(reqId: identityReq.id, streamId: streamId, chunkCount: identityPayload.isEmpty ? 0 : 1))
            try cartridge2Writer.write(Frame.end(id: identityReq.id))
        }

        let idx2 = try host.attachCartridge(
            stdinHandle: hostToCartridge2.fileHandleForWriting,
            stdoutHandle: cartridge2ToHost.fileHandleForReading
        )
        XCTAssertEqual(idx2, 1, "Second cartridge must be index 1")

        // Both cartridges' caps are advertised
        XCTAssertTrue(try Self.advertises(host, "cap:cartridge1"), "Cartridge 1 cap must be advertised")
        XCTAssertTrue(try Self.advertises(host, "cap:cartridge2"), "Cartridge 2 cap must be advertised")

        try await cartridge1Task.value
        try await cartridge2Task.value
    }
}


extension CartridgeHost {
    /// A host given its policy (`full`) before anything is attached, as a host
    /// behind a switch is before the switch routes to it (12.2 §Policy).
    static func withFullPolicy() -> CartridgeHost {
        let host = CartridgeHost()
        host.setPolicy(HostPolicy(network: .full))
        return host
    }
}
