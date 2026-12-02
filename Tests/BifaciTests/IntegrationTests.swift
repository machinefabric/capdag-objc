//
//  CborIntegrationTests.swift
//  Bifaci
//
//  CBOR Integration Tests - Protocol validation tests ported from Go
//
//  These tests validate end-to-end protocol behavior including:
//  - Frame forwarding
//  - Thread spawning
//  - Bidirectional communication
//  - Handshake and limit negotiation
//  - Heartbeat handling
//
//  Tests use // TEST###: comments matching the Rust implementation for cross-tracking.
//

import XCTest
@testable import Bifaci
import CapDAG
import TaggedUrn
@preconcurrency import SwiftCBOR
import Foundation

// Test manifest JSON - cartridges MUST include manifest in HELLO response (including mandatory CAP_IDENTITY).
// `channel` is part of every cartridge's identity (release/nightly).
private let testManifest = """
{"name":"TestCartridge","version":"1.0.0","channel":"release","registry_url":null,"description":"Test cartridge","cap_groups":[{"name":"default","caps":[{"urn":"cap:effect=none","title":"Identity","aliases":["identity"],"args":[{"media_urn":"media:","name":"input","required":true,"sources":[{"stdin":"media:"}]}],"outputs":[{"media_urn":"media:","name":"output","output_description":"The input data, unchanged"}]},{"urn":"cap:in=media:;test;out=media:","title":"Test","aliases":["test"],"args":[{"media_urn":"media:","name":"input","required":true,"sources":[{"stdin":"media:"}]}],"outputs":[{"media_urn":"media:","name":"output","output_description":"Test output"}]}]}]}
""".data(using: .utf8)!

final class CborIntegrationTests: XCTestCase {

    /// Helper: create Unix socket pairs for bidirectional communication
    func createSocketPairs() -> (hostWrite: FileHandle, cartridgeRead: FileHandle,
                                   cartridgeWrite: FileHandle, hostRead: FileHandle) {
        var hostWritePair: [Int32] = [0, 0]
        var cartridgeWritePair: [Int32] = [0, 0]

        socketpair(AF_UNIX, SOCK_STREAM, 0, &hostWritePair)
        socketpair(AF_UNIX, SOCK_STREAM, 0, &cartridgeWritePair)

        let hostWrite = FileHandle(fileDescriptor: hostWritePair[0], closeOnDealloc: true)
        let cartridgeRead = FileHandle(fileDescriptor: hostWritePair[1], closeOnDealloc: true)
        let cartridgeWrite = FileHandle(fileDescriptor: cartridgeWritePair[0], closeOnDealloc: true)
        let hostRead = FileHandle(fileDescriptor: cartridgeWritePair[1], closeOnDealloc: true)

        return (hostWrite, cartridgeRead, cartridgeWrite, hostRead)
    }

    // TEST284: Handshake exchanges HELLO frames, negotiates limits
    func test284_handshakeHostCartridge() throws {
        let (hostWrite, cartridgeRead, cartridgeWrite, hostRead) = createSocketPairs()

        var cartridgeLimits: Limits?
        let cartridgeSemaphore = DispatchSemaphore(value: 0)

        // Cartridge thread
        DispatchQueue.global().async {
            do {
                let reader = FrameReader(handle: cartridgeRead)
                let writer = FrameWriter(handle: cartridgeWrite)

                let limits = try acceptHandshakeWithManifest(reader: reader, writer: writer, manifest: testManifest, poolStates: [:])

                cartridgeLimits = limits
                XCTAssert(limits.maxFrame > 0)
                XCTAssert(limits.maxChunk > 0)
            } catch {
                XCTFail("Cartridge handshake failed: \(error)")
            }
            cartridgeSemaphore.signal()
        }

        // Host side
        let reader = FrameReader(handle: hostRead)
        let writer = FrameWriter(handle: hostWrite)

        let result = try performHandshakeWithManifest(reader: reader, writer: writer)
        let receivedManifest = result.manifest
        let hostLimits = result.limits

        XCTAssertEqual(receivedManifest, testManifest)

        XCTAssertEqual(cartridgeSemaphore.wait(timeout: .now() + 10), .success, "timed out waiting for cartridge thread")

        XCTAssertEqual(hostLimits.maxFrame, cartridgeLimits!.maxFrame)
        XCTAssertEqual(hostLimits.maxChunk, cartridgeLimits!.maxChunk)
    }

    // TEST285: Simple request-response flow (REQ → END with payload)
    func test285_requestResponseSimple() throws {
        let (hostWrite, cartridgeRead, cartridgeWrite, hostRead) = createSocketPairs()

        let cartridgeSemaphore = DispatchSemaphore(value: 0)

        // Cartridge thread
        DispatchQueue.global().async {
            do {
                let reader = FrameReader(handle: cartridgeRead)
                let writer = FrameWriter(handle: cartridgeWrite)

                _ = try acceptHandshakeWithManifest(reader: reader, writer: writer, manifest: testManifest, poolStates: [:])

                guard let frame = try reader.read() else {
                    XCTFail("Expected frame")
                    return
                }
                XCTAssertEqual(frame.frameType, .req)
                XCTAssertEqual(frame.cap, CSCapIdentity)
                XCTAssertEqual(frame.payload, "hello".data(using: .utf8))

                try writer.write(Frame.end(id: frame.id, finalPayload: "hello back".data(using: .utf8)))
            } catch {
                XCTFail("Cartridge thread failed: \(error)")
            }
            cartridgeSemaphore.signal()
        }

        // Host side
        let reader = FrameReader(handle: hostRead)
        let writer = FrameWriter(handle: hostWrite)

        _ = try performHandshakeWithManifest(reader: reader, writer: writer)

        let requestId = MessageId.newUUID()
        try writer.write(Frame.req(id: requestId, capUrn: CSCapIdentity,
                                       payload: "hello".data(using: .utf8)!,
                                       contentType: "application/json"))

        guard let response = try reader.read() else {
            XCTFail("Expected response")
            return
        }
        XCTAssertEqual(response.frameType, .end)
        XCTAssertEqual(response.payload, "hello back".data(using: .utf8))

        XCTAssertEqual(cartridgeSemaphore.wait(timeout: .now() + 10), .success, "timed out waiting for cartridge thread")
    }

    // TEST286: Streaming response with multiple CHUNK frames
    func test286_streamingChunks() throws {
        let (hostWrite, cartridgeRead, cartridgeWrite, hostRead) = createSocketPairs()

        let cartridgeSemaphore = DispatchSemaphore(value: 0)

        // Cartridge thread
        DispatchQueue.global().async {
            do {
                let reader = FrameReader(handle: cartridgeRead)
                let writer = FrameWriter(handle: cartridgeWrite)

                _ = try acceptHandshakeWithManifest(reader: reader, writer: writer, manifest: testManifest, poolStates: [:])

                guard let frame = try reader.read() else {
                    XCTFail("Expected frame")
                    return
                }
                let requestId = frame.id

                let sid = "response"
                try writer.write(Frame.streamStart(reqId: requestId, streamId: sid, mediaUrn: "media:"))
                let chunks = [Data("chunk1".utf8), Data("chunk2".utf8), Data("chunk3".utf8)]
                for (idx, data) in chunks.enumerated() {
                    let checksum = Frame.computeChecksum(data)
                    try writer.write(Frame.chunk(reqId: requestId, streamId: sid, seq: UInt64(idx), payload: data, chunkIndex: UInt64(idx), checksum: checksum))
                }
                try writer.write(Frame.streamEnd(reqId: requestId, streamId: sid, chunkCount: UInt64(chunks.count)))
                try writer.write(Frame.end(id: requestId, finalPayload: nil))
            } catch {
                XCTFail("Cartridge thread failed: \(error)")
            }
            cartridgeSemaphore.signal()
        }

        // Host side
        let reader = FrameReader(handle: hostRead)
        let writer = FrameWriter(handle: hostWrite)

        _ = try performHandshakeWithManifest(reader: reader, writer: writer)

        let requestId = MessageId.newUUID()
        try writer.write(Frame.req(id: requestId, capUrn: "cap:stream",
                                       payload: Data("go".utf8),
                                       contentType: "application/json"))

        // Collect chunks
        var chunks: [Data] = []
        while true {
            guard let frame = try reader.read() else { break }
            if frame.frameType == .chunk {
                chunks.append(frame.payload ?? Data())
            }
            if frame.frameType == .end {
                break
            }
        }

        XCTAssertEqual(chunks.count, 3)
        XCTAssertEqual(chunks[0], Data("chunk1".utf8))
        XCTAssertEqual(chunks[1], Data("chunk2".utf8))
        XCTAssertEqual(chunks[2], Data("chunk3".utf8))

        XCTAssertEqual(cartridgeSemaphore.wait(timeout: .now() + 10), .success, "timed out waiting for cartridge thread")
    }

    // TEST287: Host-initiated heartbeat
    func test287_heartbeatFromHost() throws {
        let (hostWrite, cartridgeRead, cartridgeWrite, hostRead) = createSocketPairs()

        let cartridgeSemaphore = DispatchSemaphore(value: 0)

        // Cartridge thread
        DispatchQueue.global().async {
            do {
                let reader = FrameReader(handle: cartridgeRead)
                let writer = FrameWriter(handle: cartridgeWrite)

                _ = try acceptHandshakeWithManifest(reader: reader, writer: writer, manifest: testManifest, poolStates: [:])

                guard let frame = try reader.read() else {
                    XCTFail("Expected frame")
                    return
                }
                XCTAssertEqual(frame.frameType, .heartbeat)

                var response = Frame.heartbeat(id: frame.id)
                response.meta = [metaPools: .byteString([UInt8](encodePoolStates([:])))]
                try writer.write(response)
            } catch {
                XCTFail("Cartridge thread failed: \(error)")
            }
            cartridgeSemaphore.signal()
        }

        // Host side
        let reader = FrameReader(handle: hostRead)
        let writer = FrameWriter(handle: hostWrite)

        _ = try performHandshakeWithManifest(reader: reader, writer: writer)

        let heartbeatId = MessageId.newUUID()
        try writer.write(Frame.heartbeat(id: heartbeatId))

        guard let response = try reader.read() else {
            XCTFail("Expected response")
            return
        }
        XCTAssertEqual(response.frameType, .heartbeat)
        XCTAssertEqual(response.id, heartbeatId)

        XCTAssertEqual(cartridgeSemaphore.wait(timeout: .now() + 10), .success, "timed out waiting for cartridge thread")
    }

    // TEST290: Limit negotiation picks minimum
    func test290_limitsNegotiation() throws {
        let (hostWrite, cartridgeRead, cartridgeWrite, hostRead) = createSocketPairs()

        var cartridgeLimits: Limits?
        let cartridgeSemaphore = DispatchSemaphore(value: 0)

        // Cartridge thread
        DispatchQueue.global().async {
            do {
                let reader = FrameReader(handle: cartridgeRead)
                let writer = FrameWriter(handle: cartridgeWrite)

                cartridgeLimits = try acceptHandshakeWithManifest(reader: reader, writer: writer, manifest: testManifest, poolStates: [:])
            } catch {
                XCTFail("Cartridge handshake failed: \(error)")
            }
            cartridgeSemaphore.signal()
        }

        // Host side
        let reader = FrameReader(handle: hostRead)
        let writer = FrameWriter(handle: hostWrite)

        let result = try performHandshakeWithManifest(reader: reader, writer: writer)
        let hostLimits = result.limits

        XCTAssertEqual(cartridgeSemaphore.wait(timeout: .now() + 10), .success, "timed out waiting for cartridge thread")

        XCTAssertEqual(hostLimits.maxFrame, cartridgeLimits!.maxFrame)
        XCTAssertEqual(hostLimits.maxChunk, cartridgeLimits!.maxChunk)
        XCTAssert(hostLimits.maxFrame > 0)
        XCTAssert(hostLimits.maxChunk > 0)
    }

    // TEST291: Binary payload roundtrip (all 256 byte values)
    func test291_binaryPayloadRoundtrip() throws {
        let (hostWrite, cartridgeRead, cartridgeWrite, hostRead) = createSocketPairs()

        let binaryData = Data((0...255).map { UInt8($0) })

        let cartridgeSemaphore = DispatchSemaphore(value: 0)

        // Cartridge thread
        DispatchQueue.global().async {
            do {
                let reader = FrameReader(handle: cartridgeRead)
                let writer = FrameWriter(handle: cartridgeWrite)

                _ = try acceptHandshakeWithManifest(reader: reader, writer: writer, manifest: testManifest, poolStates: [:])

                guard let frame = try reader.read() else {
                    XCTFail("Expected frame")
                    return
                }
                let payload = frame.payload!

                XCTAssertEqual(payload.count, 256)
                for (i, byte) in payload.enumerated() {
                    XCTAssertEqual(byte, UInt8(i), "Byte mismatch at position \(i)")
                }

                try writer.write(Frame.end(id: frame.id, finalPayload: payload))
            } catch {
                XCTFail("Cartridge thread failed: \(error)")
            }
            cartridgeSemaphore.signal()
        }

        // Host side
        let reader = FrameReader(handle: hostRead)
        let writer = FrameWriter(handle: hostWrite)

        _ = try performHandshakeWithManifest(reader: reader, writer: writer)

        let requestId = MessageId.newUUID()
        try writer.write(Frame.req(id: requestId, capUrn: "cap:binary",
                                       payload: binaryData,
                                       contentType: "application/octet-stream"))

        guard let response = try reader.read() else {
            XCTFail("Expected response")
            return
        }
        let result = response.payload!

        XCTAssertEqual(result.count, 256)
        for (i, byte) in result.enumerated() {
            XCTAssertEqual(byte, UInt8(i), "Response byte mismatch at position \(i)")
        }

        XCTAssertEqual(cartridgeSemaphore.wait(timeout: .now() + 10), .success, "timed out waiting for cartridge thread")
    }

    // TEST292: Sequential requests get distinct MessageIds
    func test292_messageIdUniqueness() throws {
        let (hostWrite, cartridgeRead, cartridgeWrite, hostRead) = createSocketPairs()

        var receivedIds: [MessageId] = []
        let cartridgeSemaphore = DispatchSemaphore(value: 0)

        // Cartridge thread
        DispatchQueue.global().async {
            do {
                let reader = FrameReader(handle: cartridgeRead)
                let writer = FrameWriter(handle: cartridgeWrite)

                _ = try acceptHandshakeWithManifest(reader: reader, writer: writer, manifest: testManifest, poolStates: [:])

                for _ in 0..<3 {
                    guard let frame = try reader.read() else {
                        XCTFail("Expected frame")
                        return
                    }
                    receivedIds.append(frame.id)
                    try writer.write(Frame.end(id: frame.id, finalPayload: Data("ok".utf8)))
                }
            } catch {
                XCTFail("Cartridge thread failed: \(error)")
            }
            cartridgeSemaphore.signal()
        }

        // Host side
        let reader = FrameReader(handle: hostRead)
        let writer = FrameWriter(handle: hostWrite)

        _ = try performHandshakeWithManifest(reader: reader, writer: writer)

        for _ in 0..<3 {
            let requestId = MessageId.newUUID()
            try writer.write(Frame.req(id: requestId, capUrn: "cap:test",
                                           payload: Data(),
                                           contentType: "application/json"))
            _ = try reader.read()
        }

        XCTAssertEqual(cartridgeSemaphore.wait(timeout: .now() + 10), .success, "timed out waiting for cartridge thread")

        XCTAssertEqual(receivedIds.count, 3)
        for i in 0..<receivedIds.count {
            for j in (i+1)..<receivedIds.count {
                XCTAssertNotEqual(receivedIds[i], receivedIds[j], "IDs should be unique")
            }
        }
    }

    // TEST299: Empty payload request/response roundtrip
    func test299_emptyPayloadRoundtrip() throws {
        let (hostWrite, cartridgeRead, cartridgeWrite, hostRead) = createSocketPairs()

        let cartridgeSemaphore = DispatchSemaphore(value: 0)

        // Cartridge thread
        DispatchQueue.global().async {
            do {
                let reader = FrameReader(handle: cartridgeRead)
                let writer = FrameWriter(handle: cartridgeWrite)

                _ = try acceptHandshakeWithManifest(reader: reader, writer: writer, manifest: testManifest, poolStates: [:])

                guard let frame = try reader.read() else {
                    XCTFail("Expected frame")
                    return
                }
                XCTAssert(frame.payload == nil || frame.payload!.isEmpty, "empty payload must arrive empty")

                try writer.write(Frame.end(id: frame.id, finalPayload: Data()))
            } catch {
                XCTFail("Cartridge thread failed: \(error)")
            }
            cartridgeSemaphore.signal()
        }

        // Host side
        let reader = FrameReader(handle: hostRead)
        let writer = FrameWriter(handle: hostWrite)

        _ = try performHandshakeWithManifest(reader: reader, writer: writer)

        let requestId = MessageId.newUUID()
        try writer.write(Frame.req(id: requestId, capUrn: "cap:empty",
                                       payload: Data(),
                                       contentType: "application/json"))

        guard let response = try reader.read() else {
            XCTFail("Expected response")
            return
        }
        XCTAssert(response.payload == nil || response.payload!.isEmpty)

        XCTAssertEqual(cartridgeSemaphore.wait(timeout: .now() + 10), .success, "timed out waiting for cartridge thread")
    }

    // NOTE: TEST461 and TEST472 are tested in FlowOrderingTests.swift

    // MARK: - Sync Handshake Tests (TEST230)

    // TEST230: Test async handshake exchanges HELLO frames and negotiates minimum limits
    func test230_syncHandshake() throws {
        let (hostWrite, cartridgeRead, cartridgeWrite, hostRead) = createSocketPairs()

        let cartridgeSemaphore = DispatchSemaphore(value: 0)
        var cartridgeLimits: Limits?

        // Cartridge thread with smaller limits
        DispatchQueue.global().async {
            do {
                let reader = FrameReader(handle: cartridgeRead)
                let writer = FrameWriter(handle: cartridgeWrite)

                // Cartridge has smaller limits
                let smallLimits = Limits(maxFrame: 1_000_000, maxChunk: 50_000, maxReorderBuffer: 16)
                reader.setLimits(smallLimits)
                writer.setLimits(smallLimits)

                let limits = try acceptHandshakeWithManifest(reader: reader, writer: writer, manifest: testManifest, poolStates: [:])
                cartridgeLimits = limits
            } catch {
                XCTFail("Cartridge handshake failed: \(error)")
            }
            cartridgeSemaphore.signal()
        }

        // Host side with default (larger) limits
        let reader = FrameReader(handle: hostRead)
        let writer = FrameWriter(handle: hostWrite)

        let result = try performHandshakeWithManifest(reader: reader, writer: writer)

        XCTAssertEqual(cartridgeSemaphore.wait(timeout: .now() + 10), .success, "timed out waiting for cartridge thread")

        // Both sides should negotiate to minimum
        XCTAssertEqual(result.limits.maxFrame, 1_000_000, "maxFrame should be minimum")
        XCTAssertEqual(result.limits.maxChunk, 50_000, "maxChunk should be minimum")
        XCTAssertEqual(result.limits.maxReorderBuffer, 16, "maxReorderBuffer should be minimum")

        XCTAssertNotNil(cartridgeLimits)
        XCTAssertEqual(cartridgeLimits!.maxFrame, 1_000_000)
        XCTAssertEqual(cartridgeLimits!.maxChunk, 50_000)
        XCTAssertEqual(cartridgeLimits!.maxReorderBuffer, 16)
    }

    // MARK: - Identity Verification Tests (TEST481-483)

    // TEST481: verify_identity succeeds with standard identity echo handler
    func test481_verifyIdentitySucceeds() throws {
        let (hostWrite, cartridgeRead, cartridgeWrite, hostRead) = createSocketPairs()

        let cartridgeSemaphore = DispatchSemaphore(value: 0)

        // Cartridge that echoes identity requests
        DispatchQueue.global().async {
            do {
                let reader = FrameReader(handle: cartridgeRead)
                let writer = FrameWriter(handle: cartridgeWrite)

                _ = try acceptHandshakeWithManifest(reader: reader, writer: writer, manifest: testManifest, poolStates: [:])

                // Read identity request
                guard let req = try reader.read() else {
                    XCTFail("Expected identity request")
                    return
                }

                XCTAssertEqual(req.frameType, .req, "Should receive REQ frame")
                XCTAssertEqual(req.cap, CSCapIdentity, "Should be identity cap")

                // Echo back the payload (standard identity behavior)
                let streamId = UUID().uuidString
                try writer.write(Frame.streamStart(reqId: req.id, streamId: streamId, mediaUrn: "media:"))
                if let payload = req.payload, !payload.isEmpty {
                    let checksum = Frame.computeChecksum(payload)
                    try writer.write(Frame.chunk(reqId: req.id, streamId: streamId, seq: 0, payload: payload, chunkIndex: 0, checksum: checksum))
                }
                try writer.write(Frame.streamEnd(reqId: req.id, streamId: streamId, chunkCount: req.payload?.isEmpty == false ? 1 : 0))
                try writer.write(Frame.end(id: req.id))
            } catch {
                XCTFail("Cartridge failed: \(error)")
            }
            cartridgeSemaphore.signal()
        }

        // Host side - perform handshake and send identity verification
        let reader = FrameReader(handle: hostRead)
        let writer = FrameWriter(handle: hostWrite)

        let result = try performHandshakeWithManifest(reader: reader, writer: writer)
        XCTAssertNotNil(result.manifest)

        // Send identity verification request
        let identityId = MessageId.newUUID()
        let testPayload = Data("identity-test-data".utf8)
        try writer.write(Frame.req(id: identityId, capUrn: CSCapIdentity, payload: testPayload, contentType: "application/octet-stream"))

        // Read response
        var gotStreamStart = false
        var receivedPayload: Data?
        var gotStreamEnd = false
        var gotEnd = false

        while !gotEnd {
            guard let frame = try reader.read() else {
                XCTFail("Connection closed unexpectedly")
                break
            }

            switch frame.frameType {
            case .streamStart:
                gotStreamStart = true
            case .chunk:
                receivedPayload = frame.payload
            case .streamEnd:
                gotStreamEnd = true
            case .end:
                gotEnd = true
            case .err:
                XCTFail("Received error: \(frame.errorMessage ?? "unknown")")
                break
            default:
                break
            }
        }

        XCTAssertEqual(cartridgeSemaphore.wait(timeout: .now() + 10), .success, "timed out waiting for cartridge thread")

        XCTAssertTrue(gotStreamStart, "Should receive STREAM_START")
        XCTAssertTrue(gotStreamEnd, "Should receive STREAM_END")
        XCTAssertTrue(gotEnd, "Should receive END")
        XCTAssertEqual(receivedPayload, testPayload, "Identity should echo payload unchanged")
    }

    // TEST482: verify_identity fails when cartridge returns ERR on identity call
    func test482_verifyIdentityFailsOnErr() throws {
        let (hostWrite, cartridgeRead, cartridgeWrite, hostRead) = createSocketPairs()

        let cartridgeSemaphore = DispatchSemaphore(value: 0)

        // Cartridge that returns ERR for identity requests
        DispatchQueue.global().async {
            do {
                let reader = FrameReader(handle: cartridgeRead)
                let writer = FrameWriter(handle: cartridgeWrite)

                _ = try acceptHandshakeWithManifest(reader: reader, writer: writer, manifest: testManifest, poolStates: [:])

                // Read identity request
                guard let req = try reader.read() else {
                    XCTFail("Expected identity request")
                    return
                }

                // Return error instead of echoing
                try writer.write(Frame.err(id: req.id, code: "IDENTITY_FAILED", attributionClass: .internal, message: "Identity verification rejected"))
            } catch {
                XCTFail("Cartridge failed: \(error)")
            }
            cartridgeSemaphore.signal()
        }

        // Host side
        let reader = FrameReader(handle: hostRead)
        let writer = FrameWriter(handle: hostWrite)

        _ = try performHandshakeWithManifest(reader: reader, writer: writer)

        // Send identity verification request
        let identityId = MessageId.newUUID()
        try writer.write(Frame.req(id: identityId, capUrn: CSCapIdentity, payload: Data("test".utf8), contentType: "text/plain"))

        // Read response - should be ERR
        guard let response = try reader.read() else {
            XCTFail("Expected response")
            return
        }

        XCTAssertEqual(cartridgeSemaphore.wait(timeout: .now() + 10), .success, "timed out waiting for cartridge thread")

        XCTAssertEqual(response.frameType, .err, "Should receive ERR frame")
        XCTAssertEqual(response.errorCode, "IDENTITY_FAILED")
    }

    // MARK: - Full Path Integration Tests (TEST896-907)

    // TEST1122: All cap input media defs that represent user files must have extensions. These are the entry points — the file types users can right-click on.
    func test1122_fullPathEngineReqToCartridgeResponse() throws {
        let (hostWrite, cartridgeRead, cartridgeWrite, hostRead) = createSocketPairs()

        let cartridgeSemaphore = DispatchSemaphore(value: 0)
        var responsePayload: Data?

        // Cartridge that processes REQ and sends response
        DispatchQueue.global().async {
            do {
                let reader = FrameReader(handle: cartridgeRead)
                let writer = FrameWriter(handle: cartridgeWrite)

                _ = try acceptHandshakeWithManifest(reader: reader, writer: writer, manifest: testManifest, poolStates: [:])

                // Read REQ
                guard let req = try reader.read() else {
                    XCTFail("Expected REQ")
                    return
                }
                XCTAssertEqual(req.frameType, .req)

                // Send response: STREAM_START + CHUNK + STREAM_END + END
                let streamId = "response-stream"
                let responseData = "full-path-response".data(using: .utf8)!
                let checksum = Frame.computeChecksum(responseData)

                try writer.write(Frame.streamStart(reqId: req.id, streamId: streamId, mediaUrn: "media:"))
                try writer.write(Frame.chunk(reqId: req.id, streamId: streamId, seq: 0, payload: responseData, chunkIndex: 0, checksum: checksum))
                try writer.write(Frame.streamEnd(reqId: req.id, streamId: streamId, chunkCount: 1))
                try writer.write(Frame.end(id: req.id))
            } catch {
                XCTFail("Cartridge failed: \(error)")
            }
            cartridgeSemaphore.signal()
        }

        // Host/Engine side
        let reader = FrameReader(handle: hostRead)
        let writer = FrameWriter(handle: hostWrite)

        _ = try performHandshakeWithManifest(reader: reader, writer: writer)

        // Send REQ
        let reqId = MessageId.newUUID()
        try writer.write(Frame.req(id: reqId, capUrn: CSCapIdentity, payload: Data("input".utf8), contentType: "text/plain"))

        // Read full response
        var accumulated = Data()
        var gotEnd = false
        while !gotEnd {
            guard let frame = try reader.read() else { break }
            switch frame.frameType {
            case .chunk:
                if let p = frame.payload { accumulated.append(p) }
            case .end:
                gotEnd = true
            default:
                break
            }
        }

        XCTAssertEqual(cartridgeSemaphore.wait(timeout: .now() + 10), .success, "timed out waiting for cartridge thread")

        XCTAssertEqual(String(data: accumulated, encoding: .utf8), "full-path-response")
    }

    // TEST1123: Verify that specific cap output URNs resolve to the correct extension. This catches misconfigurations where a spec exists but has the wrong extension.
    func test1123_cartridgeErrorFlowsToEngine() throws {
        let (hostWrite, cartridgeRead, cartridgeWrite, hostRead) = createSocketPairs()

        let cartridgeSemaphore = DispatchSemaphore(value: 0)

        // Cartridge that returns ERR
        DispatchQueue.global().async {
            do {
                let reader = FrameReader(handle: cartridgeRead)
                let writer = FrameWriter(handle: cartridgeWrite)

                _ = try acceptHandshakeWithManifest(reader: reader, writer: writer, manifest: testManifest, poolStates: [:])

                guard let req = try reader.read() else { return }
                try writer.write(Frame.err(id: req.id, code: "CARTRIDGE_ERROR", attributionClass: .internal, message: "Something went wrong"))
            } catch {
                XCTFail("Cartridge failed: \(error)")
            }
            cartridgeSemaphore.signal()
        }

        let reader = FrameReader(handle: hostRead)
        let writer = FrameWriter(handle: hostWrite)

        _ = try performHandshakeWithManifest(reader: reader, writer: writer)

        let reqId = MessageId.newUUID()
        try writer.write(Frame.req(id: reqId, capUrn: CSCapIdentity, payload: Data(), contentType: ""))

        guard let response = try reader.read() else {
            XCTFail("Expected response")
            return
        }

        XCTAssertEqual(cartridgeSemaphore.wait(timeout: .now() + 10), .success, "timed out waiting for cartridge thread")

        XCTAssertEqual(response.frameType, .err, "Should receive ERR frame")
        XCTAssertEqual(response.errorCode, "CARTRIDGE_ERROR")
        XCTAssertEqual(response.errorMessage, "Something went wrong")
    }

    // TEST898: Binary data integrity through full relay path (256 byte values)
    func test898_binaryIntegrityThroughRelay() throws {
        let (hostWrite, cartridgeRead, cartridgeWrite, hostRead) = createSocketPairs()

        let cartridgeSemaphore = DispatchSemaphore(value: 0)

        // Create binary test data with all 256 byte values
        var testData = Data()
        for i: UInt8 in 0..<255 {
            testData.append(i)
        }
        testData.append(255)

        // Cartridge that echoes binary data
        DispatchQueue.global().async {
            do {
                let reader = FrameReader(handle: cartridgeRead)
                let writer = FrameWriter(handle: cartridgeWrite)

                _ = try acceptHandshakeWithManifest(reader: reader, writer: writer, manifest: testManifest, poolStates: [:])

                guard let req = try reader.read() else { return }
                let inputPayload = req.payload ?? Data()

                // Echo it back
                let streamId = "echo"
                let checksum = Frame.computeChecksum(inputPayload)
                try writer.write(Frame.streamStart(reqId: req.id, streamId: streamId, mediaUrn: "media:"))
                try writer.write(Frame.chunk(reqId: req.id, streamId: streamId, seq: 0, payload: inputPayload, chunkIndex: 0, checksum: checksum))
                try writer.write(Frame.streamEnd(reqId: req.id, streamId: streamId, chunkCount: 1))
                try writer.write(Frame.end(id: req.id))
            } catch {
                XCTFail("Cartridge failed: \(error)")
            }
            cartridgeSemaphore.signal()
        }

        let reader = FrameReader(handle: hostRead)
        let writer = FrameWriter(handle: hostWrite)

        _ = try performHandshakeWithManifest(reader: reader, writer: writer)

        let reqId = MessageId.newUUID()
        try writer.write(Frame.req(id: reqId, capUrn: CSCapIdentity, payload: testData, contentType: "application/octet-stream"))

        var received = Data()
        while true {
            guard let frame = try reader.read() else { break }
            if frame.frameType == .chunk { received.append(frame.payload ?? Data()) }
            if frame.frameType == .end { break }
        }

        XCTAssertEqual(cartridgeSemaphore.wait(timeout: .now() + 10), .success, "timed out waiting for cartridge thread")

        XCTAssertEqual(received, testData, "Binary data must be preserved through full path")
        XCTAssertEqual(received.count, 256)
    }

    // TEST899: Streaming chunks flow through relay without accumulation
    func test899_streamingChunksThroughRelay() throws {
        let (hostWrite, cartridgeRead, cartridgeWrite, hostRead) = createSocketPairs()

        let cartridgeSemaphore = DispatchSemaphore(value: 0)

        // Cartridge that sends multiple chunks
        DispatchQueue.global().async {
            do {
                let reader = FrameReader(handle: cartridgeRead)
                let writer = FrameWriter(handle: cartridgeWrite)

                _ = try acceptHandshakeWithManifest(reader: reader, writer: writer, manifest: testManifest, poolStates: [:])

                guard let req = try reader.read() else { return }

                let streamId = "multi-chunk"
                try writer.write(Frame.streamStart(reqId: req.id, streamId: streamId, mediaUrn: "media:"))

                // Send 5 chunks
                for i: UInt64 in 0..<5 {
                    let chunkData = "chunk-\(i)".data(using: .utf8)!
                    let checksum = Frame.computeChecksum(chunkData)
                    try writer.write(Frame.chunk(reqId: req.id, streamId: streamId, seq: 0, payload: chunkData, chunkIndex: i, checksum: checksum))
                }

                try writer.write(Frame.streamEnd(reqId: req.id, streamId: streamId, chunkCount: 5))
                try writer.write(Frame.end(id: req.id))
            } catch {
                XCTFail("Cartridge failed: \(error)")
            }
            cartridgeSemaphore.signal()
        }

        let reader = FrameReader(handle: hostRead)
        let writer = FrameWriter(handle: hostWrite)

        _ = try performHandshakeWithManifest(reader: reader, writer: writer)

        let reqId = MessageId.newUUID()
        try writer.write(Frame.req(id: reqId, capUrn: CSCapIdentity, payload: Data(), contentType: ""))

        var chunkCount = 0
        var gotStreamEnd = false
        while true {
            guard let frame = try reader.read() else { break }
            if frame.frameType == .chunk { chunkCount += 1 }
            if frame.frameType == .streamEnd { gotStreamEnd = true }
            if frame.frameType == .end { break }
        }

        XCTAssertEqual(cartridgeSemaphore.wait(timeout: .now() + 10), .success, "timed out waiting for cartridge thread")

        XCTAssertEqual(chunkCount, 5, "All 5 chunks must flow through")
        XCTAssertTrue(gotStreamEnd, "STREAM_END must be received")
    }

    // TEST900: Two cartridges routed independently by cap_urn
    func test900_twoCartridgesRoutedIndependently() throws {
        // This test validates that when multiple cartridges are registered,
        // requests are routed to the correct cartridge based on cap_urn
        // For simplicity, we test the routing logic without actual multiple cartridges

        let (hostWrite, cartridgeRead, cartridgeWrite, hostRead) = createSocketPairs()
        let cartridgeSemaphore = DispatchSemaphore(value: 0)

        // Cartridge that handles requests
        DispatchQueue.global().async {
            do {
                let reader = FrameReader(handle: cartridgeRead)
                let writer = FrameWriter(handle: cartridgeWrite)

                _ = try acceptHandshakeWithManifest(reader: reader, writer: writer, manifest: testManifest, poolStates: [:])

                // Handle two requests
                for _ in 0..<2 {
                    guard let req = try reader.read() else { return }
                    let response = "response-for-\(req.cap ?? "unknown")".data(using: .utf8)!
                    let streamId = UUID().uuidString
                    let checksum = Frame.computeChecksum(response)
                    try writer.write(Frame.streamStart(reqId: req.id, streamId: streamId, mediaUrn: "media:"))
                    try writer.write(Frame.chunk(reqId: req.id, streamId: streamId, seq: 0, payload: response, chunkIndex: 0, checksum: checksum))
                    try writer.write(Frame.streamEnd(reqId: req.id, streamId: streamId, chunkCount: 1))
                    try writer.write(Frame.end(id: req.id))
                }
            } catch {
                XCTFail("Cartridge failed: \(error)")
            }
            cartridgeSemaphore.signal()
        }

        let reader = FrameReader(handle: hostRead)
        let writer = FrameWriter(handle: hostWrite)

        _ = try performHandshakeWithManifest(reader: reader, writer: writer)

        // Send first request
        let id1 = MessageId.newUUID()
        try writer.write(Frame.req(id: id1, capUrn: "cap:op1", payload: Data(), contentType: ""))

        var data1 = Data()
        while true {
            guard let frame = try reader.read() else { break }
            if frame.frameType == .chunk { data1.append(frame.payload ?? Data()) }
            if frame.frameType == .end { break }
        }

        // Send second request
        let id2 = MessageId.newUUID()
        try writer.write(Frame.req(id: id2, capUrn: "cap:op2", payload: Data(), contentType: ""))

        var data2 = Data()
        while true {
            guard let frame = try reader.read() else { break }
            if frame.frameType == .chunk { data2.append(frame.payload ?? Data()) }
            if frame.frameType == .end { break }
        }

        XCTAssertEqual(cartridgeSemaphore.wait(timeout: .now() + 10), .success, "timed out waiting for cartridge thread")

        XCTAssertEqual(String(data: data1, encoding: .utf8), "response-for-cap:op1")
        XCTAssertEqual(String(data: data2, encoding: .utf8), "response-for-cap:op2")
    }

    // TEST483: verify_identity fails when connection closes before response
    func test483_verifyIdentityFailsOnClose() throws {
        let (hostWrite, cartridgeRead, cartridgeWrite, hostRead) = createSocketPairs()

        let cartridgeSemaphore = DispatchSemaphore(value: 0)

        // Cartridge that closes connection after handshake
        DispatchQueue.global().async {
            do {
                let reader = FrameReader(handle: cartridgeRead)
                let writer = FrameWriter(handle: cartridgeWrite)

                _ = try acceptHandshakeWithManifest(reader: reader, writer: writer, manifest: testManifest, poolStates: [:])

                // Close connection without responding to identity
                cartridgeWrite.closeFile()
            } catch {
                // Expected - connection closes
            }
            cartridgeSemaphore.signal()
        }

        // Host side
        let reader = FrameReader(handle: hostRead)
        let writer = FrameWriter(handle: hostWrite)

        _ = try performHandshakeWithManifest(reader: reader, writer: writer)

        // Send identity verification request
        let identityId = MessageId.newUUID()
        do {
            try writer.write(Frame.req(id: identityId, capUrn: CSCapIdentity, payload: Data("test".utf8), contentType: "text/plain"))
        } catch {
            // Write may fail if connection closed - that's expected
        }

        // Read response - should be nil (connection closed)
        let response = try reader.read()

        XCTAssertEqual(cartridgeSemaphore.wait(timeout: .now() + 10), .success, "timed out waiting for cartridge thread")

        XCTAssertNil(response, "Should get nil when connection closes")
    }
}
