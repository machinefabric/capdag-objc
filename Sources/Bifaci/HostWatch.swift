import Foundation

/// The watch a hosted cartridge keeps on its host (docs 13.1, "When the host
/// goes").
///
/// A host names its process id in `Launch.hostPidEnv` for every cartridge it
/// starts (`Launch.spawn`). The cartridge's runtime watches that process and,
/// when it ends, stops as it does when its stdin closes. That is what ends a
/// cartridge whose host was killed or crashed without closing its stdin
/// cleanly: macOS has no parent-death signal.
///
/// The process is watched with `kqueue` (`EVFILT_PROC`/`NOTE_EXIT`); where
/// the system refuses that (a sandbox), with a poll of the process every
/// second. A cartridge started from a command line has no host and no
/// variable, and watches nothing. (mirrors the reference's
/// `bifaci::host_watch`)
public enum HostWatch {
    /// How often the fallback poll asks whether the host is still running.
    static let pollInterval: TimeInterval = 1

    /// Why the host's process id could not be read.
    public enum HostWatchError: Error, CustomStringConvertible {
        case notAProcessId(String)

        public var description: String {
            switch self {
            case let .notAProcessId(text):
                return "\(Launch.hostPidEnv) must be the host's process id, a positive whole number; it is \"\(text)\""
            }
        }
    }

    /// The host process this cartridge was started by, as `Launch.hostPidEnv`
    /// names it: nil when it names none (a cartridge run from a command line).
    public static func hostPidFromEnvironment() throws -> pid_t? {
        guard let text = ProcessInfo.processInfo.environment[Launch.hostPidEnv] else {
            return nil
        }
        guard let pid = pid_t(text), pid > 0, String(pid) == text else {
            throw HostWatchError.notAProcessId(text)
        }
        return pid
    }

    /// Call `ended` once the process `pid` has ended, from a thread of its
    /// own. A process that has already ended is reported at once.
    public static func watch(pid: pid_t, ended: @escaping @Sendable () -> Void) {
        Thread.detachNewThread {
            if !waitForExitNatively(pid) {
                while processExists(pid) {
                    Thread.sleep(forTimeInterval: pollInterval)
                }
            }
            ended()
        }
    }

    /// Block until `pid` has ended; false when the system offers no way to
    /// wait on it here.
    private static func waitForExitNatively(_ pid: pid_t) -> Bool {
        #if canImport(Darwin)
        let queue = kqueue()
        guard queue >= 0 else { return false }
        defer { close(queue) }
        var change = kevent(
            ident: UInt(pid),
            filter: Int16(EVFILT_PROC),
            flags: UInt16(EV_ADD | EV_ONESHOT),
            fflags: UInt32(NOTE_EXIT),
            data: 0,
            udata: nil
        )
        var event = kevent()
        while true {
            let got = kevent(queue, &change, 1, &event, 1, nil)
            if got > 0 {
                // A registration the kernel refused comes back as an EV_ERROR event.
                if event.flags & UInt16(EV_ERROR) != 0 {
                    return event.data == Int(ESRCH)
                }
                return true
            }
            if got < 0 && errno == EINTR {
                continue
            }
            return got < 0 && errno == ESRCH
        }
        #else
        return false
        #endif
    }

    /// Whether `pid` names a process: one this process may not signal still
    /// exists.
    private static func processExists(_ pid: pid_t) -> Bool {
        if kill(pid, 0) == 0 {
            return true
        }
        return errno != ESRCH
    }
}
