//
//  CSFabricAliasTests.m
//  CapDAGTests
//
//  Fabric alias tests — mirror the Rust reference (capdag) test-for-test.
//  Shared test numbers (1880-1892) test the same behavior, with the same
//  method, across every capdag implementation. The objc mirror has no
//  machine-notation parser, so the notation-parser tests 1883-1886 do not
//  apply here (they belong only to mirrors that implement that parser).
//

#import <XCTest/XCTest.h>
#import "CSFabricRegistry.h"
#import "CSCap.h"
#import "CSCapUrn.h"

@interface CSFabricAliasTests : XCTestCase
@end

@implementation CSFabricAliasTests

static CSCap *buildExtractCap(void) {
    NSError *e = nil;
    CSCapUrn *urn = [CSCapUrn fromString:@"cap:extract;in=\"media:document;ext=pdf\";out=\"media:enc=utf8\"" error:&e];
    return [CSCap capWithUrn:urn
                       title:@"extract"
                     aliases:@[@"extract"]
                 description:nil
               documentation:nil
                    metadata:@{}
                        args:@[]
                      outputs:@[]
                metadataJSON:nil];
}

// TEST1880: alias name normalization lowercases and accepts the allowed character class; rejects colon, whitespace, and out-of-class chars with the right error. A broken validator would let a URN-shaped or whitespace name through, or mangle a valid name.
- (void)test1880_AliasNameNormalizationRules {
    NSError *err = nil;
    XCTAssertEqualObjects(CSNormalizeAliasName(@"JSONDoc", &err), @"jsondoc");
    XCTAssertEqualObjects(CSNormalizeAliasName(@"my.alias-1_x", &err), @"my.alias-1_x");

    XCTAssertNil(CSNormalizeAliasName(@"", &err));
    XCTAssertNil(CSNormalizeAliasName(@"pdf:text", &err));
    XCTAssertNil(CSNormalizeAliasName(@"my alias", &err));
    XCTAssertNil(CSNormalizeAliasName(@"a/b", &err));
}

// TEST1980: an alias name lowercases A-Z and no other character, and refuses
// every Unicode White_Space character as whitespace: under Unicode case
// mapping KELVIN SIGN lowercases to `k`, and one implementation would publish
// a name another refuses.
- (void)test1980_AliasNamesLowercaseOnlyASCIILetters {
    NSError *err = nil;
    XCTAssertEqualObjects(CSNormalizeAliasName(@"JSONDoc", &err), @"jsondoc");
    NSString *(^refusal)(NSString *) = ^NSString *(NSString *name) {
        NSError *error = nil;
        XCTAssertNil(CSNormalizeAliasName(name, &error), @"%@ must be refused", name);
        return error.localizedDescription;
    };
    NSString *(^with)(unichar) = ^NSString *(unichar ch) { return [NSString stringWithFormat:@"a%Cb", ch]; };
    XCTAssertTrue([refusal([NSString stringWithFormat:@"%Cind", (unichar)0x212A]) containsString:@"invalid characters"], @"KELVIN SIGN is no ASCII letter");
    XCTAssertTrue([refusal(with(0xA0)) containsString:@"whitespace"], @"NO-BREAK SPACE is white space");
    XCTAssertTrue([refusal(with(0x85)) containsString:@"whitespace"], @"NEXT LINE is white space");
    XCTAssertTrue([refusal(with(0xFEFF)) containsString:@"invalid characters"], @"ZERO WIDTH NO-BREAK SPACE is not white space");
    XCTAssertTrue([refusal(with(0x1C)) containsString:@"invalid characters"], @"FILE SEPARATOR is not white space");
}

// TEST1881: URN-vs-alias detection keys purely on the presence of ':'. The whole design rests on this discriminator being exact.
- (void)test1881_TokenURNvsAliasDetection {
    XCTAssertTrue(CSTokenIsURN(@"cap:in=\"media:document;ext=pdf\";extract;out=\"media:enc=utf8\""));
    XCTAssertTrue(CSTokenIsURN(@"media:enc=utf8;fmt=json;record"));
    XCTAssertFalse(CSTokenIsURN(@"pdf2text"));
    XCTAssertTrue(CSIsAliasToken(@"pdf2text"));
    XCTAssertFalse(CSIsAliasToken(@"media:enc=utf8"));
}

// TEST1882: alias target classification distinguishes cap from media by prefix and rejects a non-URN target. The typed-boundary enforcement in the registry depends on this.
- (void)test1882_ClassifyAliasTargetByPrefix {
    CSAliasTargetKind kind;
    XCTAssertTrue(CSClassifyAliasTarget(@"media:enc=utf8;fmt=json;record", &kind));
    XCTAssertEqual(kind, CSAliasTargetKindMedia);

    XCTAssertTrue(CSClassifyAliasTarget(@"cap:effect=patch;in=\"media:image\";name;out=\"media:ext=png;image\"", &kind));
    XCTAssertEqual(kind, CSAliasTargetKindCap);

    XCTAssertFalse(CSClassifyAliasTarget(@"not-a-urn", NULL));
}

// TEST1887: the Manifest type round-trips an `aliases` map.
- (void)test1887_ManifestRoundTripsAliases {
    CSFabricRegistry *reg = [[CSFabricRegistry alloc] initForTest];
    NSError *seedError = nil;
    XCTAssertTrue(([reg insertCachedAliasForTest:@{@"name": @"pdf2text", @"target": @"cap:effect=none", @"version": @3} error:&seedError]), @"%@", seedError);
    XCTAssertTrue(([reg insertCachedAliasForTest:@{@"name": @"jsondoc", @"target": @"media:enc=utf8;fmt=json;record", @"version": @1} error:&seedError]), @"%@", seedError);
    NSDictionary *m = [reg manifestDictionary];
    NSDictionary *aliases = m[@"aliases"];
    XCTAssertEqualObjects(aliases[@"pdf2text"], @3);
    XCTAssertEqualObjects(aliases[@"jsondoc"], @1);
}

// TEST1888: resolve_alias returns the alias target untyped. Seeding a media alias and resolving it yields the media URN; a malformed alias name is rejected before any lookup.
- (void)test1888_ResolveAliasReturnsTarget {
    CSFabricRegistry *reg = [[CSFabricRegistry alloc] initForTest];
    NSError *seedError = nil;
    XCTAssertTrue(([reg insertCachedAliasForTest:@{@"name": @"jsondoc", @"target": @"media:enc=utf8;fmt=json;record", @"version": @1} error:&seedError]), @"%@", seedError);

    XCTestExpectation *e1 = [self expectationWithDescription:@"lower"];
    [reg resolveAlias:@"jsondoc" completion:^(NSString *target, NSError *error) {
        XCTAssertNil(error);
        XCTAssertEqualObjects(target, @"media:enc=utf8;fmt=json;record");
        [e1 fulfill];
    }];
    XCTestExpectation *e2 = [self expectationWithDescription:@"mixed-case"];
    [reg resolveAlias:@"JSONDoc" completion:^(NSString *target, NSError *error) {
        XCTAssertNil(error);
        XCTAssertEqualObjects(target, @"media:enc=utf8;fmt=json;record");
        [e2 fulfill];
    }];
    XCTestExpectation *e3 = [self expectationWithDescription:@"malformed"];
    [reg resolveAlias:@"bad:name" completion:^(NSString *target, NSError *error) {
        XCTAssertNotNil(error);
        [e3 fulfill];
    }];
    [self waitForExpectationsWithTimeout:5.0 handler:nil];
}

// TEST1889: resolve alias typed enforces the expected kind.
- (void)test1889_ResolveAliasTypedEnforcesKind {
    CSFabricRegistry *reg = [[CSFabricRegistry alloc] initForTest];
    NSError *seedError = nil;
    XCTAssertTrue(([reg insertCachedAliasForTest:@{@"name": @"jsondoc", @"target": @"media:enc=utf8;fmt=json;record", @"version": @1} error:&seedError]), @"%@", seedError);

    XCTestExpectation *ok = [self expectationWithDescription:@"media ok"];
    [reg resolveAliasTyped:@"jsondoc" expected:CSAliasTargetKindMedia completion:^(NSString *target, NSError *error) {
        XCTAssertNil(error);
        [ok fulfill];
    }];
    XCTestExpectation *any = [self expectationWithDescription:@"untyped ok"];
    [reg resolveAliasTyped:@"jsondoc" expected:-1 completion:^(NSString *target, NSError *error) {
        XCTAssertNil(error);
        [any fulfill];
    }];
    XCTestExpectation *bad = [self expectationWithDescription:@"wrong kind"];
    [reg resolveAliasTyped:@"jsondoc" expected:CSAliasTargetKindCap completion:^(NSString *target, NSError *error) {
        XCTAssertNotNil(error, @"a media alias demanded as a cap must fail hard");
        [bad fulfill];
    }];
    [self waitForExpectationsWithTimeout:5.0 handler:nil];
}

// TEST1890: get_cap accepts a cap alias and returns the aliased cap; a media alias passed to get_cap fails hard (typed boundary). This proves alias substitution AND type enforcement at the registry's cap surface.
- (void)test1890_GetCapViaAliasAndTypeMismatch {
    CSFabricRegistry *reg = [[CSFabricRegistry alloc] initForTest];
    CSCap *cap = buildExtractCap();
    NSString *canonical = [cap.capUrn toString];
    [reg insertCachedCapForTest:cap];
    NSError *seedError = nil;
    XCTAssertTrue(([reg insertCachedAliasForTest:@{@"name": @"pdf2text", @"target": canonical, @"version": @1} error:&seedError]), @"%@", seedError);

    XCTestExpectation *ok = [self expectationWithDescription:@"cap alias"];
    [reg getCapWithUrn:@"pdf2text" completion:^(CSCap *got, NSError *error) {
        XCTAssertNil(error);
        XCTAssertEqualObjects([got.capUrn toString], canonical);
        [ok fulfill];
    }];

    XCTAssertTrue(([reg insertCachedAliasForTest:@{@"name": @"jsondoc", @"target": @"media:enc=utf8;fmt=json;record", @"version": @1} error:&seedError]), @"%@", seedError);
    XCTestExpectation *bad = [self expectationWithDescription:@"media alias at getCap"];
    [reg getCapWithUrn:@"jsondoc" completion:^(CSCap *got, NSError *error) {
        XCTAssertNotNil(error, @"a media alias at getCap must fail hard");
        [bad fulfill];
    }];
    [self waitForExpectationsWithTimeout:5.0 handler:nil];
}

// TEST1891: get_media_def accepts a media alias and returns the aliased spec; a cap alias passed to get_media_def fails hard.
- (void)test1891_GetMediaDefViaAliasAndTypeMismatch {
    CSFabricRegistry *reg = [[CSFabricRegistry alloc] initForTest];
    NSError *seedError = nil;
    XCTAssertTrue(([reg addMediaDef:@{@"urn": @"media:enc=utf8;fmt=json;record", @"media_type": @"application/json", @"title": @"JSON"} error:&seedError]), @"%@", seedError);
    XCTAssertTrue(([reg insertCachedAliasForTest:@{@"name": @"jsondoc", @"target": @"media:enc=utf8;fmt=json;record", @"version": @1} error:&seedError]), @"%@", seedError);

    XCTestExpectation *ok = [self expectationWithDescription:@"media alias"];
    [reg getMediaDef:@"jsondoc" completion:^(NSDictionary *spec, NSError *error) {
        XCTAssertNil(error);
        XCTAssertEqualObjects(spec[@"urn"], @"media:enc=utf8;fmt=json;record");
        [ok fulfill];
    }];

    XCTAssertTrue(([reg insertCachedAliasForTest:@{@"name": @"pdf2text",
                                                   @"target": @"cap:extract;in=\"media:document;ext=pdf\";out=\"media:enc=utf8\"",
                                                   @"version": @1} error:&seedError]), @"%@", seedError);
    XCTestExpectation *bad = [self expectationWithDescription:@"cap alias at getMediaDef"];
    [reg getMediaDef:@"pdf2text" completion:^(NSDictionary *spec, NSError *error) {
        XCTAssertNotNil(error, @"a cap alias at getMediaDef must fail hard");
        [bad fulfill];
    }];
    [self waitForExpectationsWithTimeout:5.0 handler:nil];
}

// TEST1892: an unknown alias name is a hard not-found, never a silent empty; unknown and malformed names are treated the same. This is the "expose issues, no fallback" contract.
- (void)test1892_UnknownAliasIsNotFound {
    CSFabricRegistry *reg = [[CSFabricRegistry alloc] initForTest];

    XCTestExpectation *e1 = [self expectationWithDescription:@"getAlias unknown"];
    [reg getAlias:@"nosuchalias" completion:^(NSDictionary *alias, NSError *error) {
        XCTAssertNil(alias);
        XCTAssertEqual(error.code, 1022, @"%@", error);
        XCTAssertTrue([error.localizedDescription containsString:@"'nosuchalias' is not part of manifest v1"],
                      @"%@", error.localizedDescription);
        [e1 fulfill];
    }];
    XCTestExpectation *e2 = [self expectationWithDescription:@"getAlias malformed"];
    [reg getAlias:@"bad:name" completion:^(NSDictionary *alias, NSError *error) {
        XCTAssertNil(alias);
        XCTAssertEqual(error.code, 1020, @"%@", error);
        XCTAssertTrue([error.localizedDescription containsString:@"invalid alias name"], @"%@", error.localizedDescription);
        [e2 fulfill];
    }];
    [self waitForExpectationsWithTimeout:5.0 handler:nil];

    NSError *err = nil;
    [reg aliasDefverFor:@"nosuchalias" error:&err];
    XCTAssertNotNil(err);
}

@end
