import XCTest
import Foundation
@testable import Bifaci

/// Installed cartridges greeted beside their host (`InstalledCartridges`).
final class InstalledCartridgesTests: XCTestCase {
    private let fixtures = CartridgeDiscoveryTests()
    private let silent = "exec sleep 300"
    /// An install directory of shell scripts, and beside it what they say and how
    /// often each was started.
    private var root = ""
    private var kept = ""

    override func setUpWithError() throws {
        root = (NSTemporaryDirectory() as NSString).appendingPathComponent(UUID().uuidString)
        kept = (NSTemporaryDirectory() as NSString).appendingPathComponent(UUID().uuidString)
        for folder in [root, kept] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
    }

    override func tearDown() {
        for folder in [root, kept] { try? FileManager.default.removeItem(atPath: folder) }
    }

    /// Install `version` of `name`, a script that `does` this once it wrote down
    /// that it was started. Answers its version directory.
    @discardableResult
    private func place(_ name: String, _ version: String, _ does: String) throws -> String {
        let json = fixtures.devCartridgeJSON("nightly", 1)
            .replacingOccurrences(of: "\"name\":\"cart\"", with: "\"name\":\"\(name)\"")
            .replacingOccurrences(of: "\"version\":\"1.0.0\"", with: "\"version\":\"\(version)\"")
        try fixtures.installFixture(
            root: root, slug: "dev", channelFolder: "nightly", name: name, version: version, cartridgeJSON: json, entry: "cart")
        let versionDir = "\(root)/dev/v\(CSBakedCartridgeRegistryVersion)/nightly/\(name)/\(version)"
        try "#!/bin/sh\necho \(version) >> '\(kept)/\(name).starts'\n\(does)\n"
            .write(toFile: "\(versionDir)/cart", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: "\(versionDir)/cart")
        return versionDir
    }

    private func starts(_ name: String) -> Int {
        guard let written = try? String(contentsOfFile: "\(kept)/\(name).starts", encoding: .utf8) else { return 0 }
        return written.split(separator: "\n").count
    }

    /// What a script does that greets its host.
    private func greets() throws -> String {
        let manifest = """
            {"name":"cart","version":"1.0.0","channel":"nightly","registry_url":null,"description":"Greets","cap_groups":[]}
            """
        let hello = try encodeFrame(Frame.helloWithManifest(limits: Limits(), manifest: Data(manifest.utf8), poolStates: [:]))
        var said = withUnsafeBytes(of: UInt32(hello.count).bigEndian) { Data($0) }
        said.append(hello)
        try said.write(to: URL(fileURLWithPath: "\(kept)/hello"))
        return "cat '\(kept)/hello'\nexec sleep 300"
    }

    private func look(_ installed: InstalledCartridges, anew: Bool = false) throws -> [InstalledCartridgeStanding] {
        try installed.look(root, identity: fixtures.nightlyDevIdentity(), anew: anew)
    }

    /// The version `name` runs as now, if it runs.
    private func runs(_ looked: [InstalledCartridgeStanding], _ name: String) -> String? {
        for found in looked {
            if case .directory(_, _, let id, _, _, let version, _, _)? = found.goneBy, id == name { return version }
        }
        return nil
    }

    private func isGreeting(_ found: InstalledCartridgeStanding) -> Bool {
        if case .greeting = found { return true }
        return false
    }

    // TEST25076: more silent installed cartridges than are greeted together hold
    // no other back: one that greets is found by the news within a few seconds
    // of the first look, which itself takes no longer than its patience, and
    // each was started once.
    func test25076_howeverManyAreSilentTheNextIsGreeted() throws {
        // Placed at once, it takes the place of the first that is silent; a
        // little later others have taken every place again.
        try theNextIsGreeted(placedAfter: 0)
        tearDown()
        try setUpWithError()
        try theNextIsGreeted(placedAfter: 0.3)
    }

    private func theNextIsGreeted(placedAfter: TimeInterval) throws {
        let names = (0..<greetedTogether * 2).map { "a-silent-\($0)" }
        for name in names { try place(name, "1.0.0", silent) }
        let installed = InstalledCartridges()
        var began = Date()
        let first = try look(installed)
        XCTAssertLessThan(Date().timeIntervalSince(began), greetingPatience * 2)
        XCTAssertEqual(first.count, names.count)
        XCTAssertTrue(first.allSatisfy { isGreeting($0) && $0.goneBy == nil })

        Thread.sleep(forTimeInterval: placedAfter)
        try place("good", "1.0.0", try greets())
        let ends = Date().addingTimeInterval(greetingPatience * 5)
        while true {
            let seen = installed.news
            let looked = try look(installed)
            if runs(looked, "good") != nil { break }
            for found in looked {
                if case .known(.incompatible(_, let id, _, _, _, let error)) = found, id == "good" {
                    return XCTFail("it failed: \(error.message)")
                }
            }
            guard installed.waitForNews(beyond: seen, timeout: ends.timeIntervalSinceNow) else {
                return XCTFail("it waited for the silent ones")
            }
        }
        // Those already waited for cost a later look nothing.
        began = Date()
        _ = try look(installed)
        XCTAssertLessThan(Date().timeIntervalSince(began), greetingPatience / 2)
        // The disk's order says who comes first, so silent ones may be started
        // after it.
        let allStarted = Date().addingTimeInterval(greetingPatience * 5)
        while names.contains(where: { starts($0) == 0 }), Date() < allStarted { Thread.sleep(forTimeInterval: 0.05) }
        for name in names + ["good"] { XCTAssertEqual(starts(name), 1, name) }
    }

    // TEST25077: an update that has not greeted yet leaves the installed version
    // serving, and replaces it once it has; a version that is removed is gone at
    // once.
    func test25077_anUpdateBeingGreetedLeavesTheEarlierVersionServing() throws {
        try place("cart", "1.0.0", try greets())
        let installed = InstalledCartridges()
        XCTAssertEqual(runs(try look(installed), "cart"), "1.0.0")

        let update = try place("cart", "2.0.0", "sleep 3\n" + greets())
        let seen = installed.news
        let looked = try look(installed)
        guard looked.count == 1, case .greeting(_, _, _, _, let version, _) = looked[0] else {
            return XCTFail("the update is being greeted: \(looked)")
        }
        XCTAssertEqual(version, "2.0.0")
        XCTAssertEqual(runs(looked, "cart"), "1.0.0")
        XCTAssertTrue(installed.waitForNews(beyond: seen, timeout: 10), "its answer is news")
        XCTAssertEqual(runs(try look(installed), "cart"), "2.0.0")

        try FileManager.default.removeItem(atPath: (update as NSString).deletingLastPathComponent)
        XCTAssertTrue(try look(installed).isEmpty)
    }

    // TEST25078: a cartridge that failed to greet is not started again by a look,
    // and is by one made anew or once its files change; what it said before
    // stands meanwhile.
    func test25078_aFailedCartridgeIsTriedAgainOnlyForAReason() throws {
        func failed(_ looked: [InstalledCartridgeStanding]) -> String {
            guard case .incompatible(_, _, _, _, _, let error)? = looked.first?.goneBy else {
                XCTFail("it does not run: \(looked)")
                return ""
            }
            XCTAssertEqual(error.kind, .handshakeFailed)
            return error.message
        }
        try place("cart", "1.0.0", "exit 3")
        let installed = InstalledCartridges(limit: 4)
        for _ in 0..<3 { _ = failed(try look(installed)) }
        XCTAssertEqual(starts("cart"), 1)
        _ = try look(installed, anew: true)
        XCTAssertEqual(starts("cart"), 2)

        // Another way to fail: silent, until the time it is given runs out.
        let seen = installed.news
        try place("cart", "1.0.0", silent)
        let looked = try look(installed)
        XCTAssertTrue(looked.count == 1 && isGreeting(looked[0]))
        XCTAssertFalse(failed(looked).contains("did not greet"), "what it said before stands")
        XCTAssertTrue(installed.waitForNews(beyond: seen, timeout: 10), "that it failed is news")
        XCTAssertTrue(failed(try look(installed)).contains("did not greet its host within 4 s"))
        XCTAssertEqual(starts("cart"), 3)
    }
}
