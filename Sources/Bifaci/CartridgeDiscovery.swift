//
//  CartridgeDiscovery.swift
//  Bifaci
//
//  Shared cartridge discovery: the on-disk scan + identity validation +
//  HELLO probe that classifies each installed cartridge version directory as
//  attachable (`directory`) or `incompatible`. A bundled cartridge is not
//  probed: its build's signed bundle manifest records what the probe would
//  learn, and its bytes are held to that manifest when a host starts it.
//  Mirrors `capdag/src/cartridge_discovery.rs`.
//
//  Managed layout (relative to the root passed to `discoverCartridges`):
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
/// - `directory` — passed every check, and its caps are known: from its HELLO
///   probe, or, for a bundled cartridge, from its build's signed bundle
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

    /// Whether `entryPoint` is to be started while no other is. For a host that
    /// may itself be brought down by a cartridge it greets, and has to be able
    /// to say by which.
    func greetsAlone(_ entryPoint: String) -> Bool
    /// `entryPoint` is about to be started, and has been greeted or given up.
    func greets(_ entryPoint: String)
    func greeted(_ entryPoint: String)
}

extension DiscoveryPolicy {
    public func greetsAlone(_ entryPoint: String) -> Bool { false }
    public func greets(_ entryPoint: String) {}
    public func greeted(_ entryPoint: String) {}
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

/// The cartridges that have greeted this host, by the SHA-256 of their
/// directory, with what each said it can do: a discovery starts none of them
/// again. One that failed is not remembered, and is tried at every discovery.
public final class Greetings: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [String: (entryPoint: String, interpreter: String?, capGroups: [CapGroup])] = [:]

    public init() {}

    /// What the cartridge of these bytes said when it greeted, started the same
    /// way: how it is started is in `cartridge.json`, which the hash leaves out.
    func of(_ sha256: String, entryPoint: String, interpreter: String?) -> [CapGroup]? {
        lock.lock()
        defer { lock.unlock() }
        return held[sha256].flatMap { $0.entryPoint == entryPoint && $0.interpreter == interpreter ? $0.capGroups : nil }
    }

    /// The caps the cartridge of these bytes declared when it greeted.
    func declared(_ sha256: String) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return held[sha256].map { capURNs($0.capGroups) } ?? []
    }

    func remember(_ sha256: String, entryPoint: String, interpreter: String?, capGroups: [CapGroup]) {
        lock.lock()
        defer { lock.unlock() }
        held[sha256] = (entryPoint, interpreter, capGroups)
    }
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

/// Whether the time a cartridge had to greet has run out.
private final class GreetingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var out = false

    var rang: Bool {
        lock.lock()
        defer { lock.unlock() }
        return out
    }

    func ring() {
        lock.lock()
        out = true
        lock.unlock()
    }
}

/// Probe a cartridge binary for its capability surface.
///
/// Spawns the binary, performs the bifaci HELLO handshake, parses the
/// manifest, returns its full `cap_groups`, then kills the process. A binary
/// that fails to spawn, fails HELLO, or returns an unparseable manifest is an
/// error — the caller surfaces it as `handshakeFailed`. So is one that is alive
/// and has not greeted within `limit`, by default the time a host gives a
/// start: it is stopped. A script is started under `interpreter`, the one its
/// install recorded.
@available(macOS 10.15.4, iOS 13.4, *)
public func probeCartridgeCapGroups(
    path: String, interpreter: String? = nil, limit: TimeInterval = CARTRIDGE_START_TIMEOUT
) throws -> [CapGroup] {
    // Through the launcher, because a dev cartridge's entry may be a script.
    // See `Launch`.
    let process = Launch.process(path, interpreter: interpreter)

    let stdinPipe = Pipe()
    let stdoutPipe = Pipe()
    // Its stderr is never this process's: whoever ran it owns that stream.
    // It is drained, and its end quoted if the probe fails.
    let stderrPipe = Pipe()
    process.standardInput = stdinPipe
    process.standardOutput = stdoutPipe
    process.standardError = stderrPipe

    do {
        try process.run()
    } catch {
        throw CartridgeDiscoveryError.readDirFailed(path: path, underlying: "Failed to spawn cartridge \(path): \(error)")
    }
    let stderr = ProbeStderr(stderrPipe.fileHandleForReading)

    let reader = FrameReader(handle: stdoutPipe.fileHandleForReading)
    let writer = FrameWriter(handle: stdinPipe.fileHandleForWriting)

    defer {
        if process.isRunning {
            process.terminate()
        }
    }

    // A failure is said once the process has ended, with what it wrote on
    // stderr by then.
    func failed(_ message: String) -> CartridgeDiscoveryError {
        if process.isRunning {
            process.terminate()
        }
        process.waitUntilExit()
        return CartridgeDiscoveryError.readDirFailed(path: path, underlying: stderr.quote(message))
    }

    // Stopping the process ends its output, which ends the read that waits on
    // it. It is killed: one that says nothing may not heed a request to end.
    let late = GreetingClock()
    let pid = process.processIdentifier
    let clock = DispatchWorkItem {
        late.ring()
        kill(pid, SIGKILL)
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + limit, execute: clock)
    let result: HandshakeResult
    do {
        result = try performHandshakeWithManifest(reader: reader, writer: writer)
        clock.cancel()
    } catch {
        clock.cancel()
        throw failed(late.rang
            ? "cartridge \(path) was started but did not greet its host within \(Int(limit)) s, so it was stopped"
            : "cartridge \(path) HELLO failed: \(error)")
    }

    let manifestData = result.manifest

    do {
        let manifest = try JSONDecoder().decode(Manifest.self, from: manifestData)
        return manifest.capGroups
    } catch {
        let preview = String(data: manifestData.prefix(500), encoding: .utf8) ?? "<non-utf8>"
        throw failed("cartridge \(path) invalid manifest (\(error)): \(preview)")
    }
}

/// What a probed cartridge writes on stderr: drained on a thread of its own
/// for the probe's whole life, its end kept (`limit` bytes) to quote when the
/// probe fails.
final class ProbeStderr: @unchecked Sendable {
    static let limit = 4096
    /// How long the drain is given to read the last lines a stopped cartridge
    /// wrote.
    static let grace: DispatchTimeInterval = .milliseconds(500)

    private let lock = NSLock()
    private var tail = Data()
    private let drained = DispatchSemaphore(value: 0)

    init(_ handle: FileHandle) {
        let thread = Thread { [self] in
            while true {
                let chunk: Data = autoreleasepool { (try? handle.read(upToCount: 65_536)) ?? Data() }
                if chunk.isEmpty { break }
                lock.lock()
                tail.append(chunk)
                if tail.count > Self.limit {
                    tail = tail.suffix(Self.limit)
                }
                lock.unlock()
            }
            drained.signal()
        }
        thread.name = "probeCartridgeCapGroups.stderr"
        thread.start()
    }

    /// `message`, followed by what the cartridge wrote on stderr when it
    /// wrote anything. Call it once the process has ended.
    func quote(_ message: String) -> String {
        _ = drained.wait(timeout: .now() + Self.grace)
        lock.lock()
        let text = String(decoding: tail, as: UTF8.self)
        let count = tail.count
        lock.unlock()
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return message
        }
        var trimmed = text
        while let last = trimmed.last, last.isWhitespace { trimmed.removeLast() }
        return "\(message)\n--- cartridge stderr (last \(count) bytes) ---\n\(trimmed)"
    }
}

// MARK: - Discovery

/// How many cartridges are hashed, and how many greeted, at the same time.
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
private struct Scanned {
    let versionDir: String
    let id: String
    let channel: CartridgeChannel
    let registryURL: String?
    let version: String
    let onDisk: Result<OnDisk, CartridgeRefused>

    /// Its full identity, its directory's hash being `sha256`.
    func address(_ sha256: String) -> CartridgeAddress {
        CartridgeAddress(registryURL: registryURL, channel: channel, id: id, version: version, sha256: sha256)
    }
}

/// A cartridge with no fault on disk. `recorded`: a bundled one's record in its
/// build's signed bundle manifest.
private struct OnDisk {
    let cartridge: CartridgeJson
    let recorded: BundledCartridge?
}

/// The attachment error a cartridge is refused with.
private struct CartridgeRefused: Error { let error: CartridgeAttachmentError }

/// Discover every cartridge under `{cartridgesRoot}/{slug}/{channel}/`, and
/// decide where each stands. Of each cartridge the version the host takes is
/// validated against `identity`, asked of `policy`, and greeted when neither
/// refuses it and `greetings` does not hold it already; the result is the full
/// classified roster (`Roster.of`). An empty/absent scan root is not an error —
/// it yields an empty roster. A real I/O failure reading an existing scan root
/// IS an error. Blocking.
@available(macOS 10.15.4, iOS 13.4, *)
public func discoverCartridges(
    _ cartridgesRoot: String, identity: DiscoveryIdentity, policy: DiscoveryPolicy = OpenPolicy(),
    greetings: Greetings = Greetings(), limit: TimeInterval = CARTRIDGE_START_TIMEOUT
) throws -> [DiscoveredCartridge] {
    let scanned = try scanCartridges(cartridgesRoot, identity: identity)

    // Each one's hash, which is part of what it is. A bundled cartridge's is the
    // one its build recorded.
    let hashes = Places<Result<String, Error>>(scanned.count)
    let dirs = scanned.map(\.versionDir)
    let recorded = scanned.map { found in (try? found.onDisk.get())?.recorded?.sha256 }
    each(scanned.count) { place in
        hashes[place] = Result { try recorded[place] ?? computeCartridgeDirectoryHash(atPath: dirs[place]) }
    }

    // Decided, but for those that have to greet first. The roster keeps the
    // scan's order.
    let roster = Places<DiscoveredCartridge>(scanned.count)
    var toGreet: [(place: Int, versionDir: String, cartridge: CartridgeJson, sha256: String)] = []
    for ((place, found), original) in zip(scanned.enumerated(), originals(scanned, hashes.all)) {
        switch decide(found, hashed: hashes[place]!, original: original, policy: policy, greetings: greetings) {
        case .stands(let classified): roster[place] = classified
        case .greetFirst(let cartridge, let sha256): toGreet.append((place, found.versionDir, cartridge, sha256))
        }
    }

    // Greeted side by side, each within `limit`, so that cartridges that never
    // answer are waited for together and not one after another; those to be
    // greeted alone before the others.
    func greet(_ one: (place: Int, versionDir: String, cartridge: CartridgeJson, sha256: String)) {
        let entryPoint = one.cartridge.resolveEntryPoint(one.versionDir)
        policy.greets(entryPoint)
        roster[one.place] = greetCartridge(
            versionDir: one.versionDir, cj: one.cartridge, sha256: one.sha256, greetings: greetings, limit: limit)
        policy.greeted(entryPoint)
    }
    let alone = toGreet.filter { policy.greetsAlone($0.cartridge.resolveEntryPoint($0.versionDir)) }
    alone.forEach(greet)
    let others = toGreet.filter { one in !alone.contains { $0.place == one.place } }
    let greetOne = UncheckedGreeting { greet(others[$0]) }
    each(others.count) { greetOne.work($0) }
    return refuseTwins(roster.all)
}

/// A piece of work that touches only what guards itself (`Places`, `Greetings`,
/// a `Sendable` policy).
private struct UncheckedGreeting: @unchecked Sendable { let work: (Int) -> Void }

/// What is decided of a cartridge before it is started.
private enum Decided {
    case stands(DiscoveredCartridge)
    case greetFirst(CartridgeJson, sha256: String)
}

/// Where a cartridge stands, by what is on disk, what `policy` says and who has
/// greeted, decided by the proved model (`CapDAG.Registry.Standing.standingOf`).
/// `original` is the folder of the installed cartridge this one is a copy of.
private func decide(
    _ found: Scanned, hashed: Result<String, Error>, original: String?, policy: DiscoveryPolicy, greetings: Greetings
) -> Decided {
    let asked = FoundCartridge(
        versionDir: found.versionDir, id: found.id, channel: found.channel, registryURL: found.registryURL,
        version: found.version, sha256: (try? hashed.get()) ?? "", arrivedUnixSeconds: arrived(found.versionDir))

    // Everything asked is asked here, and the model says what decides.
    let copy = policy.copyOfOwn(asked) ?? original.map {
        "\(asked.id) \(asked.version) is installed in \($0), and there is a copy of it in \(asked.versionDir). Remove the copy."
    }
    var sound: OnDisk?
    var fault: CartridgeAttachmentError?
    switch (found.onDisk, hashed) {
    case (.failure(let refused), _): fault = refused.error
    case (.success, .failure(let why)):
        fault = .now(kind: .entryPointMissing, message: "Cartridge directory not hashable at '\(asked.versionDir)': \(why)")
    case (.success(let onDisk), .success): sound = onDisk
    }
    let entryPoint = sound?.cartridge.resolveEntryPoint(asked.versionDir)
    let quarantined = entryPoint.flatMap { policy.quarantined(asked, entryPoint: $0) }
    let disabled = policy.disabled(asked)
    let listing = policy.listing(asked)
    let known = sound.flatMap { onDisk in
        onDisk.recorded?.capGroups ?? entryPoint.flatMap { greetings.of(asked.sha256, entryPoint: $0, interpreter: onDisk.cartridge.interpreter) }
    }
    let voucher: StandingModel.Voucher
    switch listing {
    case .listed: voucher = .registry(held: .listed)
    case .notListed: voucher = .registry(held: .notListed)
    case .noAnswer: voucher = .registry(held: nil)
    }
    let decision = StandingModel.of(StandingModel.Facts(
        copy: copy != nil, faulty: fault != nil, quarantined: quarantined != nil, disabled: disabled != nil,
        voucher: voucher, greeting: known == nil ? .notYet : .greeted))

    /// The words of what the model refuses for, which it was told of.
    func said(_ words: String?) -> String {
        guard let words else { preconditionFailure("BUG: the model refuses \(asked.versionDir) for what it was not told") }
        return words
    }
    let error: CartridgeAttachmentError
    switch decision {
    case .greet:
        return .greetFirst(sound!.cartridge, sha256: asked.sha256)
    case .stands(.attached):
        return .stands(.directory(
            entryPoint: entryPoint!, interpreter: sound!.cartridge.interpreter, versionDir: asked.versionDir, id: asked.id, channel: asked.channel,
            registryURL: asked.registryURL, version: asked.version, capGroups: known!, sha256: asked.sha256,
            bundled: sound!.recorded != nil))
    case .stands(.heldBack):
        guard case .noAnswer(let why) = listing else { preconditionFailure("BUG: held back though its registry has answered") }
        error = .now(kind: .registryUnverified, message: why)
    case .stands(.refused(let reason)):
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
        case .noGreeting: preconditionFailure("BUG: one not started yet has not failed to greet")
        }
    }
    return .stands(.incompatible(
        versionDir: asked.versionDir, id: asked.id, channel: asked.channel, registryURL: asked.registryURL,
        version: asked.version, sha256: asked.sha256,
        declaredCaps: known.map(capURNs) ?? greetings.declared(asked.sha256), error: error))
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

/// Refuse the twins among what a discovery attaches.
private func refuseTwins(_ roster: [DiscoveredCartridge]) -> [DiscoveredCartridge] {
    var roster = roster
    let attached = roster.indices.compactMap { at -> (at: Int, address: CartridgeAddress)? in
        guard case .directory(_, _, _, let id, let channel, let registryURL, let version, _, let sha256, _) = roster[at] else { return nil }
        return (at, CartridgeAddress(registryURL: registryURL, channel: channel, id: id, version: version, sha256: sha256))
    }
    for twin in twins(attached.map(\.address.description), place: { roster[attached[$0].at].versionDir }) {
        let (at, address) = attached[twin.at]
        guard case .directory(_, _, let versionDir, _, _, _, _, let capGroups, _, _) = roster[at] else {
            preconditionFailure("BUG: only an attached cartridge is a twin")
        }
        roster[at] = .incompatible(
            versionDir: versionDir, id: address.id, channel: address.channel, registryURL: address.registryURL,
            version: address.version, sha256: address.sha256, declaredCaps: capURNs(capGroups),
            error: .now(kind: .duplicate, message: twin.message))
    }
    return roster
}

/// Start the cartridge in `versionDir` for what it can do, and classify it by
/// whether it says so. What it said is remembered.
@available(macOS 10.15.4, iOS 13.4, *)
private func greetCartridge(
    versionDir: String, cj: CartridgeJson, sha256: String, greetings: Greetings, limit: TimeInterval
) -> DiscoveredCartridge {
    let entryPoint = cj.resolveEntryPoint(versionDir)
    do {
        let capGroups = try probeCartridgeCapGroups(path: entryPoint, interpreter: cj.interpreter, limit: limit)
        greetings.remember(sha256, entryPoint: entryPoint, interpreter: cj.interpreter, capGroups: capGroups)
        return .directory(
            entryPoint: entryPoint, interpreter: cj.interpreter, versionDir: versionDir, id: cj.name, channel: cj.channel, registryURL: cj.registryURL,
            version: cj.version, capGroups: capGroups, sha256: sha256, bundled: false)
    } catch {
        return .incompatible(
            versionDir: versionDir, id: cj.name, channel: cj.channel, registryURL: cj.registryURL, version: cj.version,
            sha256: sha256, declaredCaps: [],
            error: .now(kind: .handshakeFailed, message: "HELLO handshake / cap discovery probe failed: \(error)"))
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
        func faulty(registryURL: String?, _ kind: CartridgeAttachmentErrorKind, _ message: String) -> Scanned {
            Scanned(
                versionDir: versionDir, id: folderName, channel: identity.channel, registryURL: registryURL,
                version: folderVersion, onDisk: .failure(CartridgeRefused(error: .now(kind: kind, message: message))))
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
            onDisk: onDisk))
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

    public init(
        entryPoint: String, interpreter: String? = nil, versionDir: String, address: CartridgeAddress, capGroups: [CapGroup], bundled: Bool
    ) {
        self.entryPoint = entryPoint
        self.interpreter = interpreter
        self.versionDir = versionDir
        self.address = address
        self.capGroups = capGroups
        self.bundled = bundled
    }
}

/// What one discovery found, whole: everything installed, each attached or with
/// why it is not. A host takes it in place of the one before
/// (`CartridgeHost.syncRoster`).
public struct Roster: Sendable {
    /// The cartridges the host attaches, started when they are called.
    public let attached: [RegisteredDirSpec]
    /// The record of each one refused or held back, with its attachment error:
    /// never started, and announced with why.
    public let refused: [InstalledCartridgeRecord]

    public init(attached: [RegisteredDirSpec] = [], refused: [InstalledCartridgeRecord] = []) {
        precondition(refused.allSatisfy { $0.attachmentError != nil }, "BUG: a cartridge is refused without saying why")
        self.attached = attached
        self.refused = refused
    }

    /// The roster of what a discovery found.
    public static func of(_ discovered: [DiscoveredCartridge]) -> Roster {
        var attached: [RegisteredDirSpec] = []
        var refused: [InstalledCartridgeRecord] = []
        for cartridge in discovered {
            switch cartridge {
            case .directory(let entryPoint, let interpreter, let versionDir, let id, let channel, let registryURL, let version, let capGroups, let sha256, let bundled):
                attached.append(RegisteredDirSpec(
                    entryPoint: entryPoint, interpreter: interpreter, versionDir: versionDir,
                    address: CartridgeAddress(registryURL: registryURL, channel: channel, id: id, version: version, sha256: sha256),
                    capGroups: capGroups, bundled: bundled))
            case .incompatible(_, let id, let channel, let registryURL, let version, let sha256, let declaredCaps, let error):
                refused.append(InstalledCartridgeRecord(
                    registryURL: registryURL, id: id, channel: channel.asString, version: version, sha256: sha256,
                    attachmentError: error, declaredCaps: declaredCaps, runtimeStats: nil))
            }
        }
        return Roster(attached: attached, refused: refused)
    }
}
