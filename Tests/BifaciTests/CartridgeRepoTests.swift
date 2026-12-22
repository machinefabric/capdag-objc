import XCTest
@testable import Bifaci

// =============================================================================
// CartridgeRepo Tests
//
// Mirrors the registry build tests and the host-compatibility resolution
// tests from `capdag/src/bifaci/cartridge_repo.rs`: TEST7400-7403, TEST7406-7408,
// TEST7461-7462, TEST1849-1853.
// =============================================================================

final class CartridgeRepoTests: XCTestCase {

    // MARK: - Helpers

    /// One platform build for fabric manifest `manifest` carrying a single
    /// native-format package, so a resolution test can assert exactly which
    /// package URL the host gets.
    private func buildForPlatform(_ platform: String, _ format: String, _ pkgName: String, _ manifest: UInt32, glibc: String? = nil) -> CartridgeBuild {
        CartridgeBuild(
            platform: platform,
            fabricManifestVersion: manifest,
            glibc: glibc ?? (platform.hasPrefix("linux-") ? "2.34" : nil),
            packages: [
                CartridgeDistributionInfo(
                    name: pkgName,
                    sha256: "deadbeef",
                    size: 4242,
                    url: "https://cartridges.machinefabric.com/\(pkgName)",
                    format: format
                )
            ]
        )
    }

    /// Construct a cartridge whose versions/platform-builds are fully
    /// specified. `versions` is given newest-first; `version` (the "latest"
    /// field) is set to the first entry.
    private func cartridgeWithVersions(
        _ id: String,
        _ versions: [(String, [(String, String, String, UInt32)])]
    ) -> CartridgeInfo {
        var versionMap: [String: CartridgeVersionData] = [:]
        var available: [String] = []
        for (ver, builds) in versions {
            available.append(ver)
            versionMap[ver] = CartridgeVersionData(
                releaseDate: "2026-02-07",
                changelog: [],
                minAppVersion: "",
                builds: builds.map { buildForPlatform($0.0, $0.1, $0.2, $0.3) },
                notesURL: nil
            )
        }
        let latest = versions.first?.0 ?? ""
        return CartridgeInfo(
            id: id,
            name: id,
            version: latest,
            teamID: "TEAM123",
            signedAt: "2026-02-07T00:00:00Z",
            versions: versionMap,
            availableVersions: available,
            channel: .release,
            registryURL: "https://example.com/cartridges"
        )
    }

    /// The data of version 1.2.3 of a cartridge with one build, written as
    /// `build` (JSON).
    private func versionWithBuild(_ build: String) throws -> CartridgeVersionData {
        let json = #"{"releaseDate": "2026-01-01", "builds": ["# + build + "]}"
        return try JSONDecoder().decode(CartridgeVersionData.self, from: Data(json.utf8))
    }

    /// What `validate` refused `data` with, as version 1.2.3 of pdfcartridge;
    /// "taken" when it refused nothing.
    private func refusal(_ data: CartridgeVersionData) -> String {
        do {
            try data.validate(cartridgeId: "pdfcartridge", version: "1.2.3")
            return "taken"
        } catch CartridgeRepoError.parseError(let message) {
            return message
        } catch {
            return "not a parse error: \(error)"
        }
    }

    // MARK: - packages[] alone (TEST7400-7403)

    // TEST7400: a build that declares no `packages[]` is refused, naming the cartridge, version, build and platform, whatever singular `package` it carries: nothing is installed from `package`.
    func test7400_aBuildWithoutPackagesIsRefusedWhateverPackageItCarries() throws {
        let onlyPackage = try versionWithBuild(#"""
            {"platform": "linux-x86_64", "fabricManifestVersion": 23, "glibc": "2.34",
             "package": {"name": "c-1.2.3.deb", "url": "https://x/c-1.2.3.deb", "sha256": "aa", "size": 1}}
            """#)
        XCTAssertNil(onlyPackage.builds[0].packages, "an absent packages[] is read as absent")
        XCTAssertNil(onlyPackage.builds[0].primaryPackage(), "the singular package is read by no one")
        XCTAssertEqual(refusal(onlyPackage), "Cartridge pdfcartridge v1.2.3: build[0] (linux-x86_64) declares no `packages`")
    }

    // TEST7401: a build whose `packages[]` is empty is refused, naming the cartridge, version, build and platform, whatever singular `package` it carries.
    func test7401_aBuildWithEmptyPackagesIsRefused() throws {
        let empty = try versionWithBuild(#"""
            {"platform": "darwin-arm64", "fabricManifestVersion": 23, "packages": [],
             "package": {"name": "c-1.2.3.pkg", "url": "https://x/c-1.2.3.pkg", "sha256": "aa", "size": 1}}
            """#)
        XCTAssertNil(empty.builds[0].primaryPackage(), "the singular package is read by no one")
        XCTAssertEqual(refusal(empty), "Cartridge pdfcartridge v1.2.3: build[0] (darwin-arm64) ships no packages")
    }

    // TEST7402: a build carrying both `packages[]` and the singular `package` is installed from `packages[]`, the host's native format first; the singular `package` is not read.
    func test7402_aBuildWithPackagesAndPackageUsesPackages() throws {
        let both = try versionWithBuild(#"""
            {"platform": "linux-x86_64", "fabricManifestVersion": 23, "glibc": "2.34",
             "package": {"name": "legacy.deb", "url": "https://x/legacy.deb", "sha256": "dead", "size": 1},
             "packages": [
                 {"name": "c.rpm", "url": "https://x/c.rpm", "sha256": "a", "size": 2, "format": "rpm"},
                 {"name": "c.deb", "url": "https://x/c.deb", "sha256": "b", "size": 3, "format": "deb"}
             ]}
            """#)
        XCTAssertEqual(refusal(both), "taken")
        XCTAssertEqual(both.builds[0].primaryPackage()?.name, "c.deb")
    }

    // TEST7403: a package that declares no `format` is refused, naming the cartridge, version, build, platform and package, rather than read as a format that is empty.
    func test7403_aPackageWithoutFormatIsRefused() throws {
        let noFormat = try versionWithBuild(#"""
            {"platform": "linux-x86_64", "fabricManifestVersion": 23, "glibc": "2.34",
             "packages": [{"name": "c.deb", "url": "https://x/c.deb", "sha256": "a", "size": 1}]}
            """#)
        XCTAssertNil(try XCTUnwrap(noFormat.builds[0].packages?.first).format, "an absent format is read as absent")
        XCTAssertEqual(refusal(noFormat), "Cartridge pdfcartridge v1.2.3: build[0] (linux-x86_64) package[0] declares no `format`")
    }

    // MARK: - resolveForHost (TEST1849-1852)

    // TEST1849: latest version has a host build → Compatible, resolving to the latest version and that platform's native-format package.
    func test1849_resolveForHostCompatibleLatest() {
        let cartridge = cartridgeWithVersions("c", [
            ("1.2.0", [
                ("darwin-arm64", "pkg", "c-1.2.0.pkg", 23),
                ("linux-x86_64", "deb", "c-1.2.0.deb", 23),
            ]),
            ("1.1.0", [("darwin-arm64", "pkg", "c-1.1.0.pkg", 23)]),
        ])

        let r = cartridge.resolveForHost("linux-x86_64", hostGlibc: "2.41", hostFabricManifestVersion: 23)
        XCTAssertEqual(r.status, .compatible)
        XCTAssertEqual(r.resolvedVersion, "1.2.0")
        XCTAssertEqual(r.resolvedBuild?.primaryPackage()?.name, "c-1.2.0.deb")
        XCTAssertEqual(r.resolvedBuild?.primaryPackage()?.format, "deb")
        XCTAssertNil(r.reason, "Compatible carries no reason")
        XCTAssertEqual(r.hostPlatform, "linux-x86_64")
    }

    // TEST1850: the latest version lacks a host build but an older version has one → CompatibleOutdated, resolving to the older version with a reason naming both the latest and the resolved version.
    func test1850_resolveForHostCompatibleOutdated() {
        let cartridge = cartridgeWithVersions("c", [
            // Latest 1.3.0 ships only macOS.
            ("1.3.0", [("darwin-arm64", "pkg", "c-1.3.0.pkg", 23)]),
            // 1.2.0 still shipped Linux.
            ("1.2.0", [
                ("darwin-arm64", "pkg", "c-1.2.0.pkg", 23),
                ("linux-x86_64", "deb", "c-1.2.0.deb", 23),
            ]),
            ("1.1.0", [("linux-x86_64", "deb", "c-1.1.0.deb", 23)]),
        ])

        let r = cartridge.resolveForHost("linux-x86_64", hostGlibc: "2.41", hostFabricManifestVersion: 23)
        XCTAssertEqual(r.status, .compatibleOutdated)
        // Newest-with-host-build is 1.2.0, NOT the oldest 1.1.0 that also has it.
        XCTAssertEqual(r.resolvedVersion, "1.2.0")
        XCTAssertEqual(r.resolvedBuild?.primaryPackage()?.name, "c-1.2.0.deb")
        let reason = try? XCTUnwrap(r.reason, "outdated carries a reason")
        XCTAssertTrue(reason?.contains("1.3.0") ?? false, "reason names the latest: \(String(describing: r.reason))")
        XCTAssertTrue(reason?.contains("1.2.0") ?? false, "reason names the resolved: \(String(describing: r.reason))")
    }

    // TEST1851: no version ships a host build → Incompatible, no resolved version/package, reason states the host platform.
    func test1851_resolveForHostIncompatible() {
        let cartridge = cartridgeWithVersions("c", [
            ("1.2.0", [("darwin-arm64", "pkg", "c-1.2.0.pkg", 23)]),
            ("1.1.0", [("darwin-arm64", "pkg", "c-1.1.0.pkg", 23)]),
        ])

        let r = cartridge.resolveForHost("windows-x86_64", hostGlibc: "2.41", hostFabricManifestVersion: 23)
        XCTAssertEqual(r.status, .incompatible)
        XCTAssertNil(r.resolvedVersion)
        XCTAssertNil(r.resolvedBuild)
        XCTAssertTrue(r.reason?.contains("windows-x86_64") ?? false)
    }

    // TEST1852: a host build whose packages[] is empty ships no installer; resolution must SKIP it (not resolve to an un-downloadable version) and fall through to an older usable version.
    func test1852_resolveForHostSkipsBuildWithNoInstaller() {
        var cartridge = cartridgeWithVersions("c", [
            // Latest has a linux build entry but we strip its installer below.
            ("2.0.0", [("linux-x86_64", "deb", "c-2.0.0.deb", 23)]),
            ("1.0.0", [("linux-x86_64", "deb", "c-1.0.0.deb", 23)]),
        ])
        // Make 2.0.0's linux build ship nothing installable.
        var v2 = cartridge.versions["2.0.0"]!
        v2.builds[0].packages = []
        cartridge.versions["2.0.0"] = v2

        let r = cartridge.resolveForHost("linux-x86_64", hostGlibc: "2.41", hostFabricManifestVersion: 23)
        // 2.0.0 is skipped (no installer); newest USABLE host build is 1.0.0.
        XCTAssertEqual(r.status, .compatibleOutdated)
        XCTAssertEqual(r.resolvedVersion, "1.0.0")
        XCTAssertEqual(r.resolvedBuild?.primaryPackage()?.name, "c-1.0.0.deb")
    }

    // MARK: - fabric manifest (TEST7406-7408)

    // TEST7406: a host installs only a build for its own fabric manifest: the newest version built for another manifest is passed over for an older one built for the host's, and a host at the newer manifest takes the newest. A host never installs what it would refuse to attach.
    func test7406_resolveForHostPassesOverABuildForAnotherFabricManifest() {
        let cartridge = cartridgeWithVersions("pdfcartridge", [
            ("1.406.0", [
                ("linux-x86_64", "deb", "pdfcartridge-1.406.0.deb", 23),
                ("darwin-arm64", "pkg", "pdfcartridge-1.406.0.pkg", 23),
            ]),
            ("1.405.1007", [
                ("linux-x86_64", "deb", "pdfcartridge-1.405.1007.deb", 21),
                ("darwin-arm64", "pkg", "pdfcartridge-1.405.1007.pkg", 21),
            ]),
        ])

        let oldHost = cartridge.resolveForHost("linux-x86_64", hostGlibc: "2.41", hostFabricManifestVersion: 21)
        XCTAssertEqual(oldHost.status, .compatibleOutdated)
        XCTAssertEqual(oldHost.resolvedVersion, "1.405.1007")
        XCTAssertEqual(oldHost.resolvedBuild?.fabricManifestVersion, 21)
        XCTAssertEqual(oldHost.resolvedBuild?.primaryPackage()?.name, "pdfcartridge-1.405.1007.deb")
        XCTAssertEqual(oldHost.reason, "pdfcartridge 1.405.1007, not the newest: 1.406.0 is for fabric manifest 23, and this host has 21")

        let newHost = cartridge.resolveForHost("linux-x86_64", hostGlibc: "2.41", hostFabricManifestVersion: 23)
        XCTAssertEqual(newHost.status, .compatible)
        XCTAssertEqual(newHost.resolvedVersion, "1.406.0")
        XCTAssertEqual(newHost.resolvedBuild?.fabricManifestVersion, 23)
    }

    // TEST7407: when the platform's builds are all for other fabric manifests, nothing is installed and the reason names the host's manifest and the ones there are, each once, in the order the versions list them; a platform with no build says so.
    func test7407_resolveForHostInstallsNothingBuiltForAnotherManifest() {
        let cartridge = cartridgeWithVersions("pdfcartridge", [
            ("1.406.0", [("linux-x86_64", "deb", "pdfcartridge-1.406.0.deb", 23)]),
            ("1.405.1007", [("linux-x86_64", "deb", "pdfcartridge-1.405.1007.deb", 21)]),
            ("1.404.1005", [("linux-x86_64", "deb", "pdfcartridge-1.404.1005.deb", 21)]),
        ])

        let r = cartridge.resolveForHost("linux-x86_64", hostGlibc: "2.41", hostFabricManifestVersion: 22)
        XCTAssertEqual(r.status, .incompatible)
        XCTAssertNil(r.resolvedVersion)
        XCTAssertNil(r.resolvedBuild)
        XCTAssertEqual(r.reason, "no version of pdfcartridge runs here: its builds for linux-x86_64 are for fabric manifest 23, 21, and this host has 22")

        let none = cartridge.resolveForHost("windows-x86_64", hostGlibc: "2.41", hostFabricManifestVersion: 23)
        XCTAssertEqual(none.status, .incompatible)
        XCTAssertEqual(none.reason, "no version of pdfcartridge has a build for windows-x86_64 that this host installs")
    }

    // TEST7408: a build that records no fabric manifest, or manifest 0, is refused, naming the cartridge, the version, the build and its platform.
    func test7408_aBuildWithoutAFabricManifestIsRefused() throws {
        let package = #""packages": [{"name": "c-1.2.3.deb", "url": "https://x/c-1.2.3.deb", "sha256": "aa", "size": 1, "format": "deb"}]"#
        let absent = try versionWithBuild(#"{"platform": "linux-x86_64", "# + package + "}")
        XCTAssertNil(absent.builds[0].fabricManifestVersion, "an absent fabricManifestVersion is read as absent")
        XCTAssertEqual(refusal(absent), "Cartridge pdfcartridge v1.2.3: build[0] (linux-x86_64) declares no `fabricManifestVersion`")

        let zero = try versionWithBuild(#"{"platform": "linux-x86_64", "fabricManifestVersion": 0, "# + package + "}")
        XCTAssertEqual(refusal(zero), "Cartridge pdfcartridge v1.2.3: build[0] (linux-x86_64) records fabric manifest 0, which names no manifest; a build is built against manifest 1 or later")

        let recorded = try versionWithBuild(#"{"platform": "linux-x86_64", "fabricManifestVersion": 23, "glibc": "2.34", "# + package + "}")
        XCTAssertEqual(recorded.builds[0].fabricManifestVersion, 23)
        XCTAssertEqual(refusal(recorded), "taken")
    }

    // MARK: - glibc (TEST7461-7462)

    // TEST7461: a host installs only a build its system has the glibc for. The newest version that needs a newer one is passed over for an older one that runs, naming both, what the newest needs and what the system has; when none runs, nothing is installed and the reason names the least any version needs; a system with the newest's glibc takes the newest.
    func test7461_resolveForHostInstallsWhatTheSystemsGlibcRuns() {
        var cartridge = cartridgeWithVersions("pdfcartridge", [])
        for (version, glibc) in [("1.409.1021", "2.43"), ("1.405.1007", "2.35"), ("1.404.1005", "2.36")] {
            cartridge.availableVersions.append(version)
            cartridge.versions[version] = CartridgeVersionData(
                releaseDate: "2026-02-07", changelog: [], minAppVersion: "",
                builds: [buildForPlatform("linux-x86_64", "deb", "pdfcartridge-\(version).deb", 23, glibc: glibc)], notesURL: nil)
        }

        let newest = cartridge.resolveForHost("linux-x86_64", hostGlibc: "2.43", hostFabricManifestVersion: 23)
        XCTAssertEqual(newest.status, .compatible)
        XCTAssertEqual(newest.resolvedVersion, "1.409.1021")
        XCTAssertNil(newest.reason)
        XCTAssertNil(newest.newest)

        // 2.35 runs a build that needs 2.35.
        for has in ["2.41", "2.35"] {
            let older = cartridge.resolveForHost("linux-x86_64", hostGlibc: has, hostFabricManifestVersion: 23)
            XCTAssertEqual(older.status, .compatibleOutdated)
            XCTAssertEqual(older.resolvedVersion, "1.405.1007")
            XCTAssertEqual(older.resolvedBuild?.primaryPackage()?.name, "pdfcartridge-1.405.1007.deb")
            let reason = "1.409.1021 needs glibc 2.43 or later, and this system has \(has)"
            XCTAssertEqual(older.reason, "pdfcartridge 1.405.1007, not the newest: \(reason)")
            XCTAssertEqual(older.newest, PassedOver(version: "1.409.1021", reason: reason))
        }

        // 2.9 is older than 2.35: releases are numbers, not text.
        for has in ["2.31", "2.9"] {
            let none = cartridge.resolveForHost("linux-x86_64", hostGlibc: has, hostFabricManifestVersion: 23)
            XCTAssertEqual(none.status, .incompatible, has)
            XCTAssertNil(none.resolvedVersion)
            XCTAssertNil(none.resolvedBuild)
            XCTAssertNil(none.newest)
            XCTAssertEqual(none.reason, "no version of pdfcartridge runs here: the least any needs is glibc 2.35, and this system has \(has)")
        }
    }

    // TEST7462: every Linux build declares the newest glibc it asks for, and no other build does: either is refused, naming the cartridge, the version, the build and its platform, and so is one that is no release.
    func test7462_aLinuxBuildDeclaresItsGlibcAndNoOtherDoes() throws {
        func refused(_ platform: String, _ glibc: String) throws -> String {
            refusal(try versionWithBuild(#"{"platform": ""# + platform + #"", "fabricManifestVersion": 23, "# + glibc
                + #""packages": [{"name": "c", "url": "https://x/c", "sha256": "aa", "size": 1, "format": "deb"}]}"#))
        }
        XCTAssertEqual(try refused("linux-x86_64", #""glibc": "2.34", "#), "taken")
        XCTAssertEqual(try refused("darwin-arm64", ""), "taken")
        let where_ = "Cartridge pdfcartridge v1.2.3: build[0]"
        XCTAssertTrue(try refused("linux-x86_64", "").hasPrefix("\(where_) (linux-x86_64) declares no `glibc`"))
        XCTAssertTrue(try refused("windows-x86_64", #""glibc": "2.34", "#).hasPrefix("\(where_) (windows-x86_64) declares `glibc` 2.34"))
        for wrong in ["2", "2.x", "", "2.34-1", "GLIBC_2.34"] {
            XCTAssertTrue(try refused("linux-x86_64", #""glibc": ""# + wrong + #"", "#).contains("is not a glibc release"), wrong)
        }
    }

    // MARK: - TEST1853

    // TEST1853: host_platform() returns a normalized {os}-{arch} string with arch aarch64 mapped to arm64 — the exact form the registry uses.
    func test1853_hostPlatformNormalizedForm() {
        let p = hostPlatform()
        let parts = p.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        XCTAssertEqual(parts.count, 2, "host_platform must be os-arch, got \(p)")
        let os = String(parts[0])
        let arch = String(parts[1])
        XCTAssertTrue(["darwin", "linux", "windows"].contains(os) || !os.isEmpty, "os segment present: \(os)")
        // The registry never uses the raw "aarch64"; it must be normalized.
        XCTAssertNotEqual(arch, "aarch64", "arch must be normalized to arm64")
    }
}
