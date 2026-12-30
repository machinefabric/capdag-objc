//
//  InstalledCartridges.swift
//  Bifaci
//
//  The cartridges installed under a root, for a host that lives on. Mirrors the
//  reference's `installed_cartridges`.
//
//  `discoverCartridges` answers once every cartridge it starts has greeted it
//  or run out of time, which is right for a caller that asks once. A host that
//  serves meanwhile asks an `InstalledCartridges`: it looks at the disk, greets
//  what it has not greeted yet beside its caller, and says what is known now. A
//  cartridge that never answers holds a look up for `greetingPatience` in its
//  life and no other cartridge at all.
//
//  A cartridge is started for what it can do once, for as long as what is
//  installed stays the same, however often it is looked for. Which cartridge is
//  greeted, and when, and what is gone by until it has answered, are the proved
//  model's (formal/CapDAG/Bifaci/Greet.lean, `Installed`); here the files are
//  read, the cartridges started and the time kept.
//

import Foundation
import CapDAG
import CapDAGFormal
import LungoKit

/// How long a look waits for a cartridge it found, from when it was first
/// found: what a host's check waits for a silent cartridge. One started that
/// long ago without an answer no longer counts among those greeted together
/// either, so however many are silent, the next is greeted.
public let greetingPatience: TimeInterval = HOST_PATIENCE

/// An installed cartridge, as far as it is known.
public enum InstalledCartridgeStanding {
    /// Classified: by what is on disk, or by what it said when it was started.
    case known(DiscoveredCartridge)
    /// Being greeted. `untilThen` is what was known of the cartridge installed
    /// in its place before (an earlier version, or this one before its files
    /// changed or it was to be greeted anew), which stands until it answers.
    case greeting(
        versionDir: String, id: String, channel: CartridgeChannel, registryURL: String?, version: String,
        untilThen: DiscoveredCartridge?
    )

    /// What a host goes by now; nil for one that has yet to say anything.
    public var goneBy: DiscoveredCartridge? {
        switch self {
        case .known(let known): return known
        case .greeting(_, _, _, _, _, let untilThen): return untilThen
        }
    }
}

/// A greeting that goes on, and can be stopped.
private final class GoingGreeting: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private var pid: pid_t?

    func started(_ pid: pid_t) {
        lock.lock()
        defer { lock.unlock() }
        self.pid = pid
        if stopped { Launch.stopWithItsGroup(pid) }
    }

    /// It ended by itself, and its process id may be another's from now on.
    func ended() {
        lock.lock()
        defer { lock.unlock() }
        pid = nil
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        stopped = true
        if let pid { Launch.stopWithItsGroup(pid) }
    }
}

/// See the file. Every method may be called from any thread.
@available(macOS 10.15.4, iOS 13.4, *)
public final class InstalledCartridges: @unchecked Sendable {
    private struct ToGreet {
        let versionDir: String
        let cartridge: CartridgeJson
    }

    private let limit: TimeInterval
    /// Held while anything below is read or changed; told of each answer.
    private let changed = NSCondition()
    private var installed: CapDAGFormal.Installed
    /// The cartridge in each version directory asked.
    private var cartridges: [String: ToGreet] = [:]
    /// When each greeting's cartridge was found.
    private var found: [UInt64: Date] = [:]
    /// The greetings going on.
    private var going: [UInt64: GoingGreeting] = [:]
    /// The last answer of each cartridge.
    private var answers: [String: DiscoveredCartridge] = [:]

    /// Giving each cartridge it starts `limit` to greet.
    public init(limit: TimeInterval = CARTRIDGE_START_TIMEOUT) {
        self.limit = limit
        installed = decided { try CapDAGFormal.nothing() }
    }

    deinit { going.values.forEach { $0.stop() } }

    /// What is installed under `cartridgesRoot`, classified as
    /// `discoverCartridges` does. Cartridges found for the first time are waited
    /// for, `greetingPatience` at most; one that takes longer is `.greeting`, and
    /// `waitForNews` says when a later look knows more. `anew` greets every
    /// cartridge anew that has answered, for whoever asks to try again.
    public func look(
        _ cartridgesRoot: String, identity: DiscoveryIdentity, anew: Bool = false
    ) throws -> [InstalledCartridgeStanding] {
        changed.lock()
        defer { changed.unlock() }
        // Scanned and taken up as one, so of two looks the later scan stands.
        let scanned = try scanCartridges(cartridgesRoot, identity: identity)
        takeUp(scanned, anew: anew)
        while let until = patienceEnds(), until > Date() {
            _ = changed.wait(until: until)
        }
        let looked = scanned.compactMap(stands)
        installed = decided { try CapDAGFormal.told(installed) }
        return looked
    }

    /// How many cartridges answered that a look said were still being greeted.
    public var news: UInt64 {
        changed.lock()
        defer { changed.unlock() }
        return Self.number(installed.news)
    }

    /// Wait until there is `news` beyond `seen`; false when there is none within
    /// `timeout`.
    public func waitForNews(beyond seen: UInt64, timeout: TimeInterval) -> Bool {
        let until = Date().addingTimeInterval(timeout)
        changed.lock()
        defer { changed.unlock() }
        while Self.number(installed.news) == seen {
            guard changed.wait(until: until) else { return Self.number(installed.news) != seen }
        }
        return true
    }

    private static func number(_ n: LungoNat) -> UInt64 {
        guard let value = n.uint64 else { fatalError("bifaci: a host greets fewer than 2^64 times, not \(n)") }
        return value
    }

    private static var together: LungoNat { LungoNat(UInt64(greetedTogether)) }

    /// When the patience ends with the last of those that have not answered.
    private func patienceEnds() -> Date? {
        var ends: Date?
        for asked in installed.asked {
            if case .answered = asked.stage { continue }
            guard let since = found[Self.number(asked.nth)] else { preconditionFailure("BUG: a greeting of no cartridge") }
            let its = since.addingTimeInterval(greetingPatience)
            ends = ends.map { max($0, its) } ?? its
        }
        return ends
    }

    /// How a cartridge a scan found stands now; nil when a later look found it
    /// gone.
    private func stands(_ scanned: ScannedCartridge) -> InstalledCartridgeStanding? {
        guard case .toGreet(let place, _) = scanned else {
            guard case .classified(let classified) = scanned else { return nil }
            return .known(classified)
        }
        guard let asked = installed.asked.first(where: { $0.found.place == place }) else { return nil }
        let lastAnswer = answers[asked.found.cartridge]
        let untilThen: DiscoveredCartridge?
        switch decided({ try CapDAGFormal.goesBy(installed, asked) }) {
        case .itsAnswer:
            guard let lastAnswer else { preconditionFailure("BUG: an answer that was not kept") }
            return .known(lastAnswer)
        case .theLastAnswer: untilThen = lastAnswer
        case .nothingYet: untilThen = nil
        }
        guard let cj = cartridges[place]?.cartridge else { preconditionFailure("BUG: a cartridge is asked that was not found") }
        return .greeting(
            versionDir: place, id: cj.name, channel: cj.channel, registryURL: cj.registryURL, version: cj.version,
            untilThen: untilThen)
    }

    private func takeUp(_ scanned: [ScannedCartridge], anew: Bool) {
        cartridges = [:]
        var found: [CapDAGFormal.Found] = []
        for case .toGreet(let place, let cartridge) in scanned {
            cartridges[place] = ToGreet(versionDir: place, cartridge: cartridge)
            found.append(CapDAGFormal.Found(
                place: place, cartridge: (place as NSString).deletingLastPathComponent, files: Self.files(in: place)))
        }
        carryOut(decided { try CapDAGFormal.look(Self.together, anew, found, installed) })
    }

    /// The model stands at `installed` now: stop the greetings that are not to go
    /// on, and start those that are to and do not.
    private func carryOut(_ installed: CapDAGFormal.Installed) {
        let now = Date()
        var since: [UInt64: Date] = [:]
        for asked in installed.asked {
            let nth = Self.number(asked.nth)
            since[nth] = found[nth] ?? now
        }
        found = since
        let standing = Set(installed.answers)
        answers = answers.filter { standing.contains($0.key) }

        let running = decided { try CapDAGFormal.running(installed) }
        let toGoOn = Set(running.map { Self.number($0.nth) })
        for (nth, greeting) in going where !toGoOn.contains(nth) {
            greeting.stop()
            going[nth] = nil
        }
        for asked in running {
            let nth = Self.number(asked.nth)
            guard going[nth] == nil else { continue }
            guard let cartridge = cartridges[asked.found.place] else { preconditionFailure("BUG: a cartridge is greeted that was not found") }
            let greeting = GoingGreeting()
            going[nth] = greeting
            greet(nth, cartridge, greeting)
        }
        self.installed = installed
    }

    /// The `nth` greeting, on a thread of its own: it waits on its cartridge.
    private func greet(_ nth: UInt64, _ cartridge: ToGreet, _ greeting: GoingGreeting) {
        DispatchQueue.global().asyncAfter(deadline: .now() + greetingPatience) { [weak self] in
            self?.late(nth)
        }
        let limit = self.limit
        Thread { [weak self] in
            let answer = greetCartridge(
                versionDir: cartridge.versionDir, cj: cartridge.cartridge, limit: limit, started: greeting.started)
            greeting.ended()
            self?.answered(nth, answer)
        }.start()
    }

    private func late(_ nth: UInt64) {
        changed.lock()
        defer { changed.unlock() }
        carryOut(decided { try CapDAGFormal.installedLate(Self.together, LungoNat(nth), installed) })
    }

    private func answered(_ nth: UInt64, _ answer: DiscoveredCartridge) {
        changed.lock()
        defer { changed.unlock() }
        // One no longer awaited is of a cartridge that is gone or changed.
        guard let asked = decided({ try CapDAGFormal.awaited(LungoNat(nth), installed) }) else { return }
        answers[asked.found.cartridge] = answer
        carryOut(decided { try CapDAGFormal.answered(Self.together, LungoNat(nth), installed) })
        changed.broadcast()
    }

    /// The files in `folder` as they are, in words that differ when one changes.
    /// What cannot be looked at is left out; the next look differs if that
    /// changes.
    private static func files(in folder: String) -> String {
        guard let paths = FileManager.default.enumerator(atPath: folder) else { return "" }
        var found: [String] = []
        for case let path as String in paths {
            guard let its = paths.fileAttributes, its[.type] as? FileAttributeType != .typeDirectory else { continue }
            let modified = (its[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0
            found.append("\(path.debugDescription) \((its[.size] as? NSNumber)?.uint64Value ?? 0) \(modified)")
        }
        return found.sorted().joined(separator: "\n")
    }
}
