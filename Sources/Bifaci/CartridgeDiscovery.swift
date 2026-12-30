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

    public init(
        channel: CartridgeChannel,
        registryURL: String?,
        fabricManifestVersion: UInt32,
        cartridgeRegistryVersion: UInt32,
        bundle: BundleProof
    ) {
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
/// - `directory` — passed every identity check, and its caps are known: from
///   its HELLO probe, or, for a bundled cartridge, from its build's signed
///   bundle manifest. `bundleSHA256` is, for a bundled cartridge, the
///   directory hash that manifest records, and `nil` for an installed or dev
///   one. Discovery does not hash a bundled cartridge: a host holds its
///   directory to this value each time it starts the cartridge
///   (`verifyBundledContent`), and refuses to start one that was changed.
/// - `incompatible` — found on disk but failed a check. NOT spawned; surfaced
///   with a structured attachment error so the UI can render the reason.
public enum DiscoveredCartridge {
    case directory(
        entryPoint: String,
        versionDir: String,
        id: String,
        channel: CartridgeChannel,
        registryURL: String?,
        version: String,
        capGroups: [CapGroup],
        bundleSHA256: String?
    )
    case incompatible(
        versionDir: String,
        id: String,
        channel: CartridgeChannel,
        registryURL: String?,
        version: String,
        error: CartridgeAttachmentError
    )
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
/// Greets it (`greetedManifest`), parses the manifest and returns its full
/// `cap_groups`. A binary that cannot be greeted, or returns an unparseable
/// manifest, is an error — the caller surfaces it as `handshakeFailed`.
@available(macOS 10.15.4, iOS 13.4, *)
public func probeCartridgeCapGroups(
    path: String, limit: TimeInterval = CARTRIDGE_START_TIMEOUT, started: ((pid_t) -> Void)? = nil
) throws -> [CapGroup] {
    let manifestData = try greetedManifest(path: path, limit: limit, started: started)
    do {
        return try JSONDecoder().decode(Manifest.self, from: manifestData).capGroups
    } catch {
        let preview = String(data: manifestData.prefix(500), encoding: .utf8) ?? "<non-utf8>"
        throw CartridgeDiscoveryError.readDirFailed(
            path: path, underlying: "cartridge \(path) invalid manifest (\(error)): \(preview)")
    }
}

/// Start a cartridge to be told its manifest: spawn the binary, perform the
/// bifaci HELLO handshake, and stop the process. A binary that fails to spawn
/// or fails HELLO is an error, which quotes what it wrote on stderr. So is one
/// that is alive and has not greeted within `limit`, by default the time a host
/// gives a start: it is stopped. `started` is given its process id, which a
/// caller that no longer waits for the greeting kills.
@available(macOS 10.15.4, iOS 13.4, *)
public func greetedManifest(
    path: String, limit: TimeInterval = CARTRIDGE_START_TIMEOUT, started: ((pid_t) -> Void)? = nil
) throws -> Data {
    // Through the launcher, because a dev cartridge's entry may be a script.
    // See `Launch`.
    let process = Launch.process(path)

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
    started?(process.processIdentifier)
    let stderr = ProbeStderr(stderrPipe.fileHandleForReading)

    let reader = FrameReader(handle: stdoutPipe.fileHandleForReading)
    let writer = FrameWriter(handle: stdinPipe.fileHandleForWriting)

    // Whatever comes of it, the cartridge is stopped with what it started.
    let pid = process.processIdentifier
    defer {
        if process.isRunning { Launch.stopWithItsGroup(pid) }
    }

    // A failure is said once the process has ended, with what it wrote on
    // stderr by then.
    func failed(_ message: String) -> CartridgeDiscoveryError {
        if process.isRunning { Launch.stopWithItsGroup(pid) }
        process.waitUntilExit()
        return CartridgeDiscoveryError.readDirFailed(path: path, underlying: stderr.quote(message))
    }

    // Stopping the process ends its output, which ends the read that waits on
    // it. It is killed: one that says nothing may not heed a request to end.
    let late = GreetingClock()
    let clock = DispatchWorkItem {
        late.ring()
        Launch.stopWithItsGroup(pid)
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + limit, execute: clock)
    do {
        let result = try performHandshakeWithManifest(reader: reader, writer: writer)
        clock.cancel()
        return result.manifest
    } catch {
        clock.cancel()
        throw failed(late.rang
            ? "cartridge \(path) was started but did not greet its host within \(Int(limit)) s, so it was stopped"
            : "cartridge \(path) HELLO failed: \(error)")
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

/// Discover every cartridge under `{cartridgesRoot}/{slug}/{channel}/`. Each
/// cartridge name directory's newest version is validated against `identity`
/// and probed — or, when bundled, admitted from the build's signed bundle
/// manifest without being started; the result is the full classified roster.
/// An empty/absent scan root is not an error — it yields an empty roster. A
/// real I/O failure reading an existing scan root IS an error.
@available(macOS 10.15.4, iOS 13.4, *)
public func discoverCartridges(
    _ cartridgesRoot: String, identity: DiscoveryIdentity, limit: TimeInterval = CARTRIDGE_START_TIMEOUT
) throws -> [DiscoveredCartridge] {
    let scanned = try scanCartridges(cartridgesRoot, identity: identity)
    // Greeted side by side, each within `limit`, so that cartridges that never
    // answer are waited for together and not one after another. The roster
    // keeps the scan's order.
    let roster = Roster(count: scanned.count)
    let greeters = OperationQueue()
    greeters.maxConcurrentOperationCount = greetedTogether
    for (place, found) in scanned.enumerated() {
        switch found {
        case .classified(let cartridge): roster.set(place, cartridge)
        case .toGreet(let versionDir, let cj):
            greeters.addOperation { roster.set(place, greetCartridge(versionDir: versionDir, cj: cj, limit: limit)) }
        }
    }
    greeters.waitUntilAllOperationsAreFinished()
    return roster.cartridges
}

/// How many cartridges are greeted at the same time.
public let greetedTogether = 8

/// A cartridge the scan came to: classified by what is on disk, or one that has
/// to be started to say what it can do.
enum ScannedCartridge {
    case classified(DiscoveredCartridge)
    case toGreet(versionDir: String, CartridgeJson)
}

/// The cartridges discovered, each in its place, set from several threads.
private final class Roster: @unchecked Sendable {
    private let lock = NSLock()
    private var places: [DiscoveredCartridge?]

    init(count: Int) { places = Array(repeating: nil, count: count) }

    func set(_ place: Int, _ cartridge: DiscoveredCartridge) {
        lock.lock()
        places[place] = cartridge
        lock.unlock()
    }

    var cartridges: [DiscoveredCartridge] {
        lock.lock()
        defer { lock.unlock() }
        return places.map { $0! }
    }
}

/// Start the cartridge in `versionDir` for what it can do, and classify it by
/// whether it says so.
@available(macOS 10.15.4, iOS 13.4, *)
func greetCartridge(
    versionDir: String, cj: CartridgeJson, limit: TimeInterval, started: ((pid_t) -> Void)? = nil
) -> DiscoveredCartridge {
    let entryPoint = cj.resolveEntryPoint(versionDir)
    do {
        return .directory(
            entryPoint: entryPoint,
            versionDir: versionDir,
            id: cj.name,
            channel: cj.channel,
            registryURL: cj.registryURL,
            version: cj.version,
            capGroups: try probeCartridgeCapGroups(path: entryPoint, limit: limit, started: started),
            bundleSHA256: nil
        )
    } catch {
        return .incompatible(
            versionDir: versionDir,
            id: cj.name,
            channel: cj.channel,
            registryURL: cj.registryURL,
            version: cj.version,
            error: .now(kind: .handshakeFailed, message: "HELLO handshake / cap discovery probe failed: \(error)")
        )
    }
}

/// Read the tree of installed cartridges, starting none.
@available(macOS 10.15.4, iOS 13.4, *)
func scanCartridges(_ cartridgesRoot: String, identity: DiscoveryIdentity) throws -> [ScannedCartridge] {
    var scanned: [ScannedCartridge] = []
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
        // The folder is what its stored charter names, never what its own name
        // says. A folder whose charter is missing or refused still has its
        // cartridges surfaced — each as misplaced, with the reason — so the
        // operator sees what is there and why none of it runs.
        let folder: Result<RegistryFolder, Error>
        do {
            folder = .success(try RegistryFolder.open(slugDir))
        } catch {
            folder = .failure(error)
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
        try scanChannelRoot(scanRoot: scanRoot, slugDir: slugDir, folder: folder, identity: identity, scanned: &scanned)
    }

    return scanned
}

/// Scan one `{slug}/{channel}/` root: classify each cartridge name directory's
/// newest version against the host identity and the registry folder it sits
/// under — opened through the charter stored in it, or why it could not be.
@available(macOS 10.15.4, iOS 13.4, *)
private func scanChannelRoot(
    scanRoot: String,
    slugDir: String,
    folder: Result<RegistryFolder, Error>,
    identity: DiscoveryIdentity,
    scanned: inout [ScannedCartridge]
) throws {
    let fm = FileManager.default
    let nameEntries: [String]
    do {
        nameEntries = try fm.contentsOfDirectory(atPath: scanRoot)
    } catch {
        throw CartridgeDiscoveryError.readDirFailed(path: scanRoot, underlying: "\(error)")
    }

    for name in nameEntries.sorted() {
        let nameDir = (scanRoot as NSString).appendingPathComponent(name)
        var nameIsDir: ObjCBool = false
        guard fm.fileExists(atPath: nameDir, isDirectory: &nameIsDir), nameIsDir.boolValue else {
            continue
        }

        let subEntries: [String]
        do {
            subEntries = try fm.contentsOfDirectory(atPath: nameDir)
        } catch {
            continue
        }

        var versionDirs: [String] = []
        for sub in subEntries {
            let subPath = (nameDir as NSString).appendingPathComponent(sub)
            var subIsDir: ObjCBool = false
            if fm.fileExists(atPath: subPath, isDirectory: &subIsDir), subIsDir.boolValue {
                versionDirs.append(subPath)
            }
        }

        let shown: String?
        if case .success(let opened) = folder, case .chartered = opened {
            shown = heldVersionDir(versionDirs, in: opened, pin: identity.fabricManifestVersion)
        } else {
            shown = newestVersionDir(versionDirs)
        }
        guard let versionDir = shown else {
            continue
        }

        let pathDerivedName = (nameDir as NSString).lastPathComponent
        let pathDerivedVersion = (versionDir as NSString).lastPathComponent
        let detectedAt = unixSecondsNow()

        // A folder with no charter that reads makes every cartridge in it
        // misplaced, for the charter's reason.
        let registryFolder: RegistryFolder
        switch folder {
        case .success(let opened):
            registryFolder = opened
        case .failure(let error):
            scanned.append(.classified(.incompatible(
                versionDir: versionDir,
                id: pathDerivedName,
                channel: identity.channel,
                registryURL: identity.registryURL,
                version: pathDerivedVersion,
                error: CartridgeAttachmentError(
                    kind: .misplaced,
                    message: "the registry folder \(slugDir) has no charter that reads: \(error.localizedDescription)",
                    detectedAtUnixSeconds: detectedAt
                )
            )))
            continue
        }

        // read_from_dir enforces the charter rule against the folder the
        // cartridge ACTUALLY sits in: its declared registry_url must be the
        // folder's anchor.
        let cj: CartridgeJson
        do {
            cj = try CartridgeJson.readFromDir(versionDir, folder: registryFolder)
        } catch let e as CartridgeJsonError {
            let kind: CartridgeAttachmentErrorKind = e.isRegistryFolderMismatch ? .misplaced : .manifestInvalid
            scanned.append(.classified(.incompatible(
                versionDir: versionDir,
                id: pathDerivedName,
                channel: identity.channel,
                registryURL: identity.registryURL,
                version: pathDerivedVersion,
                error: CartridgeAttachmentError(
                    kind: kind,
                    message: "cartridge.json failed to load in the registry folder '\(registryFolder.slug)': \(e)",
                    detectedAtUnixSeconds: detectedAt
                )
            )))
            continue
        }

        switch admission(cj, terms: identity.attachTerms) {
        case .failure(let refused):
            scanned.append(.classified(.incompatible(
                versionDir: versionDir,
                id: cj.name,
                channel: cj.channel,
                registryURL: cj.registryURL,
                version: cj.version,
                error: refused.at(detectedAt)
            )))
            continue
        // A bundled cartridge is neither started nor hashed here: its build's
        // signed bundle manifest records the caps a probe would learn, and a
        // host holds its bytes to the recorded hash when it starts it, which
        // is when they are about to run.
        case .success(.bundled(let recorded)):
            scanned.append(.classified(.directory(
                entryPoint: cj.resolveEntryPoint(versionDir),
                versionDir: versionDir,
                id: cj.name,
                channel: cj.channel,
                registryURL: cj.registryURL,
                version: cj.version,
                capGroups: recorded.capGroups,
                bundleSHA256: recorded.sha256
            )))
            continue
        case .success(.probe):
            scanned.append(.toGreet(versionDir: versionDir, cj))
        }
    }
}
