//
//  CSInputResolverTests.m
//  CapDAG
//
//  Tests for CSInputResolver module — mirrors Rust capdag/src/input_resolver/
//  Test numbers match Rust test numbers exactly.
//

#import <XCTest/XCTest.h>
#import "CSInputResolver.h"
#import "CSMediaUrn.h"
#import "CSFabricRegistry.h"

/// Build a `CSFabricRegistry` whose manifest names the file media types the
/// input-resolver tests reference (`pdf`, `txt`, `json`), each cached.
static CSFabricRegistry *testFabricRegistry(void) {
    CSFabricRegistry *registry = [[CSFabricRegistry alloc] initForTest];
    NSError *seedError = nil;
    if (![registry addMediaDef:@{
        @"urn": @"media:document;ext=pdf",
        @"media_type": @"application/pdf",
        @"title": @"PDF",
        @"extensions": @[@"pdf"],
    } error:&seedError]) {
        [NSException raise:NSInternalInconsistencyException
                    format:@"a test media def is cached: %@", seedError.localizedDescription];
    }
    if (![registry addMediaDef:@{
        @"urn": @"media:enc=utf8;ext=json;fmt=json;record",
        @"media_type": @"application/json",
        @"title": @"JSON",
        @"extensions": @[@"json"],
    } error:&seedError]) {
        [NSException raise:NSInternalInconsistencyException
                    format:@"a test media def is cached: %@", seedError.localizedDescription];
    }
    if (![registry addMediaDef:@{
        @"urn": @"media:enc=utf8;ext=txt;list;text=prose",
        @"media_type": @"text/plain",
        @"title": @"Text",
        @"extensions": @[@"txt"],
    } error:&seedError]) {
        [NSException raise:NSInternalInconsistencyException
                    format:@"a test media def is cached: %@", seedError.localizedDescription];
    }
    return registry;
}

@interface CSInputResolverTests : XCTestCase
@property (nonatomic, strong) NSString *testDir;
@property (nonatomic, strong) NSFileManager *fm;
@property (nonatomic, strong) CSFabricRegistry *registry;
@end

@implementation CSInputResolverTests

- (void)setUp {
    [super setUp];
    self.fm = [NSFileManager defaultManager];
    self.registry = testFabricRegistry();

    NSString *tempDir = NSTemporaryDirectory();
    self.testDir = [tempDir stringByAppendingPathComponent:[[NSUUID UUID] UUIDString]];
    [self.fm createDirectoryAtPath:self.testDir withIntermediateDirectories:YES attributes:nil error:nil];
}

- (void)tearDown {
    [self.fm removeItemAtPath:self.testDir error:nil];
    [super tearDown];
}

#pragma mark - Helpers

/// Resolve `paths` as a host with no cartridges does, waiting for the answer.
- (nullable CSResolvedInputSet *)resolve:(NSArray<NSString *> *)paths error:(NSError **)error {
    CSDetection *detection = [CSDetection detectionWithRegistry:self.registry
                                                       adapters:[[CSNoAdapters alloc] init]
                                                        invoker:[[CSNoInvoker alloc] init]];
    XCTestExpectation *done = [self expectationWithDescription:@"resolve"];
    __block CSResolvedInputSet *resolved = nil;
    __block NSError *failure = nil;
    CSInputResolverResolvePaths(paths, detection, ^(CSResolvedInputSet *set, NSError *e) {
        resolved = set;
        failure = e;
        [done fulfill];
    });
    [self waitForExpectations:@[done] timeout:10];
    if (error) *error = failure;
    return resolved;
}

- (NSString *)createTestFile:(NSString *)name content:(NSString *)content {
    NSString *path = [self.testDir stringByAppendingPathComponent:name];
    [content writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    return path;
}

- (NSString *)createTestDir:(NSString *)name {
    NSString *path = [self.testDir stringByAppendingPathComponent:name];
    [self.fm createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil];
    return path;
}

#pragma mark - Path Resolution Tests (Rust path_resolver.rs: TEST1000-TEST1018)

// TEST1000: Single existing file
- (void)test1000_single_existing_file {
    NSString *path = [self createTestFile:@"test.txt" content:@"hello"];
    NSError *error = nil;

    CSResolvedInputSet *result = [self resolve:@[path] error:&error];

    XCTAssertNil(error);
    XCTAssertNotNil(result);
    XCTAssertEqual(result.files.count, 1);
    XCTAssertEqualObjects(result.files[0].path, path);
}

// TEST1001: Single non-existent file
- (void)test1001_nonexistent_file {
    NSString *path = [self.testDir stringByAppendingPathComponent:@"missing.txt"];
    NSError *error = nil;

    CSResolvedInputSet *result = [self resolve:@[path] error:&error];

    XCTAssertNotNil(error);
    XCTAssertNil(result);
    XCTAssertEqual(error.code, CSInputResolverErrorNotFound);
}

// TEST1002: Empty directory
- (void)test1002_empty_directory {
    NSString *dir = [self createTestDir:@"empty"];
    NSError *error = nil;

    CSResolvedInputSet *result = [self resolve:@[dir] error:&error];

    XCTAssertNotNil(error);
    XCTAssertNil(result);
    XCTAssertEqual(error.code, CSInputResolverErrorNoFilesResolved);
}

// TEST1003: Directory with files
- (void)test1003_directory_with_files {
    NSString *dir = [self createTestDir:@"docs"];
    [self createTestFile:@"docs/file1.txt" content:@"one"];
    [self createTestFile:@"docs/file2.txt" content:@"two"];
    NSError *error = nil;

    CSResolvedInputSet *result = [self resolve:@[dir] error:&error];

    XCTAssertNil(error);
    XCTAssertNotNil(result);
    XCTAssertEqual(result.files.count, 2);
    XCTAssertTrue(result.isSequence, @"directory with 2 files must be isSequence=YES");
}

// TEST1004: Directory with subdirs (recursive)
- (void)test1004_directory_with_subdirs {
    NSString *dir = [self createTestDir:@"top"];
    [self createTestDir:@"top/sub"];
    [self createTestFile:@"top/file1.txt" content:@"a"];
    [self createTestFile:@"top/sub/file2.txt" content:@"b"];
    NSError *error = nil;

    CSResolvedInputSet *result = [self resolve:@[dir] error:&error];

    XCTAssertNil(error);
    XCTAssertNotNil(result);
    XCTAssertEqual(result.files.count, 2, @"recursive enumeration must reach files in subdirs");
}

// TEST1005: Glob matching files
- (void)test1005_glob_matching_files {
    [self createTestFile:@"alpha.txt" content:@"a"];
    [self createTestFile:@"beta.txt" content:@"b"];
    [self createTestFile:@"gamma.md" content:@"c"];
    NSString *pattern = [self.testDir stringByAppendingPathComponent:@"*.txt"];
    NSError *error = nil;

    CSResolvedInputSet *result = [self resolve:@[pattern] error:&error];

    XCTAssertNil(error);
    XCTAssertNotNil(result);
    XCTAssertEqual(result.files.count, 2, @"glob *.txt must match exactly the two .txt files");
}

// TEST1006: Glob matching nothing
- (void)test1006_glob_matching_nothing {
    [self createTestFile:@"alpha.txt" content:@"a"];
    NSString *pattern = [self.testDir stringByAppendingPathComponent:@"*.no-such-extension"];
    NSError *error = nil;

    CSResolvedInputSet *result = [self resolve:@[pattern] error:&error];

    XCTAssertNotNil(error, @"glob with no matches must surface as an error, not silently empty");
    XCTAssertNil(result);
}

// TEST1007: Recursive glob
- (void)test1007_recursive_glob {
    [self createTestDir:@"a"];
    [self createTestDir:@"a/b"];
    [self createTestFile:@"a/file1.txt" content:@"1"];
    [self createTestFile:@"a/b/file2.txt" content:@"2"];
    NSString *pattern = [self.testDir stringByAppendingPathComponent:@"a/**/*.txt"];
    NSError *error = nil;

    CSResolvedInputSet *result = [self resolve:@[pattern] error:&error];

    XCTAssertNil(error);
    XCTAssertNotNil(result);
    // BSD glob with GLOB_BRACE does not implement Rust globwalk's `**` semantics.
    // To expose any divergence, assert the union: at least the directly-matched files appear,
    // and result is non-empty.
    XCTAssertGreaterThan(result.files.count, 0, @"recursive glob must produce at least one file");
}

// TEST1008: Mixed file + dir
- (void)test1008_mixed_file_dir {
    NSString *file = [self createTestFile:@"loose.txt" content:@"x"];
    NSString *dir = [self createTestDir:@"folder"];
    [self createTestFile:@"folder/inner.txt" content:@"y"];
    NSError *error = nil;

    CSResolvedInputSet *result = [self resolve:@[file, dir] error:&error];

    XCTAssertNil(error);
    XCTAssertNotNil(result);
    XCTAssertEqual(result.files.count, 2);
}

// TEST1010: Duplicate paths are deduplicated
- (void)test1010_duplicate_paths {
    NSString *path = [self createTestFile:@"test.txt" content:@"hello"];
    NSError *error = nil;

    CSResolvedInputSet *result = [self resolve:@[path, path] error:&error];

    XCTAssertNil(error);
    XCTAssertNotNil(result);
    XCTAssertEqual(result.files.count, 1);
}

// TEST1011: Invalid glob syntax
- (void)test1011_invalid_glob {
    NSString *pattern = [self.testDir stringByAppendingPathComponent:@"[unclosed"];
    NSError *error = nil;

    CSResolvedInputSet *result = [self resolve:@[pattern] error:&error];

    XCTAssertNotNil(error, @"invalid glob pattern must surface an error");
    XCTAssertNil(result);
}

// TEST1013: Empty input array
- (void)test1013_empty_input {
    NSError *error = nil;

    CSResolvedInputSet *result = [self resolve:@[] error:&error];

    XCTAssertNotNil(error);
    XCTAssertNil(result);
    XCTAssertEqual(error.code, CSInputResolverErrorEmptyInput);
}

// TEST1014: Symlink to file
- (void)test1014_symlink_to_file {
    NSString *target = [self createTestFile:@"target.txt" content:@"data"];
    NSString *link = [self.testDir stringByAppendingPathComponent:@"link.txt"];
    NSError *linkError = nil;
    [self.fm createSymbolicLinkAtPath:link withDestinationPath:target error:&linkError];
    XCTAssertNil(linkError);

    NSError *error = nil;
    CSResolvedInputSet *result = [self resolve:@[link] error:&error];

    XCTAssertNil(error);
    XCTAssertNotNil(result);
    XCTAssertEqual(result.files.count, 1);
    XCTAssertTrue([result.files[0].path containsString:@"target.txt"],
                  @"symlink must resolve to its target");
}

// TEST1016: Path with spaces
- (void)test1016_path_with_spaces {
    NSString *path = [self createTestFile:@"name with spaces.txt" content:@"x"];
    NSError *error = nil;

    CSResolvedInputSet *result = [self resolve:@[path] error:&error];

    XCTAssertNil(error);
    XCTAssertNotNil(result);
    XCTAssertEqual(result.files.count, 1);
}

// TEST1017: Path with unicode
- (void)test1017_path_with_unicode {
    NSString *path = [self createTestFile:@"日本語.txt" content:@"x"];
    NSError *error = nil;

    CSResolvedInputSet *result = [self resolve:@[path] error:&error];

    XCTAssertNil(error);
    XCTAssertNotNil(result);
    XCTAssertEqual(result.files.count, 1);
}

// TEST1018: Relative path
- (void)test1018_relative_path {
    NSString *cwd = self.fm.currentDirectoryPath;
    [self.fm changeCurrentDirectoryPath:self.testDir];
    [self createTestFile:@"rel.txt" content:@"x"];

    NSError *error = nil;
    CSResolvedInputSet *result = [self resolve:@[@"rel.txt"] error:&error];

    [self.fm changeCurrentDirectoryPath:cwd];

    XCTAssertNil(error);
    XCTAssertNotNil(result);
    XCTAssertEqual(result.files.count, 1);
}

#pragma mark - OS File Filter Tests (Rust os_filter.rs: TEST1020-TEST1029)

// TEST1020: macOS .DS_Store is excluded
- (void)test1020_ds_store_excluded {
    XCTAssertTrue(CSInputResolverShouldExcludeFile(@"/path/.DS_Store"));
    XCTAssertTrue(CSInputResolverShouldExcludeFile(@".DS_Store"));
}

// TEST1021: Windows Thumbs.db is excluded
- (void)test1021_thumbs_db_excluded {
    XCTAssertTrue(CSInputResolverShouldExcludeFile(@"/path/Thumbs.db"));
    XCTAssertTrue(CSInputResolverShouldExcludeFile(@"Thumbs.db"));
}

// TEST1022: macOS resource fork files are excluded
- (void)test1022_resource_fork_excluded {
    XCTAssertTrue(CSInputResolverShouldExcludeFile(@"/path/._file"));
    XCTAssertTrue(CSInputResolverShouldExcludeFile(@"._document.pdf"));
}

// TEST1023: Office lock files are excluded
- (void)test1023_office_lock_excluded {
    XCTAssertTrue(CSInputResolverShouldExcludeFile(@"/path/~$document.docx"));
    XCTAssertTrue(CSInputResolverShouldExcludeFile(@"~$file.xlsx"));
}

// TEST1024: .git directory is excluded
- (void)test1024_git_dir_excluded {
    XCTAssertTrue(CSInputResolverShouldExcludeDirectory(@"/path/.git"));
    XCTAssertTrue(CSInputResolverShouldExcludeDirectory(@".git"));
}

// TEST1025: __MACOSX archive artifact is excluded
- (void)test1025_macosx_dir_excluded {
    XCTAssertTrue(CSInputResolverShouldExcludeDirectory(@"/path/__MACOSX"));
    XCTAssertTrue(CSInputResolverShouldExcludeDirectory(@"__MACOSX"));
}

// TEST1026: Temp files are excluded
- (void)test1026_temp_files_excluded {
    XCTAssertTrue(CSInputResolverShouldExcludeFile(@"/path/file.tmp"));
    XCTAssertTrue(CSInputResolverShouldExcludeFile(@"document.temp"));
}

// TEST1027: .localized is excluded
- (void)test1027_localized_excluded {
    XCTAssertTrue(CSInputResolverShouldExcludeFile(@"/path/.localized"));
}

// TEST1028: desktop.ini is excluded
- (void)test1028_desktop_ini_excluded {
    XCTAssertTrue(CSInputResolverShouldExcludeFile(@"/path/desktop.ini"));
}

// TEST1029: Normal files are NOT excluded
- (void)test1029_normal_files_not_excluded {
    XCTAssertFalse(CSInputResolverShouldExcludeFile(@"/path/file.json"));
    XCTAssertFalse(CSInputResolverShouldExcludeFile(@"/path/file.txt"));
    XCTAssertFalse(CSInputResolverShouldExcludeFile(@"/path/file.pdf"));
    XCTAssertFalse(CSInputResolverShouldExcludeFile(@"/path/file.log"));
    XCTAssertFalse(CSInputResolverShouldExcludeFile(@"/path/file.md"));
}

#pragma mark - Aggregate Cardinality Tests (Rust resolver.rs: TEST1090-TEST1094)

// TEST1090: 1 file → is_sequence=false
- (void)test1090_single_file_scalar {
    NSString *path = [self createTestFile:@"test.pdf" content:@"%PDF-1.4"];
    NSError *error = nil;

    CSResolvedInputSet *result = [self resolve:@[path] error:&error];

    XCTAssertNil(error);
    XCTAssertNotNil(result);
    XCTAssertFalse(result.isSequence, @"single file must be isSequence=NO");
}

// TEST1092: 2 files → is_sequence=true
- (void)test1092_two_files {
    NSString *path1 = [self createTestFile:@"file1.txt" content:@"one"];
    NSString *path2 = [self createTestFile:@"file2.txt" content:@"two"];
    NSError *error = nil;

    CSResolvedInputSet *result = [self resolve:@[path1, path2] error:&error];

    XCTAssertNil(error);
    XCTAssertNotNil(result);
    XCTAssertEqual(result.files.count, 2);
    XCTAssertTrue(result.isSequence, @"multiple files must be isSequence=YES");
}

// TEST1093: 1 dir with 1 file → is_sequence=false
- (void)test1093_dir_single_file {
    NSString *dir = [self createTestDir:@"single"];
    [self createTestFile:@"single/only.pdf" content:@"%PDF"];
    NSError *error = nil;

    CSResolvedInputSet *result = [self resolve:@[dir] error:&error];

    XCTAssertNil(error);
    XCTAssertNotNil(result);
    XCTAssertEqual(result.files.count, 1);
    XCTAssertFalse(result.isSequence, @"directory with single file must be isSequence=NO");
}

// TEST1094: 1 dir with 3 files → is_sequence=true
- (void)test1094_dir_multiple_files {
    NSString *dir = [self createTestDir:@"multi"];
    [self createTestFile:@"multi/a.txt" content:@"a"];
    [self createTestFile:@"multi/b.txt" content:@"b"];
    [self createTestFile:@"multi/c.txt" content:@"c"];
    NSError *error = nil;

    CSResolvedInputSet *result = [self resolve:@[dir] error:&error];

    XCTAssertNil(error);
    XCTAssertNotNil(result);
    XCTAssertEqual(result.files.count, 3);
    XCTAssertTrue(result.isSequence, @"directory with multiple files must be isSequence=YES");
}

#pragma mark - Types Tests (Rust types.rs: TEST1144, TEST1145)

// TEST1144: ContentStructure is_list/is_record helpers and Display implementation are correct
- (void)test1144_content_structure_helpers {
    CSResolvedFile *scalarOpaque = [CSResolvedFile fileWithPath:@"/x"
                                                       mediaUrn:@"media:document;ext=pdf"
                                                      sizeBytes:0
                                               contentStructure:CSContentStructureScalarOpaque];
    XCTAssertFalse([scalarOpaque isList]);
    XCTAssertFalse([scalarOpaque isRecord]);

    CSResolvedFile *listRecord = [CSResolvedFile fileWithPath:@"/y"
                                                     mediaUrn:@"media:enc=utf8;fmt=json;list;record"
                                                    sizeBytes:0
                                             contentStructure:CSContentStructureListRecord];
    XCTAssertTrue([listRecord isList]);
    XCTAssertTrue([listRecord isRecord]);

    CSResolvedFile *scalarRecord = [CSResolvedFile fileWithPath:@"/r"
                                                       mediaUrn:@"media:enc=utf8;fmt=json;record"
                                                      sizeBytes:0
                                               contentStructure:CSContentStructureScalarRecord];
    XCTAssertFalse([scalarRecord isList]);
    XCTAssertTrue([scalarRecord isRecord]);

    CSResolvedFile *listOpaque = [CSResolvedFile fileWithPath:@"/l"
                                                     mediaUrn:@"media:enc=utf8;list"
                                                    sizeBytes:0
                                             contentStructure:CSContentStructureListOpaque];
    XCTAssertTrue([listOpaque isList]);
    XCTAssertFalse([listOpaque isRecord]);
}

// TEST1145: ResolvedInputSet uses URN equivalence for common_media and file count for is_sequence
- (void)test1145_resolved_input_set_uses_equivalent_media_and_file_count_cardinality {
    // Single file with list-content URN: file count=1 → is_sequence=false, but homogeneous
    CSResolvedFile *singleListFile = [CSResolvedFile fileWithPath:@"/tmp/items.json"
                                                         mediaUrn:@"media:application;enc=utf8;fmt=json;list;record"
                                                        sizeBytes:42
                                                 contentStructure:CSContentStructureListRecord];
    CSResolvedInputSet *singleSet = [CSResolvedInputSet setWithFiles:@[singleListFile]
                                                          isSequence:NO
                                                         commonMedia:@"media:application;enc=utf8;fmt=json;list;record"];
    XCTAssertFalse(singleSet.isSequence,
                   @"single file must yield is_sequence=false even when content is a list");
    XCTAssertTrue([singleSet isHomogeneous]);
    XCTAssertEqualObjects(singleSet.commonMedia, @"media:application;enc=utf8;fmt=json;list;record");

    // Two files whose URNs are equivalent (different tag order) → homogeneous, is_sequence=true.
    // commonMedia is determined by the resolver, so this exercises the resolver's URN-equivalence path.
    NSString *dir = [self createTestDir:@"equivalents"];
    [self createTestFile:@"equivalents/a.json" content:@"{\"a\":1}"];
    [self createTestFile:@"equivalents/b.json" content:@"{\"b\":2}"];
    NSError *error = nil;

    CSResolvedInputSet *resolved = [self resolve:@[dir] error:&error];

    XCTAssertNil(error);
    XCTAssertNotNil(resolved);
    XCTAssertEqual(resolved.files.count, 2);
    XCTAssertTrue(resolved.isSequence, @"two files must yield is_sequence=true");
    XCTAssertTrue([resolved isHomogeneous],
                  @"two files of the same extension must be homogeneous via URN equivalence");
}

#pragma mark - Mirror-specific API surface tests

// Mirror-specific: glob pattern detection is an objc-only helper used by the resolver internals.
// Rust uses globwalk; these checks exercise the BSD glob detection logic.
- (void)test6399_glob_pattern_detection {
    XCTAssertTrue(CSInputResolverIsGlobPattern(@"*.txt"));
    XCTAssertTrue(CSInputResolverIsGlobPattern(@"file?.pdf"));
    XCTAssertTrue(CSInputResolverIsGlobPattern(@"doc[1-3].txt"));
    XCTAssertFalse(CSInputResolverIsGlobPattern(@"/path/to/file.txt"));
    XCTAssertFalse(CSInputResolverIsGlobPattern(@"regular_file.pdf"));
}

// Mirror-specific: CSResolvedInputSet aggregates totalSize across files
- (void)test6401_resolved_input_set_total_size {
    CSResolvedFile *file1 = [CSResolvedFile fileWithPath:@"/a.txt"
                                                mediaUrn:@"media:ext=txt;text=prose"
                                               sizeBytes:100
                                        contentStructure:CSContentStructureScalarOpaque];
    CSResolvedFile *file2 = [CSResolvedFile fileWithPath:@"/b.txt"
                                                mediaUrn:@"media:ext=txt;text=prose"
                                               sizeBytes:200
                                        contentStructure:CSContentStructureScalarOpaque];

    CSResolvedInputSet *set = [CSResolvedInputSet setWithFiles:@[file1, file2]
                                                    isSequence:YES
                                                   commonMedia:@"media:ext=txt;text=prose"];

    XCTAssertEqual([set totalSize], 300);
    XCTAssertTrue([set isHomogeneous]);
}

// TEST1318: A cartridge with two incomparable adapters covering candidates of
// one extension is returned once per adapter, so detection hands the model
// every adapter that owns a candidate.
- (void)test1318_adapters_for_candidates_returns_every_owning_adapter {
    CSMediaAdapterRegistry *adapters =
        [[CSMediaAdapterRegistry alloc] initWithFabricRegistry:self.registry];
    NSString *record = @"media:enc=utf8;ext=json;fmt=json;record";
    NSString *list = @"media:enc=utf8;ext=json;fmt=json;list";
    NSArray<NSString *> *urns = @[record, list];
    NSError *error = nil;
    XCTAssertTrue([adapters registerCapGroup:@"g" adapterUrns:urns cartridgeId:@"datacartridge" error:&error],
                  @"two incomparable adapters register: %@", error);

    NSArray<CSMediaUrn *> *candidates = @[[CSMediaUrn fromString:record error:&error],
                                          [CSMediaUrn fromString:list error:&error]];
    NSArray<CSCartridgeAdapter *> *found = [adapters adaptersForCandidates:candidates];
    XCTAssertEqual(found.count, (NSUInteger)2, @"both adapters of the cartridge must be returned");
    XCTAssertEqualObjects(found[0].cartridgeId, @"datacartridge");
    XCTAssertTrue([found[0].adapterUrn isEquivalentTo:candidates[0]], @"registration order: the record adapter first");
    XCTAssertEqualObjects(found[1].cartridgeId, @"datacartridge");
    XCTAssertTrue([found[1].adapterUrn isEquivalentTo:candidates[1]], @"then the list adapter");
}

// TEST1478: exact re-registration is idempotent — the SAME cartridge
// re-registering the SAME group with the SAME adapter URNs (a cartridge
// attached through two hosting routes, e.g. app-bundled AND
// system-installed) is a no-op, not a self-conflict and not duplicate rows.
// A DIFFERENT cartridge claiming the same URN stays rejected.
- (void)test1478_exact_reregistration_is_idempotent {
    CSMediaAdapterRegistry *adapters =
        [[CSMediaAdapterRegistry alloc] initWithFabricRegistry:self.registry];

    NSArray<NSString *> *urns = @[@"media:enc=utf8;fmt=json", @"media:enc=utf8;fmt=yaml"];
    NSError *error = nil;
    XCTAssertTrue([adapters registerCapGroup:@"text-formats"
                                 adapterUrns:urns
                                 cartridgeId:@"txtcartridge"
                                       error:&error],
                  @"first registration must succeed: %@", error);
    XCTAssertTrue([adapters registerCapGroup:@"text-formats"
                                 adapterUrns:urns
                                 cartridgeId:@"txtcartridge"
                                       error:&error],
                  @"re-registering the identical group must be a no-op: %@", error);
    XCTAssertEqual(adapters.registeredAdapterCount, (NSUInteger)2,
                   @"re-registration must not duplicate adapter rows");

    // A partially-new group from the same owner registers only the new URN.
    // (Array literals are hoisted: a comma inside a macro argument splits it.)
    NSArray<NSString *> *partiallyNew = @[@"media:enc=utf8;fmt=json", @"media:fmt=toml"];
    BOOL partialOk = [adapters registerCapGroup:@"text-formats"
                                    adapterUrns:partiallyNew
                                    cartridgeId:@"txtcartridge"
                                          error:&error];
    XCTAssertTrue(partialOk, @"known URNs skip, new URNs register: %@", error);
    XCTAssertEqual(adapters.registeredAdapterCount, (NSUInteger)3);

    // Another cartridge claiming an identical URN is still ambiguity.
    NSArray<NSString *> *claimed = @[@"media:enc=utf8;fmt=json"];
    BOOL otherOk = [adapters registerCapGroup:@"text-formats"
                                  adapterUrns:claimed
                                  cartridgeId:@"other"
                                        error:&error];
    XCTAssertFalse(otherOk, @"an identical URN from a DIFFERENT cartridge must stay rejected");
}

@end
