import XCTest
import Foundation
@testable import Bifaci

/// The check a relay switch makes of a cartridge host (`HostCheck`).
final class HostCheckTests: XCTestCase {
    /// A clock the test moves.
    private final class Clock {
        var nanos: UInt64 = 1_000_000_000_000
        func pass(_ seconds: TimeInterval) { nanos += UInt64(seconds * 1_000_000_000) }
        var check: HostCheck { HostCheck(now: { self.nanos }) }
    }

    private func record(_ id: String, refused: Bool = false) -> InstalledCartridgeRecord {
        InstalledCartridgeRecord(
            registryURL: nil,
            id: id,
            channel: "release",
            version: "1.0.0",
            sha256: String(repeating: "a", count: 64),
            capGroups: [],
            attachmentError: refused
                ? CartridgeAttachmentError(kind: .duplicate, message: "\(id) is refused", detectedAtUnixSeconds: 0) : nil,
            runtimeStats: nil,
            lifecycle: .operational
        )
    }

    /// Ask every cartridge the check says to, and answer their ids.
    private func ask(_ check: inout HostCheck, _ host: [InstalledCartridgeRecord]) throws -> [String] {
        guard case .check(let targets) = try check.next(host) else { return [] }
        for target in targets { check.asked(target, key: RequestKey(xid: .uint(1), rid: .newUUID())) }
        return targets.map(\.id)
    }

    private func waits(_ check: HostCheck, _ host: [InstalledCartridgeRecord]) throws -> UInt64? {
        guard case .wait(let until) = try check.next(host) else { return nil }
        return until
    }

    // TEST7424: whether a host is ready, and which of its cartridges are checked
    // next. The first attached one is, in attach order, past those the host
    // refused; one that fails leaves the next to be checked. A host with none
    // left to check is ready; one that answered no check is not.
    func test7424_aHostIsCheckedByItsAttachedCartridgesInTurn() throws {
        let clock = Clock()
        let host = [record("twin", refused: true), record("first"), record("second")]
        XCTAssertEqual(try clock.check.next([host[0]]), .ready, "nothing attached is not checked")
        var check = clock.check
        XCTAssertEqual(try ask(&check, host), ["first"])
        XCTAssertNotNil(try waits(check, host), "one at a time")
        let failures = check.answered(Frame.err(id: check.unanswered[0].rid, code: "BROKEN", attributionClass: .environment, message: "it is broken"))
        XCTAssertEqual(failures.map(\.cartridge.id), ["first"])
        XCTAssertTrue(failures[0].why.contains("it is broken"), failures[0].why)
        XCTAssertEqual(try ask(&check, host), ["second"])

        // Nothing answers the second: the host answered one check, so it is
        // ready with nothing attached.
        clock.pass(HOST_PATIENCE)
        XCTAssertEqual(check.overdue(), [], "its patience ends before the check does")
        clock.nanos = try XCTUnwrap(waits(check, host))
        XCTAssertEqual(check.overdue().map(\.cartridge.id), ["second"])
        XCTAssertEqual(try check.next(host), .ready)

        // A host that answers none is not ready, also when it stops listing the
        // one that was asked.
        check = clock.check
        XCTAssertEqual(try ask(&check, [host[1]]), ["first"])
        clock.pass(IDENTITY_PROBE_TIMEOUT)
        _ = check.overdue()
        for held in [[host[1]], [host[0]]] {
            guard case .unanswered(let why) = try check.next(held) else { return XCTFail("it answered no check") }
            XCTAssertTrue(why.contains("timed out"), why)
        }
    }

    // TEST25068: past a host's patience every cartridge not yet asked is asked at
    // once, so what silent ones cost does not grow with their number.
    func test25068_pastItsPatienceAHostIsAskedEveryCartridgeAtOnce() throws {
        let clock = Clock()
        let host = (0..<20).map { record("c\($0)") }
        var check = clock.check
        XCTAssertEqual(try ask(&check, host), ["c0"])
        XCTAssertEqual(try waits(check, host), clock.nanos + UInt64(HOST_PATIENCE * 1_000_000_000))
        clock.pass(HOST_PATIENCE)
        XCTAssertEqual(try ask(&check, host).count, 19, "all the others, at once")
        XCTAssertNotNil(try waits(check, host))
    }

    // TEST25069: the check keeps the model's rule: for every host of up to three
    // cartridges, within its patience and past it, it does next what the model's
    // table says.
    func test25069_aHostCheckDoesWhatTheModelSays() throws {
        let made: [String: HostStanding] = ["asked": .asked, "passed": .passed, "failed": .failed, "silent": .silent]
        let table = rows("ready")
        XCTAssertEqual(table.count, 518)
        for row in table {
            let names = try XCTUnwrap(row["host"] as? [String])
            let spent = try XCTUnwrap(row["spent"] as? Bool)
            let clock = Clock()
            let host = names.enumerated().map { record("c\($0.offset)", refused: $0.element == "refused") }
            var check = clock.check
            for (cartridge, name) in zip(host, names) {
                guard let standing = made[name] else { continue }
                check.asked(try CartridgeAddress.of(cartridge), key: RequestKey(xid: .uint(1), rid: .newUUID()))
                check.checks[check.checks.count - 1].standing = standing
            }
            if spent {
                // A host's patience runs from its first check: one not asked yet
                // has all of it.
                if check.checks.isEmpty { continue }
                clock.pass(HOST_PATIENCE)
            }
            let said: String
            var places: [Int] = []
            switch try check.next(host) {
            case .ready: said = "ready"
            case .unanswered: said = "unanswered"
            case .wait: said = "wait"
            case .check(let targets):
                said = "check"
                places = targets.compactMap { target in host.firstIndex { $0.id == target.id } }
            }
            if let expected = row["next"] as? String {
                XCTAssertEqual(said, expected, "\(row)")
            } else {
                let expected = try XCTUnwrap((row["next"] as? [String: Any])?["check"] as? [Int])
                XCTAssertEqual(said, "check", "\(row)")
                XCTAssertEqual(places, expected, "\(row)")
            }
        }
    }
}
