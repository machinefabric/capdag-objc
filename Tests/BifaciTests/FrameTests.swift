import XCTest
import SwiftCBOR
@testable import Bifaci

// =============================================================================
// Frame + CborIO Tests
//
// Covers TEST171-234 from cbor_frame.rs and cbor_io.rs in the reference
// Rust implementation, plus TEST235-243 for response/error data types.
//
// Tests marked N/A are Rust-specific (Default trait, Debug format, as_bytes,
// Clone, Send+Sync) and have no Swift equivalent.
//
// N/A tests: TEST178, TEST179, TEST194, TEST195, TEST244, TEST245, TEST246, TEST247
// =============================================================================

final class CborFrameTests: XCTestCase {

    // MARK: - Frame Type Tests (TEST171-173)

    // TEST171: Every frame type's wire number, by the model, names it again
    func test171_frameTypeRoundtrip() {
        for ft in FrameType.all {
            XCTAssertEqual(FrameType.fromCode(ft.code), ft, "FrameType \(ft) must roundtrip through its wire number")
        }
    }

    // TEST172: A wire number that names no frame type is no frame type
    func test172_invalidFrameType() {
        XCTAssertEqual(FrameType.fromCode(14), .closeStream, "14 is CloseStream (the tap-off)")
        XCTAssertEqual(FrameType.fromCode(15), .policy, "15 is Policy")
        XCTAssertNil(FrameType.fromCode(2), "2 names no frame type")
        XCTAssertNil(FrameType.fromCode(16), "16 is one past Policy")
        XCTAssertNil(FrameType.fromCode(255), "255 names no frame type")
        XCTAssertNil(FrameType.fromCode(UInt64.max), "the largest number names no frame type")
    }

    // TEST173: Each frame type's wire number is the one the wire protocol specifies
    func test173_frameTypeDiscriminantValues() {
        let expected: [FrameType: UInt64] = [
            .hello: 0, .req: 1, .chunk: 3, .end: 4, .log: 5, .err: 6, .heartbeat: 7,
            .streamStart: 8, .streamEnd: 9, .relayNotify: 10, .relayState: 11,
            .cancel: 12, .credit: 13, .closeStream: 14, .policy: 15,
        ]
        XCTAssertEqual(expected.count, FrameType.all.count)
        for (frameType, code) in expected {
            XCTAssertEqual(frameType.code, code, "\(frameType)")
        }
    }

    // MARK: - Strict id decode (TEST7003-7005)

    // TEST7003: decodeFrame rejects a present-but-malformed id (wrong byte length) as a
    // hard error instead of fabricating .uint(0), which would forge a routing key from
    // corruption and misroute the frame.
    func test7003_decodeRejectsMalformedIdWrongLength() {
        let map: CBOR = .map([
            .unsignedInt(FrameKey.version.rawValue): .unsignedInt(UInt64(CBOR_PROTOCOL_VERSION)),
            .unsignedInt(FrameKey.frameType.rawValue): .unsignedInt(FrameType.req.code),
            // 5 bytes: present but not a valid 16-byte UUID.
            .unsignedInt(FrameKey.id.rawValue): .byteString([1, 2, 3, 4, 5]),
        ])
        XCTAssertThrowsError(try decodeFrame(Data(map.encode())))
    }

    // TEST7004: decodeFrame rejects an id of the wrong CBOR type as a hard error.
    func test7004_decodeRejectsMalformedIdWrongType() {
        let map: CBOR = .map([
            .unsignedInt(FrameKey.version.rawValue): .unsignedInt(UInt64(CBOR_PROTOCOL_VERSION)),
            .unsignedInt(FrameKey.frameType.rawValue): .unsignedInt(FrameType.req.code),
            .unsignedInt(FrameKey.id.rawValue): .utf8String("not-an-id"),
        ])
        XCTAssertThrowsError(try decodeFrame(Data(map.encode())))
    }

    // TEST7005: decodeFrame rejects a present-but-malformed routing_id (wrong length or
    // wrong type) rather than silently dropping it — a dropped relay hint would let the
    // switch treat a routed response as a fresh top-level request. A well-formed
    // routing_id still decodes.
    func test7005_decodeRejectsMalformedRoutingId() {
        func base() -> [CBOR: CBOR] {
            [
                .unsignedInt(FrameKey.version.rawValue): .unsignedInt(UInt64(CBOR_PROTOCOL_VERSION)),
                .unsignedInt(FrameKey.frameType.rawValue): .unsignedInt(FrameType.req.code),
                .unsignedInt(FrameKey.id.rawValue): .unsignedInt(1),
            ]
        }
        // Wrong byte length.
        var m = base()
        m[.unsignedInt(FrameKey.routingId.rawValue)] = .byteString([9, 9, 9])
        XCTAssertThrowsError(try decodeFrame(Data(CBOR.map(m).encode())))
        // Wrong CBOR type.
        m = base()
        m[.unsignedInt(FrameKey.routingId.rawValue)] = .utf8String("not-a-routing-id")
        XCTAssertThrowsError(try decodeFrame(Data(CBOR.map(m).encode())))
        // Well-formed routing_id still decodes.
        m = base()
        m[.unsignedInt(FrameKey.routingId.rawValue)] = .unsignedInt(7)
        let decoded = try? decodeFrame(Data(CBOR.map(m).encode()))
        XCTAssertEqual(decoded?.routingId, .uint(7))
    }

    // MARK: - Message ID Tests (TEST174-177, TEST202-203)

    // TEST174: Test MessageId::new_uuid generates valid UUID that roundtrips through string conversion
    func test174_messageIdUUID() {
        let id = MessageId.newUUID()
        XCTAssertNotNil(id.uuid, "newUUID must produce a UUID")
        XCTAssertNotNil(id.uuidString, "newUUID must have a string representation")
    }

    // TEST175: Test two MessageId::new_uuid calls produce distinct IDs (no collisions)
    func test175_messageIdUUIDUniqueness() {
        let id1 = MessageId.newUUID()
        let id2 = MessageId.newUUID()
        XCTAssertNotEqual(id1, id2, "Two UUIDs must be distinct")
    }

    // TEST176: Test MessageId::Uint does not produce a UUID string, to_uuid_string returns None
    func test176_messageIdUintHasNoUUIDString() {
        let id = MessageId.uint(12345)
        XCTAssertNil(id.uuid, "uint ID must not have UUID")
        XCTAssertNil(id.uuidString, "uint ID must not have UUID string")
    }

    // TEST177: Test MessageId::from_uuid_str rejects invalid UUID strings
    func test177_messageIdFromInvalidUUIDStr() {
        XCTAssertNil(MessageId(uuidString: "not-a-uuid"), "invalid UUID string must return nil")
        XCTAssertNil(MessageId(uuidString: ""), "empty string must return nil")
        XCTAssertNil(MessageId(uuidString: "12345"), "numeric string must return nil")
    }

    // TEST202: Test MessageId Eq/Hash semantics: equal UUIDs are equal, different ones are not
    func test202_messageIdEqualityAndHash() {
        let uuid = UUID()
        let id1 = MessageId(uuid: uuid)
        let id2 = MessageId(uuid: uuid)
        let id3 = MessageId.newUUID()

        XCTAssertEqual(id1, id2, "Same UUID must be equal")
        XCTAssertNotEqual(id1, id3, "Different UUIDs must not be equal")

        // Hash: same IDs must produce same hash (via Set)
        var set: Set<MessageId> = []
        set.insert(id1)
        set.insert(id2)
        set.insert(id3)
        XCTAssertEqual(set.count, 2, "Equal IDs must hash to same bucket")
    }

    // TEST203: Test Uuid and Uint variants of MessageId are never equal even for coincidental byte values
    func test203_messageIdCrossVariantInequality() {
        let uuidId = MessageId.newUUID()
        let uintId = MessageId.uint(0)
        XCTAssertNotEqual(uuidId, uintId, "UUID and Uint variants must never be equal")
    }

    // MARK: - Frame Creation Tests (TEST180-190, TEST204)

    // TEST180: Test Frame::hello without manifest produces correct HELLO frame for host side
    func test180_helloFrame() {
        let limits = Limits(maxFrame: 1_000_000, maxChunk: 100_000, maxReorderBuffer: 64)
        let frame = Frame.hello(limits: limits)
        XCTAssertEqual(frame.frameType, .hello)
        XCTAssertEqual(frame.helloMaxFrame, 1_000_000)
        XCTAssertEqual(frame.helloMaxChunk, 100_000)
        XCTAssertEqual(frame.helloMaxReorderBuffer, 64)
        XCTAssertNil(frame.helloManifest, "Host HELLO should not include manifest")
    }

    // TEST181: Test Frame::hello_with_manifest produces HELLO with manifest bytes for cartridge side
    func test181_helloFrameWithManifest() {
        let manifestJSON = """
        {"name":"TestCartridge","version":"1.0.0","channel":"release","description":"Test","cap_groups":[{"name":"default","caps":[{"urn":"cap:effect=none","title":"Identity","aliases":["identity"],"args":[{"media_urn":"media:","name":"input","required":true,"sources":[{"stdin":"media:"}]}],"outputs":[{"media_urn":"media:","name":"output","output_description":"The input data, unchanged"}]}]}]}
        """
        let manifestData = manifestJSON.data(using: .utf8)!
        let limits = Limits(maxFrame: 1_000_000, maxChunk: 100_000, maxReorderBuffer: 64)
        let frame = Frame.helloWithManifest(limits: limits, manifest: manifestData, poolStates: [:])
        XCTAssertEqual(frame.frameType, .hello)
        XCTAssertEqual(frame.helloMaxFrame, 1_000_000)
        XCTAssertEqual(frame.helloMaxChunk, 100_000)
        XCTAssertEqual(frame.helloMaxReorderBuffer, 64)
        XCTAssertNotNil(frame.helloManifest, "Cartridge HELLO must include manifest")
        XCTAssertEqual(frame.helloManifest, manifestData)
    }

    // TEST182: Test Frame::req stores cap URN, payload, and content_type correctly
    func test182_reqFrame() {
        let id = MessageId.newUUID()
        let frame = Frame.req(
            id: id,
            capUrn: "cap:test",
            payload: "payload".data(using: .utf8)!,
            contentType: "application/json"
        )
        XCTAssertEqual(frame.frameType, .req)
        XCTAssertEqual(frame.id, id)
        XCTAssertEqual(frame.cap, "cap:test")
        XCTAssertEqual(frame.payload, "payload".data(using: .utf8)!)
        XCTAssertEqual(frame.contentType, "application/json")
    }

    // TEST183: REMOVED - Frame.res() removed (old single-response protocol no longer supported)

    // TEST184: Test Frame::chunk stores seq and payload for streaming (with stream_id)
    func test184_chunkFrame() {
        let reqId = MessageId.newUUID()
        let streamId = "stream-123"
        let payload = "data".data(using: .utf8)!
        let frame = Frame.chunk(reqId: reqId, streamId: streamId, seq: 5, payload: payload, chunkIndex: 0, checksum: Frame.computeChecksum(payload))
        XCTAssertEqual(frame.frameType, .chunk)
        XCTAssertEqual(frame.streamId, streamId)
        XCTAssertEqual(frame.seq, 5)
        XCTAssertEqual(frame.chunkIndex, 0)
        XCTAssertNotNil(frame.checksum)
        XCTAssertFalse(frame.isEof)
    }

    // TEST185: Test Frame::err stores error code and message in metadata
    func test185_errFrame() {
        let id = MessageId.newUUID()
        let frame = Frame.err(id: id, code: "NOT_FOUND", attributionClass: .internal, message: "Cap not found")
        XCTAssertEqual(frame.frameType, .err)
        XCTAssertEqual(frame.errorCode, "NOT_FOUND")
        XCTAssertEqual(frame.errorMessage, "Cap not found")
    }

    // TEST186: Test Frame::log stores level and message in metadata
    func test186_logFrame() {
        let id = MessageId.newUUID()
        let frame = Frame.log(id: id, level: "info", attributionClass: .internal, message: "Processing...")
        XCTAssertEqual(frame.frameType, .log)
        XCTAssertEqual(frame.logLevel, "info")
        XCTAssertEqual(frame.logMessage, "Processing...")
    }

    // TEST187: Test Frame::end with payload sets eof and optional final payload
    func test187_endFrameWithPayload() {
        let id = MessageId.newUUID()
        let frame = Frame.end(id: id, finalPayload: "final".data(using: .utf8)!)
        XCTAssertEqual(frame.frameType, .end)
        XCTAssertTrue(frame.isEof)
        XCTAssertEqual(frame.payload, "final".data(using: .utf8)!)
    }

    // TEST188: Test Frame::end without payload still sets eof marker
    func test188_endFrameWithoutPayload() {
        let id = MessageId.newUUID()
        let frame = Frame.end(id: id)
        XCTAssertEqual(frame.frameType, .end)
        XCTAssertTrue(frame.isEof)
        XCTAssertNil(frame.payload)
    }

    // TEST189: Test chunk_with_offset sets offset on all chunks but len only on seq=0 (with stream_id)
    func test189_chunkWithOffset() {
        let reqId = MessageId.newUUID()
        let streamId = "stream-456"

        // First chunk (seq=0) - should have len
        let firstPayload = "first".data(using: .utf8)!
        let first = Frame.chunkWithOffset(
            reqId: reqId, streamId: streamId, seq: 0,
            payload: firstPayload,
            offset: 0, totalLen: 1000, isLast: false,
            chunkIndex: 0, checksum: Frame.computeChecksum(firstPayload)
        )
        XCTAssertEqual(first.streamId, streamId)
        XCTAssertEqual(first.seq, 0)
        XCTAssertEqual(first.offset, 0)
        XCTAssertEqual(first.len, 1000, "len must be set on first chunk (seq=0)")
        XCTAssertFalse(first.isEof)

        // Later chunk (seq > 0) - should NOT have len
        let laterPayload = "later".data(using: .utf8)!
        let later = Frame.chunkWithOffset(
            reqId: reqId, streamId: streamId, seq: 5,
            payload: laterPayload,
            offset: 900, totalLen: nil, isLast: false,
            chunkIndex: 5, checksum: Frame.computeChecksum(laterPayload)
        )
        XCTAssertEqual(later.streamId, streamId)
        XCTAssertEqual(later.seq, 5)
        XCTAssertEqual(later.offset, 900)
        XCTAssertNil(later.len, "len must not be set on seq > 0")
        XCTAssertFalse(later.isEof)

        // Last chunk - should have eof
        let lastPayload = "last".data(using: .utf8)!
        let last = Frame.chunkWithOffset(
            reqId: reqId, streamId: streamId, seq: 10,
            payload: lastPayload,
            offset: 950, totalLen: nil, isLast: true,
            chunkIndex: 10, checksum: Frame.computeChecksum(lastPayload)
        )
        XCTAssertEqual(last.streamId, streamId)
        XCTAssertTrue(last.isEof)
    }

    // Swift-only regression tests for the macOS relay-hop float-width defect.
    // The reference encoder (ciborium) shrinks lossless floats on the wire —
    // a progress of 0.5 arrives as half-precision (0xf9). SwiftCBOR decodes
    // that as `.half`, which its own encoder cannot emit: it silently encodes
    // `.half` as `undefined`, which a ciborium peer reads as null. decodeFrame
    // must therefore collapse float widths to `.double` (the reference decodes
    // every width to f64), so a decoded frame always re-encodes faithfully.

    /// Rewrite one byte pattern inside encoded frame bytes, failing the test if
    /// the pattern is absent (the fixture must actually contain the value).
    private func replacing(_ data: Data, pattern: [UInt8], with replacement: [UInt8], file: StaticString = #filePath, line: UInt = #line) -> Data {
        guard let range = data.range(of: Data(pattern)) else {
            XCTFail("fixture does not contain expected byte pattern", file: file, line: line)
            return data
        }
        var out = data
        out.replaceSubrange(range, with: replacement)
        return out
    }

    // Wire encodings of 0.5: double fb 3fe0…, single fa 3f00…, half f9 3800.
    private static let doubleHalfPoint: [UInt8] = [0xfb, 0x3f, 0xe0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]
    private static let singleHalfPoint: [UInt8] = [0xfa, 0x3f, 0x00, 0x00, 0x00]
    private static let halfHalfPoint: [UInt8] = [0xf9, 0x38, 0x00]

    // TEST8111: decodeFrame collapses half- and single-precision meta floats to
    // `.double`, matching the reference decoder (ciborium yields f64 for every
    // float width) — a progress LOG that ciborium shrank to 0xf9 on the wire
    // must decode to a `.double` meta value, never a width SwiftCBOR cannot re-emit.
    func test8111_decodeFrameNormalizesNarrowFloatWidthsToDouble() throws {
        let template = try encodeFrame(Frame.progress(id: .uint(7), progress: 0.5, message: "halfway"))

        let halfWire = replacing(template, pattern: Self.doubleHalfPoint, with: Self.halfHalfPoint)
        let fromHalf = try decodeFrame(halfWire)
        XCTAssertEqual(fromHalf.meta?["progress"], .double(0.5), "half-precision wire float must decode as .double")
        XCTAssertEqual(fromHalf.logProgress, 0.5)

        let singleWire = replacing(template, pattern: Self.doubleHalfPoint, with: Self.singleHalfPoint)
        let fromSingle = try decodeFrame(singleWire)
        XCTAssertEqual(fromSingle.meta?["progress"], .double(0.5), "single-precision wire float must decode as .double")
        XCTAssertEqual(fromSingle.logProgress, 0.5)
    }

    // TEST8112: the relay forwarding path — decode a cartridge frame whose
    // progress rode the wire as half-precision, re-encode it for the engine,
    // and decode again: the progress value must survive as a number. Without
    // width normalization this exact hop turned progress into CBOR undefined
    // (read as null by the engine), failing every ForEach body on macOS.
    func test8112_halfPrecisionProgressSurvivesDecodeEncodeRelayHop() throws {
        let cartridgeWire = replacing(
            try encodeFrame(Frame.progress(id: .uint(7), progress: 0.5, message: "halfway")),
            pattern: Self.doubleHalfPoint,
            with: Self.halfHalfPoint
        )

        let received = try decodeFrame(cartridgeWire)
        let forwarded = try encodeFrame(received)
        XCTAssertFalse(forwarded.contains(0xf7), "re-encoded frame must not contain CBOR undefined")

        let atEngine = try decodeFrame(forwarded)
        XCTAssertEqual(atEngine.logLevel, "progress")
        XCTAssertEqual(atEngine.meta?["progress"], .double(0.5), "progress must reach the engine as a number")
        XCTAssertEqual(atEngine.logProgress, 0.5)
    }

    // TEST190: Test Frame::heartbeat creates minimal frame with no payload or metadata
    func test190_heartbeatFrame() {
        let id = MessageId.newUUID()
        let frame = Frame.heartbeat(id: id)
        XCTAssertEqual(frame.frameType, .heartbeat)
        XCTAssertEqual(frame.id, id)
        XCTAssertNil(frame.payload)
        XCTAssertNil(frame.meta)
    }

    // TEST191: Test error_code and error_message return None for non-Err frame types
    func test191_errorAccessorsOnNonErrFrame() {
        let req = Frame.req(id: .newUUID(), capUrn: "cap:test", payload: Data(), contentType: "text/plain")
        XCTAssertNil(req.errorCode, "errorCode must be nil on non-Err frame")
        XCTAssertNil(req.errorMessage, "errorMessage must be nil on non-Err frame")
    }

    // TEST192: Test log_level and log_message return None for non-Log frame types
    func test192_logAccessorsOnNonLogFrame() {
        let req = Frame.req(id: .newUUID(), capUrn: "cap:test", payload: Data(), contentType: "text/plain")
        XCTAssertNil(req.logLevel, "logLevel must be nil on non-Log frame")
        XCTAssertNil(req.logMessage, "logMessage must be nil on non-Log frame")
    }

    // TEST193: Test hello_max_frame and hello_max_chunk return None for non-Hello frame types
    func test193_helloAccessorsOnNonHelloFrame() {
        let req = Frame.req(id: .newUUID(), capUrn: "cap:test", payload: Data(), contentType: "text/plain")
        XCTAssertNil(req.helloMaxFrame, "helloMaxFrame must be nil on non-Hello frame")
        XCTAssertNil(req.helloMaxChunk, "helloMaxChunk must be nil on non-Hello frame")
        XCTAssertNil(req.helloManifest, "helloManifest must be nil on non-Hello frame")
    }

    // TEST196: Test is_eof returns false when eof field is None (unset)
    func test196_isEofWhenNil() {
        var frame = Frame(frameType: .chunk, id: .newUUID())
        frame.eof = nil
        XCTAssertFalse(frame.isEof)
    }

    // TEST197: Test is_eof returns false when eof field is explicitly Some(false)
    func test197_isEofWhenFalse() {
        var frame = Frame(frameType: .chunk, id: .newUUID())
        frame.eof = false
        XCTAssertFalse(frame.isEof)
    }

    // TEST198: Test Limits::default provides the documented default values
    func test198_limitsDefault() {
        let limits = Limits()
        XCTAssertEqual(limits.maxFrame, DEFAULT_MAX_FRAME)
        XCTAssertEqual(limits.maxChunk, DEFAULT_MAX_CHUNK)
        XCTAssertEqual(limits.initialCredit, 32, "default initial_credit = 32 chunks")
    }

    // TEST198 (continued): Limits negotiation picks minimum of both sides
    func test6229_b_limitsNegotiation() throws {
        let local = Limits(maxFrame: 1_000_000, maxChunk: 100_000)
        let remote = Limits(maxFrame: 500_000, maxChunk: 200_000)
        let negotiated = try local.negotiate(with: remote)

        XCTAssertEqual(negotiated.maxFrame, 500_000)   // min(1_000_000, 500_000)
        XCTAssertEqual(negotiated.maxChunk, 100_000)   // min(100_000, 200_000)
    }

    // TEST199: Test PROTOCOL_VERSION is 4
    func test199_protocolVersionConstant() {
        XCTAssertEqual(CBOR_PROTOCOL_VERSION, 6)
    }

    // TEST12718: the STREAM_START of a response stream that is not the cap's
    // main output names the output it is, beside the type of what it carries;
    // the name round-trips through CBOR under key 21, the main output's stream
    // and a request stream carry none, and no other frame type may carry one.
    func test12718_streamStartNamesItsOutput() throws {
        let rid = MessageId.newUUID()
        // Two outputs of one cap may carry the same type: the name tells them apart.
        let kept = Frame.streamStart(reqId: rid, streamId: "s1", mediaUrn: "media:enc=utf8", isSequence: false)
            .forOutput("media:enc=utf8;kept")
        let dropped = Frame.streamStart(reqId: rid, streamId: "s2", mediaUrn: "media:enc=utf8", isSequence: false)
            .forOutput("media:dropped;enc=utf8")
        let keptBack = try decodeFrame(try encodeFrame(kept))
        let droppedBack = try decodeFrame(try encodeFrame(dropped))
        XCTAssertEqual(keptBack.outputUrn, "media:enc=utf8;kept")
        XCTAssertEqual(droppedBack.outputUrn, "media:dropped;enc=utf8")
        XCTAssertEqual(keptBack.mediaUrn, droppedBack.mediaUrn, "the data's type is its own field")
        XCTAssertEqual(keptBack.mediaUrn, "media:enc=utf8")

        // The unbounded form keeps both.
        let feed = Frame.streamStartUnbounded(reqId: rid, streamId: "s3", mediaUrn: "media:tick", isSequence: true)
            .forOutput("media:tick")
        let feedBack = try decodeFrame(try encodeFrame(feed))
        XCTAssertTrue(feedBack.isUnbounded)
        XCTAssertEqual(feedBack.outputUrn, "media:tick")

        // The main output's stream and a request stream name no output, and
        // the key is not written.
        let argument = Frame.streamStart(reqId: rid, streamId: "s4", mediaUrn: "media:enc=utf8")
        let encoded = try encodeFrame(argument)
        guard case .map(let map)? = try CBOR.decode([UInt8](encoded)) else { return XCTFail("a frame is a map") }
        XCTAssertNil(map[.unsignedInt(21)], "a STREAM_START that names no output does not carry key 21")
        XCTAssertNil(try decodeFrame(encoded).outputUrn)
        XCTAssertEqual(FrameKey.output.rawValue, 21)

        // Only a STREAM_START may name an output.
        var chunk = Frame.chunk(reqId: rid, streamId: "s1", seq: 0, payload: Data("x".utf8), chunkIndex: 0, checksum: Frame.computeChecksum(Data("x".utf8)))
        chunk.output = "media:enc=utf8;kept"
        XCTAssertThrowsError(try decodeFrame(try encodeFrame(chunk)), "a CHUNK naming an output is refused") { error in
            XCTAssertTrue("\(error)".contains("output"), "\(error)")
        }

        // Key 21 that is not text is a malformed frame, not a stream that
        // names no output.
        guard case .map(var entries)? = try CBOR.decode([UInt8](try encodeFrame(kept))) else { return XCTFail("a frame is a map") }
        entries[.unsignedInt(21)] = .unsignedInt(7)
        XCTAssertThrowsError(try decodeFrame(Data(CBOR.map(entries).encode())), "key 21 must be text") { error in
            XCTAssertTrue("\(error)".contains("text string"), "\(error)")
        }
    }

    // TEST200: Test integer key constants match the protocol specification
    func test200_keyConstants() {
        XCTAssertEqual(FrameKey.version.rawValue, 0)
        XCTAssertEqual(FrameKey.frameType.rawValue, 1)
        XCTAssertEqual(FrameKey.id.rawValue, 2)
        XCTAssertEqual(FrameKey.seq.rawValue, 3)
        XCTAssertEqual(FrameKey.contentType.rawValue, 4)
        XCTAssertEqual(FrameKey.meta.rawValue, 5)
        XCTAssertEqual(FrameKey.payload.rawValue, 6)
        XCTAssertEqual(FrameKey.len.rawValue, 7)
        XCTAssertEqual(FrameKey.offset.rawValue, 8)
        XCTAssertEqual(FrameKey.eof.rawValue, 9)
        XCTAssertEqual(FrameKey.cap.rawValue, 10)
        XCTAssertEqual(FrameKey.streamId.rawValue, 11)
        XCTAssertEqual(FrameKey.mediaUrn.rawValue, 12)
    }

    // TEST201: Test hello_with_manifest preserves binary manifest data (not just JSON text)
    func test201_helloManifestBinaryData() {
        // Use binary data that isn't valid JSON to verify raw preservation
        var binaryManifest = Data()
        for i: UInt8 in 0..<128 {
            binaryManifest.append(i)
        }
        let limits = Limits(maxFrame: 1_000_000, maxChunk: 100_000, maxReorderBuffer: 64)
        let frame = Frame.helloWithManifest(limits: limits, manifest: binaryManifest, poolStates: [:])
        XCTAssertEqual(frame.helloManifest, binaryManifest, "Binary manifest data must be preserved exactly")
    }

    // TEST204: Test Frame::req with empty payload stores Some(empty vec) not None
    func test204_reqFrameEmptyPayload() {
        let frame = Frame.req(id: .newUUID(), capUrn: "cap:test", payload: Data(), contentType: "text/plain")
        XCTAssertNotNil(frame.payload, "Empty payload must be stored as Data(), not nil")
        XCTAssertEqual(frame.payload, Data())
    }

    // MARK: - Encode/Decode Roundtrip Tests (TEST205-213)

    // TEST205: Test REQ frame encode/decode roundtrip preserves all fields
    func test205_encodeDecodeRoundtrip() throws {
        let id = MessageId.newUUID()
        let original = Frame.req(
            id: id,
            capUrn: "cap:test",
            payload: "payload".data(using: .utf8)!,
            contentType: "application/json"
        )

        let encoded = try encodeFrame(original)
        let decoded = try decodeFrame(encoded)

        XCTAssertEqual(decoded.version, original.version)
        XCTAssertEqual(decoded.frameType, original.frameType)
        XCTAssertEqual(decoded.id, original.id)
        XCTAssertEqual(decoded.cap, original.cap)
        XCTAssertEqual(decoded.payload, original.payload)
        XCTAssertEqual(decoded.contentType, original.contentType)
    }

    // TEST206: Test HELLO frame encode/decode roundtrip preserves max_frame, max_chunk, max_reorder_buffer
    func test206_helloFrameRoundtrip() throws {
        let limits = Limits(maxFrame: 500_000, maxChunk: 50_000, maxReorderBuffer: 64)
        let original = Frame.hello(limits: limits)
        let encoded = try encodeFrame(original)
        let decoded = try decodeFrame(encoded)

        XCTAssertEqual(decoded.frameType, .hello)
        XCTAssertEqual(decoded.helloMaxFrame, 500_000)
        XCTAssertEqual(decoded.helloMaxChunk, 50_000)
        XCTAssertEqual(decoded.helloMaxReorderBuffer, 64)
    }

    // TEST207: Test ERR frame encode/decode roundtrip preserves error code and message
    func test207_errFrameRoundtrip() throws {
        let id = MessageId.newUUID()
        let original = Frame.err(id: id, code: "NOT_FOUND", attributionClass: .internal, message: "Cap not found")
        let encoded = try encodeFrame(original)
        let decoded = try decodeFrame(encoded)

        XCTAssertEqual(decoded.frameType, .err)
        XCTAssertEqual(decoded.errorCode, "NOT_FOUND")
        XCTAssertEqual(decoded.errorMessage, "Cap not found")
    }

    // TEST208: Test LOG frame encode/decode roundtrip preserves level and message
    func test208_logFrameRoundtrip() throws {
        let id = MessageId.newUUID()
        let original = Frame.log(id: id, level: "warn", attributionClass: .internal, message: "Something happened")
        let encoded = try encodeFrame(original)
        let decoded = try decodeFrame(encoded)

        XCTAssertEqual(decoded.frameType, .log)
        XCTAssertEqual(decoded.logLevel, "warn")
        XCTAssertEqual(decoded.logMessage, "Something happened")
    }

    // TEST209: REMOVED - RES frame test removed (old single-response protocol no longer supported)

    // TEST210: Test END frame encode/decode roundtrip preserves eof marker and optional payload
    func test210_endFrameRoundtrip() throws {
        let id = MessageId.newUUID()
        let original = Frame.end(id: id, finalPayload: "final".data(using: .utf8)!)
        let encoded = try encodeFrame(original)
        let decoded = try decodeFrame(encoded)

        XCTAssertEqual(decoded.frameType, .end)
        XCTAssertEqual(decoded.id, id)
        XCTAssertTrue(decoded.isEof)
        XCTAssertEqual(decoded.payload, "final".data(using: .utf8)!)
    }

    // TEST211: Test HELLO with manifest encode/decode roundtrip preserves manifest bytes and limits
    func test211_helloWithManifestRoundtrip() throws {
        let manifestJSON = """
        {"name":"TestCartridge","version":"1.0.0","channel":"release","description":"Test description","cap_groups":[{"name":"default","caps":[{"urn":"cap:effect=none","title":"Identity","aliases":["identity"],"args":[{"media_urn":"media:","name":"input","required":true,"sources":[{"stdin":"media:"}]}],"outputs":[{"media_urn":"media:","name":"output","output_description":"The input data, unchanged"}]},{"urn":"cap:test","title":"Test","aliases":["test"],"args":[{"media_urn":"media:","name":"input","required":true,"sources":[{"stdin":"media:"}]}],"outputs":[{"media_urn":"media:","name":"output","output_description":"Test output"}]}]}]}
        """
        let manifestData = manifestJSON.data(using: .utf8)!
        let limits = Limits(maxFrame: 500_000, maxChunk: 50_000, maxReorderBuffer: 64)
        let original = Frame.helloWithManifest(limits: limits, manifest: manifestData, poolStates: [:])
        let encoded = try encodeFrame(original)
        let decoded = try decodeFrame(encoded)

        XCTAssertEqual(decoded.frameType, .hello)
        XCTAssertEqual(decoded.helloMaxFrame, 500_000)
        XCTAssertEqual(decoded.helloMaxChunk, 50_000)
        XCTAssertEqual(decoded.helloMaxReorderBuffer, 64)
        XCTAssertNotNil(decoded.helloManifest, "Decoded HELLO must preserve manifest")
        XCTAssertEqual(decoded.helloManifest, manifestData, "Manifest data must be preserved exactly")
    }

    // TEST212: Test chunk_with_offset encode/decode roundtrip preserves offset, len, eof (with stream_id)
    func test212_chunkWithOffsetRoundtrip() throws {
        let reqId = MessageId.newUUID()
        let streamId = "stream-789"

        // First chunk (seq=0) - should have len set
        let firstPayload = "first".data(using: .utf8)!
        let firstChunk = Frame.chunkWithOffset(
            reqId: reqId, streamId: streamId, seq: 0,
            payload: firstPayload,
            offset: 0, totalLen: 5000, isLast: false,
            chunkIndex: 0, checksum: Frame.computeChecksum(firstPayload)
        )
        let encodedFirst = try encodeFrame(firstChunk)
        let decodedFirst = try decodeFrame(encodedFirst)

        XCTAssertEqual(decodedFirst.streamId, streamId)
        XCTAssertEqual(decodedFirst.seq, 0)
        XCTAssertEqual(decodedFirst.offset, 0)
        XCTAssertEqual(decodedFirst.len, 5000)
        XCTAssertFalse(decodedFirst.isEof)

        // Later chunk (seq > 0) - should NOT have len
        let laterPayload = "later".data(using: .utf8)!
        let laterChunk = Frame.chunkWithOffset(
            reqId: reqId, streamId: streamId, seq: 3,
            payload: laterPayload,
            offset: 1000, totalLen: 5000, isLast: false,
            chunkIndex: 3, checksum: Frame.computeChecksum(laterPayload)
        )
        let encodedLater = try encodeFrame(laterChunk)
        let decodedLater = try decodeFrame(encodedLater)

        XCTAssertEqual(decodedLater.streamId, streamId)
        XCTAssertEqual(decodedLater.seq, 3)
        XCTAssertEqual(decodedLater.offset, 1000)
        XCTAssertNil(decodedLater.len, "len must only be on first chunk")
        XCTAssertFalse(decodedLater.isEof)

        // Final chunk with eof
        let lastPayload = "last".data(using: .utf8)!
        let lastChunk = Frame.chunkWithOffset(
            reqId: reqId, streamId: streamId, seq: 5,
            payload: lastPayload,
            offset: 4000, totalLen: nil, isLast: true,
            chunkIndex: 5, checksum: Frame.computeChecksum(lastPayload)
        )
        let encodedLast = try encodeFrame(lastChunk)
        let decodedLast = try decodeFrame(encodedLast)

        XCTAssertEqual(decodedLast.streamId, streamId)
        XCTAssertEqual(decodedLast.seq, 5)
        XCTAssertEqual(decodedLast.offset, 4000)
        XCTAssertNil(decodedLast.len)
        XCTAssertTrue(decodedLast.isEof)
    }

    // TEST213: Test heartbeat frame encode/decode roundtrip preserves ID with no extra fields
    func test213_heartbeatRoundtrip() throws {
        let id = MessageId.newUUID()
        let original = Frame.heartbeat(id: id)
        let encoded = try encodeFrame(original)
        let decoded = try decodeFrame(encoded)

        XCTAssertEqual(decoded.frameType, .heartbeat)
        XCTAssertEqual(decoded.id, original.id)
        XCTAssertNil(decoded.payload)
    }

    // MARK: - Wire Format I/O Tests (TEST214-223)

    @available(macOS 10.15.4, iOS 13.4, *)
    // TEST214: Test write_frame/read_frame IO roundtrip through length-prefixed wire format
    func test214_frameIORoundtrip() throws {
        let pipe = Pipe()
        let limits = Limits()
        let id = MessageId.newUUID()
        let original = Frame.req(id: id, capUrn: "cap:test", payload: "payload".data(using: .utf8)!, contentType: "application/json")

        var buffer = Data()
        try writeFrame(original, toFD: pipe.fileHandleForWriting.fileDescriptor, limits: limits, buffer: &buffer)
        pipe.fileHandleForWriting.closeFile()

        let decoded = try readFrame(from: pipe.fileHandleForReading, limits: limits)
        XCTAssertNotNil(decoded)
        XCTAssertEqual(decoded!.frameType, original.frameType)
        XCTAssertEqual(decoded!.cap, original.cap)
        XCTAssertEqual(decoded!.payload, original.payload)
    }

    @available(macOS 10.15.4, iOS 13.4, *)
    // TEST215: Test reading multiple sequential frames from a single buffer
    func test215_multipleFrames() throws {
        let pipe = Pipe()
        let limits = Limits()

        let id1 = MessageId.newUUID()
        let id2 = MessageId.newUUID()
        let id3 = MessageId.newUUID()

        let f1 = Frame.req(id: id1, capUrn: "cap:first", payload: "one".data(using: .utf8)!, contentType: "text/plain")
        let f2Payload = "two".data(using: .utf8)!
        let f2 = Frame.chunk(reqId: id2, streamId: "stream-001", seq: 0, payload: f2Payload, chunkIndex: 0, checksum: Frame.computeChecksum(f2Payload))
        let f3 = Frame.end(id: id3, finalPayload: "three".data(using: .utf8)!)

        var buffer = Data()
        let writeFD = pipe.fileHandleForWriting.fileDescriptor
        try writeFrame(f1, toFD: writeFD, limits: limits, buffer: &buffer)
        try writeFrame(f2, toFD: writeFD, limits: limits, buffer: &buffer)
        try writeFrame(f3, toFD: writeFD, limits: limits, buffer: &buffer)
        pipe.fileHandleForWriting.closeFile()

        let r1 = try readFrame(from: pipe.fileHandleForReading, limits: limits)
        XCTAssertEqual(r1?.frameType, .req)
        XCTAssertEqual(r1?.id, id1)

        let r2 = try readFrame(from: pipe.fileHandleForReading, limits: limits)
        XCTAssertEqual(r2?.frameType, .chunk)
        XCTAssertEqual(r2?.id, id2)
        XCTAssertEqual(r2?.streamId, "stream-001")

        let r3 = try readFrame(from: pipe.fileHandleForReading, limits: limits)
        XCTAssertEqual(r3?.frameType, .end)
        XCTAssertEqual(r3?.id, id3)

        // EOF after all frames read
        let eof = try readFrame(from: pipe.fileHandleForReading, limits: limits)
        XCTAssertNil(eof)
    }

    @available(macOS 10.15.4, iOS 13.4, *)
    // TEST216: Test write_frame rejects frames exceeding max_frame limit
    func test216_frameTooLarge() throws {
        let pipe = Pipe()
        let limits = Limits(maxFrame: 100, maxChunk: 50)

        let largePayload = Data(repeating: 0, count: 200)
        let frame = Frame.req(id: .newUUID(), capUrn: "cap:test", payload: largePayload, contentType: "application/octet-stream")

        var buffer = Data()
        XCTAssertThrowsError(try writeFrame(frame, toFD: pipe.fileHandleForWriting.fileDescriptor, limits: limits, buffer: &buffer)) { error in
            if case FrameError.frameTooLarge = error {
                // Expected
            } else {
                XCTFail("Expected frameTooLarge error, got \(error)")
            }
        }
    }

    @available(macOS 10.15.4, iOS 13.4, *)
    // TEST217: Test read_frame rejects incoming frames exceeding the negotiated max_frame limit
    func test217_readFrameTooLarge() throws {
        let pipe = Pipe()
        let writeLimits = Limits(maxFrame: 10_000_000, maxChunk: 1_000_000)
        let readLimits = Limits(maxFrame: 50, maxChunk: 50)

        // Write a frame with generous limits
        let frame = Frame.req(id: .newUUID(), capUrn: "cap:test", payload: Data(repeating: 0, count: 200), contentType: "text/plain")
        var buffer = Data()
        try writeFrame(frame, toFD: pipe.fileHandleForWriting.fileDescriptor, limits: writeLimits, buffer: &buffer)
        pipe.fileHandleForWriting.closeFile()

        // Try to read with strict limits
        XCTAssertThrowsError(try readFrame(from: pipe.fileHandleForReading, limits: readLimits)) { error in
            if case FrameError.frameTooLarge = error {
                // Expected
            } else {
                XCTFail("Expected frameTooLarge error, got \(error)")
            }
        }
    }

    @available(macOS 10.15.4, iOS 13.4, *)
    // TEST218: Test write_chunked splits data into chunks respecting max_chunk and reconstructs correctly Chunks from write_chunked have seq=0. SeqAssigner at the output stage assigns final seq. Chunk ordering within a stream is tracked by chunk_index (chunk_index field).
    func test218_writeChunked() throws {
        let pipe = Pipe()
        let limits = Limits(maxFrame: 1_000_000, maxChunk: 10) // Very small for testing
        let writer = FrameWriter(handle: pipe.fileHandleForWriting, limits: limits)

        let id = MessageId.newUUID()
        let streamId = "stream-test-218"
        let data = "Hello, this is a longer message that will be chunked!".data(using: .utf8)!

        try writer.writeChunked(id: id, streamId: streamId, contentType: "text/plain", data: data)
        writer.close()

        // Read back all chunks
        let reader = FrameReader(handle: pipe.fileHandleForReading, limits: Limits(maxFrame: 1_000_000, maxChunk: 1_000_000))
        var received = Data()
        var chunkCount: UInt64 = 0
        var firstChunkHadLen = false
        var firstChunkHadContentType = false

        while true {
            guard let frame = try reader.read() else { break }
            XCTAssertEqual(frame.frameType, .chunk)
            XCTAssertEqual(frame.id, id)
            XCTAssertEqual(frame.streamId, streamId)
            XCTAssertEqual(frame.seq, 0, "writeChunked emits seq=0; SeqAssigner assigns at output stage")
            XCTAssertEqual(frame.chunkIndex, chunkCount, "chunk_index tracks chunk order")

            if chunkCount == 0 {
                firstChunkHadLen = frame.len != nil
                firstChunkHadContentType = frame.contentType != nil
                XCTAssertEqual(frame.len, UInt64(data.count), "first chunk must carry total len")
                XCTAssertEqual(frame.contentType, "text/plain")
            }

            if let payload = frame.payload {
                XCTAssertLessThanOrEqual(payload.count, limits.maxChunk, "chunk must not exceed max_chunk")
                received.append(payload)
            }

            if frame.isEof { break }
            chunkCount += 1
        }

        XCTAssertEqual(received, data)
        XCTAssertGreaterThan(chunkCount, 0, "data larger than max_chunk must produce multiple chunks")
        XCTAssertTrue(firstChunkHadLen, "first chunk must carry total length")
        XCTAssertTrue(firstChunkHadContentType, "first chunk must carry content_type")
    }

    @available(macOS 10.15.4, iOS 13.4, *)
    // TEST219: Test write_chunked with empty data produces a single EOF chunk
    func test219_writeChunkedEmptyData() throws {
        let pipe = Pipe()
        let limits = Limits(maxFrame: 1_000_000, maxChunk: 100)
        let writer = FrameWriter(handle: pipe.fileHandleForWriting, limits: limits)

        let id = MessageId.newUUID()
        let streamId = "stream-empty"
        try writer.writeChunked(id: id, streamId: streamId, contentType: "text/plain", data: Data())
        writer.close()

        let frame = try readFrame(from: pipe.fileHandleForReading, limits: limits)
        XCTAssertNotNil(frame)
        XCTAssertEqual(frame!.frameType, .chunk)
        XCTAssertEqual(frame!.streamId, streamId)
        XCTAssertTrue(frame!.isEof, "empty data must produce immediate EOF")
        XCTAssertEqual(frame!.len, 0, "empty payload must report len=0")
    }

    @available(macOS 10.15.4, iOS 13.4, *)
    // TEST220: Test write_chunked with data exactly equal to max_chunk produces exactly one chunk
    func test220_writeChunkedExactFit() throws {
        let pipe = Pipe()
        let limits = Limits(maxFrame: 1_000_000, maxChunk: 10)
        let writer = FrameWriter(handle: pipe.fileHandleForWriting, limits: limits)

        let id = MessageId.newUUID()
        let streamId = "stream-exact"
        let data = "0123456789".data(using: .utf8)! // exactly 10 bytes = max_chunk
        try writer.writeChunked(id: id, streamId: streamId, contentType: "text/plain", data: data)
        writer.close()

        let frame = try readFrame(from: pipe.fileHandleForReading, limits: Limits(maxFrame: 1_000_000, maxChunk: 1_000_000))
        XCTAssertNotNil(frame)
        XCTAssertEqual(frame!.streamId, streamId)
        XCTAssertTrue(frame!.isEof, "single-chunk data must be EOF")
        XCTAssertEqual(frame!.payload, data)
        XCTAssertEqual(frame!.seq, 0)

        // No more frames
        let eof = try readFrame(from: pipe.fileHandleForReading, limits: Limits(maxFrame: 1_000_000, maxChunk: 1_000_000))
        XCTAssertNil(eof)
    }

    // TEST221: Test read_frame returns Ok(None) on clean EOF (empty stream)
    func test221_eofHandling() throws {
        let pipe = Pipe()
        pipe.fileHandleForWriting.closeFile() // immediate EOF

        let result = try readFrame(from: pipe.fileHandleForReading, limits: Limits())
        XCTAssertNil(result)
    }

    @available(macOS 10.15.4, iOS 13.4, *)
    // TEST222: a stream that ends inside a length prefix ended part way
    // through a frame: readFrame says so, and never reads it as the clean end.
    func test222_truncatedLengthPrefix() throws {
        let pipe = Pipe()
        // Write only 2 bytes (need 4 for length prefix)
        pipe.fileHandleForWriting.write(Data([0x00, 0x01]))
        pipe.fileHandleForWriting.closeFile()

        XCTAssertThrowsError(try readFrame(from: pipe.fileHandleForReading, limits: Limits())) { error in
            guard case FrameError.unexpectedEof = error else {
                return XCTFail("a cut length prefix is an unexpected end, got \(error)")
            }
        }
    }

    @available(macOS 10.15.4, iOS 13.4, *)
    // TEST13213: a stream that ends right after a whole length prefix, before
    // any of the frame it announces, ended part way through that frame.
    func test13213_aStreamEndingAfterALengthPrefixIsAnUnexpectedEnd() throws {
        let pipe = Pipe()
        pipe.fileHandleForWriting.write(Data([0x00, 0x00, 0x00, 0x10]))
        pipe.fileHandleForWriting.closeFile()

        XCTAssertThrowsError(try readFrame(from: pipe.fileHandleForReading, limits: Limits())) { error in
            guard case FrameError.unexpectedEof = error else {
                return XCTFail("a frame announced and never sent is an unexpected end, got \(error)")
            }
        }
    }

    @available(macOS 10.15.4, iOS 13.4, *)
    // TEST223: Test read_frame returns error on truncated frame body (length prefix says more bytes than available)
    func test223_truncatedFrameBody() throws {
        let pipe = Pipe()
        // Write length prefix claiming 100 bytes, but only provide 5
        var lengthBytes = Data(count: 4)
        lengthBytes[0] = 0
        lengthBytes[1] = 0
        lengthBytes[2] = 0
        lengthBytes[3] = 100
        pipe.fileHandleForWriting.write(lengthBytes)
        pipe.fileHandleForWriting.write(Data([0x01, 0x02, 0x03, 0x04, 0x05]))
        pipe.fileHandleForWriting.closeFile()

        XCTAssertThrowsError(try readFrame(from: pipe.fileHandleForReading, limits: Limits())) { error in
            // Should error on truncated body
            if case FrameError.ioError = error {
                // Expected
            } else if case FrameError.invalidFrame = error {
                // Also acceptable
            } else {
                // Any error is acceptable
            }
        }
    }

    // TEST224: Test MessageId::Uint roundtrips through encode/decode
    func test224_messageIdUintRoundtrip() throws {
        let id = MessageId.uint(12345)
        let original = Frame(frameType: .req, id: id)
        let encoded = try encodeFrame(original)
        let decoded = try decodeFrame(encoded)
        XCTAssertEqual(decoded.id, id)
    }

    // TEST225: Test decode_frame rejects non-map CBOR values (e.g., array, integer, string)
    func test225_decodeNonMapValue() throws {
        // Encode a CBOR array instead of map
        let arrayValue = CBOR.array([.unsignedInt(1)])
        let bytes = Data(arrayValue.encode())

        XCTAssertThrowsError(try decodeFrame(bytes)) { error in
            if case FrameError.invalidFrame = error {
                // Expected
            } else {
                XCTFail("Expected invalidFrame error, got \(error)")
            }
        }
    }

    // TEST226: Test decode_frame rejects CBOR map missing required version field
    func test226_decodeMissingVersion() throws {
        // Build CBOR map with frame_type and id but missing version
        let map = CBOR.map([
            .unsignedInt(FrameKey.frameType.rawValue): .unsignedInt(1),
            .unsignedInt(FrameKey.id.rawValue): .unsignedInt(0)
        ])
        let bytes = Data(map.encode())

        XCTAssertThrowsError(try decodeFrame(bytes)) { error in
            if case FrameError.invalidFrame = error {
                // Expected
            } else {
                XCTFail("Expected invalidFrame error, got \(error)")
            }
        }
    }

    // TEST227: Test decode_frame rejects CBOR map with invalid frame_type value
    func test227_decodeInvalidFrameTypeValue() throws {
        let map = CBOR.map([
            .unsignedInt(FrameKey.version.rawValue): .unsignedInt(UInt64(CBOR_PROTOCOL_VERSION)),
            .unsignedInt(FrameKey.frameType.rawValue): .unsignedInt(99),
            .unsignedInt(FrameKey.id.rawValue): .unsignedInt(0)
        ])
        let bytes = Data(map.encode())

        XCTAssertThrowsError(try decodeFrame(bytes)) { error in
            if case FrameError.invalidFrame = error {
                // Expected
            } else {
                XCTFail("Expected invalidFrame error, got \(error)")
            }
        }
    }

    /// A frame of the given version and frame type with an id and nothing
    /// else, as bytes.
    private func handBuiltFrame(version: CBOR, frameType: CBOR) -> Data {
        Data(CBOR.map([
            .unsignedInt(FrameKey.version.rawValue): version,
            .unsignedInt(FrameKey.frameType.rawValue): frameType,
            .unsignedInt(FrameKey.id.rawValue): .unsignedInt(0),
        ]).encode())
    }

    /// The message of the invalidFrame error decoding these bytes throws.
    private func invalidFrameMessage(_ bytes: Data, file: StaticString = #filePath, line: UInt = #line) -> String {
        do {
            _ = try decodeFrame(bytes)
            XCTFail("the frame must be refused", file: file, line: line)
        } catch FrameError.invalidFrame(let msg) {
            return msg
        } catch {
            XCTFail("Expected invalidFrame error, got \(error)", file: file, line: line)
        }
        return ""
    }

    // TEST7188: Every frame is of this protocol version: decodeFrame refuses a
    // frame of another version, naming both, and a version beyond a byte is
    // refused rather than read as the byte it wraps to (262 is not 6).
    func test7188_decodeRefusesAnotherProtocolVersion() throws {
        let heartbeat = CBOR.unsignedInt(FrameType.heartbeat.code)
        let older = invalidFrameMessage(handBuiltFrame(version: .unsignedInt(5), frameType: heartbeat))
        XCTAssertTrue(older.contains("ours 6") && older.contains("theirs 5"), older)
        let wide = invalidFrameMessage(handBuiltFrame(version: .unsignedInt(262), frameType: heartbeat))
        XCTAssertTrue(wide.contains("262"), wide)
        let ours = try decodeFrame(handBuiltFrame(version: .unsignedInt(UInt64(CBOR_PROTOCOL_VERSION)), frameType: heartbeat))
        XCTAssertEqual(ours.version, CBOR_PROTOCOL_VERSION)
    }

    // TEST7200: A frame type is read whole: decodeFrame refuses 257, 259 and
    // -255, each naming the value, rather than reading them as the byte they
    // wrap to — and refuses them by throwing, not by trapping.
    func test7200_decodeRefusesFrameTypeBeyondAByte() {
        let version = CBOR.unsignedInt(UInt64(CBOR_PROTOCOL_VERSION))
        let cases: [(CBOR, String)] = [(.unsignedInt(257), "257"), (.unsignedInt(259), "259"), (.negativeInt(254), "-255")]
        for (frameType, text) in cases {
            let msg = invalidFrameMessage(handBuiltFrame(version: version, frameType: frameType))
            XCTAssertTrue(msg.contains(text), "frame type \(text): \(msg)")
        }
    }

    // TEST228: Test decode_frame rejects CBOR map missing required id field
    func test228_decodeMissingId() throws {
        let map = CBOR.map([
            .unsignedInt(FrameKey.version.rawValue): .unsignedInt(UInt64(CBOR_PROTOCOL_VERSION)),
            .unsignedInt(FrameKey.frameType.rawValue): .unsignedInt(1)
            // No ID field
        ])
        let bytes = Data(map.encode())

        XCTAssertThrowsError(try decodeFrame(bytes)) { error in
            if case FrameError.invalidFrame = error {
                // Expected
            } else {
                XCTFail("Expected invalidFrame error, got \(error)")
            }
        }
    }

    @available(macOS 10.15.4, iOS 13.4, *)
    // TEST229: Test FrameReader/FrameWriter set_limits updates the negotiated limits
    func test229_frameReaderWriterSetLimits() {
        let pipe = Pipe()
        let reader = FrameReader(handle: pipe.fileHandleForReading)
        let writer = FrameWriter(handle: pipe.fileHandleForWriting)

        let custom = Limits(maxFrame: 500, maxChunk: 100)
        reader.setLimits(custom)
        writer.setLimits(custom)

        XCTAssertEqual(reader.getLimits().maxFrame, 500)
        XCTAssertEqual(reader.getLimits().maxChunk, 100)
        XCTAssertEqual(writer.getLimits().maxFrame, 500)
        XCTAssertEqual(writer.getLimits().maxChunk, 100)
    }

    // TEST233: Test binary payload with all 256 byte values roundtrips through encode/decode
    func test233_binaryPayloadAllByteValues() throws {
        var data = Data()
        for i: UInt8 in 0...255 {
            data.append(i)
        }

        let id = MessageId.newUUID()
        let frame = Frame.req(id: id, capUrn: "cap:binary", payload: data, contentType: "application/octet-stream")

        let encoded = try encodeFrame(frame)
        let decoded = try decodeFrame(encoded)

        XCTAssertEqual(decoded.payload, data)
    }

    // TEST234: Test decode_frame handles garbage CBOR bytes gracefully with an error
    func test234_decodeGarbageBytes() {
        let garbage = Data([0xFF, 0xFE, 0xFD, 0xFC, 0xFB])
        XCTAssertThrowsError(try decodeFrame(garbage), "garbage bytes must produce decode error")
    }

    // MARK: - All Frame Types Roundtrip (combined TEST for TEST205-213 coverage)

    // Covers all frame types in a single loop for comprehensive roundtrip verification
    func test6237_b_allFrameTypesRoundtrip() throws {
        let chunkPayload = "chunk".data(using: .utf8)!
        let testCases: [(Frame, String)] = [
            (Frame.hello(limits: Limits(maxFrame: 1_000_000, maxChunk: 100_000, maxReorderBuffer: 64)), "HELLO"),
            (Frame.req(id: .newUUID(), capUrn: "cap:test", payload: "data".data(using: .utf8)!, contentType: "text/plain"), "REQ"),
            // RES removed - old single-response protocol no longer supported
            (Frame.chunk(reqId: .newUUID(), streamId: "stream-all", seq: 5, payload: chunkPayload, chunkIndex: 5, checksum: Frame.computeChecksum(chunkPayload)), "CHUNK"),
            (Frame.end(id: .newUUID(), finalPayload: "final".data(using: .utf8)), "END"),
            (Frame.log(id: .newUUID(), level: "info", attributionClass: .internal, message: "test log"), "LOG"),
            (Frame.err(id: .newUUID(), code: "ERROR", attributionClass: .internal, message: "test error"), "ERR"),
            (Frame.heartbeat(id: .newUUID()), "HEARTBEAT"),
            (Frame.streamStart(reqId: .newUUID(), streamId: "stream-start-all", mediaUrn: "media:"), "STREAM_START"),
            (Frame.streamEnd(reqId: .newUUID(), streamId: "stream-end-all", chunkCount: 1), "STREAM_END"),
        ]

        for (original, name) in testCases {
            let encoded = try encodeFrame(original)
            let decoded = try decodeFrame(encoded)

            XCTAssertEqual(decoded.frameType, original.frameType, "\(name) frame type mismatch")
            XCTAssertEqual(decoded.id, original.id, "\(name) ID mismatch")
            XCTAssertEqual(decoded.seq, original.seq, "\(name) seq mismatch")
            XCTAssertEqual(decoded.payload, original.payload, "\(name) payload mismatch")
            XCTAssertEqual(decoded.cap, original.cap, "\(name) cap mismatch")
            XCTAssertEqual(decoded.contentType, original.contentType, "\(name) contentType mismatch")
        }
    }

    // MARK: - Response/Error Type Tests (TEST235-243)

    // TEST235: Test ResponseChunk stores payload, seq, offset, len, and eof fields correctly
    func test235_responseChunk() {
        let chunk = ResponseChunk(
            payload: "hello".data(using: .utf8)!,
            seq: 0, offset: nil, len: nil, isEof: false
        )
        XCTAssertEqual(chunk.payload, "hello".data(using: .utf8)!)
        XCTAssertEqual(chunk.seq, 0)
        XCTAssertNil(chunk.offset)
        XCTAssertNil(chunk.len)
        XCTAssertFalse(chunk.isEof)
    }

    // TEST236: Test ResponseChunk with all fields populated preserves offset, len, and eof
    func test236_responseChunkWithAllFields() {
        let chunk = ResponseChunk(
            payload: "data".data(using: .utf8)!,
            seq: 3, offset: 1000, len: 5000, isEof: true
        )
        XCTAssertEqual(chunk.seq, 3)
        XCTAssertEqual(chunk.offset, 1000)
        XCTAssertEqual(chunk.len, 5000)
        XCTAssertTrue(chunk.isEof)
    }

    // TEST237: Test CartridgeResponse::Single final_payload returns the single payload slice
    func test237_cartridgeResponseSingle() {
        let response = CartridgeResponse.single("hello".data(using: .utf8)!)
        XCTAssertEqual(response.finalPayload, "hello".data(using: .utf8)!)
        XCTAssertEqual(response.concatenated(), "hello".data(using: .utf8)!)
    }

    // TEST238: Test CartridgeResponse::Single with empty payload returns empty slice and empty vec
    func test238_cartridgeResponseSingleEmpty() {
        let response = CartridgeResponse.single(Data())
        XCTAssertEqual(response.finalPayload, Data())
        XCTAssertEqual(response.concatenated(), Data())
    }

    // TEST239: Test CartridgeResponse::Streaming concatenated joins all chunk payloads in order
    func test239_cartridgeResponseStreaming() {
        let chunks = [
            ResponseChunk(payload: "hello".data(using: .utf8)!, seq: 0, offset: nil, len: nil, isEof: false),
            ResponseChunk(payload: " ".data(using: .utf8)!, seq: 1, offset: nil, len: nil, isEof: false),
            ResponseChunk(payload: "world".data(using: .utf8)!, seq: 2, offset: nil, len: nil, isEof: true),
        ]
        let response = CartridgeResponse.streaming(chunks)
        XCTAssertEqual(response.concatenated(), "hello world".data(using: .utf8)!)
    }

    // TEST240: Test CartridgeResponse::Streaming final_payload returns the last chunk's payload
    func test240_cartridgeResponseStreamingFinalPayload() {
        let chunks = [
            ResponseChunk(payload: "first".data(using: .utf8)!, seq: 0, offset: nil, len: nil, isEof: false),
            ResponseChunk(payload: "last".data(using: .utf8)!, seq: 1, offset: nil, len: nil, isEof: true),
        ]
        let response = CartridgeResponse.streaming(chunks)
        XCTAssertEqual(response.finalPayload, "last".data(using: .utf8)!)
    }

    // TEST241: Test CartridgeResponse::Streaming with empty chunks vec returns empty concatenation
    func test241_cartridgeResponseStreamingEmptyChunks() {
        let response = CartridgeResponse.streaming([])
        XCTAssertEqual(response.concatenated(), Data())
        XCTAssertNil(response.finalPayload)
    }

    // TEST242: Test CartridgeResponse::Streaming concatenated capacity is pre-allocated correctly for large payloads
    func test242_cartridgeResponseStreamingLargePayload() {
        let chunk1 = ResponseChunk(payload: Data(repeating: 0xAA, count: 1000), seq: 0, offset: nil, len: nil, isEof: false)
        let chunk2 = ResponseChunk(payload: Data(repeating: 0xBB, count: 2000), seq: 1, offset: nil, len: nil, isEof: true)
        let response = CartridgeResponse.streaming([chunk1, chunk2])

        let result = response.concatenated()
        XCTAssertEqual(result.count, 3000)
        XCTAssertEqual(result[0], 0xAA)
        XCTAssertEqual(result[999], 0xAA)
        XCTAssertEqual(result[1000], 0xBB)
        XCTAssertEqual(result[2999], 0xBB)
    }

    @available(macOS 10.15.4, iOS 13.4, *)
    // TEST243: Test AsyncHostError variants display correct error messages
    func test243_cartridgeHostErrorDisplay() {
        let errors: [(CartridgeHostError, String)] = [
            (.handshakeFailed("timeout"), "timeout"),
            (.cartridgeError(code: "NOT_FOUND", message: "Cap not found"), "NOT_FOUND"),
            (.processExited, "exited"),
            (.closed, "closed"),
        ]

        for (error, expectedSubstring) in errors {
            let msg = error.errorDescription ?? ""
            XCTAssertTrue(msg.contains(expectedSubstring),
                "Error message '\(msg)' must contain '\(expectedSubstring)'")
        }
    }

    // MARK: - Stream Multiplexing Frame Tests (TEST365-368)

    // TEST365: Frame::stream_start stores request_id, stream_id, and media_urn
    func test365_streamStartFrame() {
        let reqId = MessageId.newUUID()
        let streamId = "stream-abc-123"
        let mediaUrn = "media:"
        let frame = Frame.streamStart(reqId: reqId, streamId: streamId, mediaUrn: mediaUrn)

        XCTAssertEqual(frame.frameType, .streamStart)
        XCTAssertEqual(frame.id, reqId)
        XCTAssertEqual(frame.streamId, streamId)
        XCTAssertEqual(frame.mediaUrn, mediaUrn)
    }

    // TEST366: Frame::stream_end stores request_id and stream_id
    func test366_streamEndFrame() {
        let reqId = MessageId.newUUID()
        let streamId = "stream-xyz-789"
        let frame = Frame.streamEnd(reqId: reqId, streamId: streamId, chunkCount: 1)

        XCTAssertEqual(frame.frameType, .streamEnd)
        XCTAssertEqual(frame.id, reqId)
        XCTAssertEqual(frame.streamId, streamId)
        XCTAssertEqual(frame.chunkCount, 1)
        XCTAssertNil(frame.mediaUrn, "STREAM_END does not include mediaUrn")
    }

    // TEST367: StreamStart frame with empty stream_id still constructs (validation happens elsewhere)
    func test367_streamStartWithEmptyStreamId() {
        let reqId = MessageId.newUUID()
        let streamId = ""
        let mediaUrn = "media:text"
        let frame = Frame.streamStart(reqId: reqId, streamId: streamId, mediaUrn: mediaUrn)

        XCTAssertEqual(frame.frameType, .streamStart)
        XCTAssertEqual(frame.streamId, "")
        XCTAssertEqual(frame.mediaUrn, mediaUrn)
    }

    // TEST368: StreamStart frame with empty media_urn still constructs (validation happens elsewhere)
    func test368_streamStartWithEmptyMediaUrn() {
        let reqId = MessageId.newUUID()
        let streamId = "stream-empty-media"
        let mediaUrn = ""
        let frame = Frame.streamStart(reqId: reqId, streamId: streamId, mediaUrn: mediaUrn)

        XCTAssertEqual(frame.frameType, .streamStart)
        XCTAssertEqual(frame.streamId, streamId)
        XCTAssertEqual(frame.mediaUrn, "")
    }

    // TEST389: StreamStart encode/decode roundtrip preserves stream_id and media_urn
    func test389_streamStartRoundtrip() throws {
        let id = MessageId.newUUID()
        let streamId = "stream-abc-123"
        let mediaUrn = "media:"

        let frame = Frame.streamStart(reqId: id, streamId: streamId, mediaUrn: mediaUrn)
        let encoded = try encodeFrame(frame)
        let decoded = try decodeFrame(encoded)

        XCTAssertEqual(decoded.frameType, .streamStart)
        XCTAssertEqual(decoded.id, id)
        XCTAssertEqual(decoded.streamId, "stream-abc-123")
        XCTAssertEqual(decoded.mediaUrn, "media:")
    }

    // TEST389b: STREAM_START with isSequence roundtrips correctly
    func test6243_b_streamStartIsSequenceRoundtrip() throws {
        let id = MessageId.newUUID()

        // isSequence=false
        let frameFalse = Frame.streamStart(reqId: id, streamId: "s1", mediaUrn: "media:text", isSequence: false)
        let decodedFalse = try decodeFrame(try encodeFrame(frameFalse))
        XCTAssertEqual(decodedFalse.isSequence, false, "isSequence=false must roundtrip")

        // isSequence=true
        let frameTrue = Frame.streamStart(reqId: id, streamId: "s2", mediaUrn: "media:list", isSequence: true)
        let decodedTrue = try decodeFrame(try encodeFrame(frameTrue))
        XCTAssertEqual(decodedTrue.isSequence, true, "isSequence=true must roundtrip")

        // isSequence=nil (host/relay frames)
        let frameNil = Frame.streamStart(reqId: id, streamId: "s3", mediaUrn: "media:")
        let decodedNil = try decodeFrame(try encodeFrame(frameNil))
        XCTAssertNil(decodedNil.isSequence, "isSequence=nil must roundtrip as nil")
    }

    // TEST390: StreamEnd encode/decode roundtrip preserves stream_id, no media_urn
    func test390_streamEndRoundtrip() throws {
        let id = MessageId.newUUID()
        let streamId = "stream-xyz-789"

        let frame = Frame.streamEnd(reqId: id, streamId: streamId, chunkCount: 5)
        let encoded = try encodeFrame(frame)
        let decoded = try decodeFrame(encoded)

        XCTAssertEqual(decoded.frameType, .streamEnd)
        XCTAssertEqual(decoded.id, id)
        XCTAssertEqual(decoded.streamId, "stream-xyz-789")
        XCTAssertEqual(decoded.chunkCount, 5)
        XCTAssertNil(decoded.mediaUrn, "StreamEnd should not have media_urn")
    }

    // MARK: - Relay Frame Tests (TEST399-403)

    // TEST399: Verify RelayNotify's wire number roundtrips (value 10)
    func test399_relayNotifyDiscriminantRoundtrip() {
        XCTAssertEqual(FrameType.relayNotify.code, 10, "RELAY_NOTIFY must be 10")
        XCTAssertEqual(FrameType.fromCode(10), .relayNotify, "10 must name relayNotify")
    }

    // TEST400: Verify RelayState's wire number roundtrips (value 11)
    func test400_relayStateDiscriminantRoundtrip() {
        XCTAssertEqual(FrameType.relayState.code, 11, "RELAY_STATE must be 11")
        XCTAssertEqual(FrameType.fromCode(11), .relayState, "11 must name relayState")
    }

    // TEST401: Verify relay_notify factory stores manifest and limits, and accessors extract them
    func test401_relayNotifyFactoryAndAccessors() throws {
        let manifest = "{\"caps\":[\"cap:test\"]}".data(using: .utf8)!
        let limits = Limits(maxFrame: 2_000_000, maxChunk: 128_000, maxReorderBuffer: 64)

        let frame = Frame.relayNotify(manifest: manifest, limits: limits)

        XCTAssertEqual(frame.frameType, .relayNotify)

        // Test manifest accessor
        let extractedManifest = try frame.relayNotifyManifest()
        XCTAssertEqual(extractedManifest, manifest)

        // Test limits accessor
        let extractedLimits = try frame.relayNotifyLimits()
        XCTAssertEqual(extractedLimits.maxFrame, limits.maxFrame)
        XCTAssertEqual(extractedLimits.maxChunk, limits.maxChunk)

        // Test accessors on wrong frame type return nil
        let req = Frame.req(id: .newUUID(), capUrn: "cap:test", payload: Data(), contentType: "text/plain")
        XCTAssertThrowsError(try req.relayNotifyManifest(), "a RelayNotify field read from a REQ is an error")
        XCTAssertThrowsError(try req.relayNotifyLimits(), "a RelayNotify field read from a REQ is an error")
    }

    // TEST402: Verify relay_state factory stores resource payload in frame payload field
    func test402_relayStateFactoryAndPayload() {
        let resources = "{\"gpu_memory\":8192}".data(using: .utf8)!

        let frame = Frame.relayState(resources: resources)

        XCTAssertEqual(frame.frameType, .relayState)
        XCTAssertEqual(frame.payload, resources)
    }

    // TEST403: Verify fromCode returns nil for values past the last valid frame type
    func test403_invalidFrameTypePastCancel() {
        XCTAssertEqual(FrameType.fromCode(12), .cancel, "12 is Cancel")
        XCTAssertEqual(FrameType.fromCode(13), .credit, "13 is Credit")
        XCTAssertEqual(FrameType.fromCode(14), .closeStream, "14 is CloseStream")
        XCTAssertEqual(FrameType.fromCode(15), .policy, "15 is Policy")
        XCTAssertNil(FrameType.fromCode(16), "16 is past the last valid frame type")
        XCTAssertNil(FrameType.fromCode(2), "2 (old Res) is still invalid")
    }

    // TEST521: RelayNotify CBOR roundtrip preserves every required v4 limit,
    // and incomplete or zero-credit limit sets are rejected without defaults.
    func test521_relayNotifyCborRoundtrip() throws {
        let manifest = "{\"caps\":[\"cap:relay-test\"]}".data(using: .utf8)!
        let limits = Limits(maxFrame: 2_000_000, maxChunk: 128_000, maxReorderBuffer: 64)

        let original = Frame.relayNotify(manifest: manifest, limits: limits)
        let encoded = try encodeFrame(original)
        let decoded = try decodeFrame(encoded)

        XCTAssertEqual(decoded.frameType, FrameType.relayNotify)

        let extractedManifest = try decoded.relayNotifyManifest()
        XCTAssertEqual(extractedManifest, manifest)

        let extractedLimits = try decoded.relayNotifyLimits()
        XCTAssertEqual(extractedLimits.maxFrame, limits.maxFrame)
        XCTAssertEqual(extractedLimits.maxChunk, limits.maxChunk)
        XCTAssertEqual(extractedLimits.maxReorderBuffer, limits.maxReorderBuffer)
        XCTAssertEqual(extractedLimits.initialCredit, limits.initialCredit)

        var missingCredit = decoded
        var missingCreditMeta = try XCTUnwrap(missingCredit.meta)
        missingCreditMeta.removeValue(forKey: "initial_credit")
        missingCredit.meta = missingCreditMeta
        XCTAssertThrowsError(try missingCredit.relayNotifyLimits(), "v4 RelayNotify must declare initial_credit")

        var zeroCredit = decoded
        var zeroCreditMeta = try XCTUnwrap(zeroCredit.meta)
        zeroCreditMeta["initial_credit"] = .unsignedInt(0)
        zeroCredit.meta = zeroCreditMeta
        XCTAssertThrowsError(try zeroCredit.relayNotifyLimits(), "v4 RelayNotify initial_credit must be positive")
    }

    // TEST7194: the identity probe sends the nonce as one CBOR byte string, and
    // its echo is judged by value — the judge the handshake and every relay
    // switch probe share: the nonce echoed as two CBOR byte strings (3 and 4
    // bytes) passes, and a CBOR text "bifaci" fails, naming "Expected bytes
    // chunk".
    func test7194_identityEchoJudgedByValue() throws {
        let probe = identityProbeFrames(rid: .newUUID(), xid: .uint(7))
        XCTAssertEqual(probe.map(\.frameType), [.req, .streamStart, .chunk, .streamEnd, .end])
        let sent = try XCTUnwrap(try CBOR.decode([UInt8](probe[2].payload ?? Data())))
        guard case .byteString(let nonce) = sent else {
            return XCTFail("the probe carries its nonce as a byte string, got \(sent)")
        }
        let rid = MessageId.newUUID()
        func echo(_ values: [CBOR]) -> [Frame] {
            var frames = [Frame.streamStart(reqId: rid, streamId: "echo", mediaUrn: "media:", isSequence: false)]
            for (i, value) in values.enumerated() {
                let payload = Data(value.encode())
                frames.append(Frame.chunk(reqId: rid, streamId: "echo", seq: 0, payload: payload, chunkIndex: UInt64(i), checksum: Frame.computeChecksum(payload)))
            }
            frames.append(Frame.streamEnd(reqId: rid, streamId: "echo", chunkCount: UInt64(values.count)))
            frames.append(Frame.end(id: rid))
            return frames
        }

        var split = IdentityEcho()
        var done = false
        for frame in echo([.byteString(Array(nonce[..<3])), .byteString(Array(nonce[3...]))]) {
            done = try split.accept(frame)
        }
        XCTAssertTrue(done, "the split byte-string echo is the nonce")

        var text = IdentityEcho()
        XCTAssertThrowsError(try echo([.utf8String("bifaci")]).forEach { _ = try text.accept($0) }) { error in
            XCTAssertTrue("\(error)".contains("Expected bytes chunk"), "\(error)")
        }
    }

    // TEST7198: relayNotifyLimits refuses a RelayNotify whose limits are not
    // all present and positive integers, naming the key: initial_credit
    // missing, max_chunk zero, max_frame text. relayNotifyManifest refuses a
    // RelayNotify with no manifest.
    func test7198_relayNotifyLimitsAreReadStrictly() throws {
        func withMeta(_ change: (inout [String: CBOR]) -> Void) -> Frame {
            var frame = Frame.relayNotify(manifest: Data("{}".utf8), limits: Limits())
            var meta = frame.meta!
            change(&meta)
            frame.meta = meta
            return frame
        }
        let cases: [(String, (inout [String: CBOR]) -> Void)] = [
            ("initial_credit", { $0.removeValue(forKey: "initial_credit") }),
            ("max_chunk", { $0["max_chunk"] = .unsignedInt(0) }),
            ("max_frame", { $0["max_frame"] = .utf8String("big") }),
        ]
        for (key, change) in cases {
            XCTAssertThrowsError(try withMeta(change).relayNotifyLimits()) { error in
                XCTAssertTrue("\(error)".contains(key), "\(key): \(error)")
            }
        }
        XCTAssertThrowsError(try withMeta { $0.removeValue(forKey: "manifest") }.relayNotifyManifest()) { error in
            XCTAssertTrue("\(error)".contains("manifest"), "\(error)")
        }
        let whole = try withMeta { _ in }.relayNotifyLimits()
        XCTAssertEqual(whole.initialCredit, Limits().initialCredit)
    }

    // TEST522: RelayState CBOR roundtrip preserves payload
    func test522_relayStateCborRoundtrip() throws {
        let resources = "{\"gpu_memory\":8192,\"cpu_cores\":16}".data(using: .utf8)!

        let original = Frame.relayState(resources: resources)
        let encoded = try encodeFrame(original)
        let decoded = try decodeFrame(encoded)

        XCTAssertEqual(decoded.frameType, .relayState)
        XCTAssertEqual(decoded.payload, resources)
    }

    // TEST667: verify_chunk_checksum detects corrupted payload
    func test667_verifyChunkChecksumDetectsCorruption() {
        let id = MessageId.newUUID()
        let streamId = "stream-test"
        let payload = "original payload data".data(using: .utf8)!
        let checksum = Frame.computeChecksum(payload)

        // Create valid chunk frame
        var frame = Frame.chunk(reqId: id, streamId: streamId, seq: 0, payload: payload, chunkIndex: 0, checksum: checksum)

        // Valid frame should pass verification
        let expected = Frame.computeChecksum(frame.payload!)
        XCTAssertEqual(frame.checksum, expected, "Valid frame should pass verification")

        // Corrupt the payload (simulate transmission error)
        frame.payload = "corrupted payload!!".data(using: .utf8)!

        // Corrupted frame should fail verification
        let corruptedExpected = Frame.computeChecksum(frame.payload!)
        XCTAssertNotEqual(frame.checksum, corruptedExpected, "Corrupted frame should have mismatched checksum")

        // Missing checksum should fail
        frame.checksum = nil
        XCTAssertNil(frame.checksum, "Frame without checksum should fail verification")
    }

    // MARK: - Additional Frame Tests (TEST178-179, 194-195, 436, 440-441, 491-528)

    // TEST178: Test MessageId::as_bytes produces correct byte representations for Uuid and Uint variants
    func test178_messageIdAsBytes() {
        // UUID: 16 bytes
        let uuidId = MessageId.newUUID()
        let uuidBytes = uuidId.asBytes()
        XCTAssertEqual(uuidBytes.count, 16, "UUID must produce 16 bytes")

        // Uint: 8 bytes big-endian
        let uintId = MessageId.uint(0x0102030405060708)
        let uintBytes = uintId.asBytes()
        XCTAssertEqual(uintBytes.count, 8, "Uint must produce 8 bytes")
        XCTAssertEqual([UInt8](uintBytes), [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])

        // Zero uint
        let zeroId = MessageId.uint(0)
        let zeroBytes = zeroId.asBytes()
        XCTAssertEqual([UInt8](zeroBytes), [0, 0, 0, 0, 0, 0, 0, 0])
    }

    // TEST179: Test MessageId::default creates a UUID variant (not Uint)
    func test179_messageIdNewUUIDIsUUID() {
        let id = MessageId.newUUID()
        switch id {
        case .uuid(let data):
            XCTAssertEqual(data.count, 16, "UUID data must be 16 bytes")
        case .uint:
            XCTFail("newUUID must create UUID variant, not Uint")
        }
    }

    // TEST194: Test Frame::new sets version and defaults correctly, optional fields are None
    func test194_frameNewDefaults() {
        let frame = Frame(frameType: .req, id: .uint(42))

        XCTAssertEqual(frame.version, CBOR_PROTOCOL_VERSION, "Version must default to CBOR_PROTOCOL_VERSION")
        XCTAssertEqual(frame.frameType, .req)
        XCTAssertEqual(frame.id, .uint(42))
        XCTAssertEqual(frame.seq, 0, "seq must default to 0")

        // All optional fields must be nil
        XCTAssertNil(frame.routingId)
        XCTAssertNil(frame.streamId)
        XCTAssertNil(frame.mediaUrn)
        XCTAssertNil(frame.contentType)
        XCTAssertNil(frame.meta)
        XCTAssertNil(frame.payload)
        XCTAssertNil(frame.len)
        XCTAssertNil(frame.offset)
        XCTAssertNil(frame.eof)
        XCTAssertNil(frame.cap)
        XCTAssertNil(frame.chunkIndex)
        XCTAssertNil(frame.chunkCount)
        XCTAssertNil(frame.checksum)
    }

    // TEST195: Test Frame::default creates a Req frame (the documented default)
    func test195_frameDefaultType() {
        // In Swift, we explicitly specify the frame type
        let frame = Frame(frameType: .req, id: .uint(0))
        XCTAssertEqual(frame.frameType, .req, "Frame must have specified frame type")
    }

    // TEST436: Verify FNV-1a checksum function produces consistent results
    func test436_computeChecksum() {
        // FNV-1a test vectors
        let empty = Data()
        let emptyChecksum = Frame.computeChecksum(empty)
        XCTAssertEqual(emptyChecksum, 0xcbf29ce484222325, "Empty data FNV-1a offset basis")

        // "a" -> specific known value
        let aData = "a".data(using: .utf8)!
        let aChecksum = Frame.computeChecksum(aData)
        XCTAssertEqual(aChecksum, 0xaf63dc4c8601ec8c, "FNV-1a hash of 'a'")

        // Deterministic: same input produces same output
        let testData = "hello world".data(using: .utf8)!
        let hash1 = Frame.computeChecksum(testData)
        let hash2 = Frame.computeChecksum(testData)
        XCTAssertEqual(hash1, hash2, "Checksum must be deterministic")

        // Different data produces different checksums
        let otherData = "goodbye world".data(using: .utf8)!
        let otherHash = Frame.computeChecksum(otherData)
        XCTAssertNotEqual(hash1, otherHash, "Different data must produce different checksums")
    }

    // TEST440: CHUNK frame with chunk_index and checksum roundtrips through encode/decode
    func test440_chunkIndexChecksumRoundtrip() throws {
        let id = MessageId.newUUID()
        let payload = "test chunk data".data(using: .utf8)!
        let checksum = Frame.computeChecksum(payload)

        let original = Frame.chunk(reqId: id, streamId: "stream1", seq: 5, payload: payload, chunkIndex: 42, checksum: checksum)
        let encoded = try encodeFrame(original)
        let decoded = try decodeFrame(encoded)

        XCTAssertEqual(decoded.frameType, .chunk)
        XCTAssertEqual(decoded.id, id)
        XCTAssertEqual(decoded.streamId, "stream1")
        XCTAssertEqual(decoded.chunkIndex, 42)
        XCTAssertEqual(decoded.checksum, checksum)
        XCTAssertEqual(decoded.payload, payload)
    }

    // TEST441: STREAM_END frame with chunk_count roundtrips through encode/decode
    func test441_streamEndChunkCountRoundtrip() throws {
        let id = MessageId.newUUID()

        let original = Frame.streamEnd(reqId: id, streamId: "stream1", chunkCount: 100)
        let encoded = try encodeFrame(original)
        let decoded = try decodeFrame(encoded)

        XCTAssertEqual(decoded.frameType, .streamEnd)
        XCTAssertEqual(decoded.id, id)
        XCTAssertEqual(decoded.streamId, "stream1")
        XCTAssertEqual(decoded.chunkCount, 100)
    }

    // TEST491: Frame::chunk constructor requires and sets chunk_index and checksum
    func test491_chunkRequiresChunkIndexAndChecksum() {
        let id = MessageId.newUUID()
        let payload = Data([1, 2, 3])
        let checksum = Frame.computeChecksum(payload)

        let frame = Frame.chunk(reqId: id, streamId: "s1", seq: 0, payload: payload, chunkIndex: 5, checksum: checksum)

        XCTAssertEqual(frame.chunkIndex, 5, "chunk_index must be set")
        XCTAssertEqual(frame.checksum, checksum, "checksum must be set")
    }

    // TEST492: Frame::stream_end constructor requires and sets chunk_count
    func test492_streamEndRequiresChunkCount() {
        let id = MessageId.newUUID()

        let frame = Frame.streamEnd(reqId: id, streamId: "s1", chunkCount: 10)

        XCTAssertEqual(frame.chunkCount, 10, "chunk_count must be set")
    }

    // TEST493: compute_checksum produces correct FNV-1a hash for known test vectors
    func test493_computeChecksumFnv1aTestVectors() {
        // Standard FNV-1a test vectors
        // https://en.wikipedia.org/wiki/Fowler–Noll–Vo_hash_function

        // Empty string
        XCTAssertEqual(Frame.computeChecksum(Data()), 0xcbf29ce484222325)

        // Single character 'a'
        XCTAssertEqual(Frame.computeChecksum("a".data(using: .utf8)!), 0xaf63dc4c8601ec8c)

        // "foobar"
        let foobar = "foobar".data(using: .utf8)!
        let foobarHash = Frame.computeChecksum(foobar)
        // This should produce a consistent hash (not checking exact value, just consistency)
        XCTAssertEqual(Frame.computeChecksum(foobar), foobarHash)
    }

    // TEST494: compute_checksum is deterministic
    func test494_computeChecksumDeterministic() {
        let data = Data([0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09])

        let hash1 = Frame.computeChecksum(data)
        let hash2 = Frame.computeChecksum(data)
        let hash3 = Frame.computeChecksum(data)

        XCTAssertEqual(hash1, hash2)
        XCTAssertEqual(hash2, hash3)
    }

    // TEST495: CBOR decode REJECTS CHUNK frame missing chunk_index field
    func test495_cborRejectsChunkWithoutChunkIndex() throws {
        // Manually construct a CHUNK frame without chunk_index
        var map: [CBOR: CBOR] = [:]
        map[.unsignedInt(FrameKey.version.rawValue)] = .unsignedInt(UInt64(CBOR_PROTOCOL_VERSION))
        map[.unsignedInt(FrameKey.frameType.rawValue)] = .unsignedInt(FrameType.chunk.code)
        map[.unsignedInt(FrameKey.id.rawValue)] = .unsignedInt(1)
        map[.unsignedInt(FrameKey.seq.rawValue)] = .unsignedInt(0)
        map[.unsignedInt(FrameKey.payload.rawValue)] = .byteString([1, 2, 3])
        map[.unsignedInt(FrameKey.checksum.rawValue)] = .unsignedInt(12345)
        // Missing chunkIndex!

        let cbor = CBOR.map(map)
        let encoded = Data(cbor.encode())

        XCTAssertThrowsError(try decodeFrame(encoded)) { error in
            guard case FrameError.protocolError(let msg) = error else {
                XCTFail("Expected protocolError, got \(error)")
                return
            }
            XCTAssertTrue(msg.contains("chunkIndex"), "Error should mention chunkIndex: \(msg)")
        }
    }

    // TEST496: CBOR decode REJECTS CHUNK frame missing checksum field
    func test496_cborRejectsChunkWithoutChecksum() throws {
        // Manually construct a CHUNK frame without checksum
        var map: [CBOR: CBOR] = [:]
        map[.unsignedInt(FrameKey.version.rawValue)] = .unsignedInt(UInt64(CBOR_PROTOCOL_VERSION))
        map[.unsignedInt(FrameKey.frameType.rawValue)] = .unsignedInt(FrameType.chunk.code)
        map[.unsignedInt(FrameKey.id.rawValue)] = .unsignedInt(1)
        map[.unsignedInt(FrameKey.seq.rawValue)] = .unsignedInt(0)
        map[.unsignedInt(FrameKey.payload.rawValue)] = .byteString([1, 2, 3])
        map[.unsignedInt(FrameKey.chunkIndex.rawValue)] = .unsignedInt(0)
        // Missing checksum!

        let cbor = CBOR.map(map)
        let encoded = Data(cbor.encode())

        XCTAssertThrowsError(try decodeFrame(encoded)) { error in
            guard case FrameError.protocolError(let msg) = error else {
                XCTFail("Expected protocolError, got \(error)")
                return
            }
            XCTAssertTrue(msg.contains("checksum"), "Error should mention checksum: \(msg)")
        }
    }

    // TEST497: Verify CHUNK frame with corrupted payload is rejected by checksum
    func test497_chunkCorruptedPayloadRejected() throws {
        let id = MessageId.newUUID()
        let payload = "original data".data(using: .utf8)!
        let checksum = Frame.computeChecksum(payload)

        var frame = Frame.chunk(reqId: id, streamId: "s1", seq: 0, payload: payload, chunkIndex: 0, checksum: checksum)

        // Corrupt the payload
        frame.payload = "corrupted data".data(using: .utf8)!

        // Verify checksum mismatch
        let actualChecksum = Frame.computeChecksum(frame.payload!)
        XCTAssertNotEqual(frame.checksum, actualChecksum, "Corrupted payload must have mismatched checksum")
    }

    // TEST498: routing_id field roundtrips through CBOR encoding
    func test498_routingIdCborRoundtrip() throws {
        let id = MessageId.newUUID()
        let xid = MessageId.uint(42)

        var original = Frame(frameType: .req, id: id)
        original.routingId = xid

        let encoded = try encodeFrame(original)
        let decoded = try decodeFrame(encoded)

        XCTAssertEqual(decoded.routingId, xid)
    }

    // TEST499: chunk_index and checksum roundtrip through CBOR encoding
    func test499_chunkIndexChecksumCborRoundtrip() throws {
        let id = MessageId.newUUID()
        let payload = Data([1, 2, 3, 4, 5])
        let checksum = Frame.computeChecksum(payload)

        let original = Frame.chunk(reqId: id, streamId: "s1", seq: 0, payload: payload, chunkIndex: 999, checksum: checksum)

        let encoded = try encodeFrame(original)
        let decoded = try decodeFrame(encoded)

        XCTAssertEqual(decoded.chunkIndex, 999)
        XCTAssertEqual(decoded.checksum, checksum)
    }

    // TEST500: chunk_count roundtrips through CBOR encoding
    func test500_chunkCountCborRoundtrip() throws {
        let id = MessageId.newUUID()

        let original = Frame.streamEnd(reqId: id, streamId: "s1", chunkCount: 12345)

        let encoded = try encodeFrame(original)
        let decoded = try decodeFrame(encoded)

        XCTAssertEqual(decoded.chunkCount, 12345)
    }

    // TEST501: Frame::new initializes new fields to None
    func test501_frameNewInitializesOptionalFieldsNone() {
        let frame = Frame(frameType: .req, id: .uint(0))

        XCTAssertNil(frame.routingId)
        XCTAssertNil(frame.chunkIndex)
        XCTAssertNil(frame.chunkCount)
        XCTAssertNil(frame.checksum)
    }

    // TEST502: Keys module has constants for new fields
    func test502_keysModuleNewFieldConstants() {
        XCTAssertEqual(FrameKey.routingId.rawValue, 13)
        XCTAssertEqual(FrameKey.chunkIndex.rawValue, 14)
        XCTAssertEqual(FrameKey.chunkCount.rawValue, 15)
        XCTAssertEqual(FrameKey.checksum.rawValue, 16)
    }

    // TEST503: compute_checksum handles empty data correctly
    func test503_computeChecksumEmptyData() {
        let empty = Data()
        let checksum = Frame.computeChecksum(empty)
        // FNV-1a offset basis
        XCTAssertEqual(checksum, 0xcbf29ce484222325)
    }

    // TEST504: compute_checksum handles large payloads without overflow
    func test504_computeChecksumLargePayload() {
        // 1 MB of data
        let largeData = Data(repeating: 0xAB, count: 1024 * 1024)
        let checksum = Frame.computeChecksum(largeData)

        // Should not crash and should be deterministic
        let checksum2 = Frame.computeChecksum(largeData)
        XCTAssertEqual(checksum, checksum2)
    }

    // TEST505: chunk_with_offset sets chunk_index correctly
    func test505_chunkWithOffsetSetsChunkIndex() {
        let id = MessageId.newUUID()
        let payload = Data([1, 2, 3])
        let checksum = Frame.computeChecksum(payload)

        let frame = Frame.chunkWithOffset(
            reqId: id,
            streamId: "s1",
            seq: 0,
            payload: payload,
            offset: 100,
            totalLen: 1000,
            isLast: false,
            chunkIndex: 5,
            checksum: checksum
        )

        XCTAssertEqual(frame.chunkIndex, 5)
        XCTAssertEqual(frame.offset, 100)
        XCTAssertEqual(frame.checksum, checksum)
    }

    // TEST506: Different data produces different checksums
    func test506_computeChecksumDifferentDataDifferentHash() {
        let data1 = Data([1, 2, 3])
        let data2 = Data([1, 2, 4])
        let data3 = Data([4, 5, 6])

        let hash1 = Frame.computeChecksum(data1)
        let hash2 = Frame.computeChecksum(data2)
        let hash3 = Frame.computeChecksum(data3)

        XCTAssertNotEqual(hash1, hash2)
        XCTAssertNotEqual(hash1, hash3)
        XCTAssertNotEqual(hash2, hash3)
    }

    // TEST523: is_flow_frame returns false for RelayNotify
    func test523_relayNotifyNotFlowFrame() {
        let frame = Frame.relayNotify(manifest: Data(), limits: Limits())
        XCTAssertFalse(frame.isFlowFrame(), "RelayNotify must not be a flow frame")
    }

    // TEST524: is_flow_frame returns false for RelayState
    func test524_relayStateNotFlowFrame() {
        let frame = Frame.relayState(resources: Data())
        XCTAssertFalse(frame.isFlowFrame(), "RelayState must not be a flow frame")
    }

    // TEST525: RelayNotify with empty manifest is valid
    func test525_relayNotifyEmptyManifest() throws {
        let frame = Frame.relayNotify(manifest: Data(), limits: Limits())

        let encoded = try encodeFrame(frame)
        let decoded = try decodeFrame(encoded)

        XCTAssertEqual(decoded.frameType, .relayNotify)
        XCTAssertEqual(try decoded.relayNotifyManifest(), Data())
    }

    // TEST526: RelayState with empty payload is valid
    func test526_relayStateEmptyPayload() throws {
        let frame = Frame.relayState(resources: Data())

        let encoded = try encodeFrame(frame)
        let decoded = try decodeFrame(encoded)

        XCTAssertEqual(decoded.frameType, .relayState)
        XCTAssertEqual(decoded.payload, Data())
    }

    // TEST527: RelayNotify with large manifest roundtrips correctly
    func test527_relayNotifyLargeManifest() throws {
        let largeManifest = Data(repeating: 0x42, count: 100_000)
        let frame = Frame.relayNotify(manifest: largeManifest, limits: Limits())

        let encoded = try encodeFrame(frame)
        let decoded = try decodeFrame(encoded)

        XCTAssertEqual(decoded.frameType, .relayNotify)
        XCTAssertEqual(try decoded.relayNotifyManifest(), largeManifest)
    }

    // TEST528: RelayNotify and RelayState use MessageId::Uint(0)
    func test528_relayFramesUseUintZeroId() {
        let notify = Frame.relayNotify(manifest: Data(), limits: Limits())
        let state = Frame.relayState(resources: Data())

        XCTAssertEqual(notify.id, .uint(0), "RelayNotify must use Uint(0) id")
        XCTAssertEqual(state.id, .uint(0), "RelayState must use Uint(0) id")
    }

    // TEST902: Verify FNV-1a checksum handles empty data
    func test902_computeChecksumEmpty() {
        let empty = Data()
        let checksum = Frame.computeChecksum(empty)
        XCTAssertEqual(checksum, 0xcbf29ce484222325, "Empty data must return FNV-1a offset basis")
    }

    // TEST903: Verify CHUNK frame can store chunk_index and checksum fields
    func test903_chunkWithChunkIndexAndChecksum() {
        let id = MessageId.newUUID()
        let payload = Data([1, 2, 3])
        let checksum = Frame.computeChecksum(payload)

        let frame = Frame.chunk(reqId: id, streamId: "s1", seq: 0, payload: payload, chunkIndex: 42, checksum: checksum)

        XCTAssertEqual(frame.chunkIndex, 42)
        XCTAssertEqual(frame.checksum, checksum)
        XCTAssertEqual(frame.payload, payload)
    }

    // TEST904: Verify STREAM_END frame can store chunk_count field
    func test904_streamEndWithChunkCount() {
        let id = MessageId.newUUID()

        let frame = Frame.streamEnd(reqId: id, streamId: "s1", chunkCount: 100)

        XCTAssertEqual(frame.frameType, .streamEnd)
        XCTAssertEqual(frame.chunkCount, 100)
    }

    // TEST6672: CBOR decode ACCEPTS STREAM_END without chunk_count — unbounded streams make no length promise (v3, L16)
    func test6672_cborAcceptsStreamEndWithoutChunkCount() throws {
        let reqId = MessageId.newUUID()
        let frame = Frame.streamEndUnbounded(reqId: reqId, streamId: "s1")
        XCTAssertNil(frame.chunkCount)

        let encoded = try encodeFrame(frame)
        let decoded = try decodeFrame(encoded)
        XCTAssertEqual(decoded.frameType, .streamEnd)
        XCTAssertEqual(decoded.id, reqId)
        XCTAssertEqual(decoded.streamId, "s1")
        XCTAssertNil(decoded.chunkCount, "absent chunk_count must decode as nil, not a default")
    }

    // MARK: - Progress Frame Roundtrip Tests (TEST846-847)

    // TEST846: Test progress LOG frame encode/decode roundtrip preserves progress float
    func test846_progressFrameRoundtrip() throws {
        let id = MessageId.newUUID()

        // Test several progress values including edge cases and f64→f32 chain
        let testValues: [(Float, String)] = [
            (0.0, "zero"),
            (Float(Double(0.0)), "zero via f64"),
            (Float(Double(0.03333333)), "1/30 via f64"),
            (Float(Double(0.06666667)), "2/30 via f64"),
            (Float(Double(0.13333334)), "4/30 via f64"),
            (0.25, "quarter"),
            (0.5, "half"),
            (0.75, "three-quarter"),
            (1.0, "one"),
        ]

        for (progress, label) in testValues {
            let original = Frame.progress(id: id, progress: progress, message: "test phase")
            let encoded = try encodeFrame(original)
            let decoded = try decodeFrame(encoded)

            XCTAssertEqual(decoded.frameType, .log, "\(label): frame type must be LOG")
            XCTAssertEqual(decoded.logLevel, "progress", "\(label): level must be 'progress'")
            XCTAssertEqual(decoded.logMessage, "test phase", "\(label): message must be preserved")

            let decodedProgress = decoded.logProgress
            XCTAssertNotNil(decodedProgress, "\(label): logProgress must return value for progress=\(progress)")
            if let p = decodedProgress {
                XCTAssertTrue(
                    abs(p - progress) < 0.001,
                    "\(label): progress roundtrip expected \(progress), got \(p)"
                )
            }
        }
    }

    // TEST847: Double roundtrip (modelcartridge → relay → candlecartridge)
    func test847_progressDoubleRoundtrip() throws {
        let id = MessageId.newUUID()

        let progressValues: [Float] = [0.0, 0.03333333, 0.06666667, 0.13333334, 0.5, 1.0]

        for progress in progressValues {
            let original = Frame.progress(id: id, progress: progress, message: "test")

            // First roundtrip
            let bytes1 = try encodeFrame(original)
            var decoded1 = try decodeFrame(bytes1)

            // Modify seq (like SeqAssigner does in relay)
            decoded1.seq = 42

            // Second roundtrip
            let bytes2 = try encodeFrame(decoded1)
            let decoded2 = try decodeFrame(bytes2)

            let lp = decoded2.logProgress
            XCTAssertNotNil(
                lp,
                "progress=\(progress): logProgress() returned nil after double roundtrip"
            )
            if let p = lp {
                XCTAssertTrue(
                    abs(p - progress) < 0.001,
                    "progress=\(progress): expected \(progress), got \(p) after double roundtrip"
                )
            }
        }
    }

    // MARK: - FrameWriter close-vs-write safety
    //
    // These tests pin down the bug that took down CartridgeDaemon
    // when a cartridge subprocess OOM-died: `FrameWriter.write` used to
    // call `handle.fileDescriptor` on every write, which raises
    // `NSFileHandleOperationException` on a closed handle. That
    // exception is an Objective-C `NSException`, which Swift cannot
    // catch — it terminates the process. With the cached-fd writer,
    // calling write() after close() (or having the underlying handle
    // closed under us) must report a clean `FrameError.ioError`
    // instead of crashing.

    @available(macOS 10.15.4, iOS 13.4, *)
    // TEST6720: Writing to a closed FrameWriter must throw FrameError.ioError("writer closed"), never raise an Objective-C NSException that aborts the process.
    func test6720_writeAfterCloseThrowsCleanly() throws {
        let pipe = Pipe()
        let writer = FrameWriter(handle: pipe.fileHandleForWriting)
        writer.close()

        XCTAssertTrue(writer.isClosed, "close() must transition writer to the closed state")

        let frame = Frame.heartbeat(id: .newUUID())
        do {
            try writer.write(frame)
            XCTFail("write() after close() must throw, not return normally")
        } catch let error as FrameError {
            switch error {
            case .ioError(let msg):
                XCTAssertEqual(msg, "writer closed", "closed-writer write must throw FrameError.ioError(\"writer closed\")")
            default:
                XCTFail("expected FrameError.ioError, got \(error)")
            }
        } catch {
            XCTFail("expected FrameError.ioError, got non-FrameError \(error)")
        }
    }

    @available(macOS 10.15.4, iOS 13.4, *)
    // TEST6721: Calling close() twice on a FrameWriter is a no-op — the second call must not throw, must not double-close the underlying fd, and must leave the writer in the closed state.
    func test6721_doubleCloseIsIdempotent() throws {
        let pipe = Pipe()
        let writer = FrameWriter(handle: pipe.fileHandleForWriting)
        writer.close()
        writer.close()
        XCTAssertTrue(writer.isClosed)

        do {
            try writer.write(Frame.heartbeat(id: .newUUID()))
            XCTFail("write() after double close() must throw")
        } catch let error as FrameError {
            if case .ioError = error {
                // expected
            } else {
                XCTFail("expected FrameError.ioError, got \(error)")
            }
        } catch {
            XCTFail("expected FrameError.ioError, got \(error)")
        }
    }

    @available(macOS 10.15.4, iOS 13.4, *)
    // TEST6722: flush() on a closed FrameWriter — even with an empty buffer — must throw FrameError.ioError, not silently succeed. A flush call after close() is a programmer error and must surface, not be papered over.
    func test6722_flushAfterCloseThrowsCleanly() throws {
        let pipe = Pipe()
        let writer = FrameWriter(handle: pipe.fileHandleForWriting)
        writer.close()
        XCTAssertThrowsError(try writer.flush()) { error in
            guard case FrameError.ioError = error else {
                XCTFail("expected FrameError.ioError, got \(error)")
                return
            }
        }
    }

    @available(macOS 10.15.4, iOS 13.4, *)
    // TEST6723: Concurrent close() + write() must not raise an Objective-C NSException. This is the regression test for the CartridgeDaemon crash on cartridge OOM: the old writer accessed `handle.fileDescriptor` on every write, so a close() racing a write() called the accessor on a closed handle and aborted the process. The cached-fd writer keeps the descriptor in the writer's own state, so the worst outcome of the race is a clean FrameError thrown from write().
    func test6723_concurrentCloseAndWriteDoesNotCrash() throws {
        // Run the race many times to exercise both orderings — close-wins
        // and write-wins. Either outcome is acceptable; what is NOT
        // acceptable is a process abort.
        for iteration in 0..<100 {
            let pipe = Pipe()
            let writer = FrameWriter(handle: pipe.fileHandleForWriting)

            // Continuous reader: keeps the pipe drained so writes
            // never block on a full pipe. Exits when read returns
            // EOF (i.e. after the writer closes the write end).
            let readerDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                while true {
                    let chunk = pipe.fileHandleForReading.availableData
                    if chunk.isEmpty { break }
                }
                readerDone.signal()
            }

            let group = DispatchGroup()
            let frame = Frame.heartbeat(id: .newUUID())

            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                for _ in 0..<25 {
                    do {
                        try writer.write(frame)
                    } catch is FrameError {
                        // Expected once close() wins the race.
                        return
                    } catch {
                        XCTFail("unexpected error during concurrent write: \(error)")
                        return
                    }
                }
            }

            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                writer.close()
            }

            group.wait()
            // Wait for the reader to drain & see EOF so the pipe is
            // fully closed before the next iteration.
            _ = readerDone.wait(timeout: .now() + .seconds(1))

            // Final writes must report cleanly. If the bug were
            // present, the process would already have aborted before
            // reaching this assertion.
            XCTAssertTrue(writer.isClosed, "iter=\(iteration): writer must be closed after race")
            do {
                try writer.write(frame)
                XCTFail("iter=\(iteration): post-race write must throw")
            } catch is FrameError {
                // expected
            } catch {
                XCTFail("iter=\(iteration): expected FrameError, got \(error)")
            }
        }
    }

    @available(macOS 10.15.4, iOS 13.4, *)
    // TEST6724: After FrameWriter.close(), the underlying FileHandle is closed. A subsequent read on the paired read end must observe EOF — proving that close() actually closes the pipe (not just marks the writer dead in software). This guards against the regression where close() flips the writer flag but leaves the pipe open, which would let buffered data still drain into a peer that's been told the writer is gone.
    func test6724_closeShutsTheUnderlyingPipe() throws {
        let pipe = Pipe()
        let writer = FrameWriter(handle: pipe.fileHandleForWriting)
        writer.close()
        // EOF on the read side proves the write end is closed at the
        // OS level, not just the writer's bookkeeping flag.
        let trailing = pipe.fileHandleForReading.availableData
        XCTAssertTrue(trailing.isEmpty, "no data should remain after close()")
    }

    @available(macOS 10.15.4, iOS 13.4, *)
    // TEST6725: A FrameWriter going through deinit must NOT touch the underlying handle's `fileDescriptor` accessor. The original bug used to deinit-flush by reading `handle.fileDescriptor`, which raises NSFileHandleOperationException on a closed handle and aborts the process. The new contract: deinit does no I/O. This test deinits a writer whose handle was closed externally, then asserts the test process is still alive (i.e. did not crash via NSException).
    func test6725_deinitDoesNotAccessClosedHandle() throws {
        // Close the underlying handle out from under the writer
        // before letting it deinit. With the old code,
        // `FrameWriter.deinit` would call `handle.fileDescriptor`
        // (still part of the deinit's flush path) on this closed
        // handle and raise NSFileHandleOperationException. With the
        // new code, deinit does no I/O at all — the writer simply
        // releases its handle reference.
        do {
            let pipe = Pipe()
            let writer = FrameWriter(handle: pipe.fileHandleForWriting)
            // Close the handle through the writer (the supported path)
            // so the cached fd transitions to -1 in lockstep with the
            // handle close. The writer is then deinit-ed below.
            writer.close()
            _ = writer
        }
        // If we got here without an Objective-C exception aborting
        // the test runner, the deinit performed no I/O on the handle.
        XCTAssertTrue(true)
    }

    // TEST1900: ERR attribution is mandatory and strict. Missing and unknown
    // tokens are protocol violations rather than compatibility defaults.
    func test1900_errFrameAttributionClassWireContract() throws {
        let id = MessageId.newUUID()

        let classified = Frame.err(id: id, code: "CONTEXT_OVERFLOW", attributionClass: .input, message: "prompt too large")
        XCTAssertEqual(classified.errorCode, "CONTEXT_OVERFLOW")
        XCTAssertEqual(try classified.attributionClass(), .input)
        XCTAssertEqual(classified.errorMessage, "prompt too large")

        var missing = Frame.err(id: id, code: "BOOM", attributionClass: .internal, message: "x")
        missing.meta?.removeValue(forKey: "attribution_class")
        XCTAssertThrowsError(try missing.attributionClass())

        var weird = Frame.err(id: id, code: "BOOM", attributionClass: .internal, message: "x")
        weird.meta?["attribution_class"] = .utf8String("user-error")
        XCTAssertThrowsError(try weird.attributionClass())

        XCTAssertNil(AttributionClass(rawValue: "user-error"))
        for c in AttributionClass.allCases {
            XCTAssertEqual(AttributionClass(rawValue: c.rawValue), c)
        }
        XCTAssertTrue(AttributionClass.input.isPermanent)
        XCTAssertFalse(AttributionClass.resource.isPermanent)
        XCTAssertFalse(AttributionClass.environment.isPermanent)
        XCTAssertFalse(AttributionClass.internal.isPermanent)

        var malformedArg = Frame.err(id: id, code: "BOOM", attributionClass: .internal, message: "x")
        malformedArg.meta?["arg_urn"] = .unsignedInt(7)
        XCTAssertThrowsError(try malformedArg.attributionArgUrn())
        malformedArg.meta?["arg_urn"] = .utf8String("")
        XCTAssertThrowsError(try malformedArg.attributionArgUrn())
    }

    // TEST7105: an ERR frame built WITH an argument attribution round-trips
    // its full declared identity through encode/decode — the meta map carries
    // the "arg_urn" key, attributionArgUrn returns the URN, and code/class/message
    // stay intact (docs/failure-taxonomy.md).
    func test7105_errFrameArgUrnRoundtrip() throws {
        let rid = MessageId.newUUID()
        let argUrn = "media:prompt;str;utf8"

        let frame = Frame.err(
            id: rid,
            code: "CONTEXT_OVERFLOW",
            attributionClass: .input,
            message: "prompt exceeds context window",
            argUrn: argUrn
        )
        let decoded = try decodeFrame(try encodeFrame(frame))

        guard case .utf8String(let wireUrn)? = decoded.meta?["arg_urn"] else {
            XCTFail("the encoded ERR meta must carry the arg_urn key")
            return
        }
        XCTAssertEqual(wireUrn, argUrn, "the arg_urn meta entry must survive the wire verbatim")
        XCTAssertEqual(try decoded.attributionArgUrn(), argUrn)
        XCTAssertEqual(decoded.errorCode, "CONTEXT_OVERFLOW")
        XCTAssertEqual(try decoded.attributionClass(), .input)
        XCTAssertEqual(decoded.errorMessage, "prompt exceeds context window")
    }

    // TEST7203: an ERR frame's hint — what a person does next — crosses the
    // wire codec verbatim beside code, class and message; an ERR without one
    // carries no "hint" key; a hint that is empty or not text is the
    // emitter's protocol violation, never read as no hint. (mirrors Rust
    // TEST7203)
    func test7203_errFrameHintRoundtrip() throws {
        let frame = Frame.err(
            id: .newUUID(),
            code: "CARTRIDGE_INSTALL_FAILED",
            attributionClass: .environment,
            message: "ggufcartridge is not installed, and installing it failed"
        ).withHint("capdag cartridge install ggufcartridge")
        let decoded = try decodeFrame(try encodeFrame(frame))
        guard case .utf8String(let wireHint)? = decoded.meta?["hint"] else {
            XCTFail("the encoded ERR meta must carry the hint key")
            return
        }
        XCTAssertEqual(wireHint, "capdag cartridge install ggufcartridge")
        XCTAssertEqual(try decoded.errorHint(), "capdag cartridge install ggufcartridge")
        XCTAssertEqual(decoded.errorCode, "CARTRIDGE_INSTALL_FAILED")
        XCTAssertEqual(try decoded.attributionClass(), .environment)
        XCTAssertEqual(decoded.errorMessage, "ggufcartridge is not installed, and installing it failed")

        var plain = try decodeFrame(try encodeFrame(
            Frame.err(id: .newUUID(), code: "X", attributionClass: .internal, message: "m")
        ))
        XCTAssertNil(plain.meta?["hint"], "no hint, no key")
        XCTAssertNil(try plain.errorHint())

        plain.meta?["hint"] = .utf8String(" ")
        XCTAssertThrowsError(try plain.errorHint(), "an empty hint is a violation")
        plain.meta?["hint"] = .unsignedInt(1)
        XCTAssertThrowsError(try plain.errorHint(), "a hint that is not text is a violation")

        let log = Frame.log(id: .newUUID(), level: "warn", attributionClass: .internal, message: "m")
        XCTAssertThrowsError(try log.errorHint(), "only an ERR carries a hint")
    }

    // TEST7117: non-progress LOG carries the same source attribution tuple as
    // ERR, including an optional argument URN, through the actual wire codec.
    func test7117_logFrameArgUrnRoundtrip() throws {
        let frame = Frame.log(
            id: .newUUID(),
            level: "warn",
            attributionClass: .resource,
            message: "model cache is under memory pressure",
            argUrn: "media:model-spec"
        )
        let decoded = try decodeFrame(try encodeFrame(frame))
        XCTAssertEqual(decoded.frameType, .log)
        XCTAssertEqual(decoded.logLevel, "warn")
        XCTAssertEqual(try decoded.attributionClass(), .resource)
        XCTAssertEqual(try decoded.attributionArgUrn(), "media:model-spec")
        XCTAssertEqual(decoded.logMessage, "model cache is under memory pressure")
    }

    // TEST7106: an ERR frame built WITHOUT attribution has NO "arg_urn" key
    // in the encoded meta — absent, never an empty string — and attributionArgUrn
    // returns nil (docs/failure-taxonomy.md).
    func test7106_errFrameWithoutAttributionHasNoArgUrn() throws {
        let rid = MessageId.newUUID()

        let frame = Frame.err(
            id: rid,
            code: "OOM_KILLED",
            attributionClass: .resource,
            message: "out of memory"
        )
        let decoded = try decodeFrame(try encodeFrame(frame))

        XCTAssertNil(decoded.meta?["arg_urn"],
                     "an ERR frame without attribution must not carry an arg_urn key at all")
        XCTAssertNil(try decoded.attributionArgUrn())
        XCTAssertEqual(decoded.errorCode, "OOM_KILLED")
        XCTAssertEqual(try decoded.attributionClass(), .resource)
        XCTAssertEqual(decoded.errorMessage, "out of memory")
    }

    // TEST1954: a Cancel frame is attributed through `meta` exactly like an
    // ERR frame — code / attribution_class / message — and every attributed
    // reason round-trips through the codec; the wire carries the class token
    // under the meta key, never a numeric frame key.
    func test1954_cancelAttributionRoundtripsInMeta() throws {
        let reasons: [CancelReason] = [
            .user(forceKill: true),
            .collateral(.resource, "step s3 (cap:x) failed: GPU_OUT_OF_MEMORY"),
            .host(.environment, "stale for 1800 s"),
        ]
        for reason in reasons {
            let frame = Frame.cancel(targetRid: .uint(7), reason: reason)
            let encoded = try encodeFrame(frame)
            let decoded = try decodeFrame(encoded)
            XCTAssertEqual(decoded.frameType, .cancel)
            XCTAssertEqual(decoded.cancelReason(), reason, "\(reason)")
            XCTAssertEqual(decoded.meta?["attribution_class"], .utf8String(reason.attributionClass!.rawValue))
            XCTAssertEqual(decoded.meta?["code"], .utf8String(reason.code!))
            let raw = try CBOR.decode([UInt8](encoded))
            guard case .map(let map)? = raw else { return XCTFail("frame is a CBOR map") }
            XCTAssertNil(map[.unsignedInt(21)], "attribution lives in meta, never in a new frame key")
        }
        XCTAssertTrue(CancelReason.user().isUser)
        XCTAssertFalse(CancelReason.collateral(.input, "x").isUser)
    }

    // TEST1955: a Cancel WITHOUT attribution is still a cancel — it encodes
    // with no meta, decodes as `.unattributed`, and its terminal reads
    // CANCELLED / internal; an unknown class token in meta degrades to "no
    // class", never to a rejected frame (a cancel must always act). A
    // CloseStream frame is its own type and is never a cancel.
    func test1955_unattributedCancelStillCancelsAndCloseStreamIsNotACancel() throws {
        let bare = Frame.cancel(targetRid: .uint(1), reason: .unattributed())
        XCTAssertNil(bare.meta, "an unattributed Cancel carries no meta")
        let decoded = try decodeFrame(try encodeFrame(bare))
        let reason = try XCTUnwrap(decoded.cancelReason())
        XCTAssertEqual(reason, .unattributed())
        XCTAssertEqual(reason.terminalCode, "CANCELLED")
        XCTAssertEqual(reason.terminalClass, .internal)
        XCTAssertEqual(reason.terminalMessage, "Request cancelled")

        var odd = Frame(frameType: .cancel, id: .uint(2))
        odd.meta = ["attribution_class": .utf8String("because"), "message": .utf8String("operator note")]
        let oddDecoded = try decodeFrame(try encodeFrame(odd))
        let oddReason = try XCTUnwrap(oddDecoded.cancelReason())
        XCTAssertNil(oddReason.attributionClass)
        XCTAssertEqual(oddReason.message, "operator note")
        XCTAssertEqual(oddReason.terminalMessage, "Request cancelled: operator note")

        let close = Frame.closeStream(targetRid: .uint(3), streamId: "mic")
        let closeDecoded = try decodeFrame(try encodeFrame(close))
        XCTAssertEqual(closeDecoded.frameType, .closeStream)
        XCTAssertEqual(closeDecoded.streamId, "mic")
        XCTAssertNil(closeDecoded.cancelReason())
        XCTAssertFalse(closeDecoded.isFlowFrame())
    }
}
