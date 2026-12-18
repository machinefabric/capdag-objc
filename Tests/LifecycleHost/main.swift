// A host for the lifecycle tests (CartridgeLifecycleTests): it starts the
// cartridge its first argument names as every capdag host does
// (`Launch.spawn`), says `ready <pid> [<pid>]` on stdout, and plays the role
// its second argument names.
//
// - interrupted: it lives through SIGINT, and when its stdin ends it says by
//   its exit status whether its cartridge was still running (0) or had ended
//   (1): it alone can tell, since a cartridge that died is its zombie;
// - killed: the cartridge's stdin is held open by another process, so only
//   the backstop can end the cartridge once the test kills this host.

import Bifaci
import Foundation

let arguments = CommandLine.arguments
guard arguments.count == 3 else {
    FileHandle.standardError.write(Data("usage: capdag-lifecycle-host <cartridge> interrupted|killed\n".utf8))
    exit(2)
}
let spawned = try Launch.spawn(arguments[1])

switch arguments[2] {
case "interrupted":
    // A handler, not SIG_IGN, which the cartridge would inherit.
    signal(SIGINT) { _ in }
    print("ready \(spawned.pid)")
    fflush(stdout)
    _ = FileHandle.standardInput.readDataToEndOfFile()
    var status: Int32 = 0
    if waitpid(spawned.pid, &status, WNOHANG) == spawned.pid {
        FileHandle.standardError.write(Data("the cartridge ended while its host ran: \(status)\n".utf8))
        exit(1)
    }
    kill(spawned.pid, SIGKILL)
    _ = waitpid(spawned.pid, &status, 0)
    exit(0)
case "killed":
    let holder = Process()
    holder.executableURL = URL(fileURLWithPath: "/bin/sleep")
    holder.arguments = ["120"]
    holder.standardInput = spawned.stdin
    try holder.run()
    print("ready \(spawned.pid) \(holder.processIdentifier)")
    fflush(stdout)
    Thread.sleep(forTimeInterval: 120)
    exit(0)
default:
    FileHandle.standardError.write(Data("no host role \(arguments[2])\n".utf8))
    exit(2)
}
