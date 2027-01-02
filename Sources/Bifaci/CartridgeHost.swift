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
import CapDAGFormal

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
/// directory is hashed here, once per call. A host builds the record once, when
/// it takes the cartridge up (`ManagedCartridge.identity`), as the reference
/// host does: hashing a gigabyte of model cartridge on every republish, on the
/// host loop, starved the loop of the death and frame events it exists for.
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
            declaredCaps: [],
            runtimeStats: nil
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
            declaredCaps: [],
            runtimeStats: nil
        )
    } catch {
        fatalError(
            "BUG: unexpected error type from computeCartridgeDirectoryHash at \(cartridgeDir): \(error)"
        )
    }

    return InstalledCartridgeRecord(
        registryURL: identity.registryURL,
        id: identity.id,
        channel: identity.channel,
        version: identity.version,
        sha256: sha256,
        capGroups: [],
        runtimeStats: nil
    )
}

/// Build the `InstalledCartridgeRecord` for an ATTACHED cartridge directly from
/// its HELLO manifest bytes (no on-disk anchor). An attached cartridge has
/// already completed HELLO + identity verification by the time this is called.
/// Returns nil if the manifest does not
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
        runtimeStats: nil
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
/// How long a cartridge its host stops is given to end before it is killed.
let CARTRIDGE_STOP_GRACE: TimeInterval = 0.5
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

    /// Let the step end once its cartridge has been stopped, which ends the
    /// output it reads, but for no longer than that takes: a process the
    /// cartridge started, and that left its group, may hold the output open.
    /// Closing this side of the pipe ends the step then.
    func waitOnceStopped() {
        _ = done.wait(timeout: .now() + CARTRIDGE_STOP_GRACE)
    }
}

/// Signal the cartridge `pid` and every process it has started. A cartridge its
/// host starts leads a process group of its own (`Launch.spawn`), and what it
/// starts is in it, unless it leaves it. One that leads none is signalled alone.
func signalCartridge(_ pid: pid_t, _ signal: Int32) {
    kill(-pid, signal)
    kill(pid, signal)
}

/// How long a killed process is given to be gone, which takes the system next to
/// nothing.
private let CARTRIDGE_KILL_WAIT_LIMIT: TimeInterval = 5

/// Wait, by asking, up to `limit` for `pid` to exit, and collect it. A process
/// still running then is killed. What it started and left behind is killed in
/// either case, or it would hold the cartridge's pipes open: that is done before
/// the process is collected, while its number is nobody else's.
func awaitCartridgeExit(pid: pid_t, limit: TimeInterval) -> CartridgeProcessEnd {
    /// Whether it exits by `deadline`; an error when it cannot be asked.
    func exits(by deadline: Date) -> Result<Bool, CartridgeWaitError> {
        while true {
            var info = siginfo_t()
            guard waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0 else {
                return .failure(CartridgeWaitError(why: "waitid failed: \(String(cString: strerror(errno)))"))
            }
            if info.si_pid == pid { return .success(true) }
            if Date() >= deadline { return .success(false) }
            Thread.sleep(forTimeInterval: CARTRIDGE_REAP_POLL)
        }
    }
    func collect() -> Int32? {
        var status: Int32 = 0
        return waitpid(pid, &status, 0) == pid ? status : nil
    }
    let exited: Bool
    switch exits(by: Date().addingTimeInterval(limit)) {
    case .success(let did): exited = did
    case .failure(let error):
        signalCartridge(pid, SIGKILL)
        return .unknown(error.why)
    }
    signalCartridge(pid, SIGKILL)
    if exited {
        return collect().map { .exited($0) } ?? .unknown("waitpid failed: \(String(cString: strerror(errno)))")
    }
    guard case .success(true) = exits(by: Date().addingTimeInterval(CARTRIDGE_KILL_WAIT_LIMIT)) else {
        // The system holds it. Whoever waits for it is told, and it is collected
        // once it is let go.
        Thread.detachNewThread { _ = collect() }
        return .unknown("it was killed, and was still there \(Int(CARTRIDGE_KILL_WAIT_LIMIT)) s later")
    }
    return collect() == nil ? .unknown("waitpid failed after the kill: \(String(cString: strerror(errno)))") : .killed
}

private struct CartridgeWaitError: Error { let why: String }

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

/// Events from reader threads, delivered to the main run() loop.
private enum CartridgeEvent {
    case frame(cartridgeIdx: Int, generation: UInt64, frame: Frame)
    case death(cartridgeIdx: Int, generation: UInt64, stream: CartridgeStreamEnd)
    case relayFrame(Frame)
    case relayClosed
    /// Periodic wakeup to republish runtime stats via RelayNotify.
    case statsRefresh
    /// Periodic wakeup to evaluate liveness and send the next probes on the
    /// host run loop, serialized with request dispatch and process teardown.
    case heartbeatTick
    /// The start of a cartridge ended, on the thread it ran on.
    case startEnded(cartridgeIdx: Int, outcome: Result<StartedCartridge, StartFailure>)
    /// The host's owner looked at what is installed: this is all of it.
    case roster(Roster)
    /// A person asks that what could not be started is tried again: the one of
    /// this identity, or nil for every one.
    case tryAgain(CartridgeAddress?)
}

/// A cartridge's process that greeted its host and passed its identity check.
private struct StartedCartridge: @unchecked Sendable {
    /// Nil only for one a test connects without a process.
    let pid: pid_t?
    let stdout: FileHandle
    let stderr: FileHandle
    let reader: FrameReader
    let writer: FrameWriter
    let handshake: HandshakeResult
    let capGroups: [CapGroup]
}

/// Why a cartridge could not be started.
private struct StartFailure: Error {
    let kind: CartridgeAttachmentErrorKind
    let message: String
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
let HEARTBEAT_INTERVAL: TimeInterval = 30.0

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
    /// The roster no longer attaches this install: it was uninstalled, replaced
    /// on disk or refused, and its calls have ended or its time to finish them
    /// is over, or its operator disabled it, which stops it at once. Those still
    /// pending get ERR frames with code "CARTRIDGE_RETIRED" and class
    /// `environment`, saying why: what is installed changed under a valid
    /// request.
    case rosterRetired
}

private class ManagedCartridge {
    /// Absolute path to the entry point binary (resolved from cartridge.json).
    /// It and the interpreter are what the record says now: the record is no
    /// part of the cartridge's hash, so the same bytes can be installed again
    /// with another. A running process is left as it was started; the next start
    /// is by these. Read and written under `stateLock`.
    var path: String
    /// The interpreter a script entry is started under, as its install recorded
    /// it (`CartridgeJson.interpreter`); nil for a program.
    var interpreter: String?
    /// Absolute path to the version directory containing cartridge.json.
    /// This is the anchor — the entry point is relative to this directory.
    let cartridgeDir: String
    /// For a bundled cartridge, the directory hash its build's signed bundle
    /// manifest records; `nil` for an installed, dev, or attached one. The
    /// directory is held to it each time the cartridge is started: a cartridge
    /// that was changed is refused there.
    let bundleSHA256: String?
    /// Who it is, its content's hash included, decided once when the host takes
    /// it up. Nil for one whose record does not read: it is announced to nobody
    /// and no call can name it.
    let identity: InstalledCartridgeRecord?
    /// Where it stands, its process, and the calls it serves: the model's.
    var hosted: HostedCartridge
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
    var running: Bool { hosted.isRunning }
    /// Monotonic process generation. Reader events carry this value so a late
    /// event from a retired process cannot affect its replacement.
    var generation: UInt64
    /// The process of a start that has not ended, so that it can be stopped.
    var startingPid: pid_t?
    /// The calls that wait for the cartridge to start, in the order they came,
    /// and every frame of theirs so far.
    var keptCalls: [RxidKey] = []
    var keptFrames: [(key: RxidKey, frame: Frame)] = []
    /// Since when a cartridge that takes no new calls finishes those it serves,
    /// for at most `retireDrainTimeout`. Mirrors the reference `retiring_since`.
    var drainingSince: Date?
    /// Whether the roster's own record says that it is refused: the cartridge
    /// is announced by that one.
    var refusedByRoster = false
    /// Its folder is gone or holds other bytes, whose cartridge has not greeted
    /// yet: it is called while its process runs, and never started.
    var replaced = false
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
        path: String, interpreter: String?, cartridgeDir: String, identity: InstalledCartridgeRecord?, capGroups: [CapGroup],
        bundleSHA256: String?, hosted: HostedCartridge
    ) {
        self.path = path
        self.interpreter = interpreter
        self.cartridgeDir = cartridgeDir
        self.bundleSHA256 = bundleSHA256
        self.identity = identity
        self.hosted = hosted
        self.manifest = Data()
        self.limits = Limits()
        self.capGroups = capGroups
        self.generation = 0
        self.pendingHeartbeats = [:]
        self.memoryFootprintMb = 0
        self.memoryRssMb = 0
        self.restartCount = 0
        self.poolStates = [:]
        self.pendingDesired = [:]
    }

    /// Advance the process identity before a spawn or teardown boundary.
    /// Generation exhaustion is not recoverable: wrapping would make stale
    /// reader events indistinguishable from events emitted by a new process.
    func advanceGeneration() {
        precondition(generation < UInt64.max, "cartridge process generation exhausted")
        generation += 1
    }

    /// Why the cartridge is refused, for as long as it is: what the roster
    /// says, or that it is a twin of another.
    var attachmentError: CartridgeAttachmentError?

    /// What its last start said when it failed, until one succeeds. It stands
    /// beside a refusal, and is said once that has gone.
    var startError: CartridgeAttachmentError?

    /// Why the cartridge is not in use; nil while it is. While it is refused
    /// that says why, and else its failed start.
    var whyNotInUse: CartridgeAttachmentError? {
        if hosted.isInUse { return nil }
        return hosted.isAttached ? startError : attachmentError
    }

    /// Whether the host left this cartridge unattached as a twin of another
    /// artifact of its identity.
    var isDuplicate: Bool {
        attachmentError?.kind == .duplicate && !refusedByRoster
    }

    /// Its caps, as URNs, each once.
    var capUrns: [String] {
        var seen = Set<String>()
        return capGroups.flatMap { $0.caps.map(\.urn) }.filter { seen.insert($0).inserted }
    }

    /// The address a call names it by, in words; nil for one with no identity.
    var addressText: String? {
        identity.map {
            cartridgeAddressText(registryURL: $0.registryURL, channel: $0.channel, id: $0.id, version: $0.version, sha256: $0.sha256)
        }
    }

    /// The record the host announces of it, with `stats`: in use with its caps,
    /// or not with why and the caps it is known to have.
    func record(_ stats: CartridgeRuntimeStats) -> InstalledCartridgeRecord? {
        guard let identity, !hosted.isRetired, !refusedByRoster else { return nil }
        guard !hosted.isInUse else {
            return InstalledCartridgeRecord(
                registryURL: identity.registryURL, id: identity.id, channel: identity.channel, version: identity.version,
                sha256: identity.sha256, capGroups: capGroups, runtimeStats: stats)
        }
        guard let whyNotInUse else {
            preconditionFailure("BUG: cartridge \(addressText ?? path) is not in use and does not say why")
        }
        return InstalledCartridgeRecord(
            registryURL: identity.registryURL, id: identity.id, channel: identity.channel, version: identity.version,
            sha256: identity.sha256, attachmentError: whyNotInUse, declaredCaps: capUrns, runtimeStats: stats)
    }

    static func attached(
        manifest: Data,
        limits: Limits,
        capGroups: [CapGroup],
        poolStates: PoolStates
    ) -> ManagedCartridge {
        let cartridge = ManagedCartridge(
            path: "", interpreter: nil, cartridgeDir: "", identity: installedCartridgeRecordFromManifest(manifest), capGroups: capGroups,
            bundleSHA256: nil, hosted: .connected())
        cartridge.manifest = manifest
        cartridge.limits = limits
        cartridge.generation = 1
        cartridge.poolStates = poolStates
        return cartridge
    }

    /// Kill the cartridge process if running. Waits for exit.
    func killProcess() {
        guard let p = pid else { return }
        signalCartridge(p, SIGTERM)
        _ = awaitCartridgeExit(pid: p, limit: CARTRIDGE_STOP_GRACE)
        pid = nil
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

    /// The calls kept for a cartridge that is starting, each by the slot it
    /// waits for.
    private var keptFor: [RxidKey: Int] = [:]

    /// What the last roster refuses or holds back: announced, and never started.
    private var refused: [InstalledCartridgeRecord] = []

    /// Whether the host has looked at what is installed.
    private var discovered: Bool

    /// The cartridges whose process is to be stopped, once the event that
    /// decided so has been handled. Guarded by `stateLock`.
    private var toStop: [(idx: Int, generation: UInt64)] = []

    /// Whether `run()`'s loop is taking events: a roster is then applied there,
    /// in order with every call and every start.
    private var loopRuns = false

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
            // A call that is no longer tracked is one its cartridge no longer
            // serves: it must not hold up the cartridge's end for ever.
            let evicted = gcRoutingTableLocked(
                tableName: "incomingRxids",
                primary: &incomingRxids,
                touched: &incomingRxidsTouched
            )
            for idx in evicted { servedLocked(idx) }
        }
        if outgoingRids.count >= Self.routingTableSoftWatermark {
            _ = gcRoutingTableLocked(
                tableName: "outgoingRids",
                primary: &outgoingRids,
                touched: &outgoingRidsTouched
            )
        }
        if incomingToPeerRids.count >= Self.routingTableSoftWatermark {
            _ = gcRoutingTableLocked(
                tableName: "incomingToPeerRids",
                primary: &incomingToPeerRids,
                touched: &incomingToPeerRidsTouched
            )
        }
        if outgoingMaxSeq.count >= Self.routingTableSoftWatermark {
            _ = gcRoutingTableLocked(
                tableName: "outgoingMaxSeq",
                primary: &outgoingMaxSeq,
                touched: &outgoingMaxSeqTouched
            )
        }
    }

    /// Generic GC pass, which gives back what it dropped: drop the oldest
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
    ) -> [V] {
        var evicted: [V] = []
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
            if let value = primary.removeValue(forKey: key) { evicted.append(value) }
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
                if let value = primary.removeValue(forKey: key) { evicted.append(value) }
                touched.removeValue(forKey: key)
            }
            routingTableGcEvictedTotal &+= UInt64(extraEvict)
            os_log(.error, log: Self.log,
                   "[routing-gc] table=%{public}@ HARD CAP secondary pass evicted=%{public}d new_size=%{public}d",
                   tableName, extraEvict, primary.count)
        }
        return evicted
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
    ///
    /// `discovered`: whether the host knows what is installed on it. One whose
    /// owner still has to look says false, and is told what was found with
    /// `syncRoster`; until then it announces that it has not looked.
    public convenience init(discovered: Bool = true) {
        self.init(discovered: discovered, startLimit: CARTRIDGE_START_TIMEOUT)
    }

    /// The time a cartridge has to start (`CARTRIDGE_START_TIMEOUT`).
    private let startLimit: TimeInterval

    internal init(discovered: Bool = true, startLimit: TimeInterval) {
        self.startLimit = startLimit
        self.discovered = discovered
        // What it has to announce is there before anything is known of it: who
        // connects it asks for that first.
        stateLock.lock()
        rebuildCapabilities()
        stateLock.unlock()
    }

    // MARK: - Cartridge Management

    /// Register a cartridge for on-demand spawning.
    ///
    /// The cartridge is NOT spawned immediately. It will be spawned on demand when
    /// a REQ arrives for one of its known caps.
    ///
    /// - Parameters:
    ///   - path: Path to the entry point binary (resolved from cartridge.json)
    ///   - interpreter: The interpreter a script entry is started under, as its
    ///     install recorded it (`CartridgeJson.interpreter`).
    ///   - cartridgeDir: Path to the version directory containing cartridge.json
    ///   - capGroups: Cap groups parsed from the cartridge's HELLO
    ///     manifest at discovery time, advertised in RelayNotify; we
    ///     don't carry a parallel flat cap list that could drift.
    ///   - bundleSHA256: For a bundled cartridge, the directory hash its
    ///     build's signed bundle manifest records (`DiscoveredCartridge.directory`'s
    ///     `sha256`); `nil` for an installed or dev one. When given it
    ///     is the cartridge's identity, the directory is not hashed here, and
    ///     the directory is held to it each time the cartridge is started.
    public func registerCartridge(
        path: String, interpreter: String? = nil, cartridgeDir: String, capGroups: [CapGroup], bundleSHA256: String?
    ) {
        let identity = buildInstalledCartridgeRecord(
            cartridgeDir: cartridgeDir, attachmentError: nil,
            hash: { try bundleSHA256 ?? computeCartridgeDirectoryHash(atPath: $0) })
        let cartridge = ManagedCartridge(
            path: path, interpreter: interpreter, cartridgeDir: cartridgeDir, identity: identity, capGroups: capGroups,
            bundleSHA256: bundleSHA256,
            hosted: HostedCartridge(attached: identity?.attachmentError == nil))
        cartridge.attachmentError = identity?.attachmentError
        stateLock.lock()
        cartridges.append(cartridge)
        refuseTwinsLocked()
        rebuildCapabilities()
        stateLock.unlock()
        stopDecided()
    }

    /// Take `event` at the cartridge at `idx`; what the host does. Stopping its
    /// process, and the time it has to finish, are seen to here. Caller holds
    /// `stateLock`.
    @discardableResult
    private func onLocked(_ idx: Int, _ event: CapDAGFormal.HostedEvent) -> CapDAGFormal.HostedAct {
        let cartridge = cartridges[idx]
        let act = cartridge.hosted.on(event)
        switch act {
        case .drain:
            if cartridge.drainingSince == nil { cartridge.drainingSince = Date() }
        case .stop:
            cartridge.drainingSince = nil
            cartridge.shutdownReason = .rosterRetired
            toStop.append((idx: idx, generation: cartridge.generation))
        case .nothing, .deliver, .start, .keep, .refuseCall, .deliverKept, .refuseKept, .stopAndRefuseKept, .endKept:
            break
        }
        return act
    }

    /// Stop every process a decision since the last time ended. Called without
    /// `stateLock`, once the event that decided it has been handled.
    private func stopDecided() {
        while true {
            stateLock.lock()
            guard !toStop.isEmpty else {
                stateLock.unlock()
                return
            }
            let next = toStop.removeFirst()
            stateLock.unlock()
            handleCartridgeDeath(cartridgeIdx: next.idx, generation: next.generation, stream: nil)
        }
    }

    /// Leave unattached every cartridge another artifact of whose full
    /// identity (registry, channel, id, version and directory SHA-256) is on
    /// this host, by the model's `twinsOf`. A call is addressed to a cartridge
    /// by its identity, so two of one identity cannot be addressed apart: each
    /// carries the attachment error `duplicate`, naming the identity and where
    /// each is. One whose twin has gone is attached again. What the roster
    /// refuses keeps its own error and is nobody's twin. Run after every change
    /// to the cartridges. Caller must hold `stateLock`.
    private func refuseTwinsLocked() {
        let held = cartridges.indices.filter { idx in
            let cartridge = cartridges[idx]
            return cartridge.identity != nil && (cartridge.hosted.isAttached || cartridge.isDuplicate) && !cartridge.hosted.isRetired
        }
        let twins = Dictionary(uniqueKeysWithValues: Bifaci.twins(held.map { cartridges[$0].addressText! }) {
            cartridgeLocationLocked(held[$0])
        }.map { (held[$0.at], $0.message) })
        for idx in held {
            let cartridge = cartridges[idx]
            guard let message = twins[idx] else {
                if cartridge.isDuplicate {
                    cartridge.attachmentError = nil
                    attachLocked(idx)
                }
                continue
            }
            if cartridge.attachmentError?.message != message {
                cartridge.attachmentError = .now(kind: .duplicate, message: message)
            }
            onLocked(idx, .refuse(atOnce: false))
        }
    }

    /// The cartridge at `idx` is attached, with the process it has: one that
    /// was finishing its calls goes on. Caller holds `stateLock`.
    private func attachLocked(_ idx: Int) {
        let cartridge = cartridges[idx]
        cartridge.drainingSince = nil
        cartridge.refusedByRoster = false
        onLocked(idx, .attach)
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

    /// Everything installed, in place of what the host was told before: what it
    /// attaches, and what it refuses or holds back, with why.
    ///
    /// Applied on the host's loop while that runs, in order with every call and
    /// with the end of every start, so a start never sees half of it. A
    /// cartridge is the same when its full identity, its content's hash
    /// included, and its directory are:
    ///
    /// - one attached again keeps the process it has, and one that was refused
    ///   may be started again. Its next start is by the entry and interpreter
    ///   its record names now;
    /// - one whose last start failed stays not in use, with what that start said:
    ///   only `tryAgain` starts it;
    /// - one whose folder no longer holds its bytes (`RegisteredDirSpec.replaced`)
    ///   keeps its process, and is not started again;
    /// - one refused takes no new call and finishes those it serves, for at
    ///   most `retireDrainTimeout`; one its operator disabled is stopped at once;
    /// - one no longer there is retired, and finishes in the same way. The same
    ///   version with other bytes is a new cartridge beside it.
    ///
    /// (matches Rust `CartridgeProcessHandle::sync_roster`)
    public func syncRoster(_ roster: Roster) {
        stateLock.lock()
        let onLoop = loopRuns
        stateLock.unlock()
        if onLoop {
            pushEvent(.roster(roster))
        } else {
            apply(roster)
        }
    }

    /// Try again what could not be started, because a person asks for it: the
    /// cartridge of the full identity `only`, or every one. Given after the
    /// roster that answers them, and taken in order with it.
    ///
    /// Each is started at once, without a call. Until that start has ended it is
    /// not in use, with what the last one said, and the calls to it are kept.
    /// Then it is in use, or refused anew. One that works, is refused, or whose
    /// folder holds other bytes is left alone.
    ///
    /// (matches Rust `CartridgeProcessHandle::try_again`)
    public func tryAgain(only: CartridgeAddress?) {
        stateLock.lock()
        let onLoop = loopRuns
        stateLock.unlock()
        if onLoop {
            pushEvent(.tryAgain(only))
        } else {
            startAgain(only)
        }
    }

    private func startAgain(_ only: CartridgeAddress?) {
        stateLock.lock()
        let toStart = cartridges.indices.filter { idx in
            let cartridge = cartridges[idx]
            guard !cartridge.replaced, only.map({ one in cartridge.identity.map { one.names($0) } == true }) ?? true else { return false }
            if case .start = onLocked(idx, .again) { return true }
            return false
        }
        stateLock.unlock()
        for idx in toStart { start(idx) }
    }

    private func apply(_ roster: Roster) {
        stateLock.lock()
        discovered = true
        refused = roster.refused.map(\.record)
        // Slots are stable for the lifetime of the host: reader and death
        // events carry the index they were given, so none is renumbered.
        var taken = Set<Int>()
        for idx in cartridges.indices where !cartridges[idx].path.isEmpty {
            let cartridge = cartridges[idx]
            if let place = roster.attached.indices.first(where: { place in
                let found = roster.attached[place]
                return !taken.contains(place) && found.versionDir == cartridge.cartridgeDir
                    && cartridge.identity.map { found.address.names($0) } == true
            }) {
                taken.insert(place)
                // One that runs has said itself what it can do.
                if !cartridge.hosted.isRunning { cartridge.capGroups = roster.attached[place].capGroups }
                cartridge.path = roster.attached[place].entryPoint
                cartridge.interpreter = roster.attached[place].interpreter
                cartridge.replaced = roster.attached[place].replaced
                cartridge.attachmentError = nil
                attachLocked(idx)
            } else if let record = roster.refused.first(where: { found in
                found.versionDir == cartridge.cartridgeDir && cartridge.identity.map { Self.sameArtifact($0, found.record) } == true
            })?.record {
                cartridge.attachmentError = record.attachmentError
                cartridge.refusedByRoster = true
                let disabled = record.attachmentError?.kind == .disabled
                onLocked(idx, .refuse(atOnce: disabled))
                // A start under way is ended for one that is to stop now; its
                // end finds the cartridge refused.
                if disabled, let pid = cartridge.startingPid { signalCartridge(pid, SIGKILL) }
            } else {
                cartridge.attachmentError = nil
                cartridge.refusedByRoster = false
                onLocked(idx, .retire)
            }
        }
        for (place, found) in roster.attached.enumerated() where !taken.contains(place) {
            let address = found.address
            let cartridge = ManagedCartridge(
                path: found.entryPoint, interpreter: found.interpreter, cartridgeDir: found.versionDir,
                identity: InstalledCartridgeRecord(
                    registryURL: address.registryURL, id: address.id, channel: address.channel.asString,
                    version: address.version, sha256: address.sha256, capGroups: [], runtimeStats: nil),
                capGroups: found.capGroups, bundleSHA256: found.bundled ? address.sha256 : nil,
                hosted: HostedCartridge(attached: true))
            cartridge.replaced = found.replaced
            cartridges.append(cartridge)
        }
        refuseTwinsLocked()
        rebuildCapabilities()
        stateLock.unlock()
        stopDecided()
    }

    private static func sameArtifact(_ a: InstalledCartridgeRecord, _ b: InstalledCartridgeRecord) -> Bool {
        a.registryURL == b.registryURL && a.channel == b.channel && a.id == b.id && a.version == b.version && a.sha256 == b.sha256
    }

    /// End the time of the cartridges that have been finishing their calls for
    /// `retireDrainTimeout`. Called on the host's periodic stats tick. Caller
    /// must hold `stateLock`. Mirrors the reference `reap_drained_cartridges`.
    private func endOverdueDrainsLocked() {
        let now = Date()
        for idx in cartridges.indices {
            guard let since = cartridges[idx].drainingSince,
                  now.timeIntervalSince(since) >= Self.retireDrainTimeout else { continue }
            cartridges[idx].drainingSince = nil
            onLocked(idx, .expired)
        }
    }

    /// The number of the next frame of `flow`, which the host ends itself in its
    /// cartridge's place: the one after the last the cartridge sent, and the first
    /// when it sent none. A relay hands a flow on in order, and holds back for good
    /// what has another number. Caller holds `stateLock`.
    private func takeNextSeqLocked(_ flow: FlowKey) -> UInt64 {
        outgoingMaxSeqTouched.removeValue(forKey: flow)
        return outgoingMaxSeq.removeValue(forKey: flow).map { $0 + 1 } ?? 0
    }

    /// The call `key` has ended at the cartridge that serves it: what was kept
    /// of it is released, and its later frames are stragglers. Caller holds
    /// `stateLock`.
    private func endCallLocked(_ key: RxidKey) {
        incomingBodyDone.remove(key)
        incomingResponseDone.remove(key)
        incomingRxidsTouched.removeValue(forKey: key)
        noteReleasedRidLocked(key.rid)
        guard let idx = incomingRxids.removeValue(forKey: key) else { return }
        servedLocked(idx)
    }

    /// The cartridge at `idx` serves one call less. Caller holds `stateLock`.
    private func servedLocked(_ idx: Int) {
        guard cartridges.indices.contains(idx), cartridges[idx].hosted.isRunning else { return }
        onLocked(idx, .ended)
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
        refuseTwinsLocked()
        // The identity check is the only request a cartridge serves before
        // its policy; it is given the policy before anything is routed.
        givePolicyLocked(idx)
        rebuildCapabilities()
        let observerPid = cartridge.pid
        let observerName = (cartridge.path as NSString).lastPathComponent
        let observerCaps = capUrns
        stateLock.unlock()
        stopDecided()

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
        loopRuns = true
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

        // Heartbeat probe timer — sends a heartbeat to every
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
        // runs on a bare `Thread { }` of whoever holds the host,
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
                case .statsRefresh:
                    // Re-emit RelayNotify only when at least one cartridge is
                    // running, so an idle host doesn't burn bandwidth. Runtime
                    // stats for non-running cartridges change only at
                    // spawn/death boundaries which already trigger a rebuild.
                    stateLock.lock()
                    // The tick is the host's regular opportunity to notice
                    // that the time of one finishing its calls is over.
                    endOverdueDrainsLocked()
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
                case .startEnded(let cartridgeIdx, let outcome):
                    handleStartEnded(cartridgeIdx, outcome)
                    return false
                case .roster(let roster):
                    apply(roster)
                    return false
                case .tryAgain(let only):
                    startAgain(only)
                    return false
                }
            }
            if shouldExit { return }
            stopDecided()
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
        loopRuns = false
        for (idx, cartridge) in cartridges.enumerated() {
            stopStartLocked(cartridge)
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
            _ = cartridge.hosted.on(.died)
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

    /// End a start under way: nobody is left to take its cartridge. Caller
    /// holds `stateLock`.
    private func stopStartLocked(_ cartridge: ManagedCartridge) {
        guard let pid = cartridge.startingPid else { return }
        signalCartridge(pid, SIGKILL)
        cartridge.startingPid = nil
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

            // Two artifacts of one identity are both refused (`duplicate`), so a
            // name is that of one attached cartridge at most; and one that is
            // gone may have the name of one that is there.
            let key = RxidKey(xid: xid, rid: frame.id)
            stateLock.lock()
            let named = cartridges.indices.filter { idx in cartridges[idx].identity.map { target.names($0) } == true }
            guard let idx = named.first(where: { cartridges[$0].hosted.isAttached })
                ?? named.first(where: { !cartridges[$0].hosted.isRetired }) ?? named.first else {
                let refusal = refused.first(where: { target.names($0) })
                    .flatMap(\.attachmentError).map(Self.refusal)
                    ?? (code: "CARTRIDGE_NOT_FOUND", message: "Cartridge '\(target)' not found on this host")
                noteReleasedRidLocked(frame.id)
                stateLock.unlock()
                refuse(key, refusal)
                return
            }
            // One whose bytes are no longer where they were is called while its
            // process runs. Nothing is started under its name from a folder that
            // holds another, so the call ends here and the cartridge stands as it
            // did.
            let cartridge = cartridges[idx]
            if cartridge.replaced, cartridge.hosted.isInUse, !cartridge.hosted.isRunning, !cartridge.hosted.isStarting {
                noteReleasedRidLocked(frame.id)
                stateLock.unlock()
                refuse(key, (
                    code: "CARTRIDGE_UNAVAILABLE",
                    message: "\(target.id) \(target.version) is being replaced by an update. Try again in a moment."))
                return
            }
            let act = onLocked(idx, .call)
            switch act {
            case .deliver:
                stateLock.unlock()
                deliver(delivered, key: key, to: idx)
            case .keep, .start:
                keepLocked(delivered, key: key, for: idx, opening: true)
                stateLock.unlock()
                if case .start = act { start(idx) }
            case .refuseCall:
                let refusal = refusalLocked(idx)
                // The call has ended here: the frames that follow it are
                // stragglers, not losses.
                noteReleasedRidLocked(frame.id)
                stateLock.unlock()
                refuse(key, refusal)
            case .nothing, .deliverKept, .refuseKept, .stopAndRefuseKept, .endKept, .stop, .drain:
                preconditionFailure("BUG: a call makes its host \(act)")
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

            // A frame of a call that waits for its cartridge to start waits
            // with it.
            stateLock.lock()
            if let idx = keptFor[key] {
                keepLocked(frame, key: key, for: idx, opening: false)
                stateLock.unlock()
                return
            }
            stateLock.unlock()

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
            if !cartridge.writeFrame(frame) {
                let flowKey = FlowKey(rid: frame.id, xid: xid)
                stateLock.lock()
                let nextSeq = takeNextSeqLocked(flowKey)
                outgoingRids.removeValue(forKey: frame.id)
                outgoingRidsTouched.removeValue(forKey: frame.id)
                // The synthesized ERR below terminates this request.
                endCallLocked(key)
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
                        endCallLocked(key)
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
                let _ = cartridge.writeFrame(frame)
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
            if let idx = keptFor[key] {
                keepLocked(frame, key: key, for: idx, opening: false)
                stateLock.unlock()
                return
            }
            guard let cartridgeIdx = incomingRxids[key] else {
                stateLock.unlock()
                fputs("[CartridgeHost] CloseStream for a request this host is not serving (\(xid), \(frame.id)) — ignoring\n", stderr)
                return
            }
            touchIncomingRxidLocked(key)
            let cartridge = cartridges[cartridgeIdx]
            stateLock.unlock()
            let _ = cartridge.writeFrame(frame)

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
            // A call that waits for its cartridge to start ends here, in the
            // cancel's words: no cartridge has seen it.
            if let idx = keptFor.removeValue(forKey: key) {
                guard case .endKept = onLocked(idx, .keptCancelled) else {
                    preconditionFailure("BUG: a call is kept for cartridge \(idx), which is not starting")
                }
                cartridges[idx].keptCalls.removeAll { $0 == key }
                cartridges[idx].keptFrames.removeAll { $0.key == key }
                noteReleasedRidLocked(rid)
                stateLock.unlock()
                var err = Frame.err(id: rid, code: reason.terminalCode, attributionClass: reason.terminalClass, message: reason.terminalMessage)
                err.routingId = xid
                sendToRelay(err)
                return
            }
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
                    signalCartridge(pid, SIGKILL)
                }
            } else {
                // Cooperative cancel: forward Cancel frame to the cartridge
                fputs("[CartridgeHost] Cancel cooperative for cartridge \(cartridgeIdx) rid=\(rid)\n", stderr)
                let cartridge = cartridges[cartridgeIdx]
                stateLock.unlock()
                let _ = cartridge.writeFrame(frame)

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

    /// Keep a frame of a call until its cartridge has started. `opening`: it is
    /// the call's REQ. Caller holds `stateLock`.
    private func keepLocked(_ frame: Frame, key: RxidKey, for idx: Int, opening: Bool) {
        if opening {
            keptFor[key] = idx
            cartridges[idx].keptCalls.append(key)
        }
        cartridges[idx].keptFrames.append((key: key, frame: frame))
    }

    /// What was kept for the cartridge at `idx`, which is nobody's any more.
    /// Caller holds `stateLock`.
    private func takeKeptLocked(_ idx: Int) -> (calls: [RxidKey], frames: [(key: RxidKey, frame: Frame)]) {
        let cartridge = cartridges[idx]
        defer {
            cartridge.keptCalls = []
            cartridge.keptFrames = []
        }
        for key in cartridge.keptCalls { keptFor.removeValue(forKey: key) }
        return (cartridge.keptCalls, cartridge.keptFrames)
    }

    /// Give a call to the running cartridge at `idx`.
    private func deliver(_ req: Frame, key: RxidKey, to idx: Int) {
        // Record in INCOMING_RXIDS: (XID, RID) → cartridge_idx
        stateLock.lock()
        incomingRxids[key] = idx
        touchIncomingRxidLocked(key)
        gcRoutingTablesIfNeededLocked()
        let cartridge = cartridges[idx]
        stateLock.unlock()

        os_log(.debug, log: Self.log, "[handleRelayFrame] REQ dispatched to cartridge %d cap=%{public}@ xid=%{public}@ rid=%{public}@", idx, String(describing: req.cap), String(describing: key.xid), String(describing: key.rid))
        if !cartridge.writeFrame(req) {
            // Cartridge is dead — send ERR with XID and clean up. Stragglers
            // for it are benign stragglers, not routing anomalies.
            refuse(key, (code: "CARTRIDGE_DIED", message: cartridge.lastDeathMessage ?? "Cartridge exited while processing request"))
            stateLock.lock()
            endCallLocked(key)
            stateLock.unlock()
        }
    }

    /// What a call to a cartridge refused for `error` is told. One that cannot
    /// be started, has not greeted yet, or whose manifest cannot be used, is `CARTRIDGE_UNAVAILABLE`;
    /// any other is `CARTRIDGE_REFUSED`. Each in the refusal's words.
    private static func refusal(_ error: CartridgeAttachmentError) -> (code: String, message: String) {
        switch error.kind {
        case .handshakeFailed, .manifestInvalid, .incompatible, .entryPointMissing, .awaitsGreeting:
            return (code: "CARTRIDGE_UNAVAILABLE", message: error.message)
        case .identityRejected, .quarantined, .misplaced, .notListed, .disabled, .registryUnverified, .fabricManifestVersionMismatch, .duplicate:
            return (code: "CARTRIDGE_REFUSED", message: error.message)
        }
    }

    /// What a call to the cartridge at `idx`, which is not in use, is told.
    /// Caller holds `stateLock`.
    private func refusalLocked(_ idx: Int) -> (code: String, message: String) {
        let cartridge = cartridges[idx]
        if cartridge.hosted.isRetired {
            return (code: "CARTRIDGE_RETIRED", message: "Cartridge '\(cartridge.addressText ?? cartridge.path)' is no longer among what its host holds")
        }
        guard let error = cartridge.whyNotInUse else {
            preconditionFailure("BUG: cartridge \(cartridge.addressText ?? cartridge.path) is not in use and does not say why")
        }
        return Self.refusal(error)
    }

    /// Answer a call with why it is not served.
    private func refuse(_ key: RxidKey, _ refusal: (code: String, message: String)) {
        var err = Frame.err(id: key.rid, code: refusal.code, attributionClass: .environment, message: refusal.message)
        err.routingId = key.xid
        sendToRelay(err)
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
                        if incomingBodyDone.contains(key) {
                            endCallLocked(key)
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
    /// What its pending calls are told is by `shutdownReason`:
    /// 1. **`nil`** (unexpected death): Genuine crash. Send ERR "CARTRIDGE_DIED"
    ///    for all pending requests, store death message.
    /// 2. **`.oomKill`**: OOM watchdog killed the cartridge while it was
    ///    actively processing. Send ERR "OOM_KILLED" for all pending requests
    ///    so callers fail fast instead of hanging.
    /// 3. **`.heartbeatTimeout`**: Unresponsive process. Send ERR
    ///    "CARTRIDGE_UNHEALTHY" and retire the full process generation.
    /// 4. **`.cancelled`**: Killed for a cancel. Each ends in the cancel's own
    ///    words and class.
    /// 5. **`.rosterRetired`**: What is installed changed: it is gone, refused or
    ///    disabled. Send ERR "CARTRIDGE_RETIRED", saying why.
    /// 6. **`.appExit`**: Clean shutdown. No ERR frames — the relay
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
        // One the host stops is stopped in the model already.
        if cartridge.hosted.isRunning { _ = cartridge.hosted.on(.died) }
        cartridge.drainingSince = nil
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
            if reason == .rosterRetired {
                // Asked to end, and given the time a process that does needs.
                signalCartridge(p, SIGTERM)
                waitLimit = CARTRIDGE_STOP_GRACE
            } else if reason == nil {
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
                let nextSeq = takeNextSeqLocked(flowKey)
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
                let nextSeq = takeNextSeqLocked(flowKey)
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
        // OOM kill is a Resource problem, a cancel stays Internal (a status,
        // not a failure class).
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
        case .rosterRetired:
            // What is installed changed under a valid request, so the class is
            // `environment` — declared here, at the emit source, per
            // docs/failure-taxonomy.md. A refused one says what it is refused
            // for.
            let msg = cartridge.attachmentError.map { "Cartridge \(cartridgePath) was stopped: \($0.message)" }
                ?? "Cartridge \(cartridgePath) retired: it is no longer in the host's desired roster."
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
            // One the host stopped with no call left died of nothing.
            let stopped = reason == .rosterRetired
            os_log(stopped && failedIncoming.isEmpty ? .info : .error, log: Self.log,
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
        result.reserveCapacity(cartridges.count + refused.count)
        for (idx, cartridge) in cartridges.enumerated() {
            let stats = CartridgeRuntimeStats(
                running: cartridge.running,
                pools: cartridge.poolStates,
                pid: cartridge.pid.map { UInt32($0) },
                activeRequestCount: activeCounts[idx, default: 0],
                peerRequestCount: peerCounts[idx, default: 0],
                memoryFootprintMb: cartridge.memoryFootprintMb,
                memoryRssMb: cartridge.memoryRssMb,
                lastHeartbeatUnixSeconds: cartridge.lastHeartbeatUnixSeconds,
                restartCount: cartridge.restartCount,
                protocolDropsTotal: cartridge.protocolDropsTotal
            )
            if let record = cartridge.record(stats) { result.append(record) }
        }
        // What the host refuses or holds back is announced with why, never
        // silently absent.
        return result + refused
    }

    /// Announce everything installed, each with where it stands, whole
    /// (docs 14.3). What the host attaches is announced whether or not its
    /// process runs: a call starts it. Must hold stateLock when calling.
    ///
    /// With a relay (`outboundWriter` is set) the announcement is sent to it.
    private func rebuildCapabilities() {
        let installedCartridges = buildInstalledCartridgeRecordsLocked()
        // Attach the host's protocol observability snapshot (L8) — refreshed
        // with each republish so the engine can surface the state of
        // communications per host. Mirrors Rust's rebuild_capabilities.
        let payload = RelayNotifyCapabilitiesPayload(
            discovered: discovered, installedCartridges: installedCartridges, hostProtocolStats: protocolStatsLocked())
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
    /// for the record it refuses the cartridge with.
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

    /// Start the cartridge at `idx` on a thread of its own, so that no other
    /// cartridge of the host waits for it. How it ends comes back on the
    /// host's loop (`handleStartEnded`).
    private func start(_ idx: Int) {
        guard !startsAreForTest else { return }
        stateLock.lock()
        let cartridge = cartridges[idx]
        let (path, interpreter) = (cartridge.path, cartridge.interpreter)
        stateLock.unlock()
        let thread = Thread { [weak self] in
            guard let self else { return }
            let outcome = self.startProcess(cartridge, path: path, interpreter: interpreter, idx: idx)
            self.pushEvent(.startEnded(cartridgeIdx: idx, outcome: outcome))
        }
        thread.name = "CartridgeHost.cartridge[\(idx)].start"
        thread.start()
    }

    /// Start a cartridge's process, greet it and check its identity, within
    /// `CARTRIDGE_START_TIMEOUT`. On failure the process is stopped and its
    /// pipes are closed. Blocking; called without `stateLock`.
    private func startProcess(
        _ cartridge: ManagedCartridge, path: String, interpreter: String?, idx: Int
    ) -> Result<StartedCartridge, StartFailure> {
        guard !path.isEmpty else {
            return .failure(StartFailure(
                kind: .entryPointMissing, message: "Cartridge \(idx) was connected to its host, which has no program to start it from again"))
        }

        // A bundled cartridge is held to the hash its build recorded each time
        // it is started: discovery took its caps from the signed manifest and
        // read none of its bytes, so this is where a changed bundle is caught,
        // just before the bytes run.
        if let recorded = cartridge.bundleSHA256,
           let refusal = Self.bundledContentRefusal(cartridgeDir: cartridge.cartridgeDir, recorded: recorded) {
            os_log(.error, log: Self.log, "[CartridgeHost] bundled cartridge refused: %{public}@", refusal)
            return .failure(StartFailure(kind: .misplaced, message: refusal))
        }

        // In a process group of its own, told this process's id, with its
        // stdio pipes to this host (`Launch.spawn`).
        let spawned: Launch.SpawnedCartridge
        do {
            spawned = try Launch.spawn(path, interpreter: interpreter)
        } catch {
            return .failure(StartFailure(kind: .entryPointMissing, message: "\(error)"))
        }
        let pid = spawned.pid
        let (stdinHandle, stdoutHandle, stderrHandle) = (spawned.stdin, spawned.stdout, spawned.stderr)

        // The host may have closed, or the cartridge been disabled, since the
        // call that started it: the process is stopped, which ends its
        // greeting, and the start fails.
        stateLock.lock()
        if loopRuns && cartridge.attachmentError?.kind != .disabled {
            cartridge.startingPid = pid
        } else {
            signalCartridge(pid, SIGKILL)
        }
        stateLock.unlock()

        // Drained from the start, so a start that fails can say what the
        // cartridge wrote on stderr, and a full pipe never blocks it.
        _ = cartridge.takeStderrTail()
        startCartridgeStderrThread(cartridgeIdx: idx, cartridge: cartridge, handle: stderrHandle)

        // From this point on, `writer` owns `stdinHandle`'s lifetime.
        // All teardown paths must go through `writer.close()`, never
        // through `stdinHandle.closeFile()` directly, otherwise the
        // writer's cached fd outlives the open handle and a concurrent
        // write would target a closed/recycled descriptor.
        let reader = FrameReader(handle: stdoutHandle)
        let writer = FrameWriter(handle: stdinHandle)

        /// Stop the process, and say what it came to, with the end of what it
        /// wrote on stderr. `said` is given how the process ended.
        func failed(
            _ kind: CartridgeAttachmentErrorKind, exitWithin limit: TimeInterval, _ said: (CartridgeProcessEnd) -> String
        ) -> Result<StartedCartridge, StartFailure> {
            stateLock.lock()
            cartridge.startingPid = nil
            stateLock.unlock()
            let ended = awaitCartridgeExit(pid: pid, limit: limit)
            writer.close()
            stdoutHandle.closeFile()
            let stderrSaid = Self.stderrSaid(cartridge.stoppedStderrTail())
            stderrHandle.closeFile()
            return .failure(StartFailure(kind: kind, message: said(ended) + stderrSaid))
        }

        // The start — HELLO, then the identity check — has one deadline from
        // the spawn. A process that ends before it greets ends its output,
        // which ends the handshake at once.
        let startDeadline = DispatchTime.now() + startLimit
        let greeting = CartridgeStartStep { try performHandshakeWithManifest(reader: reader, writer: writer) }
        if greeting.done.wait(timeout: startDeadline) == .timedOut {
            signalCartridge(pid, SIGKILL)
            greeting.waitOnceStopped()
            return failed(.handshakeFailed, exitWithin: CARTRIDGE_EXIT_WAIT_LIMIT) { _ in
                "Cartridge '\(path)' was started but did not greet its host within \(Int(startLimit)) s, so it was stopped"
            }
        }
        let handshake: HandshakeResult
        switch greeting.outcome! {
        case .success(let result):
            handshake = result
        case .failure(let error):
            // A process whose output ended is asked how it ended, so a
            // cartridge that died while starting is said to have.
            return failed(.handshakeFailed, exitWithin: CARTRIDGE_EXIT_WAIT_LIMIT) { end in
                let ended: String
                switch end {
                case .exited(let status): ended = "ended while starting (\(describeCartridgeExit(status)))"
                case .unknown(let why): ended = "did not start, and whether it exited could not be read (\(why))"
                case .killed, .noProcess: ended = "did not start"
                }
                return "Cartridge '\(path)' \(ended): HELLO failed: \(error.localizedDescription)"
            }
        }

        // Parse cap groups from manifest — failure here means the manifest
        // does not parse, or doesn't declare CAP_IDENTITY or uses an old
        // schema; the kind says which, as in Rust.
        let capGroups: [CapGroup]
        do {
            capGroups = try Self.extractCapGroups(from: handshake.manifest)
        } catch let refused as ManifestExtractError {
            signalCartridge(pid, SIGKILL)
            let kind = refused.attachmentKind
            return failed(kind, exitWithin: CARTRIDGE_EXIT_WAIT_LIMIT) { _ in
                "Cartridge \(kind == .manifestInvalid ? "manifest invalid" : "manifest incompatible") for \(path): \(refused)"
            }
        } catch {
            preconditionFailure("BUG: extractCapGroups throws only ManifestExtractError: \(error)")
        }

        // Identity verification: send nonce, expect echo. It proves the
        // protocol stack works end-to-end for this cartridge. Within the
        // start's deadline.
        let identity = CartridgeStartStep { try Self.verifyCartridgeIdentity(reader: reader, writer: writer) }
        if identity.done.wait(timeout: startDeadline) == .timedOut {
            signalCartridge(pid, SIGKILL)
            identity.waitOnceStopped()
            return failed(.identityRejected, exitWithin: CARTRIDGE_EXIT_WAIT_LIMIT) { _ in
                "Cartridge '\(path)' greeted its host but did not answer the identity check within \(Int(startLimit)) s of starting, so it was stopped"
            }
        }
        if case .failure(let error) = identity.outcome! {
            signalCartridge(pid, SIGKILL)
            return failed(.identityRejected, exitWithin: CARTRIDGE_EXIT_WAIT_LIMIT) { _ in
                "Identity verification failed for \(path): \(error.localizedDescription)"
            }
        }
        return .success(StartedCartridge(
            pid: pid, stdout: stdoutHandle, stderr: stderrHandle, reader: reader, writer: writer, handshake: handshake,
            capGroups: capGroups))
    }

    /// The start of the cartridge at `idx` ended. It is in use and takes its calls
    /// when it is still attached; one refused or retired meanwhile is stopped, and
    /// stays so.
    private func handleStartEnded(_ idx: Int, _ outcome: Result<StartedCartridge, StartFailure>) {
        stateLock.lock()
        let cartridge = cartridges[idx]
        cartridge.startingPid = nil
        switch outcome {
        case .failure(let failure):
            // Kept also for one refused meanwhile: it is said once that is over.
            cartridge.startError = .now(kind: failure.kind, message: failure.message)
            guard case .refuseKept = onLocked(idx, .startFailed) else {
                preconditionFailure("BUG: cartridge \(idx)'s start ended, and it was not starting")
            }
            let refusal = refusalLocked(idx)
            let kept = takeKeptLocked(idx)
            for key in kept.calls { noteReleasedRidLocked(key.rid) }
            // Said before the calls are answered: who asks why finds it.
            rebuildCapabilities()
            stateLock.unlock()
            for key in kept.calls { refuse(key, refusal) }
        case .success(let started):
            let act = cartridge.hosted.started(kept: cartridge.keptCalls.count)
            let kept = takeKeptLocked(idx)
            guard case .deliverKept = act else {
                let refusal = refusalLocked(idx)
                for key in kept.calls { noteReleasedRidLocked(key.rid) }
                stateLock.unlock()
                started.writer.close()
                if let pid = started.pid {
                    signalCartridge(pid, SIGTERM)
                    _ = awaitCartridgeExit(pid: pid, limit: CARTRIDGE_STOP_GRACE)
                }
                started.stdout.closeFile()
                started.stderr.closeFile()
                for key in kept.calls { refuse(key, refusal) }
                return
            }
            cartridge.startError = nil
            cartridge.pid = started.pid
            cartridge.stdoutHandle = started.stdout
            cartridge.stderrHandle = started.stderr
            cartridge.writerLock.lock()
            cartridge.writer = started.writer
            cartridge.writerLock.unlock()
            cartridge.manifest = started.handshake.manifest
            cartridge.limits = started.handshake.limits
            cartridge.poolStates = started.handshake.poolStates
            cartridge.capGroups = started.capGroups
            cartridge.advanceGeneration()
            let generation = cartridge.generation
            // Given before the calls it was started for: the writer is
            // ordered, so the policy precedes them.
            givePolicyLocked(idx)
            rebuildCapabilities()
            let observerName = (cartridge.path as NSString).lastPathComponent
            let observerCaps = cartridge.capUrns
            stateLock.unlock()

            startCartridgeReaderThread(cartridgeIdx: idx, generation: generation, reader: started.reader)
            observer?.cartridgeSpawned(cartridgeIndex: idx, pid: started.pid, name: observerName, caps: observerCaps)
            for (key, frame) in kept.frames {
                if frame.frameType == .req {
                    deliver(frame, key: key, to: idx)
                } else {
                    handleRelayFrame(frame)
                }
            }
        }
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
            guard !cartridge.hosted.isRetired, cartridge.identity?.id == cartridgeId else { continue }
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

    /// Test-only: a start ends when the test says so (`endStartForTest`), and
    /// starts no process.
    internal var startsAreForTest = false

    /// Test-only: end the start of the cartridge at `idx`, as its thread does.
    internal func endStartForTest(_ idx: Int, started: Bool) throws {
        guard started else {
            return handleStartEnded(idx, .failure(StartFailure(kind: .handshakeFailed, message: "the test ends the start")))
        }
        let toCartridge = Pipe()
        let fromCartridge = Pipe()
        let manifest = Data()
        handleStartEnded(idx, .success(StartedCartridge(
            pid: nil, stdout: fromCartridge.fileHandleForReading, stderr: Pipe().fileHandleForReading,
            reader: FrameReader(handle: fromCartridge.fileHandleForReading),
            writer: FrameWriter(handle: toCartridge.fileHandleForWriting),
            handshake: HandshakeResult(limits: Limits(), manifest: manifest, poolStates: [:]),
            capGroups: [])))
        testPipes.append((toCartridge, fromCartridge))
        stopDecided()
    }
    private var testPipes: [(Pipe, Pipe)] = []

    /// Test-only: the time of the cartridge at `idx` to finish its calls is over.
    internal func endDrainForTest(_ idx: Int) {
        stateLock.lock()
        cartridges[idx].drainingSince = nil
        onLocked(idx, .expired)
        stateLock.unlock()
        stopDecided()
    }

    /// Test-only: the model's state of the cartridge at `idx`, and the calls
    /// kept for it.
    internal func hostedForTest(_ idx: Int) -> (hosted: HostedCartridge, kept: Int) {
        stateLock.lock()
        defer { stateLock.unlock() }
        return (cartridges[idx].hosted, cartridges[idx].keptCalls.count)
    }

    /// Test-only: what the host sends its switch goes here.
    internal func sendToRelayForTest(_ writer: FrameWriter) {
        outboundLock.lock()
        outboundWriter = writer
        outboundLock.unlock()
    }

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

    /// Test-only view of a cartridge that takes no new calls: whether it is
    /// finishing those it serves, whether its process is alive, and whether it
    /// has left the inventory. Together these are the whole retire contract.
    internal func cartridgeRetirementStateForTest(
        cartridgeIdx: Int
    ) -> (isDraining: Bool, running: Bool, isRemoved: Bool) {
        stateLock.lock()
        defer { stateLock.unlock() }
        let cartridge = cartridges[cartridgeIdx]
        return (cartridge.drainingSince != nil, cartridge.running, cartridge.hosted.isRetired)
    }

    /// Test-only: mark a registered cartridge as running so retirement has a
    /// LIVE process to decide about.
    internal func markCartridgeRunningForTest(cartridgeIdx: Int) {
        stateLock.lock()
        defer { stateLock.unlock() }
        cartridges[cartridgeIdx].hosted = .connected()
    }

    /// Test-only: the end of a call, as its cartridge's answer brings it.
    internal func endCallForTest(key: RxidKey) {
        stateLock.lock()
        endCallLocked(key)
        stateLock.unlock()
        stopDecided()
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
        guard let record = cartridges[idx].identity else {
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
        if cartridges.indices.contains(cartridgeIdx), cartridges[cartridgeIdx].hosted.isRunning {
            onLocked(cartridgeIdx, .call)
        }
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
        loopRuns = false
        for (idx, cartridge) in cartridges.enumerated() {
            stopStartLocked(cartridge)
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
            _ = cartridge.hosted.on(.died)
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

    /// Whether the cartridge at `address` has a process, one being started
    /// included.
    public func runs(_ address: CartridgeAddress) -> Bool {
        stateLock.withLock {
            cartridges.contains { cartridge in
                (cartridge.hosted.isRunning || cartridge.hosted.isStarting) && cartridge.identity.map { address.names($0) } == true
            }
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
}
