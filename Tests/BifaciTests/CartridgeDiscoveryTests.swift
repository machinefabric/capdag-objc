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
    private final class StatedPolicy: DiscoveryPolicy, @unchecked Sendable {
        var copies: [String: String] = [:]
        var quarantine: [String: String] = [:]
        var disabledIds: [String: String] = [:]
        var listings: [String: Listing] = [:]
        var alone: Set<String> = []
        private let lock = NSLock()
        private var now = 0
        private(set) var most = 0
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
    private func place(_ name: String, in root: String, _ does: String = "", folder: String? = nil) throws {
        let json = devCartridgeJSON("nightly", 1).replacingOccurrences(of: "\"name\":\"cart\"", with: "\"name\":\"\(name)\"")
        try installFixture(root: root, slug: "dev", channelFolder: "nightly", name: folder ?? name, version: "1.0.0", cartridgeJSON: json, entry: "cart")
        let entry = "\(root)/dev/v\(CSBakedCartridgeRegistryVersion)/nightly/\(folder ?? name)/1.0.0/cart"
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
        let said = Dictionary(uniqueKeysWithValues: roster.refused.map { ($0.id, $0.attachmentError!) })
        XCTAssertEqual(said.mapValues(\.kind), [
            "copied": .duplicate, "crashed": .quarantined, "disabled": .disabled, "unlisted": .notListed, "unanswered": .registryUnverified,
        ])
        XCTAssertEqual(said["unanswered"]?.message, "its registry was not asked")
        let runs = try XCTUnwrap(roster.attached.first)
        XCTAssertEqual(roster.attached.count, 1)
        XCTAssertFalse(runs.capGroups.flatMap(\.caps).isEmpty)
        XCTAssertEqual(runs.address.sha256, try computeCartridgeDirectoryHash(atPath: runs.versionDir))
    }

    // TEST25230: a cartridge that has greeted is not started again by a later look, also once it is disabled, when its caps are still known; the same version with other bytes is, and so is one that failed to greet
    func test25230_oneThatHasGreetedIsNotStartedAgain() throws {
        let root = try makeTempRoot()
        defer { for path in [root, "\(root)-starts"] { try? FileManager.default.removeItem(atPath: path) } }
        try place("runs", in: root, greeter)
        try place("breaks", in: root, "exit 3")
        let greetings = Greetings()
        let policy = StatedPolicy()
        func look() throws -> Roster {
            Roster.of(try discoverCartridges(root, identity: nightlyDevIdentity(), policy: policy, greetings: greetings))
        }
        let first = try look()
        let second = try look()
        XCTAssertEqual(starts(root), ["breaks", "breaks", "runs"])
        XCTAssertEqual(first.attached.map(\.address), second.attached.map(\.address))
        XCTAssertEqual(second.refused.map(\.attachmentError?.kind), [.handshakeFailed])

        policy.disabledIds["runs"] = "disabled"
        let declared = try XCTUnwrap(try look().refused.first { $0.id == "runs" }).declaredCaps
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
        XCTAssertEqual(try discoverCartridges(root, identity: nightlyDevIdentity(), policy: policy).count, 12)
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
        let copy = try XCTUnwrap(roster.refused.first?.attachmentError)
        XCTAssertEqual(copy.kind, .duplicate)
        for folder in ["/runs/1.0.0", "/runs-again/1.0.0"] { XCTAssertTrue(copy.message.contains(folder), copy.message) }

        try FileManager.default.removeItem(atPath: "\(root)/dev/v\(CSBakedCartridgeRegistryVersion)/nightly/runs")
        let alone = Roster.of(try discoverCartridges(root, identity: nightlyDevIdentity()))
        XCTAssertEqual(alone.refused.map(\.attachmentError?.kind), [.misplaced])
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
        let alone = Roster.of(try discoverCartridges(root, identity: nightlyDevIdentity())).refused
        XCTAssertEqual(alone.map(\.attachmentError?.kind), [.manifestInvalid])
        XCTAssertEqual(alone.map(\.id), ["runs"])
        XCTAssertTrue(alone.first?.attachmentError?.message.contains("\(name)/2.0.0 has no cartridge.json") == true)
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
        let refused = Roster.of(try discoverCartridges(root, identity: nightlyDevIdentity())).refused
        XCTAssertEqual(refused.map(\.attachmentError?.kind), [.manifestInvalid, .manifestInvalid])
        for cartridge in refused {
            XCTAssertTrue(cartridge.attachmentError?.message.contains("escapes version directory") == true, cartridge.attachmentError?.message ?? "")
        }
        XCTAssertEqual(starts(root), [])
    }
}
