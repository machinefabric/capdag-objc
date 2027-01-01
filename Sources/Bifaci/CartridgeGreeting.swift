//
//  CartridgeGreeting.swift
//  Bifaci
//
//  Greeting, beside the looks: a cartridge nobody has heard yet is started once,
//  to say what it can do, and what it said is kept on disk. A look at what is
//  installed starts nobody (`lookAtCartridges`); it names who is to be greeted,
//  and a `Greeter` greets them while everything else goes on.
//

import Foundation

/// What a greeting is kept under: the bytes that greeted, and how the record
/// starts them. How is in `cartridge.json`, which the bytes' hash leaves out.
public struct GreetingKey: Hashable, Sendable {
    /// The SHA-256 of the cartridge's directory.
    public let sha256: String
    /// The program, relative to that directory, as the record has it.
    public let entry: String
    public let interpreter: String?

    public init(sha256: String, entry: String, interpreter: String?) {
        self.sha256 = sha256
        self.entry = entry
        self.interpreter = interpreter
    }
}

/// How a greeting ended.
public enum Greeted: Sendable {
    /// It said that it can do this.
    case said([CapGroup])
    /// It did not greet, and why. The words name no folder: the same bytes may be
    /// installed in two, which share one greeting.
    case failed(message: String, atUnixSeconds: Int64)
}

/// WHO HAS GREETED THIS HOST, and who has failed to, each with what came of it: no
/// look has any of them started again.
///
/// Kept in a folder of the host's own, as `cartridge-greetings.json`, the same
/// file in every language. It holds nothing that a greeting does not give again:
/// one that cannot be read is said in the log and begun anew, and one that cannot
/// be written is said there too.
public final class Greetings: @unchecked Sendable {
    public static let fileName = "cartridge-greetings.json"
    private static let format = 1

    private let lock = NSLock()
    private var held: [GreetingKey: Greeted] = [:]
    private let file: URL?
    private let log: @Sendable (_ message: String) -> Void

    /// Greetings remembered for as long as this is there.
    public init() {
        file = nil
        log = { _ in }
    }

    /// The greetings kept in `folder`. `log` is told what is wrong with the file.
    public init(keptIn folder: URL, log: @escaping @Sendable (_ message: String) -> Void) {
        let file = folder.appendingPathComponent(Self.fileName)
        self.file = file
        self.log = log
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            held = try Self.read(Data(contentsOf: file))
        } catch {
            log("\(file.path) cannot be read, so every installed cartridge is greeted again: \(error)")
        }
    }

    /// How the greeting of `cartridge` ended; nil when it has not.
    public func of(_ cartridge: GreetingKey) -> Greeted? { lock.withLock { held[cartridge] } }

    /// The caps the cartridge of these bytes declared when it greeted, however it
    /// was started.
    func declared(_ sha256: String) -> [String] {
        lock.withLock {
            for (cartridge, outcome) in held where cartridge.sha256 == sha256 {
                if case .said(let capGroups) = outcome { return capGroups.flatMap { $0.caps.map(\.urn) } }
            }
            return []
        }
    }

    /// Keep how the greeting of `cartridge` ended.
    func keep(_ cartridge: GreetingKey, _ greeted: Greeted) { change { $0[cartridge] = greeted } }

    /// Forget who failed to greet, so that the next look has them tried again.
    public func forgetFailures() { forgetFailures { _ in true } }

    /// Forget that the cartridge of these bytes failed to greet.
    public func forgetFailure(of sha256: String) { forgetFailures { $0.sha256 == sha256 } }

    private func forgetFailures(_ whose: (GreetingKey) -> Bool) {
        change { held in
            held = held.filter { cartridge, outcome in
                if case .failed = outcome { return !whose(cartridge) }
                return true
            }
        }
    }

    /// Forget everyone whose bytes are not among `hashes`.
    public func retain(_ hashes: Set<String>) { change { $0 = $0.filter { hashes.contains($0.key.sha256) } } }

    /// Change what is held, and write it down when that made it another.
    private func change(_ body: (inout [GreetingKey: Greeted]) -> Void) {
        lock.withLock {
            let before = held
            body(&held)
            let same = before.count == held.count && held.allSatisfy { cartridge, outcome in
                before[cartridge].map { Self.isSame($0, outcome) } == true
            }
            guard !same, let file else { return }
            do {
                // Written beside it and swapped in whole.
                try Self.written(held).write(to: file, options: .atomic)
            } catch {
                log("\(file.path) cannot be written, so what cartridges said is asked again at the next start: \(error)")
            }
        }
    }

    private static func isSame(_ a: Greeted, _ b: Greeted) -> Bool {
        switch (a, b) {
        case (.said(let a), .said(let b)): return a == b
        case (.failed(let a, let at), .failed(let b, let bt)): return a == b && at == bt
        case (.said, .failed), (.failed, .said): return false
        }
    }

    // MARK: The file

    private struct Malformed: Error, CustomStringConvertible { let description: String }

    private struct Kept: Codable {
        let format: Int
        let greetings: [One]

        struct One: Codable {
            let sha256: String
            let entry: String
            let interpreter: String?
            let greeted: Caps?
            let failed: Failure?

            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: CodingKeys.self)
                try c.encode(sha256, forKey: .sha256)
                try c.encode(entry, forKey: .entry)
                try c.encode(interpreter, forKey: .interpreter)
                try c.encodeIfPresent(greeted, forKey: .greeted)
                try c.encodeIfPresent(failed, forKey: .failed)
            }
        }

        struct Caps: Codable {
            let capGroups: [CapGroup]
            enum CodingKeys: String, CodingKey { case capGroups = "cap_groups" }
        }

        struct Failure: Codable {
            let message: String
            let atUnixSeconds: Int64
            enum CodingKeys: String, CodingKey {
                case message
                case atUnixSeconds = "at_unix_seconds"
            }
        }
    }

    private static func read(_ data: Data) throws -> [GreetingKey: Greeted] {
        struct Format: Decodable { let format: Int }
        let written = try JSONDecoder().decode(Format.self, from: data).format
        guard written == format else { throw Malformed(description: "it is of format \(written), and this host reads format \(format)") }
        var held: [GreetingKey: Greeted] = [:]
        for one in try JSONDecoder().decode(Kept.self, from: data).greetings {
            let cartridge = GreetingKey(sha256: one.sha256, entry: one.entry, interpreter: one.interpreter)
            guard held[cartridge] == nil else { throw Malformed(description: "it names \(one.entry) of \(one.sha256) twice") }
            switch (one.greeted, one.failed) {
            case (let caps?, nil): held[cartridge] = .said(caps.capGroups)
            case (nil, let failure?): held[cartridge] = .failed(message: failure.message, atUnixSeconds: failure.atUnixSeconds)
            case (nil, nil), (_?, _?): throw Malformed(description: "\(one.entry) of \(one.sha256) needs exactly one of 'greeted' and 'failed'")
            }
        }
        return held
    }

    private static func written(_ held: [GreetingKey: Greeted]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func order(_ cartridge: GreetingKey) -> [String] { [cartridge.sha256, cartridge.entry, cartridge.interpreter ?? ""] }
        return try encoder.encode(Kept(format: format, greetings: held
            .sorted { order($0.key).lexicographicallyPrecedes(order($1.key)) }
            .map { cartridge, outcome in
                let (greeted, failed): (Kept.Caps?, Kept.Failure?)
                switch outcome {
                case .said(let capGroups): (greeted, failed) = (Kept.Caps(capGroups: capGroups), nil)
                case .failed(let message, let at): (greeted, failed) = (nil, Kept.Failure(message: message, atUnixSeconds: at))
                }
                return Kept.One(
                    sha256: cartridge.sha256, entry: cartridge.entry, interpreter: cartridge.interpreter, greeted: greeted, failed: failed)
            }))
    }
}

/// A cartridge that is held back until it has greeted.
public struct ToGreet: Sendable {
    public let key: GreetingKey
    public let versionDir: String
    /// The program it is started as.
    public let entryPoint: String
    /// The install the look read, as it was before it hashed it.
    let install: InstallMark
}

/// What tells one install in a version folder from the next: its record, as the
/// file system has it. What a cartridge writes into its own folder when it is
/// started changes the folder's hash, and is no other install.
struct InstallMark: Equatable, Sendable {
    private let record: [Int64]

    init(_ versionDir: String) {
        var held = stat()
        record = stat((versionDir as NSString).appendingPathComponent("cartridge.json"), &held) == 0
            ? [Int64(bitPattern: held.st_ino), Int64(held.st_size), Int64(held.st_mtimespec.tv_sec), Int64(held.st_mtimespec.tv_nsec)] : []
    }
}

/// Who is told of each start a greeter makes. For a host that may itself be
/// brought down by a cartridge it greets, and has to be able to say by which.
public protocol GreetingWatch: Sendable {
    /// Whether `entryPoint` is to be started while no other is.
    func greetsAlone(_ entryPoint: String) -> Bool
    /// `entryPoint` is about to be started, and has been greeted or given up.
    func greets(_ entryPoint: String)
    func greeted(_ entryPoint: String)
}

/// Nobody is told.
public struct Unwatched: GreetingWatch {
    public init() {}
    public func greetsAlone(_ entryPoint: String) -> Bool { false }
    public func greets(_ entryPoint: String) {}
    public func greeted(_ entryPoint: String) {}
}

/// GREETS WHO HAS NOT BEEN HEARD YET, up to eight at once, each within `limit`, and
/// tells its owner as each has ended. One under way is never started a second time,
/// and nothing ends it or waits for it.
public final class Greeter: @unchecked Sendable {
    /// How many are greeted at the same time.
    public static let together = 8

    /// What a greeting came to.
    public enum End: Sendable {
        /// How it ended is kept under the hash its folder has now.
        case kept(sha256: String)
        /// Another install was laid down there meanwhile, so what was heard may be
        /// of other bytes than it was asked of. Nothing is kept of it, and the owner
        /// looks again.
        case replaced
    }

    private let greetings: Greetings
    private let watch: GreetingWatch
    private let limit: TimeInterval
    private let ended: @Sendable (_ one: ToGreet, _ end: End) -> Void

    private let lock = NSLock()
    private var waiting: [(one: ToGreet, alone: Bool)] = []
    private var underWay: Set<GreetingKey> = []
    /// The one under way is greeted alone.
    private var oneIsAlone = false

    public init(
        greetings: Greetings, watch: GreetingWatch = Unwatched(), limit: TimeInterval = CARTRIDGE_START_TIMEOUT,
        ended: @escaping @Sendable (_ one: ToGreet, _ end: End) -> Void
    ) {
        self.greetings = greetings
        self.watch = watch
        self.limit = limit
        self.ended = ended
    }

    /// Greet these, and no others: one that still waits for its turn and is not
    /// among them, because it was disabled or taken away, is not started.
    @available(macOS 10.15.4, iOS 13.4, *)
    public func greet(_ wanted: [ToGreet]) {
        let wanted = wanted.map { (one: $0, alone: watch.greetsAlone($0.entryPoint)) }
        lock.withLock {
            var seen = underWay
            waiting = wanted.filter { seen.insert($0.one.key).inserted && greetings.of($0.one.key) == nil }
        }
        startWaiting()
    }

    /// Start as many as may be: those to be greeted alone first, each while no
    /// other is.
    @available(macOS 10.15.4, iOS 13.4, *)
    private func startWaiting() {
        let starting: [ToGreet] = lock.withLock {
            var starting: [ToGreet] = []
            while !waiting.isEmpty, !oneIsAlone, underWay.count < Self.together {
                let alone = waiting.firstIndex { $0.alone }
                if alone != nil && !underWay.isEmpty { break }
                oneIsAlone = alone != nil
                let next = waiting.remove(at: alone ?? 0).one
                underWay.insert(next.key)
                starting.append(next)
            }
            return starting
        }
        for one in starting {
            let thread = Thread { [self] in greet(one) }
            thread.name = "Greeter.\((one.entryPoint as NSString).lastPathComponent)"
            thread.start()
        }
    }

    @available(macOS 10.15.4, iOS 13.4, *)
    private func greet(_ one: ToGreet) {
        watch.greets(one.entryPoint)
        let greeted: Greeted
        do {
            greeted = .said(try probeCartridgeCapGroups(path: one.entryPoint, interpreter: one.key.interpreter, limit: limit))
        } catch {
            greeted = .failed(message: "\(error)", atUnixSeconds: Int64(Date().timeIntervalSince1970))
        }
        watch.greeted(one.entryPoint)
        // It may have written beside itself as it started. What it said is known
        // by the bytes that are there now, which the next look finds.
        let now = try? computeCartridgeDirectoryHash(atPath: one.versionDir)
        let end: End
        if let now, InstallMark(one.versionDir) == one.install {
            greetings.keep(GreetingKey(sha256: now, entry: one.key.entry, interpreter: one.key.interpreter), greeted)
            end = .kept(sha256: now)
        } else {
            end = .replaced
        }
        lock.withLock {
            underWay.remove(one.key)
            oneIsAlone = false
        }
        ended(one, end)
        startWaiting()
    }
}
