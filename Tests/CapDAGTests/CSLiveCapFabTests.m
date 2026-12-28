//
//  CSLiveCapFabTests.m
//  CapDAGTests
//
//  Tests for CSLiveCapFab — mirrors Rust live_cap_fab.rs tests.
//

#import <XCTest/XCTest.h>
#import <CommonCrypto/CommonDigest.h>
#import "CapDAG.h"
#import "CSCharter.h"
#import "CSMediaUrn.h"

/// Registry internals the synced-graph test holds to their contract (not in
/// the public header): its session and the designated initializer.
@interface CSFabricRegistry (CSLiveCapFabTestsInternal)
@property (nonatomic, strong) NSURLSession *session;
- (instancetype)initWithCharter:(CSCharter *)charter
                         config:(CSFabricRegistryConfig *)config
                manifestVersion:(uint32_t)manifestVersion
           bootstrapFromNetwork:(BOOL)bootstrapFromNetwork;
@end

/// What the draft registry serves: `media/<sha256 of URN>/<defver>.json` → the
/// definition's body; anything else is 404.
static NSDictionary<NSString *, NSData *> *CSDraftRegistryBodies;

@interface CSDraftRegistryProtocol : NSURLProtocol
@end

@implementation CSDraftRegistryProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)request { return YES; }
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request { return request; }
- (void)startLoading {
    NSArray<NSString *> *parts = self.request.URL.pathComponents;
    NSString *key = parts.count >= 3
        ? [[parts subarrayWithRange:NSMakeRange(parts.count - 3, 3)] componentsJoinedByString:@"/"]
        : @"";
    NSData *body = nil;
    @synchronized ([CSDraftRegistryProtocol class]) {
        body = CSDraftRegistryBodies[key];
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

static NSString *CSDraftSha256(NSString *s) {
    NSData *data = [s dataUsingEncoding:NSUTF8StringEncoding];
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *out = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [out appendFormat:@"%02x", digest[i]];
    return out;
}

@interface CSLiveCapFabTests : XCTestCase
@end

// Helper: build a test cap with given in/out/op/title
static CSCap *makeTestCap(NSString *inSpec, NSString *outSpec, NSString *op, NSString *title) {
    NSError *error = nil;
    CSCapUrnBuilder *builder = [CSCapUrnBuilder builder];
    [builder inSpec:inSpec];
    [builder outSpec:outSpec];
    [builder tag:@"op" value:op];
    CSCapUrn *built = [builder build:&error];
    NSCAssert(built != nil, @"Failed to build test cap URN: %@", error);

    CSCap *cap = [CSCap capWithUrn:built title:title aliases:@[@"test"]];
    [cap addArg:[CSCapArg argWithMediaUrn:inSpec
                                  name:@"arg1"
                                  required:YES
                                   sources:@[[CSArgSource stdinSourceWithMediaUrn:inSpec]]]];
    return cap;
}

// Helper: bookends that treat every URN appearing in the supplied caps (in or out
// direction) as bookend-eligible. Tests use this when they want graph reachability
// without an extra "filter to file formats" constraint — the planner's bookend
// filter is exercised by TEST7229.
static NSArray<CSMediaUrn *> *allBookends(NSArray<CSCap *> *caps) {
    NSMutableArray<CSMediaUrn *> *bookends = [NSMutableArray array];
    for (CSCap *cap in caps) {
        NSMutableArray<NSString *> *specs = [NSMutableArray arrayWithObjects:[cap.capUrn getInSpec], [cap.capUrn getOutSpec], nil];
        // Every output the cap gives, not only its main one.
        for (CSCapOutput *output in cap.outputs) {
            [specs addObject:output.mediaUrn];
        }
        for (NSString *spec in specs) {
            NSError *error = nil;
            CSMediaUrn *urn = [CSMediaUrn fromString:spec error:&error];
            NSCAssert(urn != nil, @"Test cap spec '%@' is no media URN: %@", spec, error);
            [bookends addObject:urn];
        }
    }
    return bookends;
}

// Helper: the canonical texts of `urns`, in their order.
static NSArray<NSString *> *mediaTexts(NSArray<CSMediaUrn *> *urns) {
    NSMutableArray<NSString *> *texts = [NSMutableArray arrayWithCapacity:urns.count];
    for (CSMediaUrn *urn in urns) {
        [texts addObject:[urn toString]];
    }
    return texts;
}

// Helper: the canonical texts of `urns` in structural order.
static NSArray<NSString *> *sortedMediaTexts(NSArray<CSMediaUrn *> *urns) {
    return mediaTexts([urns sortedArrayUsingComparator:^NSComparisonResult(CSMediaUrn *a, CSMediaUrn *b) {
        return [a compareStructurally:b];
    }]);
}

@implementation CSLiveCapFabTests

/// What a search gave, failing the test when the search refused its source.
- (NSArray *)admitted:(NSArray *_Nullable (^)(NSError **error))search {
    NSError *error = nil;
    NSArray *result = search(&error);
    XCTAssertNotNil(result, @"the search refused its source: %@", error.localizedDescription);
    return result ?: @[];
}

// MARK: - Basic Tests (unnumbered, match Rust unnumbered tests)

- (void)test1150_AddCapAndBasicTraversal {
    CSLiveCapFab *graph = [CSLiveCapFab graph];

    CSCap *cap = makeTestCap(@"media:document;ext=pdf", @"media:digitized", @"extract_text", @"Extract Text");
    [graph addCap:cap];
    [graph setBookends:allBookends(@[cap])];

    XCTAssertEqual([graph edgeCount], 1u);
    XCTAssertEqual([graph nodeCount], 2u);

    NSError *error = nil;
    CSMediaUrn *source = [CSMediaUrn fromString:@"media:document;ext=pdf" error:&error];
    XCTAssertNotNil(source);

    NSArray<CSReachableTargetInfo *> *targets = [self admitted:^NSArray *(NSError **e) { return [graph getReachableTargetsFromSource:source maxDepth:5 isSequence:NO error:e]; }];
    XCTAssertEqual(targets.count, 1u);
    XCTAssertEqual(targets[0].minDepth, 1u);
}

// TEST7216: a source is read complete: a JSON record file, which does not mention `list`, takes
// the edge of a cap whose input refuses lists, though as a type it may be a list; a JSON list
// does not.
- (void)test7216_ASourceTakesAnEdgeItSatisfies {
    CSLiveCapFab *graph = [CSLiveCapFab graph];
    CSCap *cap = makeTestCap(@"media:enc=utf8;fmt=json;record;!list", @"media:enc=utf8;fmt=yaml;record",
                             @"record-to-yaml", @"Record To YAML");
    [graph addCap:cap];

    NSError *error = nil;
    CSMediaUrn *yaml = [CSMediaUrn fromString:@"media:enc=utf8;fmt=yaml;record" error:&error];
    CSMediaUrn *record = [CSMediaUrn fromString:@"media:enc=utf8;ext=json;fmt=json;record" error:&error];
    CSMediaUrn *noList = [CSMediaUrn fromString:@"media:enc=utf8;fmt=json;record;!list" error:&error];
    CSMediaUrn *list = [CSMediaUrn fromString:@"media:enc=utf8;ext=json;fmt=json;list;record" error:&error];
    XCTAssertFalse([record conformsTo:noList], @"as a type the file may be a list");
    [graph setBookends:[allBookends(@[cap]) arrayByAddingObjectsFromArray:@[record, list]]];

    NSArray<CSReachableTargetInfo *> *targets = [self admitted:^NSArray *(NSError **e) { return [graph getReachableTargetsFromSource:record maxDepth:5 isSequence:NO error:e]; }];
    XCTAssertEqual(targets.count, 1u, @"the record file takes the edge to YAML");
    XCTAssertEqualObjects(targets[0].mediaUrn, [yaml toString]);
    XCTAssertEqual(targets[0].minDepth, 1u);
    XCTAssertEqual([self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:record target:yaml maxDepth:5 maxPaths:10 isSequence:NO error:e]; }].count, 1u);

    XCTAssertEqual([self admitted:^NSArray *(NSError **e) { return [graph getReachableTargetsFromSource:list maxDepth:5 isSequence:NO error:e]; }].count, 0u,
                   @"a list does not take an edge that refuses lists");
}

// TEST7219: the path search steps only into states the target is reachable from. Twelve kinds of
// dead-end data, each convertible into every other, give hundreds of millions of routes within
// eight steps; the one route to the target is six steps long and is found without walking them.
- (void)test7219_SearchSkipsBranchesThatCannotReachTheTarget {
    CSLiveCapFab *graph = [CSLiveCapFab graph];
    NSString *(^dead)(NSUInteger) = ^(NSUInteger n) { return [NSString stringWithFormat:@"media:dead;n=%lu", (unsigned long)n]; };
    NSString *(^route)(NSUInteger) = ^(NSUInteger n) { return [NSString stringWithFormat:@"media:route;n=%lu", (unsigned long)n]; };
    for (NSUInteger n = 0; n < 12; n++) {
        [graph addCap:makeTestCap(@"media:start", dead(n), [NSString stringWithFormat:@"into-dead-%lu", (unsigned long)n], @"Into Dead")];
        for (NSUInteger m = 0; m < 12; m++) {
            if (m == n) continue;
            [graph addCap:makeTestCap(dead(n), dead(m),
                                      [NSString stringWithFormat:@"dead-%lu-to-%lu", (unsigned long)n, (unsigned long)m], @"Dead To Dead")];
        }
    }
    [graph addCap:makeTestCap(@"media:start", route(1), @"route-1", @"Route 1")];
    for (NSUInteger n = 1; n < 5; n++) {
        [graph addCap:makeTestCap(route(n), route(n + 1), [NSString stringWithFormat:@"route-%lu", (unsigned long)(n + 1)], @"Route")];
    }
    [graph addCap:makeTestCap(route(5), @"media:finish", @"finish", @"Finish")];

    NSError *error = nil;
    CSMediaUrn *start = [CSMediaUrn fromString:@"media:start" error:&error];
    CSMediaUrn *finish = [CSMediaUrn fromString:@"media:finish" error:&error];
    [graph setBookends:@[start, finish]];
    NSArray<CSStrand *> *paths = [self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:start target:finish maxDepth:8 maxPaths:10 isSequence:NO error:e]; }];
    XCTAssertEqual(paths.count, 1u, @"the one route is found");
    XCTAssertEqual(paths[0].capStepCount, 6);
}

// TEST1151: A target is reached by every route giving something inside it, the nearest first: a singular result is reached by the singular route and then the list route, a list result only by the list route.
- (void)test1151_ATargetIsReachedByEveryRouteInsideIt {
    // Verify is_equivalent distinguishes singular vs list
    NSError *error = nil;
    CSMediaUrn *singular = [CSMediaUrn fromString:@"media:analysis-result" error:&error];
    CSMediaUrn *list = [CSMediaUrn fromString:@"media:analysis-result;list" error:&error];

    XCTAssertFalse([singular isEquivalentTo:list], @"singular and list should NOT be equivalent");
    XCTAssertFalse([list isEquivalentTo:singular], @"list and singular should NOT be equivalent (reverse)");

    CSLiveCapFab *graph = [CSLiveCapFab graph];

    CSCap *cap1 = makeTestCap(@"media:document;ext=pdf", @"media:analysis-result", @"analyze", @"Analyze PDF");
    CSCap *cap2 = makeTestCap(@"media:document;ext=pdf", @"media:analysis-result;list", @"analyze_multi", @"Analyze PDF Multi");
    [graph addCap:cap1];
    [graph addCap:cap2];

    CSMediaUrn *source = [CSMediaUrn fromString:@"media:document;ext=pdf" error:&error];

    // The singular target, read open, holds the list as well: both routes reach it, the
    // one giving exactly what was asked first.
    CSMediaUrn *targetSingular = [CSMediaUrn fromString:@"media:analysis-result" error:&error];
    [graph setBookends:@[source, singular, list]];
    NSArray<CSStrand *> *pathsSingular = [self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:source target:targetSingular maxDepth:5 maxPaths:10 isSequence:NO error:e]; }];
    XCTAssertEqual(pathsSingular.count, 2u, @"both routes reach the singular target");
    XCTAssertEqualObjects(pathsSingular[0].steps[0].capUrn, [cap1.capUrn toString], @"the nearest route first");
    XCTAssertEqualObjects(pathsSingular[1].steps[0].capUrn, [cap2.capUrn toString]);

    // The list target does not hold a result that is no list: only the list route reaches it.
    CSMediaUrn *targetPlural = [CSMediaUrn fromString:@"media:analysis-result;list" error:&error];
    NSArray<CSStrand *> *pathsPlural = [self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:source target:targetPlural maxDepth:5 maxPaths:10 isSequence:NO error:e]; }];
    XCTAssertEqual(pathsPlural.count, 1u, @"only the route giving a list");
    XCTAssertEqualObjects(pathsPlural[0].steps[0].capUrn, [cap2.capUrn toString]);
}

// TEST1152: Multi step path
- (void)test1152_MultiStepPath {
    CSLiveCapFab *graph = [CSLiveCapFab graph];

    CSCap *cap1 = makeTestCap(@"media:document;ext=pdf", @"media:digitized", @"extract", @"Extract");
    CSCap *cap2 = makeTestCap(@"media:digitized", @"media:summary-text", @"summarize", @"Summarize");
    [graph addCap:cap1];
    [graph addCap:cap2];

    NSError *error = nil;
    CSMediaUrn *source = [CSMediaUrn fromString:@"media:document;ext=pdf" error:&error];
    CSMediaUrn *target = [CSMediaUrn fromString:@"media:summary-text" error:&error];

    [graph setBookends:@[source, target]];

    NSArray<CSStrand *> *paths = [self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:source target:target maxDepth:5 maxPaths:10 isSequence:NO error:e]; }];

    XCTAssertEqual(paths.count, 1u);
    XCTAssertEqual(paths[0].totalSteps, 2);
    XCTAssertEqualObjects(paths[0].steps[0].capUrn, [cap1.capUrn toString]);
    XCTAssertEqualObjects(paths[0].steps[1].capUrn, [cap2.capUrn toString]);
}

// TEST1153: Deterministic ordering
- (void)test1153_DeterministicOrdering {
    CSLiveCapFab *graph = [CSLiveCapFab graph];

    CSCap *cap1 = makeTestCap(@"media:document;ext=pdf", @"media:digitized", @"extract_a", @"Extract A");
    CSCap *cap2 = makeTestCap(@"media:document;ext=pdf", @"media:digitized", @"extract_b", @"Extract B");
    [graph addCap:cap1];
    [graph addCap:cap2];

    NSError *error = nil;
    CSMediaUrn *source = [CSMediaUrn fromString:@"media:document;ext=pdf" error:&error];
    CSMediaUrn *target = [CSMediaUrn fromString:@"media:digitized" error:&error];

    // Run twice — same order
    [graph setBookends:@[source]];
    NSArray *paths1 = [self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:source target:target maxDepth:5 maxPaths:10 isSequence:NO error:e]; }];
    NSArray *paths2 = [self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:source target:target maxDepth:5 maxPaths:10 isSequence:NO error:e]; }];

    XCTAssertEqual(paths1.count, paths2.count);
    for (NSUInteger i = 0; i < paths1.count; i++) {
        CSStrand *p1 = paths1[i];
        CSStrand *p2 = paths2[i];
        XCTAssertEqualObjects(p1.steps[0].capUrn, p2.steps[0].capUrn);
    }
}

// Helper: a test cap from format-a to format-c whose cap URN carries the tags
// written in tagsText (such as "convert;fast").
static CSCap *makeTaggedTestCap(NSString *tagsText, NSString *title) {
    NSError *error = nil;
    NSString *text = [NSString stringWithFormat:@"cap:%@;in=\"media:format-a\";out=\"media:format-c\"", tagsText];
    CSCapUrn *built = [CSCapUrn fromString:text error:&error];
    NSCAssert(built != nil, @"Failed to parse test cap URN '%@': %@", text, error);

    CSCap *cap = [CSCap capWithUrn:built title:title aliases:@[@"test"]];
    [cap addArg:[CSCapArg argWithMediaUrn:@"media:format-a"
                                     name:@"arg1"
                                 required:YES
                                  sources:@[[CSArgSource stdinSourceWithMediaUrn:@"media:format-a"]]]];
    return cap;
}

// TEST7271: Among paths with as many cap steps, the one whose steps' specificities sum higher comes first, whatever order the caps were added in
- (void)test7271_PathsOfAsManyStepsAreOrderedBySpecificity {
    CSCap *general = makeTaggedTestCap(@"convert", @"Convert");
    CSCap *specific = makeTaggedTestCap(@"convert;fast", @"Convert fast");
    XCTAssertGreaterThan([specific.capUrn specificity], [general.capUrn specificity]);

    NSError *error = nil;
    CSMediaUrn *source = [CSMediaUrn fromString:@"media:format-a" error:&error];
    CSMediaUrn *target = [CSMediaUrn fromString:@"media:format-c" error:&error];
    NSArray<NSArray<CSCap *> *> *orders = @[@[general, specific], @[specific, general]];
    for (NSArray<CSCap *> *caps in orders) {
        CSLiveCapFab *graph = [CSLiveCapFab graph];
        for (CSCap *cap in caps) {
            [graph addCap:cap];
        }
        [graph setBookends:@[source, target]];
        NSArray<CSStrand *> *paths = [self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:source target:target maxDepth:5 maxPaths:10 isSequence:NO error:e]; }];
        XCTAssertEqual(paths.count, 2u, @"one path through each cap");
        CSCapUrn *first = [CSCapUrn fromString:paths[0].steps[0].capUrn error:&error];
        XCTAssertTrue([first isEquivalent:specific.capUrn],
                      @"the convert;fast path comes first, got %@", paths[0].steps[0].capUrn);
    }
}

// TEST7272: Paths equal in cap steps and specificity are ordered by their cap URNs' structure, not by their text or titles
- (void)test7272_EqualPathsAreOrderedStructurallyNotByText {
    // Structurally the tag key `a` comes before `a-x`. As text,
    // `cap:a-x=c;…` sorts before `cap:a=b;…` ('-' < '='), and by title
    // "Alpha" sorts before "Zed": either would put the other path first.
    CSCap *zed = makeTaggedTestCap(@"a=b", @"Zed");
    CSCap *alpha = makeTaggedTestCap(@"a-x=c", @"Alpha");
    XCTAssertEqual([zed.capUrn specificity], [alpha.capUrn specificity]);

    NSError *error = nil;
    CSMediaUrn *source = [CSMediaUrn fromString:@"media:format-a" error:&error];
    CSMediaUrn *target = [CSMediaUrn fromString:@"media:format-c" error:&error];
    NSArray<NSArray<CSCap *> *> *orders = @[@[zed, alpha], @[alpha, zed]];
    for (NSArray<CSCap *> *caps in orders) {
        CSLiveCapFab *graph = [CSLiveCapFab graph];
        for (CSCap *cap in caps) {
            [graph addCap:cap];
        }
        [graph setBookends:@[source, target]];
        NSArray<CSStrand *> *paths = [self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:source target:target maxDepth:5 maxPaths:10 isSequence:NO error:e]; }];
        XCTAssertEqual(paths.count, 2u, @"one path through each cap");
        CSCapUrn *first = [CSCapUrn fromString:paths[0].steps[0].capUrn error:&error];
        CSCapUrn *second = [CSCapUrn fromString:paths[1].steps[0].capUrn error:&error];
        XCTAssertTrue([first isEquivalent:zed.capUrn],
                      @"the a=b path (Zed) comes first, got %@", paths[0].steps[0].capUrn);
        XCTAssertTrue([second isEquivalent:alpha.capUrn],
                      @"the a-x=c path (Alpha) comes second, got %@", paths[1].steps[0].capUrn);
    }
}

// TEST1154: Sync from caps
- (void)test1154_SyncFromCaps {
    CSLiveCapFab *graph = [CSLiveCapFab graph];

    NSArray *caps = @[
        makeTestCap(@"media:document;ext=pdf", @"media:digitized", @"op1", @"Op1"),
        makeTestCap(@"media:digitized", @"media:summary-text", @"op2", @"Op2"),
    ];
    [graph syncFromCaps:caps bookendUrns:allBookends(caps)];

    XCTAssertEqual([graph edgeCount], 2u);
    XCTAssertEqual([graph nodeCount], 3u);

    // Sync again — should replace
    NSArray *newCaps = @[
        makeTestCap(@"media:image", @"media:digitized", @"ocr", @"OCR"),
    ];
    [graph syncFromCaps:newCaps bookendUrns:allBookends(newCaps)];

    XCTAssertEqual([graph edgeCount], 1u);
    XCTAssertEqual([graph nodeCount], 2u);
}

// MARK: - Numbered Tests

// TEST6650: Multi-step path through intermediate node
- (void)test6650_findPathsMultiStep {
    CSLiveCapFab *graph = [CSLiveCapFab graph];

    CSCap *cap1 = makeTestCap(@"media:a", @"media:b", @"step1", @"A to B");
    CSCap *cap2 = makeTestCap(@"media:b", @"media:c", @"step2", @"B to C");
    [graph addCap:cap1];
    [graph addCap:cap2];

    NSError *error = nil;
    CSMediaUrn *source = [CSMediaUrn fromString:@"media:a" error:&error];
    CSMediaUrn *target = [CSMediaUrn fromString:@"media:c" error:&error];

    [graph setBookends:@[source, target]];

    NSArray *paths = [self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:source target:target maxDepth:5 maxPaths:10 isSequence:NO error:e]; }];

    XCTAssertEqual(paths.count, 1u, @"Should find one path through intermediate");
    CSStrand *path = paths[0];
    XCTAssertEqual(path.steps.count, 2u, @"Path should have 2 steps");
    XCTAssertEqualObjects(path.steps[0].capUrn, [cap1.capUrn toString]);
    XCTAssertEqualObjects(path.steps[1].capUrn, [cap2.capUrn toString]);
}

// TEST6651: Empty when target unreachable
- (void)test6651_findPathsEmptyWhenNoPath {
    CSLiveCapFab *graph = [CSLiveCapFab graph];

    CSCap *cap1 = makeTestCap(@"media:a", @"media:b", @"step1", @"A to B");
    [graph addCap:cap1];

    NSError *error = nil;
    CSMediaUrn *source = [CSMediaUrn fromString:@"media:a" error:&error];
    CSMediaUrn *target = [CSMediaUrn fromString:@"media:c" error:&error];

    [graph setBookends:@[source]];

    NSArray *paths = [self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:source target:target maxDepth:5 maxPaths:10 isSequence:NO error:e]; }];

    XCTAssertEqual(paths.count, 0u, @"Should find no paths when target unreachable");
}

// TEST6652: BFS finds multiple direct targets
- (void)test6652_getReachableTargetsAll {
    CSLiveCapFab *graph = [CSLiveCapFab graph];

    CSCap *cap1 = makeTestCap(@"media:a", @"media:b", @"step1", @"A to B");
    CSCap *cap2 = makeTestCap(@"media:a", @"media:d", @"step3", @"A to D");
    [graph addCap:cap1];
    [graph addCap:cap2];
    [graph setBookends:allBookends(@[cap1, cap2])];

    NSError *error = nil;
    CSMediaUrn *source = [CSMediaUrn fromString:@"media:a" error:&error];

    NSArray<CSReachableTargetInfo *> *targets = [self admitted:^NSArray *(NSError **e) { return [graph getReachableTargetsFromSource:source maxDepth:5 isSequence:NO error:e]; }];

    XCTAssertEqual(targets.count, 2u, @"Should find 2 reachable targets");
    NSMutableSet *targetMediaUrns = [NSMutableSet set];
    for (CSReachableTargetInfo *t in targets) {
        [targetMediaUrns addObject:t.mediaUrn];
    }
    XCTAssertTrue([targetMediaUrns containsObject:@"media:b"], @"B should be reachable");
    XCTAssertTrue([targetMediaUrns containsObject:@"media:d"], @"D should be reachable");
}

// TEST6653: PDF cap does not match PNG input
- (void)test6653_typeMismatchPdfPng {
    CSLiveCapFab *graph = [CSLiveCapFab graph];

    CSCap *cap = makeTestCap(@"media:document;ext=pdf", @"media:enc=utf8", @"pdf2text", @"PDF to Text");
    [graph addCap:cap];

    NSError *error = nil;
    CSMediaUrn *source = [CSMediaUrn fromString:@"media:ext=png;image" error:&error];
    CSMediaUrn *target = [CSMediaUrn fromString:@"media:enc=utf8" error:&error];

    [graph setBookends:@[source]];

    NSArray *paths = [self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:source target:target maxDepth:5 maxPaths:10 isSequence:NO error:e]; }];
    XCTAssertEqual(paths.count, 0u, @"Should NOT find path from PNG via PDF cap");
}

// TEST6654: PNG cap does not match PDF input
- (void)test6654_typeMismatchPngPdf {
    CSLiveCapFab *graph = [CSLiveCapFab graph];

    CSCap *cap = makeTestCap(@"media:ext=png;image", @"media:thumbnail", @"png2thumb", @"PNG to Thumbnail");
    [graph addCap:cap];

    NSError *error = nil;
    CSMediaUrn *source = [CSMediaUrn fromString:@"media:document;ext=pdf" error:&error];
    CSMediaUrn *target = [CSMediaUrn fromString:@"media:thumbnail" error:&error];

    [graph setBookends:@[source]];

    NSArray *paths = [self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:source target:target maxDepth:5 maxPaths:10 isSequence:NO error:e]; }];
    XCTAssertEqual(paths.count, 0u, @"Should NOT find path from PDF via PNG cap");
}

// TEST6655: BFS respects type matching
- (void)test6655_reachableTargetsTypeMatching {
    CSLiveCapFab *graph = [CSLiveCapFab graph];

    CSCap *pdfCap = makeTestCap(@"media:document;ext=pdf", @"media:enc=utf8", @"pdf2text", @"PDF to Text");
    CSCap *pngCap = makeTestCap(@"media:ext=png;image", @"media:thumbnail", @"png2thumb", @"PNG to Thumbnail");
    [graph addCap:pdfCap];
    [graph addCap:pngCap];
    [graph setBookends:allBookends(@[pdfCap, pngCap])];

    NSError *error = nil;
    // PNG should only reach thumbnail
    CSMediaUrn *pngSource = [CSMediaUrn fromString:@"media:ext=png;image" error:&error];
    NSArray *pngTargets = [self admitted:^NSArray *(NSError **e) { return [graph getReachableTargetsFromSource:pngSource maxDepth:5 isSequence:NO error:e]; }];
    XCTAssertEqual(pngTargets.count, 1u, @"PNG should reach 1 target");
    XCTAssertEqualObjects(((CSReachableTargetInfo *)pngTargets[0]).mediaUrn, @"media:thumbnail");

    // PDF should only reach text (media:enc=utf8)
    CSMediaUrn *pdfSource = [CSMediaUrn fromString:@"media:document;ext=pdf" error:&error];
    NSArray *pdfTargets = [self admitted:^NSArray *(NSError **e) { return [graph getReachableTargetsFromSource:pdfSource maxDepth:5 isSequence:NO error:e]; }];
    XCTAssertEqual(pdfTargets.count, 1u, @"PDF should reach 1 target");
    XCTAssertEqualObjects(((CSReachableTargetInfo *)pdfTargets[0]).mediaUrn, @"media:enc=utf8");
}

// TEST6656: Multi-step type chain enforcement
- (void)test6656_findPathsTypeChain {
    CSLiveCapFab *graph = [CSLiveCapFab graph];

    CSCap *resize = makeTestCap(@"media:ext=png;image", @"media:resized-png", @"resize", @"Resize PNG");
    CSCap *toThumb = makeTestCap(@"media:resized-png", @"media:thumbnail", @"thumb", @"To Thumbnail");
    [graph addCap:resize];
    [graph addCap:toThumb];

    NSError *error = nil;
    // PNG should find 2-step path
    CSMediaUrn *pngSource = [CSMediaUrn fromString:@"media:ext=png;image" error:&error];
    CSMediaUrn *thumbTarget = [CSMediaUrn fromString:@"media:thumbnail" error:&error];
    CSMediaUrn *pdfSource = [CSMediaUrn fromString:@"media:document;ext=pdf" error:&error];
    [graph setBookends:@[pngSource, pdfSource, thumbTarget]];
    NSArray *pngPaths = [self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:pngSource target:thumbTarget maxDepth:5 maxPaths:10 isSequence:NO error:e]; }];
    XCTAssertEqual(pngPaths.count, 1u, @"PNG should find 1 path to thumbnail");
    XCTAssertEqual(((CSStrand *)pngPaths[0]).steps.count, 2u, @"Path should have 2 steps");

    // PDF should find no path
    NSArray *pdfPaths = [self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:pdfSource target:thumbTarget maxDepth:5 maxPaths:10 isSequence:NO error:e]; }];
    XCTAssertEqual(pdfPaths.count, 0u, @"PDF should find no path to thumbnail");
}

// TEST6657: Sorting prefers shorter paths
- (void)test6657_sortingShorterFirst {
    CSLiveCapFab *graph = [CSLiveCapFab graph];

    CSCap *direct = makeTestCap(@"media:format-a", @"media:format-c", @"direct", @"Direct");
    CSCap *step1 = makeTestCap(@"media:format-a", @"media:format-b", @"step1", @"Step 1");
    CSCap *step2 = makeTestCap(@"media:format-b", @"media:format-c", @"step2", @"Step 2");
    [graph addCap:direct];
    [graph addCap:step1];
    [graph addCap:step2];

    NSError *error = nil;
    CSMediaUrn *source = [CSMediaUrn fromString:@"media:format-a" error:&error];
    CSMediaUrn *target = [CSMediaUrn fromString:@"media:format-c" error:&error];

    [graph setBookends:@[source, target]];

    NSArray<CSStrand *> *paths = [self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:source target:target maxDepth:5 maxPaths:10 isSequence:NO error:e]; }];

    XCTAssertGreaterThanOrEqual(paths.count, 2u, @"Should find at least 2 paths");
    XCTAssertEqual(paths[0].steps.count, 1u, @"Shortest path should be first (1 step)");
    XCTAssertEqualObjects(paths[0].steps[0].capUrn, [direct.capUrn toString]);
}

// TEST6658: ForEach synthesized when input is a sequence
- (void)test6658_forEachWithSequenceInput {
    CSLiveCapFab *graph = [CSLiveCapFab graph];

    // Two caps: pdf→page and text(enc=utf8)→decision
    CSCap *disbind = makeTestCap(@"media:document;ext=pdf", @"media:enc=utf8;page", @"disbind", @"Disbind PDF");
    CSCap *choose = makeTestCap(@"media:enc=utf8", @"media:decision;bool", @"choose", @"Make a Decision");

    [graph syncFromCaps:@[disbind, choose] bookendUrns:allBookends(@[disbind, choose])];

    NSError *error = nil;
    CSMediaUrn *source = [CSMediaUrn fromString:@"media:document;ext=pdf" error:&error];
    CSMediaUrn *target = [CSMediaUrn fromString:@"media:decision;bool" error:&error];

    // With isSequence:NO (single PDF), should find direct path: disbind → choose (no ForEach)
    NSArray<CSStrand *> *scalarPaths = [self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:source target:target maxDepth:10 maxPaths:20 isSequence:NO error:e]; }];
    BOOL hasForEachScalar = NO;
    for (CSStrand *path in scalarPaths) {
        for (CSStrandStep *step in path.steps) {
            if (step.stepType == CSStrandStepTypeForEach) {
                hasForEachScalar = YES;
                break;
            }
        }
    }
    XCTAssertFalse(hasForEachScalar, @"Scalar input should NOT produce ForEach step");

    // With isSequence:YES (multiple PDFs), should find path with ForEach
    NSArray<CSStrand *> *seqPaths = [self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:source target:target maxDepth:10 maxPaths:20 isSequence:YES error:e]; }];
    BOOL hasForEachSeq = NO;
    for (CSStrand *path in seqPaths) {
        for (CSStrandStep *step in path.steps) {
            if (step.stepType == CSStrandStepTypeForEach) {
                hasForEachSeq = YES;
                break;
            }
        }
    }
    XCTAssertTrue(hasForEachSeq, @"Sequence input should produce ForEach step");
}

// TEST8064: a sequence-consuming cap is reached directly from sequence data,
// never through a dangling ForEach boundary. A ForEach followed by a SCALAR cap
// stays legal — that is the map half of the ordinary map-then-fold plan — so the
// invariant is about what may follow the boundary, not about ForEach appearing.
- (void)test8064_sequenceConsumerNeverFollowsForEachDirectly {
    CSLiveCapFab *graph = [CSLiveCapFab graph];
    NSError *error = nil;
    CSCap *concat = [CSCap capWithDictionary:@{
        @"urn": @"cap:concat;in=\"media:enc=utf8\";out=\"media:enc=utf8;ext=txt;text=prose\"",
        @"title": @"Concat Text",
        @"aliases": @[@"concat"],
        @"args": @[@{
            @"media_urn": @"media:enc=utf8",
            @"name": @"texts",
            @"required": @YES,
            @"is_sequence": @YES,
            @"sources": @[@{@"stdin": @"media:enc=utf8"}],
        }],
        @"outputs": @[@{@"media_urn": @"media:enc=utf8;ext=txt;text=prose", @"name": @"text", @"output_description": @"The text"}],
    } error:&error];
    XCTAssertNotNil(concat, @"%@", error);
    [graph addCap:concat];
    [graph addCap:makeTestCap(@"media:enc=utf8",
                              @"media:enc=utf8;summary",
                              @"summarize",
                              @"Summarize Text")];

    CSMediaUrn *source = [CSMediaUrn fromString:@"media:enc=utf8;page" error:&error];
    CSMediaUrn *target = [CSMediaUrn fromString:@"media:enc=utf8;ext=txt;text=prose" error:&error];
    [graph setBookends:@[source, target]];
    NSArray<CSStrand *> *paths = [self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:source
                                                        target:target
                                                      maxDepth:4
                                                      maxPaths:20
                                                    isSequence:YES error:e]; }];

    XCTAssertGreaterThan(paths.count, 0u);

    BOOL direct = NO;
    for (CSStrand *path in paths) {
        if (path.steps.count == 1 &&
            path.steps[0].stepType == CSStrandStepTypeCap &&
            path.steps[0].inputIsSequence) {
            direct = YES;
        }
    }
    XCTAssertTrue(direct, @"sequence data must reach the sequence consumer directly");

    for (CSStrand *path in paths) {
        [path.steps enumerateObjectsUsingBlock:^(CSStrandStep *step, NSUInteger index, BOOL *stop) {
            if (step.stepType != CSStrandStepTypeForEach) return;
            XCTAssertLessThan(index + 1, path.steps.count,
                              @"a ForEach boundary must be followed by a cap");
            CSStrandStep *next = path.steps[index + 1];
            XCTAssertEqual(next.stepType, CSStrandStepTypeCap);
            XCTAssertFalse(next.inputIsSequence,
                           @"a ForEach boundary must qualify a SCALAR-input cap");
        }];
    }
}

// TEST790: Tests identity_urn is specific and doesn't match everything
- (void)test790_identityUrnSpecific {
    NSError *error = nil;
    CSCapUrn *identity = [CSCapUrn fromString:CSCapIdentity error:&error];
    XCTAssertNotNil(identity, @"Should parse identity URN");

    // Identity has wildcard specs
    XCTAssertEqualObjects([identity getInSpec], @"media:");
    XCTAssertEqualObjects([identity getOutSpec], @"media:");

    // A specific cap should NOT be equivalent to identity
    CSCapUrnBuilder *specificBuilder = [CSCapUrnBuilder builder];
    [specificBuilder inSpec:@"media:document;ext=pdf"];
    [specificBuilder outSpec:@"media:enc=utf8;disbound-page;list"];
    [specificBuilder tag:@"op" value:@"disbind"];
    CSCapUrn *built = [specificBuilder build:&error];
    XCTAssertNotNil(built);

    XCTAssertFalse([built isEquivalent:identity],
                   @"A specific disbind cap should NOT be equivalent to identity");
}

// TEST12847: every output of a cap other than its main one is reachable by
// planning: the search has an edge from the cap's input to that output's own
// type, and a strand that reaches it records which output it took (by URN),
// with that output's cardinality. An output that carries the input has no
// type of its own and no edge; the main output's edge is the cap's.
- (void)test12847_aCapsOtherOutputsAreReachableByPlanning {
    CSCap *split = makeTestCap(@"media:enc=utf8;ext=txt;text=prose", @"media:enc=utf8;head", @"split", @"Split");
    [split setOutputs:@[
        [CSCapOutput outputWithMediaUrn:@"media:enc=utf8;head" name:@"head" outputDescription:@"the head"],
        [CSCapOutput outputWithMediaUrn:@"media:enc=utf8;rest" name:@"rest" outputDescription:@"the rest"],
        [[CSCapOutput outputWithMediaUrn:@"media:enc=utf8;part" name:@"parts" outputDescription:@"the parts"] outputAsSequence:YES],
        [[CSCapOutput outputWithMediaUrn:@"media:enc=utf8;same" name:@"same" outputDescription:@"the input"] outputCarryingInput],
    ]];
    CSCap *count = makeTestCap(@"media:enc=utf8;rest", @"media:integer;numeric", @"count", @"Count");
    CSLiveCapFab *graph = [CSLiveCapFab graph];
    [graph addCap:split];
    [graph addCap:count];
    [graph setBookends:allBookends(@[split, count])];
    XCTAssertEqual([graph edgeCount], 4u, @"split: head, rest, parts; count: one");

    CSMediaUrn *(^media)(NSString *) = ^CSMediaUrn *(NSString *text) { return [CSMediaUrn fromString:text error:nil]; };
    CSMediaUrn *text = media(@"media:enc=utf8;ext=txt;text=prose");
    CSStrandStep *(^onlyStep)(NSString *) = ^CSStrandStep *(NSString *target) {
        NSArray<CSStrand *> *paths = [self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:text target:media(target) maxDepth:3 maxPaths:10 isSequence:NO error:e]; }];
        XCTAssertEqual(paths.count, 1u, @"one path to %@", target);
        XCTAssertEqual(paths.firstObject.steps.count, 1u);
        return paths.firstObject.steps.firstObject;
    };

    XCTAssertNil(onlyStep(@"media:enc=utf8;head").outputUrn);

    CSStrandStep *rest = onlyStep(@"media:enc=utf8;rest");
    XCTAssertEqualObjects(rest.capUrn, [split.capUrn toString]);
    XCTAssertEqualObjects(rest.outputUrn, @"media:enc=utf8;rest");
    XCTAssertFalse(rest.outputIsSequence);
    XCTAssertEqualObjects(rest.toSpec, @"media:enc=utf8;rest", @"the output's own type, not the effect's");

    XCTAssertTrue(onlyStep(@"media:enc=utf8;part").outputIsSequence, @"the output's own cardinality");

    XCTAssertEqual([self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:text target:media(@"media:enc=utf8;same") maxDepth:3 maxPaths:10 isSequence:NO error:e]; }].count, 0u,
                   @"a carried output is reached by no edge");

    // Through another output and on.
    NSArray<CSStrand *> *paths = [self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:text target:media(@"media:integer;numeric") maxDepth:3 maxPaths:10 isSequence:NO error:e]; }];
    XCTAssertEqual(paths.count, 1u);
    NSArray<CSStrandStep *> *steps = paths.firstObject.steps;
    XCTAssertEqual(steps.count, 2u);
    XCTAssertEqualObjects(steps.firstObject.outputUrn, @"media:enc=utf8;rest");
    XCTAssertNil(steps.lastObject.outputUrn);
}

// TEST7229: a node that may have several shapes ends on the bookends its shapes are,
// read complete. A save that gives JSON which may or may not be a list and may or may
// not be a record ends on the four JSON file types, and is one target carrying all
// four; a search for the JSON file type, which holds all four, finds the route, and one
// for the JSON record file does not, since the save may give a list or a value. A node
// one of whose shapes is no file type ends on none.
- (void)test7229_aNodeOfSeveralShapesEndsOnEachBookendItMayBe {
    NSString *saved = @"media:enc=utf8;ext=json;fmt=json;?list;?record";
    NSArray<NSString *> *fileTexts = @[
        @"media:enc=utf8;ext=json;fmt=json",
        @"media:enc=utf8;ext=json;fmt=json;list",
        @"media:enc=utf8;ext=json;fmt=json;record",
        @"media:enc=utf8;ext=json;fmt=json;list;record",
    ];
    CSMediaUrn *(^media)(NSString *) = ^CSMediaUrn *(NSString *text) {
        NSError *error = nil;
        CSMediaUrn *urn = [CSMediaUrn fromString:text error:&error];
        XCTAssertNotNil(urn, @"%@: %@", text, error);
        return urn;
    };
    NSMutableArray<CSMediaUrn *> *files = [NSMutableArray array];
    for (NSString *text in fileTexts) {
        [files addObject:media(text)];
    }
    CSLiveCapFab *graph = [CSLiveCapFab graph];
    [graph addCap:makeTestCap(@"media:enc=utf8;fmt=json;!ext", saved, @"save-as-json", @"Save as JSON")];
    CSMediaUrn *source = media(@"media:enc=utf8;fmt=json;list;record");
    CSMediaUrn *recordFile = media(@"media:enc=utf8;ext=json;fmt=json;record");

    // The JSON list of records the save is planned from is a file type of
    // this fabric.
    [graph setBookends:[files arrayByAddingObject:source]];
    XCTAssertTrue([graph isBookend:media(saved)]);
    XCTAssertEqualObjects(mediaTexts([graph endsOn:media(saved)]), sortedMediaTexts(files),
                          @"one bookend for each shape");

    NSArray<CSReachableTargetInfo *> *targets = [self admitted:^NSArray *(NSError **e) { return [graph getReachableTargetsFromSource:source maxDepth:3 isSequence:NO error:e]; }];
    XCTAssertEqual(targets.count, 1u, @"the save's result is one target, however many file types it may be");
    XCTAssertTrue([media(targets.firstObject.mediaUrn) isEquivalentTo:media(saved)], @"the target is what the save gives");
    XCTAssertEqual(targets.firstObject.minDepth, 1u, @"one save away");
    XCTAssertEqualObjects(targets.firstObject.bookends, sortedMediaTexts(files), @"it carries every file type it may be");

    NSArray<CSStrand *> *paths = [self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:source target:files[0] maxDepth:3 maxPaths:10 isSequence:NO error:e]; }];
    XCTAssertEqual(paths.count, 1u, @"the route through the save");
    XCTAssertEqual(paths.firstObject.capStepCount, 1);
    XCTAssertTrue([media(paths.firstObject.targetMediaUrn) isEquivalentTo:media(saved)],
                  @"the route gives what the save may be");
    XCTAssertEqual([self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:source target:recordFile maxDepth:3 maxPaths:10 isSequence:NO error:e]; }].count, 0u);

    // Without a file type for JSON that is neither a list nor a record, one of the
    // save's shapes is no file: the node ends on nothing.
    [graph setBookends:[[files subarrayWithRange:NSMakeRange(1, files.count - 1)] arrayByAddingObject:source]];
    XCTAssertFalse([graph isBookend:media(saved)]);
    XCTAssertEqual([graph endsOn:media(saved)].count, 0u);
    XCTAssertEqual([self admitted:^NSArray *(NSError **e) { return [graph getReachableTargetsFromSource:source maxDepth:3 isSequence:NO error:e]; }].count, 0u);
}

// The graph a YAML record is planned to a JSON file in, as the fabric declares its
// caps: YAML to JSON (a patch, keeping the record), the merge of YAML mappings into a
// JSON array (taking a sequence), and the four JSON saves, with the file types they
// read and write as bookends.
static NSString *const kSaveAsJson = @"cap:in=\"media:enc=utf8;fmt=json;!ext\";out=\"media:enc=utf8;ext=json;fmt=json;?list;?record\";save-as-json";
static NSString *const kSaveAsJsonValue = @"cap:in=\"media:enc=utf8;fmt=json;!list;!record;!ext\";out=\"media:enc=utf8;ext=json;fmt=json\";save-as-json";
static NSString *const kSaveAsJsonRecord = @"cap:in=\"media:enc=utf8;fmt=json;!list;record;!ext\";out=\"media:enc=utf8;ext=json;fmt=json;record\";save-as-json";
static NSString *const kSaveAsJsonListOfRecords = @"cap:in=\"media:enc=utf8;fmt=json;list;record;!ext\";out=\"media:enc=utf8;ext=json;fmt=json;list;record\";save-as-json";

// A cap of the cap URN `capText`, taking its input on stdin, as one value or, with
// `sequence`, as a sequence.
static CSCap *capOfUrn(NSString *capText, NSString *title, BOOL sequence) {
    NSError *error = nil;
    CSCapUrn *capUrn = [CSCapUrn fromString:capText error:&error];
    NSCAssert(capUrn != nil, @"%@: %@", capText, error);
    CSCap *cap = [CSCap capWithUrn:capUrn title:title aliases:@[@"test"]];
    NSString *inSpec = [capUrn getInSpec];
    [cap addArg:[[CSCapArg argWithMediaUrn:inSpec
                                      name:@"input"
                                  required:YES
                                   sources:@[[CSArgSource stdinSourceWithMediaUrn:inSpec]]] argAsSequence:sequence]];
    return cap;
}

static CSLiveCapFab *jsonSavesGraph(void) {
    NSArray<CSCap *> *caps = @[
        capOfUrn(@"cap:convert-format;effect=patch;in=\"media:enc=utf8;fmt=yaml\";out=\"media:enc=utf8;fmt=json;!ext\";yaml-to-json", @"Convert YAML to JSON", NO),
        capOfUrn(@"cap:collect-yaml-mappings-to-json-array;in=\"media:enc=utf8;fmt=yaml;!list;record\";out=\"media:enc=utf8;fmt=json;list;record\"", @"Merge YAML Mappings into JSON Array", YES),
        capOfUrn(kSaveAsJson, @"Save as JSON", NO),
        capOfUrn(kSaveAsJsonValue, @"Save as JSON Value", NO),
        capOfUrn(kSaveAsJsonRecord, @"Save as JSON Record", NO),
        capOfUrn(kSaveAsJsonListOfRecords, @"Save as JSON List of Records", NO),
    ];
    NSMutableArray<CSMediaUrn *> *bookends = [NSMutableArray array];
    for (NSString *text in @[@"media:enc=utf8;ext=yaml;fmt=yaml;record",
                             @"media:enc=utf8;ext=json;fmt=json",
                             @"media:enc=utf8;ext=json;fmt=json;list",
                             @"media:enc=utf8;ext=json;fmt=json;record",
                             @"media:enc=utf8;ext=json;fmt=json;list;record"]) {
        NSError *error = nil;
        CSMediaUrn *urn = [CSMediaUrn fromString:text error:&error];
        NSCAssert(urn != nil, @"%@: %@", text, error);
        [bookends addObject:urn];
    }
    CSLiveCapFab *graph = [CSLiveCapFab graph];
    [graph syncFromCaps:caps bookendUrns:bookends];
    return graph;
}

// The cap URNs of the routes' last steps, in order.
static NSArray<NSString *> *lastCaps(NSArray<CSStrand *> *routes) {
    NSMutableArray<NSString *> *caps = [NSMutableArray arrayWithCapacity:routes.count];
    for (CSStrand *route in routes) {
        [caps addObject:route.steps.lastObject.capUrn];
    }
    return caps;
}

// The first of `caps` that is the cap `capText`, or NSNotFound.
static NSUInteger indexOfCap(NSArray<NSString *> *caps, NSString *capText) {
    CSCapUrn *wanted = [CSCapUrn fromString:capText error:nil];
    NSCAssert(wanted != nil, @"%@ is no cap URN", capText);
    for (NSUInteger i = 0; i < caps.count; i++) {
        if ([[CSCapUrn fromString:caps[i] error:nil] isEquivalent:wanted]) return i;
    }
    return NSNotFound;
}

static CSMediaUrn *mediaOf(NSString *text) {
    NSError *error = nil;
    CSMediaUrn *urn = [CSMediaUrn fromString:text error:&error];
    NSCAssert(urn != nil, @"%@: %@", text, error);
    return urn;
}

// A graph that reads a JSON record file and saves a JSON record as one,
// knowing the file as its one bookend and no live feed.
static CSLiveCapFab *jsonRecordGraph(CSMediaUrn *recordFile) {
    CSLiveCapFab *graph = [CSLiveCapFab graph];
    [graph syncFromCaps:@[
        capOfUrn(@"cap:in=\"media:enc=utf8;ext=json;fmt=json;record\";out=\"media:enc=utf8;fmt=json;!list;record;!ext\";read-json", @"Read JSON Record", NO),
        capOfUrn(@"cap:in=\"media:enc=utf8;fmt=json;!list;record;!ext\";out=\"media:enc=utf8;ext=json;fmt=json;record\";save-as-json", @"Save as JSON Record", NO),
    ] bookendUrns:@[recordFile]];
    return graph;
}

// What reachable targets say, field by field.
static NSArray<NSString *> *targetTexts(NSArray<CSReachableTargetInfo *> *targets) {
    NSMutableArray<NSString *> *texts = [NSMutableArray arrayWithCapacity:targets.count];
    for (CSReachableTargetInfo *target in targets) {
        [texts addObject:[NSString stringWithFormat:@"%@|%@|%lu|%lu|%ld", target.mediaUrn, target.displayName,
                                                    (unsigned long)target.minDepth, (unsigned long)target.maxDepth,
                                                    (long)target.pathCount]];
    }
    return texts;
}

// What routes say, step by step.
static NSArray<NSString *> *routeTexts(NSArray<CSStrand *> *routes) {
    NSMutableArray<NSString *> *texts = [NSMutableArray arrayWithCapacity:routes.count];
    for (CSStrand *route in routes) {
        NSMutableString *text = [NSMutableString stringWithFormat:@"%ld", (long)route.capStepCount];
        for (CSStrandStep *step in route.steps) {
            [text appendFormat:@" %ld:%@>%@", (long)step.stepType, step.fromSpec, step.toSpec];
        }
        [texts addObject:text];
    }
    return texts;
}

// TEST7281: a plan begins on a file type or on a live feed's content. From a model list record, which is no file and which no live feed delivers, reachable targets and the path search are refused, naming it; from a JSON record file they plan as before.
- (void)test7281_aSourceThatIsNoFileTypeAndNoFeedsContentIsRefused {
    CSMediaUrn *recordFile = mediaOf(@"media:enc=utf8;ext=json;fmt=json;record");
    CSLiveCapFab *graph = jsonRecordGraph(recordFile);

    CSMediaUrn *models = mediaOf(@"media:enc=utf8;fmt=json;model-list;record");
    XCTAssertTrue([models satisfies:mediaOf(@"media:enc=utf8;fmt=json;!list;record;!ext")],
                  @"the model list takes the save's edge, were it planned from");
    NSString *said = @"'media:enc=utf8;fmt=json;model-list;record' is neither a file type nor a live feed's content: "
                     @"a plan begins on a media type that lists file extensions, or on what a live feed delivers";
    for (NSNumber *asSequence in @[@NO, @YES]) {
        NSError *error = nil;
        XCTAssertNil([graph getReachableTargetsFromSource:models maxDepth:4 isSequence:asSequence.boolValue error:&error]);
        XCTAssertEqualObjects(error.domain, CSLiveCapFabErrorDomain);
        XCTAssertEqual(error.code, CSLiveCapFabErrorSourceNotAFileType);
        XCTAssertEqualObjects(error.localizedDescription, said);
        error = nil;
        XCTAssertNil([graph findPathsToExactTarget:models target:recordFile maxDepth:4 maxPaths:10 isSequence:asSequence.boolValue error:&error]);
        XCTAssertEqual(error.code, CSLiveCapFabErrorSourceNotAFileType);
        XCTAssertEqualObjects(error.localizedDescription, said);
    }

    [self admitted:^NSArray *(NSError **e) { return [graph getReachableTargetsFromSource:recordFile maxDepth:4 isSequence:NO error:e]; }];
    [self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:recordFile target:mediaOf(@"media:enc=utf8;fmt=json;!list;record;!ext") maxDepth:4 maxPaths:10 isSequence:NO error:e]; }];
}

// TEST7284: a plan begins on a live feed's content as a sequence. A market quote record, the content of the fabric's live market quotes, reaches the JSON record file each quote is saved as, and asked as one value it is planned as a sequence all the same.
- (void)test7284_aLiveFeedsContentIsPlannedAsASequence {
    CSMediaUrn *recordFile = mediaOf(@"media:enc=utf8;ext=json;fmt=json;record");
    CSLiveCapFab *graph = jsonRecordGraph(recordFile);
    CSMediaUrn *quote = mediaOf(@"media:enc=utf8;fmt=json;market-quote;record");
    NSError *error = nil;
    XCTAssertNil([graph getReachableTargetsFromSource:quote maxDepth:4 isSequence:YES error:&error],
                 @"a graph told no live feed refuses the quote");
    XCTAssertEqual(error.code, CSLiveCapFabErrorSourceNotAFileType);

    [graph setLiveContents:@[quote]];
    BOOL planned = NO;
    error = nil;
    XCTAssertTrue([graph admitsSource:quote isSequence:&planned error:&error], @"%@", error);
    XCTAssertTrue(planned, @"one quote is planned as a sequence");
    planned = NO;
    XCTAssertTrue([graph admitsSource:recordFile isSequence:&planned error:&error], @"%@", error);
    XCTAssertFalse(planned, @"a file is planned as asked");

    NSArray<CSReachableTargetInfo *> *asASequence = [self admitted:^NSArray *(NSError **e) { return [graph getReachableTargetsFromSource:quote maxDepth:4 isSequence:YES error:e]; }];
    XCTAssertEqual(asASequence.count, 1u, @"each quote saved as a JSON record file");
    XCTAssertTrue([mediaOf(asASequence.firstObject.mediaUrn) isEquivalentTo:recordFile], @"%@", asASequence.firstObject.mediaUrn);
    NSArray<CSReachableTargetInfo *> *asOne = [self admitted:^NSArray *(NSError **e) { return [graph getReachableTargetsFromSource:quote maxDepth:4 isSequence:NO error:e]; }];
    XCTAssertEqualObjects(targetTexts(asOne), targetTexts(asASequence), @"one quote is planned as a sequence");

    NSArray<CSStrand *> *routes = [self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:quote target:recordFile maxDepth:4 maxPaths:10 isSequence:YES error:e]; }];
    XCTAssertEqual(routes.count, 1u, @"each quote is saved");
    NSArray<CSStrand *> *fromOne = [self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:quote target:recordFile maxDepth:4 maxPaths:10 isSequence:NO error:e]; }];
    XCTAssertEqualObjects(routeTexts(fromOne), routeTexts(routes), @"one quote is planned as a sequence");
}

// TEST7283: the graph of the whole fabric takes a file type to be what its media definition says, never what its URN's tags say, and knows what the fabric's live feeds deliver: a word list that lists the extension `words` and carries no `ext` tag is a file type, which a text file reaches and a plan may begin on; a log whose URN carries `ext=log` and whose definition lists no extensions is no file type and no feed's content, nor is a model list, content no feed delivers; a market quote, the content of the live market quotes, is planned as a sequence
- (void)test7283_theFabricsFileTypesAreTheDefinitionsThatListExtensions {
    CSFabricRegistry *registry = [[CSFabricRegistry alloc] initForTest];
    NSArray<NSArray *> *definitions = @[
        @[@"media:enc=utf8;ext=txt", @[@"txt"]],
        @[@"media:enc=utf8", @[]],
        @[@"media:enc=utf8;word-list", @[@"words"]],
        @[@"media:enc=utf8;ext=log", @[]],
        @[@"media:enc=utf8;fmt=json;market-quote;record", @[]],
    ];
    for (NSArray *definition in definitions) {
        NSError *seedError = nil;
        XCTAssertTrue(([registry addMediaDef:@{@"urn": definition[0], @"media_type": @"text/plain", @"title": definition[0],
                                               @"version": @1, @"extensions": definition[1]} error:&seedError]), @"%@", seedError);
    }
    NSError *seedError = nil;
    XCTAssertTrue(([registry addMediaDef:@{@"urn": @"media:live;market-quotes", @"media_type": @"application/x-live-feed-reference",
                                           @"title": @"Market Quotes Feed", @"version": @1, @"extensions": @[],
                                           @"metadata": @{@"direction": @"in", @"content": @"media:enc=utf8;fmt=json;market-quote;record"}} error:&seedError]), @"%@", seedError);
    [registry insertCachedCapForTest:makeTestCap(@"media:enc=utf8", @"media:enc=utf8;word-list", @"split-words", @"Split Words")];
    [registry insertCachedCapForTest:makeTestCap(@"media:enc=utf8", @"media:enc=utf8;ext=log", @"log-text", @"Log Text")];
    [registry insertCachedCapForTest:makeTestCap(@"media:enc=utf8;fmt=json;market-quote;record", @"media:enc=utf8;word-list",
                                                 @"quote-words", @"Quote Words")];

    XCTestExpectation *built = [self expectationWithDescription:@"the graph of the fabric"];
    __block CSLiveCapFab *graph = nil;
    [CSLiveCapFab fromFabric:registry completion:^(CSLiveCapFab *fab, NSError *error) {
        XCTAssertNotNil(fab, @"the fabric is read: %@", error);
        graph = fab;
        [built fulfill];
    }];
    [self waitForExpectations:@[built] timeout:10.0];
    if (!graph) return;

    CSMediaUrn *textFile = mediaOf(@"media:enc=utf8;ext=txt");
    CSMediaUrn *wordList = mediaOf(@"media:enc=utf8;word-list");
    NSArray<CSReachableTargetInfo *> *reached = [self admitted:^NSArray *(NSError **e) {
        return [graph getReachableTargetsFromSource:textFile maxDepth:4 isSequence:NO error:e];
    }];
    NSMutableArray<NSString *> *targets = [NSMutableArray array];
    for (CSReachableTargetInfo *target in reached) {
        [targets addObject:[mediaOf(target.mediaUrn) toString]];
    }
    XCTAssertEqualObjects(targets, @[[wordList toString]], @"a text file becomes a word list, and no log");
    NSError *error = nil;
    BOOL planned = NO;
    XCTAssertTrue([graph admitsSource:wordList isSequence:&planned error:&error], @"a word list lists the extension `words`: %@", error);
    XCTAssertFalse(planned, @"a file is planned as asked");
    for (CSMediaUrn *content in @[mediaOf(@"media:enc=utf8;ext=log"), mediaOf(@"media:enc=utf8;fmt=json;model-list;record")]) {
        for (NSNumber *asSequence in @[@NO, @YES]) {
            planned = asSequence.boolValue;
            error = nil;
            XCTAssertFalse([graph admitsSource:content isSequence:&planned error:&error],
                           @"%@ is no file type and no feed delivers it", [content toString]);
            XCTAssertEqual(error.code, CSLiveCapFabErrorSourceNotAFileType);
            NSString *said = [NSString stringWithFormat:@"'%@' is neither a file type", [content toString]];
            XCTAssertTrue([error.localizedDescription hasPrefix:said], @"%@", error.localizedDescription);
        }
    }
    planned = NO;
    error = nil;
    XCTAssertTrue([graph admitsSource:mediaOf(@"media:enc=utf8;fmt=json;market-quote;record") isSequence:&planned error:&error], @"%@", error);
    XCTAssertTrue(planned, @"a live feed's content is planned as a sequence");
}

// TEST7292: the graph lists its bookends, the file types a plan may begin on: in the whole fabric's graph, a text file and the JSON record file a cap gives, the definitions that list extensions, and neither a log whose URN carries `ext=log` and whose definition lists none, nor a JSON record, a model list or a market quote
- (void)test7292_aGraphListsItsBookends {
    NSString *textFile = @"media:enc=utf8;ext=txt";
    NSString *recordFile = @"media:enc=utf8;ext=json;fmt=json;record";
    NSString *record = @"media:enc=utf8;fmt=json;!list;record;!ext";
    NSString *log = @"media:enc=utf8;ext=log";
    NSString *modelList = @"media:enc=utf8;fmt=json;model-list;record";
    NSString *quote = @"media:enc=utf8;fmt=json;market-quote;record";
    CSFabricRegistry *registry = [[CSFabricRegistry alloc] initForTest];
    NSArray<NSArray *> *definitions = @[
        @[textFile, @[@"txt"]],
        @[recordFile, @[@"json"]],
        @[record, @[]],
        @[log, @[]],
        @[modelList, @[]],
        @[quote, @[]],
    ];
    for (NSArray *definition in definitions) {
        NSError *seedError = nil;
        XCTAssertTrue(([registry addMediaDef:@{@"urn": definition[0], @"media_type": @"text/plain", @"title": definition[0],
                                               @"version": @1, @"extensions": definition[1]} error:&seedError]), @"%@", seedError);
    }
    [registry insertCachedCapForTest:makeTestCap(record, recordFile, @"save-json", @"Save as JSON Record")];
    [registry insertCachedCapForTest:makeTestCap(textFile, log, @"log-text", @"Log Text")];
    [registry insertCachedCapForTest:makeTestCap(modelList, record, @"model-record", @"Model Record")];
    [registry insertCachedCapForTest:makeTestCap(quote, record, @"quote-record", @"Quote Record")];

    XCTestExpectation *built = [self expectationWithDescription:@"the graph of the fabric"];
    __block CSLiveCapFab *graph = nil;
    [CSLiveCapFab fromFabric:registry completion:^(CSLiveCapFab *fab, NSError *error) {
        XCTAssertNotNil(fab, @"the fabric is read: %@", error);
        graph = fab;
        [built fulfill];
    }];
    [self waitForExpectations:@[built] timeout:10.0];
    if (!graph) return;

    NSArray<CSMediaUrn *> *expected = [@[mediaOf(recordFile), mediaOf(textFile)]
        sortedArrayUsingComparator:^NSComparisonResult(CSMediaUrn *a, CSMediaUrn *b) { return [a compareStructurally:b]; }];
    NSMutableArray<NSString *> *want = [NSMutableArray array];
    for (CSMediaUrn *urn in expected) [want addObject:[urn toString]];
    NSMutableArray<NSString *> *listed = [NSMutableArray array];
    for (CSMediaUrn *urn in [graph bookends]) [listed addObject:[urn toString]];
    XCTAssertEqualObjects(listed, want, @"the definitions that list extensions, in structural order");
}

// TEST7286: a graph synced from the caps cartridges advertise takes its bookends from the registry, not from what the media cache holds: a file type the manifest publishes and nothing has fetched yet is admitted as a source, its definition fetched, and the cap from it reaches the file type it gives
- (void)test7286_aSyncedGraphPlansFromAFileTypeTheCacheDoesNotHold {
    NSString *draftUrn = [mediaOf(@"media:enc=utf8;ext=tdraft;test-draft") toString];
    NSString *outputUrn = @"media:enc=utf8;ext=txt;test-output;text=prose";
    NSDictionary *draftDef = @{@"urn": draftUrn, @"media_type": @"text/plain", @"title": @"Test Draft",
                               @"version": @1, @"extensions": @[@"tdraft"]};
    @synchronized ([CSDraftRegistryProtocol class]) {
        CSDraftRegistryBodies = @{
            [NSString stringWithFormat:@"media/%@/1.json", CSDraftSha256(draftUrn)]:
                [NSJSONSerialization dataWithJSONObject:draftDef options:0 error:nil],
        };
    }
    NSString *unique = [NSUUID UUID].UUIDString.lowercaseString;
    NSString *anchor = [NSString stringWithFormat:@"https://127.0.0.1:9/capdag-live-cap-fab-tests/%@", unique];
    NSString *slug = [NSString stringWithFormat:@"live-cap-fab-tests-%@", unique];
    CSFabricRegistry *registry = [[CSFabricRegistry alloc] initWithCharter:[CSFabricRegistry publisherLayoutCharterForAnchor:anchor slug:slug]
                                                                    config:[CSFabricRegistryConfig configWithAnchor:anchor]
                                                           manifestVersion:1
                                                      bootstrapFromNetwork:NO];
    NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    config.protocolClasses = @[[CSDraftRegistryProtocol class]];
    registry.session = [NSURLSession sessionWithConfiguration:config];
    [self addTeardownBlock:^{
        [[NSFileManager defaultManager] removeItemAtPath:[[CSFabricRegistry capdagCacheRoot] stringByAppendingPathComponent:slug]
                                                   error:nil];
    }];
    [registry listMediaInManifestForTest:draftUrn defver:1];
    NSError *seedError = nil;
    XCTAssertTrue(([registry addMediaDef:@{@"urn": outputUrn, @"media_type": @"text/plain", @"title": @"Test Output",
                                           @"version": @1, @"extensions": @[@"txt"]} error:&seedError]), @"%@", seedError);
    CSCap *render = makeTestCap(draftUrn, outputUrn, @"render-draft", @"Render Draft");
    [registry insertCachedCapForTest:render];

    CSLiveCapFab *graph = [CSLiveCapFab graph];
    XCTestExpectation *synced = [self expectationWithDescription:@"the graph is synced"];
    [graph syncFromCapUrns:@[[render.capUrn toString]] registry:registry completion:^(NSError *error) {
        XCTAssertNil(error, @"the registry gives the fabric's file types");
        [synced fulfill];
    }];
    [self waitForExpectations:@[synced] timeout:10.0];

    CSMediaUrn *draft = mediaOf(draftUrn);
    NSError *error = nil;
    BOOL planned = NO;
    XCTAssertTrue([graph admitsSource:draft isSequence:&planned error:&error],
                  @"a file type the registry publishes, cached or not: %@", error);
    XCTAssertFalse(planned, @"a file is planned as asked");
    NSArray<CSReachableTargetInfo *> *reached = [self admitted:^NSArray *(NSError **e) {
        return [graph getReachableTargetsFromSource:draft maxDepth:4 isSequence:NO error:e];
    }];
    NSMutableArray<NSString *> *targets = [NSMutableArray array];
    for (CSReachableTargetInfo *target in reached) {
        [targets addObject:[mediaOf(target.mediaUrn) toString]];
    }
    XCTAssertEqualObjects(targets, @[[mediaOf(outputUrn) toString]], @"a draft is rendered as text");
}

// TEST7434: a rebuild fetches every advertised cap's definition the cache does not hold before it builds the graph, and the fetch writes it to the cache: the graph holds the cap, its cache file is there for the next run, and a cap the manifest defines no definition of is dropped
- (void)test7434_aRebuildFetchesAndCachesTheDefinitionsItLacks {
    NSString *inputUrn = [mediaOf(@"media:enc=utf8;fetch-7434-in") toString];
    NSString *outputUrn = [mediaOf(@"media:enc=utf8;fetch-7434-out") toString];
    CSCap *fetched = makeTestCap(inputUrn, outputUrn, @"fetch-7434", @"Fetched");
    [fetched addOutput:[CSCapOutput outputWithMediaUrn:outputUrn name:@"output" outputDescription:@"the output"]];
    fetched.version = 1;
    CSCap *unknown = makeTestCap(inputUrn, outputUrn, @"unknown-7434", @"Unknown");
    NSString *fetchedUrn = [fetched.capUrn toString];
    @synchronized ([CSDraftRegistryProtocol class]) {
        CSDraftRegistryBodies = @{
            [NSString stringWithFormat:@"caps/%@/1.json", CSDraftSha256(fetchedUrn)]:
                [NSJSONSerialization dataWithJSONObject:[fetched toDictionary] options:0 error:nil],
        };
    }
    NSString *unique = [NSUUID UUID].UUIDString.lowercaseString;
    NSString *anchor = [NSString stringWithFormat:@"https://127.0.0.1:9/capdag-live-cap-fab-tests/%@", unique];
    NSString *slug = [NSString stringWithFormat:@"live-cap-fab-tests-%@", unique];
    CSFabricRegistry *registry = [[CSFabricRegistry alloc] initWithCharter:[CSFabricRegistry publisherLayoutCharterForAnchor:anchor slug:slug]
                                                                    config:[CSFabricRegistryConfig configWithAnchor:anchor]
                                                           manifestVersion:1
                                                      bootstrapFromNetwork:NO];
    NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    config.protocolClasses = @[[CSDraftRegistryProtocol class]];
    registry.session = [NSURLSession sessionWithConfiguration:config];
    [self addTeardownBlock:^{
        [[NSFileManager defaultManager] removeItemAtPath:[[CSFabricRegistry capdagCacheRoot] stringByAppendingPathComponent:slug]
                                                   error:nil];
    }];
    for (NSString *media in @[inputUrn, outputUrn]) {
        NSError *seedError = nil;
        XCTAssertTrue(([registry addMediaDef:@{@"urn": media, @"media_type": @"text/plain", @"title": media, @"version": @1}
                                       error:&seedError]), @"%@", seedError);
    }
    [registry listCapInManifestForTest:fetchedUrn defver:1];
    NSString *cacheFile = [registry capCacheFileForTest:fetchedUrn defver:1];

    CSLiveCapFab *graph = [CSLiveCapFab graph];
    XCTestExpectation *synced = [self expectationWithDescription:@"the graph is synced"];
    [graph syncFromCapUrns:@[CSCapIdentity, fetchedUrn, [unknown.capUrn toString]] registry:registry completion:^(NSError *error) {
        XCTAssertNil(error, @"the fetched cap is held and the unknown one dropped: %@", error);
        [synced fulfill];
    }];
    [self waitForExpectations:@[synced] timeout:10.0];

    XCTAssertEqual([graph edgeCount], 1u, @"the fetched cap is in the graph, the one the manifest does not define is dropped");
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:cacheFile],
                  @"the fetched definition is in the cache for the next run: %@", cacheFile);
}

// TEST7277: A patch cap's edge gives what it was sent with its change, not its declared output: JSON to YAML sent a JSON list of records file gives a YAML list of records, no file, which the save of a YAML list of records takes
- (void)test7277_aPatchEdgeGivesWhatItWasSentWithItsChange {
    CSMediaUrn *source = mediaOf(@"media:enc=utf8;ext=json;fmt=json;list;record");
    CSMediaUrn *target = mediaOf(@"media:enc=utf8;ext=yaml;fmt=yaml;list;record");
    CSLiveCapFab *graph = [CSLiveCapFab graph];
    [graph syncFromCaps:@[
        capOfUrn(@"cap:convert-format;effect=patch;in=\"media:enc=utf8;fmt=json\";json-to-yaml;out=\"media:enc=utf8;fmt=yaml;!ext\"", @"Convert JSON to YAML", NO),
        capOfUrn(@"cap:in=\"media:enc=utf8;fmt=yaml;list;record;!ext\";out=\"media:enc=utf8;ext=yaml;fmt=yaml;list;record\";save-as-yaml", @"Save as YAML List of Records", NO),
    ] bookendUrns:@[source, target]];

    NSArray<CSStrand *> *routes = [self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:source target:target maxDepth:4 maxPaths:10 isSequence:NO error:e]; }];
    XCTAssertEqual(routes.count, 1u, @"JSON to YAML, then the save");
    XCTAssertEqual(routes.firstObject.capStepCount, 2);
    NSString *converted = routes.firstObject.steps.firstObject.toSpec;
    XCTAssertTrue([mediaOf(converted) isEquivalentTo:mediaOf(@"media:enc=utf8;!ext;fmt=yaml;list;record")],
                  @"the patch gives a YAML list of records, no file, not %@", converted);
}

// TEST7275: A target is a search over what routes give: from a YAML record, every route whose output is inside the JSON file type reaches it, listed nearest to what was asked first, each with what it gives
- (void)test7275_routesToATargetAreEveryRouteInsideItNearestFirst {
    CSLiveCapFab *graph = jsonSavesGraph();
    CSMediaUrn *source = mediaOf(@"media:enc=utf8;ext=yaml;fmt=yaml;record");
    CSMediaUrn *target = mediaOf(@"media:enc=utf8;ext=json;fmt=json");

    NSArray<CSStrand *> *routes = [self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:source target:target maxDepth:4 maxPaths:50 isSequence:NO error:e]; }];
    NSArray<NSString *> *caps = lastCaps(routes);
    NSUInteger generic = indexOfCap(caps, kSaveAsJson);
    NSUInteger record = indexOfCap(caps, kSaveAsJsonRecord);
    NSUInteger listOfRecords = indexOfCap(caps, kSaveAsJsonListOfRecords);
    XCTAssertTrue(generic != NSNotFound && record != NSNotFound && listOfRecords != NSNotFound,
                  @"a route ends with each save: %@", caps);
    XCTAssertTrue(generic < record && record < listOfRecords,
                  @"the generic save (as specific as the target), then the record save, then the list-of-records save: %@", caps);
    for (CSStrand *route in routes) {
        CSMediaUrn *gives = mediaOf(route.steps.lastObject.toSpec);
        XCTAssertTrue([gives satisfies:target], @"%@ is inside %@", gives, target);
        XCTAssertTrue([mediaOf(route.targetMediaUrn) isEquivalentTo:gives],
                      @"the route names what it gives, %@, not %@", gives, route.targetMediaUrn);
    }
}

static NSString *const kTranscript = @"media:enc=utf8;fmt=json;record;transcript";

// A graph where a WAV file becomes a transcript, a named record no file type is, given as a
// sequence of one per window when `windows`; a JSON record and any JSON are saved as `.json` files.
static CSLiveCapFab *transcriptGraph(BOOL windows) {
    CSCap *transcribe = makeTestCap(@"media:audio;ext=wav", kTranscript, @"transcribe", @"Transcribe");
    CSCapOutput *output = [CSCapOutput outputWithMediaUrn:kTranscript name:@"output" outputDescription:@"o"];
    [transcribe addOutput:[output outputAsSequence:windows]];
    NSArray<CSCap *> *caps = @[
        makeTestCap(@"media:audio;ext=mp3", @"media:audio;ext=wav", @"decode", @"Decode"),
        transcribe,
        capOfUrn(kSaveAsJson, @"Save as JSON", NO),
        capOfUrn(kSaveAsJsonRecord, @"Save as JSON Record", NO),
        makeTestCap(@"media:enc=utf8;fmt=json;record", @"media:enc=utf8;fmt=json;note;record", @"annotate", @"Annotate"),
    ];
    NSMutableArray<CSMediaUrn *> *bookends = [NSMutableArray array];
    for (NSString *text in @[@"media:audio;ext=mp3",
                             @"media:audio;ext=wav",
                             @"media:enc=utf8;ext=json;fmt=json",
                             @"media:enc=utf8;ext=json;fmt=json;list",
                             @"media:enc=utf8;ext=json;fmt=json;record",
                             @"media:enc=utf8;ext=json;fmt=json;list;record"]) {
        [bookends addObject:mediaOf(text)];
    }
    CSLiveCapFab *graph = [CSLiveCapFab graph];
    [graph syncFromCaps:caps bookendUrns:bookends];
    return graph;
}

// TEST7495: A target no file type is inside, a transcript, is reached by the route that saves one: from a WAV and an MP3 file, the transcription, then the save of a JSON record first and of any JSON after, one value or each of a sequence; a cap between the transcript and its save gives another value, and is no route to the transcript
- (void)test7495_aNamedRecordIsReachedBySavingIt {
    CSMediaUrn *transcript = mediaOf(kTranscript);
    for (NSNumber *windows in @[@NO, @YES]) {
        CSLiveCapFab *graph = transcriptGraph(windows.boolValue);
        for (NSArray *sourceAndBefore in @[@[@"media:audio;ext=wav", @[]], @[@"media:audio;ext=mp3", @[@"Decode"]]]) {
            CSMediaUrn *source = mediaOf(sourceAndBefore[0]);
            NSArray<CSStrand *> *routes = [self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:source target:transcript maxDepth:6 maxPaths:50 isSequence:NO error:e]; }];
            NSArray<NSString *> *saves = @[kSaveAsJsonRecord, kSaveAsJson];
            XCTAssertEqual(routes.count, saves.count, @"from %@, windows %@", source, windows);
            NSArray<NSString *> *caps = lastCaps(routes);
            for (NSUInteger i = 0; i < MIN(routes.count, saves.count); i++) {
                XCTAssertEqual(indexOfCap(caps, saves[i]), i, @"%@", caps);
                NSInteger expected = (NSInteger)[sourceAndBefore[1] count] + 2;
                XCTAssertEqual(routes[i].capStepCount, expected, @"nothing stands between the transcript and its save");
                XCTAssertEqual(routes[i].totalSteps, expected + (windows.boolValue ? 1 : 0), @"each window is saved as its own file");
                XCTAssertTrue([mediaOf(routes[i].steps.lastObject.fromSpec) isEquivalentTo:transcript], @"the save takes the transcript");
                XCTAssertTrue([graph isBookend:mediaOf(routes[i].targetMediaUrn)], @"the route gives a file");
            }
        }
    }
}

// TEST7496: A target some file type is inside gains nothing from what a route saves: a record is reached by the record save and not by the generic one, whose file may be a list; and what a source can become lists files, never the transcript
- (void)test7496_aTargetAFileTypeIsInsideIsReachedAsBefore {
    CSLiveCapFab *graph = transcriptGraph(NO);
    CSMediaUrn *wav = mediaOf(@"media:audio;ext=wav");
    for (NSString *text in @[@"media:record", @"media:enc=utf8;fmt=json;record"]) {
        CSMediaUrn *target = mediaOf(text);
        NSArray<CSStrand *> *routes = [self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:wav target:target maxDepth:6 maxPaths:50 isSequence:NO error:e]; }];
        XCTAssertGreaterThan(routes.count, 0u);
        for (CSStrand *route in routes) {
            XCTAssertTrue([mediaOf(route.targetMediaUrn) satisfies:target], @"%@ gives %@", route.pathDescription, route.targetMediaUrn);
        }
    }
    NSArray<CSReachableTargetInfo *> *targets = [self admitted:^NSArray *(NSError **e) { return [graph getReachableTargetsFromSource:wav maxDepth:6 isSequence:NO error:e]; }];
    XCTAssertGreaterThan(targets.count, 0u);
    for (CSReachableTargetInfo *target in targets) {
        XCTAssertGreaterThan(target.bookends.count, 0u, @"only files are listed");
    }
}

// TEST7276: A route whose output may fall outside the target does not reach it: none from a YAML record reaches a JSON file that is neither a list nor a record, and the generic save does not reach a JSON record file, which the record save does
- (void)test7276_aRouteThatMayGiveMoreThanWasAskedDoesNotReachIt {
    CSLiveCapFab *graph = jsonSavesGraph();
    CSMediaUrn *source = mediaOf(@"media:enc=utf8;ext=yaml;fmt=yaml;record");

    CSMediaUrn *plain = mediaOf(@"media:enc=utf8;ext=json;fmt=json;!list;!record");
    NSArray<NSString *> *plainCaps = lastCaps([self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:source target:plain maxDepth:4 maxPaths:50 isSequence:NO error:e]; }]);
    XCTAssertEqual(plainCaps.count, 0u,
                   @"no save of a YAML record's content gives JSON that is surely neither a list nor a record: %@", plainCaps);

    CSMediaUrn *recordFile = mediaOf(@"media:enc=utf8;ext=json;fmt=json;record");
    NSArray<NSString *> *caps = lastCaps([self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:source target:recordFile maxDepth:4 maxPaths:50 isSequence:NO error:e]; }]);
    XCTAssertNotEqual(indexOfCap(caps, kSaveAsJsonRecord), NSNotFound, @"%@", caps);
    XCTAssertEqual(indexOfCap(caps, kSaveAsJson), NSNotFound,
                   @"the generic save may write a list or a value, so it does not reach a JSON record file: %@", caps);
}

// TEST1290: A route is loop-free: from a type to itself, A→B and B→A give no route, since every route back steps into the source.
- (void)test1290_iddfsFindsNoRouteBackToTheSource {
    CSLiveCapFab *graph = [CSLiveCapFab graph];
    [graph addCap:makeTestCap(@"media:a", @"media:b", @"a-to-b", @"A to B")];
    [graph addCap:makeTestCap(@"media:b", @"media:a", @"b-to-a", @"B to A")];
    CSMediaUrn *source = mediaOf(@"media:a");
    [graph setBookends:@[source, mediaOf(@"media:b")]];
    NSArray<CSStrand *> *routes = [self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:source target:source maxDepth:5 maxPaths:100 isSequence:NO error:e]; }];
    XCTAssertEqual(routes.count, 0u, @"no loop-free route returns to the source");
}

// TEST1292: Reachable targets and the path search agree on a cycle: from A in A→B→C→A, B and C are listed and found, and A neither.
- (void)test1292_bfsIddfsAgreeOnACycle {
    CSLiveCapFab *graph = [CSLiveCapFab graph];
    [graph addCap:makeTestCap(@"media:a", @"media:b", @"a-to-b", @"A to B")];
    [graph addCap:makeTestCap(@"media:b", @"media:c", @"b-to-c", @"B to C")];
    [graph addCap:makeTestCap(@"media:c", @"media:a", @"c-to-a", @"C to A")];
    [graph setBookends:@[mediaOf(@"media:a"), mediaOf(@"media:b"), mediaOf(@"media:c")]];
    CSMediaUrn *source = mediaOf(@"media:a");
    NSMutableArray<NSString *> *listed = [NSMutableArray array];
    for (CSReachableTargetInfo *target in [self admitted:^NSArray *(NSError **e) { return [graph getReachableTargetsFromSource:source maxDepth:5 isSequence:NO error:e]; }]) {
        [listed addObject:target.mediaUrn];
    }
    [listed sortUsingSelector:@selector(compare:)];
    XCTAssertEqualObjects(listed, (@[@"media:b", @"media:c"]), @"the source's own type is no target");
}

// TEST7428: A route may pass through a node inside the target before its end: with a → t1 and t1 → t2, both inside the target and both file types, the route to t1 and the route on to t2 are both found, the shorter first
- (void)test7428_aRoutePassesThroughANodeInsideTheTarget {
    CSLiveCapFab *graph = [CSLiveCapFab graph];
    [graph addCap:makeTestCap(@"media:a", @"media:t;one", @"a-to-t1", @"A to T1")];
    [graph addCap:makeTestCap(@"media:t;one", @"media:t;two", @"t1-to-t2", @"T1 to T2")];
    [graph setBookends:@[mediaOf(@"media:a"), mediaOf(@"media:t;one"), mediaOf(@"media:t;two")]];
    NSArray<CSStrand *> *routes = [self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:mediaOf(@"media:a") target:mediaOf(@"media:t") maxDepth:4 maxPaths:10 isSequence:NO error:e]; }];
    XCTAssertEqual(routes.count, 2u, @"both routes are found");
    XCTAssertTrue([mediaOf(routes[0].targetMediaUrn) isEquivalentTo:mediaOf(@"media:t;one")]);
    XCTAssertEqual(routes[0].capStepCount, 1);
    XCTAssertTrue([mediaOf(routes[1].targetMediaUrn) isEquivalentTo:mediaOf(@"media:t;two")]);
    XCTAssertEqual(routes[1].capStepCount, 2);
}

// TEST7429: What a source can become is one target per node: from a YAML record, the generic JSON save's result is listed once, carrying the four JSON file types it may be, and its route is not counted toward the JSON record file, which only the record save gives
- (void)test7429_aReachedNodeIsOneTargetCarryingItsBookends {
    CSLiveCapFab *graph = jsonSavesGraph();
    CSMediaUrn *source = mediaOf(@"media:enc=utf8;ext=yaml;fmt=yaml;record");
    NSArray<CSReachableTargetInfo *> *targets = [self admitted:^NSArray *(NSError **e) { return [graph getReachableTargetsFromSource:source maxDepth:4 isSequence:NO error:e]; }];
    CSMediaUrn *saved = mediaOf(@"media:enc=utf8;ext=json;fmt=json;?list;?record");
    CSMediaUrn *recordFile = mediaOf(@"media:enc=utf8;ext=json;fmt=json;record");
    NSMutableArray<CSReachableTargetInfo *> *generic = [NSMutableArray array];
    NSMutableArray<CSReachableTargetInfo *> *record = [NSMutableArray array];
    for (CSReachableTargetInfo *target in targets) {
        CSMediaUrn *gives = mediaOf(target.mediaUrn);
        if ([gives isEquivalentTo:saved]) [generic addObject:target];
        if ([gives isEquivalentTo:recordFile]) [record addObject:target];
        XCTAssertFalse([gives isEquivalentTo:source], @"the source's own type is no target");
    }
    XCTAssertEqual(generic.count, 1u, @"the generic save's result is listed once");
    NSArray<CSMediaUrn *> *files = @[mediaOf(@"media:enc=utf8;ext=json;fmt=json"),
                                    mediaOf(@"media:enc=utf8;ext=json;fmt=json;list"),
                                    recordFile,
                                    mediaOf(@"media:enc=utf8;ext=json;fmt=json;list;record")];
    XCTAssertEqualObjects(generic.firstObject.bookends, sortedMediaTexts(files), @"with every JSON file type it may be");
    XCTAssertEqual(record.count, 1u, @"the record save's result is its own target");
    XCTAssertEqual(record.firstObject.pathCount, 1, @"only the record save's route reaches it");
}

// TEST7430: A route ends on a file type, whatever its target: from a YAML record to JSON content (media:enc=utf8;fmt=json), every route found ends in a save, giving a JSON file type, and none ends on the JSON record content the conversion gives, which no file holds
- (void)test7430_aRouteToContentEndsInASave {
    CSLiveCapFab *graph = jsonSavesGraph();
    CSMediaUrn *source = mediaOf(@"media:enc=utf8;ext=yaml;fmt=yaml;record");
    NSArray<CSStrand *> *routes = [self admitted:^NSArray *(NSError **e) { return [graph findPathsToExactTarget:source target:mediaOf(@"media:enc=utf8;fmt=json") maxDepth:4 maxPaths:50 isSequence:NO error:e]; }];
    XCTAssertGreaterThan(routes.count, 0u, @"the saves of the converted JSON reach the target");
    CSMediaUrn *content = mediaOf(@"media:enc=utf8;fmt=json;record;!ext");
    for (CSStrand *route in routes) {
        CSMediaUrn *gives = mediaOf(route.targetMediaUrn);
        XCTAssertTrue([graph isBookend:gives], @"%@ ends on a file type", route.pathDescription);
        CSCapUrn *last = [CSCapUrn fromString:route.steps.lastObject.capUrn error:nil];
        BOOL saves = NO;
        for (NSString *save in @[kSaveAsJson, kSaveAsJsonValue, kSaveAsJsonRecord, kSaveAsJsonListOfRecords]) {
            saves = saves || [last isEquivalent:[CSCapUrn fromString:save error:nil]];
        }
        XCTAssertTrue(saves, @"%@ ends in a save", route.pathDescription);
        XCTAssertFalse([gives isEquivalentTo:content], @"no route ends on JSON content no file holds");
    }
}

// TEST7439: a route ends on a live output's content when what it gives is
// wholly inside that content and arrives as a sequence: a CSV file's JSON
// records, a sequence, reach the live output taking JSON records, marked as
// feeding it, with no file type; JSON that may be anything (not wholly
// records) does not; one record, not a sequence, does not.
- (void)test7439_aRouteEndsOnALiveOutputsContentAsASequence {
    NSString *csvText = @"media:enc=utf8;ext=csv;fmt=csv;list;record";
    NSString *recordText = @"media:enc=utf8;fmt=json;record";
    NSString *anyJson = @"media:enc=utf8;fmt=json";
    NSString *one = @"media:enc=utf8;fmt=json;one-record;record";
    CSMediaUrn *(^media)(NSString *) = ^CSMediaUrn *(NSString *text) { return [CSMediaUrn fromString:text error:nil]; };
    CSCap *(^sequenceOf)(CSCap *) = ^CSCap *(CSCap *cap) {
        [cap setOutputs:@[[[CSCapOutput outputWithMediaUrn:[cap.capUrn getOutSpec] name:@"output" outputDescription:@"o"] outputAsSequence:YES]]];
        return cap;
    };
    CSLiveCapFab *graph = [CSLiveCapFab graph];
    [graph addCap:sequenceOf(makeTestCap(csvText, recordText, @"rows", @"Rows"))];
    [graph addCap:sequenceOf(makeTestCap(csvText, anyJson, @"jsonify", @"Jsonify"))];
    [graph addCap:makeTestCap(csvText, one, @"first-row", @"First row")];
    [graph setBookends:@[media(csvText)]];
    CSMediaUrn *socket = media(@"media:live;socket");
    [graph setLiveOutputs:@[@[socket, media(recordText)]]];

    NSArray<CSReachableTargetInfo *> *targets = [self admitted:^NSArray *(NSError **error) {
        return [graph getReachableTargetsFromSource:media(csvText) maxDepth:4 isSequence:NO error:error];
    }];
    XCTAssertEqual(targets.count, 1u, @"only the records, a sequence, end on the output");
    XCTAssertTrue([media(targets.firstObject.mediaUrn) isEquivalentTo:media(recordText)]);
    XCTAssertTrue([media(targets.firstObject.output) isEquivalentTo:socket], @"marked as feeding the output");
    XCTAssertEqual(targets.firstObject.bookends.count, 0u, @"with no file type");
    XCTAssertTrue([graph arrivesAt:media(recordText) isSequence:YES target:media(recordText)]);
    XCTAssertFalse([graph arrivesAt:media(recordText) isSequence:NO target:media(recordText)], @"one value does not end on a live output");
    XCTAssertFalse([graph arrivesAt:media(anyJson) isSequence:YES target:media(anyJson)]);
    // A target naming the output is its content, reached only by a route
    // ending on it.
    XCTAssertTrue([graph arrivesAt:media(recordText) isSequence:YES target:socket]);
    XCTAssertFalse([graph arrivesAt:media(recordText) isSequence:NO target:socket]);
    XCTAssertFalse([graph arrivesAt:media(csvText) isSequence:YES target:socket], @"a file type is no route to the output");
}

static NSString *const kPaged = @"media:document;ext=pdf";
static NSString *const kProse = @"media:enc=utf8;text=prose";
static NSString *const kProseFile = @"media:enc=utf8;ext=txt;text=prose";

/// A cap whose main input is a sequence.
static CSCap *takingMany(NSString *inSpec, NSString *outSpec, NSString *marker, NSString *title) {
    return capOfUrn([NSString stringWithFormat:@"cap:%@;in=\"%@\";out=\"%@\"", marker, inSpec, outSpec], title, YES);
}

/// A document taken apart into pages of prose, prose joined, documents merged,
/// prose summed up, and prose written from a prompt, which says so when `marked`.
static CSLiveCapFab *pagedGraph(BOOL marked) {
    CSCap *takePages = makeTestCap(kPaged, kProseFile, @"take-pages", @"Pages");
    [takePages setOutputs:@[[[CSCapOutput outputWithMediaUrn:kProseFile name:@"output" outputDescription:@"o"] outputAsSequence:YES]]];
    CSCap *write = makeTestCap(kProse, kProseFile, @"write", @"Write");
    if (marked) [write setValue:@{@"main_input": @"instruction"} forKey:@"metadata"];
    CSLiveCapFab *graph = [CSLiveCapFab graph];
    for (CSCap *cap in @[takePages,
                         takingMany(kProse, kProseFile, @"join", @"Join"),
                         takingMany(kPaged, kPaged, @"merge", @"Merge"),
                         makeTestCap(kProse, kProseFile, @"sum-up", @"Sum Up"),
                         write]) {
        [graph addCap:cap];
    }
    [graph setBookends:@[mediaOf(kPaged), mediaOf(kProseFile)]];
    return graph;
}

/// The steps of each route from `source` to a prose file, by title, in their order.
- (NSArray<NSString *> *)routesToProseIn:(CSLiveCapFab *)graph from:(NSString *)source isSequence:(BOOL)isSequence {
    NSArray<CSStrand *> *routes = [self admitted:^NSArray *(NSError **error) {
        return [graph findPathsToExactTarget:mediaOf(source) target:mediaOf(kProseFile) maxDepth:6 maxPaths:50 isSequence:isSequence error:error];
    }];
    NSDictionary<NSString *, NSString *> *names = @{@"take-pages": @"Pages", @"sum-up": @"Sum Up", @"write": @"Write", @"join-any": @"Join Any",
                                                    @"join": @"Join", @"merge": @"Merge"};
    NSMutableArray<NSString *> *found = [NSMutableArray array];
    for (CSStrand *route in routes) {
        NSMutableArray<NSString *> *steps = [NSMutableArray array];
        for (CSStrandStep *step in route.steps) {
            if (![step isCap]) {
                [steps addObject:@"ForEach"];
                continue;
            }
            // The longest marker the URN holds names the cap: "join-any" before "join".
            NSString *marker = nil;
            for (NSString *candidate in names) {
                if ([step.capUrn containsString:candidate] && candidate.length > marker.length) marker = candidate;
            }
            [steps addObject:names[marker] ?: step.capUrn];
        }
        [found addObject:[steps componentsJoinedByString:@" > "]];
    }
    return found;
}

// TEST7497: One result for the whole of what was given comes before one for each part: a document's text, then the text of each page, then the summary of the document, then a summary of each page. Several documents are each taken whole
- (void)test7497_theWholeComesBeforeItsParts {
    CSLiveCapFab *graph = pagedGraph(YES);
    XCTAssertEqualObjects([self routesToProseIn:graph from:kPaged isSequence:NO],
                          (@[@"Pages > Join", @"Pages", @"Pages > Join > Sum Up", @"Pages > ForEach > Sum Up"]));
    NSArray<NSString *> *each = [self routesToProseIn:graph from:kPaged isSequence:YES];
    XCTAssertGreaterThanOrEqual(each.count, 2u);
    XCTAssertEqualObjects([each subarrayWithRange:NSMakeRange(0, MIN(each.count, 2u))],
                          (@[@"ForEach > Pages > Join", @"ForEach > Pages"]));
}

// TEST7498: A route may end with one step that keeps the type and count in hand, making something else of the same form: a text's summary is a text. Nothing follows it, and no route uses a cap twice
- (void)test7498_aLastStepMayKeepTheTypeInHand {
    CSLiveCapFab *graph = pagedGraph(YES);
    XCTAssertEqualObjects([self routesToProseIn:graph from:kProseFile isSequence:NO], (@[@"Sum Up"]));
    for (NSString *route in [self routesToProseIn:graph from:kPaged isSequence:YES]) {
        XCTAssertLessThanOrEqual([route componentsSeparatedByString:@"Join"].count, 2u, @"%@", route);
        XCTAssertLessThanOrEqual([route componentsSeparatedByString:@"Sum Up"].count, 2u, @"%@", route);
        XCTAssertFalse([route containsString:@"Sum Up >"], @"%@", route);
    }
}

// TEST7499: A cap that takes several values and gives one inside what it takes is no step where there is one value alone, in the routes to a target and in what a source can become; the parts a step made of it are joined, and so are the values given together
- (void)test7499_oneValueIsNotJoined {
    NSString *table = @"media:enc=utf8;ext=csv;fmt=csv";
    CSLiveCapFab *graph = [CSLiveCapFab graph];
    [graph addCap:takingMany(@"media:enc=utf8", kProseFile, @"join-any", @"Join Any")];
    [graph setBookends:@[mediaOf(table), mediaOf(kProseFile)]];
    XCTAssertEqualObjects([self routesToProseIn:graph from:table isSequence:NO], @[]);
    XCTAssertEqualObjects([self routesToProseIn:graph from:table isSequence:YES], (@[@"Join Any"]));
    for (NSNumber *several in @[@NO, @YES]) {
        NSArray<CSReachableTargetInfo *> *targets = [self admitted:^NSArray *(NSError **error) {
            return [graph getReachableTargetsFromSource:mediaOf(table) maxDepth:4 isSequence:several.boolValue error:error];
        }];
        XCTAssertEqual(targets.count, several.boolValue ? 1u : 0u);
    }
    XCTAssertEqualObjects([self routesToProseIn:pagedGraph(YES) from:kPaged isSequence:NO].firstObject, @"Pages > Join");
}

// TEST7500: A cap whose definition says that its main input is an instruction is in no route the planner finds; one that says nothing is
- (void)test7500_aCapGivenAnInstructionIsNoStepOfThePlanner {
    XCTAssertFalse([[self routesToProseIn:pagedGraph(YES) from:kProseFile isSequence:NO] containsObject:@"Write"]);
    XCTAssertTrue([[self routesToProseIn:pagedGraph(NO) from:kProseFile isSequence:NO] containsObject:@"Write"]);
}

// TEST12877: a sink is never a step of a path. A discard takes anything and produces nothing; with it in the graph, text reached `media:void`, which conforms to `media:`, and went on into a cap that takes anything — a path to the target through a value that never exists.
- (void)test12877_aSinkIsNeverAStepOfAPath {
    NSError *error = nil;
    CSCapUrn *sink = [CSCapUrn fromString:CSCapDiscard error:&error];
    XCTAssertNotNil(sink, @"%@", error);
    CSCap *discard = [CSCap capWithUrn:sink title:@"Discard" aliases:@[@"discard"]];
    [discard addArg:[CSCapArg argWithMediaUrn:@"media:"
                                         name:@"input"
                                     required:YES
                                      sources:@[[CSArgSource stdinSourceWithMediaUrn:@"media:"]]]];
    CSCap *render = makeTestCap(kProseFile, @"media:ext=png;image", @"render", @"Render");
    CSCap *thumbnail = makeTestCap(@"media:", @"media:ext=png;image", @"thumbnail", @"Thumbnail");
    CSLiveCapFab *graph = [CSLiveCapFab graph];
    [graph addCap:discard];
    [graph addCap:render];
    [graph addCap:thumbnail];
    [graph setBookends:allBookends(@[render, thumbnail])];
    XCTAssertEqual([graph edgeCount], 2u, @"the sink adds no edge");

    NSArray<CSStrand *> *paths = [self admitted:^NSArray *(NSError **refused) {
        return [graph findPathsToExactTarget:mediaOf(kProseFile) target:mediaOf(@"media:ext=png;image") maxDepth:4 maxPaths:50 isSequence:NO error:refused];
    }];
    NSMutableArray<NSArray<NSString *> *> *routes = [NSMutableArray array];
    for (CSStrand *path in paths) {
        [routes addObject:[path.steps valueForKey:@"capUrn"]];
    }
    // Render, thumbnail on the text itself, and a thumbnail of what was rendered.
    NSString *renders = [render.capUrn toString], *makesThumbnail = [thumbnail.capUrn toString];
    XCTAssertEqualObjects(routes, (@[@[renders], @[makesThumbnail], @[renders, makesThumbnail]]));
    for (CSStrand *path in paths) {
        for (CSStrandStep *step in path.steps) {
            XCTAssertFalse([mediaOf(step.toSpec) isVoid], @"a step to media:void: %@", routes);
        }
    }
}

// TEST8062: An abstract cap is a dispatch umbrella, backed by no cartridge, and never a runnable edge of the graph; the concrete cap of the same shape is one
- (void)test8062_abstractCapExcludedFromGraph {
    CSCap *umbrella = makeTestCap(@"media:document", @"media:enc=utf8;page;text=prose", @"disbind", @"Disbind");
    [umbrella setValue:@YES forKey:@"isAbstract"];
    CSLiveCapFab *graph = [CSLiveCapFab graph];
    [graph addCap:umbrella];
    XCTAssertEqual([graph edgeCount], 0u);
    XCTAssertEqual([graph nodeCount], 0u);
    [graph addCap:makeTestCap(@"media:document;ext=pdf", @"media:enc=utf8;page;text=prose", @"disbind", @"Disbind PDF")];
    XCTAssertEqual([graph edgeCount], 1u);
}

@end
