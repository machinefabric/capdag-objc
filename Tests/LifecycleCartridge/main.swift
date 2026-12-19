// A cartridge for the lifecycle tests (CartridgeLifecycleTests): one cap
// reads its input whole, as a host streams a feed into it; the other reads,
// whole, a live feed of the cartridge's own that never ends.

import Bifaci
import Foundation
import Ops

let drainCap = #"cap:in="media:enc=utf8;chunk-stream";test-drain;out="media:void""#
let ticksCap = #"cap:in="media:tick";test-ticks;out="media:void""#

let manifest = #"""
{"name":"LifecycleCartridge","version":"1.0.0","channel":"release","registry_url":null,"description":"A cartridge whose handlers read their input whole","cap_groups":[{"name":"default","caps":[{"urn":"cap:effect=none","title":"Identity","aliases":["identity"],"args":[{"media_urn":"media:","name":"input","required":true,"sources":[{"stdin":"media:"}]}],"outputs":[{"media_urn":"media:","name":"output","output_description":"The input data, unchanged"}]},{"urn":"cap:in=\"media:enc=utf8;chunk-stream\";test-drain;out=\"media:void\"","title":"Drain","aliases":["drain"],"args":[{"media_urn":"media:enc=utf8;chunk-stream","name":"input","required":true,"is_sequence":true,"sources":[{"stdin":"media:enc=utf8;chunk-stream"}]}]},{"urn":"cap:in=\"media:tick\";test-ticks;out=\"media:void\"","title":"Ticks","aliases":["ticks"],"args":[{"media_urn":"media:tick","name":"input","required":true,"is_sequence":true,"streaming":true,"sources":[{"stdin":"media:tick"}]}]}]}]}
"""#

/// An endless feed of the cartridge's own: it runs until a push says the feed
/// is closed.
struct Ticks: LiveFeedProvider {
    let name = "ticks"
    let contentUrn = "media:tick"

    func open(selector: LiveFeedSelector, sink: LiveFeedSink) throws -> StreamMeta? {
        Thread.detachNewThread {
            var index: UInt64 = 0
            while sink.push(LiveFeedItem(payload: Array("tick".utf8), ptsUs: index * 5000, captureTsUs: UInt64(Date().timeIntervalSince1970 * 1_000_000))) {
                index += 1
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
        return nil
    }
}

let runtime = CartridgeRuntime(manifest: Data(manifest.utf8))
runtime.register_op(capUrn: drainCap) { AnyOp(DiscardOp()) }
runtime.register_op(capUrn: ticksCap) { AnyOp(DiscardOp()) }
runtime.registerLiveFeedProvider(pattern: "media:live;ticks", provider: Ticks())
do {
    try runtime.run()
} catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    exit(1)
}
