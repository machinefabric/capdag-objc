import XCTest
import Foundation
@testable import Bifaci

/// Greeting installed cartridges, and whom a crash is blamed on
/// (`DiscoveryGreeting`).
final class DiscoveryGreetingTests: XCTestCase {
    /// Greet until all were heard from, each as soon as it is started, and
    /// answer who was being greeted together at each step. A host dies when it
    /// starts `fatal`: then this answers what it had written down.
    private func greet(
        _ start: DiscoveryGreeting, limit: Int, fatal: String? = nil
    ) -> (together: [[String]], died: DiscoveryGreeting?) {
        var state = start
        var together: [[String]] = []
        while true {
            state = state.starting(limit: limit)
            guard let first = state.greeting.first else { return (together, nil) }
            together.append(state.greeting)
            if let fatal, state.greeting.contains(fatal) {
                // What a crash leaves is what was on disk, read back.
                let written = try! PropertyListEncoder().encode(state)
                return (together, try! PropertyListDecoder().decode(DiscoveryGreeting.self, from: written))
            }
            state = state.heard(first)
        }
    }

    // TEST25072: the cartridges found are greeted side by side, no more than the
    // limit at a time, and suspects after all the others, each alone. One heard
    // from is greeted no more.
    func test25072_suspectsAreGreetedAloneAndAfterTheOthers() {
        let start = DiscoveryGreeting(found: ["a", "s", "b", "c", "t"], suspects: ["s", "t", "gone"])
        XCTAssertEqual(start.alone, ["s", "t"], "one no longer installed is forgotten")
        let (together, died) = greet(start, limit: 2)
        XCTAssertNil(died)
        XCTAssertEqual(together, [["a", "b"], ["b", "c"], ["c"], ["s"], ["t"]])
    }

    // TEST25073: a crash while several are greeted blames none of them, and the
    // next names the one at fault, however many others there are. Those that are
    // well are never quarantined, and once greeted are suspects no longer.
    func test25073_aSecondCrashNamesTheOneAtFault() throws {
        let found = (0..<20).map { "c\($0)" }
        let first = try XCTUnwrap(greet(DiscoveryGreeting(found: found, suspects: []), limit: 8, fatal: "c5").died)
        XCTAssertNil(first.recovery.quarantine, "which of them it was is not known")
        XCTAssertEqual(Set(first.recovery.suspects), Set(first.greeting))
        XCTAssertEqual(first.greeting.count, 8)

        let again = greet(DiscoveryGreeting(found: found, suspects: first.recovery.suspects), limit: 8, fatal: "c5")
        let second = try XCTUnwrap(again.died)
        XCTAssertEqual(second.recovery.quarantine, "c5")
        let heard = Set(again.together.flatMap { $0 }).subtracting(["c5"])
        XCTAssertTrue(heard.isDisjoint(with: second.recovery.suspects), "one that was heard from is no suspect")

        // It is quarantined, and left out of the next scan, which ends well.
        let rest = found.filter { $0 != "c5" }
        let last = greet(DiscoveryGreeting(found: rest, suspects: second.recovery.suspects), limit: 8)
        XCTAssertNil(last.died)
        XCTAssertEqual(Set(last.together.flatMap { $0 }), Set(rest), "every other one is greeted")
    }

    // TEST25079: silent cartridges make room for the next, however many they are,
    // and are under suspicion for as long as they run: a crash beside one blames
    // nobody, and no suspect is greeted beside one.
    func test25079_silentCartridgesHoldNoneBackAndStayUnderSuspicion() {
        var state = DiscoveryGreeting(found: ["q1", "q2", "q3", "good", "s"], suspects: ["s"])
        for silent in [["q1", "q2"], ["q3", "good"]] {
            state = state.starting(limit: 2)
            XCTAssertEqual(state.greeting, silent)
            for name in silent where name != "good" { state = state.late(name) }
        }
        XCTAssertEqual(state.silent, ["q1", "q2", "q3"])
        XCTAssertNil(state.recovery.quarantine, "it may have been any of the four")
        XCTAssertEqual(Set(state.recovery.suspects), ["q1", "q2", "q3", "good", "s"])

        state = state.heard("good")
        for name in ["q1", "q2", "q3"] {
            XCTAssertTrue(state.starting(limit: 2).greeting.isEmpty, "the suspect waits until it is alone")
            state = state.heard(name)
        }
        state = state.starting(limit: 2)
        XCTAssertEqual(state.greeting, ["s"])
        XCTAssertEqual(state.recovery.quarantine, "s")
    }

    // TEST25074: a process that dies before it greets anything loses no suspect.
    func test25074_suspectsAreKeptUntilTheyAreGreeted() {
        let kept = DiscoveryGreeting(suspects: ["s", "t"])
        XCTAssertNil(kept.recovery.quarantine)
        XCTAssertEqual(kept.recovery.suspects, ["s", "t"])
    }
}
