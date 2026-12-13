import XCTest
@testable import Bifaci
import CapDAG

// =============================================================================
// Dev Tests
//
// Covers TEST7108, TEST7109, TEST7154-7160, TEST7166 and TEST7357 from `dev.rs` in the reference Rust implementation:
// the `capdag dev new` / `capdag dev install` scaffolding and staging path, and the
// local-manifest alias resolution that lets an unpublished cap run.
//
// TEST7153 covers the `installed_at` timestamp format the staging path writes.
// =============================================================================

final class DevTests: XCTestCase {

    private func makeTempDir(_ label: String) throws -> String {
        let dir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("capdag-dev-\(label)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }
        return dir
    }

    // TEST7153: `installed_at` is a real RFC3339 UTC timestamp, at known epoch
    // instants and at the instants that break naive date arithmetic — a leap
    // day, the day after one, and a century year that is NOT a leap year.
    // Emitting a bare epoch count with a `Z` appended would satisfy "some string
    // ending in Z" and satisfy nothing else; every reader and every fixture in
    // the tree treats this field as a parseable timestamp.
    func test7153_installTimestampIsRfc3339Utc() throws {
        let cases: [(Int64, String)] = [
            (0, "1970-01-01T00:00:00Z"),
            (1_000_000_000, "2001-09-09T01:46:40Z"),
            // 2024-02-29 — a leap day in a leap year divisible by 4.
            (1_709_164_800, "2024-02-29T00:00:00Z"),
            // The instant after it: the rollover a naive +1 gets wrong.
            (1_709_251_199, "2024-02-29T23:59:59Z"),
            // 2100-03-01 — 2100 is divisible by 100 but not 400, so it has NO
            // Feb 29. A leap rule of "divisible by 4" lands a day early.
            (4_107_542_400, "2100-03-01T00:00:00Z"),
        ]
        for (secs, want) in cases {
            XCTAssertEqual(formatRFC3339UTC(secs), want, "epoch \(secs)")
        }

        // The live producer emits the same shape, and a plausible present
        // instant — a broken epoch-to-civil conversion typically lands in 1970
        // or the far future rather than producing a malformed string.
        let now = installTimestampNow()
        XCTAssertEqual(now.count, 20, "not RFC3339-shaped: \(now)")
        XCTAssertTrue(now.hasSuffix("Z"), "not UTC-marked: \(now)")
        let year = Int(now.prefix(4))
        XCTAssertNotNil(year, "year is not numeric: \(now)")
        XCTAssertTrue(
            (2020..<2200).contains(year ?? 0),
            "the current year came out as \(year ?? 0): \(now)")
    }

    // TEST7154: EVERY vendored language scaffolds a runnable-shaped project —
    // every declared file exists, no placeholder survives anywhere (contents or
    // paths), the manifest/alias/media URNs are seeded from the project name,
    // and the interpreted languages' entries are executable.
    //
    // Iterating the contract rather than testing one language is the point: a
    // newly vendored language is covered the moment it appears, instead of
    // whenever someone remembers to add a test for it.
    func test7154_scaffoldWritesARunnableProjectInEveryLanguage() throws {
        XCTAssertFalse(
            stubLanguageList().isEmpty,
            "the vendored contract must declare at least one language")
        let parent = try makeTempDir("scaffold")
        let fm = FileManager.default

        for language in stubLanguages {
            let name = "mood-tagger-\(language.id)"
            let project = try scaffoldCartridge(
                name: name, language: language, parentDir: parent)
            XCTAssertEqual(project, (parent as NSString).appendingPathComponent(name))

            var sources = ""
            for file in language.files {
                let dest = (project as NSString)
                    .appendingPathComponent(
                        file.dest.replacingOccurrences(of: stubPlaceholder, with: name))
                var isDirectory: ObjCBool = false
                XCTAssertTrue(
                    fm.fileExists(atPath: dest, isDirectory: &isDirectory)
                        && !isDirectory.boolValue,
                    "\(language.id): declared file \(dest) was not written")
                let body = try String(contentsOfFile: dest, encoding: .utf8)
                XCTAssertFalse(
                    body.contains(stubPlaceholder),
                    "\(language.id): \(dest) still contains the placeholder")
                sources += body

                if file.executable {
                    XCTAssertTrue(
                        fm.isExecutableFile(atPath: dest),
                        "\(language.id): \(dest) is declared executable but is not")
                }
            }

            // The rendered entry path must itself be free of the placeholder —
            // a compiled cartridge's binary is named after the project.
            XCTAssertFalse(
                stubEntry(language, name).contains(stubPlaceholder),
                "\(language.id): the entry path was not rendered")

            // The project name reaches the cap it declares, and the types the
            // cap names are the fabric's, in every language: prose in, a label
            // set out, and no type of the project's own.
            XCTAssertTrue(sources.contains(name), "\(language.id): the project name does not reach the cap")
            for published in ["media:enc=utf8;text=prose", "media:enc=utf8;label-set"] {
                XCTAssertTrue(sources.contains(published), "\(language.id): the cap does not name \(published)")
            }
            XCTAssertFalse(
                sources.contains("\(name)-input") || sources.contains("\(name)-tag"),
                "\(language.id): the cap names a media type of the project's own")
            XCTAssertFalse(
                sources.contains("command="),
                "\(language.id): carries the removed `command=` field")
        }
    }

    // TEST7155: scaffolding rejects a bad name and refuses to overwrite.
    func test7155_scaffoldGuards() throws {
        let parent = try makeTempDir("guards")
        let language = stubLanguages[0]

        XCTAssertThrowsError(
            try scaffoldCartridge(name: "Bad Name", language: language, parentDir: parent)
        ) { error in
            guard case DevError.invalidName = error else {
                return XCTFail("expected invalidName, got \(error)")
            }
        }

        _ = try scaffoldCartridge(name: "greeter", language: language, parentDir: parent)
        XCTAssertThrowsError(
            try scaffoldCartridge(name: "greeter", language: language, parentDir: parent)
        ) { error in
            guard case DevError.alreadyExists = error else {
                return XCTFail("expected alreadyExists, got \(error)")
            }
        }
    }

    /// Write a cartridge entry (a shell script) that prints a canned Manifest on
    /// `manifest`, exercising the capdag-side staging/parsing/resolution without
    /// any language runtime.
    ///
    /// It is written at the PYTHON entry because that is the one language whose
    /// entry is a source file with no build step, so a shell script standing in
    /// for it is discovered by exactly the same path a real project would be.
    @discardableResult
    private func writeStubEntry(
        _ directory: String, name: String, alias: String, capURN: String
    ) throws -> String {
        guard let python = stubLanguage("python") else {
            XCTFail("the contract must cover python")
            throw DevError.io("python missing from the contract")
        }
        let urnJSON = capURN.replacingOccurrences(of: "\"", with: "\\\"")
        // A whole definition: its one argument the cap's input, its one output
        // the cap's `out=`.
        let parsed = try CSCapUrn.fromString(capURN)
        let inSpec = parsed.getInSpec(), outSpec = parsed.getOutSpec()
        let manifest = """
            {"name":"\(name)","version":"0.1.0","channel":"nightly","registry_url":null,\
            "description":"stub","cap_groups":[{"name":"default","caps":[\
            {"urn":"cap:effect=none","title":"Identity","aliases":["identity"],"args":[{"media_urn":"media:","name":"input","required":true,"sources":[{"stdin":"media:"}]}],"outputs":[{"media_urn":"media:","name":"output","output_description":"The input data, unchanged"}]},\
            {"urn":"\(urnJSON)","title":"\(name)","aliases":["\(alias)"],\
            "args":[{"media_urn":"\(inSpec)","name":"input","required":true,"sources":[{"stdin":"\(inSpec)"}]}],\
            "outputs":[{"media_urn":"\(outSpec)","name":"output","output_description":"What it gives"}]}]}]}
            """
        // A PYTHON stand-in, not a bash one. It used to be a bash script named
        // `cartridge.py`, which worked only because the shebang decided what
        // ran it — and the shebang is precisely the mechanism that does not
        // exist on Windows, where such an entry is refused with `%1 is not a
        // valid Win32 application`. The launcher resolves the interpreter from
        // the EXTENSION now, so a file claiming to be Python is run as Python
        // everywhere: this one was handed to python3, which read `if [ "$1" =
        // manifest ]` and answered `SyntaxError: cannot assign to literal`.
        //
        // A stand-in that lied about its language would be testing a path no
        // real cartridge takes.
        //
        // The manifest goes in as a Python string literal. It is JSON, so the
        // only characters needing an escape are the quote and the backslash,
        // and escaping both is what makes this a literal rather than a heredoc
        // the shell would have owned.
        let quoted = manifest
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = """
            #!/usr/bin/env python3
            import sys
            MANIFEST = "\(quoted)"
            if len(sys.argv) > 1 and sys.argv[1] == "manifest":
                sys.stdout.write(MANIFEST)

            """
        let projectName = (directory as NSString).lastPathComponent
        let path = (directory as NSString)
            .appendingPathComponent(stubEntry(python, projectName))
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true)
        try script.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: path)
        try writeFixtureEnvironment(directory)
        return path
    }

    /// Make the project's own environment, as its setup does, without pip: the
    /// stand-in entries import only the standard library. Answers its
    /// interpreter.
    @discardableResult
    private func writeFixtureEnvironment(_ project: String) throws -> String {
        let venv = (project as NSString).appendingPathComponent(stubLanguage("python")!.venv!)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-m", "venv", "--without-pip", venv]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "making the environment \(venv)")
        let interpreter = environmentInterpreter(venv)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: interpreter),
            "the environment has no interpreter at \(interpreter)")
        return interpreter
    }

    // TEST7109: a Python cartridge runs on its project's own environment. A
    // project without one is refused, naming the interpreter it lacks and the
    // commands that make it; with one, its manifest is read on that
    // environment's interpreter, and the install's entry is a launcher, named
    // after the project, that starts the cartridge on it from any directory
    // with nothing on PATH.
    func test7109_aPythonCartridgeRunsOnItsProjectsEnvironment() throws {
        let fm = FileManager.default
        let root = try makeTempDir("environment")
        let project = (root as NSString).appendingPathComponent("tagger")
        try fm.createDirectory(atPath: project, withIntermediateDirectories: true)
        try writeStubEntry(
            project, name: "tagger", alias: "tag",
            capURN: #"cap:tag;in="media:enc=utf8";out="media:enc=utf8;tagged""#)
        let python = stubLanguage("python")!
        let venv = (project as NSString).appendingPathComponent(python.venv!)

        // Without the environment.
        let aside = (root as NSString).appendingPathComponent("aside")
        try fm.moveItem(atPath: venv, toPath: aside)
        XCTAssertThrowsError(try projectEntry(project)) { error in
            guard case DevError.noEnvironment = error else {
                return XCTFail("expected noEnvironment, got \(error)")
            }
            let text = "\(error)"
            XCTAssertTrue(text.contains(environmentInterpreter(venv)), text)
            for step in stubSetup(python) {
                XCTAssertTrue(text.contains(step), "\(step) is not named: \(text)")
            }
        }
        try fm.moveItem(atPath: aside, toPath: venv)

        // With it.
        let entry = try projectEntry(project)
        XCTAssertEqual(entry.interpreter, environmentInterpreter(venv))
        let manifest = try readEntryManifest(entry)
        let versionDir = try stageDevCartridge(
            projectDir: project, manifest: manifest,
            userCartridgeDir: (root as NSString).appendingPathComponent("cartridges"),
            registryVersion: 1, fabricManifestVersion: 7)
        let record = try CartridgeJson.readFromDir(versionDir, folder: .dev)
        XCTAssertEqual(record.entry, "tagger", "the launcher, named after the project, is the entry")

        let elsewhere = (root as NSString).appendingPathComponent("elsewhere")
        try fm.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
        let process = ProjectEntry.startingItself(
            (versionDir as NSString).appendingPathComponent(record.entry)
        ).process(arguments: ["manifest"])
        process.currentDirectoryURL = URL(fileURLWithPath: elsewhere)
        process.environment = ["PATH": ""]
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        let out = stdout.fileHandleForReading.readDataToEndOfFile()
        let err = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, String(decoding: err, as: UTF8.self))
        let answered = try JSONDecoder().decode(Manifest.self, from: out)
        XCTAssertEqual(answered.name, "tagger")
    }

    // TEST7108: a project reached by a path with no name of its own — `.` in
    // the project's directory, as `capdag dev new` says to run `capdag dev
    // install`, or `src/..` — is the project, its name read from the directory
    // the path resolves to.
    func test7108_aProjectReachedByAPathWithNoNameOfItsOwnIsFound() throws {
        let fm = FileManager.default
        let root = try makeTempDir("unnamed-path")
        let python = stubLanguage("python")!
        let project = try scaffoldCartridge(name: "sentiment", language: python, parentDir: root)
        try writeFixtureEnvironment(project)
        try fm.createDirectory(
            atPath: (project as NSString).appendingPathComponent("src"),
            withIntermediateDirectories: true)
        let want = URL(fileURLWithPath: (project as NSString)
            .appendingPathComponent(stubEntry(python, "sentiment"))).resolvingSymlinksInPath().path
        for spelled in [project + "/.", project + "/src/.."] {
            let entry = try projectEntry(spelled)
            XCTAssertEqual(
                URL(fileURLWithPath: entry.path).standardizedFileURL.resolvingSymlinksInPath().path,
                want, "\(spelled) finds the project's own entry")
        }
        let here = fm.currentDirectoryPath
        XCTAssertTrue(fm.changeCurrentDirectoryPath(project))
        defer { _ = fm.changeCurrentDirectoryPath(here) }
        let entry = try projectEntry(".")
        XCTAssertEqual((entry.path as NSString).lastPathComponent, stubEntry(python, "sentiment"))
    }

    // TEST7156: read_entry_manifest + stage_dev_cartridge + find_dev_cap_by_alias
    // round-trip: a stub project installs under dev/v{N}/nightly/<name>/<ver>/,
    // writes a cartridge.json, and its custom cap is resolvable by alias.
    func test7156_devInstallAndFindByAlias() throws {
        let root = try makeTempDir("install")
        let project = (root as NSString).appendingPathComponent("proj")
        try FileManager.default.createDirectory(
            atPath: project, withIntermediateDirectories: true)
        let capURN = #"cap:greet;in="media:enc=utf8";out="media:enc=utf8;greeting""#
        try writeStubEntry(project, name: "greeter", alias: "greet", capURN: capURN)

        let userDir = (root as NSString).appendingPathComponent("cartridges")
        let entry = try projectEntry(project)
        let manifest = try readEntryManifest(entry)
        XCTAssertEqual(manifest.name, "greeter")
        XCTAssertNil(manifest.registryURL)

        let versionDir = try stageDevCartridge(
            projectDir: project,
            manifest: manifest,
            userCartridgeDir: userDir,
            registryVersion: 1,
            fabricManifestVersion: 7)
        XCTAssertTrue(
            versionDir.hasSuffix("dev/v1/nightly/greeter/0.1.0"),
            "staged at an unexpected path: \(versionDir)")
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: (versionDir as NSString).appendingPathComponent("cartridge.json")))
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: (versionDir as NSString)
                    .appendingPathComponent(stubEntry(stubLanguage("python")!, "proj"))))
        // The project's environment is not copied: the installed entry is the
        // launcher that starts it.
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: (versionDir as NSString).appendingPathComponent(".venv")))
        XCTAssertEqual(try CartridgeJson.readFromDir(versionDir, folder: .dev).entry, "proj")

        let found = try findDevCapByAlias(
            userCartridgeDir: userDir, registryVersion: 1, alias: "greet")
        XCTAssertNotNil(found, "the dev cap must be resolvable by its alias")
        XCTAssertEqual(found?.versionDir, versionDir)
        XCTAssertTrue(found?.cap.hasAlias("greet") ?? false)
    }

    // TEST7157: `dev install` refuses a PUBLISHED manifest. `registry_url`
    // non-null means the cartridge belongs to a registry, and staging it under
    // the dev slug would put a published identity in a slot reserved for local
    // work. The refusal names the registry and the command that refused, and
    // says what to do instead.
    func test7157_devInstallRejectsPublishedManifest() throws {
        let root = try makeTempDir("published")
        let project = (root as NSString).appendingPathComponent("proj")
        try FileManager.default.createDirectory(
            atPath: project, withIntermediateDirectories: true)

        let registry = "https://cartridges.machinefabric.com/v1/manifest"
        let manifest = Manifest(
            name: "greeter",
            version: "0.1.0",
            channel: "nightly",
            registryURL: registry,
            description: "published",
            capGroups: [])
        let cartridges = (root as NSString).appendingPathComponent("cartridges")

        XCTAssertThrowsError(
            try stageDevCartridge(
                projectDir: project,
                manifest: manifest,
                userCartridgeDir: cartridges,
                registryVersion: 1,
                fabricManifestVersion: 7)
        ) { error in
            guard case DevError.notDev = error else {
                return XCTFail("expected notDev, got \(error)")
            }
            let text = "\(error)"
            for said in [registry, "`capdag dev install`", "set registry_url to null"] {
                XCTAssertTrue(text.contains(said), "the refusal does not say '\(said)': \(text)")
            }
        }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: cartridges), "nothing was staged")
    }

    // TEST7166: a project with no cartridge entry is refused. The error names
    // the project, every entry that would have been taken — each language's,
    // under the project's name — and the command that makes a project.
    func test7166_aProjectWithNoEntryIsRefusedNamingEachEntryAndDevNew() throws {
        let root = try makeTempDir("noentry")
        let project = (root as NSString).appendingPathComponent("tagger")
        try FileManager.default.createDirectory(
            atPath: project, withIntermediateDirectories: true)

        XCTAssertThrowsError(try projectEntry(project)) { error in
            guard case DevError.noEntry(let named, _) = error else {
                return XCTFail("expected noEntry, got \(error)")
            }
            XCTAssertEqual(named, project)
            let text = "\(error)"
            XCTAssertTrue(text.contains(project), "the project is not named: \(text)")
            for language in stubLanguageList() {
                XCTAssertTrue(
                    text.contains(stubEntry(language, "tagger")),
                    "\(language.display)'s entry is not named: \(text)")
            }
            XCTAssertTrue(text.contains("`capdag dev new`"), text)
        }
    }

    // TEST7158: the fabric-conflict guard — a dev cap whose alias the fabric
    // maps to a DIFFERENT cap is rejected; a brand-new alias, and a dev cap that
    // matches an existing fabric cap exactly, are both accepted.
    func test7158_fabricConflictGuard() throws {
        let alphaURN = #"cap:alpha;in="media:enc=utf8";out="media:enc=utf8;alpha""#
        let alpha = CapDefinition(urn: alphaURN, title: "Alpha", aliases: ["alpha"])

        // The fabric knows exactly one alias: `alpha`.
        let resolve: (String) -> String? = { $0 == "alpha" ? alphaURN : nil }

        // A dev cap claiming `alpha` but with a DIFFERENT URN => conflict.
        let clashing = CapDefinition(
            urn: #"cap:beta;in="media:enc=utf8";out="media:enc=utf8;beta""#,
            title: "Clash",
            aliases: ["alpha"])
        XCTAssertThrowsError(
            try checkNoFabricConflict(resolveAlias: resolve, cap: clashing)
        ) { error in
            guard case DevError.fabricConflict(let alias, _, _) = error else {
                return XCTFail("expected fabricConflict, got \(error)")
            }
            XCTAssertEqual(alias, "alpha", "the error must name the conflicting alias")
        }

        // A brand-new alias the fabric never heard of => fine.
        let fresh = CapDefinition(
            urn: #"cap:gamma;in="media:enc=utf8";out="media:enc=utf8;gamma""#,
            title: "Fresh",
            aliases: ["gamma"])
        XCTAssertNoThrow(try checkNoFabricConflict(resolveAlias: resolve, cap: fresh))

        // The very same fabric cap (same alias => same URN) => not a conflict.
        XCTAssertNoThrow(try checkNoFabricConflict(resolveAlias: resolve, cap: alpha))
    }

    // TEST7357: a dev cap names the fabric's types: one naming a media type
    // the host's fabric publishes no definition of is refused, one line for
    // each such shape naming the cap, the URN and the shape; one naming only
    // published types passes.
    func test7357_aDevCapNamingAnUnpublishedTypeIsRefused() throws {
        let registry = CSFabricRegistry(forTest: ())
        for urn in ["media:enc=utf8;text=prose", "media:enc=utf8;label-set"] {
            try registry.addMediaDef(["urn": urn, "media_type": "text/plain", "title": urn, "version": 1])
        }
        func capOf(_ urn: String) throws -> CSCap {
            try CSCap(urn: CSCapUrn.fromString(urn), title: "Tag", aliases: ["tag"])
        }
        let published = try capOf(#"cap:in="media:enc=utf8;text=prose";out="media:enc=utf8;label-set";tag"#)
        XCTAssertNoThrow(
            try checkMediaPublished(registry: registry, cap: published),
            "a cap naming published types passes")

        let nowhere = try capOf(#"cap:in="media:enc=utf8;nowhere-kind";out="media:enc=utf8;label-set";tag"#)
        XCTAssertThrowsError(try checkMediaPublished(registry: registry, cap: nowhere)) { error in
            guard case DevError.unpublishedMedia(let lines) = error else {
                return XCTFail("a cap naming an unpublished type is refused, got \(error)")
            }
            XCTAssertEqual(lines, [
                "cap '\(nowhere.capUrn.toString())' references media URN 'media:enc=utf8;nowhere-kind', "
                    + "whose shape 'media:enc=utf8;nowhere-kind' is not in manifest v\(registry.manifestVersion)",
            ])
        }
    }

    // TEST7159: a project with two languages' entries is REFUSED, not silently
    // resolved. A project is one cartridge; installing whichever entry sorted
    // first would be a coin flip the developer never sees.
    func test7159_twoEntriesIsAmbiguousNotACoinFlip() throws {
        let root = try makeTempDir("ambiguous")
        let project = (root as NSString).appendingPathComponent("twoheaded")
        try FileManager.default.createDirectory(
            atPath: project, withIntermediateDirectories: true)

        var written = 0
        for language in stubLanguages {
            // stubEntryFile, not stubEntry: a compiled entry is spelled with
            // the platform's executable suffix on disk, and that is the
            // spelling projectEntry looks for. Writing the declared spelling
            // leaves the candidate missing wherever the two differ, so only one
            // of the two entries is found and the ambiguity this test exists to
            // prove never arises.
            let entry = (project as NSString)
                .appendingPathComponent(stubEntryFile(language, "twoheaded"))
            try FileManager.default.createDirectory(
                atPath: (entry as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true)
            try "#!/usr/bin/env bash\n".write(toFile: entry, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: entry)
            written += 1
            if written == 2 { break }
        }
        XCTAssertEqual(written, 2, "the contract must cover at least two languages")

        XCTAssertThrowsError(try projectEntry(project)) { error in
            guard case DevError.ambiguousEntry = error else {
                return XCTFail("expected ambiguousEntry, got \(error)")
            }
        }
    }

    // TEST7160: the vendored stub contract is IDENTICAL to the canonical source.
    //
    // This is the whole promise of `capdag dev new`: the same command from any
    // capdag binary writes the same project. Every mirror's copy is generated
    // from this one source, so a difference here means the reference itself was
    // vendored from a different commit than the stub repo currently holds —
    // which would ship capdags that disagree about what a cartridge looks like,
    // silently.
    func test7160_vendoredStubContractMatchesTheCanonicalSource() throws {
        // Locate the canonical stubs relative to this mirror inside the
        // workspace. Absent (a standalone checkout of capdag-objc), there is
        // nothing to compare against and the vendored copy IS the contract —
        // that is not a skip to hide behind, it is the only meaningful statement
        // available.
        let here = URL(fileURLWithPath: #filePath)  // .../capdag-objc/Tests/BifaciTests/DevTests.swift
        let stubRoot = here
            .deletingLastPathComponent()  // BifaciTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // capdag-objc
            .deletingLastPathComponent()  // machinefabric
            .appendingPathComponent("capdag-stub-cartridges")
        let canonical = stubRoot.appendingPathComponent("stubs.json")
        guard FileManager.default.fileExists(atPath: canonical.path) else {
            throw XCTSkip("canonical stubs not present at \(canonical.path) (standalone checkout)")
        }

        let raw = try Data(contentsOf: canonical)
        guard let contract = try JSONSerialization.jsonObject(with: raw) as? [String: Any],
            let languages = contract["languages"] as? [String: Any]
        else {
            return XCTFail("canonical stubs.json is not the expected object shape")
        }

        XCTAssertEqual(
            contract["contract_version"] as? Int, stubContractVersion,
            "vendored contract version differs from canonical — re-vendor the stubs")
        XCTAssertEqual(contract["placeholder"] as? String, stubPlaceholder)
        XCTAssertEqual(contract["next"] as? [String], stubNext, "vendored next steps differ from canonical")
        XCTAssertEqual(
            languages.count, stubLanguages.count,
            "vendored language count differs from canonical — re-vendor the stubs")

        for vendored in stubLanguages {
            guard let spec = languages[vendored.id] as? [String: Any] else {
                XCTFail("vendored language \(vendored.id) is not in the canonical contract")
                continue
            }
            XCTAssertEqual(spec["entry"] as? String, vendored.entry)
            XCTAssertEqual(spec["venv"] as? String, vendored.venv, vendored.id)
            let setup = spec["setup"] as? [String: [String]]
            XCTAssertEqual(setup?["unix"], vendored.setupUnix, vendored.id)
            XCTAssertEqual(setup?["windows"], vendored.setupWindows, vendored.id)
            guard let declaredFiles = spec["files"] as? [[String: Any]] else {
                XCTFail("\(vendored.id): canonical `files` is not a list of objects")
                continue
            }
            XCTAssertEqual(declaredFiles.count, vendored.files.count, vendored.id)
            for (declared, got) in zip(declaredFiles, vendored.files) {
                guard let source = declared["source"] as? String else {
                    XCTFail("\(vendored.id): a canonical file declares no `source`")
                    continue
                }
                let want = try String(
                    contentsOf: stubRoot.appendingPathComponent(source), encoding: .utf8)
                XCTAssertEqual(got.dest, declared["dest"] as? String)
                XCTAssertEqual(got.executable, declared["executable"] as? Bool)
                assertStubMatches(vendored.id, got.dest, got.contents, want)
            }
        }
    }

    /// The first `N.N.N` in a line, with the range it occupies.
    private func firstTriple(_ line: String) -> ([UInt64], Range<String.Index>)? {
        var index = line.startIndex
        while index < line.endIndex {
            guard line[index].isNumber else {
                index = line.index(after: index)
                continue
            }
            let start = index
            while index < line.endIndex, line[index].isNumber || line[index] == "." {
                index = line.index(after: index)
            }
            let parts = line[start..<index].split(separator: ".", omittingEmptySubsequences: false)
            if parts.count == 3 {
                let numbers = parts.compactMap { UInt64($0) }
                if numbers.count == 3 {
                    return (numbers, start..<index)
                }
            }
        }
        return nil
    }

    /// A line whose dotted triple is a STAMPED version, not contract: one
    /// that names capdag (the dependency pin, in any language's syntax), or
    /// the stub's own version — a manifest's `version = "…"` line, a
    /// CapManifest `version: "…"` / `version="…"` argument, or a bare
    /// positional `"N.N.N",` (the stub repo's release, stamped by the
    /// templates so a scaffolded cartridge carries an accurate version). All
    /// move on every release and none says anything about the stub.
    private func isPinLine(_ line: String) -> Bool {
        let stripped = line.trimmingCharacters(in: .whitespaces)
        if line.contains("capdag") || stripped.hasPrefix("version") { return true }
        var bare = Substring(stripped)
        if bare.hasSuffix(",") { bare = bare.dropLast() }
        let bareLine = String(bare).trimmingCharacters(in: .whitespaces)
        guard bareLine.count >= 2, bareLine.hasPrefix("\""), bareLine.hasSuffix("\""),
              let (_, range) = firstTriple(bareLine) else { return false }
        return range.lowerBound == bareLine.index(after: bareLine.startIndex)
            && range.upperBound == bareLine.index(before: bareLine.endIndex)
    }

    /// Split a stub file into its version pins (in order) and everything
    /// else. Rather than teach this several grammars, the first dotted-triple
    /// on every pin line (see `isPinLine`) IS a pin.
    private func splitPins(_ text: String) -> ([[UInt64]], String) {
        var pins: [[UInt64]] = []
        var kept: [String] = []
        for line in text.components(separatedBy: "\n") {
            var keptLine = line
            if isPinLine(line), let (numbers, range) = firstTriple(line) {
                pins.append(numbers)
                keptLine.replaceSubrange(range, with: "<pin>")
            }
            kept.append(keptLine)
        }
        return (pins, kept.joined(separator: "\n"))
    }

    /// A vendored stub file against the canonical bytes.
    ///
    /// Byte equality, with ONE allowance: the capdag version the stub pins may
    /// be OLDER in the vendored copy than in the canonical one. The canonical
    /// stub is rendered from a template that stamps capdag's current version,
    /// and the vendored copies are snapshots taken when someone last vendored
    /// them — so the two disagree from the moment capdag's version moves, which
    /// is every time it is bumped, and the disagreement says nothing about the
    /// stub CONTRACT.
    ///
    /// An older pin is harmless: it names a release that exists, so a cartridge
    /// scaffolded from it resolves. A NEWER pin is not, because it would name a
    /// version this capdag has not reached, so the comparison is an ordering
    /// and not "ignore the version".
    private func assertStubMatches(
        _ language: String, _ dest: String, _ vendored: String, _ canonical: String
    ) {
        if vendored == canonical { return }
        // HOW the stub reaches capdag is environment, not contract: the
        // dependency line of a language manifest (tag / module version / SwiftPM
        // `from:` — or a path, were one ever rendered) and the comment lines
        // explaining it are stripped before comparing. The VERSION on that line
        // is read first, and the ordering rule below still applies to it.
        let (vendoredPins, vendoredRestRaw) = splitPins(vendored)
        let (canonicalPins, canonicalRestRaw) = splitPins(canonical)
        let vendoredRest = stripCapdagDependencySource(dest, vendoredRestRaw)
        let canonicalRest = stripCapdagDependencySource(dest, canonicalRestRaw)
        XCTAssertEqual(
            vendoredRest, canonicalRest,
            "\(language): vendored \(dest) differs from the canonical bytes in more than the "
                + "capdag dependency source and the stamped version pins — re-vendor the stubs")
        guard !vendoredPins.isEmpty, vendoredPins.count == canonicalPins.count else {
            XCTFail(
                "\(language): vendored \(dest) differs from the canonical bytes and the two "
                    + "sides do not carry the same version pins to explain it — re-vendor the stubs")
            return
        }
        for (vendoredPin, canonicalPin) in zip(vendoredPins, canonicalPins) {
            let vendoredText = vendoredPin.map(String.init).joined(separator: ".")
            let canonicalText = canonicalPin.map(String.init).joined(separator: ".")
            XCTAssertFalse(
                lexicographicallyPrecedes(canonicalPin, vendoredPin),
                "\(language): vendored \(dest) pins \(vendoredText) but the canonical stub is at "
                    + "\(canonicalText) — a stub may lag a release, never precede one")
        }
    }

    /// A manifest line that is the capdag dependency SOURCE: a path, git tag,
    /// module version or SwiftPM `from:` naming capdag.
    private func isCapdagDependencySource(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        return t.contains("capdag") && (
            t.contains("path") || t.contains("git =") || t.contains("tag =")
                || t.contains("url:") || t.contains("from:")
                || t.hasPrefix("require ") || t.hasPrefix("replace "))
    }

    /// Strip the capdag dependency source from a manifest: the dependency
    /// line(s), the comment lines that explain them, and blank lines (the
    /// templates' conditional blocks differ in spacing). Other files untouched.
    private func stripCapdagDependencySource(_ dest: String, _ text: String) -> String {
        guard dest.hasSuffix("Cargo.toml") || dest.hasSuffix("go.mod") || dest.hasSuffix("Package.swift") else {
            return text
        }
        let kept = text.components(separatedBy: "\n").filter { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            return !(t.isEmpty || t.hasPrefix("#") || t.hasPrefix("//") || isCapdagDependencySource(t))
        }
        return kept.joined(separator: "\n") + "\n"
    }

    private func lexicographicallyPrecedes(_ left: [UInt64], _ right: [UInt64]) -> Bool {
        left.lexicographicallyPrecedes(right)
    }

}
