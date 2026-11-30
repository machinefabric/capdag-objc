// A cartridge for the host's tests: its one cap ends the process as a native
// library's abort would, saying so on stderr — what a host quotes when a
// cartridge dies (CartridgeLogTests, TEST8086).

import Bifaci
import Foundation
import Ops

let dieCap = "cap:in=media:;test-die;out=media:"

let manifest = """
{"name":"dier","version":"1.0.0","channel":"release","registry_url":null,"description":"A cartridge that dies","cap_groups":[{"name":"default","caps":[{"urn":"cap:effect=none","title":"Identity","aliases":["identity"],"args":[{"media_urn":"media:","name":"input","required":true,"sources":[{"stdin":"media:"}]}],"outputs":[{"media_urn":"media:","name":"output","output_description":"The input data, unchanged"}]},{"urn":"\(dieCap)","title":"Die","aliases":["die"],"args":[{"media_urn":"media:","name":"input","required":true,"sources":[{"stdin":"media:"}]}],"outputs":[{"media_urn":"media:","name":"output","output_description":"Nothing: it dies"}]}]}]}
"""

final class DieOp: Op, @unchecked Sendable {
    typealias Output = Void
    func perform(dry: DryContext, wet: WetContext) async throws {
        FileHandle.standardError.write(Data("the native library aborted\n".utf8))
        exit(101)
    }
    func metadata() -> OpMetadata { OpMetadata.builder("DieOp").build() }
}

let runtime = CartridgeRuntime(manifest: Data(manifest.utf8))
runtime.register_op(capUrn: dieCap) { AnyOp(DieOp()) }
do {
    try runtime.run()
} catch {
    exit(1)
}
