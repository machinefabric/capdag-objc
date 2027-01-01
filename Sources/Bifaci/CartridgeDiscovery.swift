//
//  CartridgeDiscovery.swift
//  Bifaci
//
//  Shared cartridge discovery: a look at what is installed, which reads the
//  folder, starts nobody and decides where each cartridge stands (`Look`), and
//  the picture a host announces of it (`Picture`), in which each one that has to
//  greet first is decided as it has (`CartridgeGreeting.swift`). A bundled
//  cartridge is not greeted: its build's signed bundle manifest records what it
//  would say, and its bytes are held to that manifest when a host starts it.
//  Mirrors `capdag/src/cartridge_discovery.rs`.
//
//  Managed layout (relative to the root passed to `Look.at`):
//  `{root}/{slug}/{channel}/{name}/{version}/cartridge.json`.
//

import Foundation
import CapDAG

// MARK: - Identity

/// The identity a host accepts cartridges for. A cartridge whose
/// `cartridge.json` diverges from this on channel, registry URL, registry
/// scheme, or fabric manifest version is surfaced as `incompatible` — never
/// hosted.
public struct DiscoveryIdentity {
    public let channel: CartridgeChannel
    /// `Some(url)` for release/nightly hosts, `nil` for dev hosts (cartridges
    /// then live under the reserved dev slug).
    public let registryURL: String?
    public let fabricManifestVersion: UInt32
    /// Cartridge registry regime version this host speaks — an on-disk PATH
    /// level: cartridges live under `{slug}/v{cartridgeRegistryVersion}/
    /// {channel}/…`, pinned like the channel so a v1 host never scans a v2 tree.
    public let cartridgeRegistryVersion: UInt32
    /// What proves the bundled cartridges under the root being scanned.
    ///
    /// Carried rather than looked up, because verification is one act per
    /// discovery and because the caller is the only thing that knows what this
    /// root IS: a build's own bundled-cartridges tree carries a verified
    /// manifest, and the operator's installed-cartridges directory carries
    /// `.none` — so a cartridge claiming to be bundled while sitting there is
    /// refused for exactly that reason instead of being hosted because nobody
    /// asked.
    public let bundle: BundleProof
    /// How a registry's folder is opened by the charter stored in it. This
    /// library carries a charter's signature and does not read it
    /// (`RegistryFolder.open`); a host whose app verifies charters gives its own.
    public let openFolder: @Sendable (String) throws -> RegistryFolder

    public init(
        channel: CartridgeChannel,
        registryURL: String?,
        fabricManifestVersion: UInt32,
        cartridgeRegistryVersion: UInt32,
        bundle: BundleProof,
        openFolder: @escaping @Sendable (String) throws -> RegistryFolder = { try RegistryFolder.open($0) }
    ) {
        self.openFolder = openFolder
        self.channel = channel
        self.registryURL = registryURL
        self.fabricManifestVersion = fabricManifestVersion
        self.cartridgeRegistryVersion = cartridgeRegistryVersion
        self.bundle = bundle
    }
}

// MARK: - Discovered classification

/// A discovered cartridge version directory, classified.
///
/// - `directory` — passed every check, and its caps are known: from its
///   greeting, or, for a bundled cartridge, from its build's signed bundle
///   manifest. `sha256` is its directory's hash, part of its identity; of a
///   `bundled` cartridge the one that manifest records: discovery reads none of
///   its bytes, and a host holds its directory to it each time it starts the
///   cartridge (`verifyBundledContent`).
/// - `incompatible` — found on disk and refused or held back, with why. NOT
///   started. `sha256` is empty when the directory cannot be read;
///   `declaredCaps` are the caps the host knows it declares, and nothing is
///   routed by them.
public enum DiscoveredCartridge: Sendable {
    case directory(
        entryPoint: String,
        interpreter: String?,
        versionDir: String,
        id: String,
        channel: CartridgeChannel,
        registryURL: String?,
        version: String,
        capGroups: [CapGroup],
        sha256: String,
        bundled: Bool
    )
    case incompatible(
        versionDir: String,
        id: String,
        channel: CartridgeChannel,
        registryURL: String?,
        version: String,
        sha256: String,
        declaredCaps: [String],
        error: CartridgeAttachmentError
    )

    /// Its version directory.
    public var versionDir: String {
        switch self {
        case .directory(_, _, let dir, _, _, _, _, _, _, _), .incompatible(let dir, _, _, _, _, _, _, _): return dir
        }
    }

    /// Its full identity, its directory's hash included.
    public var address: CartridgeAddress {
        switch self {
        case .directory(_, _, _, let id, let channel, let registryURL, let version, _, let sha256, _),
             .incompatible(_, let id, let channel, let registryURL, let version, let sha256, _, _):
            return CartridgeAddress(registryURL: registryURL, channel: channel, id: id, version: version, sha256: sha256)
        }
    }

    /// Where it stands, in the model's words.
    fileprivate var standing: StandingModel.Standing {
        guard case .incompatible(_, _, _, _, _, _, _, let error) = self else { return .attached }
        switch error.kind {
        case .registryUnverified: return .heldBack(awaits: .registry)
        case .awaitsGreeting: return .heldBack(awaits: .greeting)
        case .handshakeFailed: return .refused(why: .noGreeting)
        case .duplicate: return .refused(why: .copy)
        case .quarantined: return .refused(why: .quarantined)
        case .disabled: return .refused(why: .disabled)
        case .notListed: return .refused(why: .notListed)
        case .incompatible, .manifestInvalid, .identityRejected, .entryPointMissing, .misplaced, .fabricManifestVersionMismatch:
            return .refused(why: .faulty)
        }
    }

    /// It, not attached, for `error`.
    fileprivate func refused(_ error: CartridgeAttachmentError) -> DiscoveredCartridge {
        let declared: [String]
        switch self {
        case .directory(_, _, _, _, _, _, _, let capGroups, _, _): declared = capURNs(capGroups)
        case .incompatible(_, _, _, _, _, _, let caps, _): declared = caps
        }
        return .incompatible(
            versionDir: versionDir, id: address.id, channel: address.channel, registryURL: address.registryURL, version: address.version,
            sha256: address.sha256, declaredCaps: declared, error: error)
    }
}

// MARK: - What a host's owner knows

/// An installed cartridge, as a policy is asked about it.
public struct FoundCartridge: Equatable, Sendable {
    public let versionDir: String
    public let id: String
    public let channel: CartridgeChannel
    /// Nil for a dev cartridge, and for one whose registry cannot be told.
    public let registryURL: String?
    public let version: String
    /// The SHA-256 of its directory; empty when the directory cannot be read.
    public let sha256: String
    /// When its version directory came to be as it is on this machine, in Unix
    /// seconds, by the file system and not by what the package says; nil when
    /// the file system does not tell. What a registry said before then says
    /// nothing of it (`Listing.notListed`).
    public let arrivedUnixSeconds: Int64?

    public init(
        versionDir: String, id: String, channel: CartridgeChannel, registryURL: String?, version: String, sha256: String,
        arrivedUnixSeconds: Int64?
    ) {
        self.versionDir = versionDir
        self.id = id
        self.channel = channel
        self.registryURL = registryURL
        self.version = version
        self.sha256 = sha256
        self.arrivedUnixSeconds = arrivedUnixSeconds
    }
}

/// `FoundCartridge.arrivedUnixSeconds` of `versionDir`: when the directory last
/// changed (`ctime`), which no installer can set.
private func arrived(_ versionDir: String) -> Int64? {
    var held = stat()
    guard stat(versionDir, &held) == 0 else { return nil }
    return Int64(held.st_ctimespec.tv_sec)
}

/// What a cartridge's registry has said of it.
public enum Listing: Equatable, Sendable {
    /// It lists this version. A dev cartridge has no registry to ask, and is
    /// listed.
    case listed
    /// It has answered since the cartridge was installed, and does not list this
    /// version: why, as a person reads it.
    case notListed(String)
    /// No answer of it is held, or only one from before the cartridge was
    /// installed that does not list it: the cartridge is held back, not failed.
    case noAnswer(String)

    /// What an answer given at `givenAtUnixSeconds` says of `cartridge`, when it
    /// lists its version or (`listed` false) does not: the model's `listingOf`.
    /// An answer that lists it says so for good. One that does not says it is
    /// gone only when it was given after the cartridge was installed.
    public static func of(
        listed: Bool, givenAtUnixSeconds: Int64, for cartridge: FoundCartridge, notListed: String, noAnswer: String
    ) -> Listing {
        let since = cartridge.arrivedUnixSeconds.map { givenAtUnixSeconds > $0 } ?? true
        switch StandingModel.verdict(held: nil, StandingModel.listing(lists: listed, since: since)) {
        case .listed: return .listed
        case .notListed: return .notListed(notListed)
        case nil: return .noAnswer(noAnswer)
        }
    }
}

/// What a host's owner knows of the cartridges installed that their folders do
/// not say. It is asked before a cartridge is started, in the order of these
/// methods, with what is on disk looked at between the first and the second;
/// the first that refuses decides. Each refusal is its message.
public protocol DiscoveryPolicy: Sendable {
    /// It is a copy of a cartridge the app itself brings.
    func copyOfOwn(_ cartridge: FoundCartridge) -> String?
    /// It is quarantined. `entryPoint` is the program it starts.
    func quarantined(_ cartridge: FoundCartridge, entryPoint: String) -> String?
    /// The operator disabled it.
    func disabled(_ cartridge: FoundCartridge) -> String?
    /// What its registry has said of it.
    func listing(_ cartridge: FoundCartridge) -> Listing
}

/// The policy of a tree nobody decides about: what is on disk, and the greeting,
/// decide alone.
public struct OpenPolicy: DiscoveryPolicy {
    public init() {}
    public func copyOfOwn(_ cartridge: FoundCartridge) -> String? { nil }
    public func quarantined(_ cartridge: FoundCartridge, entryPoint: String) -> String? { nil }
    public func disabled(_ cartridge: FoundCartridge) -> String? { nil }
    public func listing(_ cartridge: FoundCartridge) -> Listing { .listed }
}

/// The caps of `groups`.
private func capURNs(_ groups: [CapGroup]) -> [String] {
    groups.flatMap { $0.caps.map(\.urn) }
}

// MARK: - Errors

/// A real I/O failure reading an existing scan root. Distinct from an
/// absent/empty root (which is an empty roster, not an error).
public enum CartridgeDiscoveryError: Error, CustomStringConvertible {
    case readDirFailed(path: String, underlying: String)

    public var description: String {
        switch self {
        case .readDirFailed(let path, let underlying):
            return "read_dir(\(path)): \(underlying)"
        }
    }
}

/// Current wall-clock time as Unix seconds, for stamping attachment errors.
private func unixSecondsNow() -> Int64 {
    Int64(Date().timeIntervalSince1970)
}

// MARK: - The attach rule

/// What a host holds a cartridge to before it attaches it, from what the
/// cartridge's `cartridge.json` says: the part of a host's identity that
/// `admission(_:terms:)` reads.
public struct AttachTerms {
    public let channel: CartridgeChannel
    public let fabricManifestVersion: UInt32
    /// What proves a cartridge that says it was bundled; see
    /// `DiscoveryIdentity.bundle`.
    public let bundle: BundleProof

    public init(channel: CartridgeChannel, fabricManifestVersion: UInt32, bundle: BundleProof) {
        self.channel = channel
        self.fabricManifestVersion = fabricManifestVersion
        self.bundle = bundle
    }
}

extension DiscoveryIdentity {
    /// The terms this host attaches cartridges on.
    public var attachTerms: AttachTerms {
        AttachTerms(channel: channel, fabricManifestVersion: fabricManifestVersion, bundle: bundle)
    }
}

/// Why a host does not attach a cartridge.
public struct Refusal: Error, Equatable {
    public let kind: CartridgeAttachmentErrorKind
    public let message: String

    public init(kind: CartridgeAttachmentErrorKind, message: String) {
        self.kind = kind
        self.message = message
    }

    /// The refusal as the attachment error a roster carries.
    public func at(_ detectedAtUnixSeconds: Int64) -> CartridgeAttachmentError {
        CartridgeAttachmentError(kind: kind, message: message, detectedAtUnixSeconds: detectedAtUnixSeconds)
    }
}

/// How a host attaches a cartridge it does not refuse.
public enum Admission {
    /// Nothing vouches for its caps: the host learns them by starting it.
    case probe
    /// A bundled cartridge, attached as its build's signed bundle manifest
    /// records it: its caps are the recorded ones, and a host holds its
    /// directory to the recorded hash each time it starts it
    /// (`verifyBundledContent`).
    case bundled(BundledCartridge)
}

/// Whether, and how, a cartridge whose `cartridge.json` reads as `cj` is
/// attached under `terms`; the refusal when it is not.
///
/// The one rule every host decides by: discovery's roster and a run that
/// attaches the installed cartridge a cap needs both call it, so a cartridge
/// one of them refuses is never run by the other. It reads nothing on disk.
public func admission(_ cj: CartridgeJson, terms: AttachTerms) -> Result<Admission, Refusal> {
    if cj.channel != terms.channel {
        return .failure(Refusal(
            kind: .misplaced,
            message: "Channel mismatch: cartridge declares '\(cj.channel.asString)' but host is pinned to '\(terms.channel.asString)'. Release and nightly artefacts must not mix."
        ))
    }

    // NO registry pin: the host's baked registry does NOT restrict which
    // registries' cartridges are attached. Whether a version is actually
    // LISTED upstream is the verdict layer's call.

    let bundled = cj.installedFrom == .bundle
    if cj.fabricManifestVersion != terms.fabricManifestVersion {
        let ours = terms.fabricManifestVersion
        // What to do differs by where the cartridge came from, told as every
        // host tells it: `installed_from: bundle` is the one provenance with
        // meaning, and otherwise a registryURL is a registry install and none
        // a dev cartridge.
        let remedy: String
        if bundled {
            remedy = "The build that bundled it is inconsistent: its bundle holds a cartridge for another fabric manifest."
        } else if cj.registryURL != nil {
            remedy = "It needs an update from its registry."
        } else {
            remedy = "Rebuild it with MFR_FABRIC_MANIFEST_VERSION=\(ours) and install it again."
        }
        return .failure(Refusal(
            kind: .fabricManifestVersionMismatch,
            message: "\(cj.name) \(cj.version) was installed for fabric manifest \(cj.fabricManifestVersion), and this host reads fabric manifest \(ours). \(remedy)"
        ))
    }

    // A bundled cartridge. A cartridge marked `installed_from: bundle` is
    // shipped INSIDE this build, not user-installed, and has no upstream
    // registry to verify against — so it needs its own proof.
    //
    // ONE mechanism, on every platform: the build's signed bundle manifest.
    // The proof was established when this host started (see `BundleProof`);
    // here it is applied to the cartridge in hand. Apple's signature still
    // matters, and it is what stops the operating system warning a user; it
    // is not what decides whether code runs here.
    //
    // The manifest records what a probe would learn — the caps the cartridge
    // advertises, and the fabric manifest version it was built for — so the
    // cartridge is attached from that record without being started or hashed.
    if bundled {
        let recorded: BundledCartridge
        do {
            recorded = try terms.bundle.admit(name: cj.name, version: cj.version, channel: cj.channel.asString)
        } catch {
            return .failure(Refusal(kind: .misplaced, message: "bundled cartridge integrity check failed: \(error)"))
        }
        // cartridge.json is outside the hash, so what it says of the fabric
        // was checked above only as far as it goes: the signed record is what
        // is believed.
        if recorded.fabricManifestVersion != terms.fabricManifestVersion {
            return .failure(Refusal(
                kind: .fabricManifestVersionMismatch,
                message: "\(cj.name) \(cj.version) was built for fabric manifest \(recorded.fabricManifestVersion), as its build's signed bundle manifest records, and this host reads fabric manifest \(terms.fabricManifestVersion). The build that bundled it is inconsistent: its bundle holds a cartridge for another fabric manifest."
            ))
        }
        return .success(.bundled(recorded))
    }

    return .success(.probe)
}

/// Order two cartridge version strings by their dotted numeric parts; a
/// missing part counts as 0 and a part that is not a number is skipped. The
/// one order cartridge versions have, as every capdag library gives it.
func compareCartridgeVersions(_ a: String, _ b: String) -> ComparisonResult {
    let partsA = a.split(separator: ".").compactMap { UInt32($0) }
    let partsB = b.split(separator: ".").compactMap { UInt32($0) }
    for i in 0..<max(partsA.count, partsB.count) {
        let numA = i < partsA.count ? partsA[i] : 0
        let numB = i < partsB.count ? partsB[i] : 0
        if numA != numB {
            return numA < numB ? .orderedAscending : .orderedDescending
        }
    }
    return .orderedSame
}

/// The newest of a cartridge's installed version directories, by their
/// names, in the order the registry gives versions: dotted numbers compared
/// as numbers, so `1.174.0` is newer than `1.99.0`. A host attaches this one
/// of a dev cartridge's versions, whatever it was built for. `nil` for no
/// directories.
public func newestVersionDir(_ versionDirs: [String]) -> String? {
    versionDirs.max {
        compareCartridgeVersions(($0 as NSString).lastPathComponent, ($1 as NSString).lastPathComponent) == .orderedAscending
    }
}

/// The one of a registry cartridge's version directories in `folder` that a
/// host reading fabric manifest `pin` shows, and runs when it is admitted: the
/// newest built for that manifest, whatever lies beside it; else a version
/// whose record cannot be read, which is refused and never looked past; else
/// the newest, which needs an update for this host. Which one is the proved
/// model's to say (`CapDAG.Registry.Held`). `nil` for no directories.
public func heldVersionDir(_ versionDirs: [String], in folder: RegistryFolder, pin: UInt32) -> String? {
    let dirs = versionDirs.sorted {
        compareCartridgeVersions(($0 as NSString).lastPathComponent, ($1 as NSString).lastPathComponent) == .orderedDescending
    }
    let builtFor = dirs.map { dir -> UInt32? in
        // What a bundled one is held to is for `admission` to say.
        guard let record = try? CartridgeJson.readFromDir(dir, folder: folder), record.installedFrom != .bundle else {
            return nil
        }
        return record.fabricManifestVersion
    }
    return InstalledVersionModel.taken(builtFor, pin: pin).map { dirs[$0] }
}

// MARK: - Probe

/// Why a cartridge did not greet. Its words name no folder (`Greeted.failed`).
struct DidNotGreet: Error, CustomStringConvertible { let description: String }

/// Probe a cartridge binary for its capability surface.
///
/// Spawns the binary, performs the bifaci HELLO handshake, parses the
/// manifest, returns its full `cap_groups`, then kills the process. A binary
/// that fails to spawn, fails HELLO, or returns an unparseable manifest is an
/// error (`DidNotGreet`). So is one that is alive
/// and has not greeted within `limit`, by default the time a host gives a
/// start: it is stopped. A script is started under `interpreter`, the one its
/// install recorded.
@available(macOS 10.15.4, iOS 13.4, *)
public func probeCartridgeCapGroups(
    path: String, interpreter: String? = nil, limit: TimeInterval = CARTRIDGE_START_TIMEOUT
) throws -> [CapGroup] {
    // Started as its host starts it: in a process group of its own, which ends
    // with it.
    let spawned: Launch.SpawnedCartridge
    do {
        spawned = try Launch.spawn(path, interpreter: interpreter)
    } catch {
        throw DidNotGreet(description: "it could not be started: \(error)")
    }
    // Its stderr is never this process's: whoever ran it owns that stream.
    // It is drained, and its end quoted if the probe fails.
    let stderr = PipeDrain(spawned.stderr, keeping: PipeDrain.quoted)
    let reader = FrameReader(handle: spawned.stdout)
    let writer = FrameWriter(handle: spawned.stdin)

    // No wait here ends only when the cartridge lets it. The cartridge is ended
    // with what it started, by force when it heeds no request; and what left its
    // group and still holds a pipe is not waited for: this side is closed.
    func stop(asked: Bool) {
        writer.close()
        if asked { signalCartridge(spawned.pid, SIGTERM) }
        _ = awaitCartridgeExit(pid: spawned.pid, limit: asked ? CARTRIDGE_STOP_GRACE : 0)
    }
    defer {
        try? spawned.stdout.close()
        try? spawned.stderr.close()
    }

    // A failure is said once the process has ended, with what it wrote on
    // stderr by then.
    func failed(_ message: String, asked: Bool = true) -> DidNotGreet {
        stop(asked: asked)
        return DidNotGreet(description: stderr.quote(message))
    }

    let greeting = CartridgeStartStep { try performHandshakeWithManifest(reader: reader, writer: writer) }
    guard greeting.done.wait(timeout: .now() + limit) == .success else {
        // One that says nothing may not heed a request to end.
        signalCartridge(spawned.pid, SIGKILL)
        greeting.waitOnceStopped()
        throw failed("it was started but did not greet its host within \(Int(limit)) s, so it was stopped", asked: false)
    }
    let manifestData: Data
    switch greeting.outcome! {
    case .success(let result): manifestData = result.manifest
    case .failure(let error): throw failed("HELLO failed: \(error)")
    }

    do {
        let manifest = try JSONDecoder().decode(Manifest.self, from: manifestData)
        stop(asked: true)
        return manifest.capGroups
    } catch {
        let preview = String(data: manifestData.prefix(500), encoding: .utf8) ?? "<non-utf8>"
        throw failed("its manifest cannot be read (\(error)): \(preview)")
    }
}

/// What a cartridge started for one answer writes on a pipe: read on a thread of
/// its own for the process's whole life, so that a full pipe never blocks it, and
/// its end kept (`limit` bytes), or all of it.
final class PipeDrain: @unchecked Sendable {
    /// How much of the end of a cartridge's stderr is quoted.
    static let quoted = 4096
    /// How long the drain is given to read the last lines a stopped cartridge
    /// wrote. What it started may hold the pipe open: what was read by then is
    /// what there is.
    static let grace: DispatchTimeInterval = .milliseconds(500)

    private let lock = NSLock()
    private var kept = Data()
    private let drained = DispatchSemaphore(value: 0)

    init(_ handle: FileHandle, keeping limit: Int? = nil) {
        let thread = Thread { [self] in
            while true {
                let chunk: Data = autoreleasepool { (try? handle.read(upToCount: 65_536)) ?? Data() }
                if chunk.isEmpty { break }
                lock.withLock {
                    kept.append(chunk)
                    if let limit, kept.count > limit { kept = kept.suffix(limit) }
                }
            }
            drained.signal()
        }
        thread.name = "PipeDrain"
        thread.start()
    }

    /// What was written. Call it once the process has ended.
    func read() -> Data {
        // Signalled once: put back for any later reader.
        if drained.wait(timeout: .now() + Self.grace) == .success { drained.signal() }
        return lock.withLock { kept }
    }

    /// `message`, followed by what the cartridge wrote when it wrote anything.
    /// Call it once the process has ended.
    func quote(_ message: String) -> String {
        let said = read()
        let text = String(decoding: said, as: UTF8.self)
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return message }
        var trimmed = text
        while let last = trimmed.last, last.isWhitespace { trimmed.removeLast() }
        return "\(message)\n--- cartridge stderr (last \(said.count) bytes) ---\n\(trimmed)"
    }
}

// MARK: - Discovery

/// How many cartridges are hashed at the same time.
private let together = 8

/// Run `work` over the places `0..<count`, `together` at a time.
private func each(_ count: Int, _ work: @escaping @Sendable (Int) -> Void) {
    let workers = OperationQueue()
    workers.maxConcurrentOperationCount = together
    for place in 0..<count { workers.addOperation { work(place) } }
    workers.waitUntilAllOperationsAreFinished()
}

/// What several threads come to, each in its place.
private final class Places<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var places: [T?]

    init(_ count: Int) { places = Array(repeating: nil, count: count) }

    subscript(_ place: Int) -> T? {
        get { lock.lock(); defer { lock.unlock() }; return places[place] }
        set { lock.lock(); places[place] = newValue; lock.unlock() }
    }

    /// All of them, once every place is filled.
    var all: [T] {
        lock.lock()
        defer { lock.unlock() }
        return places.map { place in
            guard let place else { preconditionFailure("BUG: a place was left empty") }
            return place
        }
    }
}

/// A cartridge the scan came to, with what its folder says of it.
private struct Scanned: Sendable {
    let versionDir: String
    let id: String
    let channel: CartridgeChannel
    let registryURL: String?
    let version: String
    /// The install that was read, as it was before anything of it was.
    let install: InstallMark
    let onDisk: Result<OnDisk, CartridgeRefused>

    /// Its full identity, its directory's hash being `sha256`.
    func address(_ sha256: String) -> CartridgeAddress {
        CartridgeAddress(registryURL: registryURL, channel: channel, id: id, version: version, sha256: sha256)
    }

    /// The hash it goes by because it has greeted (`Greetings.name`). A bundled one
    /// goes by what its build recorded, and is held to it at each start.
    func name(in greetings: Greetings, since: UInt64) -> String? {
        guard case .success(let onDisk) = onDisk, onDisk.recorded == nil else { return nil }
        return greetings.name(of: install, entry: onDisk.cartridge.entry, interpreter: onDisk.cartridge.interpreter, since: since)
    }
}

/// A cartridge with no fault on disk. `recorded`: a bundled one's record in its
/// build's signed bundle manifest.
private struct OnDisk: Sendable {
    let cartridge: CartridgeJson
    let recorded: BundledCartridge?
}

/// The attachment error a cartridge is refused with.
private struct CartridgeRefused: Error { let error: CartridgeAttachmentError }

/// WHAT ONE LOOK FOUND: every cartridge under `{root}/{slug}/{channel}/`, the one
/// version of each that the host takes, and where it stands by what is on disk,
/// what the host's owner knows, and who has greeted. It starts nobody, so it is
/// over at once: whoever has to greet first is held back, and named in `toGreet`.
public struct Look: Sendable {
    fileprivate let found: [Considered]
    fileprivate let greetings: Greetings
    /// When it began, as `greetings` counts.
    fileprivate let began: UInt64

    /// Look at `cartridgesRoot`. An empty or absent root is not an error: nothing
    /// is installed. A root or a folder in it that cannot be read is one. Blocking.
    @available(macOS 10.15.4, iOS 13.4, *)
    public static func at(
        _ cartridgesRoot: String, identity: DiscoveryIdentity, policy: DiscoveryPolicy = OpenPolicy(), greetings: Greetings
    ) throws -> Look {
        let began = greetings.now
        let scanned = try scanCartridges(cartridgesRoot, identity: identity)

        // Each one's hash, which is part of what it is. A bundled cartridge's is the
        // one its build recorded.
        let hashes = Places<Result<String, Error>>(scanned.count)
        each(scanned.count) { place in
            hashes[place] = Result {
                try (try? scanned[place].onDisk.get())?.recorded?.sha256 ?? computeCartridgeDirectoryHash(atPath: scanned[place].versionDir)
            }
        }
        // One that has greeted goes by the hash it was decided under, and not by what
        // it has written beside itself since.
        let names = zip(scanned, hashes.all).map { one, hash in
            hash.map { one.name(in: greetings, since: began) ?? $0 }
        }
        let found = scanned.indices.map { [hashes = hashes.all, originals = originals(scanned, names)] place -> Considered in
            var unhashed: String?
            if case .failure(let why) = hashes[place] { unhashed = "\(why)" }
            return Considered(
                scanned: scanned[place], sha256: (try? names[place].get()) ?? "", bytes: (try? hashes[place].get()) ?? "", unhashed: unhashed,
                original: originals[place], policy: policy, greetings: greetings)
        }
        return Look(found: found, greetings: greetings, began: began)
    }

    /// Who is to be greeted.
    public var toGreet: [ToGreet] { found.compactMap(\.toGreet) }

    /// Of what stood in `picture`, what could go on standing in the place of one
    /// this look holds back for its greeting, with whether its bytes are still
    /// where they were. Reads the folders of those. Blocking.
    public func formers(_ picture: Picture?) -> Formers {
        var there: Set<Place> = []
        for one in found where one.toGreet != nil {
            for former in picture?.formers(of: one) ?? [] {
                let place = Place(former)
                if stillHolds(place, former, beside: one) { there.insert(place) }
            }
        }
        return Formers(there: there)
    }

    /// Whether the folder of `former` still holds it: the install that goes by its
    /// hash, or its very bytes.
    private func stillHolds(_ place: Place, _ former: DiscoveredCartridge, beside one: Considered) -> Bool {
        if case .directory(let entryPoint, _, let versionDir, _, _, _, _, _, _, _) = former,
           greetings.goes(InstallMark(versionDir).starting(entryPoint), by: place.sha256) { return true }
        let now = place.versionDir == one.scanned.versionDir
            ? one.sha256 : try? computeCartridgeDirectoryHash(atPath: place.versionDir)
        return now == place.sha256
    }

    /// The picture of what this look found, in place of `standing`, whose `formers`
    /// were read. What was attached of a cartridge goes on standing until its new
    /// artifact has greeted, for as long as it can be called, and one that failed
    /// to greet stays refused while it is tried again (the model's `formerStays`).
    /// `runs`: whether the cartridge has a process.
    public func picture(after standing: Picture? = nil, formers: Formers = .none, runs: (CartridgeAddress) -> Bool = { _ in false }) -> Picture {
        Picture(ones: found.map { one in
            var one = one
            guard one.toGreet != nil else { return one }
            one.former = standing?.formers(of: one).lazy.map { Former(cartridge: $0, replaced: !formers.there.contains(Place($0))) }.first {
                StandingModel.formerStays(
                    $0.cartridge.standing, same: $0.cartridge.address == one.stands.address,
                    callable: !$0.replaced || runs($0.cartridge.address), now: one.stands.standing)
            }
            return one
        }, began: began)
    }
}

/// A folder, and the bytes that stood in it.
private struct Place: Hashable, Sendable {
    let versionDir: String
    let sha256: String

    init(_ cartridge: DiscoveredCartridge) {
        versionDir = cartridge.versionDir
        sha256 = cartridge.address.sha256
    }
}

/// What a look read of the cartridges that stood before it.
public struct Formers: Sendable {
    /// Those whose bytes are still where they were.
    fileprivate let there: Set<Place>

    /// Nothing stood before.
    public static let none = Formers(there: [])
}

/// What stands in the place of a cartridge that has not greeted yet.
private struct Former: Sendable {
    var cartridge: DiscoveredCartridge
    /// Its folder is gone or holds other bytes: it is called while its process
    /// runs, and never started.
    let replaced: Bool
}

/// A cartridge a look came to, with everything the look read of it, and where it
/// stands by that.
private struct Considered: Sendable {
    let scanned: Scanned
    /// The hash it goes by. Empty when the directory cannot be read.
    private(set) var sha256: String
    /// The hash its directory has.
    private var bytes: String
    private let unhashed: String?
    /// The folder of the installed cartridge this one is a copy of.
    private let original: String?

    /// Where it stands by itself.
    private(set) var stands: DiscoveredCartridge
    /// Set exactly when it is held back for its greeting.
    private(set) var toGreet: ToGreet?
    /// What stands in its place meanwhile.
    var former: Former?

    init(
        scanned: Scanned, sha256: String, bytes: String, unhashed: String?, original: String?, policy: DiscoveryPolicy, greetings: Greetings
    ) {
        self.scanned = scanned
        self.sha256 = sha256
        self.bytes = bytes
        self.unhashed = unhashed
        self.original = original
        (stands, toGreet) = Self.decide(scanned, sha256: sha256, unhashed: unhashed, original: original, policy: policy, greetings: greetings)
    }

    /// What is announced: the cartridge, or what stands in its place.
    var announced: DiscoveredCartridge { former?.cartridge ?? stands }

    /// Its greeting has ended, and `now` is the hash of its folder since: decide
    /// where it stands. Nothing stands in its place any more once it is decided.
    mutating func decide(policy: DiscoveryPolicy, greetings: Greetings, now: String?) {
        if let now { (sha256, bytes) = (now, now) }
        (stands, toGreet) = Self.decide(scanned, sha256: sha256, unhashed: unhashed, original: original, policy: policy, greetings: greetings)
        if toGreet == nil { former = nil }
    }

    mutating func refuse(_ error: CartridgeAttachmentError) {
        stands = stands.refused(error)
        toGreet = nil
    }

    /// The hash it goes by, when its greeting ended after the look had read who had
    /// greeted.
    func newName(in greetings: Greetings, since: UInt64) -> String? {
        guard unhashed == nil, greetings.ended(scanned.install, since: since) else { return nil }
        return scanned.name(in: greetings, since: since)
    }

    /// Have what it said known under the bytes it has now, for the next process.
    /// Returns every hash that is its own.
    func remember(in greetings: Greetings) -> [String] {
        if bytes != sha256, case .success(let onDisk) = scanned.onDisk, onDisk.recorded == nil {
            func key(_ sha256: String) -> GreetingKey {
                GreetingKey(sha256: sha256, entry: onDisk.cartridge.entry, interpreter: onDisk.cartridge.interpreter)
            }
            if let said = greetings.of(key(sha256)), case .said = said { greetings.keep(key(bytes), said) }
        }
        return [sha256, bytes]
    }

    /// Where a cartridge stands, and how it is greeted when it is held back for
    /// that, decided by the proved model (`CapDAG.Registry.Standing.standingOf`).
    private static func decide(
        _ found: Scanned, sha256: String, unhashed: String?, original: String?, policy: DiscoveryPolicy, greetings: Greetings
    ) -> (DiscoveredCartridge, ToGreet?) {
        let asked = FoundCartridge(
            versionDir: found.versionDir, id: found.id, channel: found.channel, registryURL: found.registryURL,
            version: found.version, sha256: sha256, arrivedUnixSeconds: arrived(found.versionDir))

        // Everything asked is asked here, and the model says what decides.
        let copy = policy.copyOfOwn(asked) ?? original.map {
            "\(asked.id) \(asked.version) is installed in \($0), and there is a copy of it in \(asked.versionDir). Remove the copy."
        }
        var sound: OnDisk?
        var fault: CartridgeAttachmentError?
        switch (found.onDisk, unhashed) {
        case (.failure(let refused), _): fault = refused.error
        case (.success, let why?):
            fault = .now(kind: .entryPointMissing, message: "Cartridge directory not hashable at '\(asked.versionDir)': \(why)")
        case (.success(let onDisk), nil): sound = onDisk
        }
        let entryPoint = sound?.cartridge.resolveEntryPoint(asked.versionDir)
        let quarantined = entryPoint.flatMap { policy.quarantined(asked, entryPoint: $0) }
        let disabled = policy.disabled(asked)
        let listing = policy.listing(asked)
        let key = sound.map { GreetingKey(sha256: sha256, entry: $0.cartridge.entry, interpreter: $0.cartridge.interpreter) }
        let greeted = sound?.recorded.map { Greeted.said($0.capGroups) } ?? key.flatMap { greetings.of($0) }
        if case .said = greeted, sound?.recorded == nil { greetings.know(found.install, as: sha256) }
        let voucher: StandingModel.Voucher
        switch listing {
        case .listed: voucher = .registry(held: .listed)
        case .notListed: voucher = .registry(held: .notListed)
        case .noAnswer: voucher = .registry(held: nil)
        }
        let greeting: StandingModel.Greeting
        switch greeted {
        case .said: greeting = .greeted
        case .failed: greeting = .failed
        case nil: greeting = .notYet
        }
        let standing = StandingModel.of(StandingModel.Facts(
            copy: copy != nil, faulty: fault != nil, quarantined: quarantined != nil, disabled: disabled != nil,
            voucher: voucher, greeting: greeting))

        /// The words of what the model refuses for, which it was told of.
        func said(_ words: String?) -> String {
            guard let words else { preconditionFailure("BUG: the model refuses \(asked.versionDir) for what it was not told") }
            return words
        }
        var toGreet: ToGreet?
        let error: CartridgeAttachmentError
        switch standing {
        case .attached:
            guard let sound, let entryPoint, case .said(let capGroups) = greeted else { preconditionFailure("BUG: attached without a greeting") }
            return (.directory(
                entryPoint: entryPoint, interpreter: sound.cartridge.interpreter, versionDir: asked.versionDir, id: asked.id,
                channel: asked.channel, registryURL: asked.registryURL, version: asked.version, capGroups: capGroups, sha256: sha256,
                bundled: sound.recorded != nil), nil)
        case .heldBack(awaits: .registry):
            guard case .noAnswer(let why) = listing else { preconditionFailure("BUG: held back though its registry has answered") }
            error = .now(kind: .registryUnverified, message: why)
        case .heldBack(awaits: .greeting):
            toGreet = ToGreet(key: key!, versionDir: asked.versionDir, entryPoint: entryPoint!, install: found.install)
            error = .now(kind: .awaitsGreeting, message: "It is being started for the first time, to see what it can do.")
        case .refused(let reason):
            switch reason {
            case .copy: error = .now(kind: .duplicate, message: said(copy))
            case .faulty:
                guard let fault else { preconditionFailure("BUG: refused for a fault it does not have") }
                error = fault
            case .quarantined: error = .now(kind: .quarantined, message: said(quarantined))
            case .disabled: error = .now(kind: .disabled, message: said(disabled))
            case .notListed:
                guard case .notListed(let why) = listing else { preconditionFailure("BUG: refused as not listed, which it is") }
                error = .now(kind: .notListed, message: why)
            case .noGreeting:
                guard case .failed(let why, let at) = greeted else { preconditionFailure("BUG: refused for a greeting that did not fail") }
                error = CartridgeAttachmentError(kind: .handshakeFailed, message: why, detectedAtUnixSeconds: at)
            }
        }
        var declared = greetings.declared(sha256)
        if case .said(let capGroups) = greeted { declared = capURNs(capGroups) }
        return (.incompatible(
            versionDir: asked.versionDir, id: asked.id, channel: asked.channel, registryURL: asked.registryURL,
            version: asked.version, sha256: sha256, declaredCaps: declared, error: error), toGreet)
    }
}

/// WHAT IS INSTALLED, WHOLE, each with where it stands: what a host announces. A
/// look makes it, and between two looks it changes only as a greeting ends or a
/// person disables a cartridge.
public struct Picture: Sendable {
    private var ones: [Considered]
    /// When its look began, as the greetings count.
    private let began: UInt64

    fileprivate init(ones: [Considered], began: UInt64) {
        self.ones = ones
        self.began = began
        refuseTwins()
    }

    /// What is announced. In the place of one that has not greeted yet stands its
    /// former, where that goes on being called.
    public var cartridges: [DiscoveredCartridge] { ones.map(\.announced) }

    /// What the look itself found, whoever stands in its place.
    public var found: [DiscoveredCartridge] { ones.map(\.stands) }

    /// Who is still to be greeted.
    public var toGreet: [ToGreet] { ones.compactMap(\.toGreet) }

    /// What a host is told of it.
    public var roster: Roster {
        Roster.of(cartridges, replaced: Set(ones.compactMap { $0.former?.replaced == true ? $0.announced.address : nil }))
    }

    /// The greeting of `one` has ended, and is kept under `sha256`: decide, by what
    /// `policy` says now, about that install, whatever bytes the look read there, and
    /// about the same bytes in another folder. An install that landed in its folder
    /// meanwhile is not meant. Returns whether any was.
    @discardableResult
    public mutating func decide(_ one: ToGreet, sha256: String, policy: DiscoveryPolicy, greetings: Greetings) -> Bool {
        var any = false
        for at in ones.indices {
            if ones[at].scanned.install == one.install {
                ones[at].decide(policy: policy, greetings: greetings, now: sha256)
            } else if ones[at].scanned.versionDir != one.versionDir && ones[at].toGreet?.key == one.key {
                ones[at].decide(policy: policy, greetings: greetings, now: nil)
            } else { continue }
            any = true
        }
        refuseTwins()
        return any
    }

    /// Decide about everyone whose greeting has ended since the look read who had.
    public mutating func decide(policy: DiscoveryPolicy, greetings: Greetings) {
        for at in ones.indices {
            let name = ones[at].newName(in: greetings, since: began)
            if name != nil || ones[at].toGreet.map({ greetings.of($0.key) != nil }) == true {
                ones[at].decide(policy: policy, greetings: greetings, now: name)
            }
        }
        refuseTwins()
    }

    /// Refuse, for `error` and from now on, each cartridge `which` names that is
    /// attached or waits to greet.
    public mutating func refuse(_ error: CartridgeAttachmentError, which: (DiscoveredCartridge) -> Bool) {
        for at in ones.indices {
            let waited = ones[at].toGreet != nil
            if (ones[at].stands.standing == .attached || waited) && which(ones[at].stands) { ones[at].refuse(error) }
            guard let former = ones[at].former else { continue }
            if former.cartridge.standing == .attached && which(former.cartridge) {
                // Said until the next look, so that its host stops it at once.
                ones[at].former?.cartridge = former.cartridge.refused(error)
            } else if ones[at].toGreet == nil {
                ones[at].former = nil
            }
        }
    }

    /// Give each cartridge that is held back for its registry the reason `why` has
    /// by now; nil leaves it the one it has.
    public mutating func restate(_ why: (DiscoveredCartridge) -> String?) {
        for at in ones.indices {
            guard case .incompatible(_, _, _, _, _, _, _, let error) = ones[at].stands, error.kind == .registryUnverified,
                  let now = why(ones[at].stands), now != error.message else { continue }
            ones[at].refuse(.now(kind: .registryUnverified, message: now))
        }
    }

    /// Let no former stand any more that can no longer be called: its bytes are
    /// gone, and it has no process.
    public mutating func dropFormers(runs: (CartridgeAddress) -> Bool) {
        for at in ones.indices {
            guard let former = ones[at].former, former.replaced, !runs(former.cartridge.address) else { continue }
            ones[at].former = nil
        }
    }

    /// Have what is kept be of the cartridges in this picture, those that stand in
    /// another's place included, by the hash each goes by and by the one its folder
    /// has. What was kept since the look began is not its to forget.
    public func forgetGone(_ greetings: Greetings) {
        greetings.retain(Set(ones.flatMap { $0.remember(in: greetings) } + cartridges.map(\.address.sha256)), since: began)
    }

    /// Who could go on standing in the place of `one`: what was announced of the
    /// same cartridge (registry, channel, id), of whatever version, an attached
    /// one first.
    fileprivate func formers(of one: Considered) -> [DiscoveredCartridge] {
        let address = one.stands.address
        let same = ones.flatMap { [$0.announced, $0.stands] }.filter {
            $0.address.registryURL == address.registryURL && $0.address.channel == address.channel && $0.address.id == address.id
        }
        return same.filter { $0.standing == .attached } + same.filter { $0.standing != .attached }
    }

    /// Refuse the twins among what the look attaches.
    private mutating func refuseTwins() {
        let attached = ones.indices.filter { ones[$0].stands.standing == .attached }
        for twin in twins(attached.map { ones[$0].stands.address.description }, place: { ones[attached[$0]].stands.versionDir }) {
            ones[attached[twin.at]].refuse(.now(kind: .duplicate, message: twin.message))
        }
    }
}

/// Discover every cartridge under `cartridgesRoot`, for whoever wants one whole
/// answer: a look, and then the greeting of each that has to, together, for no
/// longer than one may take. One that has not greeted by then is still held back.
/// Blocking.
@available(macOS 10.15.4, iOS 13.4, *)
public func discoverCartridges(
    _ cartridgesRoot: String, identity: DiscoveryIdentity, policy: DiscoveryPolicy = OpenPolicy(),
    greetings: Greetings = Greetings(), watch: GreetingWatch = Unwatched(), limit: TimeInterval = CARTRIDGE_START_TIMEOUT
) throws -> [DiscoveredCartridge] {
    let held = Held(try Look.at(cartridgesRoot, identity: identity, policy: policy, greetings: greetings).picture())
    let deadline = DispatchTime.now() + limit + CARTRIDGE_STOP_GRACE
    let greeter = Greeter(greetings: greetings, watch: watch, limit: limit) { one, end in
        held.lock.withLock {
            held.greeter?.release(one)
            switch end {
            case .kept(let sha256): held.picture.decide(one, sha256: sha256, policy: policy, greetings: greetings)
            case .replaced: held.replaced.insert(one.versionDir)
            }
        }
        held.ended.signal()
    }
    held.greeter = greeter
    while true {
        let isOver = held.lock.withLock {
            let waiting = held.picture.toGreet.filter { !held.replaced.contains($0.versionDir) }
            if !waiting.isEmpty { greeter.greet(waiting) }
            return waiting.isEmpty
        }
        if isOver { break }
        if held.ended.wait(timeout: deadline) == .timedOut { break }
    }
    return held.lock.withLock { held.picture.cartridges }
}

/// The picture `discoverCartridges` waits for.
private final class Held: @unchecked Sendable {
    let lock = NSLock()
    let ended = DispatchSemaphore(value: 0)
    var picture: Picture
    /// Who greets for it, while it is waited for.
    weak var greeter: Greeter?
    /// Where another install landed meanwhile.
    var replaced: Set<String> = []

    init(_ picture: Picture) { self.picture = picture }
}

/// Whether `versionDir` is under the folder a cartridge `id` is installed in,
/// `{id}/{version}/`.
private func inItsOwnFolder(_ versionDir: String, _ id: String) -> Bool {
    ((versionDir as NSString).deletingLastPathComponent as NSString).lastPathComponent.caseInsensitiveCompare(id) == .orderedSame
}

/// For each cartridge the scan came to, the folder of the installed one it is a
/// copy of: one of the same full identity, which stands in the folder of its
/// name where this one does not.
private func originals(_ scanned: [Scanned], _ hashes: [Result<String, Error>]) -> [String?] {
    let identities = zip(scanned, hashes).map { found, hash in (try? hash.get()).map { found.address($0) } }
    var placed: [CartridgeAddress: String] = [:]
    for (found, identity) in zip(scanned, identities) where inItsOwnFolder(found.versionDir, found.id) {
        if let identity, placed[identity] == nil { placed[identity] = found.versionDir }
    }
    return zip(scanned, identities).map { found, identity in
        inItsOwnFolder(found.versionDir, found.id) ? nil : identity.flatMap { placed[$0] }
    }
}

/// Of `cartridges`, by their full identities, those that share theirs with
/// another (`CapDAG.Registry.Standing.twinsOf`), each with what it is refused
/// with. `place` says where the one at an index is.
///
/// A call is addressed to a cartridge by its identity, so two of one identity
/// cannot be addressed apart, and neither is attached.
func twins(_ cartridges: [String], place: (Int) -> String) -> [(at: Int, message: String)] {
    let found = StandingModel.twins(cartridges)
    return found.map { at in
        let places = found.filter { cartridges[$0] == cartridges[at] }.map(place)
        return (at, "cartridge \(cartridges[at]) is on this host \(places.count) times (\(places.joined(separator: ", "))): "
            + "a call is addressed to a cartridge by its identity, so none of them is attached; remove all but one")
    }
}

/// Read the tree of installed cartridges, starting none.
@available(macOS 10.15.4, iOS 13.4, *)
private func scanCartridges(_ cartridgesRoot: String, identity: DiscoveryIdentity) throws -> [Scanned] {
    var scanned: [Scanned] = []
    let fm = FileManager.default
    var isDir: ObjCBool = false
    guard fm.fileExists(atPath: cartridgesRoot, isDirectory: &isDir), isDir.boolValue else {
        return scanned
    }

    // Scan EVERY registry folder present on disk — full macOS parity. The
    // host's baked registry does NOT restrict which folders are scanned; each
    // cartridge is validated in place against the registry folder it sits
    // under, as the charter stored there names it. The channel folder IS
    // still pinned to the host's channel.
    let slugNames: [String]
    do {
        slugNames = try fm.contentsOfDirectory(atPath: cartridgesRoot)
    } catch {
        throw CartridgeDiscoveryError.readDirFailed(path: cartridgesRoot, underlying: "\(error)")
    }

    for slugName in slugNames.sorted() {
        let slugDir = (cartridgesRoot as NSString).appendingPathComponent(slugName)
        var slugIsDir: ObjCBool = false
        guard fm.fileExists(atPath: slugDir, isDirectory: &slugIsDir), slugIsDir.boolValue else {
            continue
        }
        // {slug}/v{cartridgeRegistryVersion}/{channel}/… — the registry regime
        // version is a path level pinned to the host's version (like channel).
        let versionDir = (slugDir as NSString).appendingPathComponent("v\(identity.cartridgeRegistryVersion)")
        let scanRoot = (versionDir as NSString).appendingPathComponent(identity.channel.asString)
        var scanIsDir: ObjCBool = false
        guard fm.fileExists(atPath: scanRoot, isDirectory: &scanIsDir), scanIsDir.boolValue else {
            // This slug has no subtree for the host's (version, channel) — skip.
            continue
        }
        // The folder is what its stored charter names, never what its own name
        // says. A folder whose charter is missing or refused still has its
        // cartridges surfaced — each as misplaced, with the reason — so the
        // operator sees what is there and why none of it runs.
        let folder = Result { try identity.openFolder(slugDir) }
        try scanChannelRoot(scanRoot: scanRoot, slugDir: slugDir, folder: folder, identity: identity, scanned: &scanned)
    }

    return scanned
}

/// The one of a cartridge's version directories a host shows: in a registry's
/// folder the newest built for its own fabric manifest (`heldVersionDir`); in
/// the dev folder, or one whose charter does not open, the newest.
public func shownVersionDir(_ versionDirs: [String], in folder: Result<RegistryFolder, Error>, pin: UInt32) -> String? {
    if case .success(let opened) = folder, case .chartered = opened {
        return heldVersionDir(versionDirs, in: opened, pin: pin)
    }
    return newestVersionDir(versionDirs)
}

/// Scan one `{slug}/{channel}/` root: each cartridge name directory's shown
/// version, read against the host identity and the registry folder it sits
/// under — opened through the charter stored in it, or why it could not be.
@available(macOS 10.15.4, iOS 13.4, *)
private func scanChannelRoot(
    scanRoot: String,
    slugDir: String,
    folder: Result<RegistryFolder, Error>,
    identity: DiscoveryIdentity,
    scanned: inout [Scanned]
) throws {
    let fm = FileManager.default
    func directories(in dir: String) throws -> [String] {
        do {
            return try fm.contentsOfDirectory(atPath: dir).sorted().map { (dir as NSString).appendingPathComponent($0) }.filter {
                var isDir: ObjCBool = false
                return fm.fileExists(atPath: $0, isDirectory: &isDir) && isDir.boolValue
            }
        } catch {
            throw CartridgeDiscoveryError.readDirFailed(path: dir, underlying: "\(error)")
        }
    }

    for nameDir in try directories(in: scanRoot) {
        // A version folder without a `cartridge.json` is an install under way,
        // or what is left of one. It is no version yet, so one that is
        // installed beside it goes on running; alone, it is said to be that.
        let versionDirs = try directories(in: nameDir)
        let recorded = versionDirs.filter {
            fm.fileExists(atPath: ($0 as NSString).appendingPathComponent("cartridge.json"))
        }
        guard let versionDir = shownVersionDir(recorded, in: folder, pin: identity.fabricManifestVersion)
            ?? newestVersionDir(versionDirs) else {
            continue
        }
        let folderName = (nameDir as NSString).lastPathComponent
        let folderVersion = (versionDir as NSString).lastPathComponent
        var install = InstallMark(versionDir)
        func faulty(registryURL: String?, _ kind: CartridgeAttachmentErrorKind, _ message: String) -> Scanned {
            Scanned(
                versionDir: versionDir, id: folderName, channel: identity.channel, registryURL: registryURL,
                version: folderVersion, install: install, onDisk: .failure(CartridgeRefused(error: .now(kind: kind, message: message))))
        }

        // A folder with no charter that opens makes every cartridge in it
        // misplaced, for the charter's reason.
        let registryFolder: RegistryFolder
        switch folder {
        case .success(let opened): registryFolder = opened
        case .failure(let error):
            scanned.append(faulty(registryURL: nil, .misplaced, "the registry folder \(slugDir) has no charter that reads: \(error)"))
            continue
        }

        guard !recorded.isEmpty else {
            scanned.append(faulty(
                registryURL: registryFolder.anchor, .manifestInvalid,
                "\(versionDir) has no cartridge.json, the record of what is installed there: its install has not finished, or was taken away in part. Install it again."))
            continue
        }

        // read_from_dir enforces the charter rule against the folder the
        // cartridge ACTUALLY sits in: its declared registry_url must be the
        // folder's anchor.
        let cj: CartridgeJson
        do {
            cj = try CartridgeJson.readFromDir(versionDir, folder: registryFolder)
        } catch let e as CartridgeJsonError {
            scanned.append(faulty(
                registryURL: registryFolder.anchor, e.isRegistryFolderMismatch ? .misplaced : .manifestInvalid,
                "cartridge.json failed to load in the registry folder '\(registryFolder.slug)': \(e)"))
            continue
        }

        install = install.starting(cj.resolveEntryPoint(versionDir))

        let onDisk: Result<OnDisk, CartridgeRefused>
        switch admission(cj, terms: identity.attachTerms) {
        case .failure(let refused):
            onDisk = .failure(CartridgeRefused(error: refused.at(unixSecondsNow())))
        case .success where !inItsOwnFolder(versionDir, cj.name) || cj.version != folderVersion:
            // `{name}/{version}/` is where an installer lays it: anywhere else
            // it was copied or renamed by hand.
            onDisk = .failure(CartridgeRefused(error: .now(
                kind: .misplaced,
                message: "cartridge.json says it is \(cj.name) \(cj.version), and it lies in the folder \(folderName)/\(folderVersion). Install it again.")))
        // A bundled cartridge is neither started nor hashed here: its build's
        // signed bundle manifest records the caps a probe would learn, and a
        // host holds its bytes to the recorded hash when it starts it, which
        // is when they are about to run.
        case .success(.bundled(let recorded)): onDisk = .success(OnDisk(cartridge: cj, recorded: recorded))
        case .success(.probe): onDisk = .success(OnDisk(cartridge: cj, recorded: nil))
        }
        scanned.append(Scanned(
            versionDir: versionDir, id: cj.name, channel: cj.channel, registryURL: cj.registryURL, version: cj.version,
            install: install, onDisk: onDisk))
    }
}

// MARK: - The roster of a host

/// A cartridge a host attaches, started when it is called. Its identity is
/// `address`, its directory's hash included: the same version with other bytes
/// is another cartridge.
public struct RegisteredDirSpec: Sendable {
    public let entryPoint: String
    /// The interpreter a script entry is started under, as its install recorded
    /// it (`CartridgeJson.interpreter`).
    public let interpreter: String?
    public let versionDir: String
    public let address: CartridgeAddress
    public let capGroups: [CapGroup]
    /// It is a bundled cartridge, whose directory is held to its hash each time
    /// it is started.
    public let bundled: Bool
    /// Its folder is gone or holds other bytes, and the new ones have not greeted
    /// yet: it is called while its process runs, and never started.
    public let replaced: Bool

    public init(
        entryPoint: String, interpreter: String? = nil, versionDir: String, address: CartridgeAddress, capGroups: [CapGroup], bundled: Bool,
        replaced: Bool = false
    ) {
        self.entryPoint = entryPoint
        self.interpreter = interpreter
        self.versionDir = versionDir
        self.address = address
        self.capGroups = capGroups
        self.bundled = bundled
        self.replaced = replaced
    }
}

/// A cartridge a host refuses or holds back, in the folder it lies in: two of one
/// identity, as a cartridge and a copy of it, are each refused for their own reason.
public struct RefusedDirSpec: Sendable {
    public let versionDir: String
    /// What is announced of it, with why. The folder is not.
    public let record: InstalledCartridgeRecord

    public init(versionDir: String, record: InstalledCartridgeRecord) {
        precondition(record.attachmentError != nil, "BUG: a cartridge is refused without saying why")
        self.versionDir = versionDir
        self.record = record
    }
}

/// What one discovery found, whole: everything installed, each attached or with
/// why it is not. A host takes it in place of the one before
/// (`CartridgeHost.syncRoster`).
public struct Roster: Sendable {
    /// The cartridges the host attaches, started when they are called.
    public let attached: [RegisteredDirSpec]
    /// Each one refused or held back: never started, and announced with why.
    public let refused: [RefusedDirSpec]

    public init(attached: [RegisteredDirSpec] = [], refused: [RefusedDirSpec] = []) {
        self.attached = attached
        self.refused = refused
    }

    /// The roster of what a discovery found. `replaced`: those of them whose bytes
    /// are no longer where they were.
    public static func of(_ discovered: [DiscoveredCartridge], replaced: Set<CartridgeAddress> = []) -> Roster {
        var attached: [RegisteredDirSpec] = []
        var refused: [RefusedDirSpec] = []
        for cartridge in discovered {
            switch cartridge {
            case .directory(let entryPoint, let interpreter, let versionDir, _, _, _, _, let capGroups, _, let bundled):
                attached.append(RegisteredDirSpec(
                    entryPoint: entryPoint, interpreter: interpreter, versionDir: versionDir, address: cartridge.address,
                    capGroups: capGroups, bundled: bundled, replaced: replaced.contains(cartridge.address)))
            case .incompatible(let versionDir, let id, let channel, let registryURL, let version, let sha256, let declaredCaps, let error):
                refused.append(RefusedDirSpec(versionDir: versionDir, record: InstalledCartridgeRecord(
                    registryURL: registryURL, id: id, channel: channel.asString, version: version, sha256: sha256,
                    attachmentError: error, declaredCaps: declaredCaps, runtimeStats: nil)))
            }
        }
        return Roster(attached: attached, refused: refused)
    }
}
