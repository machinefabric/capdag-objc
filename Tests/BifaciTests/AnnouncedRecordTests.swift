import XCTest
import Foundation
@testable import Bifaci

/// What a host may announce of a cartridge (docs 14.3): attached with its
/// caps, or not attached with why, and nothing in between.
final class AnnouncedRecordTests: XCTestCase {
    private static let identity = #"{"name":"g","caps":[{"urn":"cap:effect=none","title":"Identity","aliases":["identity"],"args":[]}],"adapter_urns":[]}"#
    private static let error = #""attachment_error":{"kind":"registry_unverified","message":"not asked yet","detected_at_unix_seconds":7}"#

    /// An announcement of one cartridge whose record ends with `fields`.
    private func announcement(_ fields: String, discovered: String = #""discovered":true,"#) -> Data {
        Data("""
        {\(discovered)"installed_cartridges":[{"registry_url":null,"channel":"nightly","id":"cart","version":"1.0.0",\
        "sha256":"\(String(repeating: "ab", count: 32))",\(fields)}]}
        """.utf8)
    }

    private func refused(_ data: Data, naming words: String, line: UInt = #line) {
        XCTAssertThrowsError(try RelaySwitch.parseRelayNotifyPayload(data), line: line) { error in
            XCTAssertTrue("\(error)".contains(words), "\(error)", line: line)
        }
    }

    // TEST25200: A record that carries `lifecycle` is refused, naming it, whatever it says: a host announces only what it has decided
    func test25200_aRecordWithALifecycleIsRefused() {
        for phase in ["discovered", "inspecting", "verifying", "operational"] {
            refused(announcement(#""cap_groups":[\#(Self.identity)],"lifecycle":"\#(phase)""#), naming: "lifecycle")
        }
    }

    // TEST25201: An announcement says whether its host has looked: one without `discovered` is refused, and one that has not looked lists nothing and says so after a round trip
    func test25201_anAnnouncementSaysWhetherItsHostHasLooked() throws {
        refused(announcement(#""cap_groups":[\#(Self.identity)]"#, discovered: ""), naming: "discovered")
        let notYet = try JSONEncoder().encode(
            RelayNotifyCapabilitiesPayload(discovered: false, installedCartridges: []))
        let read = try RelaySwitch.parseRelayNotifyPayload(notYet)
        XCTAssertFalse(read.discovered)
        XCTAssertTrue(read.installedCartridges.isEmpty)
    }

    // TEST25202: A record is attached with its caps or not attached with why: one with an error and cap groups, or with an empty list of them, is refused, and so is one with declared caps and no error
    func test25202_aRecordSaysOneThing() {
        refused(announcement(#""cap_groups":[\#(Self.identity)],\#(Self.error)"#), naming: "cap_groups")
        refused(announcement(#""cap_groups":[],\#(Self.error)"#), naming: "cap_groups")
        refused(announcement(#""cap_groups":[\#(Self.identity)],"declared_caps":["cap:effect=none"]"#), naming: "declared_caps")
        refused(announcement(#""cap_groups":[\#(Self.identity)],"declared_caps":[]"#), naming: "declared_caps")
    }

    // TEST25203: The caps a host knows of a cartridge it does not attach survive the wire in `declared_caps`, and none of them is among the caps calls are routed by
    func test25203_declaredCapsAreCarriedAndNeverRouted() throws {
        let read = try RelaySwitch.parseRelayNotifyPayload(
            announcement(#"\#(Self.error),"declared_caps":["cap:effect=none"]"#))
        let again = try RelaySwitch.parseRelayNotifyPayload(try JSONEncoder().encode(read))
        for payload in [read, again] {
            XCTAssertEqual(payload.installedCartridges[0].declaredCaps, ["cap:effect=none"])
            XCTAssertEqual(payload.installedCartridges[0].attachmentError?.kind, .registryUnverified)
            XCTAssertEqual(payload.capUrns(), [])
        }
    }
}

/// The cartridge in `dir`, as discovery hands it to a host that attaches it.
func registered(_ path: String, _ dir: String, _ capGroups: [CapGroup]) throws -> RegisteredDirSpec {
    let record = try XCTUnwrap(buildInstalledCartridgeRecord(cartridgeDir: dir, attachmentError: nil))
    return RegisteredDirSpec(entryPoint: path, versionDir: dir, address: try CartridgeAddress.of(record), capGroups: capGroups, bundled: false)
}

/// The same, refused for `kind`.
func refusedRecord(_ dir: String, _ kind: CartridgeAttachmentErrorKind, _ message: String) throws -> RefusedDirSpec {
    let record = try XCTUnwrap(buildInstalledCartridgeRecord(cartridgeDir: dir, attachmentError: nil))
    return RefusedDirSpec(versionDir: dir, record: InstalledCartridgeRecord(
        registryURL: record.registryURL, id: record.id, channel: record.channel, version: record.version, sha256: record.sha256,
        attachmentError: .now(kind: kind, message: message), declaredCaps: [], runtimeStats: nil))
}
