// A cartridge's own log: what its code logs while it handles a request,
// carried to the host as that request's LOG frames. Mirrors
// capdag::bifaci::cartridge_log.
//
// A cartridge writes nothing on stderr: what anyone sees of a cartridge is the
// frames it sends. Swift has no logging facade the runtime could hook —
// os.Logger writes to the unified log, which no host reads — so the runtime
// owns the log a cartridge writes to: `CartridgeLog`. The runtime runs each
// handler with the request in `CartridgeLog.request`, a task-local value, so
// the handler and every child task it starts (`async let`, task groups and
// `Task {}`) carry it; `Task.detached` and threads of the cartridge's own do
// not. A call under a request becomes a LOG frame on it: the level's word as
// the frame's level, the message, and the class given, `internal` unless the
// handler says otherwise with a typed `AttributionClass`. A call under no
// request goes nowhere.
//
// The host passes the level it listens at in `CAPDAG_CARTRIDGE_LOG` when it
// starts the cartridge ("off", "error", "warn", "info", "debug" or "trace");
// calls at that level and above are sent, and without the variable, those at
// "warn" and above. A value that names no level stops the cartridge before
// its handshake: `CartridgeRuntime.run()` throws, writing nothing.

import Foundation
import Ops

/// The environment variable a host starts a cartridge with: the level the host
/// listens at, and so the level the cartridge sends its log at.
public let cartridgeLogLevelEnv = "CAPDAG_CARTRIDGE_LOG"

/// The levels of `cartridgeLogLevelEnv`, from silent to the most verbose.
public enum CartridgeLogLevel: Int, Comparable, CaseIterable, Sendable {
    case off = 0
    case error
    case warn
    case info
    case debug
    case trace

    /// The level a cartridge sends at when its host names none.
    public static let `default`: CartridgeLogLevel = .warn

    /// The level's word, as the variable and a LOG frame carry it.
    public var word: String {
        switch self {
        case .off: return "off"
        case .error: return "error"
        case .warn: return "warn"
        case .info: return "info"
        case .debug: return "debug"
        case .trace: return "trace"
        }
    }

    /// The level a word names, or nil when it names none.
    public init?(word: String) {
        guard let level = Self.allCases.first(where: { $0.word == word }) else { return nil }
        self = level
    }

    /// The level named in `cartridgeLogLevelEnv`, or `.default` when it is
    /// not set.
    ///
    /// - Throws: `CartridgeLogError.unknownLevel`, naming the variable, when
    ///   the value names no level.
    public static func fromEnvironment(
        _ environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> CartridgeLogLevel {
        guard let value = environment[cartridgeLogLevelEnv] else { return .default }
        guard let level = CartridgeLogLevel(word: value) else {
            throw CartridgeLogError.unknownLevel(value)
        }
        return level
    }

    public static func < (lhs: CartridgeLogLevel, rhs: CartridgeLogLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// A cartridge's log could not be set up.
public enum CartridgeLogError: Error, CustomStringConvertible, Equatable {
    /// The level the host named is no level.
    case unknownLevel(String)

    public var description: String {
        switch self {
        case .unknownLevel(let value):
            return "\(cartridgeLogLevelEnv)=\"\(value)\" names no level; it takes off, error, warn, info, debug or trace"
        }
    }
}

/// The log a cartridge writes to: each call under a request is one of the
/// request's LOG frames.
public enum CartridgeLog {
    /// The request being handled: where its LOG frames go.
    @TaskLocal public static var request: ProgressSender?

    private static let levelLock = NSLock()
    nonisolated(unsafe) private static var sentAt: CartridgeLogLevel = .default

    /// The level calls are sent at and above.
    public static var level: CartridgeLogLevel {
        levelLock.lock()
        defer { levelLock.unlock() }
        return sentAt
    }

    /// Send calls at `level` and above: the level the host asked for.
    static func setLevel(_ level: CartridgeLogLevel) {
        levelLock.lock()
        sentAt = level
        levelLock.unlock()
    }

    /// Whether this thread is sending a LOG frame: a call made while one is
    /// sent is not sent in turn, so sending a frame never makes one.
    private static let sendingKey = "capdag.CartridgeLog.sending"

    /// Log `message` at `level` on the request being handled, as
    /// `attributionClass` (`internal`: the cartridge reporting on its own
    /// working). Under no request, or below the level the host asked for, it
    /// goes nowhere.
    public static func log(
        _ level: CartridgeLogLevel,
        _ message: @autoclosure () -> String,
        as attributionClass: AttributionClass = .internal
    ) {
        guard level != .off, level <= Self.level, let request = Self.request else { return }
        let thread = Thread.current.threadDictionary
        if thread[sendingKey] as? Bool == true { return }
        let text = message()
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
        thread[sendingKey] = true
        defer { thread[sendingKey] = false }
        request.log(level: level.word, attributionClass: attributionClass, message: text)
    }

    public static func error(_ message: @autoclosure () -> String, as attributionClass: AttributionClass = .internal) {
        log(.error, message(), as: attributionClass)
    }

    public static func warn(_ message: @autoclosure () -> String, as attributionClass: AttributionClass = .internal) {
        log(.warn, message(), as: attributionClass)
    }

    public static func info(_ message: @autoclosure () -> String, as attributionClass: AttributionClass = .internal) {
        log(.info, message(), as: attributionClass)
    }

    public static func debug(_ message: @autoclosure () -> String, as attributionClass: AttributionClass = .internal) {
        log(.debug, message(), as: attributionClass)
    }

    public static func trace(_ message: @autoclosure () -> String, as attributionClass: AttributionClass = .internal) {
        log(.trace, message(), as: attributionClass)
    }
}
