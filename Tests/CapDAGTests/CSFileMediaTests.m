//
//  CSFileMediaTests.m
//  CapDAGTests
//
//  The file media types a file's extension names, from the whole manifest,
//  and what a file is. Mirrors the Rust reference's tests/file_media.rs
//  (TEST7177-7184), the registry's file media tests (TEST607-609, TEST7331),
//  its kept file types tests (TEST7186-7187) and the detection tests of the
//  complete kinds a file may be (TEST7332-7344).
//
//  A stub registry serves, at its `definition` location, every media
//  definition of fabric manifest 17 that carries the `ext=` file-type tag,
//  and the JSON records that list an extension without one, as published
//  (../Fixtures/fabric17_file_media.json). The registry's manifest names them
//  all; what its cache holds is up to each test.
//
//  Tests use // TEST###: comments matching the Rust implementation for
//  cross-tracking.
//

#import <XCTest/XCTest.h>
#import <CommonCrypto/CommonDigest.h>
#import "CSFabricRegistry.h"
#import "CSCap.h"
#import "CSCharter.h"
#import "CSFileMediaDetection.h"
#import "CSInputResolver.h"
#import "CSMediaUrn.h"

@class CSPublishedEnds;

/// Registry internals these tests hold to their contract (not in the public
/// header): its session, the designated initializer, the cache folder of a
/// manifest version, the media index of a manifest, how many times the pinned
/// manifest's media index was read, the ends-on answers of a manifest's nodes,
/// and how many times a manifest's published media were parsed.
@interface CSFabricRegistry (CSFileMediaTestsInternal)
+ (nullable NSDictionary<NSString *, NSArray<CSMediaUrn *> *> *)nodes:(NSArray<CSMediaUrn *> *)nodes
                                         endingOnPublishedInCacheFolder:(NSString *)folder
                                                           manifestFile:(nullable NSString *)manifestFile
                                                        manifestVersion:(uint32_t)manifestVersion
                                                                  media:(NSDictionary<NSString *, NSNumber *> *(^)(void))media
                                                                   held:(CSPublishedEnds *_Nullable *_Nonnull)held
                                                                  error:(NSError *_Nullable *_Nullable)error;
+ (NSUInteger)publishedMediaParses;
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, readonly) NSUInteger mediaIndexReads;
- (instancetype)initWithCharter:(CSCharter *)charter
                         config:(CSFabricRegistryConfig *)config
                manifestVersion:(uint32_t)manifestVersion
           bootstrapFromNetwork:(BOOL)bootstrapFromNetwork;
+ (NSString *)cacheFolderOfRegistryFolder:(NSString *)registryFolder manifestVersion:(uint32_t)manifestVersion;
+ (nullable NSDictionary<NSString *, NSArray<NSArray *> *> *)mediaIndexInCacheFolder:(NSString *)folder
                                                                         manifestFile:(nullable NSString *)manifestFile
                                                                      manifestVersion:(uint32_t)manifestVersion
                                                                                media:(NSDictionary<NSString *, NSNumber *> *)media
                                                                                error:(NSError *_Nullable *_Nullable)error;
@end

static const uint32_t CSFileMediaManifestVersion = 17;

/// What the stub registry serves: `media/<sha256 of URN>/<defver>.json` →
/// the definition's body.
static NSDictionary<NSString *, NSData *> *CSFileMediaBodies;
/// How many definitions the stub served.
static NSUInteger CSFileMediaServed;
/// Whether the stub is a machine with no network: every request fails as
/// not connected.
static BOOL CSFileMediaOffline;

@interface CSFileMediaRegistryProtocol : NSURLProtocol
@end

@implementation CSFileMediaRegistryProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)request { return YES; }
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request { return request; }
- (void)startLoading {
    NSData *body = nil;
    BOOL offline = NO;
    NSArray<NSString *> *parts = self.request.URL.pathComponents;
    NSString *key = parts.count >= 3
        ? [[parts subarrayWithRange:NSMakeRange(parts.count - 3, 3)] componentsJoinedByString:@"/"]
        : @"";
    @synchronized ([CSFileMediaRegistryProtocol class]) {
        offline = CSFileMediaOffline;
        if (!offline) {
            body = CSFileMediaBodies[key];
            if (body) CSFileMediaServed += 1;
        }
    }
    if (offline) {
        [self.client URLProtocol:self didFailWithError:[NSError errorWithDomain:NSURLErrorDomain
                                                                           code:NSURLErrorNotConnectedToInternet
                                                                       userInfo:nil]];
        return;
    }
    NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:self.request.URL
                                                              statusCode:body ? 200 : 404
                                                             HTTPVersion:@"HTTP/1.1"
                                                            headerFields:@{@"Content-Type": @"application/json"}];
    [self.client URLProtocol:self didReceiveResponse:response cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    if (body) [self.client URLProtocol:self didLoadData:body];
    [self.client URLProtocolDidFinishLoading:self];
}
- (void)stopLoading {}
@end

static NSString *CSFileMediaSha256(NSString *s) {
    NSData *data = [s dataUsingEncoding:NSUTF8StringEncoding];
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *out = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [out appendFormat:@"%02x", digest[i]];
    return out;
}

/// The fixture's definitions, by URN.
static NSDictionary<NSString *, NSDictionary *> *CSFileMediaDefinitions(void) {
    NSString *path = [NSString stringWithUTF8String:__FILE__];
    path = [[[path stringByDeletingLastPathComponent] stringByDeletingLastPathComponent]
            stringByAppendingPathComponent:@"Fixtures/fabric17_file_media.json"];
    NSData *raw = [NSData dataWithContentsOfFile:path];
    NSDictionary *fixture = raw ? [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil] : nil;
    return fixture[@"definitions"];
}

static BOOL CSFileMediaIsFileType(NSString *urn) {
    return [[CSMediaUrn fromString:urn error:nil] getTag:@"ext"] != nil;
}

/// The one kind the data cartridge claims each file of TEST7182 is; any other
/// question is recorded as unexpected.
@interface CSBundledAdaptersInvoker : NSObject <CSCartridgeAdapterInvoker>
@property (nonatomic, strong) NSMutableArray<NSString *> *unexpected;
@end

@implementation CSBundledAdaptersInvoker
- (instancetype)init {
    self = [super init];
    if (self) _unexpected = [NSMutableArray array];
    return self;
}
- (void)invokeAdapterSelectionForCartridge:(NSString *)cartridgeId
                                  filePath:(NSString *)filePath
                                completion:(void (^)(NSArray<NSString *> *, NSError *))completion {
    NSString *name = [filePath lastPathComponent];
    NSDictionary<NSString *, NSString *> *answers = @{
        @"datacartridge record.json": @"media:enc=utf8;ext=json;fmt=json;record",
        @"datacartridge rows.json": @"media:enc=utf8;ext=json;fmt=json;list;record",
        @"datacartridge schema.json": @"media:enc=utf8;ext=json;fmt=json;json-schema;record",
    };
    NSString *claim = answers[[NSString stringWithFormat:@"%@ %@", cartridgeId, name]];
    if (!claim) {
        @synchronized (self.unexpected) {
            [self.unexpected addObject:[NSString stringWithFormat:@"%@ was asked about %@", cartridgeId, name]];
        }
    }
    completion(claim ? @[claim] : nil, nil);
}
@end

/// Cartridges asked what a .txt is: prosecartridge claims prose, and
/// brokencartridge fails, as a cartridge that could not be started or whose
/// answer was an error does.
@interface CSTxtInspectorsInvoker : NSObject <CSCartridgeAdapterInvoker>
@end

@implementation CSTxtInspectorsInvoker
- (void)invokeAdapterSelectionForCartridge:(NSString *)cartridgeId
                                  filePath:(NSString *)filePath
                                completion:(void (^)(NSArray<NSString *> *, NSError *))completion {
    if ([cartridgeId isEqualToString:@"prosecartridge"]) {
        completion(@[@"media:enc=utf8;ext=txt;text=prose"], nil);
        return;
    }
    completion(nil, [NSError errorWithDomain:CSInputResolverErrorDomain
                                        code:CSInputResolverErrorInspectionFailed
                                    userInfo:@{
                                        NSLocalizedDescriptionKey: [NSString stringWithFormat:
                                            @"Content inspection failed for %@: it ended while starting", filePath],
                                        CSInputResolverPathKey: filePath,
                                        CSInputResolverReasonKey: @"it ended while starting",
                                    }]);
}
@end

@interface CSFileMediaTests : XCTestCase
@property (nonatomic, strong) NSMutableArray<NSString *> *scratchFolders;
@property (nonatomic, copy) NSString *filesDir;
@end

@implementation CSFileMediaTests

- (void)setUp {
    [super setUp];
    self.scratchFolders = [NSMutableArray array];
    @synchronized ([CSFileMediaRegistryProtocol class]) {
        CSFileMediaBodies = @{};
        CSFileMediaServed = 0;
        CSFileMediaOffline = NO;
    }
    self.filesDir = [self scratch];
}

- (void)tearDown {
    for (NSString *folder in self.scratchFolders) {
        [[NSFileManager defaultManager] removeItemAtPath:folder error:nil];
    }
    [super tearDown];
}

#pragma mark - Helpers

/// A new, empty folder of this test's own, removed in tearDown.
- (NSString *)scratch {
    NSString *folder = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"capdag-file-media-tests-%@", [NSUUID UUID].UUIDString.lowercaseString]];
    [[NSFileManager defaultManager] createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
    [self.scratchFolders addObject:folder];
    return folder;
}

/// Serve `definitions` from the stub registry.
- (void)serve:(NSDictionary<NSString *, NSDictionary *> *)definitions {
    NSMutableDictionary<NSString *, NSData *> *bodies = [NSMutableDictionary dictionary];
    for (NSString *urn in definitions) {
        NSDictionary *definition = definitions[urn];
        NSString *normalized = [[CSMediaUrn fromString:urn error:nil] toString];
        NSString *key = [NSString stringWithFormat:@"media/%@/%@.json", CSFileMediaSha256(normalized), definition[@"version"]];
        bodies[key] = [NSJSONSerialization dataWithJSONObject:definition options:0 error:nil];
    }
    @synchronized ([CSFileMediaRegistryProtocol class]) {
        CSFileMediaBodies = bodies;
    }
}

- (NSUInteger)served {
    @synchronized ([CSFileMediaRegistryProtocol class]) {
        return CSFileMediaServed;
    }
}

- (void)setOffline:(BOOL)offline {
    @synchronized ([CSFileMediaRegistryProtocol class]) {
        CSFileMediaOffline = offline;
    }
}

/// A registry pinned at manifest 17, with a cache folder of its own, whose
/// manifest names every fixture definition and which fetches from the stub;
/// the definitions in `cached` are in its cache already.
- (CSFabricRegistry *)registryCaching:(NSArray<NSString *> *)cached {
    NSString *unique = [NSUUID UUID].UUIDString.lowercaseString;
    NSString *anchor = [NSString stringWithFormat:@"https://127.0.0.1:9/capdag-file-media-tests/%@", unique];
    NSString *slug = [NSString stringWithFormat:@"file-media-tests-%@", unique];
    [self.scratchFolders addObject:[[CSFabricRegistry capdagCacheRoot] stringByAppendingPathComponent:slug]];
    CSCharter *charter = [CSFabricRegistry publisherLayoutCharterForAnchor:anchor slug:slug];
    CSFabricRegistry *registry = [[CSFabricRegistry alloc] initWithCharter:charter
                                                                    config:[CSFabricRegistryConfig configWithAnchor:anchor]
                                                           manifestVersion:CSFileMediaManifestVersion
                                                      bootstrapFromNetwork:NO];
    NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    config.protocolClasses = @[[CSFileMediaRegistryProtocol class]];
    registry.session = [NSURLSession sessionWithConfiguration:config];
    NSDictionary<NSString *, NSDictionary *> *definitions = CSFileMediaDefinitions();
    for (NSString *urn in definitions) {
        if ([cached containsObject:urn]) {
            NSError *seedError = nil;
            XCTAssertTrue([registry addMediaDef:definitions[urn] error:&seedError], @"%@", seedError);
        } else {
            [registry listMediaInManifestForTest:urn defver:[definitions[urn][@"version"] unsignedIntValue]];
        }
    }
    return registry;
}

/// A registry over the fixture whose cache holds what a machine that has run
/// a model download holds.
- (CSFabricRegistry *)warmMachineRegistry {
    [self serve:CSFileMediaDefinitions()];
    return [self registryCaching:@[@"media:download-result;enc=utf8;fmt=json;record"]];
}

- (nullable NSArray<NSDictionary *> *)fileMediaOf:(CSFabricRegistry *)registry
                                        extension:(NSString *)extension
                                            error:(NSError **)error {
    XCTestExpectation *done = [self expectationWithDescription:[NSString stringWithFormat:@"file media of .%@", extension]];
    __block NSArray<NSDictionary *> *found = nil;
    __block NSError *failure = nil;
    [registry fileMediaForExtension:extension completion:^(NSArray<NSDictionary *> *definitions, NSError *e) {
        found = definitions;
        failure = e;
        [done fulfill];
    }];
    [self waitForExpectations:@[done] timeout:60];
    if (error) *error = failure;
    return found;
}

/// The URNs of the file media types `extension` names.
- (NSArray<NSString *> *)urnsOf:(CSFabricRegistry *)registry extension:(NSString *)extension {
    NSError *error = nil;
    NSArray<NSDictionary *> *definitions = [self fileMediaOf:registry extension:extension error:&error];
    XCTAssertNotNil(definitions, @".%@: %@", extension, error.localizedDescription);
    NSMutableArray<NSString *> *urns = [NSMutableArray array];
    for (NSDictionary *definition in definitions) [urns addObject:definition[@"urn"]];
    return urns;
}

- (NSString *)write:(NSString *)name content:(NSString *)content {
    NSString *path = [self.filesDir stringByAppendingPathComponent:name];
    [content writeToFile:path atomically:NO encoding:NSUTF8StringEncoding error:nil];
    return path;
}

- (nullable CSFileMedia *)detect:(NSString *)path
                        registry:(CSFabricRegistry *)registry
                        adapters:(id<CSAdapterSource>)adapters
                         invoker:(id<CSCartridgeAdapterInvoker>)invoker
                           error:(NSError **)error {
    XCTestExpectation *done = [self expectationWithDescription:[NSString stringWithFormat:@"detect %@", path.lastPathComponent]];
    __block CSFileMedia *found = nil;
    __block NSError *failure = nil;
    CSDetectFileMedia(path, registry, adapters, invoker, ^(CSFileMedia *media, NSError *e) {
        found = media;
        failure = e;
        [done fulfill];
    });
    [self waitForExpectations:@[done] timeout:60];
    if (error) *error = failure;
    return found;
}

- (nullable CSFileMedia *)detectWithoutAdapters:(NSString *)path
                                       registry:(CSFabricRegistry *)registry
                                          error:(NSError **)error {
    return [self detect:path registry:registry adapters:[[CSNoAdapters alloc] init]
                invoker:[[CSNoInvoker alloc] init] error:error];
}

- (nullable NSArray<NSString *> *)extensionMedia:(NSString *)extension
                                        registry:(CSFabricRegistry *)registry
                                           error:(NSError **)error {
    XCTestExpectation *done = [self expectationWithDescription:[NSString stringWithFormat:@"media of .%@", extension]];
    __block NSArray<NSString *> *found = nil;
    __block NSError *failure = nil;
    CSExtensionMedia(extension, registry, ^(NSArray<NSString *> *media, NSError *e) {
        found = media;
        failure = e;
        [done fulfill];
    });
    [self waitForExpectations:@[done] timeout:60];
    if (error) *error = failure;
    return found;
}

/// What CSExtensionType answers for `extension`: the join, or nil with the error.
- (nullable CSMediaUrn *)extensionType:(NSString *)extension
                              registry:(CSFabricRegistry *)registry
                                 error:(NSError **)error {
    XCTestExpectation *done = [self expectationWithDescription:[NSString stringWithFormat:@"type of .%@", extension]];
    __block CSMediaUrn *found = nil;
    __block NSError *failure = nil;
    CSExtensionType(extension, registry, ^(CSMediaUrn *type, NSError *e) {
        found = type;
        failure = e;
        [done fulfill];
    });
    [self waitForExpectations:@[done] timeout:60];
    if (error) *error = failure;
    return found;
}

#pragma mark - The file media types an extension names (Rust registry.rs: TEST607-TEST609)

// TEST607: fileMediaForExtension answers no file type for an extension no
// definition of the manifest declares
- (void)test607_fileMediaForAnUnknownExtensionIsNone {
    CSFabricRegistry *registry = [[CSFabricRegistry alloc] initForTest];
    NSError *seedError = nil;
    XCTAssertTrue(([registry addMediaDef:@{@"urn": @"media:document;ext=pdf", @"title": @"PDF Document",
                                           @"media_type": @"application/pdf", @"extensions": @[@"pdf"]} error:&seedError]), @"%@", seedError);
    NSError *error = nil;
    NSArray<NSDictionary *> *definitions = [self fileMediaOf:registry extension:@"zzzzunknown" error:&error];
    XCTAssertNotNil(definitions, @"%@", error);
    XCTAssertEqual(definitions.count, 0u, @"no definition declares .zzzzunknown, got %@", definitions);
}

// TEST608: fileMediaForExtension answers the file media definitions that list
// the extension, whatever its case
- (void)test608_fileMediaForExtensionListsTheDeclaringDefinitions {
    CSFabricRegistry *registry = [[CSFabricRegistry alloc] initForTest];
    NSError *seedError = nil;
    XCTAssertTrue(([registry addMediaDef:@{@"urn": @"media:document;ext=pdf", @"title": @"PDF Document",
                                           @"media_type": @"application/pdf", @"extensions": @[@"pdf"]} error:&seedError]), @"%@", seedError);
    NSArray<NSString *> *lower = [self urnsOf:registry extension:@"pdf"];
    XCTAssertEqualObjects(lower, @[@"media:document;ext=pdf"]);
    XCTAssertEqualObjects([self urnsOf:registry extension:@"PDF"], lower);
}

// TEST609: a definition that lists an extension but carries no `ext=`
// file-type tag is content, not a file type: it is never a file type of the
// extension, even when it is cached
- (void)test609_contentTypesThatListAnExtensionAreNoFileTypes {
    CSFabricRegistry *registry = [[CSFabricRegistry alloc] initForTest];
    NSError *seedError = nil;
    XCTAssertTrue(([registry addMediaDef:@{@"urn": @"media:download-result;enc=utf8;fmt=json;record", @"title": @"Model Download Result",
                                           @"media_type": @"application/json", @"extensions": @[@"json"]} error:&seedError]), @"%@", seedError);
    XCTAssertTrue(([registry addMediaDef:@{@"urn": @"media:enc=utf8;ext=json;fmt=json", @"title": @"JSON File",
                                           @"media_type": @"application/json", @"extensions": @[@"json"]} error:&seedError]), @"%@", seedError);
    XCTAssertEqualObjects([self urnsOf:registry extension:@"json"], @[@"media:enc=utf8;ext=json;fmt=json"]);
}

#pragma mark - The manifest-wide file type index (Rust tests/file_media.rs: TEST7177-TEST7180)

// TEST7177: on a cold cache, a file's extension names every file media type
// the manifest declares for it, fetched from the registry: .csv and .yaml are
// known although nothing has cached them, and the content-only JSON records a
// machine has cached (a model download result) are no file types
- (void)test7177_extensionsNameTheManifestsFileTypesOnAColdCache {
    NSDictionary<NSString *, NSDictionary *> *definitions = CSFileMediaDefinitions();
    XCTAssertNotNil(definitions, @"the fixture is read");
    [self serve:definitions];
    CSFabricRegistry *registry = [self registryCaching:@[@"media:download-result;enc=utf8;fmt=json;record"]];

    XCTAssertEqualObjects([self urnsOf:registry extension:@"csv"], @[@"media:enc=utf8;ext=csv;fmt=csv;list;record"]);
    NSArray<NSString *> *yaml = @[
        @"media:enc=utf8;ext=yaml;fmt=yaml",
        @"media:enc=utf8;ext=yaml;fmt=yaml;list",
        @"media:enc=utf8;ext=yaml;fmt=yaml;list;record",
        @"media:enc=utf8;ext=yaml;fmt=yaml;record",
    ];
    XCTAssertEqualObjects([self urnsOf:registry extension:@"yaml"], yaml);
    XCTAssertEqualObjects([self urnsOf:registry extension:@"YML"], yaml);
    NSArray<NSString *> *json = @[
        @"media:enc=utf8;ext=json;fmt=json",
        @"media:enc=utf8;ext=json;fmt=json;json-schema;record",
        @"media:enc=utf8;ext=json;fmt=json;list",
        @"media:enc=utf8;ext=json;fmt=json;list;record",
        @"media:enc=utf8;ext=json;fmt=json;record",
    ];
    XCTAssertEqualObjects([self urnsOf:registry extension:@"json"], json);
    XCTAssertEqualObjects([self urnsOf:registry extension:@"txt"],
                          (@[@"media:enc=utf8;ext=txt;text=pip-requirements", @"media:enc=utf8;ext=txt;text=prose"]));
    XCTAssertEqualObjects([self urnsOf:registry extension:@"ts"],
                          (@[@"media:code;enc=utf8;ext=typescript;typescript", @"media:ext=ts;video"]));
    XCTAssertEqualObjects([self urnsOf:registry extension:@"key"],
                          (@[@"media:document;ext=keynote", @"media:enc=utf8;ext=pem"]));

    NSUInteger fileTypes = 0;
    for (NSString *urn in definitions) {
        if (CSFileMediaIsFileType(urn)) fileTypes += 1;
    }
    XCTAssertEqual(fileTypes, 202u, @"manifest 17 has 202 file media types");
    XCTAssertEqual([self served], fileTypes, @"every file media type is fetched once, and nothing else");
}

// TEST7178: the file media types load only when a file's type is first asked,
// once: making the registry and reading other definitions fetches none of
// them, and a second question fetches nothing more
- (void)test7178_fileMediaTypesLoadLazilyAndOnce {
    [self serve:CSFileMediaDefinitions()];
    CSFabricRegistry *registry = [self registryCaching:@[]];
    XCTAssertEqual([self served], 0u, @"making the registry fetches nothing");

    XCTestExpectation *fetched = [self expectationWithDescription:@"a definition that is no file type"];
    [registry getMediaDef:@"media:enc=utf8;fmt=json;model-list;record" completion:^(NSDictionary *spec, NSError *error) {
        XCTAssertNotNil(spec, @"%@", error);
        [fetched fulfill];
    }];
    [self waitForExpectations:@[fetched] timeout:60];
    XCTAssertEqual([self served], 1u, @"only the definition asked for is fetched");

    [self urnsOf:registry extension:@"pdf"];
    NSUInteger afterFirst = [self served];
    XCTAssertEqual(afterFirst, 1u + 202u);
    [self urnsOf:registry extension:@"csv"];
    [self urnsOf:registry extension:@"md"];
    XCTAssertEqual([self served], afterFirst, @"the index is loaded once");
}

// TEST7179: file media types already cached are not fetched again
- (void)test7179_cachedFileMediaTypesAreNotFetched {
    NSDictionary<NSString *, NSDictionary *> *definitions = CSFileMediaDefinitions();
    [self serve:definitions];
    CSFabricRegistry *registry = [self registryCaching:definitions.allKeys];
    XCTAssertEqualObjects([self urnsOf:registry extension:@"csv"], @[@"media:enc=utf8;ext=csv;fmt=csv;list;record"]);
    XCTAssertEqual([self served], 0u);
}

// TEST7180: with no network and a cold cache, a file's type cannot be told:
// the question fails, naming every file media type it could not load and why,
// and never answers from the part of the fabric that is cached. (The
// reference blocks its network with its offline switch; this library has
// none, so the stub answers every request as a machine with no network does.)
- (void)test7180_offlineOnAColdCacheFailsNamingWhatItCouldNotLoad {
    [self serve:CSFileMediaDefinitions()];
    CSFabricRegistry *registry = [self registryCaching:@[@"media:enc=utf8;ext=txt;text=prose", @"media:document;ext=pdf"]];
    [self setOffline:YES];

    NSError *error = nil;
    XCTAssertNil([self fileMediaOf:registry extension:@"txt" error:&error]);
    XCTAssertEqualObjects(error.domain, CSFabricRegistryErrorDomain);
    XCTAssertEqual(error.code, CSFabricRegistryErrorFileTypes, @"%@", error);
    NSString *message = error.localizedDescription;
    XCTAssertTrue([message hasPrefix:@"200 of the 202 file media types of manifest v17 could not be loaded"], @"%@", message);
    XCTAssertTrue([message containsString:@"media:enc=utf8;ext=csv;fmt=csv;list;record: the fetch of media def "
                                          @"'media:enc=utf8;ext=csv;fmt=csv;list;record'"], @"%@", message);
    XCTAssertFalse([message containsString:@"media:enc=utf8;ext=txt;text=prose:"], @"a cached type is not reported: %@", message);
    XCTAssertEqual([self served], 0u);

    [self setOffline:NO];
    XCTAssertEqualObjects([self urnsOf:registry extension:@"csv"], @[@"media:enc=utf8;ext=csv;fmt=csv;list;record"]);
}

#pragma mark - What a file is (Rust tests/file_media.rs: TEST7181-TEST7184)

// TEST7181: with no cartridge to ask (the capdag CLI, a host before its
// cartridges attach), a file is the one kind its content leaves standing: a
// .txt is prose unless its lines are pip requirements; a .ts is TypeScript
// unless its bytes are transport-stream packets; a .key is a Keynote document
// unless it opens as PEM. The shapes of JSON, YAML, NDJSON and XML are kinds no
// file is two of, which only the data cartridge tells apart, so without it such
// a file is refused, naming the first two of them
- (void)test7181_commonExtensionsAreTheirFileTypesWithoutAdapters {
    CSFabricRegistry *registry = [self warmMachineRegistry];
    NSString *png = [NSString stringWithFormat:@"%CPNG", (unichar)0x89];
    NSString *jpeg = [NSString stringWithFormat:@"%C%C", (unichar)0xFF, (unichar)0xD8];
    NSArray<NSArray<NSString *> *> *table = @[
        @[@"notes.txt", @"A line of text.\n", @"media:enc=utf8;ext=txt;text=prose"],
        @[@"requirements.txt", @"requests>=2.31\nflask==3.0  # web\n", @"media:enc=utf8;ext=txt;text=pip-requirements"],
        @[@"people.csv", @"name,age\nann,30\n", @"media:enc=utf8;ext=csv;fmt=csv;list;record"],
        @[@"rows.tsv", @"name\tage\nann\t30\n", @"media:enc=utf8;ext=tsv;fmt=tsv;list;record"],
        @[@"config.toml", @"a = 1\n", @"media:enc=utf8;ext=toml"],
        @[@"README.md", @"# Title\n", @"media:enc=utf8;ext=md;text=prose"],
        @[@"run.log", @"started\n", @"media:enc=utf8;ext=log;text=prose"],
        @[@"page.html", @"<html></html>", @"media:enc=utf8;ext=html"],
        @[@"notebook.ipynb", @"{\"cells\": []}", @"media:enc=utf8;ext=jupyter;record"],
        @[@"report.pdf", @"%PDF-1.4\n", @"media:document;ext=pdf"],
        @[@"letter.docx", @"PK", @"media:document;ext=docx"],
        @[@"sheet.xlsx", @"PK", @"media:document;ext=xlsx"],
        @[@"photo.png", png, @"media:ext=png;image"],
        @[@"photo.jpg", jpeg, @"media:ext=jpeg;image"],
        @[@"song.mp3", @"ID3", @"media:audio;ext=mp3"],
        @[@"clip.mp4", @"ftyp", @"media:ext=mp4;video"],
        @[@"bundle.zip", @"PK", @"media:archive;ext=zip"],
        @[@"app.ts", @"const answer: number = 42;\n", @"media:code;enc=utf8;ext=typescript;typescript"],
        @[@"server.key", @"-----BEGIN PRIVATE KEY-----\nMIIE\n-----END PRIVATE KEY-----\n", @"media:enc=utf8;ext=pem"],
        @[@"talk.key", @"PK", @"media:document;ext=keynote"],
    ];
    NSMutableArray<NSString *> *wrong = [NSMutableArray array];
    for (NSArray<NSString *> *row in table) {
        NSString *path = [self write:row[0] content:row[1]];
        NSError *error = nil;
        CSFileMedia *found = [self detectWithoutAdapters:path registry:registry error:&error];
        NSString *got = found ? [found primary] : [NSString stringWithFormat:@"error: %@", error.localizedDescription];
        if (![got isEqualToString:row[2]]) {
            [wrong addObject:[NSString stringWithFormat:@"%@: %@, expected %@", row[0], got, row[2]]];
        }
    }
    XCTAssertEqual(wrong.count, 0u, @"wrongly identified:\n  %@", [wrong componentsJoinedByString:@"\n  "]);

    NSMutableData *packets = [NSMutableData dataWithLength:2 * 188];
    ((uint8_t *)packets.mutableBytes)[0] = 0x47;
    ((uint8_t *)packets.mutableBytes)[188] = 0x47;
    NSString *stream = [self.filesDir stringByAppendingPathComponent:@"broadcast.ts"];
    XCTAssertTrue([packets writeToFile:stream atomically:NO]);
    NSError *error = nil;
    XCTAssertEqualObjects([[self detectWithoutAdapters:stream registry:registry error:&error] primary], @"media:ext=ts;video",
                          @"%@", error);

    NSArray<NSArray<NSString *> *> *refusedTable = @[
        @[@"a.json", @"{\"name\": \"ann\"}", @"media:enc=utf8;ext=json;fmt=json", @"media:enc=utf8;ext=json;fmt=json;json-schema;record"],
        @[@"config.yaml", @"name: ann\n", @"media:enc=utf8;ext=yaml;fmt=yaml", @"media:enc=utf8;ext=yaml;fmt=yaml;list"],
        @[@"events.jsonl", @"{\"a\":1}\n", @"media:enc=utf8;ext=ndjson;fmt=ndjson", @"media:enc=utf8;ext=ndjson;fmt=ndjson;list"],
        @[@"data.xml", @"<a><b/></a>", @"media:enc=utf8;ext=xml;fmt=xml", @"media:enc=utf8;ext=xml;fmt=xml;list"],
    ];
    for (NSArray<NSString *> *row in refusedTable) {
        NSString *path = [self write:row[0] content:row[1]];
        error = nil;
        XCTAssertNil([self detectWithoutAdapters:path registry:registry error:&error], @"%@", row[0]);
        XCTAssertEqual(error.code, CSInputResolverErrorTwoKinds, @"%@: %@", row[0], error);
        XCTAssertEqualObjects((@[error.userInfo[CSInputResolverPathKey] ?: @"", error.userInfo[CSInputResolverFirstKindKey] ?: @"",
                                 error.userInfo[CSInputResolverSecondKindKey] ?: @"", error.userInfo[CSInputResolverProvenKey] ?: @""]),
                              (@[path, row[2], row[3], @NO]), @"%@", row[0]);
    }

    error = nil;
    XCTAssertNil([self detectWithoutAdapters:[self write:@"thing.zzzz" content:@"x"] registry:registry error:&error]);
    XCTAssertEqualObjects(error.domain, CSInputResolverErrorDomain);
    XCTAssertEqual(error.code, CSInputResolverErrorUnknownExtension, @"%@", error);
    XCTAssertEqualObjects(error.userInfo[CSInputResolverExtensionKey], @"zzzz");

    error = nil;
    XCTAssertNil([self detectWithoutAdapters:[self write:@"Makefile" content:@"all:\n"] registry:registry error:&error]);
    XCTAssertEqual(error.code, CSInputResolverErrorNoExtension, @"%@", error);
}

// TEST7182: with the bundled cartridges' adapters (a desktop client), what a
// cartridge claims proves the one kind a file is: a JSON object is a JSON
// record, an array of objects a list of records, an object naming "$schema" a
// JSON Schema document; no cartridge is asked about a .csv or a .txt, and a
// .txt is prose or pip requirements by its own content
- (void)test7182_cartridgeClaimsProveRefinements {
    CSFabricRegistry *fabric = [self warmMachineRegistry];
    CSMediaAdapterRegistry *adapters = [[CSMediaAdapterRegistry alloc] initWithFabricRegistry:fabric];
    NSArray<NSString *> *data = @[@"media:enc=utf8;fmt=json", @"media:enc=utf8;fmt=ndjson", @"media:enc=utf8;fmt=yaml", @"media:ext=xml"];
    NSError *error = nil;
    XCTAssertTrue([adapters registerCapGroup:@"data-formats" adapterUrns:data cartridgeId:@"datacartridge" error:&error], @"%@", error);
    CSBundledAdaptersInvoker *invoker = [[CSBundledAdaptersInvoker alloc] init];
    NSArray<NSArray<NSString *> *> *table = @[
        @[@"record.json", @"{\"name\": \"ann\"}", @"media:enc=utf8;ext=json;fmt=json;record"],
        @[@"rows.json", @"[{\"name\": \"ann\"}]", @"media:enc=utf8;ext=json;fmt=json;list;record"],
        @[@"schema.json", @"{\"$schema\": \"https://json-schema.org/draft/2020-12/schema\"}",
          @"media:enc=utf8;ext=json;fmt=json;json-schema;record"],
        @[@"people.csv", @"name\nann\n", @"media:enc=utf8;ext=csv;fmt=csv;list;record"],
        @[@"notes.txt", @"A line of text.\n", @"media:enc=utf8;ext=txt;text=prose"],
        @[@"requirements.txt", @"numpy>=1.26\n", @"media:enc=utf8;ext=txt;text=pip-requirements"],
    ];
    for (NSArray<NSString *> *row in table) {
        error = nil;
        CSFileMedia *found = [self detect:[self write:row[0] content:row[1]]
                                 registry:fabric adapters:adapters invoker:invoker error:&error];
        XCTAssertEqualObjects(found.media, @[row[2]], @"%@: %@", row[0], error);
    }

    XCTAssertEqual(invoker.unexpected.count, 0u, @"%@", invoker.unexpected);
}

// TEST1716: a file whose owning cartridge fails is not inspected: a .txt whose
// lines match pip requirements' pattern, owned by a cartridge that fails, is
// refused naming the cartridge and why, and is neither prose nor pip
// requirements
- (void)test1716_aFileWhoseInspectorFailsIsNotInspected {
    CSFabricRegistry *fabric = [self warmMachineRegistry];
    CSMediaAdapterRegistry *adapters = [[CSMediaAdapterRegistry alloc] initWithFabricRegistry:fabric];
    NSError *error = nil;
    XCTAssertTrue([adapters registerCapGroup:@"txt" adapterUrns:@[@"media:enc=utf8;ext=txt"]
                                 cartridgeId:@"brokencartridge" error:&error], @"%@", error);
    NSString *path = [self write:@"requirements.txt" content:@"numpy>=1.26\n"];
    error = nil;
    CSFileMedia *found = [self detect:path registry:fabric adapters:adapters
                              invoker:[[CSTxtInspectorsInvoker alloc] init] error:&error];
    XCTAssertNil(found, @"a file its inspector could not judge is not detected");
    XCTAssertEqual(error.code, CSInputResolverErrorNotInspected, @"%@", error);
    XCTAssertEqualObjects(error.userInfo[CSInputResolverFailuresKey],
                          (@[@{CSInputResolverFailureCartridgeKey: @"brokencartridge",
                               CSInputResolverFailureReasonKey: @"it ended while starting"}]));
    XCTAssertEqualObjects(error.localizedDescription,
                          ([NSString stringWithFormat:@"%@ could not be inspected: the cartridge 'brokencartridge' failed: it ended while starting", path]));
}

// TEST1717: of two cartridges owning a file's candidates, one failing leaves the
// file not inspected, naming that one only, and the other's claim decides
// nothing
- (void)test1717_oneFailingOwnerOfTwoLeavesTheFileNotInspected {
    CSFabricRegistry *fabric = [self warmMachineRegistry];
    CSMediaAdapterRegistry *adapters = [[CSMediaAdapterRegistry alloc] initWithFabricRegistry:fabric];
    NSError *error = nil;
    XCTAssertTrue([adapters registerCapGroup:@"prose" adapterUrns:@[@"media:enc=utf8;ext=txt;text=prose"]
                                 cartridgeId:@"prosecartridge" error:&error], @"%@", error);
    XCTAssertTrue([adapters registerCapGroup:@"pip" adapterUrns:@[@"media:enc=utf8;ext=txt;text=pip-requirements"]
                                 cartridgeId:@"brokencartridge" error:&error], @"%@", error);
    error = nil;
    CSFileMedia *found = [self detect:[self write:@"notes.txt" content:@"A line of text.\n"] registry:fabric
                             adapters:adapters invoker:[[CSTxtInspectorsInvoker alloc] init] error:&error];
    XCTAssertNil(found, @"prose's claim does not decide a file another owner could not judge");
    XCTAssertEqual(error.code, CSInputResolverErrorNotInspected, @"%@", error);
    NSArray *failures = error.userInfo[CSInputResolverFailuresKey];
    XCTAssertEqualObjects([failures valueForKey:CSInputResolverFailureCartridgeKey], @[@"brokencartridge"],
                          @"only the cartridge that failed is named");
}

// TEST7183: from its name alone, before its content is read, a file may be any
// kind its extension names, and every one is listed: a .json may be any of
// JSON's shapes, a .txt prose or pip requirements
- (void)test7183_aFilesMediaByNameAloneIsEveryKindItsExtensionNames {
    CSFabricRegistry *registry = [self warmMachineRegistry];
    NSError *error = nil;
    XCTAssertEqualObjects([self extensionMedia:@"json" registry:registry error:&error],
                          (@[@"media:enc=utf8;ext=json;fmt=json",
                             @"media:enc=utf8;ext=json;fmt=json;json-schema;record",
                             @"media:enc=utf8;ext=json;fmt=json;list",
                             @"media:enc=utf8;ext=json;fmt=json;list;record",
                             @"media:enc=utf8;ext=json;fmt=json;record"]), @"%@", error);
    XCTAssertEqualObjects([self extensionMedia:@"TXT" registry:registry error:&error],
                          (@[@"media:enc=utf8;ext=txt;text=pip-requirements", @"media:enc=utf8;ext=txt;text=prose"]), @"%@", error);
    XCTAssertEqualObjects([self extensionMedia:@"ts" registry:registry error:&error],
                          (@[@"media:code;enc=utf8;ext=typescript;typescript", @"media:ext=ts;video"]), @"%@", error);

    error = nil;
    XCTAssertNil([self extensionMedia:@"zzzz" registry:registry error:&error]);
    XCTAssertEqual(error.code, CSInputResolverErrorUnknownExtension, @"%@", error);
}

// TEST7184: a refinement whose declared validation rules the content meets
// stands without a cartridge; one whose rules it fails falls; a definition
// with an invalid pattern is an error naming it
- (void)test7184_validationRulesProveOrDisproveARefinement {
    NSDictionary *(^script)(NSString *, NSString *) = ^NSDictionary *(NSString *urn, NSString *pattern) {
        return @{@"urn": urn, @"version": @1, @"media_type": @"text/plain", @"title": @"t",
                 @"extensions": @[@"txt"], @"validation": @{@"pattern": pattern}};
    };
    CSFabricRegistry *registry = [[CSFabricRegistry alloc] initForTest];
    NSError *seedError = nil;
    XCTAssertTrue(([registry addMediaDef:@{@"urn": @"media:enc=utf8;ext=txt;text=prose", @"version": @1, @"media_type": @"text/plain",
                                           @"title": @"Prose", @"extensions": @[@"txt"]} error:&seedError]), @"%@", seedError);
    XCTAssertTrue(([registry addMediaDef:script(@"media:enc=utf8;ext=txt;shebang;text=prose", @"^#!") error:&seedError]), @"%@", seedError);

    NSError *error = nil;
    CSFileMedia *found = [self detectWithoutAdapters:[self write:@"run.txt" content:@"#!/bin/sh\n"] registry:registry error:&error];
    XCTAssertEqualObjects(found.media, @[@"media:enc=utf8;ext=txt;shebang;text=prose"], @"%@", error);
    found = [self detectWithoutAdapters:[self write:@"prose.txt" content:@"hello\n"] registry:registry error:&error];
    XCTAssertEqualObjects(found.media, @[@"media:enc=utf8;ext=txt;text=prose"], @"%@", error);

    CSFabricRegistry *broken = [[CSFabricRegistry alloc] initForTest];
    XCTAssertTrue(([broken addMediaDef:script(@"media:broken;enc=utf8;ext=txt;text=prose", @"((") error:&seedError]), @"%@", seedError);
    error = nil;
    XCTAssertNil([self detectWithoutAdapters:[self write:@"x.txt" content:@"x"] registry:broken error:&error]);
    XCTAssertEqual(error.code, CSInputResolverErrorInspectionFailed, @"%@", error);
    XCTAssertTrue([error.localizedDescription containsString:@"media:broken;enc=utf8;ext=txt;text=prose"], @"%@", error);
}

#pragma mark - The media index kept beside the manifest (Rust registry.rs: TEST7186-TEST7187, TEST7404-TEST7405)

/// The capdag libraries whose media index of the fixture manifest is a
/// fixture (`Fixtures/media_index/<library>.json`).
static NSArray<NSString *> *CSMediaIndexLibraries(void) {
    return @[@"rs", @"go", @"py", @"objc"];
}

/// The fixture `name` of the media index every capdag library writes: the
/// manifest file they were written for (`manifest.json`), and what each
/// library wrote for it.
static NSData *CSMediaIndexFixture(NSString *name) {
    NSString *path = [NSString stringWithUTF8String:__FILE__];
    path = [[[path stringByDeletingLastPathComponent] stringByDeletingLastPathComponent]
            stringByAppendingPathComponent:[@"Fixtures/media_index" stringByAppendingPathComponent:name]];
    NSData *bytes = [NSData dataWithContentsOfFile:path];
    if (!bytes) {
        [NSException raise:NSInternalInconsistencyException format:@"the fixture %@ cannot be read", path];
    }
    return bytes;
}

/// The media index of the fixture manifest.
static NSDictionary<NSString *, NSArray<NSArray *> *> *CSKeptManifestIndex(void) {
    return @{@"file_types": @[@[@"media:enc=utf8;ext=csv;fmt=csv;list;record", @2]],
             @"live_feeds": @[@[@"media:audio;live;microphone", @1], @[@"media:live;market-quotes", @3]]};
}

/// `media` with an entry that is no media URN.
static NSDictionary<NSString *, NSNumber *> *CSWithUnparsable(NSDictionary<NSString *, NSNumber *> *media) {
    NSMutableDictionary<NSString *, NSNumber *> *unparsable = [media mutableCopy];
    unparsable[@"not a media urn"] = @1;
    return unparsable;
}

/// The fixture manifest at 13 (a file type, two live feeds and a content-only
/// JSON record), kept in `cacheDir` as a fetched manifest is. Answers its
/// media map, and the manifest file's path in *manifestFile.
- (NSDictionary<NSString *, NSNumber *> *)keepManifestIn:(NSString *)cacheDir manifestFile:(NSString *_Nullable *_Nonnull)manifestFile {
    [[NSFileManager defaultManager] createDirectoryAtPath:cacheDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSData *bytes = CSMediaIndexFixture(@"manifest.json");
    NSString *file = [cacheDir stringByAppendingPathComponent:@"manifest.json"];
    XCTAssertTrue([bytes writeToFile:file atomically:NO]);
    *manifestFile = file;
    return [NSJSONSerialization JSONObjectWithData:bytes options:0 error:nil][@"media"];
}

// TEST7186: the media index of a manifest (its file types and its live feeds)
// is worked out once and kept beside it, in its version's folder; read back
// while that manifest file is unchanged, its media URNs are not parsed again; a
// manifest file that changed (fetched again) is read afresh and its index
// replaced; a manifest made in memory, with no file, leaves nothing behind; the
// file types an older release kept are neither read nor removed
- (void)test7186_theMediaIndexIsKeptBesideTheManifestItWasReadFrom {
    NSString *cacheDir = [CSFabricRegistry cacheFolderOfRegistryFolder:[self scratch] manifestVersion:13];
    NSString *manifestFile = nil;
    NSDictionary<NSString *, NSNumber *> *media = [self keepManifestIn:cacheDir manifestFile:&manifestFile];
    NSString *indexFile = [cacheDir stringByAppendingPathComponent:@"media_index.json"];
    NSString *older = [cacheDir stringByAppendingPathComponent:@"file_types.json"];
    [@"an older release's file types" writeToFile:older atomically:NO encoding:NSUTF8StringEncoding error:nil];
    NSError *error = nil;

    XCTAssertEqualObjects([CSFabricRegistry mediaIndexInCacheFolder:cacheDir manifestFile:manifestFile
                                                    manifestVersion:13 media:media error:&error],
                          CSKeptManifestIndex(), @"%@", error);
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:indexFile], @"the media index is kept beside the manifest");

    // The same manifest file, with an entry that is no media URN in the
    // manifest held in memory: the kept answer is given, so no URN of the
    // manifest was parsed.
    NSDictionary<NSString *, NSNumber *> *unparsable = CSWithUnparsable(media);
    XCTAssertEqualObjects([CSFabricRegistry mediaIndexInCacheFolder:cacheDir manifestFile:manifestFile
                                                    manifestVersion:13 media:unparsable error:&error],
                          CSKeptManifestIndex(), @"%@", error);

    // The manifest file changed: the kept index is not its own, and is worked
    // out again and replaced.
    NSMutableDictionary<NSString *, NSNumber *> *more = [media mutableCopy];
    more[@"media:live;random-numbers"] = @4;
    NSDictionary *(^manifestOf)(NSDictionary *) = ^NSDictionary *(NSDictionary *m) {
        return @{@"version": @13, @"previous": @12, @"caps": @{}, @"media": m, @"aliases": @{}, @"dims": @{}};
    };
    [[NSJSONSerialization dataWithJSONObject:manifestOf(more) options:0 error:nil] writeToFile:manifestFile atomically:NO];
    NSDictionary<NSString *, NSArray<NSArray *> *> *again = [CSFabricRegistry mediaIndexInCacheFolder:cacheDir manifestFile:manifestFile
                                                                                     manifestVersion:13 media:more error:&error];
    XCTAssertEqual(again[@"live_feeds"].count, 3u, @"%@ %@", again, error);
    NSDictionary *kept = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:indexFile] options:0 error:nil];
    XCTAssertEqual([kept[@"live_feeds"] count], 3u, @"the kept index is replaced");
    [[NSJSONSerialization dataWithJSONObject:manifestOf(unparsable) options:0 error:nil] writeToFile:manifestFile atomically:NO];
    error = nil;
    XCTAssertNil([CSFabricRegistry mediaIndexInCacheFolder:cacheDir manifestFile:manifestFile
                                           manifestVersion:13 media:unparsable error:&error],
                 @"a manifest file that changed is read afresh");
    XCTAssertEqual(error.code, CSFabricRegistryErrorManifestInvalid, @"%@", error);
    XCTAssertTrue([error.localizedDescription containsString:@"'not a media urn'"], @"%@", error);
    XCTAssertEqualObjects([NSString stringWithContentsOfFile:older encoding:NSUTF8StringEncoding error:nil],
                          @"an older release's file types", @"left alone");

    NSString *memoryDir = [CSFabricRegistry cacheFolderOfRegistryFolder:[self scratch] manifestVersion:13];
    [[NSFileManager defaultManager] createDirectoryAtPath:memoryDir withIntermediateDirectories:YES attributes:nil error:nil];
    error = nil;
    XCTAssertEqualObjects([CSFabricRegistry mediaIndexInCacheFolder:memoryDir manifestFile:nil
                                                    manifestVersion:13 media:media error:&error],
                          CSKeptManifestIndex(), @"%@", error);
    XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:[memoryDir stringByAppendingPathComponent:@"media_index.json"]],
                   @"nothing is kept for a manifest with no file");
}

// TEST7187: a kept media index that cannot be read is an error naming its
// file, never worked out again in silence: one that does not parse, and one
// that lacks a field (as the file types an older release kept do)
- (void)test7187_aCorruptKeptMediaIndexIsAnErrorNamingTheFile {
    NSString *cacheDir = [CSFabricRegistry cacheFolderOfRegistryFolder:[self scratch] manifestVersion:13];
    NSString *manifestFile = nil;
    NSDictionary<NSString *, NSNumber *> *media = [self keepManifestIn:cacheDir manifestFile:&manifestFile];
    NSString *indexFile = [cacheDir stringByAppendingPathComponent:@"media_index.json"];
    NSString *sha = [NSJSONSerialization JSONObjectWithData:CSMediaIndexFixture(@"rs.json") options:0 error:nil][@"manifest_sha256"];
    NSString *lacking = [[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:@{@"manifest_sha256": sha, @"file_types": @[]}
                                                                                       options:0 error:nil]
                                              encoding:NSUTF8StringEncoding];
    for (NSString *corrupt in @[@"{\"manifest_sha256\": \"ab", lacking]) {
        [corrupt writeToFile:indexFile atomically:NO encoding:NSUTF8StringEncoding error:nil];
        NSError *error = nil;
        XCTAssertNil([CSFabricRegistry mediaIndexInCacheFolder:cacheDir manifestFile:manifestFile
                                               manifestVersion:13 media:media error:&error], @"a corrupt index is an error");
        XCTAssertEqualObjects(error.domain, CSFabricRegistryErrorDomain);
        XCTAssertEqual(error.code, CSFabricRegistryErrorCache, @"%@", error);
        XCTAssertTrue([error.localizedDescription containsString:indexFile], @"names the file: %@", error);
        XCTAssertTrue([error.localizedDescription containsString:@"corrupt"], @"%@", error);
        XCTAssertEqualObjects([NSString stringWithContentsOfFile:indexFile encoding:NSUTF8StringEncoding error:nil], corrupt,
                              @"the file is left for whoever reads the error");
    }
}

// TEST7405: every capdag library reads the media index any of them wrote: each
// one's index of the fixture manifest is read back, not worked out again, and
// gives the same file types and live feeds; and the index this library writes
// is the one its fixture holds, byte for byte
- (void)test7405_everyLibraryReadsTheMediaIndexAnyOfThemWrote {
    for (NSString *library in CSMediaIndexLibraries()) {
        NSString *cacheDir = [CSFabricRegistry cacheFolderOfRegistryFolder:[self scratch] manifestVersion:13];
        NSString *manifestFile = nil;
        NSDictionary<NSString *, NSNumber *> *media = [self keepManifestIn:cacheDir manifestFile:&manifestFile];
        XCTAssertTrue([CSMediaIndexFixture([library stringByAppendingPathExtension:@"json"])
                          writeToFile:[cacheDir stringByAppendingPathComponent:@"media_index.json"] atomically:NO]);
        // An entry that is no media URN in the manifest held in memory: only
        // an index read back answers.
        NSError *error = nil;
        XCTAssertEqualObjects([CSFabricRegistry mediaIndexInCacheFolder:cacheDir manifestFile:manifestFile
                                                        manifestVersion:13 media:CSWithUnparsable(media) error:&error],
                              CSKeptManifestIndex(), @"the index %@ wrote: %@", library, error);
    }

    NSString *cacheDir = [CSFabricRegistry cacheFolderOfRegistryFolder:[self scratch] manifestVersion:13];
    NSString *manifestFile = nil;
    NSDictionary<NSString *, NSNumber *> *media = [self keepManifestIn:cacheDir manifestFile:&manifestFile];
    NSError *error = nil;
    XCTAssertNotNil([CSFabricRegistry mediaIndexInCacheFolder:cacheDir manifestFile:manifestFile
                                              manifestVersion:13 media:media error:&error], @"%@", error);
    NSData *written = [NSData dataWithContentsOfFile:[cacheDir stringByAppendingPathComponent:@"media_index.json"]];
    XCTAssertEqualObjects(written, CSMediaIndexFixture(@"objc.json"),
                          @"the Objective-C library writes the index its fixture holds; it wrote:\n%@",
                          [[NSString alloc] initWithData:written encoding:NSUTF8StringEncoding]);
}

#pragma mark - The ends-on answers kept beside the manifest (Rust registry.rs: TEST7443-TEST7445)

/// The nodes the ends-on fixtures answer: one whose two parts end on two
/// definitions, one that ends on itself, one with a part no definition is
/// (jpeg), and `media:`, which is no published definition.
static NSArray<NSString *> *CSEndsOnNodes(void) {
    return @[@"media:enc=utf8;ext=csv;fmt=csv;?list;record", @"media:ext=pdf;pdf", @"media:ext=jpeg|png;image", @"media:"];
}

/// The fixture `name` of the ends-on answers every capdag library keeps: the
/// manifest file they were worked out for (`manifest.json`: a CSV record with
/// and without list, a PDF, a PNG and `media:`), and what each library kept
/// for CSEndsOnNodes.
static NSData *CSEndsOnFixture(NSString *name) {
    NSString *path = [NSString stringWithUTF8String:__FILE__];
    path = [[[path stringByDeletingLastPathComponent] stringByDeletingLastPathComponent]
            stringByAppendingPathComponent:[@"Fixtures/ends_on" stringByAppendingPathComponent:name]];
    NSData *bytes = [NSData dataWithContentsOfFile:path];
    if (!bytes) {
        [NSException raise:NSInternalInconsistencyException format:@"the fixture %@ cannot be read", path];
    }
    return bytes;
}

/// Each of `urns`, parsed.
static NSArray<CSMediaUrn *> *CSMediaUrnsOf(NSArray<NSString *> *urns) {
    NSMutableArray<CSMediaUrn *> *parsed = [NSMutableArray arrayWithCapacity:urns.count];
    for (NSString *urn in urns) {
        NSError *error = nil;
        CSMediaUrn *one = [CSMediaUrn fromString:urn error:&error];
        if (!one) {
            [NSException raise:NSInternalInconsistencyException format:@"'%@' is no media URN: %@", urn, error];
        }
        [parsed addObject:one];
    }
    return parsed;
}

/// `ending` with each answer as its URNs' text, in the order the model gave
/// them.
static NSDictionary<NSString *, NSArray<NSString *> *> *CSEndsOnTexts(NSDictionary<NSString *, NSArray<CSMediaUrn *> *> *ending) {
    NSMutableDictionary<NSString *, NSArray<NSString *> *> *texts = [NSMutableDictionary dictionary];
    for (NSString *node in ending) {
        NSMutableArray<NSString *> *ends = [NSMutableArray array];
        for (CSMediaUrn *end in ending[node]) {
            [ends addObject:[end toString]];
        }
        texts[node] = ends;
    }
    return texts;
}

/// What the proved endsOn answers for CSEndsOnNodes against the fixture
/// manifest's published media, each node that ends on them.
static NSDictionary<NSString *, NSArray<NSString *> *> *CSEndsOnAnswers(void) {
    return @{@"media:enc=utf8;ext=csv;fmt=csv;?list;record": @[@"media:enc=utf8;ext=csv;fmt=csv;record",
                                                                @"media:enc=utf8;ext=csv;fmt=csv;list;record"],
             @"media:ext=pdf;pdf": @[@"media:ext=pdf;pdf"]};
}

/// The ends-on fixture manifest at 13, kept in `cacheDir` as a fetched
/// manifest is. Answers its media map, and the manifest file's path in
/// *manifestFile.
- (NSDictionary<NSString *, NSNumber *> *)keepEndsOnManifestIn:(NSString *)cacheDir manifestFile:(NSString *_Nullable *_Nonnull)manifestFile {
    [[NSFileManager defaultManager] createDirectoryAtPath:cacheDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSData *bytes = CSEndsOnFixture(@"manifest.json");
    NSString *file = [cacheDir stringByAppendingPathComponent:@"manifest.json"];
    XCTAssertTrue([bytes writeToFile:file atomically:NO]);
    *manifestFile = file;
    return [NSJSONSerialization JSONObjectWithData:bytes options:0 error:nil][@"media"];
}

/// The nodes of CSEndsOnNodes, and `more`, each that ends on the published
/// media of the manifest `media` kept at `manifestFile` in `cacheDir`, with
/// the answers as text; `*held` as nodes:endingOnPublishedInCacheFolder: takes
/// and leaves it. Fails the test on an error.
- (NSDictionary<NSString *, NSArray<NSString *> *> *)endingIn:(NSString *)cacheDir
                                                 manifestFile:(nullable NSString *)manifestFile
                                                        media:(NSDictionary<NSString *, NSNumber *> *)media
                                                         more:(NSArray<NSString *> *)more
                                                         held:(CSPublishedEnds *_Nullable *_Nonnull)held {
    NSError *error = nil;
    NSDictionary<NSString *, NSArray<CSMediaUrn *> *> *ending =
        [CSFabricRegistry nodes:CSMediaUrnsOf([CSEndsOnNodes() arrayByAddingObjectsFromArray:more])
            endingOnPublishedInCacheFolder:cacheDir
                              manifestFile:manifestFile
                           manifestVersion:13
                                     media:^NSDictionary<NSString *, NSNumber *> *{ return media; }
                                      held:held
                                     error:&error];
    XCTAssertNotNil(ending, @"%@", error);
    return CSEndsOnTexts(ending ?: @{});
}

// TEST7443: the proved endsOn's answers for a graph's nodes are worked out once
// per node and kept beside the manifest they were worked out from: the same
// nodes are answered alike with the kept file and without it, and with it the
// manifest's media are not read at all; a node the file does not hold yet is
// worked out and added, the others kept; a manifest file that changed has its
// answers worked out afresh and replaced; a manifest made in memory keeps
// nothing
- (void)test7443_endsOnAnswersAreKeptBesideTheManifest {
    NSString *cacheDir = [CSFabricRegistry cacheFolderOfRegistryFolder:[self scratch] manifestVersion:13];
    NSString *manifestFile = nil;
    NSDictionary<NSString *, NSNumber *> *media = [self keepEndsOnManifestIn:cacheDir manifestFile:&manifestFile];
    NSString *keptFile = [cacheDir stringByAppendingPathComponent:@"ends_on.json"];

    // Without the file: worked out by the model, and the same as the model
    // answers each node itself.
    NSMutableArray<CSMediaUrn *> *published = [NSMutableArray array];
    for (CSMediaUrn *urn in CSMediaUrnsOf(media.allKeys)) {
        if (![urn isTop]) [published addObject:urn];
    }
    [published sortUsingComparator:^NSComparisonResult(CSMediaUrn *a, CSMediaUrn *b) { return [a compareStructurally:b]; }];
    NSMutableDictionary<NSString *, NSArray<CSMediaUrn *> *> *byTheModel = [NSMutableDictionary dictionary];
    for (CSMediaUrn *node in CSMediaUrnsOf(CSEndsOnNodes())) {
        NSArray<CSMediaUrn *> *ends = [node endsOn:published];
        if (ends) byTheModel[[node toString]] = ends;
    }
    XCTAssertEqualObjects(CSEndsOnTexts(byTheModel), CSEndsOnAnswers());
    NSUInteger parses = [CSFabricRegistry publishedMediaParses];
    CSPublishedEnds *held = nil;
    XCTAssertEqualObjects([self endingIn:cacheDir manifestFile:manifestFile media:media more:@[] held:&held], CSEndsOnAnswers());
    XCTAssertEqual([CSFabricRegistry publishedMediaParses], parses + 1, @"the manifest's media are parsed once");
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:keptFile], @"the answers are kept beside the manifest");

    // With the file, in a registry that holds nothing yet, and an entry that is
    // no media URN in the manifest held in memory: the same answers, and no URN
    // of the manifest was parsed.
    held = nil;
    XCTAssertEqualObjects([self endingIn:cacheDir manifestFile:manifestFile media:CSWithUnparsable(media) more:@[] held:&held],
                          CSEndsOnAnswers());
    XCTAssertEqual([CSFabricRegistry publishedMediaParses], parses + 1, @"the kept answers are read, the manifest's media are not");

    // A node the file does not hold yet: worked out and added, the others kept.
    NSDictionary<NSString *, NSArray<NSString *> *> *withPng =
        [self endingIn:cacheDir manifestFile:manifestFile media:media more:@[@"media:ext=png;image;png"] held:&held];
    XCTAssertEqualObjects(withPng[@"media:ext=png;image;png"], @[@"media:ext=png;image;png"]);
    XCTAssertEqual([CSFabricRegistry publishedMediaParses], parses + 2, @"a node not answered yet is worked out");
    NSDictionary *kept = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:keptFile] options:0 error:nil][@"ends_on"];
    XCTAssertEqual(kept.count, CSEndsOnNodes().count + 1, @"every node asked about is kept: %@", kept);
    XCTAssertEqualObjects(kept[@"media:ext=jpeg|png;image"], [NSNull null], @"a node that ends on nothing is kept as such");
    held = nil;
    [self endingIn:cacheDir manifestFile:manifestFile media:CSWithUnparsable(media) more:@[@"media:ext=png;image;png"] held:&held];
    XCTAssertEqual([CSFabricRegistry publishedMediaParses], parses + 2, @"every one of them is read back");

    // The manifest file changed, and now publishes both shapes of the image
    // node: the kept answers are not its own, and are worked out again and
    // replaced.
    NSMutableDictionary<NSString *, NSNumber *> *more = [media mutableCopy];
    more[@"media:ext=jpeg;image"] = @1;
    more[@"media:ext=png;image"] = @1;
    NSDictionary *manifest = @{@"version": @13, @"previous": @12, @"caps": @{}, @"media": more, @"aliases": @{}, @"dims": @{}};
    [[NSJSONSerialization dataWithJSONObject:manifest options:0 error:nil] writeToFile:manifestFile atomically:NO];
    held = nil;
    NSDictionary<NSString *, NSArray<NSString *> *> *again = [self endingIn:cacheDir manifestFile:manifestFile media:more more:@[] held:&held];
    XCTAssertEqualObjects(again[@"media:ext=jpeg|png;image"], (@[@"media:ext=jpeg;image", @"media:ext=png;image"]));
    XCTAssertEqual([CSFabricRegistry publishedMediaParses], parses + 3, @"a manifest file that changed is read afresh");
    kept = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:keptFile] options:0 error:nil][@"ends_on"];
    XCTAssertEqual(kept.count, CSEndsOnNodes().count, @"the kept answers are replaced: %@", kept);

    NSString *memoryDir = [CSFabricRegistry cacheFolderOfRegistryFolder:[self scratch] manifestVersion:13];
    [[NSFileManager defaultManager] createDirectoryAtPath:memoryDir withIntermediateDirectories:YES attributes:nil error:nil];
    held = nil;
    XCTAssertEqualObjects([self endingIn:memoryDir manifestFile:nil media:media more:@[] held:&held], CSEndsOnAnswers());
    XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:[memoryDir stringByAppendingPathComponent:@"ends_on.json"]],
                   @"nothing is kept for a manifest with no file");
}

// TEST7444: kept ends-on answers that cannot be read are an error naming their
// file and saying how to have them worked out again, never taken for answers
// or worked out again in silence: a file that does not parse, one that lacks a
// field, and one naming what is no media URN
- (void)test7444_corruptKeptEndsOnAnswersAreAnErrorNamingTheFile {
    NSString *cacheDir = [CSFabricRegistry cacheFolderOfRegistryFolder:[self scratch] manifestVersion:13];
    NSString *manifestFile = nil;
    NSDictionary<NSString *, NSNumber *> *media = [self keepEndsOnManifestIn:cacheDir manifestFile:&manifestFile];
    NSString *keptFile = [cacheDir stringByAppendingPathComponent:@"ends_on.json"];
    NSString *sha = [NSJSONSerialization JSONObjectWithData:CSEndsOnFixture(@"rs.json") options:0 error:nil][@"manifest_sha256"];
    NSString *(^json)(NSDictionary *) = ^NSString *(NSDictionary *object) {
        return [[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:object options:0 error:nil]
                                     encoding:NSUTF8StringEncoding];
    };
    NSArray<NSString *> *corrupts = @[@"{\"manifest_sha256\": \"ab",
                                      json(@{@"manifest_sha256": sha}),
                                      json(@{@"manifest_sha256": sha, @"ends_on": @{@"media:ext=pdf;pdf": @[@"not a media urn"]}})];
    for (NSString *corrupt in corrupts) {
        [corrupt writeToFile:keptFile atomically:NO encoding:NSUTF8StringEncoding error:nil];
        NSError *error = nil;
        CSPublishedEnds *held = nil;
        NSDictionary<NSString *, NSArray<CSMediaUrn *> *> *ending =
            [CSFabricRegistry nodes:CSMediaUrnsOf(CSEndsOnNodes())
                endingOnPublishedInCacheFolder:cacheDir
                                  manifestFile:manifestFile
                               manifestVersion:13
                                         media:^NSDictionary<NSString *, NSNumber *> *{ return media; }
                                          held:&held
                                         error:&error];
        XCTAssertNil(ending, @"corrupt answers are an error");
        XCTAssertEqualObjects(error.domain, CSFabricRegistryErrorDomain);
        XCTAssertEqual(error.code, CSFabricRegistryErrorCache, @"%@", error);
        XCTAssertTrue([error.localizedDescription containsString:keptFile], @"names the file: %@", error);
        XCTAssertTrue([error.localizedDescription containsString:@"corrupt"], @"%@", error);
        XCTAssertTrue([error.localizedDescription containsString:@"remove the file, or run `capdag cache clear`"], @"%@", error);
        XCTAssertEqualObjects([NSString stringWithContentsOfFile:keptFile encoding:NSUTF8StringEncoding error:nil], corrupt,
                              @"the file is left for whoever reads the error");
    }
}

// TEST7445: every capdag library reads the ends-on answers any of them kept:
// each one's answers for the fixture nodes are read back, not worked out
// again, and are the same; and the answers this library keeps are the ones
// its fixture holds, byte for byte
- (void)test7445_everyLibraryReadsTheEndsOnAnswersAnyOfThemKept {
    NSUInteger parses = [CSFabricRegistry publishedMediaParses];
    for (NSString *library in CSMediaIndexLibraries()) {
        NSString *cacheDir = [CSFabricRegistry cacheFolderOfRegistryFolder:[self scratch] manifestVersion:13];
        NSString *manifestFile = nil;
        NSDictionary<NSString *, NSNumber *> *media = [self keepEndsOnManifestIn:cacheDir manifestFile:&manifestFile];
        XCTAssertTrue([CSEndsOnFixture([library stringByAppendingPathExtension:@"json"])
                          writeToFile:[cacheDir stringByAppendingPathComponent:@"ends_on.json"] atomically:NO]);
        CSPublishedEnds *held = nil;
        XCTAssertEqualObjects([self endingIn:cacheDir manifestFile:manifestFile media:CSWithUnparsable(media) more:@[] held:&held],
                              CSEndsOnAnswers(), @"the answers %@ kept", library);
    }
    XCTAssertEqual([CSFabricRegistry publishedMediaParses], parses, @"every library's answers are read back");

    NSString *cacheDir = [CSFabricRegistry cacheFolderOfRegistryFolder:[self scratch] manifestVersion:13];
    NSString *manifestFile = nil;
    NSDictionary<NSString *, NSNumber *> *media = [self keepEndsOnManifestIn:cacheDir manifestFile:&manifestFile];
    CSPublishedEnds *held = nil;
    [self endingIn:cacheDir manifestFile:manifestFile media:media more:@[] held:&held];
    NSData *written = [NSData dataWithContentsOfFile:[cacheDir stringByAppendingPathComponent:@"ends_on.json"]];
    XCTAssertEqualObjects(written, CSEndsOnFixture(@"objc.json"),
                          @"the Objective-C library keeps the answers its fixture holds; it wrote:\n%@",
                          [[NSString alloc] initWithData:written encoding:NSUTF8StringEncoding]);
}

/// The live-source definitions of `registry`, failing the test on an error.
- (NSArray<NSArray<NSString *> *> *)liveSourceDefsOf:(CSFabricRegistry *)registry {
    XCTestExpectation *done = [self expectationWithDescription:@"live source defs"];
    __block NSArray<NSArray<NSString *> *> *answer = nil;
    [registry liveSourceDefs:^(NSArray<NSArray<NSString *> *> *defs, NSError *error) {
        XCTAssertNotNil(defs, @"%@", error);
        answer = defs;
        [done fulfill];
    }];
    [self waitForExpectations:@[done] timeout:60];
    return answer;
}

/// The file type bookends of `registry`, failing the test on an error.
- (NSArray<CSMediaUrn *> *)fileTypeBookendsOf:(CSFabricRegistry *)registry {
    XCTestExpectation *done = [self expectationWithDescription:@"file type bookends"];
    __block NSArray<CSMediaUrn *> *answer = nil;
    [registry fileTypeBookends:^(NSArray<CSMediaUrn *> *bookends, NSError *error) {
        XCTAssertNotNil(bookends, @"%@", error);
        answer = bookends;
        [done fulfill];
    }];
    [self waitForExpectations:@[done] timeout:60];
    return answer;
}

// TEST7404: the media of the pinned manifest are read once to tell its live
// feeds and its file types: asking for the live feeds and the file types again,
// any number of times, reads none of them again. A manifest whose media changed
// is read again, once, and answers with its new feed.
- (void)test7404_theLiveFeedsOfAManifestAreReadFromItOnce {
    CSFabricRegistry *registry = [[CSFabricRegistry alloc] initForTest];
    NSDictionary *(^feed)(NSString *) = ^NSDictionary *(NSString *urn) {
        return @{@"urn": urn, @"version": @1, @"media_type": @"application/x-live-feed-reference",
                 @"title": [urn stringByAppendingString:@" feed"],
                 @"metadata": @{@"direction": @"in", @"content": @"media:audio;audio-frames;pcm"}};
    };
    NSError *seedError = nil;
    XCTAssertTrue([registry addMediaDef:feed(@"media:audio;live;microphone") error:&seedError], @"%@", seedError);
    XCTAssertTrue(([registry addMediaDef:@{@"urn": @"media:audio;audio-frames;pcm", @"version": @1,
                                           @"media_type": @"audio/x-raw", @"title": @"PCM"} error:&seedError]), @"%@", seedError);
    XCTAssertTrue(([registry addMediaDef:@{@"urn": @"media:enc=utf8;ext=csv;fmt=csv;list;record", @"version": @1,
                                           @"media_type": @"text/csv", @"title": @"CSV", @"extensions": @[@"csv"]}
                                   error:&seedError]), @"%@", seedError);
    XCTAssertEqual(registry.mediaIndexReads, 0u, @"nothing has asked yet");

    for (int i = 0; i < 5; i++) {
        XCTAssertEqual([self liveSourceDefsOf:registry].count, 1u);
        XCTAssertEqual([self fileTypeBookendsOf:registry].count, 1u);
    }
    XCTAssertEqual(registry.mediaIndexReads, 1u, @"the manifest's media are read once");

    XCTAssertTrue([registry addMediaDef:feed(@"media:live;market-quotes") error:&seedError], @"%@", seedError);
    for (int i = 0; i < 5; i++) {
        XCTAssertEqual([self liveSourceDefsOf:registry].count, 2u, @"the new feed is the manifest's");
    }
    XCTAssertEqual(registry.mediaIndexReads, 2u, @"a manifest whose media changed is read again, once");
}

// TEST7436: a live media definition says which way its feed runs: one with no
// direction, or another than in or out, is an error naming it; a live source is
// listed by liveSourceDefs: and not by liveOutputDefs:, a live output the other
// way round.
- (void)test7436_aLiveDefinitionSaysWhichWayItsFeedRuns {
    NSString *record = @"media:enc=utf8;fmt=json;record";
    NSDictionary *(^live)(NSString *, NSDictionary *) = ^NSDictionary *(NSString *urn, NSDictionary *metadata) {
        return @{@"urn": urn, @"version": @1, @"media_type": @"application/x-live-feed-reference",
                 @"title": [urn stringByAppendingString:@" feed"], @"metadata": metadata};
    };
    NSError *(^refusal)(CSFabricRegistry *, BOOL) = ^NSError *(CSFabricRegistry *registry, BOOL outputs) {
        XCTestExpectation *done = [self expectationWithDescription:@"live defs"];
        __block NSError *refused = nil;
        void (^answer)(NSArray<NSArray<NSString *> *> *, NSError *) = ^(NSArray<NSArray<NSString *> *> *defs, NSError *error) {
            XCTAssertNil(defs, @"refused");
            refused = error;
            [done fulfill];
        };
        if (outputs) {
            [registry liveOutputDefs:answer];
        } else {
            [registry liveSourceDefs:answer];
        }
        [self waitForExpectations:@[done] timeout:60];
        return refused;
    };
    NSError *seedError = nil;

    CSFabricRegistry *quiet = [[CSFabricRegistry alloc] initForTest];
    XCTAssertTrue([quiet addMediaDef:live(@"media:live;quiet", @{@"content": record}) error:&seedError], @"%@", seedError);
    NSError *refused = refusal(quiet, NO);
    XCTAssertTrue([refused.localizedDescription containsString:@"live media def 'media:live;quiet' says no direction its feed runs"],
                  @"%@", refused);

    CSFabricRegistry *sideways = [[CSFabricRegistry alloc] initForTest];
    XCTAssertTrue([sideways addMediaDef:live(@"media:live;sideways", @{@"direction": @"both", @"content": record}) error:&seedError],
                  @"%@", seedError);
    refused = refusal(sideways, YES);
    XCTAssertTrue([refused.localizedDescription containsString:@"both"], @"%@", refused);

    CSFabricRegistry *registry = [[CSFabricRegistry alloc] initForTest];
    XCTAssertTrue([registry addMediaDef:live(@"media:audio;live;microphone",
                                             @{@"direction": @"in", @"content": @"media:audio;audio-frames;pcm"}) error:&seedError],
                  @"%@", seedError);
    XCTAssertTrue([registry addMediaDef:live(@"media:live;socket", @{@"direction": @"out", @"content": record}) error:&seedError],
                  @"%@", seedError);
    NSArray<NSArray<NSString *> *> *sources = [self liveSourceDefsOf:registry];
    XCTAssertEqual(sources.count, 1u, @"a live output is no source");
    XCTAssertEqualObjects(sources.firstObject[0], @"media:audio;live;microphone");
    XCTestExpectation *listed = [self expectationWithDescription:@"live output defs"];
    __block NSArray<NSArray<NSString *> *> *outputs = nil;
    [registry liveOutputDefs:^(NSArray<NSArray<NSString *> *> *defs, NSError *error) {
        XCTAssertNotNil(defs, @"%@", error);
        outputs = defs;
        [listed fulfill];
    }];
    [self waitForExpectations:@[listed] timeout:60];
    XCTAssertEqual(outputs.count, 1u, @"a live source is no output");
    XCTAssertEqualObjects(outputs.firstObject[0], @"media:live;socket");
    XCTAssertEqualObjects(outputs.firstObject[1], record);
}

#pragma mark - Complete kinds (Rust detection.rs: TEST7331-TEST7339)

static NSString *const CSKindProse = @"media:enc=utf8;ext=txt;text=prose";
static NSString *const CSKindPip = @"media:enc=utf8;ext=txt;text=pip-requirements";
static NSString *const CSPipPattern = @"^(?:[A-Za-z0-9][A-Za-z0-9._-]*(?:[<>=!~]=?[^\\s]+)?\\s*(?:#.*)?\\n?)+$";
static NSString *const CSKindTypeScript = @"media:enc=utf8;ext=typescript";
static NSString *const CSKindTransportStream = @"media:ext=ts;video";
static NSString *const CSKindJson = @"media:enc=utf8;ext=json;fmt=json";
static NSString *const CSKindJsonRecord = @"media:enc=utf8;ext=json;fmt=json;record";
static NSString *const CSKindJsonList = @"media:enc=utf8;ext=json;fmt=json;list";
static NSString *const CSKindJsonRecords = @"media:enc=utf8;ext=json;fmt=json;list;record";

- (CSMediaUrn *)kind:(NSString *)urn {
    NSError *error = nil;
    CSMediaUrn *parsed = [CSMediaUrn fromString:urn error:&error];
    XCTAssertNotNil(parsed, @"%@", error);
    return parsed;
}

- (NSArray<CSMediaUrn *> *)kinds:(NSArray<NSString *> *)urns {
    NSMutableArray<CSMediaUrn *> *out = [NSMutableArray array];
    for (NSString *urn in urns) [out addObject:[self kind:urn]];
    return out;
}

- (CSFileMediaCandidate *)candidate:(NSString *)urn pattern:(nullable NSString *)pattern {
    CSFileMediaCandidate *candidate = [CSFileMediaCandidate new];
    candidate.urn = [self kind:urn];
    candidate.validation = pattern ? @{@"pattern": pattern} : nil;
    return candidate;
}

/// What stands, as text; a failure when the file is refused.
- (NSArray<NSString *> *)standing:(NSString *)content
                       candidates:(NSArray<CSFileMediaCandidate *> *)candidates
                           owners:(NSArray<NSString *> *)owners
                           claims:(NSArray<NSString *> *)claims {
    NSString *failure = nil;
    CSTwoKinds *refused = nil;
    NSArray<CSMediaUrn *> *survivors = CSSurvivingCandidates([content dataUsingEncoding:NSUTF8StringEncoding], YES, candidates,
                                                             [self kinds:owners], [self kinds:claims], &refused, &failure);
    XCTAssertNil(refused, @"the file is not refused: %@ or %@", [refused.first toString], [refused.second toString]);
    XCTAssertNotNil(survivors, @"%@", failure);
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (CSMediaUrn *urn in survivors) [out addObject:[urn toString]];
    return out;
}

/// The two kinds that refuse the file, and whether its bytes prove both.
- (NSArray *)refused:(NSString *)content
          candidates:(NSArray<CSFileMediaCandidate *> *)candidates
              owners:(NSArray<NSString *> *)owners
              claims:(NSArray<NSString *> *)claims {
    NSString *failure = nil;
    CSTwoKinds *refused = nil;
    NSArray<CSMediaUrn *> *survivors = CSSurvivingCandidates([content dataUsingEncoding:NSUTF8StringEncoding], YES, candidates,
                                                             [self kinds:owners], [self kinds:claims], &refused, &failure);
    XCTAssertNil(survivors, @"the file is refused");
    XCTAssertNotNil(refused, @"the file is refused: %@", failure);
    return @[[refused.first toString], [refused.second toString], @(refused.proven)];
}

- (CSFabricRegistry *)registryOfExtension:(NSString *)extension kinds:(NSArray<NSString *> *)kinds {
    CSFabricRegistry *registry = [[CSFabricRegistry alloc] initForTest];
    for (NSString *kind in kinds) {
        NSError *seedError = nil;
        XCTAssertTrue(([registry addMediaDef:@{@"urn": kind, @"title": kind, @"media_type": @"application/octet-stream",
                                               @"extensions": @[extension]} error:&seedError]), @"%@", seedError);
    }
    return registry;
}

// TEST7331: an extension's file types are listed in the structural order of
// their URNs, never by their text: of two equally specific types whose URNs'
// text sorts the other way (`file-path` before `file;` as text, `file` before
// `file-path` as a key), the one whose tags say less first comes first, and a
// host that cannot ask takes it.
- (void)test7331_fileTypesOfAnExtensionAreInStructuralOrder {
    CSFabricRegistry *registry = [self registryOfExtension:@"foo"
                                                     kinds:@[@"media:ext=foo;file-path;sample", @"media:ext=foo;file;sample"]];
    NSMutableArray<NSString *> *urns = [NSMutableArray array];
    for (NSString *urn in [self urnsOf:registry extension:@"foo"]) [urns addObject:[[self kind:urn] toString]];
    NSString *first = [[self kind:@"media:ext=foo;file;sample"] toString];
    NSString *second = [[self kind:@"media:ext=foo;file-path;sample"] toString];
    XCTAssertEqual([second compare:first options:NSLiteralSearch], NSOrderedAscending, @"the URNs' text sorts the other way");
    XCTAssertEqualObjects(urns, (@[first, second]));
    NSError *error = nil;
    XCTAssertEqualObjects(CSPrimaryMedia(urns, &error), first,
                          @"of two equally specific types, the structurally first is the primary: %@", error);
}

// TEST7332: a `.txt` is presumed prose by its extension, and what its bytes
// prove outweighs that presumption: content pip requirements' pattern matches
// is pip requirements alone, and any other `.txt` (prose, empty) is prose
// alone. The two are values of one key, so no file is both.
- (void)test7332_aProvenKindOutweighsThePresumptionItIsDisjointFrom {
    NSArray *candidates = @[[self candidate:CSKindProse pattern:nil], [self candidate:CSKindPip pattern:CSPipPattern]];
    XCTAssertEqualObjects(([self standing:@"requests==2.31.0\nnumpy>=1.26\n" candidates:candidates owners:@[] claims:@[]]),
                          @[CSKindPip], @"a requirements file is pip requirements alone");
    for (NSString *prose in @[@"Dear reader, this is a note.\n", @""]) {
        XCTAssertEqualObjects(([self standing:prose candidates:candidates owners:@[] claims:@[]]), @[CSKindProse],
                              @"%@ is prose alone", prose);
    }
}

// TEST7333: an owned candidate a consulted cartridge claims is proven, so the
// presumption disjoint from it falls; unclaimed, it does not stand and the
// presumption does.
- (void)test7333_aClaimedCandidateMakesThePresumptionFall {
    NSArray *candidates = @[[self candidate:CSKindProse pattern:nil], [self candidate:CSKindPip pattern:nil]];
    XCTAssertEqualObjects(([self standing:@"requests\n" candidates:candidates owners:@[CSKindPip] claims:@[CSKindPip]]),
                          @[CSKindPip]);
    XCTAssertEqualObjects(([self standing:@"requests\n" candidates:candidates owners:@[CSKindPip] claims:@[]]),
                          @[CSKindProse]);
}

// TEST7334: two candidates of one extension that no file is at once, neither
// ruled nor owned, both stand on the extension alone: detection refuses the
// file, naming both, rather than calling it two things.
- (void)test7334_twoUnprovenDisjointCandidatesRefuseTheFile {
    CSFabricRegistry *registry = [self registryOfExtension:@"ts" kinds:@[CSKindTypeScript, CSKindTransportStream]];
    NSString *path = [self write:@"main.ts" content:@"export const x = 1;\n"];
    NSError *error = nil;
    XCTAssertNil([self detectWithoutAdapters:path registry:registry error:&error]);
    XCTAssertEqual(error.code, CSInputResolverErrorTwoKinds, @"%@", error);
    XCTAssertEqualObjects((@[error.userInfo[CSInputResolverFirstKindKey], error.userInfo[CSInputResolverSecondKindKey],
                             error.userInfo[CSInputResolverProvenKey]]),
                          (@[CSKindTypeScript, CSKindTransportStream, @NO]));
    XCTAssertEqualObjects(error.localizedDescription, ([NSString stringWithFormat:
        @"%@ could be '%@' or '%@': nothing in its bytes proves either, and no file is both",
        path, CSKindTypeScript, CSKindTransportStream]));
}

// TEST7335: of two disjoint candidates of one extension, the one a consulted
// cartridge owns and claims stands alone.
- (void)test7335_aClaimSettlesTwoDisjointCandidates {
    NSArray *candidates = @[[self candidate:CSKindTypeScript pattern:nil], [self candidate:CSKindTransportStream pattern:nil]];
    XCTAssertEqualObjects(([self standing:@"G" candidates:candidates owners:@[CSKindTransportStream]
                                   claims:@[CSKindTransportStream]]), @[CSKindTransportStream]);
}

// TEST7336: two disjoint candidates whose content rules the file both meets:
// its evidence contradicts itself, and the file is refused, naming both as
// proven.
- (void)test7336_twoProvenDisjointCandidatesRefuseTheFile {
    NSArray *candidates = @[[self candidate:CSKindProse pattern:@"."], [self candidate:CSKindPip pattern:CSPipPattern]];
    XCTAssertEqualObjects(([self refused:@"requests\n" candidates:candidates owners:@[] claims:@[]]),
                          (@[CSKindProse, CSKindPip, @YES]));
}

// TEST7337: a cartridge that owns two disjoint candidates and claims both
// proves two things no file is: the file is refused, naming both as proven.
- (void)test7337_aCartridgeClaimingTwoDisjointKindsRefusesTheFile {
    NSArray *candidates = @[[self candidate:CSKindJsonList pattern:nil], [self candidate:CSKindJsonRecord pattern:nil]];
    XCTAssertEqualObjects(([self refused:@"{}" candidates:candidates owners:@[CSKindJson]
                                  claims:@[CSKindJsonRecord, CSKindJsonList]]),
                          (@[CSKindJsonList, CSKindJsonRecord, @YES]));
}

// TEST7338: candidates and claims are complete kinds. With the four JSON file
// types owned by an adapter of `media:enc=utf8;ext=json;fmt=json`, the claim of
// a record proves the record alone: read complete, the bare JSON file type is
// JSON that is neither a list nor a record, which a record is not, so it does
// not stand.
- (void)test7338_aClaimProvesOnlyTheKindItNames {
    NSMutableArray *candidates = [NSMutableArray array];
    for (NSString *urn in @[CSKindJson, CSKindJsonList, CSKindJsonRecords, CSKindJsonRecord]) {
        [candidates addObject:[self candidate:urn pattern:nil]];
    }
    XCTAssertEqualObjects(([self standing:@"{\"a\": 1}" candidates:candidates owners:@[CSKindJson] claims:@[CSKindJsonRecord]]),
                          @[CSKindJsonRecord]);
}

// TEST7339: before its content is read, a file of an extension may be any of
// the extension's kinds: each, read complete, is a base, and every one is
// listed, in the candidates' order.
- (void)test7339_extensionMediaListsEveryKindOfTheExtension {
    CSFabricRegistry *registry = [self registryOfExtension:@"json"
                                                     kinds:@[CSKindJson, CSKindJsonRecord, CSKindJsonList, CSKindJsonRecords]];
    NSError *error = nil;
    XCTAssertEqualObjects([self extensionMedia:@"json" registry:registry error:&error],
                          (@[CSKindJson, CSKindJsonList, CSKindJsonRecords, CSKindJsonRecord]), @"%@", error);
}

static NSString *const CSKindTsCode = @"media:code;enc=utf8;ext=typescript;typescript";
static NSString *const CSKindTsVideo = @"media:ext=ts;video";

// TEST7411: a file known by its name alone is the join of its extension's
// kinds, never one of them: a .txt that may be prose, which nothing rules, or
// pip requirements, which a pattern proves, is either, and so
// text=prose|pip-requirements, whose every shape is a file type. Of the two
// equally specific kinds no order picks one. A single kind is itself.
- (void)test7411_aFileByItsExtensionAloneIsTheJoinOfItsKinds {
    CSFabricRegistry *registry = [self registryOfExtension:@"txt" kinds:@[CSKindProse]];
    NSError *seedError = nil;
    XCTAssertTrue(([registry addMediaDef:@{@"urn": CSKindPip, @"title": CSKindPip, @"media_type": @"application/octet-stream",
                                           @"extensions": @[@"txt"], @"validation": @{@"pattern": CSPipPattern}}
                                   error:&seedError]), @"%@", seedError);
    XCTAssertTrue(([registry addMediaDef:@{@"urn": CSKindJson, @"title": CSKindJson, @"media_type": @"application/octet-stream",
                                           @"extensions": @[@"json"]} error:&seedError]), @"%@", seedError);

    NSError *error = nil;
    CSMediaUrn *txt = [self extensionType:@"TXT" registry:registry error:&error];
    XCTAssertNotNil(txt, @"%@", error);
    XCTAssertTrue([txt isEquivalentTo:[self kind:@"media:enc=utf8;ext=txt;text=prose|pip-requirements"]], @"%@", [txt toString]);
    XCTAssertFalse([txt isEquivalentTo:[self kind:CSKindProse]] || [txt isEquivalentTo:[self kind:CSKindPip]],
                   @"neither kind is what it is: %@", [txt toString]);
    CSMediaUrn *json = [self extensionType:@"json" registry:registry error:&error];
    XCTAssertNotNil(json, @"%@", error);
    XCTAssertTrue([json isEquivalentTo:[self kind:CSKindJson]], @"%@", [json toString]);
    XCTAssertNil([self extensionType:@"zzzz" registry:registry error:&error]);
    XCTAssertEqualObjects(error.domain, CSInputResolverErrorDomain);
    XCTAssertEqual(error.code, CSInputResolverErrorUnknownExtension);
    XCTAssertEqualObjects(error.userInfo[CSInputResolverExtensionKey], @"zzzz");
}

// TEST7412: an extension whose kinds join to a type with a shape that is no
// file type names no source, and is refused naming its kinds: a .ts is
// TypeScript or an MPEG transport stream, and their join is open at every key
// where the two differ, so one of its shapes is UTF-8 text with ext=ts, which
// no file type is.
- (void)test7412_anExtensionWhoseJoinIsNoFileTypeNamesNoSource {
    CSFabricRegistry *registry = [self registryOfExtension:@"ts" kinds:@[CSKindTsCode, CSKindTsVideo]];

    NSError *error = nil;
    XCTAssertNil([self extensionType:@"ts" registry:registry error:&error]);
    XCTAssertEqualObjects(error.domain, CSInputResolverErrorDomain);
    XCTAssertEqual(error.code, CSInputResolverErrorNamesNoSource, @"a .ts file is refused as naming no source: %@", error);
    XCTAssertEqualObjects(error.userInfo[CSInputResolverExtensionKey], @"ts");
    XCTAssertEqualObjects(error.userInfo[CSInputResolverKindsKey], (@[CSKindTsCode, CSKindTsVideo]));
    NSString *join = error.userInfo[CSInputResolverJoinKey];
    CSMediaUrn *expected = [CSMediaUrn lub:@[[self kind:CSKindTsCode], [self kind:CSKindTsVideo]]];
    XCTAssertTrue([[self kind:join] isEquivalentTo:expected], @"%@", join);
    NSString *said = [NSString stringWithFormat:@"a .ts file names no source: by its extension alone it is one of '%@' and '%@', "
                                                @"whose join '%@' has a shape that is no file type",
                                                CSKindTsCode, CSKindTsVideo, join];
    XCTAssertEqualObjects(error.localizedDescription, said);
}

static NSString *const CSKindDatText = @"media:enc=utf8;ext=dat";
static NSString *const CSKindDatBinary = @"media:ext=dat;packed";

/// What stands of `bytes`, as text, and the refusal, if any.
- (NSArray<NSString *> *)standingOfBytes:(NSData *)bytes
                                   whole:(BOOL)whole
                              candidates:(NSArray<CSFileMediaCandidate *> *)candidates
                                 refused:(CSTwoKinds *_Nullable *_Nonnull)refused {
    NSString *failure = nil;
    NSArray<CSMediaUrn *> *survivors = CSSurvivingCandidates(bytes, whole, candidates, @[], @[], refused, &failure);
    XCTAssertNil(failure);
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (CSMediaUrn *urn in survivors) [out addObject:[urn toString]];
    return out;
}

// TEST7340: what a kind says of its encoding, its bytes show. A kind that says
// enc=utf8 is refuted by bytes that are no UTF-8, whatever rules it declares,
// so the other kind of its extension stands alone; UTF-8 bytes prove nothing,
// and the two kinds, unproven, refuse the file. A character the read window of
// a longer file divides at its end is the window's, not the encoding's; the
// same cut ending a whole file is no UTF-8.
- (void)test7340_aKindSayingUtf8IsRefutedByBytesThatAreNoUtf8 {
    const uint8_t binaryBytes[] = {0xff, 0xfe, 0x00};
    NSData *binary = [NSData dataWithBytes:binaryBytes length:sizeof binaryBytes];
    NSArray *candidates = @[[self candidate:CSKindDatText pattern:nil], [self candidate:CSKindDatBinary pattern:nil]];
    CSTwoKinds *refused = nil;
    XCTAssertEqualObjects([self standingOfBytes:binary whole:YES candidates:candidates refused:&refused], @[CSKindDatBinary]);
    XCTAssertNil(refused);
    XCTAssertEqualObjects(([self refused:@"plain words" candidates:candidates owners:@[] claims:@[]]),
                          (@[CSKindDatText, CSKindDatBinary, @NO]), @"UTF-8 bytes refute nothing and prove nothing");
    NSArray *ruled = @[[self candidate:CSKindDatText pattern:@".*"], [self candidate:CSKindDatBinary pattern:nil]];
    XCTAssertEqualObjects([self standingOfBytes:binary whole:YES candidates:ruled refused:&refused], @[CSKindDatBinary],
                          @"a pattern the kind declares does not save it from bytes that are no UTF-8");
    const uint8_t cutBytes[] = {'c', 'a', 'f', 0xc3};
    NSData *cut = [NSData dataWithBytes:cutBytes length:sizeof cutBytes];
    NSArray *textAlone = @[[self candidate:CSKindDatText pattern:nil]];
    XCTAssertEqualObjects([self standingOfBytes:cut whole:NO candidates:textAlone refused:&refused], @[CSKindDatText],
                          @"the window of a longer file divides a character at its end");
    XCTAssertEqualObjects([self standingOfBytes:cut whole:YES candidates:textAlone refused:&refused], @[],
                          @"a whole file ending in half a character is no UTF-8");
}

// TEST7341: through detection of real files: a UTF-8 file longer than the read
// window, whose window ends inside a character, is detected as its UTF-8 kind;
// the same window's bytes as a whole file end in half a character, are no
// UTF-8, and are none of the extension's kinds.
- (void)test7341_aCharacterTheWindowDividesIsTheWindows {
    CSFabricRegistry *registry = [self registryOfExtension:@"dat" kinds:@[CSKindDatText]];
    NSMutableData *longer = [NSMutableData dataWithLength:CSMaxContentInspectionBytes - 1];
    memset(longer.mutableBytes, 'a', longer.length);
    [longer appendData:[@"éb" dataUsingEncoding:NSUTF8StringEncoding]];
    NSString *longPath = [self.filesDir stringByAppendingPathComponent:@"long.dat"];
    XCTAssertTrue([longer writeToFile:longPath atomically:NO]);
    NSError *error = nil;
    CSFileMedia *found = [self detectWithoutAdapters:longPath registry:registry error:&error];
    XCTAssertEqualObjects(found.media, @[CSKindDatText], @"a character the window divides is the window's: %@", error);
    NSString *cutPath = [self.filesDir stringByAppendingPathComponent:@"cut.dat"];
    XCTAssertTrue([[longer subdataWithRange:NSMakeRange(0, CSMaxContentInspectionBytes)] writeToFile:cutPath atomically:NO]);
    error = nil;
    XCTAssertNil([self detectWithoutAdapters:cutPath registry:registry error:&error]);
    XCTAssertEqual(error.code, CSInputResolverErrorInspectionFailed, @"a whole file ending in half a character is no UTF-8: %@", error);
}

static NSString *const CSKindTSSource = @"media:code;enc=utf8;ext=typescript;typescript";
static NSString *const CSKindTSStream = @"media:ext=ts;video";

- (CSFileMediaCandidate *)candidate:(NSString *)urn signature:(NSDictionary *)signature {
    CSFileMediaCandidate *candidate = [CSFileMediaCandidate new];
    candidate.urn = [self kind:urn];
    candidate.validation = @{@"signature": signature};
    return candidate;
}

/// `packets` 188-byte packets, each opening with the sync byte 0x47 and filled
/// with bytes that are no UTF-8.
- (NSData *)transportStream:(NSUInteger)packets {
    NSMutableData *stream = [NSMutableData dataWithLength:packets * 188];
    memset(stream.mutableBytes, 0xff, stream.length);
    for (NSUInteger p = 0; p < packets; p++) ((uint8_t *)stream.mutableBytes)[p * 188] = 0x47;
    return stream;
}

// TEST7343: only a valid sequence the window cuts short is the window's: a
// lead byte that begins a sequence, followed by fewer bytes than it needs, each
// in its lead's range. A window ending in a byte that begins no sequence (FF,
// F5, C0) or in a lead followed by a byte outside its range (E0 80, ED A0,
// F0 80, F4 90) is no UTF-8, and a kind saying enc=utf8 does not stand on it.
- (void)test7343_onlyAValidSequenceTheWindowCutsIsTheWindows {
    NSArray *textAlone = @[[self candidate:CSKindDatText pattern:nil]];
    NSData *(^window)(NSArray<NSNumber *> *) = ^NSData *(NSArray<NSNumber *> *tail) {
        NSMutableData *bytes = [[@"caf" dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
        for (NSNumber *each in tail) {
            uint8_t byte = each.unsignedCharValue;
            [bytes appendBytes:&byte length:1];
        }
        return bytes;
    };
    CSTwoKinds *refused = nil;
    for (NSArray *tail in @[@[@0xc3], @[@0xe0, @0xa0], @[@0xed, @0x9f], @[@0xf0, @0x90, @0x80], @[@0xf4, @0x8f, @0xbf]]) {
        XCTAssertEqualObjects([self standingOfBytes:window(tail) whole:NO candidates:textAlone refused:&refused], @[CSKindDatText],
                              @"%@ begins a character the window divides", tail);
    }
    for (NSArray *tail in @[@[@0xff], @[@0xf5], @[@0xc0], @[@0xe0, @0x80], @[@0xed, @0xa0], @[@0xf0, @0x80], @[@0xf4, @0x90]]) {
        XCTAssertEqualObjects([self standingOfBytes:window(tail) whole:NO candidates:textAlone refused:&refused], @[],
                              @"%@ begins no character, so the window is no UTF-8", tail);
    }
}

// TEST7342: a byte signature is judged on a file's raw bytes: met when its
// bytes stand at its offset and at every stride after it whose whole signature
// the bytes read hold, unmet when one is missing or the bytes are shorter than
// offset and signature. So of `.ts`'s two kinds, an MPEG transport stream is the
// stream alone, a UTF-8 file is TypeScript, the presumption, alone, and bytes
// that are neither are no kind of `.ts`. A malformed signature is an error
// naming its definition and the field; a value is held to a signature by its
// UTF-8 bytes.
- (void)test7342_aByteSignatureTellsATransportStreamFromTypescript {
    NSDictionary *ts = @{@"hex": @"47", @"offset": @0, @"stride": @188};
    NSArray *candidates = @[[self candidate:CSKindTSSource pattern:nil], [self candidate:CSKindTSStream signature:ts]];
    CSTwoKinds *refused = nil;
    NSData *stream = [self transportStream:4];
    XCTAssertEqualObjects([self standingOfBytes:stream whole:YES candidates:candidates refused:&refused], @[CSKindTSStream]);
    NSMutableData *broken = [stream mutableCopy];
    ((uint8_t *)broken.mutableBytes)[188 * 2] = 0x00;
    XCTAssertEqualObjects([self standingOfBytes:broken whole:YES candidates:candidates refused:&refused], @[],
                          @"a packet without its sync byte: neither a stream nor UTF-8");
    NSData *partial = [[self transportStream:3] subdataWithRange:NSMakeRange(0, 188 * 2 + 40)];
    XCTAssertEqualObjects([self standingOfBytes:partial whole:YES candidates:candidates refused:&refused], @[CSKindTSStream],
                          @"a stream cut inside a packet is judged by what the bytes hold");
    XCTAssertEqualObjects(([self standing:@"export const x = 1;\n" candidates:candidates owners:@[] claims:@[]]), @[CSKindTSSource]);
    XCTAssertEqualObjects([self standingOfBytes:[NSData data] whole:YES
                                     candidates:@[[self candidate:CSKindTSStream signature:ts]] refused:&refused], @[],
                          @"bytes shorter than offset and signature do not hold it");
    const uint8_t png[] = {0x89, 0x50, 0x4e, 0x47, 0x0d};
    XCTAssertEqualObjects(([self standingOfBytes:[NSData dataWithBytes:png length:sizeof png] whole:YES
                                      candidates:@[[self candidate:CSKindTSStream signature:@{@"hex": @"89504e47", @"offset": @0}]]
                                         refused:&refused]), @[CSKindTSStream],
                          @"without a stride the signature stands once, at its offset");
    NSArray *malformed = @[@[@{@"hex": @"4g", @"offset": @0}, @"signature.hex '4g'"], @[@{@"hex": @"4", @"offset": @0}, @"signature.hex '4'"],
                           @[@{@"hex": @"4A", @"offset": @0}, @"signature.hex '4A'"],
                           @[@{@"hex": @"47", @"offset": @0, @"stride": @0}, @"signature.stride '0'"]];
    for (NSArray *each in malformed) {
        NSString *failure = nil;
        XCTAssertNil(CSSurvivingCandidates(stream, YES, @[[self candidate:CSKindTSStream signature:each[0]]], @[], @[], &refused, &failure));
        XCTAssertTrue([failure containsString:CSKindTSStream] && [failure containsString:each[1]], @"%@", failure);
    }
    NSError *error = nil;
    CSMediaValidation *held = [CSMediaValidation validationWithDictionary:@{@"signature": @{@"hex": @"4d5a", @"offset": @0}} error:&error];
    XCTAssertNotNil(held, @"%@", error);
    NSData *expected = CSByteSignatureBytes(held.signature, NULL);
    XCTAssertTrue(CSByteSignatureHeldBy(held.signature, expected, [@"MZ90" dataUsingEncoding:NSUTF8StringEncoding]),
                  @"a string is held to it by its UTF-8 bytes");
    XCTAssertFalse(CSByteSignatureHeldBy(held.signature, expected, [@"ZM" dataUsingEncoding:NSUTF8StringEncoding]));
    XCTAssertEqualObjects(CSByteSignatureDescription(held.signature), @"signature '4d5a' at 0");
    XCTAssertNil(([CSMediaValidation validationWithDictionary:@{@"signature": @{@"hex": @"4A", @"offset": @0}} error:&error]));
    XCTAssertTrue([error.localizedDescription containsString:@"signature.hex '4A'"], @"%@", error);
}

// TEST7344: a byte signature is read as a definition declares it: a stride of
// null is no stride, so the signature stands once, at its offset, and a value
// breaking it is told so without a stride; a field a signature does not have,
// and a signature without its hex or offset, are refused, naming the field.
- (void)test7344_aByteSignatureIsReadStrictly {
    NSDictionary *(^read)(NSString *) = ^NSDictionary *(NSString *signature) {
        NSString *json = [NSString stringWithFormat:@"{\"signature\": %@}", signature];
        return [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
    };
    NSError *error = nil;
    NSDictionary *declared = read(@"{\"hex\": \"47\", \"offset\": 0, \"stride\": null}");
    CSMediaValidation *once = [CSMediaValidation validationWithDictionary:declared error:&error];
    XCTAssertNotNil(once, @"a stride of null is no stride: %@", error);
    CSFileMediaCandidate *stream = [CSFileMediaCandidate new];
    stream.urn = [self kind:CSKindTSStream];
    stream.validation = declared;
    const uint8_t once47[] = {0x47, 0xff, 0xff};
    CSTwoKinds *refused = nil;
    XCTAssertEqualObjects(([self standingOfBytes:[NSData dataWithBytes:once47 length:sizeof once47] whole:YES
                                      candidates:@[stream] refused:&refused]), @[CSKindTSStream],
                          @"the signature stands once, at its offset");
    NSData *expected = CSByteSignatureBytes(once.signature, NULL);
    XCTAssertTrue(CSByteSignatureHeldBy(once.signature, expected, [@"G" dataUsingEncoding:NSUTF8StringEncoding]));
    XCTAssertFalse(CSByteSignatureHeldBy(once.signature, expected, [@"x" dataUsingEncoding:NSUTF8StringEncoding]));
    XCTAssertEqualObjects(CSByteSignatureDescription(once.signature), @"signature '47' at 0");
    NSArray *defective = @[@[@"{\"hex\": \"47\", \"offset\": 0, \"strides\": 188}", @"strides"],
                           @[@"{\"hex\": \"47\"}", @"offset"], @[@"{\"offset\": 0}", @"hex"]];
    for (NSArray *each in defective) {
        error = nil;
        XCTAssertNil([CSMediaValidation validationWithDictionary:read(each[0]) error:&error], @"%@", each[0]);
        XCTAssertTrue([error.localizedDescription containsString:each[1]], @"%@", error);
    }
}

@end
