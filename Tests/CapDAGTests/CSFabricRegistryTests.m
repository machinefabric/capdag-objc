//
//  CSFabricRegistryTests.m
//  CapDAGTests
//
//  Tests for registry functionality
//

#import <XCTest/XCTest.h>
#import <CommonCrypto/CommonDigest.h>
#import "CSFabricRegistry.h"
#import "CSCharter.h"
#import "CSFabricManifestVersion.h"
#import "CSCap.h"
#import "CSCapUrn.h"
#import "CSDim.h"

@interface CSFabricRegistryTests : XCTestCase

@end

/// The URN-normalisation helpers and the manifest-version pin are internal to
/// CSFabricRegistry.m (not in the public header). Declare the selectors here
/// so TEST6396 can assert the normalisation contract and TEST0144 can assert
/// the registry's pinned manifest version directly.
@interface CSFabricRegistry (CSFabricRegistryTestsInternal)
@property (nonatomic, strong) NSURLSession *session;
- (nullable NSString *)normalizeCapUrn:(NSString *)urn error:(NSError *_Nullable *_Nullable)error;
- (nullable NSString *)normalizeMediaUrn:(NSString *)urn error:(NSError *_Nullable *_Nullable)error;
- (uint32_t)manifestVersion;
- (NSString *)sha256HexForString:(NSString *)s;
- (NSString *)objectURLForKind:(NSString *)kind digest:(NSString *)digest defver:(uint32_t)defver;
- (instancetype)initWithCharter:(CSCharter *)charter
                         config:(CSFabricRegistryConfig *)config
                manifestVersion:(uint32_t)manifestVersion
           bootstrapFromNetwork:(BOOL)bootstrapFromNetwork;
- (BOOL)ingestManifestDictionary:(NSDictionary *)manifest error:(NSError *_Nullable *_Nullable)error;
- (nullable NSArray<NSString *> *)collectReferencedMediaUrnsForCap:(CSCap *)cap
                                                         references:(NSDictionary<NSString *, NSString *> *_Nullable *_Nullable)references
                                                              error:(NSError *_Nullable *_Nullable)error;
@end

/// What the set-probe stub registry serves: the last three parts of a
/// definition's path (`<kind>/<sha256 of its key>/<defver>.json`) → its body.
/// Anything else is answered 404.
static NSDictionary<NSString *, NSData *> *CSSetProbeBodies;
/// How many times the stub was asked for each of those paths.
static NSMutableDictionary<NSString *, NSNumber *> *CSSetProbeAsked;

@interface CSSetProbeRegistryProtocol : NSURLProtocol
@end

@implementation CSSetProbeRegistryProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)request { return YES; }
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request { return request; }
- (void)startLoading {
    NSArray<NSString *> *parts = self.request.URL.pathComponents;
    NSString *key = parts.count >= 3
        ? [[parts subarrayWithRange:NSMakeRange(parts.count - 3, 3)] componentsJoinedByString:@"/"]
        : @"";
    NSData *body = nil;
    @synchronized ([CSSetProbeRegistryProtocol class]) {
        CSSetProbeAsked[key] = @([CSSetProbeAsked[key] integerValue] + 1);
        body = CSSetProbeBodies[key];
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

static NSString * const CSSetProbeProse = @"media:enc=utf8;text=prose";
static NSString * const CSSetProbePipRequirements = @"media:enc=utf8;text=pip-requirements";
static NSString * const CSSetProbeJson = @"media:enc=utf8;fmt=json";
/// Prose or pip requirements content that is no file.
static NSString * const CSSetProbeContent = @"media:enc=utf8;text=prose|pip-requirements;!ext";

/// The body the set-probe registry serves for each media definition it holds.
static NSDictionary<NSString *, NSDictionary *> *CSSetProbeMediaBodies(void) {
    return @{
        CSSetProbeProse: @{@"urn": CSSetProbeProse, @"version": @1, @"title": @"Prose", @"media_type": @"text/plain"},
        CSSetProbePipRequirements: @{@"urn": CSSetProbePipRequirements, @"version": @1, @"title": @"Pip Requirements",
                                     @"media_type": @"text/plain"},
        CSSetProbeJson: @{@"urn": CSSetProbeJson, @"version": @1, @"title": @"JSON", @"media_type": @"application/json"},
    };
}

// The per-cap URL at defver 1, from the charter's `definition` location of a
// test registry — built through the registry's own object-path rule, as
// production builds it. nil for a URN that does not parse.
static NSString *_Nullable buildRegistryURL(NSString *urn) {
    CSFabricRegistry *registry = [[CSFabricRegistry alloc] initForTest];
    NSString *normalized = [registry normalizeCapUrn:urn error:nil];
    if (!normalized) return nil;
    return [registry objectURLForKind:@"caps" digest:[registry sha256HexForString:normalized] defver:1];
}

@implementation CSFabricRegistryTests

// TEST1974: the universal type `media:` is a definition like any other: under
// a versioned manifest it resolves at the definition version the manifest
// pins, and a manifest that does not hold it does not resolve it.
- (void)test1974_TheUniversalTypeResolvesAtItsPinnedDefver {
    NSString *unique = [[NSUUID UUID].UUIDString lowercaseString];
    NSString *slug = [NSString stringWithFormat:@"registry-tests-1974-%@", unique];
    CSCharter *charter = [CSFabricRegistry
        publisherLayoutCharterForAnchor:[NSString stringWithFormat:@"https://127.0.0.1:9/%@", slug]
                                   slug:slug];
    CSFabricRegistry *registry = [[CSFabricRegistry alloc]
        initWithCharter:charter
                 config:[CSFabricRegistryConfig configWithAnchor:charter.anchor]
        manifestVersion:12
   bootstrapFromNetwork:NO];
    NSError *error = nil;
    NSDictionary *holding = @{@"version": @12, @"previous": @11, @"caps": @{},
                              @"media": @{@"media:": @2}, @"aliases": @{}, @"dims": @{}};
    XCTAssertTrue([registry ingestManifestDictionary:holding error:&error], @"%@", error);
    uint32_t defver = 0;
    XCTAssertTrue([registry mediaDefverFor:@"media:" defver:&defver error:&error], @"%@", error);
    XCTAssertEqual(defver, 2u);

    NSDictionary *withoutIt = @{@"version": @12, @"previous": @11, @"caps": @{},
                                @"media": @{}, @"aliases": @{}, @"dims": @{}};
    XCTAssertTrue([registry ingestManifestDictionary:withoutIt error:&error], @"%@", error);
    error = nil;
    XCTAssertFalse([registry mediaDefverFor:@"media:" defver:&defver error:&error]);
    XCTAssertTrue([error.localizedDescription containsString:@"media def 'media:' is not part of manifest v12"],
        @"%@", error.localizedDescription);
    [[NSFileManager defaultManager]
        removeItemAtPath:[[CSFabricRegistry capdagCacheRoot] stringByAppendingPathComponent:slug] error:nil];
}

// TEST12816: fetching a cap requires the definition of every media URN a
// machine can meet through it: its in= and out=, every arg's own URN and the
// type it accepts, and every output's URN — not the main output's alone. Each
// once, the universal type `media:` among them (it is a definition like any
// other). Mirrors Go's Test12816_a_caps_media_footprint_covers_every_output_and_accepted_type.
- (void)test12816_ACapsMediaFootprintCoversEveryOutputAndAcceptedType {
    NSError *error = nil;
    CSCapUrn *urn = [CSCapUrn fromString:@"cap:in=\"media:document;ext=pdf\";footprint;out=\"media:enc=utf8\""
                                   error:&error];
    XCTAssertNotNil(urn, @"%@", error);
    CSCap *cap = [CSCap capWithUrn:urn title:@"Footprint" aliases:@[@"footprint"]];
    [cap addArg:[CSCapArg argWithMediaUrn:@"media:enc=utf8;file-path" name:@"document" required:YES
                                  sources:@[[CSArgSource stdinSourceWithMediaUrn:@"media:document;ext=pdf"]]]];
    [cap addArg:[[CSCapArg argWithMediaUrn:@"media:enc=utf8;second" name:@"second" required:NO
                                   sources:@[[CSArgSource cliFlagSource:@"--second"]]]
                    argAccepting:@"media:enc=utf8;accepted"]];
    [cap addArg:[CSCapArg argWithMediaUrn:@"media:" name:@"anything" required:NO
                                  sources:@[[CSArgSource cliFlagSource:@"--anything"]]]];
    [cap addOutput:[CSCapOutput outputWithMediaUrn:@"media:enc=utf8" name:@"text" outputDescription:@"text"]];
    [cap addOutput:[CSCapOutput outputWithMediaUrn:@"media:enc=utf8;rest" name:@"rest" outputDescription:@"rest"]];

    CSFabricRegistry *registry = [[CSFabricRegistry alloc] initForTest];
    NSMutableArray<NSString *> *expected = [NSMutableArray array];
    for (NSString *each in @[@"media:document;ext=pdf", @"media:enc=utf8", @"media:enc=utf8;file-path",
                             @"media:enc=utf8;second", @"media:enc=utf8;accepted", @"media:enc=utf8;rest",
                             @"media:"]) {
        NSString *normalized = [registry normalizeMediaUrn:each error:&error];
        XCTAssertNotNil(normalized, @"%@", error);
        [expected addObject:normalized];
    }
    NSArray<NSString *> *got = [registry collectReferencedMediaUrnsForCap:cap references:NULL error:&error];
    XCTAssertNotNil(got, @"%@", error);
    XCTAssertEqual(got.count, expected.count, @"each once, the universal type included: %@", got);
    XCTAssertEqualObjects([NSSet setWithArray:got], [NSSet setWithArray:expected],
        @"each once, the universal type included: %@", got);

    // A URN that does not parse fails the footprint rather than being left out of it.
    [cap addOutput:[CSCapOutput outputWithMediaUrn:@"not a urn" name:@"broken" outputDescription:@"broken"]];
    error = nil;
    XCTAssertNil([registry collectReferencedMediaUrnsForCap:cap references:NULL error:&error]);
    XCTAssertNotNil(error);
}

// TEST7211: a cap whose sides name the published media:enc=utf8;fmt=json
// refined by an absence (!ext) and by open keys (?list;?record) references that
// one definition: its media footprint is the published definition each side
// resolves to, and the cap keeps its URN as written.
- (void)test7211_ACapNamingAPublishedTypeRefinedByAbsenceIsHeld {
    NSError *error = nil;
    NSString *content = @"media:enc=utf8;fmt=json;!ext";
    NSString *anyShape = @"media:enc=utf8;fmt=json;?list;?record";
    CSCapUrn *urn = [CSCapUrn fromString:[NSString stringWithFormat:
        @"cap:in=\"%@\";out=\"%@\";reference-probe", content, anyShape] error:&error];
    XCTAssertNotNil(urn, @"%@", error);
    CSCap *cap = [CSCap capWithUrn:urn title:@"Reference probe" aliases:@[@"reference-probe"]];
    [cap addArg:[CSCapArg argWithMediaUrn:content name:@"input" required:YES
                                  sources:@[[CSArgSource stdinSourceWithMediaUrn:content]]]];
    [cap addOutput:[CSCapOutput outputWithMediaUrn:anyShape name:@"output" outputDescription:@"out"]];

    CSFabricRegistry *registry = [[CSFabricRegistry alloc] initForTest];
    NSString *json = [registry normalizeMediaUrn:@"media:enc=utf8;fmt=json" error:&error];
    XCTAssertEqualObjects(json, [[CSMediaUrn fromString:@"media:enc=utf8;fmt=json" error:nil] toString]);
    XCTAssertEqualObjects([registry normalizeMediaUrn:content error:&error], json);
    XCTAssertEqualObjects([registry normalizeMediaUrn:anyShape error:&error], json);
    NSArray<NSString *> *got = [registry collectReferencedMediaUrnsForCap:cap references:NULL error:&error];
    XCTAssertEqualObjects(got, @[json], @"%@", error);
    XCTAssertEqualObjects([cap.capUrn inSpec], [[CSMediaUrn fromString:content error:nil] toString]);
    XCTAssertEqualObjects([cap.capUrn outSpec], [[CSMediaUrn fromString:anyShape error:nil] toString]);
}

/// A cap taking prose or pip requirements content and giving JSON.
- (CSCap *)setProbe {
    NSError *error = nil;
    CSCapUrn *urn = [CSCapUrn fromString:[NSString stringWithFormat:
        @"cap:in=\"%@\";out=\"%@\";set-probe", CSSetProbeContent, CSSetProbeJson] error:&error];
    XCTAssertNotNil(urn, @"%@", error);
    CSCap *cap = [CSCap capWithUrn:urn title:@"Set probe" aliases:@[@"set-probe"]];
    cap.version = 1;
    [cap addArg:[CSCapArg argWithMediaUrn:CSSetProbeContent name:@"input" required:YES
                                  sources:@[[CSArgSource stdinSourceWithMediaUrn:CSSetProbeContent]]]];
    [cap addOutput:[CSCapOutput outputWithMediaUrn:CSSetProbeJson name:@"output" outputDescription:@"out"]];
    return cap;
}

/// A registry pinned to manifest 12 whose manifest names the set probe and the
/// media definitions `listed`, with a cache folder of its own (removed when
/// the test ends), fetching from a stub that serves the set probe and the
/// media definitions `served`. `outCapUrn` is the set probe's canonical URN.
- (CSFabricRegistry *)setProbeRegistryServing:(NSArray<NSString *> *)served
                                      listing:(NSArray<NSString *> *)listed
                                       capUrn:(NSString *_Nullable *_Nonnull)outCapUrn {
    NSString *unique = [[NSUUID UUID].UUIDString lowercaseString];
    NSString *slug = [NSString stringWithFormat:@"registry-tests-7350-%@", unique];
    NSString *folder = [[CSFabricRegistry capdagCacheRoot] stringByAppendingPathComponent:slug];
    [self addTeardownBlock:^{
        [[NSFileManager defaultManager] removeItemAtPath:folder error:nil];
    }];
    CSCharter *charter = [CSFabricRegistry
        publisherLayoutCharterForAnchor:[NSString stringWithFormat:@"https://127.0.0.1:9/%@", slug]
                                   slug:slug];
    CSFabricRegistry *registry = [[CSFabricRegistry alloc]
        initWithCharter:charter
                 config:[CSFabricRegistryConfig configWithAnchor:charter.anchor]
        manifestVersion:12
   bootstrapFromNetwork:NO];
    NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    config.protocolClasses = @[[CSSetProbeRegistryProtocol class]];
    registry.session = [NSURLSession sessionWithConfiguration:config];

    NSError *error = nil;
    CSCap *cap = [self setProbe];
    NSString *capKey = [registry normalizeCapUrn:[cap.capUrn toString] error:&error];
    XCTAssertNotNil(capKey, @"%@", error);
    NSMutableDictionary<NSString *, NSData *> *bodies = [NSMutableDictionary dictionary];
    bodies[[NSString stringWithFormat:@"caps/%@/1.json", [registry sha256HexForString:capKey]]] =
        [NSJSONSerialization dataWithJSONObject:[cap toDictionary] options:0 error:nil];
    NSDictionary<NSString *, NSDictionary *> *mediaBodies = CSSetProbeMediaBodies();
    for (NSString *urn in served) {
        NSString *key = [registry normalizeMediaUrn:urn error:&error];
        XCTAssertNotNil(key, @"%@", error);
        bodies[[NSString stringWithFormat:@"media/%@/1.json", [registry sha256HexForString:key]]] =
            [NSJSONSerialization dataWithJSONObject:mediaBodies[urn] options:0 error:nil];
    }
    @synchronized ([CSSetProbeRegistryProtocol class]) {
        CSSetProbeBodies = [bodies copy];
        CSSetProbeAsked = [NSMutableDictionary dictionary];
    }

    NSMutableDictionary *media = [NSMutableDictionary dictionary];
    for (NSString *each in listed) media[[registry normalizeMediaUrn:each error:nil]] = @1;
    XCTAssertTrue(([registry ingestManifestDictionary:@{@"version": @12, @"previous": @11, @"caps": @{capKey: @1},
                                                        @"media": media, @"aliases": @{}, @"dims": @{}}
                                                error:&error]), @"%@", error);
    *outCapUrn = capKey;
    return registry;
}

/// The cap getCapWithUrn:completion: gives, or nil with *error saying why.
- (nullable CSCap *)getCap:(NSString *)urn of:(CSFabricRegistry *)registry error:(NSError **)error {
    XCTestExpectation *done = [self expectationWithDescription:[NSString stringWithFormat:@"get %@", urn]];
    __block CSCap *held = nil;
    __block NSError *failure = nil;
    [registry getCapWithUrn:urn completion:^(CSCap *cap, NSError *e) {
        held = cap;
        failure = e;
        [done fulfill];
    }];
    [self waitForExpectations:@[done] timeout:30];
    if (error) *error = failure;
    return held;
}

/// How many times the stub was asked for the definition of `key` (a cap or
/// media URN's canonical text) of `kind` (`caps` or `media`).
- (NSUInteger)askedFor:(NSString *)key kind:(NSString *)kind of:(CSFabricRegistry *)registry {
    NSString *path = [NSString stringWithFormat:@"%@/%@/1.json", kind, [registry sha256HexForString:key]];
    @synchronized ([CSSetProbeRegistryProtocol class]) {
        return [CSSetProbeAsked[path] unsignedIntegerValue];
    }
}

/// How many requests the stub was asked in all.
- (NSUInteger)askedInAll {
    NSUInteger total = 0;
    @synchronized ([CSSetProbeRegistryProtocol class]) {
        for (NSNumber *count in CSSetProbeAsked.allValues) total += count.unsignedIntegerValue;
    }
    return total;
}

// TEST7350: a cap naming a set of values (prose or pip requirements content)
// is held with the definition of each shape of its base: the registry fetches
// the prose and the pip requirements definitions, each once, and the cap keeps
// its URN as written.
- (void)test7350_ACapNamingASetOfValuesIsHeldWithEachShape {
    NSString *capUrn = nil;
    CSFabricRegistry *registry = [self setProbeRegistryServing:@[CSSetProbeProse, CSSetProbePipRequirements, CSSetProbeJson]
                                                       listing:@[CSSetProbeProse, CSSetProbePipRequirements, CSSetProbeJson]
                                                        capUrn:&capUrn];
    NSError *error = nil;
    NSArray<NSString *> *shapes = [registry collectReferencedMediaUrnsForCap:[self setProbe] references:NULL error:&error];
    XCTAssertNotNil(shapes, @"%@", error);
    XCTAssertEqualObjects([NSSet setWithArray:shapes],
        ([NSSet setWithArray:@[CSSetProbePipRequirements, CSSetProbeProse, CSSetProbeJson]]));
    XCTAssertEqual(shapes.count, 3u, @"each once: %@", shapes);

    CSCap *held = [self getCap:capUrn of:registry error:&error];
    XCTAssertNotNil(held, @"the cap is held: %@", error.localizedDescription);
    XCTAssertEqualObjects([held.capUrn inSpec], [[CSMediaUrn fromString:CSSetProbeContent error:nil] toString],
        @"the cap keeps its URN as written");
    XCTAssertTrue([registry capExists:capUrn], @"the cap is held");
    XCTAssertEqualObjects([registry getCachedMediaDef:CSSetProbeProse error:&error][@"title"], @"Prose", @"%@", error);
    XCTAssertEqualObjects([registry getCachedMediaDef:CSSetProbePipRequirements error:&error][@"title"], @"Pip Requirements",
        @"%@", error);
    XCTAssertEqual([self askedFor:CSSetProbeProse kind:@"media" of:registry], 1u, @"the prose definition is fetched once");
    XCTAssertEqual([self askedFor:CSSetProbePipRequirements kind:@"media" of:registry], 1u,
        @"the pip requirements definition is fetched once");
    XCTAssertEqual([self askedFor:CSSetProbeJson kind:@"media" of:registry], 1u, @"the JSON definition is fetched once");
    XCTAssertEqual([self askedFor:capUrn kind:@"caps" of:registry], 1u, @"the cap is fetched once");
    XCTAssertEqual([self askedInAll], 4u, @"the cap and its three media definitions, each once");
}

// TEST8515: a media URN naming a set of values resolves, from the cache, to
// the definition of each shape of its base, in the shapes' order, and is
// titled by each joined with " or ", as the publisher titles a cap side; a URN
// naming one kind is titled by its one definition, and a URN with a shape the
// registry has no definition of has no title.
- (void)test8515_ASetOfValuesIsTitledByEachShape {
    NSString *capUrn = nil;
    CSFabricRegistry *registry = [self setProbeRegistryServing:@[CSSetProbeProse, CSSetProbePipRequirements, CSSetProbeJson]
                                                       listing:@[CSSetProbeProse, CSSetProbePipRequirements, CSSetProbeJson]
                                                        capUrn:&capUrn];
    NSError *error = nil;
    XCTAssertNotNil([self getCap:capUrn of:registry error:&error], @"%@", error.localizedDescription);
    NSArray<NSDictionary *> *definitions = [registry getCachedShapeDefs:CSSetProbeContent error:&error];
    XCTAssertNotNil(definitions, @"%@", error);
    XCTAssertEqualObjects([definitions valueForKey:@"urn"], (@[CSSetProbePipRequirements, CSSetProbeProse]));
    XCTAssertEqualObjects([registry getCachedMediaTitle:CSSetProbeContent error:&error], @"Pip Requirements or Prose",
        @"%@", error);
    XCTAssertEqualObjects([registry getCachedMediaTitle:CSSetProbeProse error:&error], @"Prose", @"%@", error);
    error = nil;
    XCTAssertNil([registry getCachedMediaTitle:@"media:enc=utf8;text=prose|absent-kind" error:&error]);
    XCTAssertNotNil(error, @"a shape with no definition has no title");
}

// TEST7351: a manifest holding the prose definition and not the pip
// requirements one refuses a cap naming both, naming the shape it lacks, and
// the cap is not held.
- (void)test7351_AShapeTheManifestLacksIsRefusedByName {
    NSString *capUrn = nil;
    CSFabricRegistry *registry = [self setProbeRegistryServing:@[CSSetProbeProse, CSSetProbeJson]
                                                       listing:@[CSSetProbeProse, CSSetProbeJson]
                                                        capUrn:&capUrn];
    NSError *error = nil;
    XCTAssertNil([self getCap:capUrn of:registry error:&error], @"the cap is refused");
    NSString *reference = [[CSMediaUrn fromString:CSSetProbeContent error:nil] toString];
    XCTAssertEqualObjects(error.localizedDescription, ([NSString stringWithFormat:
        @"cap '%@' references media URN '%@', whose shape '%@' is not in manifest v12",
        capUrn, reference, CSSetProbePipRequirements]));
    XCTAssertFalse([registry capExists:capUrn], @"the cap is not held");
}

// TEST1899: a media def resolves to the charter's `definition` location at the
// defver its manifest pins — `/media/<sha>/<defver>.json` in the publisher's
// layout. There is no other path: the pre-manifest flat layout is gone, and a
// client that composed one would 404 every lookup, as the app's media-title
// resolver once did against a staging-v1 registry. This pins BOTH the URL rule
// and the manifest-driven defver resolution. Mirrors the Rust reference's
// test1899_media_def_resolves_to_versioned_object_path_under_manifest.
- (void)test1899_mediaDefResolvesToVersionedObjectPathUnderManifest {
    // The pin is baked, never read from the process environment: reproduce the
    // exact failure environment (NO MFR_FABRIC_MANIFEST_VERSION) and confirm the
    // registry still pins at v >= 1 rather than silently degrading to v0.
    XCTAssertGreaterThanOrEqual(CSBakedFabricManifestVersion, 1u,
        @"the baked fabric manifest version must be >= 1; v0 is never a valid target");
    unsetenv("MFR_FABRIC_MANIFEST_VERSION");

    // 1. Object-path rule: the charter's definition location, at the defver.
    CSFabricRegistry *registry = [[CSFabricRegistry alloc] initForTest]; // pinned at manifest v1
    XCTAssertGreaterThanOrEqual(registry.manifestVersion, 1u,
        @"the production registry must be pinned at manifest v >= 1, never the legacy v0 flat-path mode");

    NSString *urn = @"media:enc=utf8;ext=md;text=prose";
    NSString *digest = [registry sha256HexForString:urn];
    // Assert against the registry's OWN anchor, not a hardcoded host: under a
    // workspace test run against staging the process env points the default
    // config at the staging fabric, and the URL rule is independent of which
    // registry is configured.
    NSString *base = registry.charter.anchor;

    NSString *versioned = [registry objectURLForKind:@"media" digest:digest defver:1];
    XCTAssertEqualObjects(versioned,
        ([NSString stringWithFormat:@"%@/media/%@/1.json", base, digest]),
        @"a def at manifest defver 1 must resolve to the versioned object path");

    // 2. Manifest-driven defver: a media def seeded under a v >= 1 manifest
    // resolves to its pinned defver (versioned), never 0.
    NSError *seedError = nil;
    XCTAssertTrue(([registry addMediaDef:@{
        @"urn": urn,
        @"title": @"Markdown",
        @"version": @1,
        @"extensions": @[@"md"],
    } error:&seedError]), @"%@", seedError);
    NSError *defverError = nil;
    uint32_t defver = 0;
    XCTAssertTrue([registry mediaDefverFor:urn defver:&defver error:&defverError],
        @"a seeded media def must resolve a defver: %@", defverError.localizedDescription);
    XCTAssertEqual(defver, registry.manifestVersion,
        @"a published media def under a v >= 1 manifest must resolve to the pinned defver, not 0");

    // 3. A URN that is NOT part of the snapshot is a hard NotFound — the registry
    // does NOT silently fall back to defver 0 (the flat path that 404s). This is
    // the fail-hard contract that replaced the silent v0 fallback.
    NSError *missingError = nil;
    uint32_t missingDefver = 99;
    XCTAssertFalse([registry mediaDefverFor:@"media:enc=utf8;ext=zzz-not-in-snapshot"
                                     defver:&missingDefver
                                      error:&missingError],
        @"a URN outside the manifest must NOT resolve to a defver");
    XCTAssertNotNil(missingError, @"an out-of-snapshot URN must surface a NotFound error");
    XCTAssertTrue([missingError.localizedDescription containsString:@"not part of manifest"],
        @"the error must name the missing-from-manifest cause, not a misleading 404: %@",
        missingError.localizedDescription);
}

// TEST614: Registry creation. Uses the network-free test constructor — the
// production `init` blocks on a manifest fetch (and fails hard if the registry
// is unreachable), so unit tests use initForTest, mirroring Rust new_for_test.
- (void)test614_RegistryCreation {
    CSFabricRegistry *registry = [[CSFabricRegistry alloc] initForTest];
    XCTAssertNotNil(registry);
}

// Registry validator tests removed - not part of current API

- (void)test6435_RegistryValidCapCheck {
    CSFabricRegistry *registry = [[CSFabricRegistry alloc] initForTest];
    
    // Test that registry checks if cap exists in cache
    BOOL exists1 = [registry capExists:@"cap:in=media:void;extract;out=\"media:enc=utf8;record\";target=metadata"];
    BOOL exists2 = [registry capExists:@"cap:in=media:void;different;out=\"media:enc=utf8;record\""];
    
    // These should both be NO since cache is empty initially
    XCTAssertFalse(exists1);
    XCTAssertFalse(exists2);
}

// MARK: - Per-cap URL Construction Tests

/// Per-cap URLs use /caps/<sha256-hex> — no URN-grammar characters
/// in the path, so no percent-encoding gymnastics.
- (void)test6388_PerCapURLUsesSHA256 {
    NSString *registryURL = buildRegistryURL(@"cap:in=media:string;test;out=\"media:enc=utf8;record\"");

    XCTAssertTrue([registryURL containsString:@"/caps/"], @"URL must use the /caps/ path prefix");
    XCTAssertFalse([registryURL containsString:@"cap:"] || [registryURL containsString:@"cap%3A"],
                   @"URL must not contain raw or percent-encoded URN syntax");
    XCTAssertFalse([registryURL containsString:@"%3A"], @"URL must not contain percent-encoded URN characters");
    XCTAssertFalse([registryURL containsString:@"%3D"], @"URL must not contain percent-encoded URN characters");
    XCTAssertFalse([registryURL containsString:@"%3B"], @"URL must not contain percent-encoded URN characters");
}

/// TEST6391: Equivalent URNs (different tag order, etc.) hash to the
/// same key. This is the property that makes cross-language lookups
/// land at the same registry object regardless of which capdag
/// implementation issued the request. Inputs MUST quote any
/// multi-tag media URN value — the previous unquoted spelling
/// `out=media:task;id` was actually a different URN (the bare
/// `media:task` plus a separate `id` op tag), and treating those
/// two URNs as equivalent here masked a real spec violation.
- (void)test6391_sameCapDifferentSpellingsSameURL {
    NSString *urlA = buildRegistryURL(@"cap:in=\"media:listing-id\";use-grinder;out=\"media:task;id\"");
    NSString *urlB = buildRegistryURL(@"cap:out=\"media:task;id\";in=\"media:listing-id\";use-grinder");
    XCTAssertEqualObjects(urlA, urlB, @"Equivalent URNs must hash to the same registry key");
}

/// TEST141: URL has the right shape — /caps/ prefix, 64 hex chars, and the
/// defver as the last segment.
- (void)test141_perCapURLShape {
    NSString *registryURL = buildRegistryURL(@"cap:in=\"media:listing-id\";use-grinder;out=\"media:task;id\"");

    NSURL *url = [NSURL URLWithString:registryURL];
    XCTAssertNotNil(url, @"Generated URL must be valid");
    NSRange caps = [url.path rangeOfString:@"/caps/"];
    XCTAssertNotEqual(caps.location, (NSUInteger)NSNotFound);
    NSArray<NSString *> *rest = [[url.path substringFromIndex:NSMaxRange(caps)] componentsSeparatedByString:@"/"];
    XCTAssertEqual(rest.count, 2u, @"the URL is /caps/<hash>/<defver>.json: %@", registryURL);
    XCTAssertEqual(rest.firstObject.length, 64u, @"SHA-256 hex digest is 64 characters");
    XCTAssertEqualObjects(rest.lastObject, @"1.json", @"the defver is the last segment");
}

/// TEST142: Different tag orders normalise to the same URL — the
/// canonicaliser strips the variation before hashing.
- (void)test142_normalizeHandlesDifferentTagOrders {
    NSString *url1 = buildRegistryURL(@"cap:test;in=\"media:string\";out=\"media:object\"");
    NSString *url2 = buildRegistryURL(@"cap:in=\"media:string\";out=\"media:object\";test");
    XCTAssertEqualObjects(url1, url2, @"Different tag orders should produce the same URL");
}

// TEST1893: a fabric's cache folder is its CHARTER's slug, and a charter stored
// there is what an offline client finds its fabric by — matched by anchor,
// never by folder name. A prod-populated cache can therefore never satisfy a
// staging lookup: two registries have two charters and two slugs, whatever
// their URLs look like.
- (void)test1893_cacheFolderIsTheChartersSlugAndFoundByAnchor {
    NSString *cache = [NSTemporaryDirectory() stringByAppendingPathComponent:
                       [@"capdag-1893-" stringByAppendingString:[NSUUID UUID].UUIDString]];
    void (^store)(NSString *, NSString *, NSString *) = ^(NSString *anchor, NSString *slug, NSString *manifest) {
        NSMutableDictionary *fields = [[[CSFabricRegistry publisherLayoutCharterForAnchor:anchor slug:slug]
                                        dictionaryRepresentation] mutableCopy];
        if (manifest) {
            NSMutableDictionary *locations = [fields[@"locations"] mutableCopy];
            locations[@"manifest"] = manifest;
            fields[@"locations"] = locations;
        }
        NSData *body = [NSJSONSerialization dataWithJSONObject:fields options:0 error:nil];
        NSError *error = nil;
        CSCharter *charter = [CSCharter charterWithData:body error:&error];
        XCTAssertNotNil(charter, @"%@", error);
        CSFetchedCharter *fetched = [[CSFetchedCharter alloc] initWithCharter:charter body:body
                                                                    signature:[@"sig" dataUsingEncoding:NSUTF8StringEncoding]];
        XCTAssertTrue([fetched storeInFolder:[cache stringByAppendingPathComponent:slug] error:&error], @"%@", error);
    };
    NSString *anchor = @"https://registry.example/fabric";
    // Another fabric's folder is beside it, with its own charter, and is not
    // taken for it; nor is a folder named like this anchor's host.
    store(@"https://fabric.capdag.com", @"fabric.capdag.com", nil);
    [[NSFileManager defaultManager] createDirectoryAtPath:[cache stringByAppendingPathComponent:@"registry.example"]
                              withIntermediateDirectories:YES attributes:nil error:nil];
    store(anchor, @"example-fabric", [anchor stringByAppendingString:@"/m/{manifest_version}"]);

    // A session with no network: the stored charter is found without it.
    NSURLSessionConfiguration *offline = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    offline.protocolClasses = @[];
    offline.timeoutIntervalForResource = 1;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:offline];
    NSError *error = nil;
    CSCharter *found = [CSFabricRegistry resolveCharterForAnchor:anchor cacheRoot:cache session:session error:&error];
    XCTAssertNotNil(found, @"the stored charter is found offline, by its anchor: %@", error);
    XCTAssertEqualObjects(found.slug, @"example-fabric");
    XCTAssertEqualObjects([found locationNamed:@"manifest" values:@{@"manifest_version": @"11"} error:nil],
                          @"https://registry.example/fabric/m/11",
                          @"the manifest is where the charter says, not where a URL convention would put it");
    CSCharter *other = [CSFabricRegistry resolveCharterForAnchor:@"https://fabric.capdag.com" cacheRoot:cache
                                                         session:session error:&error];
    XCTAssertEqualObjects(other.slug, @"fabric.capdag.com", @"each anchor finds its own charter");
    [[NSFileManager defaultManager] removeItemAtPath:cache error:nil];
}

// TEST6396: A malformed cap URN must FAIL HARD — surfaced as an NSError, not
// passed through raw (the old fallback) to surface later as a misleading
// not-found. The `out` value below contains an unquoted `=`, which the cap
// grammar rejects. Against the old `parsed ? [parsed toString] : urn` fallback,
// normalizeCapUrn: returned the raw string and the cache lookup reported a
// (misleading) miss; this test asserts the truthful error and that the process
// never crashes. Mirrors Rust test6396_malformed_cap_urn_fails_hard.
- (void)test6396_malformedCapUrnFailsHard {
    NSString *malformed = @"cap:coerce;in=\"media:integer;numeric\";out=media:enc=utf8";

    CSFabricRegistry *registry = [[CSFabricRegistry alloc] initForTest];

    // Direct normalisation path: nil + populated NSError, never the raw string.
    NSError *normError = nil;
    NSString *normalized = [registry normalizeCapUrn:malformed error:&normError];
    XCTAssertNil(normalized, @"malformed cap URN must not normalise to a (raw) string");
    XCTAssertNotNil(normError, @"malformed cap URN must populate an NSError");
    XCTAssertNotEqualObjects(normalized, malformed,
        @"normalizeCapUrn: must not fall back to the raw input on parse failure");

    // Public resolution path (getCapWithUrn:) must surface a parse error, NOT a
    // misleading not-found, and must not crash.
    XCTestExpectation *expectation = [self expectationWithDescription:@"malformed cap URN resolution"];
    [registry getCapWithUrn:malformed completion:^(CSCap *cap, NSError *error) {
        XCTAssertNil(cap, @"malformed cap URN must not resolve to a cap");
        XCTAssertNotNil(error, @"malformed cap URN must surface an error through the resolution path");
        XCTAssertTrue([error.localizedDescription containsString:@"malformed cap URN"],
            @"error must identify the malformed URN, not report a misleading not-found: %@",
            error.localizedDescription);
        [expectation fulfill];
    }];
    [self waitForExpectationsWithTimeout:5.0 handler:nil];
}

#pragma mark - What the registry's caches are seeded with (Rust registry.rs: TEST7301-TEST7304)

// TEST7300 refuses a batch of aliases whole; this library seeds aliases one at
// a time and has no batch to refuse.

static NSDictionary *seededAlias(NSString *name) {
    return @{@"name": name, @"target": @"media:enc=utf8;ext=txt", @"version": @3};
}

static CSStoredDim *seededDim(NSString *name) {
    CSStoredDimValue *en = [CSStoredDimValue valueWithName:@"en"
                                                     title:@"EN"
                                                      tags:@[[CSDimTag tagWithKey:@"language" value:@"en"]]
                                             documentation:nil
                                                 mediaType:nil
                                                extensions:@[]];
    return [CSStoredDim dimWithName:name version:2 title:@"Language" documentation:@"## Language" values:@[en]];
}

// The alias the registry holds under `name`, or nil when it holds none.
- (nullable NSDictionary *)heldAlias:(NSString *)name in:(CSFabricRegistry *)registry {
    __block NSDictionary *held = nil;
    XCTestExpectation *looked = [self expectationWithDescription:@"the held alias"];
    [registry getAlias:name completion:^(NSDictionary *alias, NSError *error) {
        held = alias;
        [looked fulfill];
    }];
    [self waitForExpectationsWithTimeout:5.0 handler:nil];
    return held;
}

// TEST7301: inserting one alias whose name is not an alias name is refused,
// naming it, with nothing cached or listed; a valid name is held, and listed
// in the manifest at its version, under its normalized name.
- (void)test7301_InsertAliasRefusesAnInvalidNameAndKeysTheNormalizedName {
    CSFabricRegistry *registry = [[CSFabricRegistry alloc] initForTest];
    NSError *error = nil;
    XCTAssertFalse([registry insertCachedAliasForTest:seededAlias(@"a:b") error:&error]);
    XCTAssertTrue([error.localizedDescription containsString:@"'a:b'"], @"the error names the alias: %@", error);
    XCTAssertEqual([[registry manifestDictionary][@"aliases"] count], 0u, @"nothing is listed in the manifest");
    XCTAssertNil([self heldAlias:@"a" in:registry]);

    error = nil;
    XCTAssertTrue([registry insertCachedAliasForTest:seededAlias(@"Shout") error:&error], @"%@", error);
    XCTAssertEqualObjects([registry manifestDictionary][@"aliases"], @{@"shout": @3});
    XCTAssertEqual([registry aliasDefverFor:@"shout" error:&error], 3u, @"%@", error);
    XCTAssertEqualObjects([self heldAlias:@"shout" in:registry][@"name"], @"shout",
                          @"the alias is held under its normalized name");
}

// TEST7302: a cap added to the cache is held, and listed in the manifest at
// the pinned version, under its URN's canonical text, however the URN was
// written.
- (void)test7302_ACapIsKeyedByItsUrnsCanonicalText {
    CSFabricRegistry *registry = [[CSFabricRegistry alloc] initForTest];
    NSString *written = @"cap:shout;out=\"media:enc=utf8\";in=\"media:enc=utf8\"";
    NSError *error = nil;
    CSCapUrn *urn = [CSCapUrn fromString:written error:&error];
    XCTAssertNotNil(urn, @"%@", error);
    NSString *canonical = [urn toString];
    XCTAssertNotEqualObjects(canonical, written, @"the URN is written non-canonically");
    [registry insertCachedCapForTest:[CSCap capWithUrn:urn title:@"Shout" aliases:@[@"shout"] description:nil
                                        documentation:nil metadata:@{} args:@[] outputs:@[] metadataJSON:nil]];

    XCTAssertEqualObjects([registry manifestDictionary][@"caps"][canonical], @(registry.manifestVersion),
                          @"the cap is listed under its canonical text at the pinned version");
    uint32_t defver = 0;
    XCTAssertTrue([registry capDefverFor:written defver:&defver error:&error], @"%@", error);
    XCTAssertEqual(defver, registry.manifestVersion);
    XCTestExpectation *looked = [self expectationWithDescription:@"the held cap"];
    [registry getCapWithUrn:written completion:^(CSCap *held, NSError *lookupError) {
        XCTAssertEqualObjects([held.capUrn toString], canonical, @"the cap is held under its canonical text: %@", lookupError);
        XCTAssertEqual(held.version, registry.manifestVersion);
        [looked fulfill];
    }];
    [self waitForExpectationsWithTimeout:5.0 handler:nil];
}

// TEST7303: a media definition whose URN does not parse is refused, naming
// it, and nothing is cached.
- (void)test7303_InsertMediaDefRefusesAnUnparseableUrn {
    CSFabricRegistry *registry = [[CSFabricRegistry alloc] initForTest];
    NSUInteger listed = [[registry manifestDictionary][@"media"] count];
    NSError *error = nil;
    XCTAssertFalse(([registry addMediaDef:@{@"urn": @"not a urn", @"media_type": @"text/plain", @"title": @"Text"}
                                    error:&error]));
    XCTAssertTrue([error.localizedDescription containsString:@"'not a urn'"], @"the error names the URN: %@", error);
    XCTAssertEqual([[registry manifestDictionary][@"media"] count], listed, @"nothing is listed in the manifest");

    NSString *seeded = @"media:enc=utf8;ext=txt;seeded";
    error = nil;
    XCTAssertTrue(([registry addMediaDef:@{@"urn": seeded, @"media_type": @"text/plain", @"title": @"Text"}
                                   error:&error]), @"%@", error);
    NSDictionary *held = [registry getCachedMediaDef:seeded error:&error];
    XCTAssertNotNil(held, @"%@", error);
    XCTAssertEqualObjects(held[@"version"], @(registry.manifestVersion));
}

// TEST7304: a dim whose name is not a dim name is refused, naming it, and
// nothing is cached or listed.
- (void)test7304_InsertDimRefusesAnInvalidName {
    CSFabricRegistry *registry = [[CSFabricRegistry alloc] initForTest];
    for (NSString *bad in @[@"Language", @"lang uage", @"1language"]) {
        NSError *error = nil;
        XCTAssertFalse([registry insertCachedDimForTest:seededDim(bad) error:&error], @"'%@' is refused", bad);
        XCTAssertEqual(error.code, CSFabricRegistryErrorInvalidDimName, @"%@", error);
        NSString *named = [NSString stringWithFormat:@"'%@'", bad];
        XCTAssertTrue([error.localizedDescription containsString:named], @"the error names the dim: %@", error);
        XCTAssertNil([registry getCachedDim:bad]);
        XCTAssertNil([registry manifestDictionary][@"dims"][bad]);
    }
    NSError *error = nil;
    XCTAssertTrue([registry insertCachedDimForTest:seededDim(@"language") error:&error], @"%@", error);
    XCTAssertEqual([registry getCachedDim:@"language"].version, 2u);
    XCTAssertEqual([registry dimDefverFor:@"language" error:&error], 2u, @"%@", error);
}

// TEST8437: a seeded definition that does not say what a definition must is
// refused, naming what it lacks, and nothing is cached or listed: a media def
// with no 'urn' string, an alias with no 'name' string, an alias whose
// 'version' is no number.
- (void)test8437_ASeededDefinitionMissingWhatItMustSayIsRefused {
    CSFabricRegistry *registry = [[CSFabricRegistry alloc] initForTest];
    NSUInteger listed = [[registry manifestDictionary][@"media"] count];
    NSError *error = nil;
    XCTAssertFalse(([registry addMediaDef:@{@"media_type": @"text/plain", @"title": @"Text"} error:&error]));
    XCTAssertTrue([error.localizedDescription containsString:@"without a 'urn'"], @"%@", error);
    error = nil;
    XCTAssertFalse(([registry addMediaDef:@{@"urn": @7, @"media_type": @"text/plain", @"title": @"Text"} error:&error]));
    XCTAssertTrue([error.localizedDescription containsString:@"'urn' is 7"], @"%@", error);
    XCTAssertEqual([[registry manifestDictionary][@"media"] count], listed);

    error = nil;
    XCTAssertFalse(([registry insertCachedAliasForTest:@{@"target": @"media:enc=utf8;ext=txt", @"version": @3} error:&error]));
    XCTAssertTrue([error.localizedDescription containsString:@"has no 'name'"], @"%@", error);
    error = nil;
    XCTAssertFalse(([registry insertCachedAliasForTest:@{@"name": @"shout", @"target": @"media:enc=utf8;ext=txt"} error:&error]));
    XCTAssertTrue([error.localizedDescription containsString:@"alias 'shout' has no 'version'"], @"%@", error);
    error = nil;
    XCTAssertFalse(([registry insertCachedAliasForTest:@{@"name": @"Shout", @"target": @"media:enc=utf8;ext=txt", @"version": @"3"}
                                                 error:&error]));
    XCTAssertTrue([error.localizedDescription containsString:@"alias 'shout' has 3 for its 'version', not a number"], @"%@", error);
    XCTAssertEqual([[registry manifestDictionary][@"aliases"] count], 0u);
    XCTAssertNil([self heldAlias:@"shout" in:registry]);
}

// Note: These tests would make actual HTTP requests to capdag.com
// Uncomment to test with real registry
/*
// TEST6441: Get cap definition real
- (void)test6441_GetCapDefinitionReal {
    CSFabricRegistry *registry = [CSFabricRegistry registry];
    
    XCTestExpectation *expectation = [self expectationWithDescription:@"Get cap definition"];
    
    [registry getCapDefinition:@"cap:in=media:void;extract;out=\"media:enc=utf8;record\";target=metadata" completion:^(CSRegistryCapDefinition *definition, NSError *error) {
        if (error) {
            NSLog(@"Skipping real registry test: %@", error);
        } else {
            XCTAssertNotNil(definition);
            XCTAssertEqualObjects(definition.urn, @"cap:in=media:void;extract;out=\"media:enc=utf8;record\";target=metadata");
            XCTAssertNotNil(definition.version);
            XCTAssertNotNil(definition.primaryAlias);
        }
        [expectation fulfill];
    }];
    
    [self waitForExpectationsWithTimeout:15.0 handler:nil];
}

// TEST6443: Validate cap canonical
- (void)test6443_ValidateCapCanonical {
    CSRegistryValidator *validator = [CSRegistryValidator validator];
    
    NSError *error;
    CSCapUrn *urn = [CSCapUrn fromString:@"cap:in=media:void;extract;out=\"media:enc=utf8;record\";target=metadata" error:&error];
    XCTAssertNotNil(urn);
    
    CSCap *cap = [CSCap capWithUrn:urn
                             title:@"Extract Metadata"
                           aliases:@[@"extract-metadata"]
                       description:nil
                     documentation:nil
                          metadata:@{}
                        mediaDefs:@[]
                              args:@[]
                            outputs:@[]
                      metadataJSON:nil];
    
    XCTestExpectation *expectation = [self expectationWithDescription:@"Validate cap"];
    
    [validator validateCapCanonical:cap completion:^(NSError *error) {
        if (error) {
            NSLog(@"Validation error (expected if registry has different version): %@", error);
        }
        [expectation fulfill];
    }];
    
    [self waitForExpectationsWithTimeout:15.0 handler:nil];
}
*/

@end
