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
/// An install that has greeted goes by the hash it was decided under for as long as
/// it is that install (`InstallMark`), whatever it writes beside itself: that is its
/// name here, and no check of its bytes.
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
    /// The hash each install goes by, which this process has known greet.
    private var names: [InstallMark: Name] = [:]
    /// When each outcome was kept in this process, and how often one was.
    private var keptAt: [GreetingKey: UInt64] = [:]
    private var serial: UInt64 = 0
    private let file: URL?

    private struct Name {
        let sha256: String
        let at: UInt64
    }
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

    /// Keep how the greeting of `cartridge` ended. `install`, where one is given,
    /// goes by these bytes from now on; none is where an install that goes by
    /// another hash is to be known by the next process.
    func keep(_ cartridge: GreetingKey, _ greeted: Greeted, as install: InstallMark? = nil) {
        change { held in
            serial += 1
            keptAt[cartridge] = serial
            if let install { names[install] = Name(sha256: cartridge.sha256, at: serial) }
            held[cartridge] = greeted
        }
    }

    /// The moment a look begins: what is kept after it, the look has not read.
    var now: UInt64 { lock.withLock { serial } }

    /// `install` is known, by `sha256`, to have greeted: it goes by that, unless it
    /// goes by another already.
    func know(_ install: InstallMark, as sha256: String) {
        lock.withLock {
            if names[install] == nil { names[install] = Name(sha256: sha256, at: serial) }
        }
    }

    /// The hash `install`, started as `entry` by `interpreter`, goes by; nil when it
    /// is the one its folder has. One that did not greet goes by none once its bytes
    /// are others: it is tried again. Only a look that began at `since`, before its
    /// greeting ended, may have read bytes it had before.
    func name(of install: InstallMark, entry: String, interpreter: String?, since: UInt64) -> String? {
        lock.withLock {
            guard let name = names[install] else { return nil }
            switch held[GreetingKey(sha256: name.sha256, entry: entry, interpreter: interpreter)] {
            case .said: return name.sha256
            case .failed: return name.at > since ? name.sha256 : nil
            case nil: return nil
            }
        }
    }

    /// Whether the greeting of `install` ended after `since`.
    func ended(_ install: InstallMark, since: UInt64) -> Bool { lock.withLock { (names[install]?.at ?? 0) > since } }

    /// Whether `install` goes by `sha256`.
    func goes(_ install: InstallMark, by sha256: String) -> Bool { lock.withLock { names[install]?.sha256 == sha256 } }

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

    /// Forget everyone whose bytes are not among `hashes`, but for what was kept
    /// after `since`: who names the hashes had not read it.
    public func retain(_ hashes: Set<String>, since: UInt64 = .max) {
        change { held in
            held = held.filter { hashes.contains($0.key.sha256) || (keptAt[$0.key] ?? 0) > since }
            keptAt = keptAt.filter { held[$0.key] != nil }
            names = names.filter { hashes.contains($0.value.sha256) || $0.value.at > since }
        }
    }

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

/// One install: its version folder, its record there and the program it is started
/// as, the two as the file system has them. What a cartridge writes beside itself
/// changes the folder's hash, and is no other install.
struct InstallMark: Hashable, Sendable {
    let versionDir: String
    private let record: [Int64]
    private var program: [Int64] = []

    /// The install whose record stands in `versionDir`, whose program is not known
    /// yet.
    init(_ versionDir: String) {
        self.versionDir = versionDir
        record = Self.file((versionDir as NSString).appendingPathComponent("cartridge.json"))
    }

    /// The same, started as `entryPoint`.
    func starting(_ entryPoint: String) -> InstallMark {
        var mark = self
        mark.program = Self.file(entryPoint)
        return mark
    }

    /// Which file is at `path`, and how it was left; empty when none is.
    private static func file(_ path: String) -> [Int64] {
        var held = stat()
        return stat(path, &held) == 0
            ? [Int64(bitPattern: held.st_ino), Int64(held.st_size), Int64(held.st_mtimespec.tv_sec), Int64(held.st_mtimespec.tv_nsec)] : []
    }
}

/// Who is told of each start a greeter makes. For a host that may itself be
/// brought down by a cartridge it greets, and has to be able to say by which.
public protocol GreetingWatch: Sendable {
    /// Whether `entryPoint` is to be started while no other is.
    func greetsAlone(_ entryPoint: String) -> Bool
    /// `entryPoint` is about to be started, and has been greeted or given up. The
    /// same one is started again before that when another install lands in its
    /// folder meanwhile.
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
/// tells its owner as each has ended. An install under way is never started a second
/// time, whatever bytes it has by now, and the same bytes in two folders are greeted
/// once. One that lands in the folder of another under way is started beside it.
/// Nothing ends a greeting or waits for it.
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
    private var underWay: [ToGreet] = []
    /// The one under way is greeted alone.
    private var oneIsAlone = false

    /// `ended` is told as a greeting has ended and is kept. Its owner then decides by
    /// it and calls `release`, in one step with `greet`: nobody may find the
    /// cartridge neither under way nor decided.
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
            var taken = underWay
            waiting = wanted.filter { next in
                guard greetings.of(next.one.key) == nil, !taken.contains(where: { Self.isGreeted(next.one, by: $0) }) else { return false }
                taken.append(next.one)
                return true
            }
        }
        startWaiting()
    }

    /// Whether the greeting of `other` is that of `one` too: it is the same install,
    /// or the same bytes in another folder.
    private static func isGreeted(_ one: ToGreet, by other: ToGreet) -> Bool {
        one.install == other.install || (one.versionDir != other.versionDir && one.key == other.key)
    }

    /// The greeting of `one` is over for its owner too, who has decided by it.
    public func release(_ one: ToGreet) {
        lock.withLock {
            guard let at = underWay.firstIndex(where: { $0.install == one.install }) else {
                preconditionFailure("BUG: \(one.entryPoint) is released, and is not being greeted")
            }
            underWay.remove(at: at)
            oneIsAlone = false
        }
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
                underWay.append(next)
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
        if let now, InstallMark(one.versionDir).starting(one.entryPoint) == one.install {
            greetings.keep(GreetingKey(sha256: now, entry: one.key.entry, interpreter: one.key.interpreter), greeted, as: one.install)
            end = .kept(sha256: now)
        } else {
            end = .replaced
        }
        ended(one, end)
        startWaiting()
    }
}
