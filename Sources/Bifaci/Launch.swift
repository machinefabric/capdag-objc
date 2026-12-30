import Foundation

/// How a cartridge entry is started.
///
/// A scaffolded Python cartridge is `cartridge.py`, and on Unix its shebang
/// makes it directly executable. Windows has no shebang: `CreateProcess` — and
/// so every language's `exec` — refuses the file outright with
///
/// ```text
/// %1 is not a valid Win32 application
/// ```
///
/// so `capdag dev install` could not read a Python project's manifest, and no
/// scaffolded Python cartridge could be launched on that platform at all.
///
/// This mirror runs on macOS, where the shebang works and nothing here is
/// needed to make a cartridge start. It is here because it is the CONTRACT —
/// how any capdag decides what program a given entry is — and a mirror that
/// answered the question differently would be a mirror that scaffolds projects
/// the others cannot launch. The reference is `capdag-rs/src/bifaci/launch.rs`.
public enum Launch {
    /// How an entry that is a SCRIPT is run, by extension.
    ///
    /// Keyed on the extension rather than on the language, because the callers
    /// that need it have a PATH and not a language: `projectEntry` finds an
    /// entry by looking, and what it finds is a filename.
    public static let interpreters: [String: String] = ["py": "python3", "js": "node"]

    /// What a COMPILED entry is called on this platform.
    ///
    /// A scaffolded Rust cartridge declares `target/release/<name>` and Cargo
    /// writes `target/release/<name>.exe`. Looking for the declared spelling
    /// finds nothing on Windows, so a project that had built perfectly reports
    /// that it has no entry.
    public static var executableSuffix: String {
        #if os(Windows)
        return ".exe"
        #else
        return ""
        #endif
    }

    /// The program that runs `entry`, and the arguments that precede the
    /// entry's own.
    ///
    /// A compiled entry runs itself. A script entry runs under the interpreter
    /// its extension names.
    public static func launcher(_ entry: String) -> (program: String, leading: [String]) {
        let suffix = URL(fileURLWithPath: entry).pathExtension.lowercased()
        guard let interpreter = interpreters[suffix] else {
            return (entry, [])
        }
        return (interpreter, [entry])
    }

    /// Kill a cartridge started only to be asked who it is, and that has not
    /// been waited for, with whatever it started itself, where it leads a process
    /// group of its own.
    static func stopWithItsGroup(_ pid: pid_t) {
        kill(getpgid(pid) == pid ? -pid : pid, SIGKILL)
    }

    /// A `Process` set up to run a cartridge entry with `arguments`, telling
    /// it the level this process's host log listens at: the level it sends
    /// its log at, as LOG frames (CartridgeLog.swift).
    ///
    /// One place, so every caller that starts a cartridge — reading a
    /// manifest, probing its caps, hosting it — starts it the same way. They
    /// did not: each set `executableURL` to the entry itself.
    public static func process(_ entry: String, arguments: [String] = []) -> Process {
        let process = Process()
        process.environment = cartridgeEnvironment()
        let (program, leading) = launcher(entry)
        if leading.isEmpty {
            process.executableURL = URL(fileURLWithPath: program)
        } else {
            // A bare interpreter name is resolved against PATH, which
            // `executableURL` does not do.
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = [program] + leading + arguments
            return process
        }
        process.arguments = arguments
        return process
    }

    /// The variable a host names its own process id in, for each cartridge
    /// it starts. The cartridge's runtime watches that process and, when it
    /// ends, stops as it does when its stdin closes (docs 13.1). A cartridge
    /// run from a command line, with no host, has no such variable and
    /// watches nothing.
    public static let hostPidEnv = "CAPDAG_HOST_PID"

    /// The environment a cartridge is started with: this process's, the
    /// level this host listens at, which the cartridge sends its log at as
    /// LOG frames (CartridgeLog.swift), and this process's id in
    /// `hostPidEnv`.
    static func cartridgeEnvironment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment[cartridgeLogLevelEnv] = CartridgeHost.hostLogLevel.word
        environment[hostPidEnv] = String(getpid())
        return environment
    }

    /// A started cartridge: its process id and this side of its three pipes.
    public struct SpawnedCartridge {
        public let pid: pid_t
        /// This host writes the cartridge's stdin here.
        public let stdin: FileHandle
        /// This host reads the cartridge's stdout here.
        public let stdout: FileHandle
        /// This host reads the cartridge's stderr here.
        public let stderr: FileHandle
    }

    /// Why a cartridge could not be started.
    public enum SpawnError: Error, CustomStringConvertible {
        case spawnFailed(path: String, reason: String)

        public var description: String {
            switch self {
            case let .spawnFailed(path, reason):
                return "posix_spawn failed for \(path): \(reason)"
            }
        }
    }

    /// Start the cartridge at `path` as a host keeps it running:
    ///
    /// - in a process group of its own (`POSIX_SPAWN_SETPGROUP`): a
    ///   terminal's Ctrl-C, Ctrl-\ and hangup go to the terminal's foreground
    ///   group, which is its host's, and reach only the host. The host turns a
    ///   Ctrl-C into the run's stop, which reaches the cartridge through the
    ///   protocol;
    /// - with its stdin, stdout and stderr pipes to this process, never the
    ///   terminal, so a cartridge in a background group is never stopped for
    ///   reading or writing it, and with no other descriptor of this process;
    /// - told this process's id in `hostPidEnv`, which its runtime watches:
    ///   this system has no parent-death signal, and the watch is what ends a
    ///   cartridge whose host was killed.
    public static func spawn(_ path: String) throws -> SpawnedCartridge {
        let inputPipe = Pipe()   // host writes → cartridge reads (stdin)
        let outputPipe = Pipe()  // cartridge writes → host reads (stdout)
        let errorPipe = Pipe()   // cartridge writes → host reads (stderr)

        var pid: pid_t = 0

        // Build argv (null-terminated for posix_spawn)
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup(path), nil]
        defer { argv.compactMap { $0 }.forEach { free($0) } }

        // File actions for pipe redirection
        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        posix_spawn_file_actions_adddup2(&fileActions, inputPipe.fileHandleForReading.fileDescriptor, STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, outputPipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, errorPipe.fileHandleForWriting.fileDescriptor, STDERR_FILENO)

        // The child inherits NOTHING but the three stdio descriptors
        // dup2'd above. The Rust reference gets this for free — every
        // descriptor Rust opens is close-on-exec — and the port must
        // match: without it a cartridge inherits this process's whole
        // descriptor table, which is the relay socket to the engine, the
        // relay listener, and every sibling cartridge's pipes. The
        // consequences are not theoretical (observed 2026-08-22): when
        // the host process died, its orphaned cartridges kept the
        // engine-facing socket open, so the engine never saw EOF, kept
        // the dead host's slot "healthy", and refused every reconnect
        // until the app was restarted; and a sibling holding the write
        // end of another cartridge's stdin means that cartridge never
        // sees EOF when its own host goes away.
        var spawnAttr: posix_spawnattr_t?
        posix_spawnattr_init(&spawnAttr)
        defer { posix_spawnattr_destroy(&spawnAttr) }
        posix_spawnattr_setflags(&spawnAttr, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP))
        // Group 0: a new group, led by the cartridge.
        posix_spawnattr_setpgroup(&spawnAttr, 0)

        let envp: [UnsafeMutablePointer<CChar>?] = cartridgeEnvironment().map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { envp.compactMap { $0 }.forEach { free($0) } }

        let spawnResult = posix_spawn(&pid, path, &fileActions, &spawnAttr, argv, envp)
        guard spawnResult == 0 else {
            throw SpawnError.spawnFailed(path: path, reason: String(cString: strerror(spawnResult)))
        }

        // Close child's ends in parent
        inputPipe.fileHandleForReading.closeFile()
        outputPipe.fileHandleForWriting.closeFile()
        errorPipe.fileHandleForWriting.closeFile()

        return SpawnedCartridge(
            pid: pid,
            stdin: inputPipe.fileHandleForWriting,
            stdout: outputPipe.fileHandleForReading,
            stderr: errorPipe.fileHandleForReading
        )
    }
}
