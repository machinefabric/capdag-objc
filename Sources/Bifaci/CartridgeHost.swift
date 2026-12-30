//
//  CartridgeHost.swift
//  Bifaci
//
//  Multi-cartridge host runtime — manages N cartridge binaries with frame routing.
//
//  The CartridgeHost sits between the relay connection (to the engine) and
//  individual cartridge processes. It handles:
//
//  - HELLO handshake and limit negotiation per cartridge
//  - Cap-based routing (REQ by cap_urn, continuation frames by req_id)
//  - Heartbeat health monitoring per cartridge
//  - Cartridge death detection and ERR propagation
//  - Aggregate capability advertisement
//
//  Architecture:
//
//    Relay (engine) <-> CartridgeHost <-> Cartridge A (stdin/stdout)
//                                      <-> Cartridge B (stdin/stdout)
//                                      <-> Cartridge C (stdin/stdout)
//
//  Frame Routing:
//
//  Engine -> Cartridge:
//  - REQ: route by cap_urn to the cartridge that handles it
//  - STREAM_START/CHUNK/STREAM_END/END/ERR: route by req_id to the mapped cartridge
//
//  Cartridge -> Engine:
//  - HEARTBEAT: handled locally, never forwarded
//  - REQ (peer invoke): registered in routing table, forwarded to relay
//  - Everything else: forwarded to relay (pass-through)

import Foundation
import CommonCrypto
import os
@preconcurrency import SwiftCBOR
import CapDAG

// MARK: - CartridgeHostObserver

/// Lifecycle observer for `CartridgeHost`. Mirrors the Rust
/// `CartridgeHostObserver` trait in `capdag/src/bifaci/host_runtime.rs`.
///
/// The host invokes the registered observer's callbacks at the
/// moments a cartridge becomes runnable (`spawned`) and at the moment
/// it has stopped running (`died`). All callbacks fire synchronously
/// from the host's internal threads — implementations MUST NOT block
/// or take long-held locks: the host's `stateLock` is **not** held
/// during the call, but the call still runs on the run loop / reader
/// thread that produced the event.
///
/// Used by `CartridgeDaemon` to forward lifecycle into reverse-XPC
/// callbacks; not used by the engine or in-process tests (they leave
/// the observer unset).
public protocol CartridgeHostObserver: AnyObject {
    /// A cartridge has just transitioned to running (handshake
    /// completed, caps extracted, reader thread started).
    /// - Parameters:
    ///   - cartridgeIndex: stable index assigned by the host
    ///   - pid: OS process id, or `nil` for in-process attached cartridges
    ///   - name: derived from the cartridge binary path's last component,
    ///     or empty for attached cartridges with no path
    ///   - caps: cap URN strings declared by the cartridge's manifest
    func cartridgeSpawned(cartridgeIndex: Int, pid: pid_t?, name: String, caps: [String])

    /// A cartridge has just transitioned to not-running (reader thread
    /// observed EOF, process reaped, OOM-kill, or clean shutdown).
    /// - Parameters:
    ///   - cartridgeIndex: stable index assigned by the host
    ///   - pid: OS process id at time of death, or `nil`
    ///   - name: derived from the cartridge binary path's last component
    func cartridgeDied(cartridgeIndex: Int, pid: pid_t?, name: String)
}

private func sha256Hex(for data: Data) -> String {
    var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
    data.withUnsafeBytes { bytes in
        _ = CC_SHA256(bytes.baseAddress, CC_LONG(data.count), &digest)
    }
    return digest.map { String(format: "%02x", $0) }.joined()
}

/// Errors raised by `computeCartridgeDirectoryHash` and
/// `computeFileSHA256`. Each variant names the operation and the path
/// that failed so the caller can surface the real cause instead of a
/// generic "unhashable" message.
public enum CartridgeDirectoryHashError: Error, CustomStringConvertible {
    /// `FileManager.enumerator(atPath:)` returned nil — the directory
    /// itself is unreadable (does not exist, no permission, mid-rename).
    case directoryUnreadable(path: String)
    /// `open(2)` failed for a file inside the directory.
    case openFailed(path: String, errno: Int32)
    /// `read(2)` returned -1 partway through hashing a file.
    case readFailed(path: String, errno: Int32)

    public var description: String {
        switch self {
        case .directoryUnreadable(let path):
            return "cartridge directory unreadable at \(path)"
        case .openFailed(let path, let err):
            return "open() failed for \(path): \(String(cString: strerror(err)))"
        case .readFailed(let path, let err):
            return "read() failed for \(path): \(String(cString: strerror(err)))"
        }
    }
}

/// SHA256 chunk size for streaming file content into the hash context.
/// Chosen to fit comfortably under any plausible sandbox memory ceiling
/// (XPC services have tighter limits than full apps) while still
/// amortising the per-call syscall overhead. 1 MiB is large enough that
/// a 200 MB cartridge binary takes ~200 reads — negligible — and small
/// enough that we never need a Data allocation that approaches the
/// sandbox memory budget.
public let cartridgeHashStreamChunk: Int = 1 << 20

/// Compute a deterministic SHA256 hash of a cartridge directory tree.
///
/// Walks all files recursively, sorts by relative path, then for each
/// file feeds its UTF-8 relative path and its byte content into a
/// single SHA256 context. Excludes `cartridge.json` (install-time
/// metadata that varies between installs).
///
/// File content is streamed through `read(2)` in fixed-size chunks
/// rather than slurped into memory with `FileManager.contents(atPath:)`.
/// The slurp form was the original failure mode: a 200+ MB cartridge
/// binary inside the sandboxed XPC service hit a memory ceiling and
/// `contents(atPath:)` returned nil, which the caller turned into a
/// generic `fatalError`. Streamed chunks make the function's memory
/// footprint constant in file size, so any cartridge directory — no
/// matter how big its binary or asset bundles — hashes successfully
/// as long as the files are readable.
///
/// On real failure (directory missing, permission denied, read I/O
/// error mid-walk) this throws a `CartridgeDirectoryHashError` whose
/// message names the offending path and underlying errno. Callers must
/// not paper over those with `try?`/`?? ""` in the healthy path —
/// surface the error so operators see what's actually wrong.
public func computeCartridgeDirectoryHash(atPath dirPath: String) throws -> String {
    let fileManager = FileManager.default
    guard let enumerator = fileManager.enumerator(atPath: dirPath) else {
        throw CartridgeDirectoryHashError.directoryUnreadable(path: dirPath)
    }

    var files: [(relativePath: String, fullPath: String)] = []

    while let relativePath = enumerator.nextObject() as? String {
        let fullPath = (dirPath as NSString).appendingPathComponent(relativePath)
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: fullPath, isDirectory: &isDir),
              !isDir.boolValue else {
            continue
        }
        if relativePath == "cartridge.json" {
            continue
        }
        files.append((relativePath: relativePath, fullPath: fullPath))
    }

    files.sort { $0.relativePath < $1.relativePath }

    var context = CC_SHA256_CTX()
    CC_SHA256_Init(&context)

    var chunk = [UInt8](repeating: 0, count: cartridgeHashStreamChunk)

    for file in files {
        if let pathData = file.relativePath.data(using: .utf8) {
            pathData.withUnsafeBytes { bytes in
                CC_SHA256_Update(&context, bytes.baseAddress, CC_LONG(pathData.count))
            }
        }

        let fd = open(file.fullPath, O_RDONLY)
        if fd < 0 {
            throw CartridgeDirectoryHashError.openFailed(path: file.fullPath, errno: errno)
        }
        defer { Darwin.close(fd) }

        while true {
            let bytesRead = chunk.withUnsafeMutableBufferPointer { buf -> ssize_t in
                Darwin.read(fd, buf.baseAddress, buf.count)
            }
            if bytesRead < 0 {
                throw CartridgeDirectoryHashError.readFailed(path: file.fullPath, errno: errno)
            }
            if bytesRead == 0 {
                break
            }
            chunk.withUnsafeBufferPointer { buf in
                CC_SHA256_Update(&context, buf.baseAddress, CC_LONG(bytesRead))
            }
        }
    }

    var hash = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
    CC_SHA256_Final(&hash, &context)

    return hash.map { String(format: "%02x", $0) }.joined()
}

/// Compute SHA256 of a single file by streaming its content through
/// `read(2)` in `cartridgeHashStreamChunk`-sized chunks. Used for
/// quarantine identity tracking (the hash of a cartridge binary is
/// what tells the host whether a quarantined cartridge has been
/// replaced by a new build) and for any other place where we need the
/// hash of a single on-disk file without loading it whole into memory.
///
/// Throws `CartridgeDirectoryHashError.openFailed` / `.readFailed`
/// with the path and errno on real I/O failure. Callers that have
/// good reason to swallow the error (e.g. already-failing recovery
/// paths where the binary may be gone) can `try?` it to a sentinel
/// string, but healthy paths must propagate the error so operators
/// see the actual cause.
public func computeFileSHA256(atPath path: String) throws -> String {
    let fd = open(path, O_RDONLY)
    if fd < 0 {
        throw CartridgeDirectoryHashError.openFailed(path: path, errno: errno)
    }
    defer { Darwin.close(fd) }

    var ctx = CC_SHA256_CTX()
    CC_SHA256_Init(&ctx)

    var chunk = [UInt8](repeating: 0, count: cartridgeHashStreamChunk)
    while true {
        let bytesRead = chunk.withUnsafeMutableBufferPointer { buf -> ssize_t in
            Darwin.read(fd, buf.baseAddress, buf.count)
        }
        if bytesRead < 0 {
            throw CartridgeDirectoryHashError.readFailed(path: path, errno: errno)
        }
        if bytesRead == 0 {
            break
        }
        chunk.withUnsafeBufferPointer { buf in
            CC_SHA256_Update(&ctx, buf.baseAddress, CC_LONG(bytesRead))
        }
    }

    var hash = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
    CC_SHA256_Final(&hash, &ctx)
    return hash.map { String(format: "%02x", $0) }.joined()
}

// ---------------------------------------------------------------------------
// Installed-cartridge identity assembly
// ---------------------------------------------------------------------------

/// Identity tuple parsed from a cartridge's `cartridge.json`.
/// `internal` so unit tests can drive `resolveLocalCartridgeRecord`
/// directly without standing up a host.
struct LocalCartridgeRecord {
    let registryURL: String?
    let id: String
    let channel: String
    let version: String
}

/// Read `(registryURL, id, channel, version)` from a cartridge's
/// `cartridge.json`. Returns nil when the file is missing,
/// malformed, or omits a required field.
///
/// **No layout fallback.** Cartridge identity comes from
/// `cartridge.json` only — the directory tree is a placement
/// convention, not an identity source. A cartridge whose
/// `cartridge.json` doesn't parse is treated as broken: the host
/// returns nil here, and the discovery scanner is expected to
/// grace-period-delete the directory on a separate code path. Any
/// mismatch between `cartridge.json` and the on-disk slug/channel/
/// name/version is the scanner's job to detect, not this function's.
internal func resolveLocalCartridgeRecord(cartridgeDir: String) -> LocalCartridgeRecord? {
    let cartridgeJsonPath = (cartridgeDir as NSString).appendingPathComponent("cartridge.json")
    guard let data = FileManager.default.contents(atPath: cartridgeJsonPath),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let name = json["name"] as? String,
          let channel = json["channel"] as? String,
          let version = json["version"] as? String,
          channel == "release" || channel == "nightly",
          json.keys.contains("registry_url") else {
        return nil
    }
    let registryURL: String?
    if json["registry_url"] is NSNull {
        registryURL = nil
    } else if let s = json["registry_url"] as? String {
        registryURL = s
    } else {
        return nil
    }
    return LocalCartridgeRecord(
        registryURL: registryURL,
        id: name.lowercased(),
        channel: channel,
        version: version
    )
}

/// Build the `InstalledCartridgeRecord` (sans live runtime stats)
/// for a managed cartridge whose on-disk anchor is `cartridgeDir`.
/// Pure function over the inputs + the file system; no host or
/// cartridge-instance state. Hoisted out of `ManagedCartridge` so
/// unit tests can drive every branch.
///
/// Returns nil when `cartridge.json` is missing or malformed —
/// cartridge identity is sourced from the manifest only, and a
/// cartridge whose manifest can't be read is treated as gone for
/// the purposes of this RelayNotify pass. The discovery scanner
/// owns the grace-period delete on a separate code path.
///
/// Behaviour matrix (when cartridge.json IS readable):
///   * `attachmentError != nil` → identity carries the existing
///     error verbatim; sha256 is best-effort (empty on hash
///     failure), since the cartridge is already broken and an
///     unhashable anchor here is a corollary, not a new problem.
///   * `attachmentError == nil`, hash succeeds → identity with the
///     real sha256 and no error.
///   * `attachmentError == nil`, hash throws
///     `CartridgeDirectoryHashError` → identity with sha256 = ""
///     and a freshly-minted `entryPointMissing` attachment error.
///     This is the "directory disappeared after attach" path that
///     used to `fatalError` the host (CartridgeHost.swift original
///     line 617). Now it surfaces as a per-cartridge failure
///     record: the host stays alive and the engine sees the
///     cartridge as broken until the next discovery scan corrects
///     the inventory.
///   * Hash throws something other than `CartridgeDirectoryHashError`
///     → fatalError. The hash function's error type is part of its
///     contract; an unknown variant here means the function evolved
///     and this site didn't keep up — a programmer-broken
///     invariant we want to surface.
/// `hash` is how the directory's content hash is obtained: by default the
/// directory is hashed here, once per call; a host that advertises the record
/// on every RelayNotify passes its per-cartridge memo instead (see
/// `ManagedCartridge.directoryHash`), because hashing a gigabyte of model
/// cartridge on every republish — under the host lock, on the host loop — was
/// what starved the loop of death and frame events for tens of seconds at a
/// time. The reference host (`host_runtime.rs`) hashes once at registration.
internal func buildInstalledCartridgeRecord(
    cartridgeDir: String,
    attachmentError: CartridgeAttachmentError?,
    hash: (String) throws -> String = { try computeCartridgeDirectoryHash(atPath: $0) }
) -> InstalledCartridgeRecord? {
    guard let identity = resolveLocalCartridgeRecord(cartridgeDir: cartridgeDir) else {
        return nil
    }

    if let error = attachmentError {
        let sha256 = (try? hash(cartridgeDir)) ?? ""
        return InstalledCartridgeRecord(
            registryURL: identity.registryURL,
            id: identity.id,
            channel: identity.channel,
            version: identity.version,
            sha256: sha256,
            attachmentError: error,
            // Failed-state record: lifecycle is irrelevant per the
            // mutual-exclusivity contract. Use `.discovered` as the
            // safe sentinel (never `.operational`).
            lifecycle: .discovered
        )
    }

    let sha256: String
    do {
        sha256 = try hash(cartridgeDir)
    } catch let error as CartridgeDirectoryHashError {
        return InstalledCartridgeRecord(
            registryURL: identity.registryURL,
            id: identity.id,
            channel: identity.channel,
            version: identity.version,
            sha256: "",
            attachmentError: .now(
                kind: .entryPointMissing,
                message: "cartridge directory at \(cartridgeDir) is no longer hashable: \(error)"
            ),
            lifecycle: .discovered
        )
    } catch {
        fatalError(
            "BUG: unexpected error type from computeCartridgeDirectoryHash at \(cartridgeDir): \(error)"
        )
    }

    // Hash succeeded; the engine-side host has not yet attached
    // (HELLO etc.), and the registry has not been verified.
    // Engine treats this record as "registered, not yet
    // dispatchable"; the XPC service overrides the lifecycle to
    // `.inspecting` / `.verifying` / `.operational` as it works.
    return InstalledCartridgeRecord(
        registryURL: identity.registryURL,
        id: identity.id,
        channel: identity.channel,
        version: identity.version,
        sha256: sha256,
        attachmentError: nil,
        lifecycle: .discovered
    )
}

/// Build the `InstalledCartridgeRecord` for an ATTACHED cartridge directly from
/// its HELLO manifest bytes (no on-disk anchor). An attached cartridge has
/// already completed HELLO + identity verification by the time this is called,
/// so it is operational by construction. Returns nil if the manifest does not
/// parse (the caller still attaches; the record is honestly absent — never a
/// fabricated identity). Hoisted to file scope (like `buildInstalledCartridgeRecord`)
/// so unit tests can drive it without reaching into the private `ManagedCartridge`.
/// Mirrors the reference `installed_cartridge_record_from_manifest`.
internal func installedCartridgeRecordFromManifest(_ manifest: Data) -> InstalledCartridgeRecord? {
    guard let parsed = try? advertisedManifest(manifest) else {
        return nil
    }
    return InstalledCartridgeRecord(
        registryURL: parsed.registryURL,
        id: parsed.name,
        channel: parsed.channel,
        version: parsed.version,
        sha256: sha256Hex(for: manifest),
        capGroups: [],
        attachmentError: nil,
        runtimeStats: nil,
        lifecycle: .operational
    )
}

// MARK: - Error Types

/// Errors that can occur in the cartridge host
public enum CartridgeHostError: Error, LocalizedError, Sendable {
    case handshakeFailed(String)
    case sendFailed(String)
    case receiveFailed(String)
    case cartridgeError(code: String, message: String)
    case unexpectedFrameType(FrameType)
    case protocolError(String)
    /// The host will not start this cartridge, and says why: a bundled
    /// cartridge whose directory no longer matches its build's signed bundle
    /// manifest. The request that would have started it is answered with this
    /// reason, under CARTRIDGE_REFUSED.
    case cartridgeRefused(String)
    case processExited
    case closed
    case noHandler(String)
    case cartridgeDied(String)
    case peerInvokeNotSupported(String)
    // Protocol violation errors (per-request)
    case duplicateStreamId(String)
    case chunkAfterStreamEnd(String)
    case unknownStreamId(String)
    case chunkMissingStreamId
    case streamAfterRequestEnd

    public var errorDescription: String? {
        switch self {
        case .handshakeFailed(let msg): return "Handshake failed: \(msg)"
        case .sendFailed(let msg): return "Send failed: \(msg)"
        case .receiveFailed(let msg): return "Receive failed: \(msg)"
        case .cartridgeError(let code, let message): return "Cartridge error [\(code)]: \(message)"
        case .unexpectedFrameType(let t): return "Unexpected frame type: \(t)"
        case .protocolError(let msg): return "Protocol error: \(msg)"
        case .cartridgeRefused(let why): return why
        case .processExited: return "Cartridge process exited unexpectedly"
        case .closed: return "Host is closed"
        case .noHandler(let cap): return "No handler found for cap: \(cap)"
        case .cartridgeDied(let msg): return "Cartridge died: \(msg)"
        case .duplicateStreamId(let streamId): return "Duplicate stream ID: \(streamId)"
        case .chunkAfterStreamEnd(let streamId): return "Chunk after stream end: \(streamId)"
        case .unknownStreamId(let streamId): return "Unknown stream ID: \(streamId)"
        case .chunkMissingStreamId: return "Chunk missing stream ID"
        case .streamAfterRequestEnd: return "Stream after request end"
        case .peerInvokeNotSupported(let cap): return "Peer invoke not supported for cap: \(cap)"
        }
    }
}

/// A response chunk from a cartridge
public struct ResponseChunk: Sendable {
    public let payload: Data
    public let seq: UInt64
    public let offset: UInt64?
    public let len: UInt64?
    public let isEof: Bool

    public init(payload: Data, seq: UInt64, offset: UInt64?, len: UInt64?, isEof: Bool) {
        self.payload = payload
        self.seq = seq
        self.offset = offset
        self.len = len
        self.isEof = isEof
    }
}

/// Response from a cartridge request (for convenience call() method)
public enum CartridgeResponse: Sendable {
    case single(Data)
    case streaming([ResponseChunk])

    public var finalPayload: Data? {
        switch self {
        case .single(let data): return data
        case .streaming(let chunks): return chunks.last?.payload
        }
    }

    public func concatenated() -> Data {
        switch self {
        case .single(let data): return data
        case .streaming(let chunks):
            var result = Data()
            for chunk in chunks {
                result.append(chunk.payload)
            }
            return result
        }
    }
}

// MARK: - Cartridge Process Info

/// Snapshot of a managed cartridge process, used for external monitoring
/// (e.g., memory pressure management).
public struct CartridgeProcessInfo: Sendable {
    /// Index of the cartridge in the host's cartridge list.
    public let cartridgeIndex: Int
    /// OS process ID.
    public let pid: pid_t
    /// Binary name (e.g. "ggufcartridge", "modelcartridge").
    public let name: String
    /// Whether the cartridge is currently running and responsive.
    public let running: Bool
    /// Cap URN strings this cartridge handles.
    public let caps: [String]
    /// Physical memory footprint in MB (self-reported by cartridge via heartbeat).
    /// This is `ri_phys_footprint` — the metric macOS jetsam uses for kill decisions.
    /// Updated every 30s when the cartridge responds to a heartbeat probe.
    public let memoryFootprintMb: UInt64
    /// Resident set size in MB (self-reported by cartridge via heartbeat).
    public let memoryRssMb: UInt64
}

// MARK: - Internal Types

/// How a cartridge's output stream ended, as its reader saw it.
enum CartridgeStreamEnd: Equatable {
    /// The stream ended between two frames.
    case closed
    /// A read failed, or the stream ended part way through a frame.
    case broken(String)
    /// The cartridge wrote something that is not a frame.
    case malformed(String)

    static func fromReadError(_ error: Error) -> CartridgeStreamEnd {
        guard let frameError = error as? FrameError else {
            return .broken(error.localizedDescription)
        }
        let said = frameError.errorDescription ?? "\(frameError)"
        switch frameError {
        case .unexpectedEof, .ioError:
            return .broken(said)
        case .encodeError, .decodeError, .frameTooLarge, .invalidFrame, .protocolError, .handshakeFailed:
            return .malformed(said)
        }
    }
}

/// How a dead cartridge's process ended.
enum CartridgeProcessEnd: Equatable {
    /// It has no process: an attached cartridge.
    case noProcess
    /// It exited, with this `waitpid` status.
    case exited(Int32)
    /// It was still running when the host gave up on it, and the host killed it.
    case killed
    /// Whether it had exited could not be asked.
    case unknown(String)
}

/// How long a cartridge whose output ended on its own is given to exit before
/// the host takes it to be still running. A crashing process closes its output
/// before it can be collected, so the end of the stream usually arrives first;
/// asked at once (`WNOHANG`), a crash read as "stdout closed while process
/// still running" and was then killed by the host. Mirrors the reference
/// host's EXIT_WAIT_LIMIT.
let CARTRIDGE_EXIT_WAIT_LIMIT: TimeInterval = 5.0
/// How often the process is asked whether it has exited.
let CARTRIDGE_REAP_POLL: TimeInterval = 0.02

/// How long a cartridge the host starts has to greet it (HELLO), from the
/// spawn. A process that ends before then is seen at once, by the end of its
/// output, and reported as having ended while starting; this bounds only a
/// process that is alive and says nothing. Everything that waits on a start
/// (the switch's identity probe among them) waits at least this long, so the
/// host's verdict comes first. Mirrors the reference CARTRIDGE_START_TIMEOUT.
public let CARTRIDGE_START_TIMEOUT: TimeInterval = 60.0

/// What a blocking step of a cartridge's start came to, handed from the thread
/// that ran it to the one waiting on it under the start's deadline. Written
/// once before the step's semaphore is signalled, read once after it is
/// waited on.
final class CartridgeStartStep<T>: @unchecked Sendable {
    var outcome: Result<T, Error>?
    let done = DispatchSemaphore(value: 0)

    /// Run `step` on a thread of its own.
    init(_ step: @escaping @Sendable () throws -> T) {
        Thread.detachNewThread { [self] in
            outcome = Result { try step() }
            done.signal()
        }
    }
}

/// Wait, by asking, up to `limit` for `pid` to exit, and collect it. A process
/// still running then is killed, and collected.
func awaitCartridgeExit(pid: pid_t, limit: TimeInterval) -> CartridgeProcessEnd {
    let deadline = Date().addingTimeInterval(limit)
    var status: Int32 = 0
    while true {
        let reaped = waitpid(pid, &status, WNOHANG)
        if reaped == pid {
            return .exited(status)
        }
        if reaped < 0 {
            let error = String(cString: strerror(errno))
            kill(pid, SIGKILL)
            return .unknown("waitpid failed: \(error)")
        }
        if Date() >= deadline {
            break
        }
        Thread.sleep(forTimeInterval: CARTRIDGE_REAP_POLL)
    }
    kill(pid, SIGKILL)
    if waitpid(pid, &status, 0) < 0 {
        return .unknown("waitpid failed after the kill: \(String(cString: strerror(errno)))")
    }
    return .killed
}

private let cartridgeSignalNames: [Int32: String] = [
    SIGHUP: "SIGHUP", SIGINT: "SIGINT", SIGQUIT: "SIGQUIT", SIGILL: "SIGILL",
    SIGTRAP: "SIGTRAP", SIGABRT: "SIGABRT", SIGBUS: "SIGBUS", SIGFPE: "SIGFPE",
    SIGKILL: "SIGKILL", SIGUSR1: "SIGUSR1", SIGSEGV: "SIGSEGV", SIGUSR2: "SIGUSR2",
    SIGPIPE: "SIGPIPE", SIGALRM: "SIGALRM", SIGTERM: "SIGTERM", SIGXCPU: "SIGXCPU",
    SIGXFSZ: "SIGXFSZ", SIGSYS: "SIGSYS",
]

/// How a process ended, from its `waitpid` status: its exit code, or the
/// signal that killed it.
func describeCartridgeExit(_ status: Int32) -> String {
    let signal = status & 0x7F
    if signal == 0 {
        return "exit code \((status >> 8) & 0xFF)"
    }
    var named = cartridgeSignalNames[signal].map { "killed by signal \(signal) (\($0))" }
        ?? "killed by signal \(signal)"
    if status & 0x80 != 0 {
        named += ", and dumped core"
    }
    return named
}

/// What happened to a cartridge that died without the host ending it: how its
/// output ended and how its process did, in one sentence naming it. Mirrors
/// the reference host's `death_report`.
func cartridgeDeathReport(
    cartridge: String,
    stream: CartridgeStreamEnd,
    process: CartridgeProcessEnd
) -> String {
    let waited = Int(CARTRIDGE_EXIT_WAIT_LIMIT)
    let ended: String
    switch process {
    case .killed:
        switch stream {
        case .closed:
            return "Cartridge \(cartridge) closed its output and was still running \(waited)s later, so it was killed."
        case .broken(let error):
            return "Cartridge \(cartridge) stopped answering: reading its output failed: \(error), and it was still running \(waited)s later, so it was killed."
        case .malformed(let error):
            return "Cartridge \(cartridge) wrote output that is not a frame (\(error)), so it was killed."
        }
    case .exited(let status):
        ended = "Cartridge \(cartridge) exited unexpectedly (\(describeCartridgeExit(status)))"
    case .noProcess:
        ended = "Cartridge \(cartridge) disconnected unexpectedly"
    case .unknown(let error):
        ended = "Cartridge \(cartridge) stopped unexpectedly, and was killed because whether it had exited could not be read (\(error))"
    }
    switch stream {
    case .closed:
        return "\(ended)."
    case .broken(let error):
        return "\(ended): reading its output failed: \(error)."
    case .malformed(let error):
        return "\(ended): its output is not a frame: \(error)."
    }
}

/// Why a cartridge could not be started, as each request that waited for it is
/// told.
private struct CartridgeStartFailure {
    let code: String
    let message: String
}

/// Events from reader threads, delivered to the main run() loop.
private enum CartridgeEvent {
    case frame(cartridgeIdx: Int, generation: UInt64, frame: Frame)
    case death(cartridgeIdx: Int, generation: UInt64, stream: CartridgeStreamEnd)
    /// The start of a cartridge ended: ready, or with what its requests are told.
    case startEnded(cartridgeIdx: Int, failure: CartridgeStartFailure?)
    case relayFrame(Frame)
    case relayClosed
    /// Periodic wakeup to republish runtime stats via RelayNotify.
    case statsRefresh
    /// Periodic wakeup to evaluate liveness and send the next probes on the
    /// host run loop, serialized with request dispatch and process teardown.
    case heartbeatTick
}

/// Composite routing key: (XID, RID) — uniquely identifies a request flow from relay.
/// XID is assigned by RelaySwitch, RID is the request's MessageId.
// Internal (not private) so the routing-GC contract test can
// construct keys for the seed helper. Production callers outside
// this file have no use for this type — it's still effectively
// host-internal — but `@testable import` requires non-private
// access for symbols a test uses through public/internal helpers.
internal struct RxidKey: Hashable {
    let xid: MessageId
    let rid: MessageId
}

/// Interval between heartbeat probes (seconds).
private let HEARTBEAT_INTERVAL: TimeInterval = 10.0

/// Maximum time to wait for a heartbeat response (seconds).
private let HEARTBEAT_TIMEOUT: TimeInterval = 10.0

/// A managed cartridge binary.
@available(macOS 10.15.4, iOS 13.4, *)
/// Why a cartridge was killed. Determines whether pending requests get ERR frames.
enum ShutdownReason: Equatable {
    /// App is exiting or cartridge binary removed. No ERR frames — relay connection
    /// is closing anyway and there are no callers left to notify.
    case appExit
    /// OOM watchdog killed the cartridge while it was actively processing requests.
    /// Pending requests MUST get ERR frames with code "OOM_KILLED" so callers
    /// can fail fast instead of hanging forever.
    case oomKill
    /// A force-kill Cancel ended the process. Pending requests get ERR frames
    /// in the cancel's own attribution (CANCELLED/user for an operator's
    /// cancel, ABORTED_COLLATERAL / ABORTED with their class otherwise) — the
    /// kill is never reported as "cancelled" unless a human cancelled.
    case cancelled(CancelReason)
    /// The host's health probe expired. The complete process generation is
    /// retired before on-demand dispatch may spawn its replacement.
    case heartbeatTimeout
    /// Operator disabled this cartridge through the host UI. The
    /// process is killed immediately (yanked out of the system),
    /// pending requests get ERR frames with code "DISABLED" so
    /// callers can fail fast with an operator-recognisable reason
    /// (distinct from a request cancel and from an unexpected
    /// crash). Re-enabling requires a UI-driven operator action.
    case disabled
    /// A discovery sync retired this install: it is no longer a
    /// cartridge this host should run (uninstalled, replaced on
    /// disk, or de-listed upstream). Pending requests get ERR
    /// frames with code "CARTRIDGE_RETIRED" and class
    /// `environment`. Previously this path reused `.appExit`,
    /// which emits NO ERR frames — so a request in flight when
    /// its cartridge was retired simply never heard back and hung
    /// until the executor's activity timeout.
    case rosterRetired
}

private class ManagedCartridge {
    /// Absolute path to the entry point binary (resolved from cartridge.json).
    let path: String
    /// Absolute path to the version directory containing cartridge.json.
    /// This is the anchor — the entry point is relative to this directory.
    let cartridgeDir: String
    /// For a bundled cartridge, the directory hash its build's signed bundle
    /// manifest records; `nil` for an installed, dev, or attached one. It is
    /// the cartridge's identity hash, and the directory is held to it each
    /// time the cartridge is started: a cartridge that was changed is refused
    /// there. Updated by each discovery pass, like `capGroups`.
    var bundleSHA256: String?
    var pid: pid_t?
    var stdoutHandle: FileHandle?
    var stderrHandle: FileHandle?
    /// Writer over the cartridge's stdin pipe. Sole owner of the
    /// stdin FileHandle's lifetime — no other field references that
    /// handle. Mutations of this property MUST happen under
    /// `writerLock`, and teardown MUST go through `writer.close()`
    /// before nil-ing the property; closing the underlying pipe by
    /// any other route would race a concurrent `writer.write(...)`
    /// onto a closed/recycled fd.
    var writer: FrameWriter?
    let writerLock = NSLock()
    var manifest: Data
    var limits: Limits
    /// Cap groups parsed from the cartridge's manifest. Single source
    /// of truth for what caps this cartridge handles — populated at
    /// discovery time (probe HELLO) and refreshed at spawn/HELLO. The
    /// per-group `adapterUrns` are also needed by the engine to
    /// register content-inspection adapters. The host advertises them in
    /// the cartridge's installed record; no parallel flat cap list is
    /// carried that could drift.
    var capGroups: [CapGroup]
    var running: Bool
    /// Set while the cartridge is being started, beside the host's loop: the
    /// frames addressed to it since, in the order they came. It is given them
    /// once it is ready.
    var starting: [Frame]?
    /// The process being started: the host stops it when it gives the start up,
    /// and the start itself collects it.
    var startingPid: pid_t?
    /// Monotonic process generation. Reader events carry this value so a late
    /// event from a retired process cannot affect its replacement.
    var generation: UInt64
    var helloFailed: Bool
    /// True when this cartridge path disappeared from the latest
    /// discovery scan. The host retains the slot so any in-flight
    /// reader / death event captured against the historical
    /// cartridge index still lands on a valid entry and can drain
    /// pending routing state deterministically.
    var isRemoved: Bool
    /// Set when a discovery sync retired this cartridge while it still had
    /// work in flight. It is already out of the inventory, so nothing new
    /// routes to it; the process stays alive until its
    /// in-flight requests terminate or `retireDrainTimeout` expires.
    /// Mirrors the reference `retiring_since`.
    var retiringSince: Date?
    /// Positive lifecycle phase. Distinct from `attachmentError`:
    /// when `attachmentError != nil` this field is irrelevant
    /// (consumers must check the error first). When
    /// `attachmentError == nil`, the cartridge is dispatchable iff
    /// `lifecycle == .operational`. Defaults to `.discovered`
    /// (the safe sentinel — the host has not yet inspected /
    /// verified / attached this cartridge).
    var lifecycle: CartridgeLifecycle
    var readerThread: Thread?
    /// The cartridge's stderr, drained CONTINUOUSLY by `stderrThread` while
    /// the process lives (the reference host forwards it line by line). A
    /// pipe nobody reads fills its 64 KiB buffer and then blocks the
    /// cartridge's next write — inside whatever it was doing, a capture
    /// loop included — and a cartridge that only writes stderr at death
    /// was the only case the old read-at-death ever covered. The tail is
    /// what the death report quotes; each line is also logged as it arrives
    /// so a living cartridge's complaints are visible at all.
    let stderrTailLock = NSLock()
    var stderrTail = ""
    var stderrThread: Thread?

    static let stderrTailLimit = 2000

    func appendStderr(_ line: String) {
        stderrTailLock.lock()
        stderrTail += line
        if !line.hasSuffix("\n") { stderrTail += "\n" }
        if stderrTail.count > Self.stderrTailLimit {
            stderrTail = String(stderrTail.suffix(Self.stderrTailLimit))
        }
        stderrTailLock.unlock()
    }

    func takeStderrTail() -> String {
        stderrTailLock.lock()
        let tail = stderrTail
        stderrTail = ""
        stderrTailLock.unlock()
        return tail
    }

    /// Signalled once by the stderr drain when it has read the stream to its
    /// end. Set for each process the cartridge is started as.
    var stderrDrained: DispatchSemaphore?

    /// How long a stopped cartridge's drain is given to read the last lines
    /// it wrote.
    static let stderrDrainGrace: DispatchTimeInterval = .milliseconds(500)

    /// The end of what the cartridge's process, now ended, wrote on stderr,
    /// taken: the process's end ends the stream, and the drain is given
    /// `stderrDrainGrace` to read to its last line. A descendant still holding
    /// the pipe keeps it open; what was read by then is what is taken.
    func stoppedStderrTail() -> String {
        if let drained = stderrDrained, drained.wait(timeout: .now() + Self.stderrDrainGrace) == .success {
            // Signalled once: put it back for any later reader.
            drained.signal()
        }
        var tail = takeStderrTail()
        while tail.hasSuffix("\n") { tail.removeLast() }
        return tail
    }
    var pendingHeartbeats: [MessageId: Date]
    /// Last death error message (includes stderr if available). Used for ERR frames
    /// sent when attempting to write to a dead cartridge.
    var lastDeathMessage: String?
    /// Set before calling killProcess() to signal why the death occurred.
    /// `handleCartridgeDeath` checks this to determine ERR frame behavior:
    /// - `nil` → unexpected crash → ERR "CARTRIDGE_DIED"
    /// - `.oomKill` → OOM watchdog kill → ERR "OOM_KILLED"
    /// - `.heartbeatTimeout` → health failure → ERR "CARTRIDGE_UNHEALTHY"
    /// - `.appExit` → clean shutdown → no ERR frames
    var shutdownReason: ShutdownReason?
    /// Physical memory footprint in MB (self-reported via heartbeat response meta).
    var memoryFootprintMb: UInt64
    /// Resident set size in MB (self-reported via heartbeat response meta).
    var memoryRssMb: UInt64
    /// Unix timestamp seconds of the last heartbeat response. `nil` until
    /// the first successful heartbeat round-trip completes.
    var lastHeartbeatUnixSeconds: Int64?
    /// Number of times this cartridge has been respawned after death.
    var restartCount: UInt64
    /// Cumulative protocol drop count self-reported by the cartridge as
    /// `drops_total` in heartbeat response meta (writer-gate post-terminal
    /// drops, closed-channel sends, …). `nil` until the first heartbeat
    /// round-trip carries the counter. Survives across readings (each
    /// heartbeat carries the cartridge's running total).
    var protocolDropsTotal: UInt64?
    /// The cartridge's last-known concurrency-pool state map (see
    /// Pools.swift): captured at HELLO and refreshed by every heartbeat
    /// reply. This IS the capacity surface; there is no scalar.
    var poolStates: PoolStates
    /// Operator `configured` values queued for delivery on the next
    /// heartbeat probe (the heartbeat is the config channel). Cleared when
    /// a probe carries them.
    var pendingDesired: DesiredCapacities

    init(
        path: String,
        cartridgeDir: String,
        capGroups: [CapGroup],
        bundleSHA256: String?,
        lifecycle: CartridgeLifecycle = .discovered
    ) {
        // A recorded bundle hash describes a directory; a cartridge without
        // one has nothing to hold to it.
        precondition(
            bundleSHA256 == nil || !cartridgeDir.isEmpty,
            "BUG: a bundled cartridge registered without its directory (\(path))"
        )
        self.path = path
        self.cartridgeDir = cartridgeDir
        self.bundleSHA256 = bundleSHA256
        self.manifest = Data()
        self.limits = Limits()
        self.capGroups = capGroups
        self.running = false
        self.generation = 0
        self.helloFailed = false
        self.isRemoved = false
        self.retiringSince = nil
        self.lifecycle = lifecycle
        self.pendingHeartbeats = [:]
        self.lastDeathMessage = nil
        self.shutdownReason = nil
        self.memoryFootprintMb = 0
        self.memoryRssMb = 0
        self.lastHeartbeatUnixSeconds = nil
        self.restartCount = 0
        self.protocolDropsTotal = nil
        self.poolStates = [:]
        self.pendingDesired = [:]
        self.attachmentError = nil
    }

    /// Advance the process identity before a spawn or teardown boundary.
    /// Generation exhaustion is not recoverable: wrapping would make stale
    /// reader events indistinguishable from events emitted by a new process.
    func advanceGeneration() {
        precondition(generation < UInt64.max, "cartridge process generation exhausted")
        generation += 1
    }

    /// Per-cartridge attachment failure, if any. Set by `recordAttachmentError` at
    /// the HELLO / identity / spawn failure sites, surfaced up through
    /// `installedCartridgeRecord()` into RelayNotify.
    var attachmentError: CartridgeAttachmentError?

    /// Whether discovery refused this install, for its `attachmentError`. It is
    /// in the inventory only: never started, and no twin of an install the
    /// host can attach. (the reference keeps these apart, as static inventory
    /// records)
    var refusedByDiscovery = false

    /// The install directory's content hash, computed ONCE per process
    /// lifetime (cleared on spawn so a re-spawn re-reads the install it is
    /// actually launching — the reference host hashes once at registration).
    /// `installedCartridgeRecord()` runs on every RelayNotify rebuild, under
    /// the host lock, on the host loop; re-hashing a model cartridge there
    /// (a gigabyte on a real install) took tens of seconds per rebuild and
    /// starved the loop of the death and frame events it exists to serve.
    var directoryHash: String?

    func directoryHashMemo(_ dir: String) throws -> String {
        if let hash = directoryHash { return hash }
        let hash = try computeCartridgeDirectoryHash(atPath: dir)
        directoryHash = hash
        return hash
    }

    /// The content hash this cartridge's record carries. A bundled
    /// cartridge's identity is the hash its build recorded; its directory is
    /// held to it when the cartridge is started, not here. Any other
    /// cartridge's is its directory's own hash, memoised.
    func identityHash(_ dir: String) throws -> String {
        if let recorded = bundleSHA256 { return recorded }
        return try directoryHashMemo(dir)
    }

    func installedCartridgeRecord() -> InstalledCartridgeRecord? {
        if isRemoved {
            return nil
        }
        let baseRecord: InstalledCartridgeRecord
        if cartridgeDir.isEmpty {
            // Attached cartridge (no on-disk anchor) — pre-connected for
            // in-process / interop / host-embedded use. Its identity is
            // derived from the HELLO manifest (the same
            // (registry_url, channel, id, version) four-tuple a
            // registered install carries), with the sha256 taken over the
            // manifest bytes — the only stable artefact available without
            // a file on disk. Mirrors the reference
            // `installed_cartridge_record_from_manifest`
            // (capdag/src/bifaci/host_runtime.rs) and capdag-go's
            // `installedCartridgeRecordFromManifest`. WITHOUT this an
            // attached cartridge is silently dropped from every
            // RelayNotify (identity gates advertisement), so the engine
            // never learns it exists and the relay switch waits forever
            // for capabilities. The one attachment error an attached
            // cartridge holds is `duplicate` (a twin of another artifact
            // of its identity on this host), which `refuseDuplicatesLocked`
            // records from this very identity; any other is an upstream
            // bug, so fail hard rather than manufacturing a placeholder id.
            if let error = attachmentError, error.kind != .duplicate {
                fatalError("BUG: attached cartridge (no cartridgeDir) carries the attachment error \(error.kind) — only a twin's duplicate is recorded on one")
            }
            guard let fromManifest = Self.installedCartridgeRecordFromManifest(manifest) else {
                // Manifest does not parse — the record is honestly absent.
                return nil
            }
            baseRecord = fromManifest
        } else {
            guard let dirRecord = buildInstalledCartridgeRecord(
                cartridgeDir: cartridgeDir,
                attachmentError: attachmentError,
                hash: { try identityHash($0) }
            ) else {
                return nil
            }
            baseRecord = dirRecord
        }
        // Override the builder's default lifecycle (which is
        // `.discovered`, the safe sentinel) with the per-cartridge
        // tracked phase. The builder doesn't know about the host's
        // `ManagedCartridge` state — so we layer the host-side
        // truth on top here.
        return InstalledCartridgeRecord(
            registryURL: baseRecord.registryURL,
            id: baseRecord.id,
            channel: baseRecord.channel,
            version: baseRecord.version,
            sha256: baseRecord.sha256,
            capGroups: baseRecord.capGroups,
            attachmentError: attachmentError ?? baseRecord.attachmentError,
            runtimeStats: baseRecord.runtimeStats,
            lifecycle: lifecycle
        )
    }

    /// Whether the host left this cartridge unattached as a twin of another
    /// artifact of its identity.
    var isDuplicate: Bool {
        attachmentError?.kind == .duplicate
    }

    /// What a call addressed to this cartridge is told when the cartridge
    /// cannot serve it (`namedRefusal`), or nil when it can. One whose
    /// handshake failed, or that cannot be started at all, is
    /// `CARTRIDGE_UNAVAILABLE`; one the host refused — a twin of another
    /// artifact of its identity, a failed identity check, a misplaced or
    /// changed install — is `CARTRIDGE_REFUSED` with the refusal's words. One
    /// the discovery scan is still inspecting or verifying has cleared no
    /// gate yet and is `CARTRIDGE_UNAVAILABLE`, naming that phase; a
    /// registered cartridge (`.discovered`, the sentinel `registerCartridge`
    /// leaves) is started on demand. (matches Rust
    /// `ManagedCartridge::named_refusal`, whose host has no discovery phases)
    func namedRefusal(_ target: CartridgeAddress) -> (code: String, message: String)? {
        if helloFailed {
            if let error = attachmentError,
               ![CartridgeAttachmentErrorKind.handshakeFailed, .manifestInvalid, .incompatible, .entryPointMissing].contains(error.kind)
            {
                return ("CARTRIDGE_REFUSED", error.message)
            }
            return ("CARTRIDGE_UNAVAILABLE", "Cartridge '\(target)' failed handshake and cannot be spawned")
        }
        if lifecycle == .inspecting || lifecycle == .verifying {
            return ("CARTRIDGE_UNAVAILABLE", "Cartridge '\(target)' is \(lifecycle.rawValue), not yet operational")
        }
        return nil
    }

    /// Build the install identity for a cartridge attached over raw
    /// streams (no on-disk anchor: the dev / host-embedded / interop
    /// path). The identity four-tuple `(registry_url, channel, id,
    /// version)` comes from the HELLO manifest; the sha256 is taken over
    /// the manifest bytes (the only stable artefact available without a
    /// file on disk). An attached cartridge has already completed
    /// HELLO + identity verification by the time this is called, so it is
    /// operational by construction. Mirrors the reference
    /// `installed_cartridge_record_from_manifest`. Returns nil if the
    /// manifest does not parse (the caller still attaches; the record is
    /// honestly absent).
    static func installedCartridgeRecordFromManifest(_ manifest: Data) -> InstalledCartridgeRecord? {
        return Bifaci.installedCartridgeRecordFromManifest(manifest)
    }

    /// Record a per-cartridge attachment failure and mark the cartridge as
    /// permanently broken (no on-demand respawn).
    ///
    /// Callers are expected to hold the host's `stateLock`.
    func recordAttachmentError(kind: CartridgeAttachmentErrorKind, message: String) {
        helloFailed = true
        attachmentError = CartridgeAttachmentError.now(kind: kind, message: message)
    }

    static func attached(
        manifest: Data,
        limits: Limits,
        capGroups: [CapGroup],
        poolStates: PoolStates
    ) -> ManagedCartridge {
        let cartridge = ManagedCartridge(path: "", cartridgeDir: "", capGroups: capGroups, bundleSHA256: nil)
        cartridge.manifest = manifest
        cartridge.limits = limits
        cartridge.running = true
        cartridge.generation = 1
        cartridge.poolStates = poolStates
        // Attached ⇒ HELLO + identity verification already succeeded ⇒
        // operational (and therefore dispatchable). Without this the
        // default `.discovered` lifecycle would hold the cartridge out of
        // the dispatchable set in `installedCartridgeRecord()` even though
        // it is live. Mirrors the `Lifecycle: Operational` the reference /
        // capdag-go stamp on the manifest-derived attached record.
        cartridge.lifecycle = .operational
        return cartridge
    }

    /// Kill the cartridge process if running. Waits for exit.
    func killProcess() {
        guard let p = pid else { return }
        kill(p, SIGTERM)
        var status: Int32 = 0
        let result = waitpid(p, &status, WNOHANG)
        if result == 0 {
            // Still running after SIGTERM
            Thread.sleep(forTimeInterval: 0.5)
            let result2 = waitpid(p, &status, WNOHANG)
            if result2 == 0 {
                kill(p, SIGKILL)
                _ = waitpid(p, &status, 0)
            }
        }
        pid = nil
    }

    /// Give the start of this cartridge up, and answer the frames kept for it:
    /// its process is stopped, and the start collects it. Caller must hold the
    /// host's `stateLock`.
    func giveUpStart() -> [Frame] {
        if let startingPid { kill(startingPid, SIGKILL) }
        startingPid = nil
        defer { starting = nil }
        return starting ?? []
    }

    /// Write a frame to this cartridge's stdin (thread-safe).
    /// Returns false if the cartridge is dead or write fails.
    @discardableResult
    func writeFrame(_ frame: Frame) -> Bool {
        writerLock.lock()
        defer { writerLock.unlock() }
        guard let w = writer else { return false }
        do {
            try w.write(frame)
            return true
        } catch {
            return false
        }
    }
}

// MARK: - HostProtocolStats

/// The host runtime's protocol observability snapshot (L8): per-reason drop
/// counters, routing-table sizes, and GC totals. Serializable; field names
/// are the mirror contract (mirrors Rust `HostProtocolStats` wire-for-wire
/// over RelayNotify JSON).
public struct HostProtocolStats: Codable, Sendable {
    public let drops: DropSnapshot
    /// Benign post-terminal stragglers — the expected teardown crossing,
    /// counted per frame type. Separate from `drops`: nothing went wrong.
    public let stragglers: StragglerSnapshot
    public let outgoingRids: Int
    public let incomingRxids: Int
    public let incomingToPeerRids: Int
    public let outgoingMaxSeq: Int
    public let routingGcRunsTotal: UInt64
    public let routingGcEvictedTotal: UInt64

    enum CodingKeys: String, CodingKey {
        case drops
        case stragglers
        case outgoingRids = "outgoing_rids"
        case incomingRxids = "incoming_rxids"
        case incomingToPeerRids = "incoming_to_peer_rids"
        case outgoingMaxSeq = "outgoing_max_seq"
        case routingGcRunsTotal = "routing_gc_runs_total"
        case routingGcEvictedTotal = "routing_gc_evicted_total"
    }

    public init(
        drops: DropSnapshot,
        stragglers: StragglerSnapshot = StragglerSnapshot(),
        outgoingRids: Int,
        incomingRxids: Int,
        incomingToPeerRids: Int,
        outgoingMaxSeq: Int,
        routingGcRunsTotal: UInt64,
        routingGcEvictedTotal: UInt64
    ) {
        self.drops = drops
        self.stragglers = stragglers
        self.outgoingRids = outgoingRids
        self.incomingRxids = incomingRxids
        self.incomingToPeerRids = incomingToPeerRids
        self.outgoingMaxSeq = outgoingMaxSeq
        self.routingGcRunsTotal = routingGcRunsTotal
        self.routingGcEvictedTotal = routingGcEvictedTotal
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        drops = try c.decode(DropSnapshot.self, forKey: .drops)
        // `stragglers` mirrors Rust's `#[serde(default)]`: absent means "none
        // reported", not "malformed payload".
        stragglers = try c.decodeIfPresent(StragglerSnapshot.self, forKey: .stragglers) ?? StragglerSnapshot()
        outgoingRids = try c.decode(Int.self, forKey: .outgoingRids)
        incomingRxids = try c.decode(Int.self, forKey: .incomingRxids)
        incomingToPeerRids = try c.decode(Int.self, forKey: .incomingToPeerRids)
        outgoingMaxSeq = try c.decode(Int.self, forKey: .outgoingMaxSeq)
        routingGcRunsTotal = try c.decode(UInt64.self, forKey: .routingGcRunsTotal)
        routingGcEvictedTotal = try c.decode(UInt64.self, forKey: .routingGcEvictedTotal)
    }

}

// MARK: - CartridgeHost

/// Multi-cartridge host runtime managing N cartridge processes.
///
/// Routes CBOR protocol frames between a relay connection (engine) and
/// individual cartridge processes. Handles HELLO handshake, heartbeat health
/// monitoring, and capability advertisement.
///
/// Usage:
/// ```swift
/// let host = CartridgeHost()
/// try host.attachCartridge(stdinHandle: cartridgeStdin, stdoutHandle: cartridgeStdout)
/// try host.run(relayRead: relayReadHandle, relayWrite: relayWriteHandle) { Data() }
/// ```
@available(macOS 10.15.4, iOS 13.4, *)
public final class CartridgeHost: @unchecked Sendable {

    // MARK: - Properties

    private static let log = OSLog(subsystem: "com.machinefabric.bifaci", category: "CartridgeHost")

    /// Managed cartridge binaries.
    private var cartridges: [ManagedCartridge] = []

    /// What this host allows its cartridges to do (12.2 §Policy): given by the
    /// relay's Policy frames, or by `setPolicy` for a host its builder tells
    /// directly. Sent to each cartridge before anything is routed to it; nil
    /// until the first one, and no routed request is served then. Guarded by
    /// `stateLock`. (matches Rust CartridgeHostRuntime.policy)
    private var policy: HostPolicy?

    /// List 1: OUTGOING_RIDS — tracks peer requests sent BY cartridges (RID → cartridge_idx).
    /// Used for death cleanup (ERR all pending peer requests when cartridge dies).
    /// Cleaned up only on cartridge death, never on terminal frames.
    /// Entries also drop on routing-table GC (see `gcRoutingTablesIfNeededLocked`).
    private var outgoingRids: [MessageId: Int] = [:]
    /// Parallel touched-at clock for `outgoingRids`. Same key set;
    /// values are `mach_absolute_time` ticks. Read by the GC to
    /// pick the oldest 25 % of entries when the table exceeds the
    /// soft watermark. Updated on insert and on every read that
    /// matches the entry (so a flow that's still seeing
    /// continuations stays "fresh"). Never read by the routing
    /// fast path — only the GC sees it.
    private var outgoingRidsTouched: [MessageId: UInt64] = [:]

    /// List 2: INCOMING_RXIDS — tracks incoming requests FROM relay ((XID, RID) → cartridge_idx).
    /// Routes continuation frames (STREAM_START/CHUNK/STREAM_END/END/ERR) to the correct cartridge.
    ///
    /// Lifecycle: the entry lives from REQ until the request's
    /// RESPONSE terminal, NOT the request-body END. The body END only sets a
    /// body-done marker (`incomingBodyDone`) so self-loop peer-response data
    /// frames fall through to outgoing routing; the handler's response
    /// terminal passing outbound (plus body done) is what releases the entry.
    /// A response terminating BEFORE the body END (response-first race) is
    /// remembered in `incomingResponseDone` so the body END releases the
    /// entry immediately. Keeping the entry alive through the response phase
    /// is what routes engine→cartridge CREDIT grants for the handler's output
    /// streams — without it, any response larger than the initial window
    /// deadlocks.
    /// Bounded by `routingTableHardCap`; the GC evicts the
    /// least-recently-touched entries when the table exceeds the
    /// soft watermark.
    private var incomingRxids: [RxidKey: Int] = [:]
    private var incomingRxidsTouched: [RxidKey: UInt64] = [:]

    /// Keys in `incomingRxids` whose REQUEST BODY has terminated (END/ERR
    /// delivered to the handler) while the entry stays alive for the
    /// response phase. Data/terminal frames for a body-done key are self-loop
    /// peer responses and route via `outgoingRids`. Cleared with the entry.
    private var incomingBodyDone: Set<RxidKey> = []

    /// Keys whose handler RESPONSE has terminated before the request body
    /// END arrived (response-first race). When the body END then arrives,
    /// the entry is released immediately. Cleared with the entry.
    private var incomingResponseDone: Set<RxidKey> = []

    /// How many terminal-released RIDs the discrimination ring retains
    /// (mirrors the Rust host's `RECENT_RELEASED_RIDS_CAP`).
    static let recentReleasedRidsCap = 64

    /// Bounded ring of RIDs whose routing entries were released by an
    /// OBSERVED terminal — a completed request, a completed peer response, or
    /// a cartridge death (which synthesizes the ERR terminal itself). This is
    /// the discriminator between the two ways a frame can arrive with no
    /// routing entry: a hit means the frame crossed its request's terminal in
    /// flight (the ordinary teardown race of credit-based flow control —
    /// counted as a benign straggler), a miss means the host never routed this RID
    /// within the ring's horizon (`no_route`, a genuine anomaly). GC
    /// evictions are deliberately NOT recorded here: an evicted entry never
    /// saw its terminal, so a frame for it is real routing loss and stays
    /// `no_route` beside `routingGcEvictedTotal`. Guarded by `stateLock`.
    internal var recentReleasedRids: [MessageId] = []

    /// Record that `rid`'s routing entry was released by an observed
    /// terminal. Deduplicated; bounded at `recentReleasedRidsCap`.
    /// Caller holds `stateLock`.
    internal func noteReleasedRidLocked(_ rid: MessageId) {
        if recentReleasedRids.contains(rid) {
            return
        }
        if recentReleasedRids.count == Self.recentReleasedRidsCap {
            recentReleasedRids.removeFirst()
        }
        recentReleasedRids.append(rid)
    }

    /// Whether `rid`'s routing entry was recently released by a terminal —
    /// the benign-straggler / no_route discriminator for unroutable frames.
    /// Caller holds `stateLock`.
    internal func recentlyReleasedRidLocked(_ rid: MessageId) -> Bool {
        recentReleasedRids.contains(rid)
    }

    /// Tracks which incoming request spawned which outgoing peer RIDs.
    /// Maps parent (xid, rid) → list of child peer RIDs. Used for cancel cascade.
    /// Same GC discipline as `incomingRxids` — eviction here is
    /// keyed off the parent's touched-at, not the children's.
    private var incomingToPeerRids: [RxidKey: [MessageId]] = [:]
    private var incomingToPeerRidsTouched: [RxidKey: UInt64] = [:]

    /// Aggregate capabilities (serialized JSON manifest of all cartridge caps).
    private var _capabilities: Data = Data()

    /// State lock — protects cartridges, outgoingRids, incomingRxids, capabilities, closed.
    private let stateLock = NSLock()

    /// Outbound writer — writes frames to the relay (toward engine).
    private var outboundWriter: FrameWriter?
    private let outboundLock = NSLock()

    /// Max-seen seq per flow for cartridge-originated frames.
    /// Used to set seq on host-generated ERR frames (max_seen + 1).
    /// Protected by stateLock (same as outgoingRids/incomingRxids).
    /// Bounded by `routingTableHardCap` like the routing tables;
    /// stale entries (whose flow died without a terminal frame the
    /// cleanup path could see) are evicted oldest-first by the
    /// touched-at clock recorded in `outgoingMaxSeqTouched`.
    private var outgoingMaxSeq: [FlowKey: UInt64] = [:]
    private var outgoingMaxSeqTouched: [FlowKey: UInt64] = [:]

    /// Generous cap on the per-host routing tables. The
    /// "intentionally leaked until cartridge death" semantics on
    /// `incomingRxids` (and the parallel structure on
    /// `outgoingRids` / `incomingToPeerRids` / `outgoingMaxSeq`)
    /// means a cartridge that creates many distinct request IDs
    /// without dying will accumulate entries forever. In normal
    /// use we observed ~568 entries across a long session; 8192
    /// gives ~14× headroom before the GC fires, which is enough to
    /// cover bursts (PDF disbind→ForEach×N→LLM-call patterns) while
    /// still catching a runaway producer well before it grows
    /// memory by megabytes.
    /// How long a retired cartridge may keep running to finish the requests
    /// it is already serving.
    ///
    /// Retirement means "stop giving this install NEW work", not "destroy the
    /// work it is doing". The cartridge is dropped from the inventory
    /// immediately (so nothing new routes to it) and killed only once its
    /// in-flight requests have terminated. This bound is a backstop for a
    /// cartridge that never finishes; heartbeat monitoring still applies
    /// during the drain. Mirrors the reference `RETIRE_DRAIN_TIMEOUT`.
    private static let retireDrainTimeout: TimeInterval = 600

    private static let routingTableHardCap = 8192
    /// Soft watermark — when an insertion would push a table at or
    /// above this size, the GC fires and evicts the oldest 25% by
    /// `touchedAt`. Set to ~80 % of `hardCap` so the GC runs ahead
    /// of the cap rather than spinning right at it.
    private static let routingTableSoftWatermark = 6553
    /// Fraction of entries to drop in one GC pass. Lower values
    /// re-fire the GC more often (more log noise, more lock churn);
    /// higher values discard entries that may still be live (more
    /// likely to drop a continuation frame). 25 % is a balance —
    /// matches the watermark distance so two consecutive GC passes
    /// can carry the table back down to half-full if traffic
    /// briefly stays above the watermark.
    private static let routingTableGcEvictionFraction = 0.25

    /// Diagnostic counts for the routing-table GC. Reset to zero
    /// only when the host is constructed; expose via `os_log` each
    /// time the GC fires so a runaway producer is visible in the
    /// unified log without needing a custom subscriber.
    private var routingTableGcRunsTotal: UInt64 = 0
    private var routingTableGcEvictedTotal: UInt64 = 0

    /// Dropped-frame accounting (L8): unroutable continuations and frames
    /// for dead cartridges are counted drops, never silent losses.
    let drops = DropCounters()
    /// Benign post-terminal stragglers — the expected teardown race,
    /// counted per frame type, never drops (nothing went wrong).
    let stragglers = StragglerCounters()

    /// Protocol observability snapshot (L8): drop counters, routing-table
    /// sizes, and GC totals for this host. Serialized field names are the
    /// mirror contract (see `HostProtocolStats`).
    public func protocolStats() -> HostProtocolStats {
        stateLock.lock()
        defer { stateLock.unlock() }
        return protocolStatsLocked()
    }

    /// Caller MUST hold `stateLock`.
    private func protocolStatsLocked() -> HostProtocolStats {
        return HostProtocolStats(
            drops: drops.snapshot(),
            stragglers: stragglers.snapshot(),
            outgoingRids: outgoingRids.count,
            incomingRxids: incomingRxids.count,
            incomingToPeerRids: incomingToPeerRids.count,
            outgoingMaxSeq: outgoingMaxSeq.count,
            routingGcRunsTotal: routingTableGcRunsTotal,
            routingGcEvictedTotal: routingTableGcEvictedTotal
        )
    }

    /// Mark an entry in `incomingRxids` as touched right now.
    /// Caller MUST hold `stateLock`. Called both on insert and on
    /// every read that hits an existing key, so a still-streaming
    /// flow stays "fresh" for the GC.
    private func touchIncomingRxidLocked(_ key: RxidKey) {
        incomingRxidsTouched[key] = mach_absolute_time()
    }

    private func touchOutgoingRidLocked(_ rid: MessageId) {
        outgoingRidsTouched[rid] = mach_absolute_time()
    }

    private func touchIncomingToPeerRidsLocked(_ key: RxidKey) {
        incomingToPeerRidsTouched[key] = mach_absolute_time()
    }

    private func touchOutgoingMaxSeqLocked(_ key: FlowKey) {
        outgoingMaxSeqTouched[key] = mach_absolute_time()
    }

    /// Run the GC if any routing table has crossed its soft
    /// watermark. Caller MUST hold `stateLock`. Logs at `.error`
    /// (this is unusual enough that we want it visible by default
    /// in `log show --predicate 'subsystem == "com.machinefabric.bifaci"'`,
    /// even when the user hasn't enabled info-level capture).
    ///
    /// Each table is GC'd independently — they share the soft
    /// watermark and eviction fraction, but their key sets don't
    /// overlap so there's no benefit to ganging them. Eviction
    /// drops the parallel `*Touched` entry too, so the touched
    /// maps cannot grow past their primary tables.
    private func gcRoutingTablesIfNeededLocked() {
        if incomingRxids.count >= Self.routingTableSoftWatermark {
            gcRoutingTableLocked(
                tableName: "incomingRxids",
                primary: &incomingRxids,
                touched: &incomingRxidsTouched
            )
        }
        if outgoingRids.count >= Self.routingTableSoftWatermark {
            gcRoutingTableLocked(
                tableName: "outgoingRids",
                primary: &outgoingRids,
                touched: &outgoingRidsTouched
            )
        }
        if incomingToPeerRids.count >= Self.routingTableSoftWatermark {
            gcRoutingTableLocked(
                tableName: "incomingToPeerRids",
                primary: &incomingToPeerRids,
                touched: &incomingToPeerRidsTouched
            )
        }
        if outgoingMaxSeq.count >= Self.routingTableSoftWatermark {
            gcRoutingTableLocked(
                tableName: "outgoingMaxSeq",
                primary: &outgoingMaxSeq,
                touched: &outgoingMaxSeqTouched
            )
        }
    }

    /// Generic GC pass: drop the oldest
    /// `routingTableGcEvictionFraction` of `primary` (and its
    /// matching `touched` entries) by `touchedAt` ascending. Keys
    /// missing from `touched` are treated as oldest (touchedAt = 0)
    /// — they're either pre-touch state or buggy non-touched
    /// inserts; either way, evicting them is safer than letting
    /// them linger.
    private func gcRoutingTableLocked<K, V>(
        tableName: String,
        primary: inout [K: V],
        touched: inout [K: UInt64]
    ) {
        let beforeCount = primary.count
        let evictCount = max(1, Int(Double(beforeCount) * Self.routingTableGcEvictionFraction))
        // Build (key, touchedAt) pairs and pick the oldest N.
        // O(n log n) sort over `n = beforeCount`; with the cap at
        // 8192 this is < 100 µs even on a low-end Mac. Acceptable
        // for an event that should fire only when something is
        // genuinely off-the-rails.
        let candidates: [(K, UInt64)] = primary.keys.map { key in
            (key, touched[key] ?? 0)
        }
        let sorted = candidates.sorted { $0.1 < $1.1 }
        let victims = sorted.prefix(evictCount)
        for (key, _) in victims {
            primary.removeValue(forKey: key)
            touched.removeValue(forKey: key)
        }
        routingTableGcRunsTotal &+= 1
        routingTableGcEvictedTotal &+= UInt64(evictCount)

        os_log(.error, log: Self.log,
               "[routing-gc] table=%{public}@ before=%{public}d evicted=%{public}d after=%{public}d total_runs=%{public}llu total_evicted=%{public}llu — least-recently-touched entries dropped to keep the table under %{public}d. If this fires repeatedly, a cartridge or relay path is producing request IDs without ever terminating their flows.",
               tableName, beforeCount, evictCount, primary.count,
               routingTableGcRunsTotal, routingTableGcEvictedTotal,
               Self.routingTableHardCap)

        // If the primary still exceeds the hard cap after this
        // pass (extreme runaway), evict more aggressively until
        // we're back under the watermark. This is a guard, not a
        // hot path — the loop runs at most 1-2 times even at
        // pathological growth rates.
        while primary.count >= Self.routingTableHardCap {
            let extraEvict = max(1, primary.count - Self.routingTableSoftWatermark)
            let extras: [(K, UInt64)] = primary.keys.map { ($0, touched[$0] ?? 0) }
            let extrasSorted = extras.sorted { $0.1 < $1.1 }
            for (key, _) in extrasSorted.prefix(extraEvict) {
                primary.removeValue(forKey: key)
                touched.removeValue(forKey: key)
            }
            routingTableGcEvictedTotal &+= UInt64(extraEvict)
            os_log(.error, log: Self.log,
                   "[routing-gc] table=%{public}@ HARD CAP secondary pass evicted=%{public}d new_size=%{public}d",
                   tableName, extraEvict, primary.count)
        }
    }

    /// Cartridge events from reader threads.
    private var eventQueue: [CartridgeEvent] = []
    private let eventLock = NSLock()
    private let eventSemaphore = DispatchSemaphore(value: 0)

    /// Whether the host is closed.
    private var closed = false

    /// One-shot run() guard. Mirrors the Rust reference's
    /// `event_rx.take().expect("run() must only be called once")`
    /// (capdag/src/bifaci/host_runtime.rs:875). A `CartridgeHost` is
    /// scoped to a single relay session — callers that need a new
    /// session must construct a new host.
    private var hasRun = false
    private let hasRunLock = NSLock()

    /// Lifecycle observer. Set by callers that want to be notified
    /// when a cartridge transitions in/out of the running state
    /// (typically `CartridgeDaemon` to forward to its Mac-app
    /// client via reverse-XPC). Held weakly so the observer's
    /// lifecycle is owned by its real holder. Mirrors
    /// `CartridgeHostRuntime::observer` in the Rust reference.
    private weak var _observer: CartridgeHostObserver?
    private let observerLock = NSLock()

    public func setObserver(_ observer: CartridgeHostObserver?) {
        observerLock.lock()
        _observer = observer
        observerLock.unlock()
    }

    private var observer: CartridgeHostObserver? {
        observerLock.lock()
        let o = _observer
        observerLock.unlock()
        return o
    }

    // MARK: - Initialization

    /// Create a new cartridge host runtime.
    ///
    /// After creation, register cartridges with `registerCartridge()` or
    /// attach pre-connected cartridges with `attachCartridge()`, then call `run()`.
    public init() {}

    // MARK: - Cartridge Management

    /// Register a cartridge for on-demand spawning.
    ///
    /// The cartridge is NOT spawned immediately. It will be spawned on demand when
    /// a REQ arrives for one of its known caps.
    ///
    /// - Parameters:
    ///   - path: Path to the entry point binary (resolved from cartridge.json)
    ///   - cartridgeDir: Path to the version directory containing cartridge.json
    ///   - capGroups: Cap groups parsed from the cartridge's HELLO
    ///     manifest at discovery time, advertised in RelayNotify; we
    ///     don't carry a parallel flat cap list that could drift.
    ///   - bundleSHA256: For a bundled cartridge, the directory hash its
    ///     build's signed bundle manifest records (`DiscoveredCartridge.directory`'s
    ///     `bundleSHA256`); `nil` for an installed or dev one. When given it
    ///     is the cartridge's identity, the directory is not hashed here, and
    ///     the directory is held to it each time the cartridge is started.
    public func registerCartridge(path: String, cartridgeDir: String, capGroups: [CapGroup], bundleSHA256: String?) {
        stateLock.lock()
        let cartridge = ManagedCartridge(
            path: path, cartridgeDir: cartridgeDir, capGroups: capGroups, bundleSHA256: bundleSHA256
        )
        cartridges.append(cartridge)
        refuseDuplicatesLocked()
        rebuildCapabilities()
        stateLock.unlock()
    }

    /// Leave unattached every cartridge another artifact of whose full
    /// identity (registry, channel, id, version and directory SHA-256) is on
    /// this host. A call is addressed to a cartridge by its identity, so two
    /// of one identity cannot be addressed apart: each carries the attachment
    /// error `duplicate`, naming the identity and where each is, and none of
    /// their caps is advertised. One that is running drains its calls and is
    /// shut down, as a retired cartridge is. A cartridge whose twin has gone
    /// is attached again. An install discovery refused keeps its own error and
    /// is nobody's twin. Run after every change to the cartridges. Caller
    /// must hold `stateLock`. (matches Rust `refuse_duplicates`)
    private func refuseDuplicatesLocked() {
        struct Identity: Hashable {
            let registryURL: String?
            let channel: String
            let id: String
            let version: String
            let sha256: String
        }
        let identities: [Identity?] = cartridges.map { cartridge in
            guard !cartridge.isRemoved, !cartridge.refusedByDiscovery,
                  let record = cartridge.installedCartridgeRecord() else { return nil }
            return Identity(
                registryURL: record.registryURL, channel: record.channel,
                id: record.id, version: record.version, sha256: record.sha256
            )
        }
        for (idx, cartridge) in cartridges.enumerated() {
            guard let identity = identities[idx] else { continue }
            let twins = identities.indices.filter { identities[$0] == identity }
            if twins.count == 1 {
                if cartridge.isDuplicate {
                    cartridge.attachmentError = nil
                    cartridge.helloFailed = false
                    cartridge.retiringSince = nil
                }
                continue
            }
            let address = cartridgeAddressText(
                registryURL: identity.registryURL, channel: identity.channel,
                id: identity.id, version: identity.version, sha256: identity.sha256
            )
            let places = twins.map { cartridgeLocationLocked($0) }
            let message = "cartridge \(address) is on this host \(twins.count) times (\(places.joined(separator: ", "))): "
                + "a call is addressed to a cartridge by its identity, so none of them is attached; remove all but one"
            if !(cartridge.isDuplicate && cartridge.attachmentError?.message == message) {
                cartridge.recordAttachmentError(kind: .duplicate, message: message)
            }
            cartridge.helloFailed = true
            if cartridge.running && cartridge.retiringSince == nil {
                cartridge.retiringSince = Date()
            }
        }
    }

    /// Where the cartridge at `idx` is, as a refusal names it: its version
    /// directory, else its binary, else its attached connection. Caller must
    /// hold `stateLock`. (matches Rust `cartridge_location`)
    private func cartridgeLocationLocked(_ idx: Int) -> String {
        let cartridge = cartridges[idx]
        if !cartridge.cartridgeDir.isEmpty { return cartridge.cartridgeDir }
        if !cartridge.path.isEmpty { return cartridge.path }
        return "attached connection \(idx)"
    }

    /// Outcome of probing one cartridge directory during discovery.
    ///
    /// - `.inProgress`: cartridge is mid-lifecycle (`.inspecting`,
    ///   `.verifying`). No caps registered with the engine; UI shows
    ///   the in-progress badge. The host keeps an entry so the next
    ///   `syncDiscoveryOutcomes` call doesn't drop the cartridge as
    ///   "removed from disk".
    /// - `.discovered`: HELLO + manifest-parse succeeded; the host can
    ///   spawn it on demand. Lifecycle is `.operational` from the
    ///   moment this outcome is published.
    /// - `.failed`: Discovery-time probe failed (manifest invalid, HELLO
    ///   timed out, entry point missing, quarantined, etc.). The
    ///   cartridge is kept as a non-spawnable entry so the attachment
    ///   error surfaces through `RelayNotify`.
    public enum DiscoveredCartridgeOutcome {
        /// Cartridge is still progressing through the lifecycle —
        /// hash being computed, registry verdict pending, etc. No
        /// caps are registered with the engine while in this state;
        /// the host's `installed_cartridges` snapshot includes the
        /// cartridge with its current `lifecycle` so the UI can
        /// render the in-progress badge.
        case inProgress(
            path: String,
            cartridgeDir: String,
            lifecycle: CartridgeLifecycle
        )
        /// Discovery probe succeeded. `capGroups` carries the
        /// cartridge's full manifest structure (parsed from HELLO at
        /// probe time). The host derives the flat cap-URN list from
        /// these groups when needed (cap-table / RelayNotify).
        /// Lifecycle is implicitly `.operational`. `bundleSHA256` is,
        /// for a bundled cartridge, the directory hash its build's signed
        /// bundle manifest records, which the host holds the directory to
        /// each time it starts the cartridge; `nil` for any other.
        case discovered(
            path: String,
            cartridgeDir: String,
            capGroups: [CapGroup],
            bundleSHA256: String?
        )
        case failed(
            path: String,
            cartridgeDir: String,
            kind: CartridgeAttachmentErrorKind,
            message: String
        )

        var path: String {
            switch self {
            case .inProgress(let path, _, _): return path
            case .discovered(let path, _, _, _): return path
            case .failed(let path, _, _, _): return path
            }
        }

        var cartridgeDir: String {
            switch self {
            case .inProgress(_, let dir, _): return dir
            case .discovered(_, let dir, _, _): return dir
            case .failed(_, let dir, _, _): return dir
            }
        }
    }

    /// Reconcile the host's cartridge state with the current on-disk truth,
    /// accepting both successfully discovered cartridges and discovery failures.
    ///
    /// After a rescan, the XPC service calls this with one outcome per
    /// cartridge version directory it walked. Failed outcomes are kept as
    /// non-spawnable entries so their attachment errors propagate through
    /// `RelayNotify` — the UI then knows *which* cartridge broke and *why*.
    ///
    /// Semantics:
    /// - **Same path, now discovered**: keep, update capGroups, clear any prior
    ///   attachment error.
    /// - **Same path, still failed**: update the attachment-error record with
    ///   the latest classification/message.
    /// - **Path gone**: kill the process if running and tombstone the
    ///   slot. The scan is authoritative about what exists on disk, so the
    ///   cartridge stops contributing installed-cartridge records and caps.
    ///   The slot itself is retained so any in-flight reader / death event
    ///   keyed by the historical cartridge index still resolves to the same
    ///   managed cartridge and can drain routing state safely.
    /// - **New path**: append a fresh entry (spawnable or failed-record).
    ///
    /// Matches by **path**, not by cap set — URN strings are not stable across
    /// rescans (quoting and tag order may differ), but the binary path is.
    /// Index of a cartridge in `cartridges` (slots are stable for the host's
    /// lifetime, so identity comparison is the address of the class instance).
    /// Caller must hold `stateLock`.
    private func cartridgeIndex(of cartridge: ManagedCartridge) -> Int {
        for (idx, candidate) in cartridges.enumerated() where candidate === cartridge {
            return idx
        }
        return -1
    }

    /// Requests this cartridge is currently serving or awaiting a peer
    /// response for. Both directions count: killing mid-peer-call strands the
    /// caller just as surely as killing mid-request. Caller must hold
    /// `stateLock`. Mirrors the reference `in_flight_count`.
    private func inFlightCountLocked(cartridgeIdx: Int) -> Int {
        guard cartridgeIdx >= 0 else { return 0 }
        var n = 0
        for (_, idx) in incomingRxids where idx == cartridgeIdx { n += 1 }
        for (_, idx) in outgoingRids where idx == cartridgeIdx { n += 1 }
        return n
    }

    /// Kill a retired cartridge, declaring the retirement as the reason so its
    /// pending work is attributed to the environment rather than reported as a
    /// cancellation. Caller must hold `stateLock`. Mirrors `retire_kill`.
    private func retireKillLocked(_ cartridge: ManagedCartridge) {
        cartridge.retiringSince = nil
        cartridge.shutdownReason = .rosterRetired
        cartridge.killProcess()
        cartridge.writerLock.lock()
        cartridge.writer?.close()
        cartridge.writer = nil
        cartridge.writerLock.unlock()
        cartridge.stdoutHandle = nil
        cartridge.stderrHandle = nil
        cartridge.running = false
        cartridge.lastDeathMessage = nil
        cartridge.pendingHeartbeats.removeAll()
    }

    /// Kill retired cartridges that have finished draining, and any whose
    /// drain outlived `retireDrainTimeout`. Called on the host's periodic
    /// stats tick. Caller must hold `stateLock`. Mirrors the reference
    /// `reap_drained_cartridges`.
    func reapDrainedCartridgesLocked() {
        let now = Date()
        for (idx, cartridge) in cartridges.enumerated() {
            guard let since = cartridge.retiringSince else { continue }
            if !cartridge.running {
                cartridge.retiringSince = nil
                continue
            }
            let drained = inFlightCountLocked(cartridgeIdx: idx) == 0
            let expired = now.timeIntervalSince(since) >= Self.retireDrainTimeout
            if drained || expired {
                retireKillLocked(cartridge)
            }
        }
    }

    public func syncDiscoveryOutcomes(_ outcomes: [DiscoveredCartridgeOutcome]) {
        stateLock.lock()
        defer {
            rebuildCapabilities()
            stateLock.unlock()
        }

        // Build a lookup: path → index in `outcomes`.
        let outcomeByPath: [String: Int] = {
            var map = [String: Int]()
            for (i, outcome) in outcomes.enumerated() {
                map[outcome.path] = i
            }
            return map
        }()

        var matchedOutcomeIndices = Set<Int>()

        // Walk existing cartridges and reconcile with the new outcomes.
        // Slots are stable for the lifetime of the host: reader /
        // death events carry cartridge indices captured when the
        // thread was spawned, so discovery must not renumber the
        // backing array under them.
        for cartridge in cartridges {
            if cartridge.path.isEmpty {
                continue
            }
            cartridge.refusedByDiscovery = false
            if let outcomeIdx = outcomeByPath[cartridge.path] {
                matchedOutcomeIndices.insert(outcomeIdx)
                // A roster that flaps — retire, then restore the same path
                // moments later, exactly what a transient registry outage
                // produces — must find the DRAINING process again rather than
                // leave it to die. Un-retiring keeps the live process, its warm
                // model, and its queue.
                cartridge.retiringSince = nil
                if cartridge.shutdownReason == .rosterRetired {
                    cartridge.shutdownReason = nil
                }
                cartridge.isRemoved = false
                switch outcomes[outcomeIdx] {
                case .inProgress(_, _, let lifecycle):
                    // Mid-lifecycle update: cartridge is now in
                    // `.inspecting` / `.verifying` etc. Don't
                    // touch capGroups (they may already be empty
                    // — they will be populated when the host
                    // promotes this cartridge to `.discovered` /
                    // operational). Don't set helloFailed —
                    // in-progress is not a failure state. Clear
                    // any stale attachment error from a prior
                    // pass so the UI doesn't show the old reason
                    // alongside the in-progress badge.
                    cartridge.capGroups = []
                    cartridge.bundleSHA256 = nil
                    cartridge.helloFailed = false
                    cartridge.attachmentError = nil
                    cartridge.lifecycle = lifecycle
                case .discovered(_, _, let capGroups, let bundleSHA256):
                    // Clear any prior attachment error — the probe succeeded
                    // this time around. Update cap_groups so the host's
                    // RelayNotify carries them on the wire even before the
                    // cartridge is spawned for a real REQ.
                    cartridge.capGroups = capGroups
                    cartridge.bundleSHA256 = bundleSHA256
                    cartridge.helloFailed = false
                    cartridge.attachmentError = nil
                    cartridge.lifecycle = .operational
                case .failed(_, _, let kind, let message):
                    // Still broken on this pass — refresh the error so the
                    // latest detected reason propagates. Lifecycle is
                    // irrelevant per the mutual-exclusivity contract;
                    // keep the safe sentinel.
                    cartridge.capGroups = []
                    cartridge.bundleSHA256 = nil
                    cartridge.refusedByDiscovery = true
                    cartridge.recordAttachmentError(kind: kind, message: message)
                    cartridge.lifecycle = .discovered
                }
            } else {
                // Cartridge path no longer on disk — uninstalled or
                // replaced. Retain the slot so any in-flight reader /
                // death event keyed by the historical cartridgeIdx
                // still resolves to the same ManagedCartridge.
                //
                // Retire = stop giving it NEW work. Clearing capGroups and
                // setting isRemoved does that immediately; whether the
                // PROCESS dies now depends on whether it is mid-request.
                cartridge.capGroups = []
                cartridge.attachmentError = nil
                cartridge.helloFailed = false
                cartridge.lifecycle = .discovered
                cartridge.isRemoved = true
                // One being started is stopped, and the requests that wait for
                // it are told why.
                if cartridge.starting != nil {
                    refuseKeptLocked(cartridge.giveUpStart(), CartridgeStartFailure(
                        code: "CARTRIDGE_UNAVAILABLE",
                        message: "the cartridge was removed while it was being started"
                    ))
                }
                if !cartridge.running {
                    continue
                }
                if inFlightCountLocked(cartridgeIdx: cartridgeIndex(of: cartridge)) == 0 {
                    retireKillLocked(cartridge)
                } else {
                    // DRAIN. Killing here would ERR every in-flight request of
                    // a cartridge that is healthy and doing exactly what it was
                    // asked to do. It finishes, then dies (see
                    // `reapDrainedCartridgesLocked`).
                    cartridge.retiringSince = Date()
                }
            }
        }

        // Append genuinely new outcomes (path not yet tracked by the host).
        for (i, outcome) in outcomes.enumerated() where !matchedOutcomeIndices.contains(i) {
            switch outcome {
            case .inProgress(let path, let dir, let lifecycle):
                let cartridge = ManagedCartridge(
                    path: path, cartridgeDir: dir, capGroups: [], bundleSHA256: nil, lifecycle: lifecycle
                )
                cartridges.append(cartridge)
            case .discovered(let path, let dir, let capGroups, let bundleSHA256):
                let cartridge = ManagedCartridge(
                    path: path, cartridgeDir: dir, capGroups: capGroups,
                    bundleSHA256: bundleSHA256, lifecycle: .operational
                )
                cartridges.append(cartridge)
            case .failed(let path, let dir, let kind, let message):
                let cartridge = ManagedCartridge(
                    path: path, cartridgeDir: dir, capGroups: [], bundleSHA256: nil
                )
                cartridge.refusedByDiscovery = true
                cartridge.recordAttachmentError(kind: kind, message: message)
                cartridges.append(cartridge)
            }
        }

        // An outcome above clears a twin's refusal with the rest of its
        // record; twins still on disk are refused again, and a former twin
        // whose other artifact left is attached.
        refuseDuplicatesLocked()
    }

    /// Attach a pre-connected cartridge (already running, ready for handshake).
    ///
    /// Performs HELLO handshake synchronously. Extracts manifest and caps.
    /// Starts a reader thread for this cartridge.
    ///
    /// - Parameters:
    ///   - stdinHandle: FileHandle to write to the cartridge's stdin
    ///   - stdoutHandle: FileHandle to read from the cartridge's stdout
    /// - Returns: Cartridge index
    /// - Throws: CartridgeHostError if handshake fails
    @discardableResult
    public func attachCartridge(stdinHandle: FileHandle, stdoutHandle: FileHandle) throws -> Int {
        let reader = FrameReader(handle: stdoutHandle)
        let writer = FrameWriter(handle: stdinHandle)

        // Perform the HELLO handshake via the wire layer: it enforces the
        // protocol-version match (L1), requires all limit fields, negotiates
        // the element-wise minimum of every limit including initial_credit,
        // and extracts the manifest.
        let handshake: HandshakeResult
        do {
            handshake = try performHandshakeWithManifest(reader: reader, writer: writer)
        } catch let error as FrameError {
            throw CartridgeHostError.handshakeFailed("\(error)")
        }
        let manifest = handshake.manifest
        let negotiatedLimits = handshake.limits

        // Parse cap groups from manifest (validates CAP_IDENTITY presence)
        let capGroups = try Self.extractCapGroups(from: manifest)
        let capUrns = capGroups.flatMap { $0.caps.map { $0.urn } }

        // Perform identity verification - send nonce, expect echo
        try Self.verifyCartridgeIdentity(reader: reader, writer: writer)

        // Create managed cartridge. The writer is the sole owner of
        // the stdin handle from this point — nothing else holds a
        // reference to it.
        let cartridge = ManagedCartridge.attached(
            manifest: manifest,
            limits: negotiatedLimits,
            capGroups: capGroups,
            poolStates: handshake.poolStates
        )
        cartridge.stdoutHandle = stdoutHandle
        cartridge.writerLock.lock()
        cartridge.writer = writer
        cartridge.writerLock.unlock()

        stateLock.lock()
        let idx = cartridges.count
        cartridges.append(cartridge)
        refuseDuplicatesLocked()
        // The identity check is the only request a cartridge serves before
        // its policy; it is given the policy before anything is routed.
        givePolicyLocked(idx)
        rebuildCapabilities()
        let observerPid = cartridge.pid
        let observerName = (cartridge.path as NSString).lastPathComponent
        let observerCaps = capUrns
        stateLock.unlock()

        // Start reader thread for this cartridge
        startCartridgeReaderThread(
            cartridgeIdx: idx,
            generation: cartridge.generation,
            reader: reader
        )

        // Notify lifecycle observer (XPC reverse-callback bridge, etc.).
        observer?.cartridgeSpawned(
            cartridgeIndex: idx,
            pid: observerPid,
            name: observerName,
            caps: observerCaps
        )

        return idx
    }

    /// Get the aggregate capabilities manifest (JSON-encoded list of all cartridge caps).
    public var capabilities: Data {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _capabilities
    }

    // MARK: - Main Run Loop

    /// Main run loop. Reads frames from the relay, routes to cartridges.
    /// Cartridge reader threads forward cartridge frames to the relay.
    ///
    /// Blocks until the relay closes or a fatal error occurs.
    ///
    /// - Parameters:
    ///   - relayRead: FileHandle to read frames from (relay/engine side)
    ///   - relayWrite: FileHandle to write frames to (relay/engine side)
    ///   - resourceFn: Callback to get current system resource state
    /// - Throws: CartridgeHostError on fatal errors
    public func run(
        relayRead: FileHandle,
        relayWrite: FileHandle,
        resourceFn: @escaping () -> Data
    ) throws {
        // One-shot enforcement — mirrors the Rust reference. A
        // second invocation would race with the first on
        // `eventQueue`/`outboundWriter`/`statsTimer` and silently
        // accumulate orphaned frames; we'd rather crash loud at the
        // misuse site than leak GBs of NSConcreteData.
        hasRunLock.lock()
        precondition(!hasRun, "CartridgeHost.run() may only be called once per host instance — construct a new CartridgeHost for a new relay session")
        hasRun = true
        hasRunLock.unlock()

        outboundLock.lock()
        outboundWriter = FrameWriter(handle: relayWrite)
        outboundLock.unlock()

        // Send initial RelayNotify with capabilities from any already-attached cartridges.
        // Cartridges attached before run() was called won't have sent their RelayNotify yet.
        stateLock.lock()
        rebuildCapabilities()
        stateLock.unlock()

        // Start relay reader thread — feeds into the same event queue as cartridge readers
        let relayReader = FrameReader(handle: relayRead)
        let relayThread = Thread { [weak self] in
            // See startCartridgeReaderThread for why we wrap each
            // iteration in an autoreleasepool — same root cause:
            // NSConcreteFileHandle.readDataOfLength returns
            // autoreleased NSConcreteData and a bare Thread {}
            // closure does not provide an outer pool to drain them.
            while true {
                let shouldBreak: Bool = autoreleasepool {
                    do {
                        guard let frame = try relayReader.read() else {
                            self?.pushEvent(.relayClosed)
                            return true
                        }
                        self?.pushEvent(.relayFrame(frame))
                        return false
                    } catch {
                        os_log(.error, log: Self.log, "[run.relayReader] read error: %{public}@ — pushing relayClosed", String(describing: error))
                        self?.pushEvent(.relayClosed)
                        return true
                    }
                }
                if shouldBreak { break }
            }
        }
        relayThread.name = "CartridgeHost.relay"
        relayThread.start()

        // Runtime-stats refresh cadence. Request counts and memory change
        // continuously; structural changes (spawn/death) already trigger a
        // RelayNotify synchronously via `rebuildCapabilities`, so this timer
        // only needs to cover the continuous signals. The relay peer's
        // watch-channel drops no-op frames when no stat actually changed.
        let statsTimer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        statsTimer.schedule(deadline: .now() + .seconds(2), repeating: .seconds(2))
        statsTimer.setEventHandler { [weak self] in
            self?.pushEvent(.statsRefresh)
        }
        statsTimer.resume()

        // Heartbeat probe timer — sends a heartbeat REQ to every
        // running cartridge at HEARTBEAT_INTERVAL. Each cartridge replies with
        // a heartbeat carrying its self-reported memory footprint
        // in `meta` (footprint_mb / rss_mb). The host's
        // .heartbeat handler stores those into
        // `cartridge.memoryFootprintMb` / `memoryRssMb`. Without
        // this timer no heartbeats ever fire, leaving the
        // self-report channel dormant — which was why the cartridge
        // detail view's resident/CPU columns stayed at zero even
        // after the autoreleasepool fix.
        //
        let heartbeatTimer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        let heartbeatInterval = DispatchTimeInterval.seconds(Int(HEARTBEAT_INTERVAL))
        heartbeatTimer.schedule(
            deadline: .now() + heartbeatInterval,
            repeating: heartbeatInterval
        )
        heartbeatTimer.setEventHandler { [weak self] in
            self?.pushEvent(.heartbeatTick)
        }
        heartbeatTimer.resume()

        // On exit (clean or via thrown error), match the Rust
        // reference (capdag/src/bifaci/host_runtime.rs:989
        // `self.kill_all_cartridges().await`): kill every managed
        // cartridge so processes don't outlive the relay session,
        // and drop the per-session outboundWriter so any late frame
        // pushed by an in-flight cartridge reader thread fails fast
        // (visible at sendToRelay's nil-writer log) instead of being
        // silently buffered against a stale FD.
        defer {
            statsTimer.cancel()
            heartbeatTimer.cancel()
            killAllCartridgesOnRunExit()
            // Close the per-session outbound writer atomically with
            // dropping the reference. This transitions the writer to
            // its closed state so any late frame pushed by an
            // in-flight cartridge reader thread fails fast with
            // `FrameError.ioError("writer closed")` instead of being
            // silently buffered (or worse, written into the recycled
            // FD of a different relay session).
            outboundLock.lock()
            outboundWriter?.close()
            outboundWriter = nil
            outboundLock.unlock()
        }

        // Main loop: wait for events from any source (relay or cartridges).
        //
        // Per-iteration `autoreleasepool` is essential here: this loop
        // runs on a bare `Thread { }` started from
        // `CartridgeDaemonImplementation.handleEngineConnection`,
        // and the dispatch into handleRelayFrame / handleCartridgeFrame
        // / sendToRelay touches Foundation calls (FileHandle writes,
        // CBOR encode allocations) that emit autoreleased objects.
        // Without an inner pool those would pile up for the lifetime
        // of the relay session and produce the same multi-GB heap
        // growth we saw in the cartridge stdout reader. Same fix
        // class as the reader threads.
        while true {
            eventSemaphore.wait()

            eventLock.lock()
            guard !eventQueue.isEmpty else {
                eventLock.unlock()
                continue
            }
            let event = eventQueue.removeFirst()
            eventLock.unlock()

            let shouldExit: Bool = autoreleasepool {
                switch event {
                case .relayFrame(let frame):
                    handleRelayFrame(frame)
                    return false
                case .relayClosed:
                    // Clean shutdown
                    stateLock.lock()
                    closed = true
                    stateLock.unlock()
                    return true
                case .frame(let cartridgeIdx, let generation, let frame):
                    stateLock.lock()
                    let isCurrent = cartridges.indices.contains(cartridgeIdx)
                        && cartridges[cartridgeIdx].generation == generation
                    stateLock.unlock()
                    if isCurrent {
                        handleCartridgeFrame(cartridgeIdx: cartridgeIdx, frame: frame)
                    }
                    return false
                case .death(let cartridgeIdx, let generation, let stream):
                    handleCartridgeDeath(cartridgeIdx: cartridgeIdx, generation: generation, stream: stream)
                    return false
                case .startEnded(let cartridgeIdx, let failure):
                    finishStart(cartridgeIdx: cartridgeIdx, failure: failure)
                    return false
                case .statsRefresh:
                    // Re-emit RelayNotify only when at least one cartridge is
                    // running, so an idle host doesn't burn bandwidth. Runtime
                    // stats for non-running cartridges change only at
                    // spawn/death boundaries which already trigger a rebuild.
                    stateLock.lock()
                    // Retired-but-draining cartridges are reaped here: the
                    // tick is the host's regular opportunity to notice that
                    // the last in-flight request of a retired install has
                    // terminated.
                    reapDrainedCartridgesLocked()
                    let anyRunning = cartridges.contains { $0.running }
                    stateLock.unlock()
                    if anyRunning {
                        stateLock.lock()
                        rebuildCapabilities()
                        stateLock.unlock()
                    }
                    return false
                case .heartbeatTick:
                    handleHeartbeatTick()
                    return false
                }
            }
            if shouldExit { return }
        }
    }

    /// Kill every managed cartridge on `run()` exit.
    ///
    /// Mirrors the Rust reference's `kill_all_cartridges` invoked at
    /// the end of `run()`. Distinct from `close()` (which sets the
    /// host's `closed` flag and pushes a `relayClosed` event to wake
    /// the loop) — by the time we get here the loop has already
    /// returned, so we only need to terminate the child processes
    /// and tear down their I/O. Idempotent.
    private func killAllCartridgesOnRunExit() {
        var deathNotifications: [(idx: Int, pid: pid_t?, name: String)] = []
        stateLock.lock()
        for (idx, cartridge) in cartridges.enumerated() {
            // One being started is stopped with it.
            _ = cartridge.giveUpStart()
            // Close the writer first — that closes the stdin handle
            // and atomically transitions the writer to the closed
            // state, so any racing `writeFrame()` returns
            // `FrameError.ioError("writer closed")` cleanly instead
            // of writing into a recycled fd.
            cartridge.writerLock.lock()
            cartridge.writer?.close()
            cartridge.writer = nil
            cartridge.writerLock.unlock()

            if let stderr = cartridge.stderrHandle {
                try? stderr.close()
                cartridge.stderrHandle = nil
            }
            let wasRunning = cartridge.running
            let pidAtDeath = cartridge.pid
            let name = (cartridge.path as NSString).lastPathComponent
            cartridge.shutdownReason = .appExit
            cartridge.killProcess()
            cartridge.running = false
            if wasRunning {
                deathNotifications.append((idx: idx, pid: pidAtDeath, name: name))
            }
        }
        stateLock.unlock()

        if let obs = observer {
            for note in deathNotifications {
                obs.cartridgeDied(cartridgeIndex: note.idx, pid: note.pid, name: note.name)
            }
        }
    }

    // MARK: - Relay Frame Handling (Engine -> Cartridge)

    /// Handle a frame received from the relay (engine side).
    ///
    /// All relay frames MUST have XID (assigned by RelaySwitch).
    /// Delivers incoming REQs to the cartridge each names (`targetCartridgeMeta`),
    /// continuation frames by (XID, RID).
    /// NEVER cleans up incomingRxids on terminal frames — intentionally leaked until cartridge death.
    private func handleRelayFrame(_ frame: Frame) {
        if frame.frameType != .log {
            os_log(.debug, log: Self.log, "[handleRelayFrame] %{public}@ id=%{public}@ xid=%{public}@", String(describing: frame.frameType), String(describing: frame.id), String(describing: frame.routingId))
        }
        switch frame.frameType {
        case .req:
            // REQ from relay MUST have XID
            guard let xid = frame.routingId else {
                sendToRelay(Frame.err(id: frame.id, code: "PROTOCOL_ERROR", attributionClass: .internal, message: "REQ from relay missing XID"))
                return
            }

            guard let capUrn = frame.cap else {
                var err = Frame.err(id: frame.id, code: "INVALID_REQUEST", attributionClass: .internal, message: "REQ missing cap URN")
                err.routingId = xid
                sendToRelay(err)
                return
            }

            // Nothing is routed before the host has a policy to give the
            // cartridge first (12.2 §Policy). The switch sends one before
            // anything else, so this is a peer that skipped it.
            stateLock.lock()
            let hasPolicy = policy != nil
            stateLock.unlock()
            guard hasPolicy else {
                var err = Frame.err(
                    id: frame.id, code: "PROTOCOL_VIOLATION", attributionClass: .internal,
                    message: "request for '\(capUrn)' reached a host that has not been given a policy; the switch sends Policy before it routes anything"
                )
                err.routingId = xid
                sendToRelay(err)
                return
            }

            // The switch names the cartridge every call is addressed to, by
            // its full identity, the identity probe included; the host
            // delivers the call there and chooses nothing of its own. A REQ
            // naming none, or naming one in words that are not an address,
            // did not come from a switch: it is refused and routed nowhere.
            // The cartridge is delivered the REQ without the name.
            var delivered = frame
            let target: CartridgeAddress
            do {
                guard let named = try takeTargetCartridge(&delivered) else {
                    throw CartridgeAddressError.invalid("names no cartridge ('\(targetCartridgeMeta)')")
                }
                target = named
            } catch {
                var err = Frame.err(
                    id: frame.id, code: "PROTOCOL_VIOLATION", attributionClass: .internal,
                    message: "request for '\(capUrn)' \(error.localizedDescription): the switch addresses every call to its cartridge"
                )
                err.routingId = xid
                sendToRelay(err)
                return
            }

            // What a call naming a cartridge that cannot serve it is told
            // (`namedRefusal`). Two artifacts of one identity are both
            // refused (`duplicate`), so a name matches one cartridge at most.
            stateLock.lock()
            guard let cartridgeIdx = cartridges.firstIndex(where: { cartridge in
                !cartridge.isRemoved && cartridge.installedCartridgeRecord().map { target.names($0) } == true
            }) else {
                stateLock.unlock()
                var err = Frame.err(id: frame.id, code: "CARTRIDGE_NOT_FOUND", attributionClass: .environment,
                                   message: "Cartridge '\(target)' not found on this host")
                err.routingId = xid
                sendToRelay(err)
                return
            }
            if let refusal = cartridges[cartridgeIdx].namedRefusal(target) {
                stateLock.unlock()
                var err = Frame.err(id: frame.id, code: refusal.code, attributionClass: .environment, message: refusal.message)
                err.routingId = xid
                sendToRelay(err)
                return
            }
            // Start it if it is not running. It is started beside this loop, and
            // given this request and what follows once it is ready; a start that
            // fails answers them (`finishStart`).
            let begins = !cartridges[cartridgeIdx].running && cartridges[cartridgeIdx].starting == nil
            if begins { cartridges[cartridgeIdx].starting = [] }
            stateLock.unlock()
            if begins { beginStart(cartridgeIdx: cartridgeIdx) }

            // Record in INCOMING_RXIDS: (XID, RID) → cartridge_idx
            let key = RxidKey(xid: xid, rid: frame.id)
            stateLock.lock()
            incomingRxids[key] = cartridgeIdx
            touchIncomingRxidLocked(key)
            gcRoutingTablesIfNeededLocked()
            let cartridge = cartridges[cartridgeIdx]
            stateLock.unlock()

            os_log(.debug, log: Self.log, "[handleRelayFrame] REQ dispatched to cartridge %d cap=%{public}@ xid=%{public}@ rid=%{public}@", cartridgeIdx, String(describing: frame.cap), String(describing: xid), String(describing: frame.id))
            if !deliver(delivered, to: cartridge) {
                // Cartridge is dead — send ERR with XID and clean up
                let deathMsg = cartridge.lastDeathMessage ?? "Cartridge exited while processing request"
                var err = Frame.err(id: frame.id, code: "CARTRIDGE_DIED", attributionClass: .environment, message: deathMsg)
                err.routingId = xid
                sendToRelay(err)
                stateLock.lock()
                incomingRxids.removeValue(forKey: key)
                incomingRxidsTouched.removeValue(forKey: key)
                // The synthesized ERR terminated this request; stragglers for
                // it are benign stragglers, not routing anomalies.
                noteReleasedRidLocked(frame.id)
                stateLock.unlock()
            }

        case .streamStart, .chunk, .streamEnd, .end, .err, .credit:
            // PATH C: Continuation frame from relay. Credit rides the same
            // route as data continuations: it targets whichever cartridge is
            // sending the credited stream — the handler cartridge for a normal
            // request (via incomingRxids) or the requester cartridge for a
            // peer call's argument streams (via outgoingRids). (L11)
            // Continuation from relay MUST have XID
            guard let xid = frame.routingId else {
                fputs("[CartridgeHost] Protocol error: continuation from relay missing XID\n", stderr)
                return
            }

            // Route by checking BOTH maps. For self-loop peer requests (where
            // source and destination are behind the same relay connection), the
            // same (XID, RID) appears in BOTH incomingRxids and outgoingRids:
            //   incomingRxids[(XID, RID)] = handler cartridge (receives request body)
            //   outgoingRids[RID] = requester cartridge (receives peer response)
            let key = RxidKey(xid: xid, rid: frame.id)

            // Route selection:
            // - CREDIT routes by its mandatory direction (L11): a
            //   `response` grant credits the HANDLER's output → incoming
            //   side; a `request` grant credits the REQUESTER's argument
            //   streams → outgoing side. The (xid, rid) key alone cannot
            //   distinguish these for self-loop peer calls.
            // - Data/terminal frames prefer the incoming side while the
            //   request body is still flowing; after body END they are
            //   self-loop peer responses and fall through to outgoing.
            stateLock.lock()
            let preferIncoming: Bool
            if frame.frameType == .credit {
                switch frame.creditDirection {
                case .response:
                    preferIncoming = true
                case .request:
                    preferIncoming = false
                case nil:
                    stateLock.unlock()
                    let total = drops.record(.noRoute, frame.frameType)
                    fputs("[CartridgeHost] dropped CREDIT without direction — credit_dir is required (no_route, total=\(total)) rid=\(frame.id)\n", stderr)
                    return
                }
            } else {
                preferIncoming = !incomingBodyDone.contains(key)
            }

            var routedViaIncoming = false
            var cartridgeIdx: Int? = nil
            if preferIncoming, let idx = incomingRxids[key] {
                // Hit on incoming side — keep this entry "fresh" so
                // the GC doesn't evict it while continuations are
                // still arriving.
                touchIncomingRxidLocked(key)
                cartridgeIdx = idx
                routedViaIncoming = true
            } else if let idx = outgoingRids[frame.id] {
                touchOutgoingRidLocked(frame.id)
                cartridgeIdx = idx
            } else if let idx = incomingRxids[key] {
                // Fallback: no outgoing entry, so this cannot be a
                // self-loop peer response — route to the handler even
                // post-body-END (defensive; normal requests only ever
                // see Credit here, handled above).
                touchIncomingRxidLocked(key)
                cartridgeIdx = idx
                routedViaIncoming = true
            }
            guard let resolvedIdx = cartridgeIdx else {
                // Discriminate the teardown race from real routing loss: a
                // RID released by an observed terminal is a BENIGN
                // post-terminal straggler (the ordinary END/Credit race —
                // nothing went wrong, counted separately from drops); a RID
                // this host never routed is a genuine anomaly (`no_route`
                // drop). Never a protocol error and never a silent loss
                // (L6/L8) — and never conflated.
                let recentlyReleased = recentlyReleasedRidLocked(frame.id)
                stateLock.unlock()
                switch Disposition.of(live: false, endedLately: recentlyReleased) {
                case .straggler:
                    let total = stragglers.record(frame.frameType)
                    fputs("[CartridgeHost] benign post-terminal straggler — frame crossed its request's terminal in flight (expected teardown race). type=\(frame.frameType.asString) rid=\(frame.id) straggler_total=\(total)\n", stderr)
                case .noRoute:
                    let total = drops.record(.noRoute, frame.frameType)
                    fputs("[CartridgeHost] dropped continuation frame — no routing entry (no_route, total=\(total)) type=\(frame.frameType.asString) rid=\(frame.id)\n", stderr)
                case .route:
                    fatalError("BUG: a frame with no routing entry cannot be routed")
                }
                return
            }
            let cartridge = cartridges[resolvedIdx]
            stateLock.unlock()

            let isTerminal = frame.frameType.isTerminal

            // If the cartridge is dead, send ERR to engine with XID and clean up
            if !deliver(frame, to: cartridge) {
                let flowKey = FlowKey(rid: frame.id, xid: xid)
                stateLock.lock()
                let nextSeq = (outgoingMaxSeq.removeValue(forKey: flowKey) ?? 0) + 1
                outgoingMaxSeqTouched.removeValue(forKey: flowKey)
                outgoingRids.removeValue(forKey: frame.id)
                outgoingRidsTouched.removeValue(forKey: frame.id)
                incomingRxids.removeValue(forKey: key)
                incomingRxidsTouched.removeValue(forKey: key)
                incomingBodyDone.remove(key)
                incomingResponseDone.remove(key)
                // The synthesized ERR below terminates this request.
                noteReleasedRidLocked(frame.id)
                stateLock.unlock()
                let deathMsg = cartridge.lastDeathMessage ?? "Cartridge exited while processing request"
                var err = Frame.err(id: frame.id, code: "CARTRIDGE_DIED", attributionClass: .environment, message: deathMsg)
                err.routingId = xid
                err.seq = nextSeq
                sendToRelay(err)
                return
            }

            // Terminal bookkeeping.
            // - Via incomingRxids: the REQUEST BODY completed. The entry
            //   STAYS — the handler's response is still flowing and its
            //   output CREDIT grants route through it. It is removed
            //   when the handler's response terminal passes outbound
            //   (handleCartridgeFrame) or on cartridge death.
            // - Via outgoingRids: a peer RESPONSE completed — clean up.
            if isTerminal {
                stateLock.lock()
                if routedViaIncoming {
                    if incomingResponseDone.remove(key) != nil {
                        // Response already terminated (response-first
                        // race): the request is fully over — release.
                        incomingRxids.removeValue(forKey: key)
                        incomingRxidsTouched.removeValue(forKey: key)
                        noteReleasedRidLocked(frame.id)
                    } else {
                        incomingBodyDone.insert(key)
                    }
                } else {
                    // Peer response completed — clean up outgoingRids
                    outgoingRids.removeValue(forKey: frame.id)
                    outgoingRidsTouched.removeValue(forKey: frame.id)
                    noteReleasedRidLocked(frame.id)
                }
                stateLock.unlock()
            }

        case .log:
            // LOG frames from peer responses — route back to the cartridge that
            // made the peer request. Identified by outgoingRids[RID].
            stateLock.lock()
            let cartridgeIdx = outgoingRids[frame.id]
            if cartridgeIdx != nil {
                touchOutgoingRidLocked(frame.id)
            }
            stateLock.unlock()

            if let idx = cartridgeIdx {
                let cartridge = cartridges[idx]
                _ = deliver(frame, to: cartridge)
            } else {
                // A LOG that crossed its peer request's terminal is a benign
                // straggler (never a drop); one for a RID never routed here
                // is a genuine no_route drop — counted, never silent (L8).
                stateLock.lock()
                let recentlyReleased = recentlyReleasedRidLocked(frame.id)
                stateLock.unlock()
                switch Disposition.of(live: false, endedLately: recentlyReleased) {
                case .straggler:
                    let total = stragglers.record(frame.frameType)
                    fputs("[CartridgeHost] benign post-terminal straggler LOG — crossed its peer request's terminal (expected teardown race). rid=\(frame.id) straggler_total=\(total)\n", stderr)
                case .noRoute:
                    let total = drops.record(.noRoute, frame.frameType)
                    fputs("[CartridgeHost] dropped LOG with no routing entry (no_route, total=\(total)) rid=\(frame.id)\n", stderr)
                case .route:
                    fatalError("BUG: a frame with no routing entry cannot be routed")
                }
            }

        case .hello, .heartbeat:
            // These should never arrive from the engine through the relay
            fputs("[CartridgeHost] Protocol error: \(frame.frameType) from relay\n", stderr)

        case .closeStream:
            // CloseStream from relay — the tap-off (15.2 §Runs Stop). Forwarded
            // to the cartridge handling the request so it can close the
            // request's live feed(s); never cascaded (the tap is on the
            // feed-bearing request alone — its peers drain naturally), never a
            // kill, and no routing state changes: the request ends on its own,
            // later, with END.
            guard let xid = frame.routingId else {
                fputs("[CartridgeHost] CloseStream frame missing XID — ignoring\n", stderr)
                return
            }
            let key = RxidKey(xid: xid, rid: frame.id)
            stateLock.lock()
            guard let cartridgeIdx = incomingRxids[key] else {
                stateLock.unlock()
                fputs("[CartridgeHost] CloseStream for a request this host is not serving (\(xid), \(frame.id)) — ignoring\n", stderr)
                return
            }
            touchIncomingRxidLocked(key)
            let cartridge = cartridges[cartridgeIdx]
            stateLock.unlock()
            _ = deliver(frame, to: cartridge)

        case .cancel:
            // Cancel from relay — route to the cartridge handling this request.
            guard let xid = frame.routingId else {
                fputs("[CartridgeHost] Cancel frame missing XID — ignoring\n", stderr)
                return
            }
            let rid = frame.id
            let key = RxidKey(xid: xid, rid: rid)
            // The attribution rides in meta like an ERR's; an unattributed
            // Cancel is still a cancel.
            guard let reason = frame.cancelReason() else {
                preconditionFailure("a Cancel frame always yields a reason")
            }
            let forceKill = reason.forceKill

            stateLock.lock()
            guard let cartridgeIdx = incomingRxids[key] else {
                stateLock.unlock()
                fputs("[CartridgeHost] Cancel for unknown request (\(xid), \(rid)) — ignoring\n", stderr)
                return
            }
            // Touch on cancel-route too — the cancel itself is
            // routing activity for this entry, and the cooperative
            // cancel below may cause more frames to flow on this
            // (XID, RID) before the cartridge actually exits.
            touchIncomingRxidLocked(key)

            if forceKill {
                // Force kill: set shutdown reason and kill the process
                fputs("[CartridgeHost] Cancel force_kill=true for cartridge \(cartridgeIdx) rid=\(rid)\n", stderr)
                cartridges[cartridgeIdx].shutdownReason = .cancelled(reason)
                let pid = cartridges[cartridgeIdx].pid
                stateLock.unlock()
                if let pid = pid {
                    kill(pid, SIGKILL)
                }
            } else {
                // Cooperative cancel: forward Cancel frame to the cartridge
                fputs("[CartridgeHost] Cancel cooperative for cartridge \(cartridgeIdx) rid=\(rid)\n", stderr)
                let cartridge = cartridges[cartridgeIdx]
                stateLock.unlock()
                _ = deliver(frame, to: cartridge)

                // Also cascade: send Cancel to relay for each peer call spawned
                // by this request, under the same reason.
                stateLock.lock()
                if let peerRids = incomingToPeerRids[key] {
                    touchIncomingToPeerRidsLocked(key)
                    stateLock.unlock()
                    var peerReason = reason
                    peerReason.forceKill = false
                    for peerRid in peerRids {
                        fputs("[CartridgeHost] Cascading Cancel (\(reason.terminalCode)) to peer call rid=\(peerRid)\n", stderr)
                        let cancel = Frame.cancel(targetRid: peerRid, reason: peerReason)
                        sendToRelay(cancel)
                    }
                } else {
                    stateLock.unlock()
                }
            }

        case .relayNotify, .relayState:
            // Relay frames should be intercepted by the relay layer, never reach here
            fputs("[CartridgeHost] Protocol error: relay frame \(frame.frameType) reached host\n", stderr)

        case .policy:
            // The switch's policy: keep it and pass it to every connected
            // cartridge; one connected later is given it then.
            do {
                guard let newPolicy = try frame.hostPolicy() else {
                    fatalError("BUG: a Policy frame always answers hostPolicy()")
                }
                setPolicy(newPolicy)
            } catch {
                fputs("[CartridgeHost] Protocol error: \(error)\n", stderr)
            }
        }
    }

    /// Give this host its policy (12.2 §Policy) and pass it to every cartridge
    /// it has connected. A host behind a relay is given it by the switch's
    /// Policy frames instead; this is for the builder of a host that is told
    /// directly, before or instead of a relay.
    public func setPolicy(_ newPolicy: HostPolicy) {
        stateLock.lock()
        defer { stateLock.unlock() }
        policy = newPolicy
        for idx in cartridges.indices {
            givePolicyLocked(idx)
        }
    }

    /// Send the current policy to one connected cartridge. Nothing to send
    /// before the host has one; a cartridge with no writer is given it when it
    /// connects. Caller holds `stateLock`.
    private func givePolicyLocked(_ idx: Int) {
        guard let policy else { return }
        cartridges[idx].writeFrame(Frame.policy(policy))
    }

    // MARK: - Cartridge Frame Handling (Cartridge -> Engine)

    /// Handle a frame received from a cartridge.
    ///
    /// REQ frames register in outgoingRids (peer invoke tracking).
    /// All frames track max-seen seq per FlowKey for host-generated ERR frames.
    /// All other frames are forwarded to relay as-is — no routing decisions needed
    /// (there's only one relay destination).
    private func handleCartridgeFrame(cartridgeIdx: Int, frame: Frame) {
        if frame.frameType != .log {
            os_log(.debug, log: Self.log, "[handleCartridgeFrame] cartridge=%d %{public}@ id=%{public}@ xid=%{public}@", cartridgeIdx, String(describing: frame.frameType), String(describing: frame.id), String(describing: frame.routingId))
        }
        switch frame.frameType {
        case .hello:
            // HELLO should be consumed during handshake, never during run
            fputs("[CartridgeHost] Protocol error: HELLO from cartridge \(cartridgeIdx) during run\n", stderr)

        case .heartbeat:
            // Handle heartbeat locally, never forward
            stateLock.lock()
            let cartridge = cartridges[cartridgeIdx]
            let wasOurs = cartridge.pendingHeartbeats.removeValue(forKey: frame.id) != nil

            if wasOurs {
                // Response to our health probe — cartridge is alive.
                // The pool-state map is MANDATORY on every heartbeat reply
                // (see Pools.swift): a missing or malformed map is a
                // protocol violation, never a default.
                guard let meta = frame.meta,
                      let poolBytes = frame.poolStateBytes,
                      let replyPools = try? decodePoolStates(poolBytes) else {
                    cartridge.lastDeathMessage = "Protocol violation: heartbeat reply missing or malformed concurrency-pool state map"
                    let generation = cartridge.generation
                    stateLock.unlock()
                    cartridge.killProcess()
                    handleCartridgeDeath(
                        cartridgeIdx: cartridgeIdx,
                        generation: generation,
                        stream: .malformed("heartbeat reply missing or malformed concurrency-pool state map")
                    )
                    return
                }
                if case .unsignedInt(let v) = meta["footprint_mb"] {
                    cartridge.memoryFootprintMb = v
                }
                if case .unsignedInt(let v) = meta["rss_mb"] {
                    cartridge.memoryRssMb = v
                }
                // Cumulative protocol drop counter (L8). The reading
                // is the cartridge's running total — stored as-is,
                // never merged or maxed.
                if case .unsignedInt(let v) = meta["drops_total"] {
                    cartridge.protocolDropsTotal = v
                }
                cartridge.poolStates = replyPools
                // Stamp the round-trip completion timestamp so runtime-stats
                // snapshots can surface heartbeat age to the UI.
                cartridge.lastHeartbeatUnixSeconds = Int64(Date().timeIntervalSince1970)
            }
            stateLock.unlock()

            if !wasOurs {
                // Cartridge-initiated heartbeat — respond
                cartridge.writeFrame(Frame.heartbeat(id: frame.id))
            }

        case .relayNotify, .relayState, .policy:
            // Cartridges must never send relay frames or a policy
            fputs("[CartridgeHost] Protocol error: relay frame \(frame.frameType) from cartridge \(cartridgeIdx)\n", stderr)

        case .req:
            // Cartridge peer invoke — record in OUTGOING_RIDS and track max-seen seq.
            // Cartridges MUST NOT send XID (that's a relay-level concept).
            stateLock.lock()
            outgoingRids[frame.id] = cartridgeIdx
            touchOutgoingRidLocked(frame.id)
            let flowKey = FlowKey.fromFrame(frame)
            outgoingMaxSeq[flowKey] = frame.seq
            touchOutgoingMaxSeqLocked(flowKey)

            // Track parent→child peer call mapping for cancel cascade
            if let meta = frame.meta, let parentRidCbor = meta["parent_rid"] {
                let parentRid: MessageId?
                switch parentRidCbor {
                case .byteString(let bytes) where bytes.count == 16:
                    parentRid = .uuid(Data(bytes))
                case .unsignedInt(let n):
                    parentRid = .uint(n)
                default:
                    parentRid = nil
                }
                if let parentRid = parentRid {
                    // Find the parent's incoming key
                    let parentKey = incomingRxids.first(where: { $0.key.rid == parentRid })?.key
                    if let pk = parentKey {
                        incomingToPeerRids[pk, default: []].append(frame.id)
                        touchIncomingToPeerRidsLocked(pk)
                    }
                }
            }
            // Run the GC after recording — covers all four
            // tables touched in this branch.
            gcRoutingTablesIfNeededLocked()
            stateLock.unlock()
            sendToRelay(frame)

        default:
            // Everything else: forward as-is to relay.
            // Track max-seen seq for flow, clean up on terminal.
            if frame.isFlowFrame() {
                let flowKey = FlowKey.fromFrame(frame)
                stateLock.lock()
                let isTerminal = frame.frameType.isTerminal
                if isTerminal {
                    outgoingMaxSeq.removeValue(forKey: flowKey)
                    outgoingMaxSeqTouched.removeValue(forKey: flowKey)

                    // The handler's RESPONSE terminal is the request's true
                    // end at this host: once the body has completed
                    // too, release the incoming routing entry and its
                    // body-done marker. If the response terminates BEFORE
                    // the body END arrives (response-first race), remember
                    // it so the body END releases the entry immediately.
                    if let xid = frame.routingId {
                        let key = RxidKey(xid: xid, rid: frame.id)
                        if incomingBodyDone.remove(key) != nil {
                            incomingRxids.removeValue(forKey: key)
                            incomingRxidsTouched.removeValue(forKey: key)
                            noteReleasedRidLocked(frame.id)
                        } else if incomingRxids[key] != nil {
                            incomingResponseDone.insert(key)
                        }
                    }
                } else {
                    outgoingMaxSeq[flowKey] = frame.seq
                    touchOutgoingMaxSeqLocked(flowKey)
                    gcRoutingTablesIfNeededLocked()
                }
                stateLock.unlock()
            }
            sendToRelay(frame)
        }
    }

    // MARK: - Cartridge Death Handling

    /// Evaluate previous probes and send the next heartbeat from the host run
    /// loop. Keeping this transition on the event loop prevents a timer thread
    /// from racing request dispatch or a replacement spawn.
    private func handleHeartbeatTick() {
        let now = Date()

        stateLock.lock()
        let expired: [(idx: Int, generation: UInt64)] = cartridges.enumerated().compactMap {
            idx, cartridge in
            guard cartridge.running,
                  cartridge.pendingHeartbeats.values.contains(where: {
                      now.timeIntervalSince($0) > HEARTBEAT_TIMEOUT
                  }) else {
                return nil
            }
            cartridge.shutdownReason = .heartbeatTimeout
            return (idx, cartridge.generation)
        }
        stateLock.unlock()

        for entry in expired {
            handleCartridgeDeath(cartridgeIdx: entry.idx, generation: entry.generation, stream: nil)
        }

        stateLock.lock()
        let live: [(idx: Int, generation: UInt64, cartridge: ManagedCartridge)] =
            cartridges.enumerated().compactMap { idx, cartridge in
                guard cartridge.running else { return nil }
                return (idx, cartridge.generation, cartridge)
            }
        stateLock.unlock()

        for entry in live {
            let probeId = MessageId.newUUID()
            stateLock.lock()
            let isCurrent = cartridges.indices.contains(entry.idx)
                && cartridges[entry.idx].running
                && cartridges[entry.idx].generation == entry.generation
            var probeFrame = Frame.heartbeat(id: probeId)
            if isCurrent {
                cartridges[entry.idx].pendingHeartbeats[probeId] = now
                // The heartbeat is the capacity CONFIG channel (see
                // Pools.swift): fold any queued operator `configured`
                // values into this probe.
                if !cartridges[entry.idx].pendingDesired.isEmpty {
                    probeFrame = Frame.heartbeatWithDesired(
                        id: probeId, desired: cartridges[entry.idx].pendingDesired)
                    cartridges[entry.idx].pendingDesired = [:]
                }
            }
            stateLock.unlock()
            guard isCurrent else { continue }

            if !entry.cartridge.writeFrame(probeFrame) {
                os_log(.error, log: Self.log,
                       "Failed to write heartbeat probe to cartridge %{public}d",
                       entry.idx)
                stateLock.lock()
                if cartridges[entry.idx].generation == entry.generation {
                    cartridges[entry.idx].pendingHeartbeats.removeValue(forKey: probeId)
                    cartridges[entry.idx].shutdownReason = .heartbeatTimeout
                }
                stateLock.unlock()
                handleCartridgeDeath(cartridgeIdx: entry.idx, generation: entry.generation, stream: nil)
            }
        }
    }

    /// Handle a cartridge death (reader thread detected EOF/error).
    ///
    /// Four cases based on `shutdownReason`:
    /// 1. **`nil`** (unexpected death): Genuine crash. Send ERR "CARTRIDGE_DIED"
    ///    for all pending requests, store death message.
    /// 2. **`.oomKill`**: OOM watchdog killed the cartridge while it was
    ///    actively processing. Send ERR "OOM_KILLED" for all pending requests
    ///    so callers fail fast instead of hanging.
    /// 3. **`.heartbeatTimeout`**: Unresponsive process. Send ERR
    ///    "CARTRIDGE_UNHEALTHY" and retire the full process generation.
    /// 4. **`.appExit`**: Clean shutdown. No ERR frames — the relay
    ///    connection is closing anyway.
    ///
    /// `stream` is how the cartridge's output ended, as its reader saw it, or
    /// `nil` when the host is ending a cartridge whose output is still open
    /// (a heartbeat timeout), which always has a shutdown reason.
    private func handleCartridgeDeath(cartridgeIdx: Int, generation: UInt64, stream: CartridgeStreamEnd?) {
        stateLock.lock()
        guard cartridges.indices.contains(cartridgeIdx),
              cartridges[cartridgeIdx].generation == generation else {
            stateLock.unlock()
            return
        }
        let cartridge = cartridges[cartridgeIdx]
        let alreadyTornDown =
            !cartridge.running &&
            cartridge.pid == nil &&
            cartridge.writer == nil &&
            cartridge.stderrHandle == nil
        if alreadyTornDown {
            stateLock.unlock()
            return
        }
        // Capture observer payload before any state mutation: pid is
        // about to be cleared, and the name needs to reflect the
        // process that actually died (path is stable, but cache the
        // derived `lastPathComponent` once for the callback below).
        let observerPidAtDeath = cartridge.pid
        let observerName = (cartridge.path as NSString).lastPathComponent
        cartridge.advanceGeneration()
        cartridge.running = false
        // Close the writer atomically with nil-ing the property:
        // `writeFrame()` (CartridgeHost.ManagedCartridge.writeFrame)
        // takes `writerLock` and calls into the writer, so this race
        // window must be sealed. `writer.close()` also closes the
        // underlying stdin pipe, so no separate handle close is
        // needed.
        cartridge.writerLock.lock()
        cartridge.writer?.close()
        cartridge.writer = nil
        cartridge.writerLock.unlock()
        // One completed death (any reason) counts as one restart cycle.
        // The next on-demand spawn increments it again with a fresh process.
        cartridge.restartCount &+= 1
        let reason = cartridge.shutdownReason
        cartridge.shutdownReason = nil  // Reset for potential respawn
        cartridge.pendingHeartbeats.removeAll()

        // How the process ended. One the host ended itself has been killed
        // already. One whose output ended on its own is given time to exit,
        // since a crash closes its output before it is collected; one that
        // wrote something that is not a frame is not going to exit for it,
        // and is ended now.
        var processEnd = CartridgeProcessEnd.noProcess
        if let p = cartridge.pid {
            var waitLimit: TimeInterval = 0
            if reason == nil {
                switch stream {
                case .closed?, .broken?:
                    waitLimit = CARTRIDGE_EXIT_WAIT_LIMIT
                case .malformed?, nil:
                    waitLimit = 0
                }
            }
            processEnd = awaitCartridgeExit(pid: p, limit: waitLimit)
            cartridge.pid = nil
        }
        let exitInfo: String
        switch processEnd {
        case .noProcess:
            exitInfo = ""
        case .exited(let status):
            exitInfo = describeCartridgeExit(status)
        case .killed:
            exitInfo = "killed by the host"
        case .unknown(let error):
            exitInfo = "its exit status could not be read: \(error)"
        }

        // The process is gone, so release the old stdout ownership and its
        // reader-thread reference before this slot becomes spawnable again.
        // Closing the handle also unblocks a reader that has not yet observed
        // EOF; its generation-stamped death event will be ignored.
        if let stdoutHandle = cartridge.stdoutHandle {
            try? stdoutHandle.close()
            cartridge.stdoutHandle = nil
        }
        cartridge.readerThread = nil

        // The stderr drain thread has been reading all along; its tail is
        // the death report, once it has read to the last line (at most
        // `stderrDrainGrace`). No `readToEnd` here: it would block for as
        // long as ANY holder of the pipe's write end lives (a grandchild the
        // cartridge spawned, say), under the host lock.
        let stderrContent = cartridge.stoppedStderrTail()
        if let stderrHandle = cartridge.stderrHandle {
            try? stderrHandle.close()
            cartridge.stderrHandle = nil
        }
        cartridge.stderrThread = nil

        // stdin handle is owned by `cartridge.writer` and was already
        // closed in lockstep above when we transitioned the writer to
        // the closed state.

        // Clean up routing tables regardless of death cause.
        // outgoingRids: peer requests the cartridge initiated
        var failedOutgoing: [(rid: MessageId, nextSeq: UInt64)] = []
        for (rid, idx) in outgoingRids {
            if idx == cartridgeIdx {
                let flowKey = FlowKey(rid: rid, xid: nil)
                let nextSeq = (outgoingMaxSeq.removeValue(forKey: flowKey) ?? 0) + 1
                outgoingMaxSeqTouched.removeValue(forKey: flowKey)
                failedOutgoing.append((rid: rid, nextSeq: nextSeq))
            }
        }
        for entry in failedOutgoing {
            outgoingRids.removeValue(forKey: entry.rid)
            outgoingRidsTouched.removeValue(forKey: entry.rid)
            // The death sweep synthesizes ERR terminals for these RIDs below;
            // frames for them classify as benign stragglers.
            noteReleasedRidLocked(entry.rid)
        }

        // incomingRxids: requests routed to this cartridge (intentionally leaked)
        var failedIncoming: [(key: RxidKey, xid: MessageId, rid: MessageId, nextSeq: UInt64)] = []
        for (key, idx) in incomingRxids {
            if idx == cartridgeIdx {
                let flowKey = FlowKey(rid: key.rid, xid: key.xid)
                let nextSeq = (outgoingMaxSeq.removeValue(forKey: flowKey) ?? 0) + 1
                outgoingMaxSeqTouched.removeValue(forKey: flowKey)
                failedIncoming.append((key: key, xid: key.xid, rid: key.rid, nextSeq: nextSeq))
            }
        }
        for entry in failedIncoming {
            incomingRxids.removeValue(forKey: entry.key)
            incomingRxidsTouched.removeValue(forKey: entry.key)
            incomingBodyDone.remove(entry.key)
            incomingResponseDone.remove(entry.key)
            incomingToPeerRids.removeValue(forKey: entry.key)
            incomingToPeerRidsTouched.removeValue(forKey: entry.key)
            noteReleasedRidLocked(entry.rid)
        }

        // Determine error code and message based on shutdown reason.
        // Both unexpected deaths and OOM kills send ERR frames for pending work.
        // Only appExit suppresses ERR frames (relay is closing, no callers left).
        let cartridgePath = cartridge.path

        // The class is DECLARED here at the emit source
        // (docs/failure-taxonomy.md): a crash is an Environment problem, an
        // OOM kill is a Resource problem, cancel/disable stay Internal
        // (statuses, not failure classes).
        let errInfo: (code: String, attributionClass: AttributionClass, message: String)?
        switch reason {
        case nil:
            // Unexpected death — genuine crash mid-flight
            guard let stream else {
                preconditionFailure(
                    "a cartridge the host ends itself always has a shutdown reason; "
                        + "one with none died on its own, and its reader saw how its output ended"
                )
            }
            let what = cartridgeDeathReport(cartridge: cartridgePath, stream: stream, process: processEnd)
            let msg = stderrContent.isEmpty ? what : "\(what) stderr:\n\(stderrContent)"
            errInfo = (code: "CARTRIDGE_DIED", attributionClass: .environment, message: msg)
            cartridge.lastDeathMessage = msg
        case .oomKill:
            // OOM watchdog killed the cartridge — callers must be notified
            let exitSuffix = exitInfo.isEmpty ? "" : " (\(exitInfo))"
            let msg = stderrContent.isEmpty
                ? "Cartridge \(cartridgePath) killed by OOM watchdog\(exitSuffix)."
                : "Cartridge \(cartridgePath) killed by OOM watchdog\(exitSuffix). stderr:\n\(stderrContent)"
            errInfo = (code: "OOM_KILLED", attributionClass: .resource, message: msg)
            cartridge.lastDeathMessage = msg
        case .cancelled(let reason):
            // Force-kill under a cancel — every pending request ends in the
            // cancel's OWN attribution, so a collateral or host abort never
            // reads as a user cancel.
            let msg = "Cartridge \(cartridgePath) killed by a force-kill cancel: \(reason.terminalMessage)"
            errInfo = (code: reason.terminalCode, attributionClass: reason.terminalClass, message: msg)
            cartridge.lastDeathMessage = msg
        case .heartbeatTimeout:
            let msg = "Cartridge stopped responding to heartbeats"
            errInfo = (code: "CARTRIDGE_UNHEALTHY", attributionClass: .environment, message: msg)
            cartridge.lastDeathMessage = msg
        case .disabled:
            // Operator-disabled kill — ERR "DISABLED" for all
            // pending work. Distinct from CANCELLED so operators
            // can tell "I cancelled this request" from "the
            // cartridge handling this request was disabled out
            // from under me." The XPC service triggers a fresh
            // discovery scan after the disable, so the next
            // dispatch will see no candidate for the affected
            // caps and refuse new requests at the cap-table
            // layer rather than spawning the cartridge again.
            let msg = "Cartridge \(cartridgePath) killed because the operator disabled it."
            errInfo = (code: "DISABLED", attributionClass: .internal, message: msg)
            cartridge.lastDeathMessage = msg
        case .rosterRetired:
            // Retired by a discovery sync. The deployment changed under a
            // valid request, so the class is `environment` — declared here,
            // at the emit source, per docs/failure-taxonomy.md.
            let msg = "Cartridge \(cartridgePath) retired: it is no longer in the host's desired roster."
            errInfo = (code: "CARTRIDGE_RETIRED", attributionClass: .environment, message: msg)
            cartridge.lastDeathMessage = msg
        case .appExit:
            // Clean shutdown — no ERR frames, relay is closing
            errInfo = nil
            cartridge.lastDeathMessage = nil
        }

        // The cartridge's cap groups persist past death, so it is still
        // advertised and a call addressed to it spawns it again on demand.
        rebuildCapabilities()
        stateLock.unlock()

        // Notify lifecycle observer outside the lock.
        observer?.cartridgeDied(
            cartridgeIndex: cartridgeIdx,
            pid: observerPidAtDeath,
            name: observerName
        )

        // Send ERR frames for all pending work (unexpected death and OOM kill).
        if let info = errInfo {
            // Surface the death in the host log, as the reference does
            // (`host_runtime.rs`): until now it travelled only as ERR
            // frames to pending callers and as `lastDeathMessage`, so a
            // cartridge killed for missing heartbeats, or by a signal,
            // left no line in any saved log — only the engine's bare
            // "stopped responding". `.error` so the unified log persists
            // it (`.info` is not kept by default).
            os_log(.error, log: Self.log,
                   "Cartridge %{public}@ died: [%{public}@] %{public}@",
                   observerName, info.code, info.message)
            for entry in failedOutgoing {
                var err = Frame.err(id: entry.rid, code: info.code, attributionClass: info.attributionClass, message: info.message)
                err.seq = entry.nextSeq
                sendToRelay(err)
            }
            for entry in failedIncoming {
                var err = Frame.err(id: entry.rid, code: info.code, attributionClass: info.attributionClass, message: info.message)
                err.routingId = entry.xid
                err.seq = entry.nextSeq
                sendToRelay(err)
            }
        }
    }

    // MARK: - Cartridge Reader Thread

    /// Start a background reader thread for a cartridge.
    private func startCartridgeReaderThread(
        cartridgeIdx: Int,
        generation: UInt64,
        reader: FrameReader
    ) {
        let thread = Thread { [weak self] in
            // Foundation reads (NSConcreteFileHandle.readDataOfLength)
            // return autoreleased NSConcreteData. A bare `Thread { }`
            // closure does NOT get an outer autorelease pool — the
            // autoreleased payloads accumulate forever as the loop
            // spins. With cartridges streaming MB-sized chunks this
            // turns into multi-GB heap growth that no Swift ARC
            // release path can touch (root cause confirmed via mfmon
            // diag counters: 15 KB total Frame.payload bytes flowed
            // through the queue while heap held GBs of
            // NSConcreteData).  Per-iteration pool keeps each read's
            // autoreleased objects scoped to one frame.
            while true {
                let shouldBreak: Bool = autoreleasepool {
                    do {
                        guard let frame = try reader.read() else {
                            // EOF — cartridge closed stdout
                            self?.pushEvent(.death(
                                cartridgeIdx: cartridgeIdx,
                                generation: generation,
                                stream: .closed
                            ))
                            return true
                        }
                        self?.pushEvent(.frame(
                            cartridgeIdx: cartridgeIdx,
                            generation: generation,
                            frame: frame
                        ))
                        return false
                    } catch {
                        // The stream broke, or carried something that is
                        // not a frame: the death says which.
                        self?.pushEvent(.death(
                            cartridgeIdx: cartridgeIdx,
                            generation: generation,
                            stream: CartridgeStreamEnd.fromReadError(error)
                        ))
                        return true
                    }
                }
                if shouldBreak { break }
            }
        }
        thread.name = "CartridgeHost.cartridge[\(cartridgeIdx)]"

        stateLock.lock()
        cartridges[cartridgeIdx].readerThread = thread
        stateLock.unlock()

        thread.start()
    }

    /// Drain a cartridge's stderr for its whole life, line by line, into the
    /// cartridge's bounded tail and the host log, at debug: a cartridge logs
    /// through LOG frames and writes nothing here itself, so what comes is a
    /// native library's print or a crash message. Ends at EOF (the process
    /// closed stderr — normally at death) or when the handle is closed by the
    /// death path, and then signals `stderrDrained`. Mirrors the reference
    /// host's stderr drain.
    /// What a failed start quotes of a cartridge's stderr: ". stderr:\n<tail>",
    /// or nothing when it wrote nothing.
    static func stderrSaid(_ tail: String) -> String {
        tail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : ". stderr:\n\(tail)"
    }

    /// The level this host listens at: what it starts each cartridge with, so
    /// a cartridge sends what the host would log and no more. Always one of
    /// `cartridgeLogLevelEnv`'s words.
    static var hostLogLevel: CartridgeLogLevel {
        if log.isEnabled(type: .debug) { return .debug }
        if log.isEnabled(type: .info) { return .info }
        return .warn
    }

    private func startCartridgeStderrThread(cartridgeIdx: Int, cartridge: ManagedCartridge, handle: FileHandle) {
        let name = (cartridge.path as NSString).lastPathComponent
        let drained = DispatchSemaphore(value: 0)
        cartridge.stderrDrained = drained
        let thread = Thread {
            var pending = Data()
            while true {
                let chunk: Data = autoreleasepool {
                    (try? handle.read(upToCount: 65_536)) ?? Data()
                }
                if chunk.isEmpty { break }
                pending.append(chunk)
                while let newline = pending.firstIndex(of: 0x0A) {
                    let lineData = pending.subdata(in: pending.startIndex..<newline)
                    pending.removeSubrange(pending.startIndex...newline)
                    let line = String(decoding: lineData, as: UTF8.self)
                    if !line.isEmpty {
                        cartridge.appendStderr(line)
                        os_log(.debug, log: Self.log, "[cartridge stderr] %{public}@: %{public}@", name, line)
                    }
                }
            }
            if !pending.isEmpty {
                let line = String(decoding: pending, as: UTF8.self)
                cartridge.appendStderr(line)
                os_log(.debug, log: Self.log, "[cartridge stderr] %{public}@: %{public}@", name, line)
            }
            drained.signal()
        }
        thread.name = "CartridgeHost.cartridge[\(cartridgeIdx)].stderr"
        stateLock.lock()
        cartridge.stderrThread = thread
        stateLock.unlock()
        thread.start()
    }

    // MARK: - Event Queue

    /// Push an event from a cartridge reader thread.
    private func pushEvent(_ event: CartridgeEvent) {
        eventLock.lock()
        eventQueue.append(event)
        eventLock.unlock()
        eventSemaphore.signal()
    }

    /// Drain and process all pending events (used internally).
    private func processEvents() {
        eventLock.lock()
        let events = eventQueue
        eventQueue.removeAll()
        eventLock.unlock()

        for event in events {
            switch event {
            case .frame(let cartridgeIdx, let generation, let frame):
                stateLock.lock()
                let isCurrent = cartridges.indices.contains(cartridgeIdx)
                    && cartridges[cartridgeIdx].generation == generation
                stateLock.unlock()
                if isCurrent {
                    handleCartridgeFrame(cartridgeIdx: cartridgeIdx, frame: frame)
                }
            case .death(let cartridgeIdx, let generation, let stream):
                handleCartridgeDeath(cartridgeIdx: cartridgeIdx, generation: generation, stream: stream)
            case .startEnded(let cartridgeIdx, let failure):
                finishStart(cartridgeIdx: cartridgeIdx, failure: failure)
            case .relayFrame(let frame):
                handleRelayFrame(frame)
            case .relayClosed:
                break // Handled in run() loop
            case .statsRefresh:
                // Only the run() loop does the actual RelayNotify push to
                // avoid double-work. This drain path is test-only.
                break
            case .heartbeatTick:
                handleHeartbeatTick()
            }
        }
    }

    // MARK: - Outbound Writing

    /// Write a frame to the relay (toward engine). Thread-safe.
    /// Frames arrive with seq already assigned by CartridgeRuntime — no modification needed.
    private func sendToRelay(_ frame: Frame) {
        if frame.frameType != .log {
            os_log(.debug, log: Self.log, "[sendToRelay] %{public}@ id=%{public}@ xid=%{public}@", String(describing: frame.frameType), String(describing: frame.id), String(describing: frame.routingId))
        }
        outboundLock.lock()
        defer { outboundLock.unlock() }
        guard let w = outboundWriter else {
            os_log(.error, log: Self.log, "[sendToRelay] outboundWriter is nil — frame dropped: %{public}@ id=%{public}@", String(describing: frame.frameType), String(describing: frame.id))
            return
        }
        try? w.write(frame)
    }

    // MARK: - Internal Helpers

    /// Build the `installedCartridges` list for a RelayNotify payload,
    /// injecting live runtime stats derived from the routing tables and
    /// cartridge process state. Must be called with stateLock held. One
    /// source of truth: the engine sees what the host sees, with no time
    /// skew beyond the send itself.
    private func buildInstalledCartridgeRecordsLocked() -> [InstalledCartridgeRecord] {
        var activeCounts: [Int: UInt64] = [:]
        for idx in incomingRxids.values {
            activeCounts[idx, default: 0] += 1
        }
        var peerCounts: [Int: UInt64] = [:]
        for idx in outgoingRids.values {
            peerCounts[idx, default: 0] += 1
        }

        var result: [InstalledCartridgeRecord] = []
        result.reserveCapacity(cartridges.count)
        for (idx, cartridge) in cartridges.enumerated() {
            if cartridge.isRemoved {
                continue
            }
            guard let base = cartridge.installedCartridgeRecord() else { continue }
            let pid = cartridge.pid.map { UInt32($0) }
            let stats = CartridgeRuntimeStats(
                running: cartridge.running,
                pools: cartridge.poolStates,
                pid: pid,
                activeRequestCount: activeCounts[idx, default: 0],
                peerRequestCount: peerCounts[idx, default: 0],
                memoryFootprintMb: cartridge.memoryFootprintMb,
                memoryRssMb: cartridge.memoryRssMb,
                lastHeartbeatUnixSeconds: cartridge.lastHeartbeatUnixSeconds,
                restartCount: cartridge.restartCount,
                protocolDropsTotal: cartridge.protocolDropsTotal
            )
            // A cartridge whose HELLO permanently failed (e.g. a binary of
            // another protocol version, hard-rejected by the version check) stays IN the
            // inventory with an attachment error — never silently absent.
            // It carries no capGroups, so it is never routable. Mirrors the
            // corrected Rust reference (the old "not advertised" behavior on
            // BOTH sides silently hid handshake failures from the UI).
            if cartridge.helloFailed {
                let error = base.attachmentError ?? CartridgeAttachmentError(
                    kind: .handshakeFailed,
                    message: "HELLO handshake failed (protocol version mismatch or "
                        + "malformed manifest) — rebuild the cartridge against the "
                        + "current protocol",
                    detectedAtUnixSeconds: Int64(Date().timeIntervalSince1970)
                )
                result.append(InstalledCartridgeRecord(
                    registryURL: base.registryURL,
                    id: base.id,
                    channel: base.channel,
                    version: base.version,
                    sha256: base.sha256,
                    capGroups: [],
                    attachmentError: error,
                    runtimeStats: stats,
                    lifecycle: base.lifecycle
                ))
                continue
            }
            result.append(InstalledCartridgeRecord(
                registryURL: base.registryURL,
                id: base.id,
                channel: base.channel,
                version: base.version,
                sha256: base.sha256,
                capGroups: cartridge.capGroups,
                attachmentError: base.attachmentError,
                runtimeStats: stats,
                lifecycle: base.lifecycle
            ))
        }
        return result
    }

    /// Rebuild aggregate capabilities from all known/discovered cartridges.
    /// Must hold stateLock when calling.
    /// Creates a JSON array of URN strings (not objects).
    ///
    /// Includes caps from ALL registered cartridges that haven't permanently failed HELLO.
    /// Each cartridge's `capGroups` is the single source of truth — the wire payload
    /// embeds them inside `installed_cartridges[*].cap_groups`, and the engine
    /// derives the flat cap-URN list itself.
    /// This ensures the relay always advertises all caps that CAN be handled, regardless
    /// of whether the cartridge process is currently alive (on-demand spawn handles restarts).
    ///
    /// If running in relay mode (outboundWriter is set), sends a RelayNotify frame
    /// to the relay interface with the updated capabilities.
    private func rebuildCapabilities() {
        // Collect caps contributed by healthy cartridges. CAP_IDENTITY is
        // advertised only when at least one healthy cartridge exists — the
        // mandatory CAP_IDENTITY declaration in every cartridge manifest is
        // what makes it answerable end-to-end, so an empty host must not
        // claim to answer identity. This matches the engine-side
        // `add_master` invariant: the identity probe traverses the pipeline
        // to a real cartridge; if no cartridge is available, there is no
        // pipeline to probe.
        // The wire payload now lives entirely inside
        // `installedCartridges[*].capGroups` — the engine derives the
        // flat cap-urn list with `RelayNotifyCapabilitiesPayload.capUrns()`.
        // `_capabilities` is the host's own process-local snapshot for
        // callers (e.g. `capabilities()`) that want the flat list
        // without re-decoding the wire bytes; we compute it the same way
        // the engine would.
        let installedCartridges = buildInstalledCartridgeRecordsLocked()
        // Attach the host's protocol observability snapshot (L8) — refreshed
        // with each republish so the engine can surface the state of
        // communications per host. Mirrors Rust's rebuild_capabilities.
        let payload = RelayNotifyCapabilitiesPayload(installedCartridges: installedCartridges)
            .withHostProtocolStats(protocolStatsLocked())
        let capsData: Data
        do {
            capsData = try JSONEncoder().encode(payload)
            _capabilities = capsData
        } catch {
            fatalError("BUG: failed to serialize RelayNotify capabilities payload: \(error)")
        }

        // Send RelayNotify to relay if in relay mode. Advertise the host's
        // REAL aggregate limits — the element-wise minimum over every running
        // cartridge's negotiated handshake limits. The switch overwrites the
        // master's limits on each RelayNotify, so sending defaults here would
        // clobber genuine negotiations (and misreport initial_credit
        // end-to-end). Mirrors Rust host_runtime `aggregate_limits()`.
        let limits = aggregateLimitsLocked()
        outboundLock.lock()
        if let writer = outboundWriter {
            let notify = Frame.relayNotify(manifest: capsData, limits: limits)
            try? writer.write(notify) // Ignore error if relay closed
        }
        outboundLock.unlock()
    }

    /// Element-wise minimum over the negotiated limits of every running
    /// cartridge; defaults when none are running. This is what the host is
    /// actually able to honor across its fleet. Caller MUST hold `stateLock`.
    private func aggregateLimitsLocked() -> Limits {
        var limits = Limits()
        for cartridge in cartridges where cartridge.running {
            limits.maxFrame = min(limits.maxFrame, cartridge.limits.maxFrame)
            limits.maxChunk = min(limits.maxChunk, cartridge.limits.maxChunk)
            limits.maxReorderBuffer = min(limits.maxReorderBuffer, cartridge.limits.maxReorderBuffer)
            limits.initialCredit = min(limits.initialCredit, cartridge.limits.initialCredit)
        }
        return limits
    }

    /// Reason a manifest was rejected by `extractCaps`. Mirrors Rust's
    /// `ParseCapsError` so callers can pick the matching
    /// `CartridgeAttachmentErrorKind`:
    ///   * `.invalidJson` → `.manifestInvalid`
    ///   * `.incompatible` → `.incompatible`
    enum ManifestExtractError: Error, CustomStringConvertible {
        /// Manifest blob did not parse as JSON or was missing the
        /// `cap_groups` array (top-level structural failure).
        case invalidJson(String)
        /// Manifest parsed but violated the cartridge schema (missing
        /// CAP_IDENTITY, a definition that breaks a definition rule).
        case incompatible(String)

        var description: String {
            switch self {
            case .invalidJson(let m), .incompatible(let m): return m
            }
        }

        var attachmentKind: CartridgeAttachmentErrorKind {
            switch self {
            case .invalidJson: return .manifestInvalid
            case .incompatible: return .incompatible
            }
        }
    }

    /// Extract cap URN strings from a manifest JSON blob.
    /// Throws `ManifestExtractError` so the caller can classify the failure
    /// for `recordAttachmentError`.
    static func extractCapGroups(from manifest: Data) throws -> [CapGroup] {
        let decoded: Manifest
        do {
            decoded = try advertisedManifest(manifest)
        } catch AdvertisedManifestError.unparseable(let message) {
            throw ManifestExtractError.invalidJson("Invalid CapManifest JSON: \(message)")
        } catch AdvertisedManifestError.invalidDefinition(let message) {
            // The host does not route by a definition nobody checked.
            throw ManifestExtractError.incompatible(message)
        }

        guard let identityUrn = try? CSCapUrn.fromString(CSCapIdentity) else {
            fatalError("BUG: CAP_IDENTITY constant '\(CSCapIdentity)' is invalid")
        }

        // The identity cap, by equivalence; a declared cap that is no cap
        // URN is an incompatible manifest, named.
        var hasIdentity = false
        for capDef in decoded.capGroups.flatMap({ $0.caps }) {
            let capUrn: CSCapUrn
            do {
                capUrn = try CSCapUrn.fromString(capDef.urn)
            } catch {
                throw ManifestExtractError.incompatible(
                    "Cartridge manifest cap '\(capDef.urn)' is no cap URN: \(error.localizedDescription)"
                )
            }
            if capUrn.isEquivalent(identityUrn) {
                hasIdentity = true
            }
        }

        guard hasIdentity else {
            throw ManifestExtractError.incompatible(
                "Cartridge manifest missing required CAP_IDENTITY (\(CSCapIdentity))"
            )
        }

        return decoded.capGroups
    }

    /// Verify cartridge identity by sending the identity probe and judging
    /// its echo (`identityProbeFrames`, `IdentityEcho`).
    ///
    /// This proves the transport works end-to-end and the cartridge correctly
    /// implements the identity capability (echo behavior).
    ///
    /// - Parameters:
    ///   - reader: FrameReader for cartridge stdout
    ///   - writer: FrameWriter for cartridge stdin
    /// - Throws: CartridgeHostError if verification fails
    private static func verifyCartridgeIdentity(reader: FrameReader, writer: FrameWriter) throws {
        for frame in identityProbeFrames(rid: MessageId.newUUID(), xid: .uint(0)) {
            try writer.write(frame)
        }
        var echo = IdentityEcho()
        while true {
            guard let frame = try reader.read() else {
                throw CartridgeHostError.handshakeFailed("Cartridge closed connection during identity verification")
            }
            do {
                if try echo.accept(frame) { return }
            } catch FrameError.handshakeFailed(let message) {
                throw CartridgeHostError.handshakeFailed(message)
            }
        }
    }

    // MARK: - Spawn On Demand

    /// Why a bundled cartridge's directory may not be started, or nil when it
    /// still hashes to what its build recorded.
    ///
    /// The cartridge is named as its `cartridge.json` names it; one whose
    /// `cartridge.json` no longer reads is refused for that, since nothing
    /// then says which bundled cartridge this directory is.
    static func bundledContentRefusal(cartridgeDir: String, recorded: String) -> String? {
        guard let identity = resolveLocalCartridgeRecord(cartridgeDir: cartridgeDir) else {
            return "the bundled cartridge at \(cartridgeDir) has no cartridge.json that reads, so it is not started"
        }
        do {
            try verifyBundledContent(
                name: identity.id, version: identity.version, versionDir: cartridgeDir, recorded: recorded
            )
            return nil
        } catch {
            return "\(error)"
        }
    }

    /// Give a frame of the relay's to a cartridge, or keep it for one that is
    /// being started. Returns false when the cartridge is dead. Every frame of
    /// the relay's is handled on the host's loop, so the order they came in is
    /// the order they are given in.
    private func deliver(_ frame: Frame, to cartridge: ManagedCartridge) -> Bool {
        stateLock.lock()
        if cartridge.starting != nil {
            cartridge.starting?.append(frame)
            stateLock.unlock()
            return true
        }
        stateLock.unlock()
        return cartridge.writeFrame(frame)
    }

    /// Start a cartridge beside the host's loop, on a thread of its own. Its end
    /// comes back as `.startEnded`. (matches Rust `begin_start`)
    private func beginStart(cartridgeIdx: Int) {
        Thread.detachNewThread { [self] in
            var failure: CartridgeStartFailure?
            do {
                try spawnCartridge(at: cartridgeIdx)
            } catch CartridgeHostError.cartridgeRefused(let why) {
                // A bundled cartridge the host will not start is refused by
                // name, with why.
                failure = CartridgeStartFailure(code: "CARTRIDGE_REFUSED", message: why)
            } catch {
                // Any other start that fails is told why, with the failure
                // recorded against the cartridge when there is one.
                stateLock.lock()
                let recorded = cartridges[cartridgeIdx].attachmentError?.message
                stateLock.unlock()
                let message: String
                if let recorded {
                    message = recorded
                } else if case CartridgeHostError.handshakeFailed(let said) = error {
                    message = said
                } else {
                    message = "\(error)"
                }
                failure = CartridgeStartFailure(code: "CARTRIDGE_UNAVAILABLE", message: message)
            }
            pushEvent(.startEnded(cartridgeIdx: cartridgeIdx, failure: failure))
        }
    }

    /// The start of a cartridge ended. One that is ready is given the frames
    /// kept for it, after the policy the start gave it; one that is not has each
    /// request kept for it told why. (matches Rust `finish_start`)
    private func finishStart(cartridgeIdx: Int, failure: CartridgeStartFailure?) {
        stateLock.lock()
        let cartridge = cartridges[cartridgeIdx]
        // One whose start was given up (its install was retired) has been
        // stopped, and its requests answered.
        guard let kept = cartridge.starting else {
            stateLock.unlock()
            return
        }
        cartridge.starting = nil
        cartridge.startingPid = nil
        if let failure {
            refuseKeptLocked(kept, failure)
            stateLock.unlock()
            return
        }
        stateLock.unlock()
        guard let refused = kept.firstIndex(where: { !cartridge.writeFrame($0) }) else { return }
        // It ended again already. Its death may have come before this, so what
        // was kept since is answered here; what the death answered is not asked
        // for any more.
        stateLock.lock()
        refuseKeptLocked(kept, CartridgeStartFailure(
            code: "CARTRIDGE_DIED",
            message: cartridge.lastDeathMessage ?? "Cartridge ended before it took frame \(refused) of its requests"
        ))
        stateLock.unlock()
    }

    /// Answer each request among the frames kept for a cartridge that is still
    /// waited for with why it will not be served, and forget it. Caller must
    /// hold `stateLock`.
    private func refuseKeptLocked(_ kept: [Frame], _ failure: CartridgeStartFailure) {
        for frame in kept where frame.frameType == .req {
            guard let xid = frame.routingId else { continue }
            let key = RxidKey(xid: xid, rid: frame.id)
            guard incomingRxids.removeValue(forKey: key) != nil else { continue }
            incomingRxidsTouched.removeValue(forKey: key)
            incomingBodyDone.remove(key)
            incomingResponseDone.remove(key)
            // What the switch still sends of it is a straggler.
            noteReleasedRidLocked(frame.id)
            var err = Frame.err(id: frame.id, code: failure.code, attributionClass: .environment, message: failure.message)
            err.routingId = xid
            sendToRelay(err)
        }
    }

    /// Start a registered cartridge binary: `beginStart` runs it on a thread of
    /// its own.
    ///
    /// Performs posix_spawn + HELLO handshake + starts reader thread.
    /// Does NOT hold stateLock during blocking operations (handshake).
    ///
    /// - Parameter idx: Cartridge index in the cartridges array
    /// - Throws: CartridgeHostError if spawn or handshake fails
    private func spawnCartridge(at idx: Int) throws {
        // Read cartridge info without holding lock during blocking ops
        stateLock.lock()
        let path = cartridges[idx].path
        let cartridgeDir = cartridges[idx].cartridgeDir
        let bundleSHA256 = cartridges[idx].bundleSHA256
        let alreadyRunning = cartridges[idx].running
        let alreadyFailed = cartridges[idx].helloFailed
        stateLock.unlock()

        guard !path.isEmpty else {
            throw CartridgeHostError.handshakeFailed("No binary path for cartridge \(idx)")
        }
        guard !alreadyRunning else { return }
        guard !alreadyFailed else {
            throw CartridgeHostError.handshakeFailed("Cartridge previously failed HELLO — permanently removed")
        }

        // A bundled cartridge is held to the hash its build recorded each time
        // it is started: discovery took its caps from the signed manifest and
        // read none of its bytes, so this is where a changed bundle is caught,
        // just before the bytes run. A refusal is permanent for this host.
        if let recorded = bundleSHA256 {
            if let refusal = Self.bundledContentRefusal(cartridgeDir: cartridgeDir, recorded: recorded) {
                os_log(.error, log: Self.log, "[CartridgeHost] bundled cartridge refused: %{public}@", refusal)
                stateLock.lock()
                cartridges[idx].recordAttachmentError(kind: .misplaced, message: refusal)
                rebuildCapabilities()
                stateLock.unlock()
                throw CartridgeHostError.cartridgeRefused(refusal)
            }
        }

        // In a process group of its own, told this process's id, with its
        // stdio pipes to this host (`Launch.spawn`).
        let spawned: Launch.SpawnedCartridge
        do {
            spawned = try Launch.spawn(path)
        } catch {
            let msg = "\(error)"
            stateLock.lock()
            cartridges[idx].recordAttachmentError(kind: .entryPointMissing, message: msg)
            rebuildCapabilities()
            stateLock.unlock()
            throw CartridgeHostError.handshakeFailed(msg)
        }
        let pid = spawned.pid
        let stdinHandle = spawned.stdin
        let stdoutHandle = spawned.stdout
        let stderrHandle = spawned.stderr

        // Drained from the start, so a start that fails can say what the
        // cartridge wrote on stderr, and a full pipe never blocks it.
        stateLock.lock()
        let starting = cartridges[idx]
        // From here the host stops the process when it ends or gives the start
        // up. One it gave up meanwhile is stopped here, and its greeting ends.
        if starting.starting == nil {
            kill(pid, SIGKILL)
        } else {
            starting.startingPid = pid
        }
        stateLock.unlock()
        _ = starting.takeStderrTail()
        startCartridgeStderrThread(cartridgeIdx: idx, cartridge: starting, handle: stderrHandle)

        // HELLO handshake (blocking — stateLock NOT held).
        // From this point on, `writer` owns `stdinHandle`'s lifetime.
        // All teardown paths must go through `writer.close()`, never
        // through `stdinHandle.closeFile()` directly, otherwise the
        // writer's cached fd outlives the open handle and a concurrent
        // write would target a closed/recycled descriptor.
        let reader = FrameReader(handle: stdoutHandle)
        let writer = FrameWriter(handle: stdinHandle)

        // The start — HELLO, then the identity check — has one deadline from
        // the spawn. A process that ends before it greets ends its output,
        // which ends the handshake at once.
        let startDeadline = DispatchTime.now() + CARTRIDGE_START_TIMEOUT
        let greeting = CartridgeStartStep { try performHandshakeWithManifest(reader: reader, writer: writer) }
        if greeting.done.wait(timeout: startDeadline) == .timedOut {
            kill(pid, SIGKILL)
            greeting.done.wait() // the process is stopped, so its output ends
            _ = awaitCartridgeExit(pid: pid, limit: CARTRIDGE_EXIT_WAIT_LIMIT)
            writer.close()
            stdoutHandle.closeFile()
            let stderrSaid = Self.stderrSaid(starting.stoppedStderrTail())
            stderrHandle.closeFile()

            let msg = "Cartridge '\(path)' was started but did not greet its host within \(Int(CARTRIDGE_START_TIMEOUT)) s, so it was stopped\(stderrSaid)"
            stateLock.lock()
            cartridges[idx].recordAttachmentError(kind: .handshakeFailed, message: msg)
            rebuildCapabilities()
            stateLock.unlock()

            throw CartridgeHostError.handshakeFailed(msg)
        }
        let handshakeResult: HandshakeResult
        switch greeting.outcome! {
        case .success(let result):
            handshakeResult = result
        case .failure(let error):
            // HELLO failure → permanent removal (binary is broken). A process
            // whose output ended is asked how it ended, so a cartridge that
            // died while starting is said to have.
            let ended: String
            switch awaitCartridgeExit(pid: pid, limit: CARTRIDGE_EXIT_WAIT_LIMIT) {
            case .exited(let status):
                ended = "ended while starting (\(describeCartridgeExit(status)))"
            case .unknown(let why):
                ended = "did not start, and whether it exited could not be read (\(why))"
            case .killed, .noProcess:
                ended = "did not start"
            }
            writer.close()
            stdoutHandle.closeFile()
            let stderrSaid = Self.stderrSaid(starting.stoppedStderrTail())
            stderrHandle.closeFile()

            let msg = "Cartridge '\(path)' \(ended): HELLO failed: \(error.localizedDescription)\(stderrSaid)"
            stateLock.lock()
            cartridges[idx].recordAttachmentError(kind: .handshakeFailed, message: msg)
            rebuildCapabilities()
            stateLock.unlock()

            throw CartridgeHostError.handshakeFailed(msg)
        }

        // Parse cap groups from manifest — failure here means the manifest parsed
        // as JSON but doesn't declare CAP_IDENTITY or uses an old schema.
        let capGroups: [CapGroup]
        do {
            capGroups = try Self.extractCapGroups(from: handshakeResult.manifest)
        } catch let extractErr as ManifestExtractError {
            kill(pid, SIGKILL)
            _ = waitpid(pid, nil, 0)
            writer.close()
            stdoutHandle.closeFile()
            let stderrSaid = Self.stderrSaid(starting.stoppedStderrTail())
            stderrHandle.closeFile()

            // Classify by extract-error variant — keep parity with Rust:
            // JSON-level failures are `.manifestInvalid`; schema-rejection
            // (e.g. missing CAP_IDENTITY) is `.incompatible`.
            let kind = extractErr.attachmentKind
            let label = kind == .manifestInvalid ? "manifest invalid" : "manifest incompatible"
            let msg = "Cartridge \(label) for \(path): \(extractErr)\(stderrSaid)"
            stateLock.lock()
            cartridges[idx].recordAttachmentError(kind: kind, message: msg)
            rebuildCapabilities()
            stateLock.unlock()

            throw CartridgeHostError.handshakeFailed(msg)
        }

        // Identity verification: send nonce, expect echo. Mirrors the Rust
        // host_runtime identity check and proves the protocol stack works
        // end-to-end for this cartridge. Within the start's deadline.
        let identity = CartridgeStartStep { try Self.verifyCartridgeIdentity(reader: reader, writer: writer) }
        if identity.done.wait(timeout: startDeadline) == .timedOut {
            kill(pid, SIGKILL)
            identity.done.wait() // the process is stopped, so its output ends
            _ = awaitCartridgeExit(pid: pid, limit: CARTRIDGE_EXIT_WAIT_LIMIT)
            writer.close()
            stdoutHandle.closeFile()
            let stderrSaid = Self.stderrSaid(starting.stoppedStderrTail())
            stderrHandle.closeFile()

            let msg = "Cartridge '\(path)' greeted its host but did not answer the identity check within \(Int(CARTRIDGE_START_TIMEOUT)) s of starting, so it was stopped\(stderrSaid)"
            stateLock.lock()
            cartridges[idx].recordAttachmentError(kind: .identityRejected, message: msg)
            rebuildCapabilities()
            stateLock.unlock()

            throw CartridgeHostError.handshakeFailed(msg)
        }
        if case .failure(let error) = identity.outcome! {
            kill(pid, SIGKILL)
            _ = waitpid(pid, nil, 0)
            writer.close()
            stdoutHandle.closeFile()
            let stderrSaid = Self.stderrSaid(starting.stoppedStderrTail())
            stderrHandle.closeFile()

            let msg = "Identity verification failed for \(path): \(error.localizedDescription)\(stderrSaid)"
            stateLock.lock()
            cartridges[idx].recordAttachmentError(kind: .identityRejected, message: msg)
            rebuildCapabilities()
            stateLock.unlock()

            throw CartridgeHostError.handshakeFailed(msg)
        }

        // The caps the lifecycle observer is told the cartridge serves.
        let capUrns = capGroups.flatMap { $0.caps.map { $0.urn } }

        // Update cartridge state under lock. The writer is the sole
        // owner of stdin; we don't store the handle separately.
        stateLock.lock()
        let cartridge = cartridges[idx]
        // Given up as it became ready: it is stopped, and nothing runs.
        guard cartridge.starting != nil else {
            stateLock.unlock()
            kill(pid, SIGKILL)
            _ = waitpid(pid, nil, 0)
            writer.close()
            stdoutHandle.closeFile()
            stderrHandle.closeFile()
            throw CartridgeHostError.handshakeFailed("its start was given up")
        }
        cartridge.startingPid = nil
        cartridge.pid = pid
        // A fresh process from the install directory: hash what was launched.
        cartridge.directoryHash = nil
        cartridge.stdoutHandle = stdoutHandle
        cartridge.stderrHandle = stderrHandle
        cartridge.writerLock.lock()
        cartridge.writer = writer
        cartridge.writerLock.unlock()
        cartridge.manifest = handshakeResult.manifest
        cartridge.limits = handshakeResult.limits
        cartridge.poolStates = handshakeResult.poolStates
        cartridge.capGroups = capGroups
        cartridge.advanceGeneration()
        let generation = cartridge.generation
        cartridge.running = true
        // Successful attach — clear any lingering attachment error from a
        // prior failed attempt (e.g. after a binary replacement).
        cartridge.attachmentError = nil
        // Given before the request it was spawned for is forwarded: the
        // writer is ordered, so the policy precedes it.
        givePolicyLocked(idx)

        // The started process's directory is hashed afresh, so its identity
        // is held against the others' again.
        refuseDuplicatesLocked()
        rebuildCapabilities()
        // Capture observer payload while we still hold the lock so the
        // values match the running=true state above. Fire the callback
        // outside the lock to avoid handing observer code a held lock.
        let observerPid = cartridge.pid
        let observerName = (cartridge.path as NSString).lastPathComponent
        let observerCaps = capUrns
        stateLock.unlock()

        // Start reader thread
        startCartridgeReaderThread(cartridgeIdx: idx, generation: generation, reader: reader)

        // Notify lifecycle observer (XPC reverse-callback bridge, etc.).
        // No-op when no observer is registered.
        observer?.cartridgeSpawned(
            cartridgeIndex: idx,
            pid: observerPid,
            name: observerName,
            caps: observerCaps
        )
    }

    /// Validate and deliver operator `configured` values for one
    /// cartridge's pools. The heartbeat is the config channel: values are
    /// queued on the cartridge and ride an IMMEDIATE out-of-cycle probe
    /// when the process is running; a cold cartridge keeps them queued for
    /// the next probe. Validated hard against the cartridge's last-known
    /// pool map: an unknown cartridge or pool name is refused with the
    /// offender named, and nothing is queued.
    /// (matches Rust apply_desired_capacities)
    public func applyDesiredCapacities(cartridgeId: String, desired: DesiredCapacities) throws {
        stateLock.lock()
        var foundIdx: Int? = nil
        for (idx, cartridge) in cartridges.enumerated() {
            if cartridge.isRemoved { continue }
            guard let record = cartridge.installedCartridgeRecord(),
                  record.id == cartridgeId else { continue }
            if foundIdx != nil {
                stateLock.unlock()
                throw CartridgeHostError.protocolError(
                    "cartridge id '\(cartridgeId)' is ambiguous on this host")
            }
            foundIdx = idx
        }
        guard let idx = foundIdx else {
            stateLock.unlock()
            throw CartridgeHostError.protocolError(
                "desired capacities address cartridge '\(cartridgeId)', which this host does not carry")
        }
        let cartridge = cartridges[idx]
        for pool in desired.keys where cartridge.poolStates[pool] == nil {
            stateLock.unlock()
            throw CartridgeHostError.protocolError(
                "desired capacities name pool '\(pool)', which cartridge '\(cartridgeId)' does not declare")
        }
        for (pool, configured) in desired {
            cartridge.pendingDesired[pool] = configured
        }
        // Immediate out-of-cycle probe when the process is up; a cold
        // cartridge keeps the values queued for the next probe.
        var probeFrame: Frame? = nil
        if cartridge.running {
            let probeId = MessageId.newUUID()
            probeFrame = Frame.heartbeatWithDesired(id: probeId, desired: cartridge.pendingDesired)
            cartridge.pendingDesired = [:]
            cartridge.pendingHeartbeats[probeId] = Date()
        }
        stateLock.unlock()
        if let probeFrame, !cartridge.writeFrame(probeFrame) {
            throw CartridgeHostError.sendFailed(
                "failed to write desired-capacities probe to cartridge '\(cartridgeId)'")
        }
    }

    // MARK: - Test-only Hooks

    /// Register a stub managed cartridge slot with no real
    /// process or I/O, already marked `running`. Test-only —
    /// production code brings a cartridge to running state via
    /// spawn + HELLO handshake. Exposed so the session-lifecycle
    /// test can verify that run() exit fires `cartridgeDied` for
    /// every running cartridge (the leak-class regression we
    /// guard against would drop these callbacks because
    /// cartridges would survive the session).
    ///
    /// Returns the assigned cartridge index.
    @discardableResult
    internal func attachStubCartridgeForTest() -> Int {
        let cartridge = ManagedCartridge.attached(
            manifest: Data(),
            limits: Limits(),
            capGroups: [],
            poolStates: [:]
        )
        stateLock.lock()
        let idx = cartridges.count
        cartridges.append(cartridge)
        stateLock.unlock()
        return idx
    }

    /// Test-only: seed a pending heartbeat probe id on a cartridge so a
    /// follow-up heartbeat frame delivered via
    /// `handleCartridgeFrameForTest` is treated as a response to our own
    /// probe (the branch that ingests self-reported meta). Production
    /// probes are inserted by the heartbeat timer inside run().
    internal func seedPendingHeartbeatForTest(cartridgeIdx: Int, id: MessageId) {
        stateLock.lock()
        cartridges[cartridgeIdx].pendingHeartbeats[id] = Date()
        stateLock.unlock()
    }

    /// Test-only: deliver a frame to the host's frame handler as if it
    /// had been read from the cartridge's stdout. Lets contract tests
    /// drive the heartbeat-ingest path without a live process.
    internal func handleRelayFrameForTest(_ frame: Frame) {
        handleRelayFrame(frame)
    }

    internal func handleCartridgeFrameForTest(cartridgeIdx: Int, frame: Frame) {
        handleCartridgeFrame(cartridgeIdx: cartridgeIdx, frame: frame)
    }

    /// Test-only: deliver a reader death event with its captured process
    /// generation. This invokes the production teardown transition so tests
    /// can prove that a retired reader cannot kill a replacement process.
    internal func handleCartridgeDeathForTest(
        cartridgeIdx: Int,
        generation: UInt64,
        stream: CartridgeStreamEnd
    ) {
        handleCartridgeDeath(cartridgeIdx: cartridgeIdx, generation: generation, stream: stream)
    }

    /// Test-only: give a cartridge a process the host owns, as a spawn does,
    /// so a death collects it.
    internal func setCartridgePidForTest(cartridgeIdx: Int, pid: pid_t) {
        stateLock.lock()
        cartridges[cartridgeIdx].pid = pid
        stateLock.unlock()
    }

    /// Test-only: the message a cartridge's last death was reported with.
    internal func lastDeathMessageForTest(cartridgeIdx: Int) -> String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cartridges[cartridgeIdx].lastDeathMessage
    }

    /// Test-only snapshot of the generation-safe process state.
    internal func cartridgeProcessStateForTest(
        cartridgeIdx: Int
    ) -> (generation: UInt64, running: Bool) {
        stateLock.lock()
        defer { stateLock.unlock() }
        let cartridge = cartridges[cartridgeIdx]
        return (cartridge.generation, cartridge.running)
    }

    /// Test-only view of a cartridge's retirement state: whether it is
    /// draining, whether the process is still alive, and whether it has left
    /// the inventory. Together these are the whole retire contract.
    internal func cartridgeRetirementStateForTest(
        cartridgeIdx: Int
    ) -> (isDraining: Bool, running: Bool, isRemoved: Bool) {
        stateLock.lock()
        defer { stateLock.unlock() }
        let cartridge = cartridges[cartridgeIdx]
        return (cartridge.retiringSince != nil, cartridge.running, cartridge.isRemoved)
    }

    /// Test-only: mark a registered cartridge as running so retirement has a
    /// LIVE process to decide about.
    internal func markCartridgeRunningForTest(cartridgeIdx: Int) {
        stateLock.lock()
        defer { stateLock.unlock() }
        cartridges[cartridgeIdx].running = true
    }

    /// Test-only: run the drain reaper the host's stats tick calls.
    internal func reapDrainedCartridgesForTest() {
        stateLock.lock()
        defer { stateLock.unlock() }
        reapDrainedCartridgesLocked()
    }

    /// Test-only: drop a seeded routing entry, standing in for the request
    /// terminating.
    internal func removeIncomingRxidForTest(key: RxidKey) {
        stateLock.lock()
        defer { stateLock.unlock() }
        incomingRxids.removeValue(forKey: key)
        incomingRxidsTouched.removeValue(forKey: key)
    }

    /// Test-only count of registered cartridge slots.
    internal var cartridgeCountForTest: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cartridges.count
    }

    /// Test-only snapshot of the installed-cartridge records exactly as
    /// they would ride the next RelayNotify (runtime stats injected).
    internal func installedCartridgeRecordsForTest() -> [InstalledCartridgeRecord] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return buildInstalledCartridgeRecordsLocked()
    }

    /// The address of the cartridge at `idx`, as a switch names it in a REQ,
    /// for tests that play the switch. (matches Rust `cartridge_address`)
    internal func cartridgeAddressForTest(_ idx: Int) throws -> CartridgeAddress {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let record = cartridges[idx].installedCartridgeRecord() else {
            preconditionFailure("an attached or registered cartridge has an identity")
        }
        return try CartridgeAddress.of(record)
    }

    /// Test-only inspection of the per-session outbound writer.
    /// `nil` after run() exits — used by the session-lifecycle
    /// test to assert that the writer is dropped on exit so late
    /// frames fail loud instead of silently buffering against a
    /// closed FD.
    internal var outboundWriterForTest: FrameWriter? {
        outboundLock.lock()
        defer { outboundLock.unlock() }
        return outboundWriter
    }

    /// Test-only snapshot of the four routing tables' current
    /// sizes plus the GC's monotonic counters. Used by routing-GC
    /// contract tests to assert the cap is enforced and that
    /// eviction fires when expected.
    internal struct RoutingTableSnapshotForTest: Equatable {
        let incomingRxids: Int
        let outgoingRids: Int
        let incomingToPeerRids: Int
        let outgoingMaxSeq: Int
        let gcRunsTotal: UInt64
        let gcEvictedTotal: UInt64
    }

    internal func routingTableSnapshotForTest() -> RoutingTableSnapshotForTest {
        stateLock.lock()
        defer { stateLock.unlock() }
        return RoutingTableSnapshotForTest(
            incomingRxids: incomingRxids.count,
            outgoingRids: outgoingRids.count,
            incomingToPeerRids: incomingToPeerRids.count,
            outgoingMaxSeq: outgoingMaxSeq.count,
            gcRunsTotal: routingTableGcRunsTotal,
            gcEvictedTotal: routingTableGcEvictedTotal
        )
    }

    /// Test-only direct insert into `incomingRxids` with a
    /// caller-supplied `touchedAt`. Lets the GC contract test seed
    /// a deterministic age distribution so it can verify that the
    /// oldest entries are the ones evicted (not arbitrary keys
    /// chosen by dictionary iteration order).
    internal func seedIncomingRxidForTest(
        key: RxidKey,
        cartridgeIdx: Int,
        touchedAt: UInt64
    ) {
        stateLock.lock()
        incomingRxids[key] = cartridgeIdx
        incomingRxidsTouched[key] = touchedAt
        // NB: the test seeds beyond the cap intentionally to fire
        // the GC in a follow-up call — do NOT run the GC here.
        stateLock.unlock()
    }

    /// Test-only invocation of the GC. Mirrors the production path
    /// (which fires from within stateLock-held insert sites) by
    /// taking the lock for the duration of the GC pass.
    internal func runRoutingTableGcForTest() {
        stateLock.lock()
        gcRoutingTablesIfNeededLocked()
        stateLock.unlock()
    }

    /// Expose the cap constants so tests can compute expected
    /// post-GC sizes without hardcoding magic numbers that would
    /// silently desync if the cap is later tuned.
    internal static var routingTableHardCapForTest: Int { routingTableHardCap }
    internal static var routingTableSoftWatermarkForTest: Int { routingTableSoftWatermark }
    internal static var routingTableGcEvictionFractionForTest: Double { routingTableGcEvictionFraction }

    // MARK: - Lifecycle

    /// Close the host, killing all managed cartridge processes.
    ///
    /// After close(), the run() loop will exit. Any pending requests get ERR frames.
    public func close() {
        stateLock.lock()
        guard !closed else {
            stateLock.unlock()
            return
        }
        closed = true

        // Collect death notifications under lock so the observer
        // payload reflects the state at the time of transition.
        // Fire callbacks after releasing the lock.
        var deathNotifications: [(idx: Int, pid: pid_t?, name: String)] = []

        // Kill all running cartridges. Close each cartridge's writer
        // (which closes stdin) under writerLock atomically with
        // nil-ing it, so any concurrent `writeFrame()` either
        // completes before the close or fails cleanly with
        // `FrameError.ioError("writer closed")`.
        for (idx, cartridge) in cartridges.enumerated() {
            _ = cartridge.giveUpStart()
            cartridge.writerLock.lock()
            cartridge.writer?.close()
            cartridge.writer = nil
            cartridge.writerLock.unlock()

            if let stderr = cartridge.stderrHandle {
                try? stderr.close()
                cartridge.stderrHandle = nil
            }
            let wasRunning = cartridge.running
            let pidAtDeath = cartridge.pid
            let name = (cartridge.path as NSString).lastPathComponent
            cartridge.shutdownReason = .appExit
            cartridge.killProcess()
            cartridge.running = false
            if wasRunning {
                deathNotifications.append((idx: idx, pid: pidAtDeath, name: name))
            }
        }
        stateLock.unlock()

        // Notify observer for each cartridge that was actually
        // running at the moment close() was called.
        if let obs = observer {
            for note in deathNotifications {
                obs.cartridgeDied(cartridgeIndex: note.idx, pid: note.pid, name: note.name)
            }
        }

        // Signal the event loop to wake up and exit
        pushEvent(.relayClosed)
    }

    // MARK: - Cartridge Process Monitoring

    /// Get a snapshot of all running cartridge processes.
    /// Thread-safe — can be called from any thread while `run()` is active.
    public func runningCartridges() -> [CartridgeProcessInfo] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cartridges.enumerated().compactMap { (idx, cartridge) in
            guard let pid = cartridge.pid, cartridge.running else { return nil }
            let name = (cartridge.path as NSString).lastPathComponent
            return CartridgeProcessInfo(
                cartridgeIndex: idx,
                pid: pid,
                name: name,
                running: cartridge.running,
                caps: cartridge.capGroups.flatMap { $0.caps.map { $0.urn } },
                memoryFootprintMb: cartridge.memoryFootprintMb,
                memoryRssMb: cartridge.memoryRssMb
            )
        }
    }

    /// Kill a specific cartridge process by PID for memory pressure.
    /// Sets `shutdownReason = .oomKill` so the death handler sends ERR frames
    /// with "OOM_KILLED" for all pending requests, allowing callers to fail
    /// fast instead of hanging forever.
    /// Thread-safe — can be called from any thread while `run()` is active.
    /// Returns `true` if the cartridge was found and killed.
    @discardableResult
    public func killCartridge(pid: pid_t) -> Bool {
        stateLock.lock()
        guard let cartridge = cartridges.first(where: { $0.pid == pid && $0.running }) else {
            stateLock.unlock()
            return false
        }
        cartridge.shutdownReason = .oomKill
        stateLock.unlock()
        cartridge.killProcess()
        return true
    }

    /// Kill any cartridge whose on-disk anchor (`cartridgeDir`,
    /// the version directory) matches `versionDir`. Used by the
    /// XPC service to "yank" a cartridge when the operator
    /// disables it: pending requests targeted at this cartridge
    /// fail hard with `CARTRIDGE_DIED` (the matching shutdownReason
    /// branch), giving the caller a clear failure rather than a
    /// silent hang.
    ///
    /// `cartridgeDir` is the unique identity for an installed
    /// cartridge within one host — the XPC service indexes by it
    /// throughout the discovery scan. Path comparison is
    /// byte-equal: callers MUST pass the same canonical form the
    /// host registered (typically the absolute path the
    /// `register_cartridge_dir` call used).
    ///
    /// Returns `true` if any matching cartridge was found and
    /// killed. Best-effort: a cartridge that isn't currently
    /// running (never spawned, already exited, mid-spawn) is a
    /// no-op for that entry.
    @discardableResult
    public func killCartridgesAtCartridgeDir(_ versionDir: String) -> Bool {
        stateLock.lock()
        let matching = cartridges.filter { $0.cartridgeDir == versionDir && $0.running }
        for cartridge in matching {
            // `.disabled` shutdownReason → death handler emits ERR
            // "DISABLED" for every pending request. Distinct from
            // `.cancelled` (which is "the caller cancelled their
            // request") and from `.oomKill` (watchdog event) and
            // `.appExit` (clean shutdown — no ERR frames). Gives
            // the caller an operator-recognisable reason to
            // surface in the UI / logs.
            cartridge.shutdownReason = .disabled
        }
        stateLock.unlock()
        for cartridge in matching {
            cartridge.killProcess()
        }
        return !matching.isEmpty
    }
}
