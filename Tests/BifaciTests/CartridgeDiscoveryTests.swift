import XCTest
import CapDAG
@testable import Bifaci

// =============================================================================
// CartridgeDiscovery Tests
//
// Mirrors `capdag/src/cartridge_discovery.rs` scan-all tests: TEST1875-1878,
// its attach-rule tests: TEST1907, TEST1908, and its bundled-cartridge tests:
// TEST1928, TEST1931, TEST1932.
//
// The scanner enumerates every registry folder on disk (full macOS parity)
// and validates each cartridge in place against the registry folder it sits
// under — as the charter stored there names it (the charter rule) — and the
// host's channel.
// =============================================================================

@available(macOS 10.15.4, iOS 13.4, *)
final class CartridgeDiscoveryTests: XCTestCase {

    // MARK: - Helpers

    private func nightlyDevIdentity() -> DiscoveryIdentity {
        // A root that ships no bundle. Every test that is not ABOUT the bundle
        // scans a tree nothing built, so a cartridge claiming to be bundled
        // there is in the wrong place — which is what this says.
        DiscoveryIdentity(channel: .nightly, registryURL: nil, fabricManifestVersion: 1,
                          cartridgeRegistryVersion: CSBakedCartridgeRegistryVersion,
                          bundle: .none("this directory is not a build's bundle"))
    }

    /// An identity whose bundled cartridges are proven by `manifest`.
    ///
    /// Built here rather than verified, because what is under test is what
    /// discovery DOES with a proof. This mirror carries no chain verification
    /// at all — the Rust library is the only implementation of it — which is
    /// exactly why the proof is a parameter.
    private func bundledIdentity(_ manifest: BundleManifest) -> DiscoveryIdentity {
        DiscoveryIdentity(channel: .nightly, registryURL: nil, fabricManifestVersion: 1,
                          cartridgeRegistryVersion: CSBakedCartridgeRegistryVersion,
                          bundle: .proven(manifest))
    }

    /// Lay down `{root}/{slug}/v{CSBakedCartridgeRegistryVersion}/{channelFolder}/{name}/{version}/`
    /// — the version level pins to the build's baked registry version, exactly
    /// where discovery scans. When `cartridgeJSON` is non-nil, also write it plus
    /// an executable `entry` binary so `readFromDir` accepts the directory and
    /// discovery reaches its own identity checks.
    private func installFixture(
        root: String,
        slug: String,
        channelFolder: String,
        name: String,
        version: String,
        cartridgeJSON: String?,
        entry: String
    ) throws {
        let fm = FileManager.default
        var dir = root
        for component in [slug, "v\(CSBakedCartridgeRegistryVersion)", channelFolder, name, version] {
            dir = (dir as NSString).appendingPathComponent(component)
        }
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        if let json = cartridgeJSON {
            let jsonPath = (dir as NSString).appendingPathComponent("cartridge.json")
            try json.write(toFile: jsonPath, atomically: true, encoding: .utf8)
            let entryPath = (dir as NSString).appendingPathComponent(entry)
            try "#!/bin/sh\nexit 0\n".write(toFile: entryPath, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: entryPath)
        }
    }

    private func devCartridgeJSON(_ channel: String, _ fabricManifestVersion: UInt32) -> String {
        """
        {"name":"cart","version":"1.0.0","channel":"\(channel)","registry_url":null,"entry":"cart","installed_at":"2024-01-01T00:00:00Z","fabric_manifest_version":\(fabricManifestVersion)}
        """
    }

    private let cartridgesAnchor = "https://registry.example/cartridges"
    private let cartridgesSlug = "example-cartridges"

    /// Store the example registry's charter in `{root}/{folder}`, as an
    /// installer does — written directly, so a test can store it under another
    /// name than its slug. The signature is opaque here: this mirror carries it
    /// and never reads it.
    private func storeCharter(root: String, folder: String) throws {
        let charter: [String: Any] = [
            "format": CSCharterFormat,
            "anchor": cartridgesAnchor,
            "kind": "cartridges",
            "slug": cartridgesSlug,
            "environment": "prod",
            "locations": ["manifest": "\(cartridgesAnchor)/v{registry_version}/manifest"],
            "fabric": "https://registry.example/fabric",
            "issued_at": 1_792_800_000,
            "not_after": NSNull(),
        ]
        let dir = (root as NSString).appendingPathComponent(folder)
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: charter)
            .write(to: URL(fileURLWithPath: (dir as NSString).appendingPathComponent(CSCharterFile)))
        try Data("sig".utf8).write(to: URL(fileURLWithPath: (dir as NSString).appendingPathComponent(CSCharterSigFile)))
    }

    private func registryCartridgeJSON(_ url: String, _ channel: String, _ fmv: UInt32) -> String {
        """
        {"name":"cart","version":"1.0.0","channel":"\(channel)","registry_url":"\(url)","entry":"cart","installed_at":"2024-01-01T00:00:00Z","fabric_manifest_version":\(fmv)}
        """
    }

    private func makeTempRoot() throws -> String {
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("disco-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func expectIncompatible(_ out: [DiscoveredCartridge], _ kind: CartridgeAttachmentErrorKind, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(out.count, 1, "expected exactly one discovered entry", file: file, line: line)
        guard case let .incompatible(_, _, _, _, _, _, _, error) = out.first else {
            return XCTFail("expected Incompatible(\(kind)), got \(String(describing: out.first))", file: file, line: line)
        }
        XCTAssertEqual(error.kind, kind, "wrong attachment-error kind: \(error.message)", file: file, line: line)
    }

    // MARK: - TEST1875

    // TEST1875: scan-all — a chartered registry folder AND the dev slot present on disk are BOTH scanned, regardless of the host's own baked registry. The dev cartridge (null registry under dev/) and the registry cartridge (its url the anchor of its folder's charter) each reach their probe. Both fixtures lack a real bifaci binary, so both end at HandshakeFailed — proving discovery REACHED them (was not filtered out by a registry pin), which is the behavior under test. A registry-pin rejection would instead surface Misplaced and never probe.
    func test1875_scanAllReachesBothDevAndRegistrySlugs() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try storeCharter(root: root, folder: cartridgesSlug)
        let url = cartridgesAnchor
        let rslug = cartridgesSlug
        // Host baked for a DIFFERENT registry than the on-disk registry cartridge.
        let host = DiscoveryIdentity(
            channel: .nightly,
            registryURL: "https://other.example.com/cartridges",
            fabricManifestVersion: 1,
            cartridgeRegistryVersion: CSBakedCartridgeRegistryVersion,
            bundle: .none("this directory is not a build's bundle")
        )
        try installFixture(root: root, slug: "dev", channelFolder: "nightly", name: "cart", version: "1.0.0", cartridgeJSON: devCartridgeJSON("nightly", 1), entry: "cart")
        try installFixture(root: root, slug: rslug, channelFolder: "nightly", name: "cart", version: "1.0.0", cartridgeJSON: registryCartridgeJSON(url, "nightly", 1), entry: "cart")

        let out = try discoverCartridges(root, identity: host)
        XCTAssertEqual(out.count, 2, "both slugs must be scanned, got: \(out)")
        for c in out {
            guard case let .incompatible(_, _, _, _, _, _, _, error) = c else {
                return XCTFail("expected probe-stage Incompatible, got \(c)")
            }
            XCTAssertEqual(error.kind, .handshakeFailed, "both reached the probe (not registry-pin-rejected): \(error.message)")
        }
    }

    // MARK: - TEST1876

    // TEST1876: only the host's channel subtree is scanned. A cartridge under a slug's `release/` folder is invisible to a nightly host even though the slug folder is present (its `nightly/` subtree is absent).
    func test1876_otherChannelSubtreeIsSkipped() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try storeCharter(root: root, folder: cartridgesSlug)
        let url = cartridgesAnchor
        let rslug = cartridgesSlug
        try installFixture(root: root, slug: rslug, channelFolder: "release", name: "regcart", version: "1.0.0", cartridgeJSON: registryCartridgeJSON(url, "release", 1), entry: "cart")

        let out = try discoverCartridges(root, identity: nightlyDevIdentity())
        XCTAssertTrue(out.isEmpty, "a release-only slug must be invisible to a nightly host, got: \(out)")
    }

    // MARK: - TEST1877

    // TEST1877: a registry cartridge hand-copied into the folder of ANOTHER registry fails the charter rule (Misplaced) — scan-all does not mean "accept anywhere", placement must still be self-consistent.
    func test1877_registryCartridgeUnderWrongSlugIsBadInstall() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try storeCharter(root: root, folder: cartridgesSlug)
        let json = registryCartridgeJSON("https://somewhere-else.example/cartridges", "nightly", 1)
        try installFixture(root: root, slug: cartridgesSlug, channelFolder: "nightly", name: "cart", version: "1.0.0", cartridgeJSON: json, entry: "cart")

        let out = try discoverCartridges(root, identity: nightlyDevIdentity())
        expectIncompatible(out, .misplaced)
    }

    // MARK: - TEST12923

    // TEST12923: a registry folder is what its stored charter proves, never what its name says. The same cartridge, recording the same anchor, is misplaced in a folder with no charter and in a folder whose charter is stored under another name; it reaches its probe only in the folder its charter names.
    func test12923_aRegistryFolderIsProvenByItsCharterNotItsName() throws {
        let json = registryCartridgeJSON(cartridgesAnchor, "nightly", 1)

        // A folder named for the registry, holding no charter.
        let unchartered = try makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: unchartered) }
        try installFixture(root: unchartered, slug: cartridgesSlug, channelFolder: "nightly", name: "cart", version: "1.0.0", cartridgeJSON: json, entry: "cart")
        let bare = try discoverCartridges(unchartered, identity: nightlyDevIdentity())
        expectIncompatible(bare, .misplaced)
        if case let .incompatible(_, _, _, _, _, _, _, error) = bare.first {
            XCTAssertTrue(error.message.contains("no charter that reads"), error.message)
        }

        // The registry's charter, stored in a folder of another name.
        let renamed = try makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: renamed) }
        try storeCharter(root: renamed, folder: "cartridges.example.com")
        try installFixture(root: renamed, slug: "cartridges.example.com", channelFolder: "nightly", name: "cart", version: "1.0.0", cartridgeJSON: json, entry: "cart")
        expectIncompatible(try discoverCartridges(renamed, identity: nightlyDevIdentity()), .misplaced)

        // Its charter, in the folder the charter names: placement holds, and
        // discovery goes on to probe the (fake) binary.
        let placed = try makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: placed) }
        try storeCharter(root: placed, folder: cartridgesSlug)
        try installFixture(root: placed, slug: cartridgesSlug, channelFolder: "nightly", name: "cart", version: "1.0.0", cartridgeJSON: json, entry: "cart")
        expectIncompatible(try discoverCartridges(placed, identity: nightlyDevIdentity()), .handshakeFailed)
    }

    // MARK: - TEST1878 / TEST1928 / TEST1931 / TEST1932

    /// The cartridge.json of a bundled cartridge in the dev slot: placement is
    /// self-consistent (null registry → dev slug), so it passes every earlier
    /// check and reaches the bundled-integrity gate.
    private func bundledCartridgeJSON() -> String {
        """
        {"name":"cart","version":"1.0.0","channel":"nightly","registry_url":null,"entry":"cart","installed_at":"2024-01-01T00:00:00Z","installed_from":"bundle","fabric_manifest_version":1}
        """
    }

    // TEST1878: a bundled cartridge in a root that proves nothing is refused —
    // on every platform.
    //
    // This is the check macOS did not have. The old rule was platform-split:
    // Linux and Windows verified a baked content hash and macOS verified
    // nothing of ours, trusting Gatekeeper instead — so this test was
    // `#if !os(macOS)`. It runs everywhere now because the guard does.
    func test1878_aBundledCartridgeIsRefusedWhereNothingProvesIt() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try installFixture(root: root, slug: "dev", channelFolder: "nightly", name: "cart",
                           version: "1.0.0", cartridgeJSON: bundledCartridgeJSON(), entry: "cart")

        let out = try discoverCartridges(root, identity: nightlyDevIdentity())
        expectIncompatible(out, .misplaced)
        guard case let .incompatible(_, _, _, _, _, _, _, error) = out.first else {
            return XCTFail("expected Incompatible, got \(String(describing: out.first))")
        }
        XCTAssertTrue(error.message.contains("bundled cartridge integrity"),
                      "message should name the bundled-integrity failure: \(error.message)")
    }

    /// The cap groups a build recorded for the fixture cartridge: one cap,
    /// which discovery must hand back as recorded.
    private func recordedCapGroups() -> [CapGroup] {
        [CapGroup(
            name: "cart",
            caps: [CapDefinition(urn: CSCapIdentity, title: "Identity", aliases: ["identity"])],
            adapterUrns: []
        )]
    }

    /// A manifest recording the fixture cartridge at `sha256`, built for
    /// fabric manifest version `fabricManifestVersion`.
    private func recorded(_ sha256: String, _ fabricManifestVersion: UInt32) -> BundleManifest {
        BundleManifest(environment: "dev", cartridges: [
            BundledCartridge(
                name: "cart", version: "1.0.0", channel: "nightly", sha256: sha256,
                fabricManifestVersion: fabricManifestVersion, capGroups: recordedCapGroups()
            )
        ])
    }

    /// Lay down the bundled fixture cartridge with an entry point that cannot
    /// be started on any platform: marked executable, as an installed entry
    /// point must be, and not a program. A discovery that started it would
    /// end at handshakeFailed. Returns the version directory.
    private func installUnstartableBundled(root: String) throws -> String {
        var dir = root
        for component in ["dev", "v\(CSBakedCartridgeRegistryVersion)", "nightly", "cart", "1.0.0"] {
            dir = (dir as NSString).appendingPathComponent(component)
        }
        let fm = FileManager.default
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try bundledCartridgeJSON().write(
            toFile: (dir as NSString).appendingPathComponent("cartridge.json"), atomically: true, encoding: .utf8
        )
        let entryPath = (dir as NSString).appendingPathComponent("cart")
        try Data("not a program".utf8).write(to: URL(fileURLWithPath: entryPath))
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: entryPath)
        return dir
    }

    // TEST1928: a bundled cartridge is admitted exactly when the manifest
    // records it, and refused, before anything runs, when it does not.
    //
    // The other half of TEST1878, and the one that proves the gate is a real
    // check rather than a refusal of everything: the same tree, the same
    // cartridge, and the only difference is what the build recorded about it.
    func test1928_aBundledCartridgePassesExactlyWhenTheManifestRecordsIt() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        _ = try installUnstartableBundled(root: root)

        let admitted = try discoverCartridges(root, identity: bundledIdentity(recorded(String(repeating: "a", count: 64), 1)))
        XCTAssertEqual(admitted.count, 1)
        guard case .directory = admitted.first else {
            return XCTFail("a recorded bundled cartridge must be admitted: \(String(describing: admitted.first))")
        }

        // Recorded under another name: this build ships a cartridge it did not
        // record.
        let other = BundleManifest(environment: "dev", cartridges: [
            BundledCartridge(
                name: "other", version: "1.0.0", channel: "nightly", sha256: String(repeating: "a", count: 64),
                fabricManifestVersion: 1, capGroups: recordedCapGroups()
            )
        ])
        let refused = try discoverCartridges(root, identity: bundledIdentity(other))
        expectIncompatible(refused, .misplaced)
        guard case let .incompatible(_, _, _, _, _, _, _, error) = refused.first else {
            return XCTFail("expected Incompatible, got \(String(describing: refused.first))")
        }
        XCTAssertTrue(error.message.contains("bundled cartridge integrity"),
                      "a cartridge the manifest does not record must be refused: \(error.message)")
    }

    // TEST1931: discovering a bundle neither starts nor hashes a cartridge:
    // its caps and its content hash are the ones the signed manifest records.
    //
    // The entry point cannot be started, so a discovery that probed it would
    // report handshakeFailed; and the recorded hash is not the directory's, so
    // a discovery that hashed it would refuse it. The hash is held to the
    // directory when a host starts the cartridge (TEST1962's half).
    func test1931_bundledDiscoveryReadsTheManifestAndStartsNothing() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let dir = try installUnstartableBundled(root: root)

        let out = try discoverCartridges(root, identity: bundledIdentity(recorded(String(repeating: "f", count: 64), 1)))
        XCTAssertEqual(out.count, 1)
        guard case let .directory(entryPoint, _, versionDir, _, _, _, _, capGroups, sha256, bundled) = out.first else {
            return XCTFail("expected the bundled cartridge admitted from its manifest, got \(String(describing: out.first))")
        }
        XCTAssertEqual(capGroups, recordedCapGroups(), "the caps must be the recorded ones")
        XCTAssertEqual(sha256, String(repeating: "f", count: 64))
        XCTAssertTrue(bundled)
        XCTAssertEqual(versionDir, dir)
        XCTAssertEqual(entryPoint, (dir as NSString).appendingPathComponent("cart"))
    }

    // TEST1932: a bundled cartridge whose build recorded another fabric
    // manifest version is refused as built for another fabric, without being
    // started.
    //
    // Its cartridge.json says the host's version; the signed record says
    // otherwise, and the signed record is what discovery believes, since
    // cartridge.json is outside the hash.
    func test1932_aBundledCartridgeBuiltForAnotherFabricIsRefusedUnstarted() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        _ = try installUnstartableBundled(root: root)

        let out = try discoverCartridges(root, identity: bundledIdentity(recorded(String(repeating: "a", count: 64), 2)))
        expectIncompatible(out, .fabricManifestVersionMismatch)
        guard case let .incompatible(_, _, _, _, _, _, _, error) = out.first else {
            return XCTFail("expected Incompatible, got \(String(describing: out.first))")
        }
        XCTAssertTrue(
            error.message.contains("was built for fabric manifest 2, as its build's signed bundle manifest records"),
            error.message
        )
    }

    // MARK: - TEST1907

    // TEST1907: a cartridge's installed version is its newest, dotted numbers
    // compared as numbers: 1.174.414 is newer than 1.99.0, though it sorts
    // before it as text. Discovery shows that version, and a run uses it.
    func test1907_theNewestVersionIsChosenByNumberNotText() throws {
        let dirs = ["1.99.0", "1.174.414", "1.9.12", "1.174.9"].map { ("cart" as NSString).appendingPathComponent($0) }
        XCTAssertEqual(newestVersionDir(dirs), ("cart" as NSString).appendingPathComponent("1.174.414"))
        XCTAssertNil(newestVersionDir([]))

        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        for (version, manifest) in [("1.99.0", 1), ("1.174.414", 999)] {
            let json = """
            {"name":"cart","version":"\(version)","channel":"nightly","registry_url":null,"entry":"cart","installed_at":"2024-01-01T00:00:00Z","fabric_manifest_version":\(manifest)}
            """
            try installFixture(root: root, slug: "dev", channelFolder: "nightly", name: "cart",
                               version: version, cartridgeJSON: json, entry: "cart")
        }
        let out = try discoverCartridges(root, identity: nightlyDevIdentity())
        // 1.174.414 is the one shown, and it is stamped for another manifest,
        // so the cartridge is refused rather than 1.99.0 being probed.
        guard out.count == 1, case let .incompatible(_, _, _, _, version, _, _, error) = out[0] else {
            return XCTFail("expected the newest version, refused; got \(out)")
        }
        XCTAssertEqual(version, "1.174.414")
        XCTAssertEqual(error.kind, .fabricManifestVersionMismatch)
    }

    // MARK: - TEST7501

    // TEST7501: of a registry cartridge's versions a host takes the newest built for
    // its own fabric manifest, whatever lies beside it, so hosts of two manifests
    // share a folder; where all are for other manifests it shows the newest, as in
    // need of an update.
    func test7501_aHostTakesTheNewestVersionOfItsOwnManifest() throws {
        func shown(_ manifests: [(String, UInt32)]) throws -> (String, CartridgeAttachmentError)? {
            let root = try makeTempRoot()
            defer { try? FileManager.default.removeItem(atPath: root) }
            try storeCharter(root: root, folder: cartridgesSlug)
            for (version, manifest) in manifests {
                let json = registryCartridgeJSON(cartridgesAnchor, "nightly", manifest)
                    .replacingOccurrences(of: "\"version\":\"1.0.0\"", with: "\"version\":\"\(version)\"")
                try installFixture(root: root, slug: cartridgesSlug, channelFolder: "nightly", name: "cart",
                                   version: version, cartridgeJSON: json, entry: "cart")
            }
            let out = try discoverCartridges(root, identity: nightlyDevIdentity())
            guard out.count == 1, case let .incompatible(_, _, _, _, version, _, _, error) = out[0] else {
                XCTFail("expected one cartridge that does not attach; got \(out)")
                return nil
            }
            return (version, error)
        }
        // The fixture is no cartridge that answers, so one that is taken gets as
        // far as its probe.
        let own = try XCTUnwrap(shown([("1.98.0", 1), ("1.99.0", 1), ("1.174.414", 2)]))
        XCTAssertEqual(own.0, "1.99.0")
        XCTAssertEqual(own.1.kind, .handshakeFailed)
        let other = try XCTUnwrap(shown([("1.99.0", 2), ("1.174.414", 3)]))
        XCTAssertEqual(other.0, "1.174.414")
        XCTAssertEqual(other.1.kind, .fabricManifestVersionMismatch)
        XCTAssertTrue(other.1.message.hasSuffix("It needs an update from its registry."))
    }

    // MARK: - TEST1908

    // TEST1908: a cartridge stamped for another fabric manifest is refused
    // naming it, its version, its manifest and the host's, with the remedy
    // that fits where it came from: a registry install needs an update, a
    // dev cartridge rebuilt, and a bundled one means the build is wrong.
    func test1908_aManifestRefusalNamesBothManifestsAndTheRemedy() throws {
        let terms = AttachTerms(channel: .release, fabricManifestVersion: 13, bundle: .none("no bundle here"))
        func stamped(_ from: CartridgeInstallSource?, _ registry: String?, _ manifest: UInt32) -> CartridgeJson {
            CartridgeJson(name: "imagecartridge", version: "1.174.414", channel: .release, registryURL: registry,
                          entry: "imagecartridge", installedAt: "2024-01-01T00:00:00Z", installedFrom: from,
                          fabricManifestVersion: manifest)
        }

        guard case .success(.probe) = admission(stamped(.registry, cartridgesAnchor, 13), terms: terms) else {
            return XCTFail("a cartridge stamped for this host is attached by starting it")
        }

        func refused(_ from: CartridgeInstallSource?, _ registry: String?) throws -> Refusal {
            guard case let .failure(refusal) = admission(stamped(from, registry, 12), terms: terms) else {
                XCTFail("stamped for 12, refused by a host at 13")
                throw Refusal(kind: .misplaced, message: "not refused")
            }
            return refusal
        }
        let installed = try refused(.registry, cartridgesAnchor)
        XCTAssertEqual(installed.kind, .fabricManifestVersionMismatch)
        XCTAssertEqual(
            installed.message,
            "imagecartridge 1.174.414 was installed for fabric manifest 12, and this host reads "
                + "fabric manifest 13. It needs an update from its registry."
        )
        // Provenance other than `bundle` carries no meaning: a registryURL is
        // what makes it a registry install.
        XCTAssertEqual(try refused(nil, cartridgesAnchor), installed)
        let rebuild = "Rebuild it with MFR_FABRIC_MANIFEST_VERSION=13 and install it again."
        XCTAssertTrue(try refused(.dev, nil).message.hasSuffix(rebuild))
        XCTAssertTrue(try refused(nil, nil).message.hasSuffix(rebuild))
        XCTAssertTrue(try refused(.bundle, cartridgesAnchor).message
            .hasSuffix("its bundle holds a cartridge for another fabric manifest."))
    }

    // TEST25063: discovery ends with a cartridge that is alive and never
    // greets: it is stopped at the limit and says so. Several are waited for
    // together, not one after another, and the others are found all the same.
    func test25063_cartridgesThatNeverGreetDoNotHoldDiscoveryUp() throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(atPath: root) }
        func place(_ name: String, _ does: String) throws {
            let json = devCartridgeJSON("nightly", 1).replacingOccurrences(of: "\"name\":\"cart\"", with: "\"name\":\"\(name)\"")
            try installFixture(root: root, slug: "dev", channelFolder: "nightly", name: name, version: "1.0.0", cartridgeJSON: json, entry: "cart")
            let entry = "\(root)/dev/v\(CSBakedCartridgeRegistryVersion)/nightly/\(name)/1.0.0/cart"
            try "#!/bin/sh\n\(does)\n".write(toFile: entry, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: entry)
        }
        let silent: Set<String> = ["silent-a", "silent-b", "silent-c", "silent-d"]
        for name in silent {
            try place(name, "exec sleep 300")
        }
        try place("ends", "exit 3")

        let limit: TimeInterval = 2
        let began = Date()
        let found = try discoverCartridges(root, identity: nightlyDevIdentity(), limit: limit)
        XCTAssertLessThan(Date().timeIntervalSince(began), limit * 3, "waited for together")
        XCTAssertEqual(found.count, 5)
        for cartridge in found {
            guard case .incompatible(_, let id, _, _, _, _, _, let error) = cartridge else {
                return XCTFail("none of them runs: \(cartridge)")
            }
            XCTAssertEqual(error.kind, .handshakeFailed)
            let stopped = error.message.contains("did not greet its host within 2 s, so it was stopped")
            XCTAssertEqual(stopped, silent.contains(id), "\(id): \(error.message)")
        }
    }

    // MARK: - What a host's owner knows

    /// A policy a test states, which notes who is greeted, and with how many
    /// others at once.
    private final class StatedPolicy: DiscoveryPolicy, GreetingWatch, @unchecked Sendable {
        var copies: [String: String] = [:]
        var quarantine: [String: String] = [:]
        var disabledIds: [String: String] = [:]
        var listings: [String: Listing] = [:]
        var alone: Set<String> = []
        private let lock = NSLock()
        private var now = 0
        private(set) var most = 0
        /// How many starts go on.
        var goOn: Int { lock.withLock { now } }
        private(set) var greetedIds: [String] = []

        func copyOfOwn(_ cartridge: FoundCartridge) -> String? { copies[cartridge.id] }
        func quarantined(_ cartridge: FoundCartridge, entryPoint: String) -> String? { quarantine[cartridge.id] }
        func disabled(_ cartridge: FoundCartridge) -> String? { disabledIds[cartridge.id] }
        func listing(_ cartridge: FoundCartridge) -> Listing { listings[cartridge.id] ?? .listed }
        private func id(_ entryPoint: String) -> String {
            (((entryPoint as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent as NSString).lastPathComponent
        }
        func greetsAlone(_ entryPoint: String) -> Bool { alone.contains(id(entryPoint)) }
        func greets(_ entryPoint: String) {
            lock.lock()
            defer { lock.unlock() }
            now += 1
            most = max(most, now)
            greetedIds.append(id(entryPoint))
            if alone.contains(id(entryPoint)) { XCTAssertEqual(now, 1, "\(entryPoint) is greeted alone") }
        }
        func greeted(_ entryPoint: String) { lock.lock(); now -= 1; lock.unlock() }
    }

    /// Lay a dev cartridge `name` down whose entry does what `does` says, and
    /// notes each start in a file beside the tree.
    private func place(_ name: String, in root: String, _ does: String = "", folder: String? = nil, version: String = "1.0.0") throws {
        let json = devCartridgeJSON("nightly", 1).replacingOccurrences(of: "\"name\":\"cart\"", with: "\"name\":\"\(name)\"")
            .replacingOccurrences(of: "\"version\":\"1.0.0\"", with: "\"version\":\"\(version)\"")
        // As an installer lays it: the record is another file each time.
        let dir = self.version(folder ?? name, version, in: root)
        try? FileManager.default.removeItem(atPath: dir)
        try installFixture(root: root, slug: "dev", channelFolder: "nightly", name: folder ?? name, version: version, cartridgeJSON: json, entry: "cart")
        let entry = "\(dir)/cart"
        try "#!/bin/sh\necho \(name) >> '\(root)-starts'\n\(does)\n".write(toFile: entry, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: entry)
    }

    private func starts(_ root: String) -> [String] {
        ((try? String(contentsOfFile: "\(root)-starts", encoding: .utf8)) ?? "").split(separator: "\n").map(String.init).sorted()
    }

    private var greeter: String {
        let bundle = Bundle.allBundles.first { $0.bundlePath.hasSuffix(".xctest") }!
        return "exec '\(bundle.bundleURL.deletingLastPathComponent().appendingPathComponent("capdag-lifecycle-cartridge").path)'"
    }

    /// What a cartridge's script waits with, until the test says to go on. It ends with
    /// the test's process, so that a test that fails or is cut off leaves none behind.
    private func waits(for root: String) -> String {
        "while ! [ -e '\(root)-go' ]; do kill -0 $PPID 2>/dev/null || exit; sleep 0.02; done"
    }

    // TEST25229: a cartridge that is a copy of the app's own, quarantined, disabled, not listed, or held back for want of an answer is never started, and says its policy's words under its own kind, while one nobody refuses is greeted and attached with its caps and its hash
    func test25229_whatIsRefusedBeforeAGreetingIsNeverStarted() throws {
        let root = try makeTempRoot()
        defer { for path in [root, "\(root)-starts"] { try? FileManager.default.removeItem(atPath: path) } }
        for name in ["copied", "crashed", "disabled", "unlisted", "unanswered", "runs"] { try place(name, in: root, greeter) }
        let policy = StatedPolicy()
        policy.copies["copied"] = "the app brings it"
        policy.quarantine["crashed"] = "it crashed its host"
        policy.disabledIds["disabled"] = "its operator disabled it"
        policy.listings["unlisted"] = .notListed("its registry does not list it")
        policy.listings["unanswered"] = .noAnswer("its registry was not asked")

        let roster = Roster.of(try discoverCartridges(root, identity: nightlyDevIdentity(), policy: policy))
        XCTAssertEqual(starts(root), ["runs"])
        let said = Dictionary(uniqueKeysWithValues: roster.refused.map(\.record).map { ($0.id, $0.attachmentError!) })
        XCTAssertEqual(said.mapValues(\.kind), [
            "copied": .duplicate, "crashed": .quarantined, "disabled": .disabled, "unlisted": .notListed, "unanswered": .registryUnverified,
        ])
        XCTAssertEqual(said["unanswered"]?.message, "its registry was not asked")
        let runs = try XCTUnwrap(roster.attached.first)
        XCTAssertEqual(roster.attached.count, 1)
        XCTAssertFalse(runs.capGroups.flatMap(\.caps).isEmpty)
        XCTAssertEqual(runs.address.sha256, try computeCartridgeDirectoryHash(atPath: runs.versionDir))
    }

    // TEST25230: a cartridge that has greeted is not started again by a later look, also once it is disabled, when its caps are still known; the same version with other bytes is; and one that failed to greet is tried again only when its failure is forgotten
    func test25230_oneThatHasGreetedIsNotStartedAgain() throws {
        let root = try makeTempRoot()
        defer { for path in [root, "\(root)-starts"] { try? FileManager.default.removeItem(atPath: path) } }
        try place("runs", in: root, greeter)
        try place("breaks", in: root, "exit 3")
        let greetings = Greetings()
        let policy = StatedPolicy()
        func look() throws -> Roster {
            Roster.of(try discoverCartridges(root, identity: nightlyDevIdentity(), policy: policy, greetings: greetings, watch: policy))
        }
        let first = try look()
        let second = try look()
        XCTAssertEqual(starts(root), ["breaks", "runs"])
        XCTAssertEqual(first.attached.map(\.address), second.attached.map(\.address))
        XCTAssertEqual(second.refused.map(\.record.attachmentError?.kind), [.handshakeFailed])
        XCTAssertEqual(second.refused.map(\.record.attachmentError), first.refused.map(\.record.attachmentError), "with the reason it had")
        greetings.forgetFailure(of: first.attached[0].address.sha256)
        _ = try look()
        XCTAssertEqual(starts(root), ["breaks", "runs"], "another's failure is not forgotten with it")
        greetings.forgetFailure(of: try XCTUnwrap(first.refused.first).record.sha256)
        _ = try look()
        greetings.forgetFailures()
        _ = try look()
        XCTAssertEqual(starts(root), ["breaks", "breaks", "breaks", "runs"])

        policy.disabledIds["runs"] = "disabled"
        let declared = try XCTUnwrap(try look().refused.first { $0.record.id == "runs" }).record.declaredCaps
        XCTAssertEqual(declared, first.attached[0].capGroups.flatMap { $0.caps.map(\.urn) })
        policy.disabledIds = [:]
        try place("runs", in: root, "# other bytes\n" + greeter)
        let third = try look()
        XCTAssertNotEqual(third.attached.map(\.address.sha256), first.attached.map(\.address.sha256))
        XCTAssertEqual(starts(root).filter { $0 == "runs" }.count, 2)
    }

    // TEST25231: eight cartridges are greeted together, and one that is to be greeted alone is started while no other is
    func test25231_eightTogetherAndSomeAlone() throws {
        let root = try makeTempRoot()
        defer { for path in [root, "\(root)-starts"] { try? FileManager.default.removeItem(atPath: path) } }
        for number in 0..<12 { try place("cart\(number)", in: root, "sleep 0.5") }
        let policy = StatedPolicy()
        policy.alone = ["cart3", "cart7"]
        XCTAssertEqual(try discoverCartridges(root, identity: nightlyDevIdentity(), policy: policy, watch: policy).count, 12)
        XCTAssertEqual(policy.most, 8)
        XCTAssertEqual(policy.greetedIds.prefix(2).sorted(), ["cart3", "cart7"])
        XCTAssertEqual(starts(root).count, 12)
    }

    // TEST25232: a copy of an installed cartridge in a folder of another name is a duplicate that names both folders, and the original is attached; the same folder name with no original is misplaced
    func test25232_aCopyUnderAnotherNameIsSaidToBeOne() throws {
        let root = try makeTempRoot()
        defer { for path in [root, "\(root)-starts"] { try? FileManager.default.removeItem(atPath: path) } }
        try place("runs", in: root, greeter)
        try place("runs", in: root, greeter, folder: "runs-again")
        let roster = Roster.of(try discoverCartridges(root, identity: nightlyDevIdentity()))
        XCTAssertEqual(roster.attached.map { (($0.versionDir as NSString).deletingLastPathComponent as NSString).lastPathComponent }, ["runs"])
        let copy = try XCTUnwrap(roster.refused.first?.record.attachmentError)
        XCTAssertEqual(copy.kind, .duplicate)
        for folder in ["/runs/1.0.0", "/runs-again/1.0.0"] { XCTAssertTrue(copy.message.contains(folder), copy.message) }

        try FileManager.default.removeItem(atPath: "\(root)/dev/v\(CSBakedCartridgeRegistryVersion)/nightly/runs")
        let alone = Roster.of(try discoverCartridges(root, identity: nightlyDevIdentity()))
        XCTAssertEqual(alone.refused.map(\.record.attachmentError?.kind), [.misplaced])
    }

    // TEST25233: an answer of a registry says for good that it lists a version, and that it does not only when it was given after the cartridge was installed: an older one is no answer, and the cartridge is held back
    func test25233_anOldAnswerDoesNotSayNotListed() {
        func found(_ arrived: Int64?) -> FoundCartridge {
            FoundCartridge(versionDir: "/c", id: "c", channel: .release, registryURL: "https://r.example", version: "1", sha256: "a", arrivedUnixSeconds: arrived)
        }
        func said(_ listed: Bool, given: Int64, arrived: Int64?) -> Listing {
            Listing.of(listed: listed, givenAtUnixSeconds: given, for: found(arrived), notListed: "no", noAnswer: "not since")
        }
        XCTAssertEqual(said(true, given: 5, arrived: 10), .listed)
        XCTAssertEqual(said(true, given: 15, arrived: 10), .listed)
        XCTAssertEqual(said(false, given: 5, arrived: 10), .noAnswer("not since"))
        XCTAssertEqual(said(false, given: 10, arrived: 10), .noAnswer("not since"))
        XCTAssertEqual(said(false, given: 15, arrived: 10), .notListed("no"))
    }

    // TEST25249: a version folder with no record is looked past while another version is installed beside it, which goes on running, and alone it is refused and says that its record is missing
    func test25249_aVersionWithNoRecord() throws {
        let root = try makeTempRoot()
        defer { for path in [root, "\(root)-starts"] { try? FileManager.default.removeItem(atPath: path) } }
        try place("runs", in: root, greeter)
        let name = "\(root)/dev/v\(CSBakedCartridgeRegistryVersion)/nightly/runs"
        try FileManager.default.createDirectory(atPath: "\(name)/2.0.0", withIntermediateDirectories: true)
        XCTAssertEqual(Roster.of(try discoverCartridges(root, identity: nightlyDevIdentity())).attached.map(\.address.version), ["1.0.0"])
        try FileManager.default.removeItem(atPath: "\(name)/1.0.0")
        let alone = Roster.of(try discoverCartridges(root, identity: nightlyDevIdentity())).refused.map(\.record)
        XCTAssertEqual(alone.map(\.attachmentError?.kind), [.manifestInvalid])
        XCTAssertEqual(alone.map(\.id), ["runs"])
        XCTAssertTrue(alone.first?.attachmentError?.message.contains("\(name)/2.0.0 has no cartridge.json") == true)
    }

    // TEST25303: a cartridge whose record cannot be read is of the registry its folder is of, and never of its host's own
    func test25303_anUnreadableRecordIsOfItsFoldersRegistry() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try storeCharter(root: root, folder: cartridgesSlug)
        for slug in [cartridgesSlug, "dev"] {
            try installFixture(root: root, slug: slug, channelFolder: "nightly", name: "cart", version: "1.0.0", cartridgeJSON: "{", entry: "cart")
        }
        let host = DiscoveryIdentity(
            channel: .nightly, registryURL: "https://other.example.com/cartridges", fabricManifestVersion: 1,
            cartridgeRegistryVersion: CSBakedCartridgeRegistryVersion, bundle: .none("this directory is not a build's bundle"))
        let refused = Roster.of(try discoverCartridges(root, identity: host)).refused.map(\.record)
        XCTAssertEqual(refused.map(\.attachmentError?.kind), [.manifestInvalid, .manifestInvalid])
        XCTAssertEqual(Set(refused.map(\.registryURL)), [cartridgesAnchor, nil])
    }

    // TEST25113: a cartridge whose entry lies outside its version folder, by its path or through a link, is refused and never started: its hash would not cover the program that runs
    func test25113_anEntryOutsideItsFolderIsNeverStarted() throws {
        let root = try makeTempRoot()
        let outside = "\(root)-outside"
        defer { for path in [root, outside, "\(root)-starts"] { try? FileManager.default.removeItem(atPath: path) } }
        try "#!/bin/sh\necho outside >> '\(root)-starts'\n".write(toFile: outside, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: outside)
        func dir(_ name: String) -> String { "\(root)/dev/v\(CSBakedCartridgeRegistryVersion)/nightly/\(name)/1.0.0" }
        for name in ["linked", "pathed"] { try place(name, in: root) }
        try FileManager.default.removeItem(atPath: dir("linked") + "/cart")
        try FileManager.default.createSymbolicLink(atPath: dir("linked") + "/cart", withDestinationPath: outside)
        let record = dir("pathed") + "/cartridge.json"
        let up = "../../../../../../\((outside as NSString).lastPathComponent)"
        try String(contentsOfFile: record, encoding: .utf8)
            .replacingOccurrences(of: "\"entry\":\"cart\"", with: "\"entry\":\"\(up)\"")
            .write(toFile: record, atomically: true, encoding: .utf8)
        let refused = Roster.of(try discoverCartridges(root, identity: nightlyDevIdentity())).refused.map(\.record)
        XCTAssertEqual(refused.map(\.attachmentError?.kind), [.manifestInvalid, .manifestInvalid])
        for cartridge in refused {
            XCTAssertTrue(cartridge.attachmentError?.message.contains("escapes version directory") == true, cartridge.attachmentError?.message ?? "")
        }
        XCTAssertEqual(starts(root), [])
    }

    // MARK: - Greeting beside the looks

    private func version(_ name: String, _ version: String, in root: String) -> String {
        "\(root)/dev/v\(CSBakedCartridgeRegistryVersion)/nightly/\(name)/\(version)"
    }

    private func eventually(_ what: String, _ holds: () throws -> Bool, line: UInt = #line) rethrows {
        let end = Date().addingTimeInterval(15)
        while try !holds() {
            guard Date() < end else { return XCTFail("never: \(what)", line: line) }
            Thread.sleep(forTimeInterval: 0.01)
        }
    }

    /// What was logged.
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var held: [String] = []
        func add(_ line: String) { lock.withLock { held.append(line) } }
        var lines: [String] { lock.withLock { held } }
    }

    /// A host's owner: its picture, and the greeter that changes it.
    private final class Owner: @unchecked Sendable {
        let root: String
        let identity: DiscoveryIdentity
        let greetings: Greetings
        let policy: StatedPolicy
        private let lock = NSLock()
        private var held: Bifaci.Picture?
        private var endedStorage: [String] = []
        private(set) var greeter: Greeter!

        init(_ root: String, _ identity: DiscoveryIdentity, greetings: Greetings = Greetings(), policy: StatedPolicy = StatedPolicy(), limit: TimeInterval = 60) {
            (self.root, self.identity, self.greetings, self.policy) = (root, identity, greetings, policy)
            greeter = Greeter(greetings: greetings, watch: policy, limit: limit) { [weak self] one, end in
                // A greeting may outlast the test that began it.
                guard let self else { return }
                self.lock.withLock {
                    self.greeter.release(one)
                    switch end {
                    case .kept(let sha256):
                        self.endedStorage.append("kept")
                        self.held?.decide(one, sha256: sha256, policy: policy, greetings: greetings)
                    case .replaced: self.endedStorage.append("replaced")
                    }
                }
            }
        }

        var picture: Bifaci.Picture { lock.withLock { held! } }
        var ended: [String] { lock.withLock { endedStorage } }

        /// Look, and greet who has to.
        /// `meanwhile`: what happens once the look has read the folders, and before
        /// its picture is taken.
        func look(runs: @escaping (CartridgeAddress) -> Bool = { _ in false }, meanwhile: () -> Void = {}) throws {
            let found = try Look.at(root, identity: identity, policy: policy, greetings: greetings)
            meanwhile()
            let before = lock.withLock { held }
            let formers = found.formers(before)
            lock.withLock {
                var new = found.picture(after: before, formers: formers, runs: runs)
                new.decide(policy: policy, greetings: greetings)
                held = new
                greeter.greet(new.toGreet)
            }
            picture.forgetGone(greetings)
        }

        var attached: [String] { picture.roster.attached.map { "\($0.address.id) \($0.address.version)" }.sorted() }
        var refused: [String: CartridgeAttachmentErrorKind] {
            Dictionary(uniqueKeysWithValues: picture.roster.refused.map { ($0.record.id, $0.record.attachmentError!.kind) })
        }
    }

    // TEST25254: how greetings ended is kept in the folder a host gives, and the next process reads it: what was said and what failed, by the bytes, the entry and the interpreter; what is forgotten is gone from the file too
    func test25254_greetingsAreKeptForTheNextProcess() throws {
        let folder = URL(fileURLWithPath: try makeTempRoot())
        defer { try? FileManager.default.removeItem(at: folder) }
        let key = GreetingKey(sha256: "aa", entry: "bin/cart", interpreter: nil)
        let scripted = GreetingKey(sha256: "aa", entry: "cart.py", interpreter: "/usr/bin/python3")
        let broken = GreetingKey(sha256: "bb", entry: "cart", interpreter: nil)
        let group = CapGroup(name: "default", caps: [identityCapDefinition()], adapterUrns: ["media:ext=txt"])
        func open() -> Greetings { Greetings(keptIn: folder) { XCTFail($0) } }
        let first = open()
        first.keep(key, .said([group]))
        first.keep(scripted, .said([]))
        first.keep(broken, .failed(message: "it ended", atUnixSeconds: 7))

        let file = folder.appendingPathComponent("cartridge-greetings.json")
        let written = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertEqual(written["format"] as? Int, 1)
        let rows = try XCTUnwrap(written["greetings"] as? [[String: Any]])
        XCTAssertEqual(rows.map { $0["entry"] as? String }, ["bin/cart", "cart.py", "cart"])
        XCTAssertTrue(rows[0]["interpreter"] is NSNull, "said to be none, and not left out")
        XCTAssertEqual(((rows[0]["greeted"] as? [String: Any])?["cap_groups"] as? [[String: Any]])?.count, 1)
        XCTAssertNil(rows[0]["failed"])
        XCTAssertEqual((rows[2]["failed"] as? [String: Any])?["at_unix_seconds"] as? Int, 7)

        let next = open()
        guard case .said(let said) = next.of(key), case .said(let none) = next.of(scripted),
              case .failed("it ended", 7) = next.of(broken) else { return XCTFail("the next process knows them") }
        XCTAssertEqual(said, [group])
        XCTAssertEqual(none, [])
        XCTAssertNil(next.of(GreetingKey(sha256: "aa", entry: "bin/cart", interpreter: "/usr/bin/python3")))
        next.forgetFailures()
        next.retain(["bb"])
        let (began, late) = (next.now, GreetingKey(sha256: "dd", entry: "cart", interpreter: nil))
        next.keep(late, .said([]))
        next.retain(["bb"], since: began)
        XCTAssertNotNil(next.of(late), "a look that began before it was kept does not forget it")
        next.retain(["bb"])
        XCTAssertNil(next.of(late))
        XCTAssertNil(open().of(broken))
        XCTAssertNil(open().of(key))
    }

    // TEST25255: a file of greetings that cannot be read, is of another format or contradicts itself is said in the log, naming it, and begun anew
    func test25255_aFileThatCannotBeReadIsBegunAnew() throws {
        let folder = URL(fileURLWithPath: try makeTempRoot())
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent(Greetings.fileName)
        let one = #"{"sha256":"aa","entry":"c","interpreter":null,"failed":{"message":"m","at_unix_seconds":1}}"#
        for (written, why) in [
            ("no json", "cannot be read"), (#"{"format":2,"greetings":[]}"#, "format 2"), (#"{"format":1}"#, "greetings"),
            (#"{"format":1,"greetings":[{"sha256":"aa","entry":"c","interpreter":null}]}"#, "exactly one"),
            (#"{"format":1,"greetings":[\#(one),\#(one)]}"#, "twice"),
        ] {
            try Data(written.utf8).write(to: file)
            let log = Log()
            let greetings = Greetings(keptIn: folder) { log.add($0) }
            XCTAssertEqual(log.lines.count, 1, written)
            XCTAssertTrue(log.lines.allSatisfy { $0.contains(file.path) && $0.contains(why) }, "\(log.lines)")
            let key = GreetingKey(sha256: "aa", entry: "c", interpreter: nil)
            XCTAssertNil(greetings.of(key))
            greetings.keep(key, .said([]))
            guard case .said = Greetings(keptIn: folder, log: { XCTFail($0) }).of(key) else { return XCTFail("it is written anew") }
        }
    }

    // TEST25256: a look starts nobody and is over at once: one that never greets holds back itself alone, another is attached as soon as it has greeted, no later look starts the silent one a second time, and it is refused once its time is over, until its failure is forgotten
    func test25256_oneThatNeverGreetsHoldsBackItselfAlone() throws {
        let root = try makeTempRoot()
        defer { for path in [root, "\(root)-starts"] { try? FileManager.default.removeItem(atPath: path) } }
        try place("runs", in: root, greeter)
        try place("silent", in: root, "exec sleep 300")
        let owner = Owner(root, nightlyDevIdentity(), limit: 3)
        let began = Date()
        try owner.look()
        XCTAssertLessThan(Date().timeIntervalSince(began), 1.5)
        XCTAssertEqual(owner.refused["silent"], .awaitsGreeting)
        XCTAssertEqual(
            owner.picture.roster.refused.first { $0.record.id == "silent" }?.record.attachmentError?.message,
            "It is being started for the first time, to see what it can do.")
        eventually("the sound one is attached") { owner.attached == ["runs 1.0.0"] }
        XCTAssertEqual(owner.refused, ["silent": .awaitsGreeting])
        try owner.look()
        XCTAssertEqual(owner.attached, ["runs 1.0.0"])
        eventually("the silent one is given up") { owner.refused == ["silent": .handshakeFailed] }
        try owner.look()
        XCTAssertEqual(starts(root), ["runs", "silent"])
        XCTAssertEqual(owner.refused, ["silent": .handshakeFailed])

        owner.greetings.forgetFailures()
        try owner.look()
        XCTAssertEqual(owner.refused, ["silent": .handshakeFailed], "it stays refused while it is tried again")
        eventually("it is tried again") { self.starts(root) == ["runs", "silent", "silent"] }
        XCTAssertEqual(owner.attached, ["runs 1.0.0"])
    }

    // TEST25257: what was attached of a cartridge goes on standing in its place while an update has not greeted, and the update takes its place as soon as it has; one that does not greet is then refused
    func test25257_theVersionBeforeStandsUntilItsUpdateIsDecided() throws {
        let root = try makeTempRoot()
        defer { for path in [root, "\(root)-starts", "\(root)-go"] { try? FileManager.default.removeItem(atPath: path) } }
        func update(to number: String, _ does: String) throws {
            try place("runs", in: root, "# \(number)\n" + does, version: number)
        }
        try place("runs", in: root, greeter)
        let owner = Owner(root, nightlyDevIdentity())
        try owner.look()
        eventually("it is attached") { owner.attached == ["runs 1.0.0"] }
        try update(to: "2.0.0", "\(waits(for: root))\n" + greeter)
        try owner.look()
        XCTAssertEqual(owner.picture.toGreet.map(\.versionDir), [version("runs", "2.0.0", in: root)])
        XCTAssertEqual(owner.attached, ["runs 1.0.0"])
        XCTAssertEqual(owner.picture.roster.attached.first?.replaced, false, "its folder holds its bytes, so it can be started")
        XCTAssertEqual(owner.refused, [:], "one cartridge is one row")
        try owner.look()
        XCTAssertEqual(owner.attached, ["runs 1.0.0"], "at each later look too")
        try Data().write(to: URL(fileURLWithPath: "\(root)-go"))
        eventually("the update takes its place") { owner.attached == ["runs 2.0.0"] }

        try update(to: "3.0.0", "sleep 0.5; exit 3")
        try owner.look()
        XCTAssertEqual(owner.attached, ["runs 2.0.0"])
        eventually("the one that did not greet is refused") { owner.refused == ["runs": .handshakeFailed] }
        XCTAssertEqual(owner.attached, [])
    }

    // TEST25259: after a restart a known cartridge is attached without being started, and a disabled one that greeted once is named for what it reads
    func test25259_afterARestartAKnownCartridgeIsNotStarted() throws {
        let root = try makeTempRoot()
        let folder = URL(fileURLWithPath: try makeTempRoot())
        defer { for path in [root, "\(root)-starts", folder.path] { try? FileManager.default.removeItem(atPath: path) } }
        try place("runs", in: root, greeter)
        try place("unwanted", in: root, greeter)
        let before = Owner(root, nightlyDevIdentity(), greetings: Greetings(keptIn: folder) { XCTFail($0) })
        try before.look()
        eventually("both greet") { before.attached.count == 2 }

        let after = Owner(root, nightlyDevIdentity(), greetings: Greetings(keptIn: folder) { XCTFail($0) })
        after.policy.disabledIds["unwanted"] = "disabled"
        try after.look()
        XCTAssertEqual(after.attached, ["runs 1.0.0"])
        XCTAssertEqual(after.picture.roster.attached.first?.capGroups, before.picture.roster.attached.first?.capGroups)
        XCTAssertEqual(after.picture.roster.refused.first?.record.declaredCaps.isEmpty, false)
        XCTAssertEqual(starts(root), ["runs", "unwanted"])

        try FileManager.default.removeItem(atPath: (version("runs", "1.0.0", in: root) as NSString).deletingLastPathComponent)
        let gone = before.picture.roster.attached.first { $0.address.id == "runs" }!.address.sha256
        XCTAssertFalse(after.greetings.declared(gone).isEmpty)
        try after.look()
        XCTAssertTrue(after.greetings.declared(gone).isEmpty, "what no installed version has is dropped")
        XCTAssertFalse(after.greetings.declared(after.picture.found[0].address.sha256).isEmpty)
    }

    // TEST25265: a cartridge that writes a new file into its folder at every start is greeted once, and is attached under the hash its folder has since: no later look finds it unknown
    func test25265_oneThatWritesBesideItselfIsGreetedOnce() throws {
        let root = try makeTempRoot()
        defer { for path in [root, "\(root)-starts"] { try? FileManager.default.removeItem(atPath: path) } }
        try place("writes", in: root, "date > \"$(dirname \"$0\")/log-$$\"\n" + greeter)
        let owner = Owner(root, nightlyDevIdentity())
        try owner.look()
        eventually("it is attached") { owner.attached == ["writes 1.0.0"] }
        XCTAssertEqual(
            owner.picture.roster.attached.first?.address.sha256,
            try computeCartridgeDirectoryHash(atPath: version("writes", "1.0.0", in: root)))
        for _ in 0..<3 {
            try owner.look()
            XCTAssertEqual(owner.attached, ["writes 1.0.0"])
        }
        XCTAssertEqual(owner.ended, ["kept"])
        XCTAssertEqual(starts(root), ["writes"])
    }

    // TEST25271: what a cartridge said is not kept when another install was laid down in its folder meanwhile: the new one is greeted itself
    func test25271_anInstallDuringAGreetingIsNotKnownByTheFormersWord() throws {
        let root = try makeTempRoot()
        defer { for path in [root, "\(root)-starts", "\(root)-go"] { try? FileManager.default.removeItem(atPath: path) } }
        try place("one", in: root, "\(waits(for: root))\n" + greeter)
        let owner = Owner(root, nightlyDevIdentity())
        try owner.look()
        eventually("it is being greeted") { self.starts(root) == ["one"] }
        try place("one", in: root, "exit 3")
        try Data().write(to: URL(fileURLWithPath: "\(root)-go"))
        eventually("its greeting ends") { owner.ended == ["replaced"] }
        XCTAssertEqual(owner.refused, ["one": .awaitsGreeting])
        try owner.look()
        eventually("the new one is heard itself") { owner.refused == ["one": .handshakeFailed] }
        XCTAssertEqual(starts(root), ["one", "one"])
    }

    // TEST25272: no more than eight are greeted at once, and one that still waits for its turn when it is disabled is never started
    func test25272_oneDisabledWhileItWaitsForItsTurnIsNotStarted() throws {
        let root = try makeTempRoot()
        defer { for path in [root, "\(root)-starts", "\(root)-go"] { try? FileManager.default.removeItem(atPath: path) } }
        for number in 0..<8 { try place("held\(number)", in: root, waits(for: root)) }
        try place("waits", in: root, greeter)
        try place("waits-too", in: root, greeter)
        let owner = Owner(root, nightlyDevIdentity())
        try owner.look()
        eventually("eight are under way") { self.starts(root).count == 8 }
        owner.policy.disabledIds["waits"] = "disabled"
        try owner.look()
        XCTAssertEqual(starts(root).count, 8)
        try Data().write(to: URL(fileURLWithPath: "\(root)-go"))
        eventually("the other has its turn") { owner.attached == ["waits-too 1.0.0"] }
        eventually("all have ended") { owner.ended.count == 9 }
        XCTAssertFalse(starts(root).contains("waits"))
        XCTAssertEqual(owner.refused["waits"], .disabled)
    }

    // TEST25273: one that is disabled while it is greeted is refused when its greeting ends, by what its host's owner says then, and what it said is known
    func test25273_aGreetingIsDecidedByWhatIsSaidThen() throws {
        let root = try makeTempRoot()
        defer { for path in [root, "\(root)-starts", "\(root)-go"] { try? FileManager.default.removeItem(atPath: path) } }
        try place("one", in: root, "\(waits(for: root))\n" + greeter)
        let owner = Owner(root, nightlyDevIdentity())
        try owner.look()
        eventually("it is being greeted") { self.starts(root) == ["one"] }
        owner.policy.disabledIds["one"] = "disabled"
        try Data().write(to: URL(fileURLWithPath: "\(root)-go"))
        eventually("its greeting ends") { owner.ended == ["kept"] }
        XCTAssertEqual(owner.refused, ["one": .disabled])
        XCTAssertEqual(owner.picture.roster.refused.first?.record.declaredCaps.isEmpty, false)

        // So it is for a look that found it disabled, and read the folder before its
        // greeting ended.
        try FileManager.default.removeItem(atPath: "\(root)-go")
        try place("two", in: root, "\(waits(for: root))\n" + greeter)
        try owner.look()
        eventually("the other is being greeted") { self.starts(root) == ["one", "two"] }
        owner.policy.disabledIds["two"] = "disabled"
        try owner.look(meanwhile: {
            FileManager.default.createFile(atPath: "\(root)-go", contents: nil)
            eventually("its greeting ends") { owner.ended == ["kept", "kept"] }
        })
        XCTAssertEqual(owner.refused, ["one": .disabled, "two": .disabled])
        XCTAssertTrue(owner.picture.roster.refused.allSatisfy { !$0.record.declaredCaps.isEmpty })
    }

    // TEST25310: a cartridge that writes into its folder as it starts, and greets later than several looks take, is started once: it is the install that is under way, whatever bytes a look finds there; a sound one installed meanwhile is used at once; a look that read the folder before the greeting ended and hands its picture over after it finds it decided; so it is with one that never greets
    func test25310_oneThatWritesAsItGreetsIsStartedOnce() throws {
        for greets in [true, false] {
            let root = try makeTempRoot()
            defer { for path in [root, "\(root)-starts", "\(root)-go"] { try? FileManager.default.removeItem(atPath: path) } }
            let dir = version("writes", "1.0.0", in: root)
            try place("writes", in: root, """
            date > '\(dir)/first'
            \(waits(for: root))
            date > '\(dir)/second'
            \(greets ? greeter : "exit 3")
            """)
            let before = try computeCartridgeDirectoryHash(atPath: dir)
            let owner = Owner(root, nightlyDevIdentity())
            try owner.look()
            try eventually("it has written") { try computeCartridgeDirectoryHash(atPath: dir) != before }
            try place("sound", in: root, greeter)
            for _ in 0..<4 {
                try owner.look()
                eventually("the sound one is used") { owner.attached == ["sound 1.0.0"] }
                XCTAssertEqual(owner.refused, ["writes": .awaitsGreeting])
                XCTAssertEqual(owner.policy.goOn, 1, "one place")
            }
            try owner.look(meanwhile: {
                FileManager.default.createFile(atPath: "\(root)-go", contents: nil)
                eventually("its greeting ends") { owner.ended.count == 2 }
            })
            for _ in 0..<3 {
                XCTAssertEqual(owner.attached, greets ? ["sound 1.0.0", "writes 1.0.0"] : ["sound 1.0.0"])
                XCTAssertEqual(owner.refused, greets ? [:] : ["writes": .handshakeFailed])
                XCTAssertEqual(
                    owner.picture.cartridges.first { $0.address.id == "writes" }?.address.sha256, try computeCartridgeDirectoryHash(atPath: dir))
                try owner.look()
            }
            XCTAssertEqual(starts(root), ["sound", "writes"], "one process each")
            XCTAssertEqual(owner.policy.goOn, 0)
        }
    }

    // TEST25311: an install that lands in the folder while the one before it is being greeted is another, though its bytes are the same: it is started at once and used, and the end of the other decides nothing of it
    func test25311_anInstallThatLandsWhileAnotherGreetsWaitsForNothing() throws {
        let root = try makeTempRoot()
        defer { for path in [root, "\(root)-starts", "\(root)-go"] { try? FileManager.default.removeItem(atPath: path) } }
        let does = "[ -e '\(root)-go' ] || exec sleep 100\n" + greeter
        try place("one", in: root, does)
        let owner = Owner(root, nightlyDevIdentity(), limit: 4)
        try owner.look()
        eventually("it is being greeted") { self.starts(root) == ["one"] }
        try Data().write(to: URL(fileURLWithPath: "\(root)-go"))
        try place("one", in: root, does)
        try owner.look()
        eventually("the new one is used") { owner.attached == ["one 1.0.0"] }
        XCTAssertEqual(owner.policy.goOn, 1, "the one before it is still being greeted")
        XCTAssertEqual(owner.ended, ["kept"])
        eventually("that one ends") { owner.ended == ["kept", "replaced"] }
        try owner.look()
        XCTAssertEqual(owner.attached, ["one 1.0.0"])
        XCTAssertEqual(starts(root), ["one", "one"])
    }

    // TEST25316: a cartridge that has greeted and writes beside itself later stays what it is, attached, disabled and while an update stands to be greeted: no look starts it, and its name is the one it was decided under; the next process on the same data knows it by the bytes it has then; another program under the same record is another install, and is greeted
    func test25316_oneThatWritesBesideItselfLaterStaysWhatItIs() throws {
        let root = try makeTempRoot()
        let folder = URL(fileURLWithPath: "\(root)-kept")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { for path in [root, "\(root)-starts", folder.path] { try? FileManager.default.removeItem(atPath: path) } }
        let dir = version("serves", "1.0.0", in: root)
        try place("serves", in: root, greeter)
        let owner = Owner(root, nightlyDevIdentity(), greetings: Greetings(keptIn: folder) { XCTFail($0) })
        try owner.look()
        eventually("it is attached") { owner.attached == ["serves 1.0.0"] }
        func its() -> CartridgeAddress? { owner.picture.cartridges.first?.address }
        let address = its()
        for turn in 0..<3 {
            try Data("\(turn)".utf8).write(to: URL(fileURLWithPath: "\(dir)/log-\(turn)"))
            owner.policy.disabledIds["serves"] = turn == 1 ? "disabled" : nil
            try owner.look()
            XCTAssertEqual(its(), address)
            XCTAssertEqual(owner.attached, turn == 1 ? [] : ["serves 1.0.0"])
        }
        XCTAssertNotEqual(address?.sha256, try computeCartridgeDirectoryHash(atPath: dir))

        let next = Owner(root, nightlyDevIdentity(), greetings: Greetings(keptIn: folder) { XCTFail($0) })
        try next.look()
        XCTAssertEqual(next.attached, ["serves 1.0.0"], "known to the next process")
        try Data("more".utf8).write(to: URL(fileURLWithPath: "\(dir)/log-more"))
        try next.look()
        XCTAssertEqual(next.attached, ["serves 1.0.0"], "and it stays what it is there too")
        XCTAssertEqual(starts(root), ["serves"])

        try place("serves", in: root, "exec sleep 100", version: "2.0.0")
        try owner.look()
        XCTAssertEqual(owner.picture.roster.attached.map(\.address), [address].compactMap { $0 })
        XCTAssertEqual(owner.picture.roster.attached.first?.replaced, false, "its folder holds it")
        try FileManager.default.removeItem(atPath: version("serves", "2.0.0", in: root))

        try "#!/bin/sh\necho serves >> '\(root)-starts'\nexit 3\n".write(toFile: "\(dir)/cart", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: "\(dir)/cart")
        try next.look()
        eventually("another program is heard itself") { next.refused == ["serves": .handshakeFailed] }
    }
}
