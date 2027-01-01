import Foundation
import XCTest
@testable import Bifaci

/// A switch is joined by a host without waiting for its answer. Tests that call
/// a host's cartridges wait for it here, as a caller does.
extension RelaySwitch {
    struct NotReady: Error, CustomStringConvertible { let description: String }

    /// A switch with `sockets` joined, once each of their hosts is ready.
    static func joined(sockets: [SocketPair], policy: HostPolicy) throws -> RelaySwitch {
        let relay = try RelaySwitch(sockets: sockets, policy: policy)
        try relay.waitUntilReady()
        return relay
    }

    /// Join `socket` and wait until its host is ready.
    func addReadyMaster(_ socket: SocketPair) throws -> Int {
        let idx = try addMaster(socket)
        try waitUntilReady()
        return idx
    }

    func waitUntilReady(within limit: TimeInterval = 10) throws {
        let deadline = Date().addingTimeInterval(limit)
        while let unready = getMasterHealth().first(where: { !$0.healthy }) {
            guard Date() < deadline else {
                throw NotReady(description: "host \(unready.index) is not ready: \(unready.lastError ?? "")")
            }
            Thread.sleep(forTimeInterval: 0.005)
        }
    }
}

/// A host a test plays over a socket: it announces what it is told to, and
/// answers each question the switch asks of it as it is told to.
final class PlayedHost: @unchecked Sendable {
    enum Answer {
        case echo
        case error(String)
        case silence
    }

    let socket: SocketPair
    private let engineWrites: FrameReader
    private let writer: FrameWriter
    private let seq = SeqAssigner()
    private let lock = NSLock()
    private var askedIds: [String] = []
    private var heardFrames: [Frame] = []
    private var openQuestions: [String: (rid: MessageId, xid: MessageId, nonce: Data)] = [:]
    private var answers: [String: Answer]
    private var readEnd = false

    /// `answers`: by cartridge id; one not named is silent.
    init(id: String = "host", answers: [String: Answer]) {
        let toSwitch = FileHandle.socketPair()
        let fromSwitch = FileHandle.socketPair()
        socket = SocketPair(id: id, read: toSwitch.read, write: fromSwitch.write)
        engineWrites = FrameReader(handle: fromSwitch.read)
        writer = FrameWriter(handle: toSwitch.write)
        self.answers = answers
        Thread.detachNewThread { [self] in serve() }
    }

    /// Every frame the switch has written to this host, in order.
    var heard: [Frame] { lock.lock(); defer { lock.unlock() }; return heardFrames }

    /// Whether the switch has ended the connection.
    var sawEnd: Bool { lock.lock(); defer { lock.unlock() }; return readEnd }

    /// The cartridges asked, in order.
    var asked: [String] { lock.lock(); defer { lock.unlock() }; return askedIds }

    static func cap(_ id: String) -> String { "cap:in=\"media:void\";test-\(id);out=\"media:void\"" }

    /// An attached cartridge that serves the identity and a cap of its own.
    static func attached(_ id: String, sha256: String = String(repeating: "a", count: 64)) -> InstalledCartridgeRecord {
        let caps = [
            identityCapDefinition(),
            CapDefinition(urn: cap(id), title: id, aliases: [id]),
        ]
        return InstalledCartridgeRecord(
            registryURL: nil, id: id, channel: "release", version: "1.0.0", sha256: sha256,
            capGroups: [CapGroup(name: "test", caps: caps)],
            runtimeStats: CartridgeRuntimeStats(
                running: false, pools: [:], activeRequestCount: 0, peerRequestCount: 0, memoryFootprintMb: 0, memoryRssMb: 0,
                restartCount: 0))
    }

    static func refused(_ id: String, _ kind: CartridgeAttachmentErrorKind, _ message: String) -> InstalledCartridgeRecord {
        InstalledCartridgeRecord(
            registryURL: nil, id: id, channel: "release", version: "1.0.0", sha256: String(repeating: "a", count: 64),
            attachmentError: CartridgeAttachmentError(kind: kind, message: message, detectedAtUnixSeconds: 7),
            declaredCaps: [cap(id)], runtimeStats: nil)
    }

    func announce(_ cartridges: [InstalledCartridgeRecord], discovered: Bool = true) throws {
        try announce(raw: JSONEncoder().encode(RelayNotifyCapabilitiesPayload(discovered: discovered, installedCartridges: cartridges)))
    }

    func announce(raw: Data) throws {
        try writer.write(Frame.relayNotify(manifest: raw, limits: Limits()))
    }

    /// End the connection, as a host that is gone does.
    func end() { writer.close() }

    /// Answer the open question put to `id` now.
    func answer(_ id: String, _ answer: Answer) {
        lock.lock()
        let question = openQuestions.removeValue(forKey: id)
        lock.unlock()
        guard let question else { return XCTFail("\(id) has no open question") }
        send(question, id, answer)
    }

    private func send(_ question: (rid: MessageId, xid: MessageId, nonce: Data), _ id: String, _ answer: Answer) {
        let frames: [Frame]
        switch answer {
        case .silence: return
        case .error(let code):
            frames = [Frame.err(id: question.rid, code: code, attributionClass: .environment, message: "\(id) says \(code)")]
        case .echo:
            frames = [
                Frame.streamStart(reqId: question.rid, streamId: "echo", mediaUrn: "media:"),
                Frame.chunk(
                    reqId: question.rid, streamId: "echo", seq: 0, payload: question.nonce, chunkIndex: 0,
                    checksum: Frame.computeChecksum(question.nonce)),
                Frame.streamEnd(reqId: question.rid, streamId: "echo", chunkCount: 1),
                Frame.end(id: question.rid),
            ]
        }
        lock.lock()
        defer { lock.unlock() }
        for var frame in frames {
            frame.routingId = question.xid
            seq.assign(&frame)
            try? writer.write(frame)
        }
    }

    private func serve() {
        var call: (id: String, rid: MessageId, xid: MessageId, nonce: Data)?
        while let frame = try? engineWrites.read() {
            lock.lock()
            heardFrames.append(frame)
            lock.unlock()
            switch frame.frameType {
            case .req:
                var req = frame
                guard let target = try? takeTargetCartridge(&req), let xid = frame.routingId else {
                    return XCTFail("a question names its cartridge and has a routing id")
                }
                call = (target.id, frame.id, xid, Data())
            case .chunk:
                call?.nonce.append(frame.payload ?? Data())
            case .end:
                guard let ended = call else { continue }
                call = nil
                lock.lock()
                askedIds.append(ended.id)
                let answer = answers[ended.id] ?? .silence
                if case .silence = answer { openQuestions[ended.id] = (ended.rid, ended.xid, ended.nonce) }
                lock.unlock()
                send((ended.rid, ended.xid, ended.nonce), ended.id, answer)
            default:
                break
            }
        }
        lock.lock()
        readEnd = true
        lock.unlock()
    }
}

/// Wait until `condition` holds.
func eventually(
    within limit: TimeInterval = 10, _ what: String, file: StaticString = #filePath, line: UInt = #line,
    _ condition: () throws -> Bool
) rethrows {
    let deadline = Date().addingTimeInterval(limit)
    while try !condition() {
        guard Date() < deadline else { return XCTFail("never: \(what)", file: file, line: line) }
        Thread.sleep(forTimeInterval: 0.005)
    }
}
