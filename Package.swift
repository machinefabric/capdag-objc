// swift-tools-version: 6.0
// version: 1.815.149
import PackageDescription

let package = Package(
    name: "capdag-objc",
    platforms: [
        .macOS(.v13),
        .iOS(.v16)
    ],
    products: [
        .library(
            name: "CapDAG",
            targets: ["CapDAG"]),
        .library(
            name: "Bifaci",
            targets: ["Bifaci"]),
        .library(
            name: "LLM",
            targets: ["LLM"]),
        // Every capdag mirror ships the CLI: `capdag dev new` is how a cartridge
        // project comes into existence, and each mirror must create the same one.
        .executable(
            name: "capdag",
            targets: ["capdag-cli"]),
    ],
    dependencies: [
        .package(url: "https://github.com/machinefabric/tagged-urn-objc.git", exact: "1.170.0"),
        // The runtime the code generated from ../formal runs on, at exactly the lungo release
        // that generated it.
        .package(url: "https://github.com/machinefabric/lungo-swift.git", exact: "1.138.192"),
        .package(url: "https://github.com/jowharshamshiri/ops-objc.git", from: "2.0.0"),
        .package(url: "https://github.com/unrelentingtech/SwiftCBOR.git", from: "0.4.7"),
        .package(url: "https://github.com/Bouke/Glob.git", from: "1.0.0"),
    ],
    targets: [
        // Dispatch, acceptance, equivalence and specificity are decided by the program generated
        // from the proved model in ../formal (see ../lungo.toml): its C API, which the
        // Objective-C calls, and its Swift API. Its URNs are tagged-urn's model values, so
        // tagged-urn-objc is pinned exactly: its model must have the layout this program was
        // generated against.
        .target(
            name: "CapDAGFormalProgram",
            dependencies: [.product(name: "LungoKit", package: "lungo-swift")],
            path: "Formal/CapDAGFormalProgram",
            cSettings: [.headerSearchPath("program")]
        ),
        .target(
            name: "CapDAGFormal",
            dependencies: [
                "CapDAGFormalProgram",
                .product(name: "LungoKit", package: "lungo-swift"),
                .product(name: "TaggedUrnFormal", package: "tagged-urn-objc"),
            ],
            path: "Formal/CapDAGFormal"
        ),
        .target(
            name: "CapDAG",
            dependencies: [
                "CapDAGFormalProgram",
                .product(name: "TaggedUrn", package: "tagged-urn-objc"),
            ],
            path: "Sources/CapDAG",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("Foundation"),
                .linkedFramework("Security")
            ]
        ),
        // The wire protocol's state machines — flow control, frame order, a
        // request's lifecycle, pool admission — are decided by the same
        // generated program, through its Swift API.
        .target(
            name: "Bifaci",
            dependencies: [
                "CapDAG",
                "CapDAGFormal",
                .product(name: "LungoKit", package: "lungo-swift"),
                .product(name: "Ops", package: "ops-objc"),
                .product(name: "SwiftCBOR", package: "SwiftCBOR"),
                .product(name: "Glob", package: "Glob"),
            ],
            path: "Sources/Bifaci"
        ),
        // Talking to a language model. Prompt preparation lives here because
        // it is decided from the dim profile `cap:download-model` returns, and
        // that profile is capdag's own — so the two cannot version apart.
        //
        // This was `capdag-cartridge-sdk-objc`, a separate package. Its cap
        // collection was never about language models and did not come here:
        // `CSCartridgeCaps` sits beside `CSCap` in the CapDAG target.
        .target(
            name: "LLM",
            dependencies: ["CapDAG"],
            path: "Sources/LLM"
        ),
        .executableTarget(
            name: "capdag-cli",
            dependencies: ["Bifaci", "CapDAG"],
            path: "Sources/capdag-cli"
        ),
        // A cartridge for the host's tests: its one cap ends the process as a
        // native library's abort would (BifaciTests' CartridgeLogTests).
        .executableTarget(
            name: "capdag-dying-cartridge",
            dependencies: ["Bifaci", .product(name: "Ops", package: "ops-objc")],
            path: "Tests/DyingCartridge"
        ),
        // A cartridge whose handlers read their input whole, and a host that
        // starts it as every capdag host does, for the lifecycle tests
        // (CartridgeLifecycleTests).
        .executableTarget(
            name: "capdag-lifecycle-cartridge",
            dependencies: ["Bifaci", .product(name: "Ops", package: "ops-objc")],
            path: "Tests/LifecycleCartridge"
        ),
        .executableTarget(
            name: "capdag-lifecycle-host",
            dependencies: ["Bifaci"],
            path: "Tests/LifecycleHost"
        ),
        .testTarget(
            name: "CapDAGTests",
            dependencies: [
                "CapDAG",
                .product(name: "TaggedUrn", package: "tagged-urn-objc"),
            ]),
        // Swift tests for the ObjC CapDAG target, in their own target because
        // SwiftPM will not mix languages in one: CapDAGTests is `.m` files.
        .testTarget(
            name: "CapDAGSwiftTests",
            dependencies: ["CapDAG"]),
        // What is proved of the model's functions, read from its Swift API.
        .testTarget(
            name: "CapDAGFormalTests",
            dependencies: ["CapDAGFormal"]),
        .testTarget(
            name: "LLMTests",
            dependencies: ["LLM"]),
        .testTarget(
            name: "BifaciTests",
            dependencies: [
                "Bifaci",
                "CapDAG",
                "capdag-dying-cartridge",
                "capdag-lifecycle-cartridge",
                "capdag-lifecycle-host",
                .product(name: "Ops", package: "ops-objc"),
                .product(name: "SwiftCBOR", package: "SwiftCBOR"),
            ]),
    ]
)
