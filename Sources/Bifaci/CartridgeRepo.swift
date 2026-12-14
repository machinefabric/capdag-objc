//
//  CartridgeRepo.swift
//  Bifaci
//
//  Cartridge-registry data model + host-compatibility resolution.
//  Mirrors `capdag/src/bifaci/cartridge_repo.rs`.
//
//  This is the data the registry API serves (`/api/cartridges`) plus the
//  pure logic the engine runs over it to decide, for a given host platform,
//  which version/package (if any) the host should install. The resolution
//  is computed once so both clients render identically without re-deriving
//  platform/version logic.
//

import Foundation
import CapDAGFormal
import LungoKit

// MARK: - CartridgeChannel

/// Distribution channel a cartridge entry belongs to. Mirrors the Rust
/// `CartridgeChannel` enum — lowercase on the wire (`release`/`nightly`).
public enum CartridgeChannel: String, Codable, Hashable, Sendable {
    /// User-facing release channel.
    case release
    /// In-flight nightly channel.
    case nightly

    /// Wire/disk string form (`"release"` / `"nightly"`).
    public var asString: String { rawValue }

    /// Parse a channel from its wire string, or `nil` if unrecognized.
    public static func from(_ s: String) -> CartridgeChannel? {
        CartridgeChannel(rawValue: s)
    }
}

// MARK: - Distribution / build types

/// Distribution file info (package). `url` is the absolute URL of the
/// package — every consumer downloads from that URL directly.
public struct CartridgeDistributionInfo: Codable, Hashable, Sendable {
    public let name: String
    public let sha256: String
    public let size: UInt64
    public let url: String
    /// Installer format: "pkg" (macOS), "deb"/"rpm" (Linux),
    /// "msi"/"exe" (Windows). `nil` when the manifest does not declare it;
    /// validation refuses that, and an empty one, naming the build and the
    /// package.
    public let format: String?

    public init(name: String, sha256: String, size: UInt64, url: String, format: String?) {
        self.name = name
        self.sha256 = sha256
        self.size = size
        self.url = url
        self.format = format
    }

    enum CodingKeys: String, CodingKey {
        case name, sha256, size, url, format
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        sha256 = try c.decode(String.self, forKey: .sha256)
        size = try c.decode(UInt64.self, forKey: .size)
        url = try c.decode(String.self, forKey: .url)
        format = try c.decodeIfPresent(String.self, forKey: .format)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        try c.encode(sha256, forKey: .sha256)
        try c.encode(size, forKey: .size)
        try c.encode(url, forKey: .url)
        try c.encodeIfPresent(format, forKey: .format)
    }
}

/// A platform-specific build within a version. A platform may ship more than
/// one installer format (e.g. linux-x86_64 → `.deb` + `.rpm`), so `packages`
/// is a list; consumers pick the format the host can run via
/// `primaryPackage()`.
public struct CartridgeBuild: Codable, Hashable, Sendable {
    public let platform: String
    /// The fabric manifest version this build was built against. A host
    /// admits a cartridge only at its own fabric manifest version, so it
    /// installs only a build recorded at that version (`resolveForHost`).
    /// `nil` when the manifest does not declare it; validation refuses that,
    /// and 0, naming the build.
    public let fabricManifestVersion: UInt32?
    /// Per-format installer list (`.pkg`/`.deb`/`.rpm`/`.msi`/`.exe`): what
    /// installs the build, and the only field read for it. `nil` when the
    /// manifest does not declare it; validation refuses that by name, and an
    /// empty list too. The singular `package` a registry writes beside it for
    /// installed macOS apps is read by no one.
    public var packages: [CartridgeDistributionInfo]?

    public init(platform: String, fabricManifestVersion: UInt32?, packages: [CartridgeDistributionInfo]?) {
        self.platform = platform
        self.fabricManifestVersion = fabricManifestVersion
        self.packages = packages
    }

    enum CodingKeys: String, CodingKey {
        case platform, fabricManifestVersion, packages
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        platform = try c.decode(String.self, forKey: .platform)
        fabricManifestVersion = try c.decodeIfPresent(UInt32.self, forKey: .fabricManifestVersion)
        packages = try c.decodeIfPresent([CartridgeDistributionInfo].self, forKey: .packages)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(platform, forKey: .platform)
        try c.encodeIfPresent(fabricManifestVersion, forKey: .fabricManifestVersion)
        try c.encodeIfPresent(packages, forKey: .packages)
    }

    /// The installer package the host should use, preferring the platform's
    /// native format, from `packages[]` alone. `nil` when the build declares
    /// no packages or an empty list, which a validated manifest never holds.
    public func primaryPackage() -> CartridgeDistributionInfo? {
        guard let packages else { return nil }
        let os = platform.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        let preference: [String]
        switch os {
        case "darwin": preference = ["pkg"]
        case "linux": preference = ["deb", "rpm"]
        case "windows": preference = ["msi", "exe"]
        default: preference = []
        }
        for fmt in preference {
            if let pkg = packages.first(where: { $0.format == fmt }) {
                return pkg
            }
        }
        return packages.first
    }
}

/// A cartridge version's data (v5.0 schema). Each version has one or more
/// platform-specific builds.
public struct CartridgeVersionData: Codable, Hashable, Sendable {
    public let releaseDate: String
    public let changelog: [String]
    public let minAppVersion: String
    public var builds: [CartridgeBuild]
    public let notesURL: String?

    public init(releaseDate: String, changelog: [String] = [], minAppVersion: String = "", builds: [CartridgeBuild], notesURL: String? = nil) {
        self.releaseDate = releaseDate
        self.changelog = changelog
        self.minAppVersion = minAppVersion
        self.builds = builds
        self.notesURL = notesURL
    }

    enum CodingKeys: String, CodingKey {
        case releaseDate
        case changelog
        case minAppVersion
        case builds
        case notesURL = "notesUrl"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        releaseDate = try c.decode(String.self, forKey: .releaseDate)
        changelog = try c.decodeIfPresent([String].self, forKey: .changelog) ?? []
        minAppVersion = try c.decodeIfPresent(String.self, forKey: .minAppVersion) ?? ""
        builds = try c.decode([CartridgeBuild].self, forKey: .builds)
        notesURL = try c.decodeIfPresent(String.self, forKey: .notesURL)
    }

    /// Refuse, naming what is wrong, version `version` of cartridge
    /// `cartridgeId` when a field a registry must declare is missing: no
    /// builds, a build with no platform, a build that records no fabric
    /// manifest or records 0, a build that declares no `packages` or ships none, and a package with no name or that declares no
    /// `format` or an empty one. Mirrors the reference's
    /// `validate_version_data`.
    public func validate(cartridgeId id: String, version: String) throws {
        guard !builds.isEmpty else {
            throw CartridgeRepoError.parseError("Cartridge \(id) v\(version): no builds")
        }
        for (i, build) in builds.enumerated() {
            guard !build.platform.isEmpty else {
                throw CartridgeRepoError.parseError("Cartridge \(id) v\(version): build[\(i)] missing platform")
            }
            guard let manifest = build.fabricManifestVersion else {
                throw CartridgeRepoError.parseError(
                    "Cartridge \(id) v\(version): build[\(i)] (\(build.platform)) declares no `fabricManifestVersion`")
            }
            guard manifest != 0 else {
                throw CartridgeRepoError.parseError(
                    "Cartridge \(id) v\(version): build[\(i)] (\(build.platform)) records fabric manifest 0, which names no manifest; a build is built against manifest 1 or later")
            }
            guard let packages = build.packages else {
                throw CartridgeRepoError.parseError(
                    "Cartridge \(id) v\(version): build[\(i)] (\(build.platform)) declares no `packages`")
            }
            guard !packages.isEmpty else {
                throw CartridgeRepoError.parseError(
                    "Cartridge \(id) v\(version): build[\(i)] (\(build.platform)) ships no packages")
            }
            for (j, package) in packages.enumerated() {
                guard !package.name.isEmpty else {
                    throw CartridgeRepoError.parseError(
                        "Cartridge \(id) v\(version): build[\(i)] (\(build.platform)) package[\(j)] missing name")
                }
                guard let format = package.format else {
                    throw CartridgeRepoError.parseError(
                        "Cartridge \(id) v\(version): build[\(i)] (\(build.platform)) package[\(j)] declares no `format`")
                }
                guard !format.isEmpty else {
                    throw CartridgeRepoError.parseError(
                        "Cartridge \(id) v\(version): build[\(i)] (\(build.platform)) package[\(j)] (\(package.name)) missing format")
                }
            }
        }
    }
}

/// Why cartridge registry data is refused. Mirrors the reference's
/// `CartridgeRepoError::ParseError`.
public enum CartridgeRepoError: Error, Equatable, CustomStringConvertible {
    /// A registry's data does not hold what it must; the message names the
    /// cartridge, version, build and field.
    case parseError(String)

    public var description: String {
        switch self {
        case .parseError(let message): return "Failed to parse registry response: \(message)"
        }
    }
}

// MARK: - Host platform

/// The platform string (`{os}-{arch}`) of the binary that calls this, in the
/// exact form the registry uses (`darwin-arm64`, `darwin-x86_64`,
/// `linux-x86_64`, `windows-x86_64`). Single source of truth: every consumer
/// that needs "what am I running on?" calls this rather than re-deriving the
/// os/arch mapping. The raw `aarch64` is never used — it is normalized to
/// `arm64`.
public func hostPlatform() -> String {
    let os: String
    #if os(macOS)
    os = "darwin"
    #elseif os(Linux)
    os = "linux"
    #elseif os(Windows)
    os = "windows"
    #else
    os = "unknown"
    #endif

    let arch: String
    #if arch(arm64)
    arch = "arm64"
    #elseif arch(x86_64)
    arch = "x86_64"
    #else
    arch = "unknown"
    #endif

    return "\(os)-\(arch)"
}

// MARK: - Compatibility resolution

/// Host-compatibility status of a registry cartridge, resolved against a
/// host's platform and the fabric manifest version it is built against.
/// Mirrors the proto `CartridgeCompatibilityStatus`.
public enum CompatStatus: String, Codable, Hashable, Sendable {
    /// The latest version has an installable build for this host's platform
    /// and fabric manifest — install it.
    case compatible
    /// The latest version has no such build, but an older version does;
    /// `resolvedVersion` names that older version. Install it, mark outdated.
    case compatibleOutdated
    /// No version has such a build. Nothing to install; the reason says
    /// whether the platform has no build at all or only builds for other
    /// fabric manifests, naming them.
    case incompatible
}

/// The resolved verdict a host attaches to an available cartridge: which
/// version and build it installs (if any) and a human reason when it is not
/// the latest.
public struct CartridgeCompatibilityResolution: Hashable, Sendable {
    public let status: CompatStatus
    public let hostPlatform: String
    /// The fabric manifest version the host is built against, which the
    /// resolved build records.
    public let hostFabricManifestVersion: UInt32
    /// Newest version that has an installable build for this host (`nil`
    /// when incompatible).
    public let resolvedVersion: String?
    /// That version's build for this host (`nil` when incompatible); its
    /// `primaryPackage()` is what the host installs.
    public let resolvedBuild: CartridgeBuild?
    /// Explanation, set whenever status is not `.compatible`.
    public let reason: String?
}

// MARK: - CartridgeInfo

/// A cartridge entry as returned by `/api/cartridges`.
public struct CartridgeInfo: Sendable {
    public var id: String
    public var name: String
    public var version: String
    public var description: String
    public var author: String
    public var teamID: String
    public var signedAt: String
    public var minAppVersion: String
    public var pageURL: String
    public var categories: [String]
    public var tags: [String]
    public var capGroups: [CapGroup]
    /// All versions with their builds (platform-specific packages).
    public var versions: [String: CartridgeVersionData]
    /// All available versions (newest first).
    public var availableVersions: [String]
    /// Channel this entry belongs to.
    public var channel: CartridgeChannel
    /// Registry URL this entry was fetched from. Verbatim string — never
    /// trimmed, normalized, or re-derived. Identity comparison is byte
    /// equality.
    public var registryURL: String

    public init(
        id: String,
        name: String,
        version: String,
        description: String = "",
        author: String = "",
        teamID: String = "",
        signedAt: String = "",
        minAppVersion: String = "",
        pageURL: String = "",
        categories: [String] = [],
        tags: [String] = [],
        capGroups: [CapGroup] = [],
        versions: [String: CartridgeVersionData],
        availableVersions: [String],
        channel: CartridgeChannel,
        registryURL: String
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.description = description
        self.author = author
        self.teamID = teamID
        self.signedAt = signedAt
        self.minAppVersion = minAppVersion
        self.pageURL = pageURL
        self.categories = categories
        self.tags = tags
        self.capGroups = capGroups
        self.versions = versions
        self.availableVersions = availableVersions
        self.channel = channel
        self.registryURL = registryURL
    }

    /// The build of `version` a host on `hostPlatform` at fabric manifest
    /// `hostFabricManifestVersion` installs, if that version holds one: for
    /// the platform, recorded at the host's manifest, with an installer
    /// package.
    func buildForHost(version: String, hostPlatform: String, hostFabricManifestVersion: UInt32) -> CartridgeBuild? {
        versions[version]?.builds.first(where: {
            $0.platform == hostPlatform && $0.fabricManifestVersion == hostFabricManifestVersion
                && $0.primaryPackage() != nil
        })
    }

    /// Resolve which version and build a host installs: of the versions,
    /// newest first (`availableVersions` is the authoritative newest-first
    /// ordering), the newest holding a build for `hostPlatform`, recorded at
    /// the host's own fabric manifest version, that carries an installer
    /// package. A host admits a cartridge only at its own fabric manifest
    /// version, so it never installs a build for another one. The decision is
    /// the proved model's (`CapDAG.Registry.Install.resolve`):
    ///   * the version found IS the latest → `.compatible`
    ///   * it is older than the latest → `.compatibleOutdated`
    ///   * none holds one → `.incompatible`, saying whether the platform has
    ///     no installable build at all or only builds for other manifests,
    ///     and naming those
    ///
    /// "Latest" is `self.version`, not `availableVersions.first`. A build
    /// that records no fabric manifest is read as built for 0, a version no
    /// host is built against: validation refuses such a build in a manifest,
    /// so it reaches no host.
    public func resolveForHost(_ hostPlatform: String, hostFabricManifestVersion: UInt32) -> CartridgeCompatibilityResolution {
        let latest = version
        let listed: [CapDAGFormal.Listed] = availableVersions.compactMap { ver in
            guard let data = versions[ver] else { return nil }
            return CapDAGFormal.Listed(version: ver, builds: data.builds.map { build in
                CapDAGFormal.Build(
                    platform: build.platform,
                    manifest: LungoNat(UInt64(build.fabricManifestVersion ?? 0)),
                    installable: build.primaryPackage() != nil)
            })
        }
        let choice: CapDAGFormal.Choice
        do {
            choice = try CapDAGFormal.resolve(latest, listed, hostPlatform, LungoNat(UInt64(hostFabricManifestVersion)))
        } catch {
            fatalError("bifaci: the model could not decide: \(error)")
        }
        func resolved(_ status: CompatStatus, _ chosen: String, _ reason: String?) -> CartridgeCompatibilityResolution {
            guard let build = buildForHost(version: chosen, hostPlatform: hostPlatform,
                                           hostFabricManifestVersion: hostFabricManifestVersion) else {
                fatalError("BUG: the install model chose \(id) v\(chosen), which holds no installable \(hostPlatform) build for fabric manifest \(hostFabricManifestVersion)")
            }
            return CartridgeCompatibilityResolution(
                status: status, hostPlatform: hostPlatform,
                hostFabricManifestVersion: hostFabricManifestVersion,
                resolvedVersion: chosen, resolvedBuild: build, reason: reason)
        }
        func nothing(_ reason: String) -> CartridgeCompatibilityResolution {
            CartridgeCompatibilityResolution(
                status: .incompatible, hostPlatform: hostPlatform,
                hostFabricManifestVersion: hostFabricManifestVersion,
                resolvedVersion: nil, resolvedBuild: nil, reason: reason)
        }
        switch choice {
        case .current(let chosen):
            return resolved(.compatible, chosen, nil)
        case .outdated(let chosen):
            return resolved(.compatibleOutdated, chosen,
                            "Latest \(latest) has no \(hostPlatform) build for fabric manifest \(hostFabricManifestVersion); newest for it is \(chosen)")
        case .noPlatform:
            return nothing("No installable \(hostPlatform) build of \(id) in any version")
        case .otherManifests(let manifests):
            return nothing("No installable \(hostPlatform) build of \(id) for fabric manifest \(hostFabricManifestVersion); its builds are for manifest \(manifests.map { "\($0)" }.joined(separator: ", "))")
        }
    }
}
