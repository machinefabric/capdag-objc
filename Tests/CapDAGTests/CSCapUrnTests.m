//
//  CSCapUrnTests.m
//  Tests for CSCapUrn tag-based system with required direction (in/out)
//
//  NOTE: All caps now require 'in' and 'out' tags for direction.
//

#import <XCTest/XCTest.h>
#import "CapDAG.h"
#import "CSMediaUrn.h"
@import TaggedUrn;

@interface CSCapUrnTests : XCTestCase
@end

@implementation CSCapUrnTests

#pragma mark - Helper Functions

// Helper function to create test URNs with default direction
// Use media:void for in (no input) and media:object for out by default
// Media URNs with record must be quoted because they contain = sign
static NSString* testUrn(NSString *tags) {
    if (tags == nil || tags.length == 0) {
        return @"cap:in=\"media:void\";out=\"media:enc=utf8;record\"";
    }
    return [NSString stringWithFormat:@"cap:in=\"media:void\";out=\"media:enc=utf8;record\";%@", tags];
}

#pragma mark - Basic Creation Tests

// TEST001: Test that cap URN is created with tags parsed correctly and direction specs accessible
- (void)test001_capUrnCreation {
    NSError *error;
    // Use type=data_processing key=value instead of flag
    CSCapUrn *capUrn = [CSCapUrn fromString:testUrn(@"transform;format=json;type=data_processing") error:&error];

    XCTAssertNotNil(capUrn);
    XCTAssertNil(error);

    XCTAssertEqualObjects([capUrn exactValue:@"type"], @"data_processing");
    XCTAssertTrue([capUrn hasMarkerTag:@"transform"]);
    XCTAssertEqualObjects([capUrn exactValue:@"format"], @"json");
    // Direction is read with getInSpec/getOutSpec; it is no cap-tag
    XCTAssertNil([capUrn getTag:@"in"]);
    XCTAssertNil([capUrn getTag:@"out"]);
    XCTAssertEqualObjects([capUrn getInSpec], @"media:void");
    XCTAssertEqualObjects([capUrn getOutSpec], @"media:enc=utf8;record");
}

// TEST011: Test that serialization uses smart quoting (no quotes for simple lowercase, quotes for special chars/uppercase)
- (void)test011_serializationSmartQuoting {
    NSError *error;
    CSCapUrn *capUrn = [CSCapUrn fromString:testUrn(@"generate;target=thumbnail;ext=pdf") error:&error];

    XCTAssertNotNil(capUrn);
    XCTAssertNil(error);

    // Should be sorted alphabetically: ext, generate, in, out, target.
    // Note: out value contains ; so it must be quoted in the canonical form.
    XCTAssertEqualObjects([capUrn toString], @"cap:ext=pdf;generate;in=media:void;out=\"media:enc=utf8;record\";target=thumbnail");
}

// TEST015: Test that cap: prefix is required and case-insensitive
- (void)test015_capPrefixRequired {
    NSError *error;
    // Missing cap: prefix should fail
    CSCapUrn *capUrn = [CSCapUrn fromString:@"in=media:void;generate;out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNil(capUrn);
    XCTAssertNotNil(error);
    // A URN of another prefix is no cap
    error = nil;
    XCTAssertNil([CSCapUrn fromString:@"media:generate" error:&error]);
    XCTAssertEqual(error.code, CSCapUrnErrorMissingCapPrefix);

    // Valid cap: prefix with in/out should work
    error = nil;
    capUrn = [CSCapUrn fromString:testUrn(@"generate;ext=pdf") error:&error];
    XCTAssertNotNil(capUrn);
    XCTAssertNil(error);
    XCTAssertTrue([capUrn hasMarkerTag:@"generate"]);
}

// TEST016: Test that trailing semicolon is equivalent (same hash, same string, matches)
- (void)test016_trailingSemicolonEquivalence {
    NSError *error;
    // Both with and without trailing semicolon should be equivalent
    CSCapUrn *cap1 = [CSCapUrn fromString:testUrn(@"generate;ext=pdf") error:&error];
    XCTAssertNotNil(cap1);

    CSCapUrn *cap2 = [CSCapUrn fromString:[testUrn(@"generate;ext=pdf") stringByAppendingString:@";"] error:&error];
    XCTAssertNotNil(cap2);

    // They should be equal
    XCTAssertEqualObjects(cap1, cap2);

    // They should have same hash
    XCTAssertEqual([cap1 hash], [cap2 hash]);

    // They should have same string representation (canonical form)
    XCTAssertEqualObjects([cap1 toString], [cap2 toString]);

    // They should match each other
    XCTAssertTrue([cap1 accepts:cap2]);
    XCTAssertTrue([cap2 accepts:cap1]);
}

// TEST939: The canonical form drops `in=media:` and `out=media:` segments. Every spelling of "the same cap with wildcard in/out" collapses to one byte-identical canonical string. This is the contract that makes registry lookups work: the cap-publisher hashes `<canonical-urn>` to compute the cache key, and every language port (Rust, Go, Python, JS, ObjC) must agree on the canonical form for cross-language lookups to land on the same key. A regression that emitted the wildcard segments would silently move the published cap to a different SHA-256 bucket, 404'ing every reader that hashes the canonical form.
- (void)test939_capUrnCanonicalFormDropsWildcardInOut {
    NSString *canonical = @"cap:decimate-sequence";
    NSArray<NSString *> *variants = @[
        @"cap:decimate-sequence",
        @"cap:decimate-sequence;in=media:;out=media:",
        @"cap:in=media:;out=media:;decimate-sequence",
        @"cap:in=media:;decimate-sequence;out=media:",
    ];
    for (NSString *v in variants) {
        NSError *error = nil;
        CSCapUrn *parsed = [CSCapUrn fromString:v error:&error];
        XCTAssertNotNil(parsed, @"variant %@ must parse", v);
        XCTAssertEqualObjects(
            [parsed toString],
            canonical,
            @"input %@ canonicalized to %@, expected %@ — wildcard in/out segments must be elided so the registry SHA-256 key is stable across input spellings",
            v, [parsed toString], canonical);
    }
    // Explicit identity round-trip.
    NSError *error = nil;
    CSCapUrn *identity = [CSCapUrn fromString:@"cap:effect=none" error:&error];
    XCTAssertNotNil(identity);
    XCTAssertEqualObjects([identity toString], @"cap:effect=none");
}

// TEST001 variant: Test empty URN fails
- (void)test6525_InvalidCapUrn {
    NSError *error;
    CSCapUrn *capUrn = [CSCapUrn fromString:@"" error:&error];

    XCTAssertNil(capUrn);
    XCTAssertNotNil(error);
    XCTAssertEqual(error.code, CSCapUrnErrorInvalidFormat);
}

// TEST1406: Value-less tags (bare keys like ";flag") parse as wildcards (mirror-local variant of TEST031)
- (void)test1406_valuelessTagParsing {
    NSError *error;
    // Value-less tags are now valid (parsed as wildcards)
    // Cap URN with valid in/out and a value-less tag should succeed
    CSCapUrn *capUrn = [CSCapUrn fromString:@"cap:in=media:void;optimize;out=\"media:enc=utf8;record\"" error:&error];

    XCTAssertNotNil(capUrn);
    XCTAssertNil(error);
    // Value-less tag is parsed as wildcard
    XCTAssertTrue([capUrn hasMarkerTag:@"optimize"]);

    // Test value-less tag at end of input
    error = nil;
    capUrn = [CSCapUrn fromString:@"cap:in=media:void;out=\"media:enc=utf8;record\";flag" error:&error];
    XCTAssertNotNil(capUrn);
    XCTAssertNil(error);
    XCTAssertTrue([capUrn hasMarkerTag:@"flag"]);
}

// TEST1402: Invalid characters (e.g. '@') in tag keys are rejected by the parser (mirror-local variant of TEST003)
- (void)test1402_invalidCharacters {
    NSError *error;
    CSCapUrn *capUrn = [CSCapUrn fromString:@"cap:in=media:void;type@invalid=value;out=\"media:enc=utf8;record\"" error:&error];

    XCTAssertNil(capUrn);
    XCTAssertNotNil(error);
    XCTAssertEqual(error.code, CSCapUrnErrorInvalidCharacter);
}

#pragma mark - Required Direction Tests

// TEST002: Test that missing 'in' or 'out' defaults to media: wildcard
- (void)test002_directionSpecsDefaultToWildcard {
    NSError *error = nil;
    // Missing 'in' defaults to media:
    CSCapUrn *capUrn = [CSCapUrn fromString:@"cap:out=\"media:enc=utf8;record\";generate" error:&error];
    XCTAssertNotNil(capUrn, @"Missing in should default to media:");
    XCTAssertNil(error);
    XCTAssertEqualObjects([capUrn getInSpec], @"media:");
    XCTAssertEqualObjects([capUrn getOutSpec], @"media:enc=utf8;record");
}

// TEST1400: Missing 'out' defaults to media: wildcard (mirror-local variant of TEST002 covering the out-side case)
- (void)test1400_missingOutSpecDefaultsToWildcard {
    NSError *error = nil;
    // Missing 'out' defaults to media:
    CSCapUrn *capUrn = [CSCapUrn fromString:@"cap:in=media:void;generate" error:&error];
    XCTAssertNotNil(capUrn, @"Missing out should default to media:");
    XCTAssertNil(error);
    XCTAssertEqualObjects([capUrn getInSpec], @"media:void");
    XCTAssertEqualObjects([capUrn getOutSpec], @"media:");
}

// TEST28: Test empty cap URN is illegal after effect transition
- (void)test28_emptyCapUrnIsIllegal {
    NSError *error = nil;
    CSCapUrn *empty = [CSCapUrn fromString:@"cap:" error:&error];
    XCTAssertNil(empty);
    XCTAssertEqual(error.code, CSCapUrnErrorIllegalDeclaration);

    error = nil;
    CSCapUrn *missingInOut = [CSCapUrn fromString:@"cap:raw" error:&error];
    XCTAssertNotNil(missingInOut, @"cap:raw remains legal because the operation axis is non-empty");
    XCTAssertNil(error);
    XCTAssertEqualObjects([missingInOut getInSpec], @"media:");
    XCTAssertEqualObjects([missingInOut getOutSpec], @"media:");
    XCTAssertTrue([missingInOut hasMarkerTag:@"raw"]);
}

// TEST029: Test minimal valid cap URN has just in and out, empty tags
- (void)test029_minimalCapUrn {
    NSError *error = nil;
    // Minimal valid cap URN has just in and out
    CSCapUrn *minimal = [CSCapUrn fromString:@"cap:in=media:void;out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNotNil(minimal);
    XCTAssertNil(error);
    XCTAssertEqualObjects([minimal getInSpec], @"media:void");
    XCTAssertEqualObjects([minimal getOutSpec], @"media:enc=utf8;record");
    XCTAssertEqual(minimal.tags.count, 0); // No extra tags
}

// TEST003: Test that direction specs must match exactly, different in/out types don't match, wildcard matches any
- (void)test003_directionMatching {
    NSError *error = nil;
    // Different inSpec should not match
    CSCapUrn *cap1 = [CSCapUrn fromString:@"cap:in=media:string;test;out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNotNil(cap1);
    CSCapUrn *cap2 = [CSCapUrn fromString:@"cap:in=media:;test;out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNotNil(cap2);
    XCTAssertFalse([cap1 accepts:cap2]);

    // Different outSpec should not match
    CSCapUrn *cap3 = [CSCapUrn fromString:@"cap:in=media:void;test;out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNotNil(cap3);
    CSCapUrn *cap4 = [CSCapUrn fromString:@"cap:in=media:void;test;out=media:binary" error:&error];
    XCTAssertNotNil(cap4);
    XCTAssertFalse([cap3 accepts:cap4]);
}

// TEST1401: A pattern's open side asks nothing; a candidate's open output
// promises nothing (mirror-local variant of TEST003's wildcard branch)
//
// Read as a PATTERN, `out=*` is not established, so it fits a cap that gives
// binary. Read as a CANDIDATE, the same URN gives `media:`, which guarantees
// no binary: it does not serve a request that needs it. The two questions
// differ, and one relation cannot answer both (capdag/formal, Query.ofPattern,
// Query.ofRequest).
- (void)test1401_directionWildcardMatches {
    NSError *error = nil;
    // Wildcard inSpec matches any
    CSCapUrn *wildcardIn = [CSCapUrn fromString:@"cap:in=*;test;out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNotNil(wildcardIn);
    CSCapUrn *specificIn = [CSCapUrn fromString:@"cap:in=media:string;test;out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNotNil(specificIn);
    XCTAssertTrue([wildcardIn accepts:specificIn]);

    CSCapUrn *wildcardOut = [CSCapUrn fromString:@"cap:in=media:void;test;out=*" error:&error];
    XCTAssertNotNil(wildcardOut);
    CSCapUrn *specificOut = [CSCapUrn fromString:@"cap:in=media:void;test;out=media:binary" error:&error];
    XCTAssertNotNil(specificOut);
    XCTAssertTrue([wildcardOut accepts:specificOut], @"an open output in a pattern asks nothing of the cap's output");
    XCTAssertFalse([wildcardOut isDispatchable:specificOut], @"a media:-output candidate does not promise binary out");
    XCTAssertFalse([specificOut accepts:wildcardOut], @"a pattern asking for binary out does not fit a cap whose declared output names no tag: it gives a thing with none");
}

#pragma mark - Tag Matching Tests

// TEST017: Test tag matching: exact match, subset match, wildcard match, value mismatch
- (void)test017_tagMatching {
    NSError *error;
    CSCapUrn *cap = [CSCapUrn fromString:testUrn(@"generate;ext=pdf;target=thumbnail") error:&error];
    XCTAssertNotNil(cap);

    // Exact match — both directions accept
    CSCapUrn *request1 = [CSCapUrn fromString:testUrn(@"generate;ext=pdf;target=thumbnail") error:&error];
    XCTAssertTrue([cap accepts:request1]);
    XCTAssertTrue([request1 accepts:cap]);

    // Routing direction: request(generate) accepts cap(op,ext,target) — request only needs op
    CSCapUrn *request2 = [CSCapUrn fromString:testUrn(@"generate") error:&error];
    XCTAssertTrue([request2 accepts:cap]);
    // Reverse: cap(op,ext,target) as pattern rejects request missing ext,target
    XCTAssertFalse([cap accepts:request2]);

    // Routing direction: request(ext=*) accepts cap(ext=pdf) — wildcard matches specific
    CSCapUrn *request3 = [CSCapUrn fromString:testUrn(@"ext=*") error:&error];
    XCTAssertTrue([request3 accepts:cap]);

    // Conflicting value — neither direction accepts
    CSCapUrn *request4 = [CSCapUrn fromString:testUrn(@"extract") error:&error];
    XCTAssertFalse([cap accepts:request4]);
    XCTAssertFalse([request4 accepts:cap]);
}

// TEST019: Missing tag in instance causes rejection — pattern's tags are constraints
- (void)test019_missingTagHandling {
    NSError *error;
    CSCapUrn *cap = [CSCapUrn fromString:testUrn(@"generate") error:&error];
    CSCapUrn *request1 = [CSCapUrn fromString:testUrn(@"ext=pdf") error:&error];

    // cap(op) as pattern: instance(ext) missing op → reject
    XCTAssertFalse([cap accepts:request1]);
    // request(ext) as pattern: instance(cap) missing ext → reject
    XCTAssertFalse([request1 accepts:cap]);

    // Routing: request(op) accepts cap(op,ext) — instance has op → match
    CSCapUrn *cap2 = [CSCapUrn fromString:testUrn(@"generate;ext=pdf") error:&error];
    CSCapUrn *request2 = [CSCapUrn fromString:testUrn(@"generate") error:&error];
    XCTAssertTrue([request2 accepts:cap2]);
    // Reverse: cap(op,ext) as pattern rejects request missing ext
    XCTAssertFalse([cap2 accepts:request2]);
}

// TEST020: Specificity is the sum of per-tag truth-table scores
// across in/out/y. Marker tags (bare segments and `key=*`) score 2
// (must-have-any), exact `key=value` tags score 4, missing/`?` score
// 0, `x?=v` 1, `x!=v` 3, `!` 5.
//
// testUrn() builds "cap:in=media:void;out=media:enc=utf8;record;<tags>"
// so the directional baseline is:
//   in:  media:void              -> {void=*}              -> 2
//   out: media:enc=utf8;record   -> {enc=utf8, record=*} -> 4
// Total directional baseline: 6.
- (void)test020_specificity {
    NSError *error;

    CSCapUrn *cap1 = [CSCapUrn fromString:@"cap:in=*;op;out=*" error:&error];
    XCTAssertNotNil(cap1);
    CSCapUrn *cap2 = [CSCapUrn fromString:testUrn(@"generate") error:&error];
    XCTAssertNotNil(cap2);
    CSCapUrn *cap3 = [CSCapUrn fromString:@"cap:in=*;op;out=*;ext=pdf" error:&error];
    XCTAssertNotNil(cap3);

    // testUrn() prepends in="media:void" (score 2) and
    // out="media:enc=utf8;record" (enc=utf8 exact-value=4 + record marker=2 = 6).
    // Cap-URN spec is 10000*spec_U(out) + 100*spec_U(in) + spec_U(y).

    // cap1: out=media:(0), in=media:(0), y=op marker(2) = 2
    XCTAssertEqual([cap1 specificity], 10000*0 + 100*0 + 2);
    // cap2: out=6, in=2, y=2 (generate marker)
    XCTAssertEqual([cap2 specificity], 10000*6 + 100*2 + 2);
    // cap3: out=0, in=0, y=2+4 (op marker, ext=pdf exact)
    XCTAssertEqual([cap3 specificity], 10000*0 + 100*0 + 6);

    XCTAssertTrue([cap2 isMoreSpecificThan:cap1]);
}

// TEST024: Directional accepts — pattern's tags are constraints, instance must satisfy
- (void)test024_directionalAccepts {
    NSError *error;
    CSCapUrn *cap1 = [CSCapUrn fromString:testUrn(@"generate;ext=pdf") error:&error];
    CSCapUrn *cap2 = [CSCapUrn fromString:testUrn(@"generate;format=*") error:&error];
    CSCapUrn *cap3 = [CSCapUrn fromString:testUrn(@"type=image;extract") error:&error];

    // cap1(op,ext) as pattern: cap2 missing ext → reject
    XCTAssertFalse([cap1 accepts:cap2]);
    // cap2(op,format) as pattern: cap1 missing format → reject
    XCTAssertFalse([cap2 accepts:cap1]);
    // op mismatch: neither direction accepts
    XCTAssertFalse([cap1 accepts:cap3]);
    XCTAssertFalse([cap3 accepts:cap1]);

    // Routing: general request(op) accepts specific cap(op,ext) — instance has op
    CSCapUrn *cap4 = [CSCapUrn fromString:testUrn(@"generate") error:&error];
    XCTAssertTrue([cap4 accepts:cap1]); // cap4 only requires op, cap1 has it
    // Reverse: specific cap(op,ext) rejects general request missing ext
    XCTAssertFalse([cap1 accepts:cap4]);

    // Different direction specs: cap1 has in=media:void (specific), cap5 has in=media: (wildcard)
    CSCapUrn *cap5 = [CSCapUrn fromString:@"cap:in=media:;generate;out=\"media:enc=utf8;record\"" error:&error];
    // cap1 (in=media:void) cannot accept cap5 (in=media:) - specific doesn't accept wildcard
    XCTAssertFalse([cap1 accepts:cap5]);
    // cap5 (in=media:) CAN accept cap1 (in=media:void) - wildcard accepts specific
    XCTAssertTrue([cap5 accepts:cap1]);
}

#pragma mark - Convenience Methods Tests

// TEST039: Test the direction is read with getInSpec/getOutSpec, and getTag reads cap-tags only
- (void)test039_directionSpecsAreNotCapTags {
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:@"cap:in=\"media:string\";test;out=\"media:integer\"" error:&error];
    XCTAssertNotNil(cap, @"%@", error);

    XCTAssertEqualObjects([cap getInSpec], @"media:string");
    XCTAssertEqualObjects([cap getOutSpec], @"media:integer");
    XCTAssertTrue([cap hasMarkerTag:@"test"]);

    // in, out and effect are not cap-tags, whatever their case
    for (NSString *key in @[@"in", @"out", @"effect", @"IN", @"OUT"]) {
        XCTAssertNil([cap getTag:key], @"%@", key);
    }
    XCTAssertEqual(cap.tags.count, 1);
}

// TEST036: Test with_tag preserves value case
- (void)test036_withTagPreservesValue {
    NSError *error;
    CSCapUrn *original = [CSCapUrn fromString:testUrn(@"generate") error:&error];
    CSCapUrn *modified = [original withTag:@"ext" constraint:[CSTagConstraint exact:@"pdf"] error:&error];
    XCTAssertNotNil(modified, @"%@", error);

    // Direction preserved, new tag added in alphabetical order:
    // ext, generate, in, out.
    XCTAssertEqualObjects([modified toString], @"cap:ext=pdf;generate;in=media:void;out=\"media:enc=utf8;record\"");

    // Original should be unchanged: generate, in, out.
    XCTAssertEqualObjects([original toString], @"cap:generate;in=media:void;out=\"media:enc=utf8;record\"");
}

// TEST566: with_tag rejects structural keys
- (void)test566_withTagRejectsStructuralKeys {
    NSError *error;
    CSCapUrn *original = [CSCapUrn fromString:testUrn(@"generate") error:&error];

    for (NSString *key in @[@"in", @"out", @"effect"]) {
        error = nil;
        XCTAssertNil([original withTag:key constraint:[CSTagConstraint exact:@"media:"] error:&error], @"%@", key);
        XCTAssertEqual(error.code, CSCapUrnErrorInvalidTagFormat, @"%@", key);
    }
}

// TEST1408: withInSpec returns a new URN with the in= spec replaced, leaving the original unchanged (mirror-local)
- (void)test1408_withInSpec {
    NSError *error;
    CSCapUrn *original = [CSCapUrn fromString:testUrn(@"generate") error:&error];
    CSCapUrn *modified = [original withInSpec:@"media:string"];

    XCTAssertEqualObjects([modified getInSpec], @"media:string");
    XCTAssertEqualObjects([original getInSpec], @"media:void"); // Original unchanged
}

// TEST1409: withOutSpec returns a new URN with the out= spec replaced, leaving the original unchanged (mirror-local)
- (void)test1409_withOutSpec {
    NSError *error;
    CSCapUrn *original = [CSCapUrn fromString:testUrn(@"generate") error:&error];
    CSCapUrn *modified = [original withOutSpec:@"media:"];

    XCTAssertEqualObjects([modified getOutSpec], @"media:");
    XCTAssertEqualObjects([original getOutSpec], @"media:enc=utf8;record"); // Original unchanged

    CSCapUrn *identity = [CSCapUrn fromString:@"cap:effect=none" error:&error];
    XCTAssertThrowsSpecificNamed([identity withOutSpec:@"media:document;ext=pdf"], NSException, NSInternalInconsistencyException);
}

// TEST559: withoutTag removes a tag and returns a new URN, leaving the original unchanged (mirror-local)
- (void)test559_withoutTag {
    NSError *error;
    CSCapUrn *original = [CSCapUrn fromString:testUrn(@"generate;ext=pdf") error:&error];
    CSCapUrn *modified = [original withoutTag:@"ext"];

    // Tags sort alphabetically: generate, in, out.
    XCTAssertEqualObjects([modified toString], @"cap:generate;in=media:void;out=\"media:enc=utf8;record\"");

    // Original should be unchanged. Tags sort alphabetically:
    // ext, generate, in, out.
    XCTAssertEqualObjects([original toString], @"cap:ext=pdf;generate;in=media:void;out=\"media:enc=utf8;record\"");
}

// TEST1411: withoutTag rejects reserved structural keys (mirror-local)
- (void)test1411_withoutTagRejectsStructuralKeys {
    NSError *error;
    CSCapUrn *original = [CSCapUrn fromString:testUrn(@"generate") error:&error];

    XCTAssertThrowsSpecificNamed([original withoutTag:@"in"], NSException, NSInvalidArgumentException);
    XCTAssertThrowsSpecificNamed([original withoutTag:@"out"], NSException, NSInvalidArgumentException);
    XCTAssertThrowsSpecificNamed([original withoutTag:@"effect"], NSException, NSInvalidArgumentException);
}

// TEST027: Test with_wildcard_tag sets tag to wildcard, including in/out
- (void)test027_wildcardTag {
    NSError *error;
    CSCapUrn *cap = [CSCapUrn fromString:testUrn(@"ext=pdf") error:&error];
    CSCapUrn *wildcarded = [cap withWildcardTag:@"ext"];

    XCTAssertTrue([wildcarded hasMarkerTag:@"ext"]);

    // Test that wildcarded cap can match more requests
    CSCapUrn *request = [CSCapUrn fromString:testUrn(@"ext=jpg") error:&error];
    XCTAssertFalse([cap accepts:request]);
    XCTAssertTrue([wildcarded accepts:request]);
}

// TEST1405: withWildcardTag resolves to withInSpec/withOutSpec for "in"/"out" tags, setting them to the wildcard "media:" (mirror-local variant of TEST027)
- (void)test1405_wildcardTagDirection {
    NSError *error;
    CSCapUrn *cap = [CSCapUrn fromString:testUrn(@"generate") error:&error];

    // withWildcardTag for "in" should use withInSpec - wildcard is "media:" now
    CSCapUrn *wildcardIn = [cap withWildcardTag:@"in"];
    XCTAssertEqualObjects([wildcardIn getInSpec], @"media:");

    // withWildcardTag for "out" should use withOutSpec - wildcard is "media:" now
    CSCapUrn *wildcardOut = [cap withWildcardTag:@"out"];
    XCTAssertEqualObjects([wildcardOut getOutSpec], @"media:");
}

// TEST026: Test merge combines tags from both caps, subset keeps only specified tags
- (void)test026_mergeAndSubset {
    NSError *error;
    CSCapUrn *cap = [CSCapUrn fromString:testUrn(@"generate;ext=pdf;output=binary;target=thumbnail") error:&error];
    CSCapUrn *subset = [cap subset:@[@"type", @"ext"]];

    // Direction is always preserved, only ext from the list
    XCTAssertEqualObjects([subset toString], @"cap:ext=pdf;in=media:void;out=\"media:enc=utf8;record\"");
}

// TEST1404: merge() combines tags from two cap URNs; direction comes from the other cap (mirror-local variant of TEST026's merge branch)
- (void)test1404_merge {
    NSError *error;
    CSCapUrn *cap1 = [CSCapUrn fromString:@"cap:in=media:void;generate;out=\"media:enc=utf8;record\"" error:&error];
    CSCapUrn *cap2 = [CSCapUrn fromString:@"cap:ext=pdf;in=media:string;out=media:;output=binary" error:&error];
    CSCapUrn *merged = [cap1 merge:cap2];

    // Direction comes from cap2 (other takes precedence)
    XCTAssertEqualObjects([merged getInSpec], @"media:string");
    XCTAssertEqualObjects([merged getOutSpec], @"media:");
    // Tags are merged
    XCTAssertTrue([merged hasMarkerTag:@"generate"]);
    XCTAssertEqualObjects([merged exactValue:@"ext"], @"pdf");
    XCTAssertEqualObjects([merged exactValue:@"output"], @"binary");
}

// TEST1403: Equality and hash of CSCapUrn identify identical URNs and distinguish direction/tag differences (mirror-local variant of TEST016)
- (void)test1403_equality {
    NSError *error;
    CSCapUrn *cap1 = [CSCapUrn fromString:testUrn(@"generate") error:&error];
    CSCapUrn *cap2 = [CSCapUrn fromString:testUrn(@"generate") error:&error];
    CSCapUrn *cap3 = [CSCapUrn fromString:testUrn(@"generate;image") error:&error];
    CSCapUrn *cap4 = [CSCapUrn fromString:@"cap:in=media:string;generate;out=\"media:enc=utf8;record\"" error:&error]; // Different in

    XCTAssertEqualObjects(cap1, cap2);
    XCTAssertNotEqualObjects(cap1, cap3);
    XCTAssertNotEqualObjects(cap1, cap4); // Different direction
    XCTAssertEqual([cap1 hash], [cap2 hash]);
}

// Obj-C specific: NSCoding support
- (void)test6527_Coding {
    NSError *error;
    CSCapUrn *original = [CSCapUrn fromString:testUrn(@"generate") error:&error];
    XCTAssertNotNil(original);
    XCTAssertNil(error);

    // Test NSCoding
    NSError *archiveError = nil;
    NSData *data = [NSKeyedArchiver archivedDataWithRootObject:original requiringSecureCoding:YES error:&archiveError];
    XCTAssertNil(archiveError, @"Archive should succeed");
    XCTAssertNotNil(data);

    NSError *unarchiveError = nil;
    CSCapUrn *decoded = [NSKeyedUnarchiver unarchivedObjectOfClass:[CSCapUrn class] fromData:data error:&unarchiveError];
    XCTAssertNil(unarchiveError, @"Unarchive should succeed");
    XCTAssertNotNil(decoded);
    XCTAssertEqualObjects(original, decoded);
    XCTAssertEqualObjects([decoded getInSpec], @"media:void");
    XCTAssertEqualObjects([decoded getOutSpec], @"media:enc=utf8;record");
}

// Obj-C specific: NSCopying support
- (void)test6534_Copying {
    NSError *error;
    CSCapUrn *original = [CSCapUrn fromString:testUrn(@"generate") error:&error];
    CSCapUrn *copy = [original copy];

    XCTAssertEqualObjects(original, copy);
    XCTAssertNotEqual(original, copy); // Different objects
    XCTAssertEqualObjects([copy getInSpec], [original getInSpec]);
    XCTAssertEqualObjects([copy getOutSpec], [original getOutSpec]);
}

#pragma mark - Extended Character Support Tests

// TEST030: Test extended characters (forward slashes, colons) in tag values
- (void)test030_extendedCharacterSupport {
    NSError *error = nil;
    // Test forward slashes and colons in tag components
    CSCapUrn *cap = [CSCapUrn fromString:@"cap:in=media:void;out=\"media:enc=utf8;record\";url=https://example_org/api;path=/some/file" error:&error];
    XCTAssertNotNil(cap);
    XCTAssertNil(error);
    XCTAssertEqualObjects([cap exactValue:@"url"], @"https://example_org/api");
    XCTAssertEqualObjects([cap exactValue:@"path"], @"/some/file");
}

// TEST031: Test wildcard rejected in keys but accepted in values
- (void)test031_wildcardRestrictions {
    NSError *error = nil;
    // Wildcard should be rejected in keys
    CSCapUrn *invalidKey = [CSCapUrn fromString:@"cap:in=media:void;out=\"media:enc=utf8;record\";*=value" error:&error];
    XCTAssertNil(invalidKey);
    XCTAssertNotNil(error);
    XCTAssertEqual(error.code, CSCapUrnErrorInvalidCharacter);

    // Reset error for next test
    error = nil;

    // Wildcard should be accepted in values
    CSCapUrn *validValue = [CSCapUrn fromString:testUrn(@"key=*") error:&error];
    XCTAssertNotNil(validValue);
    XCTAssertNil(error);
    XCTAssertTrue([validValue hasMarkerTag:@"key"]);
}

// TEST7230: a cap-tag may be a set of values, and a value given twice in one set is refused
// as a DuplicateValue.
- (void)test7230_aCapTagSetAndAValueGivenTwice {
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:testUrn(@"format=yaml|json") error:&error];
    XCTAssertNotNil(cap, @"%@", error);
    XCTAssertEqualObjects([cap getTag:@"format"], ([CSTagConstraint oneOf:@[@"json", @"yaml"] orAbsent:NO]));
    XCTAssertTrue([[cap toString] containsString:@"format=json|yaml"], @"%@", [cap toString]);

    error = nil;
    XCTAssertNil([CSCapUrn fromString:testUrn(@"format=json|json") error:&error]);
    XCTAssertNotNil(error);
    XCTAssertEqualObjects(error.domain, CSCapUrnErrorDomain);
    XCTAssertEqual(error.code, CSCapUrnErrorDuplicateValue);
    XCTAssertTrue([error.localizedDescription containsString:@"json"], @"%@", error.localizedDescription);
}

// TEST032: Test duplicate keys are rejected with DuplicateKey error
- (void)test032_duplicateKeyRejection {
    NSError *error = nil;
    // Duplicate keys should be rejected
    CSCapUrn *duplicate = [CSCapUrn fromString:@"cap:in=media:void;key=value1;key=value2;out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNil(duplicate);
    XCTAssertNotNil(error);
    XCTAssertEqual(error.code, CSCapUrnErrorDuplicateKey);
}

// TEST033: Test keys that begin with a digit are rejected, digits after the first letter allowed, numeric values allowed
- (void)test033_numericKeyRestriction {
    NSError *error = nil;

    // A key begins with a letter
    for (NSString *tags in @[@"123=value", @"123key=value"]) {
        error = nil;
        XCTAssertNil([CSCapUrn fromString:testUrn(tags) error:&error], @"%@", tags);
        XCTAssertEqual(error.code, CSCapUrnErrorInvalidCharacter, @"%@", tags);
    }

    // Digits after the first letter are allowed
    error = nil;
    CSCapUrn *mixedKey1 = [CSCapUrn fromString:testUrn(@"key123=value") error:&error];
    XCTAssertNotNil(mixedKey1);
    XCTAssertNil(error);

    error = nil;
    // Pure numeric values should be allowed
    CSCapUrn *numericValue = [CSCapUrn fromString:testUrn(@"key=123") error:&error];
    XCTAssertNotNil(numericValue);
    XCTAssertNil(error);
    XCTAssertEqualObjects([numericValue exactValue:@"key"], @"123");
}

#pragma mark - Quoted Value Tests

// TEST004: Test that unquoted keys and values are normalized to lowercase
- (void)test004_unquotedValuesLowercased {
    NSError *error = nil;
    // Unquoted values are normalized to lowercase
    // Note: in/out values must be quoted since media URNs contain special chars
    CSCapUrn *cap = [CSCapUrn fromString:@"cap:ext=pdf;generate;in=media:void;out=\"media:enc=utf8;record\";target=thumbnail" error:&error];
    XCTAssertNotNil(cap);
    XCTAssertNil(error);

    // Keys are always lowercase
    XCTAssertTrue([cap hasMarkerTag:@"generate"]);
    XCTAssertEqualObjects([cap exactValue:@"ext"], @"pdf");
    XCTAssertEqualObjects([cap exactValue:@"target"], @"thumbnail");

    // Key lookup is case-insensitive: uppercase variants of `ext`
    // resolve to the same keyed tag.
    XCTAssertEqualObjects([cap exactValue:@"EXT"], @"pdf");
    XCTAssertEqualObjects([cap exactValue:@"Ext"], @"pdf");

    // Both URNs parse to same lowercase values
    error = nil;
    CSCapUrn *cap2 = [CSCapUrn fromString:testUrn(@"generate;ext=pdf;target=thumbnail") error:&error];
    XCTAssertEqualObjects([cap toString], [cap2 toString]);
    XCTAssertEqualObjects(cap, cap2);
}

// TEST005: Test that quoted values preserve case while unquoted are lowercased
- (void)test005_quotedValuesPreserveCase {
    NSError *error = nil;
    // Quoted values preserve their case
    CSCapUrn *cap = [CSCapUrn fromString:@"cap:in=media:void;key=\"Value With Spaces\";out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNotNil(cap);
    XCTAssertNil(error);
    XCTAssertEqualObjects([cap exactValue:@"key"], @"Value With Spaces");

    // Key is still lowercase
    error = nil;
    CSCapUrn *cap2 = [CSCapUrn fromString:@"cap:in=media:void;KEY=\"Value With Spaces\";out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNotNil(cap2);
    XCTAssertNil(error);
    XCTAssertEqualObjects([cap2 exactValue:@"key"], @"Value With Spaces");

    // Unquoted vs quoted case difference
    error = nil;
    CSCapUrn *unquoted = [CSCapUrn fromString:testUrn(@"key=UPPERCASE") error:&error];
    XCTAssertNotNil(unquoted);
    error = nil;
    CSCapUrn *quoted = [CSCapUrn fromString:@"cap:in=media:void;key=\"UPPERCASE\";out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNotNil(quoted);

    XCTAssertEqualObjects([unquoted exactValue:@"key"], @"uppercase"); // lowercase
    XCTAssertEqualObjects([quoted exactValue:@"key"], @"UPPERCASE"); // preserved
    XCTAssertNotEqualObjects(unquoted, quoted); // NOT equal
}

// TEST006: Test that quoted values can contain special characters (semicolons, equals, spaces)
- (void)test006_quotedValueSpecialChars {
    NSError *error = nil;
    // Semicolons in quoted values
    CSCapUrn *cap = [CSCapUrn fromString:@"cap:in=media:void;key=\"value;with;semicolons\";out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNotNil(cap);
    XCTAssertNil(error);
    XCTAssertEqualObjects([cap exactValue:@"key"], @"value;with;semicolons");

    // Equals in quoted values
    error = nil;
    CSCapUrn *cap2 = [CSCapUrn fromString:@"cap:in=media:void;key=\"value=with=equals\";out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNotNil(cap2);
    XCTAssertNil(error);
    XCTAssertEqualObjects([cap2 exactValue:@"key"], @"value=with=equals");

    // Spaces in quoted values
    error = nil;
    CSCapUrn *cap3 = [CSCapUrn fromString:@"cap:in=media:void;key=\"hello world\";out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNotNil(cap3);
    XCTAssertNil(error);
    XCTAssertEqualObjects([cap3 exactValue:@"key"], @"hello world");
}

// TEST007: Test that escape sequences in quoted values (\" and \\) are parsed correctly
- (void)test007_quotedValueEscapeSequences {
    NSError *error = nil;
    // Escaped quotes
    CSCapUrn *cap = [CSCapUrn fromString:@"cap:in=media:void;key=\"value\\\"quoted\\\"\";out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNotNil(cap);
    XCTAssertNil(error);
    XCTAssertEqualObjects([cap exactValue:@"key"], @"value\"quoted\"");

    // Escaped backslashes
    error = nil;
    CSCapUrn *cap2 = [CSCapUrn fromString:@"cap:in=media:void;key=\"path\\\\file\";out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNotNil(cap2);
    XCTAssertNil(error);
    XCTAssertEqualObjects([cap2 exactValue:@"key"], @"path\\file");
}

// TEST008: Test that mixed quoted and unquoted values in same URN parse correctly
- (void)test008_mixedQuotedUnquoted {
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:@"cap:a=\"Quoted\";b=simple;in=media:void;out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNotNil(cap);
    XCTAssertNil(error);
    XCTAssertEqualObjects([cap exactValue:@"a"], @"Quoted");
    XCTAssertEqualObjects([cap exactValue:@"b"], @"simple");
}

// TEST009: Test that unterminated quote produces UnterminatedQuote error
- (void)test009_unterminatedQuoteError {
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:@"cap:in=media:void;out=\"media:enc=utf8;record\";key=\"unterminated" error:&error];
    XCTAssertNil(cap);
    XCTAssertNotNil(error);
    XCTAssertEqual(error.code, CSCapUrnErrorUnterminatedQuote);
}

// TEST010: Test that invalid escape sequences (like \n, \x) produce InvalidEscapeSequence error
- (void)test010_invalidEscapeSequenceError {
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:@"cap:in=media:void;key=\"bad\\n\";out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNil(cap);
    XCTAssertNotNil(error);
    XCTAssertEqual(error.code, CSCapUrnErrorInvalidEscapeSequence);
}

// TEST012: Test that simple cap URN round-trips (parse -> serialize -> parse equals original)
- (void)test012_roundTripSimple {
    NSError *error = nil;
    NSString *original = testUrn(@"generate;ext=pdf");
    CSCapUrn *cap = [CSCapUrn fromString:original error:&error];
    XCTAssertNotNil(cap);
    NSString *serialized = [cap toString];
    CSCapUrn *reparsed = [CSCapUrn fromString:serialized error:&error];
    XCTAssertNotNil(reparsed);
    XCTAssertEqualObjects(cap, reparsed);
}

// TEST013: Test that quoted values round-trip preserving case and spaces
- (void)test013_roundTripQuoted {
    NSError *error = nil;
    NSString *original = @"cap:in=media:void;key=\"Value With Spaces\";out=\"media:enc=utf8;record\"";
    CSCapUrn *cap = [CSCapUrn fromString:original error:&error];
    XCTAssertNotNil(cap);
    NSString *serialized = [cap toString];
    CSCapUrn *reparsed = [CSCapUrn fromString:serialized error:&error];
    XCTAssertNotNil(reparsed);
    XCTAssertEqualObjects(cap, reparsed);
    XCTAssertEqualObjects([reparsed exactValue:@"key"], @"Value With Spaces");
}

// TEST035: Test has_tag is case-sensitive for values, case-insensitive for keys, works for in/out
- (void)test035_hasTagCaseSensitive {
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:@"cap:in=media:void;key=\"Value\";out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNotNil(cap);

    // Exact case match works
    XCTAssertTrue([cap hasTag:@"key" withValue:@"Value"]);

    // Different case does not match
    XCTAssertFalse([cap hasTag:@"key" withValue:@"value"]);
    XCTAssertFalse([cap hasTag:@"key" withValue:@"VALUE"]);

    // Key lookup is case-insensitive
    XCTAssertTrue([cap hasTag:@"KEY" withValue:@"Value"]);
    XCTAssertTrue([cap hasTag:@"Key" withValue:@"Value"]);

    // The direction is no cap-tag: it is read with getInSpec/getOutSpec
    XCTAssertFalse([cap hasTag:@"in" withValue:@"media:void"]);
    XCTAssertFalse([cap hasTag:@"out" withValue:@"media:enc=utf8;record"]);
    XCTAssertEqualObjects([cap getInSpec], @"media:void");
    XCTAssertEqualObjects([cap getOutSpec], @"media:enc=utf8;record");
}

// TEST038: Test semantic equivalence of unquoted and quoted simple lowercase values
- (void)test038_semanticEquivalence {
    NSError *error = nil;
    // Unquoted and quoted simple lowercase values are equivalent
    CSCapUrn *unquoted = [CSCapUrn fromString:testUrn(@"key=simple") error:&error];
    XCTAssertNotNil(unquoted);
    CSCapUrn *quoted = [CSCapUrn fromString:@"cap:in=media:void;key=\"simple\";out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNotNil(quoted);
    XCTAssertEqualObjects(unquoted, quoted);

    // Both serialize the same way (unquoted)
    XCTAssertEqualObjects([unquoted toString], @"cap:in=media:void;key=simple;out=\"media:enc=utf8;record\"");
    XCTAssertEqualObjects([quoted toString], @"cap:in=media:void;key=simple;out=\"media:enc=utf8;record\"");
}

#pragma mark - Matching Semantics Specification Tests

// ============================================================================
// These tests verify the matching semantics with required direction
// All implementations (Rust, Go, JS, ObjC) must pass these identically
// ============================================================================

// TEST040: Matching semantics - exact match succeeds
- (void)test040_matchingSemantics_exactMatch {
    // Test 1: Exact match
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:testUrn(@"generate;ext=pdf") error:&error];
    XCTAssertNotNil(cap);

    CSCapUrn *request = [CSCapUrn fromString:testUrn(@"generate;ext=pdf") error:&error];
    XCTAssertNotNil(request);

    XCTAssertTrue([cap accepts:request], @"Test 1: Exact match should succeed");
}

// TEST041: Matching semantics - cap missing tag matches (implicit wildcard)
- (void)test041_matchingSemantics_capMissingTag {
    // Test 2: Cap missing tag (implicit wildcard)
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:testUrn(@"generate") error:&error];
    XCTAssertNotNil(cap);

    CSCapUrn *request = [CSCapUrn fromString:testUrn(@"generate;ext=pdf") error:&error];
    XCTAssertNotNil(request);

    XCTAssertTrue([cap accepts:request], @"Test 2: Cap missing tag should match (implicit wildcard)");
}

// TEST042: Pattern rejects instance missing required tags
- (void)test042_matchingSemantics_capHasExtraTag {
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:testUrn(@"generate;ext=pdf;version=2") error:&error];
    CSCapUrn *request = [CSCapUrn fromString:testUrn(@"generate;ext=pdf") error:&error];
    // cap(op,ext,version) as pattern rejects request missing version
    XCTAssertFalse([cap accepts:request], @"Pattern rejects instance missing required tag");
    // Routing: request(op,ext) accepts cap(op,ext,version) — instance has all request needs
    XCTAssertTrue([request accepts:cap], @"Request pattern satisfied by more-specific cap");
}

// TEST043: Matching semantics - a request's wildcard is not a promise of a value
//
// "some ext" is not a pdf, so a pdf pattern does not accept it; "some ext"
// accepts a pdf (tagged-urn formal, `tagMatch_iff_allows`).
- (void)test043_matchingSemantics_requestHasWildcard {
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:testUrn(@"generate;ext=pdf") error:&error];
    XCTAssertNotNil(cap);

    CSCapUrn *request = [CSCapUrn fromString:testUrn(@"generate;ext=*") error:&error];
    XCTAssertNotNil(request);

    XCTAssertFalse([cap accepts:request], @"a pdf pattern does not accept \"some ext\"");
    XCTAssertTrue([request accepts:cap], @"\"some ext\" accepts a pdf");
}

// TEST044: Matching semantics - cap wildcard matches specific request value
- (void)test044_matchingSemantics_capHasWildcard {
    // Test 5: Cap has wildcard
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:testUrn(@"generate;ext=*") error:&error];
    XCTAssertNotNil(cap);

    CSCapUrn *request = [CSCapUrn fromString:testUrn(@"generate;ext=pdf") error:&error];
    XCTAssertNotNil(request);

    XCTAssertTrue([cap accepts:request], @"Test 5: Cap wildcard should match");
}

// TEST045: Matching semantics - value mismatch does not match
- (void)test045_matchingSemantics_valueMismatch {
    // Test 6: Value mismatch
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:testUrn(@"generate;ext=pdf") error:&error];
    XCTAssertNotNil(cap);

    CSCapUrn *request = [CSCapUrn fromString:testUrn(@"generate;ext=docx") error:&error];
    XCTAssertNotNil(request);

    XCTAssertFalse([cap accepts:request], @"Test 6: Value mismatch should not match");
}

// TEST046: Matching semantics - fallback pattern (cap missing tag = implicit wildcard)
- (void)test046_matchingSemantics_fallbackPattern {
    // Test 7: Fallback pattern (cap missing tag = implicit wildcard)
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:testUrn(@"generate-thumbnail") error:&error];
    XCTAssertNotNil(cap);

    CSCapUrn *request = [CSCapUrn fromString:testUrn(@"generate-thumbnail;ext=wav") error:&error];
    XCTAssertNotNil(request);

    XCTAssertTrue([cap accepts:request], @"Test 7: Fallback pattern should match");
}

// TEST048: A pattern that leaves a side open asks nothing of it
//
// `cap:generate` as a pattern says nothing of what a cap takes or gives: both
// are unknown, not the type "anything", so it fits a cap whatever its sides.
// Read as a type, its open output would be covered only by a cap that gives
// `media:` — which is how a pattern search came to find nothing (capdag/formal,
// Query.ofPattern and Legacy.skipping_top_output_is_fits).
- (void)test048_matchingSemantics_wildcardDirectionMatchesAnything {
    NSError *error = nil;
    CSCapUrn *wildcardCap = [CSCapUrn fromString:@"cap:generate" error:&error];
    XCTAssertNotNil(wildcardCap);

    CSCapUrn *request = [CSCapUrn fromString:testUrn(@"generate;ext=pdf") error:&error];
    XCTAssertNotNil(request);

    XCTAssertTrue([wildcardCap accepts:request], @"a pattern with open sides fits a cap whatever it takes and gives");
    // As descriptions the two are not the same cap, and a cap that gives
    // `media:` does not SERVE a request that needs a particular output.
    XCTAssertFalse([wildcardCap isEquivalent:request]);
    XCTAssertFalse([wildcardCap isDispatchable:request], @"media: out guarantees no particular output");

    CSCapUrn *anyOutputRequest = [CSCapUrn fromString:@"cap:in=\"media:void\";generate;ext=pdf" error:&error];
    XCTAssertNotNil(anyOutputRequest);
    XCTAssertTrue([wildcardCap accepts:anyOutputRequest]);
}

// TEST049: Non-overlapping tags — neither direction accepts
- (void)test049_matchingSemantics_crossDimensionIndependence {
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:testUrn(@"generate") error:&error];
    CSCapUrn *request = [CSCapUrn fromString:testUrn(@"ext=pdf") error:&error];
    // cap(op) rejects request missing op; request(ext) rejects cap missing ext
    XCTAssertFalse([cap accepts:request], @"Pattern rejects instance missing required tag");
    XCTAssertFalse([request accepts:cap], @"Reverse also rejects — non-overlapping tags");
}

// TEST050: Matching semantics - direction mismatch prevents matching
- (void)test050_matchingSemantics_directionMismatch {
    // Test 10: Direction mismatch prevents match even with matching tags
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:@"cap:in=media:string;generate;out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNotNil(cap);

    CSCapUrn *request = [CSCapUrn fromString:@"cap:in=media:;generate;out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNotNil(request);

    XCTAssertFalse([cap accepts:request], @"Test 10: Direction mismatch should prevent match");
}

// TEST890: Semantic direction matching - generic candidate matches specific request
- (void)test890_directionSemanticMatching {
    NSError *error = nil;

    // A cap accepting media: (generic) should match a request with media:document;ext=pdf (specific)
    CSCapUrn *genericCap = [CSCapUrn fromString:@"cap:in=\"media:\";generate-thumbnail;out=\"media:ext=png;image;thumbnail\"" error:&error];
    XCTAssertNotNil(genericCap, @"Failed to parse generic cap: %@", error);
    CSCapUrn *pdfRequest = [CSCapUrn fromString:@"cap:in=\"media:document;ext=pdf\";generate-thumbnail;out=\"media:ext=png;image;thumbnail\"" error:&error];
    XCTAssertNotNil(pdfRequest, @"Failed to parse pdf request: %@", error);
    XCTAssertTrue([genericCap accepts:pdfRequest],
        @"Generic candidate must match specific pdf request");

    // Generic cap also matches epub (any subtype)
    CSCapUrn *epubRequest = [CSCapUrn fromString:@"cap:in=\"media:document;ext=epub\";generate-thumbnail;out=\"media:ext=png;image;thumbnail\"" error:&error];
    XCTAssertNotNil(epubRequest, @"Failed to parse epub request: %@", error);
    XCTAssertTrue([genericCap accepts:epubRequest],
        @"Generic candidate must match epub request");

    // Reverse: specific cap does NOT match generic request
    CSCapUrn *pdfCap = [CSCapUrn fromString:@"cap:in=\"media:document;ext=pdf\";generate-thumbnail;out=\"media:ext=png;image;thumbnail\"" error:&error];
    XCTAssertNotNil(pdfCap, @"Failed to parse pdf cap: %@", error);
    CSCapUrn *genericRequest = [CSCapUrn fromString:@"cap:in=\"media:\";generate-thumbnail;out=\"media:ext=png;image;thumbnail\"" error:&error];
    XCTAssertNotNil(genericRequest, @"Failed to parse generic request: %@", error);
    XCTAssertFalse([pdfCap accepts:genericRequest],
        @"Specific pdf cap must NOT match generic request");

    // Incompatible types: pdf cap does NOT match epub request
    XCTAssertFalse([pdfCap accepts:epubRequest],
        @"PDF-specific cap must NOT match epub request (epub lacks pdf marker)");

    // Output direction: a pattern asking for an image fits a cap that gives
    // png thumbnails, since everything it gives is an image
    CSCapUrn *specificOutCap = [CSCapUrn fromString:@"cap:in=\"media:\";generate-thumbnail;out=\"media:ext=png;image;thumbnail\"" error:&error];
    XCTAssertNotNil(specificOutCap);
    CSCapUrn *genericOutRequest = [CSCapUrn fromString:@"cap:in=\"media:\";generate-thumbnail;out=\"media:image\"" error:&error];
    XCTAssertNotNil(genericOutRequest);
    XCTAssertTrue([genericOutRequest accepts:specificOutCap],
        @"a pattern asking for an image fits a cap producing image;png;thumbnail");

    // Reverse output: a pattern asking for png thumbnails does not fit a cap
    // whose declared output is an image of no file type
    CSCapUrn *genericOutCap = [CSCapUrn fromString:@"cap:in=\"media:\";generate-thumbnail;out=\"media:image\"" error:&error];
    XCTAssertNotNil(genericOutCap);
    CSCapUrn *specificOutRequest = [CSCapUrn fromString:@"cap:in=\"media:\";generate-thumbnail;out=\"media:ext=png;image;thumbnail\"" error:&error];
    XCTAssertNotNil(specificOutRequest);
    XCTAssertFalse([specificOutRequest accepts:genericOutCap],
        @"a pattern requiring image;png;thumbnail does not fit a cap producing an image of no file type");
}

// TEST891: Semantic direction specificity - more media URN tags = higher specificity (mirror-local variant of TEST052)
- (void)test891_directionSemanticSpecificity {
    NSError *error = nil;

    CSCapUrn *genericCap = [CSCapUrn fromString:@"cap:in=\"media:\";generate-thumbnail;out=\"media:ext=png;image;thumbnail\"" error:&error];
    XCTAssertNotNil(genericCap, @"Failed to parse generic cap: %@", error);
    CSCapUrn *specificCap = [CSCapUrn fromString:@"cap:in=\"media:document;ext=pdf\";generate-thumbnail;out=\"media:ext=png;image;thumbnail\"" error:&error];
    XCTAssertNotNil(specificCap, @"Failed to parse specific cap: %@", error);

    // Cap-URN spec: 10000*spec_U(out) + 100*spec_U(in) + spec_U(y).
    // generic:
    //   out = media:ext=png;image;thumbnail -> 4 (ext=png exact-value) + 2 + 2 = 8
    //   in  = media:                    -> 0
    //   y   = generate-thumbnail marker -> 2
    //   spec_C = 10000*8 + 100*0 + 2 = 80002
    XCTAssertEqual([genericCap specificity], 10000 * 8 + 100 * 0 + 2);
    // specific:
    //   out = media:ext=png;image;thumbnail -> 8
    //   in  = media:document;ext=pdf             -> 6 (ext=pdf is an exact-value tag: 4; document is a marker: 2)
    //   y   = generate-thumbnail marker -> 2
    //   spec_C = 10000*8 + 100*6 + 2 = 80602
    XCTAssertEqual([specificCap specificity], 10000 * 8 + 100 * 6 + 2);

    XCTAssertGreaterThan([specificCap specificity], [genericCap specificity],
        @"pdf cap must be more specific than generic cap");
}

// TEST_WILDCARD_001: cap: (empty) is illegal
- (void)test639_Wildcard001EmptyCapIsIllegal {
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:@"cap:" error:&error];
    XCTAssertNil(cap);
    XCTAssertEqual(error.code, CSCapUrnErrorIllegalDeclaration);
}

// TEST_WILDCARD_002: cap:in collapses to the same illegal bare top form
- (void)test640_Wildcard002InOnlyIsIllegal {
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:@"cap:in" error:&error];
    XCTAssertNil(cap);
    XCTAssertEqual(error.code, CSCapUrnErrorIllegalDeclaration);
}

// TEST_WILDCARD_003: cap:out collapses to the same illegal bare top form
- (void)test641_Wildcard003OutOnlyIsIllegal {
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:@"cap:out" error:&error];
    XCTAssertNil(cap);
    XCTAssertEqual(error.code, CSCapUrnErrorIllegalDeclaration);
}

// TEST_WILDCARD_004: cap:in;out collapses to the same illegal bare top form
- (void)test6541_Wildcard004InOutNoValuesAreIllegal {
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:@"cap:in;out" error:&error];
    XCTAssertNil(cap);
    XCTAssertEqual(error.code, CSCapUrnErrorIllegalDeclaration);
}

// TEST_WILDCARD_005: cap:in=*;out=* is illegal
- (void)test0643_Wildcard005ExplicitAsteriskIsIllegal {
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:@"cap:in=*;out=*" error:&error];
    XCTAssertNil(cap);
    XCTAssertEqual(error.code, CSCapUrnErrorIllegalDeclaration);
}

// TEST_WILDCARD_006: cap:in=media:;out=* is illegal
- (void)test0644_Wildcard006SpecificInWildcardOutIsIllegal {
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:@"cap:in=media:;out=*" error:&error];
    XCTAssertNil(cap);
    XCTAssertEqual(error.code, CSCapUrnErrorIllegalDeclaration);
}

// TEST_WILDCARD_007: cap:in=*;out=media:text has wildcard in, specific out
- (void)test0645_Wildcard007WildcardInSpecificOut {
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:@"cap:in=*;out=media:text" error:&error];
    XCTAssertNotNil(cap);
    XCTAssertEqualObjects([cap getInSpec], @"media:");
    XCTAssertEqualObjects([cap getOutSpec], @"media:text");
}

// TEST_WILDCARD_008: cap:in=foo fails (invalid media URN)
- (void)test0646_Wildcard008InvalidInSpecFails {
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:@"cap:in=foo;out=media:" error:&error];
    XCTAssertNil(cap, @"Invalid in spec should fail");
    XCTAssertNotNil(error);
    XCTAssertEqual(error.code, CSCapUrnErrorInvalidInSpec);
}

// TEST_WILDCARD_009: cap:in=media:;out=bar fails (invalid media URN)
- (void)test0647_Wildcard009InvalidOutSpecFails {
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:@"cap:in=media:;out=bar" error:&error];
    XCTAssertNil(cap, @"Invalid out spec should fail");
    XCTAssertNotNil(error);
    XCTAssertEqual(error.code, CSCapUrnErrorInvalidOutSpec);
}

// TEST648: An open pattern fits specific caps; fitting is not serving
//
// `cap:raw` as a pattern leaves both sides open, so it fits a cap that gives
// text and one that takes text. Whether `cap:raw`, as a CANDIDATE, serves a
// request that needs text out is a different question with a different
// answer: a `media:` output guarantees nothing.
- (void)test648_Wildcard010WildcardAcceptsSpecific {
    NSError *error = nil;
    CSCapUrn *wildcard = [CSCapUrn fromString:@"cap:raw" error:&error];
    CSCapUrn *specificOut = [CSCapUrn fromString:@"cap:out=media:text;raw" error:&error];
    CSCapUrn *specificIn = [CSCapUrn fromString:@"cap:in=media:text;raw" error:&error];

    XCTAssertTrue([wildcard accepts:specificOut], @"an open pattern fits a cap that gives text");
    XCTAssertTrue([specificOut conformsTo:wildcard], @"the same, asked from the cap's side");
    XCTAssertFalse([wildcard isDispatchable:specificOut], @"a media:-output candidate does not serve a request that needs text");
    XCTAssertFalse([specificOut accepts:wildcard], @"a pattern asking for text out does not fit a cap whose declared output names no tag: it gives a thing with none");
    XCTAssertTrue([wildcard accepts:specificIn], @"an open pattern fits a cap that takes text");
    XCTAssertTrue([specificIn conformsTo:wildcard]);
}

// TEST_WILDCARD_011: Specificity - wildcard has 0, specific has tag count
- (void)test649_Wildcard011SpecificityScoring {
    NSError *error = nil;
    CSCapUrn *wildcard = [CSCapUrn fromString:@"cap:raw" error:&error];
    CSCapUrn *specific = [CSCapUrn fromString:@"cap:out=media:text;raw" error:&error];
    
    XCTAssertEqual([wildcard specificity], 2, @"Marker-only wildcard cap should have y-axis specificity only");
    XCTAssertGreaterThan([specific specificity], 0, @"Specific cap should have non-zero specificity");
}

// TEST_WILDCARD_012: cap:in=media:;out=media:;test preserves other tags
- (void)test0650_Wildcard012PreserveOtherTags {
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:@"cap:in=media:;out=media:;test" error:&error];
    XCTAssertNotNil(cap);
    XCTAssertEqualObjects([cap getInSpec], @"media:");
    XCTAssertEqualObjects([cap getOutSpec], @"media:");
    XCTAssertTrue([cap hasMarkerTag:@"test"]);
}

#pragma mark - Dispatch Predicate Tests

// TEST823: is_dispatchable — exact match candidate dispatches request
- (void)test823_isDispatchable_exactMatch {
    NSError *error;
    CSCapUrn *candidate = [CSCapUrn fromString:@"cap:in=\"media:document;ext=pdf\";extract;out=\"media:enc=utf8;record\"" error:&error];
    CSCapUrn *request = [CSCapUrn fromString:@"cap:in=\"media:document;ext=pdf\";extract;out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNotNil(candidate);
    XCTAssertNotNil(request);
    XCTAssertTrue([candidate isDispatchable:request], @"Exact match should dispatch");
}

// TEST824: is_dispatchable — candidate with broader input handles specific request (contravariance)
- (void)test824_isDispatchable_broaderInputHandlesSpecific {
    NSError *error;
    CSCapUrn *candidate = [CSCapUrn fromString:@"cap:in=\"media:\";analyze;out=\"media:enc=utf8;record\"" error:&error];
    CSCapUrn *request = [CSCapUrn fromString:@"cap:in=\"media:document;ext=pdf\";analyze;out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNotNil(candidate);
    XCTAssertNotNil(request);
    XCTAssertTrue([candidate isDispatchable:request], @"Candidate accepting any input should dispatch request with specific pdf input");
}

// TEST825: a call always says what it sends: one that sends media: sends
// anything, and only a candidate that takes anything serves it
//
// A call that did not say what it sent was routed to a candidate that might not
// take it (capdag/formal, Legacy.wildcard_input_is_not_serves). An unknown input
// is a search's (CSCapQuery producing:), never a call's.
- (void)test825_isDispatchable_unconstrainedInput {
    NSError *error;
    CSCapUrn *pdfOnly = [CSCapUrn fromString:@"cap:in=\"media:document;ext=pdf\";analyze;out=\"media:enc=utf8;record\"" error:&error];
    CSCapUrn *acceptsAnything = [CSCapUrn fromString:@"cap:in=\"media:\";analyze;out=\"media:enc=utf8;record\"" error:&error];
    CSCapUrn *request = [CSCapUrn fromString:@"cap:in=\"media:\";analyze;out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNotNil(pdfOnly);
    XCTAssertNotNil(acceptsAnything);
    XCTAssertNotNil(request);
    XCTAssertFalse([pdfOnly isDispatchable:request], @"the call sends anything: a PDF-only candidate does not take it");
    XCTAssertTrue([acceptsAnything isDispatchable:request]);
    // A request that DOES say what it sends is held to it.
    CSCapUrn *pngRequest = [CSCapUrn fromString:@"cap:in=\"media:ext=png\";analyze;out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNotNil(pngRequest);
    XCTAssertFalse([pdfOnly isDispatchable:pngRequest]);
    XCTAssertTrue([acceptsAnything isDispatchable:pngRequest]);
    XCTAssertFalse([pdfOnly isEquivalent:request], @"serving a request is not being it");
}

// TEST826: is_dispatchable — candidate output must satisfy request output (covariance)
- (void)test826_isDispatchable_candidateOutputSatisfiesRequest {
    NSError *error;
    CSCapUrn *candidate = [CSCapUrn fromString:@"cap:in=\"media:document;ext=pdf\";extract;out=\"media:enc=utf8;record\"" error:&error];
    CSCapUrn *request = [CSCapUrn fromString:@"cap:in=\"media:document;ext=pdf\";extract;out=\"media:enc=utf8\"" error:&error];
    XCTAssertNotNil(candidate);
    XCTAssertNotNil(request);
    XCTAssertTrue([candidate isDispatchable:request], @"Candidate output enc=utf8;record should satisfy request needing enc=utf8");
}

// TEST827: is_dispatchable — candidate with generic output cannot satisfy specific request
- (void)test827_isDispatchable_genericOutputCannotSatisfySpecific {
    NSError *error;
    CSCapUrn *candidate = [CSCapUrn fromString:@"cap:in=\"media:document;ext=pdf\";extract;out=\"media:\"" error:&error];
    CSCapUrn *request = [CSCapUrn fromString:@"cap:in=\"media:document;ext=pdf\";extract;out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNotNil(candidate);
    XCTAssertNotNil(request);
    XCTAssertFalse([candidate isDispatchable:request], @"Candidate with generic output cannot guarantee specific output");
}

// TEST828: is_dispatchable — wildcard * tag in request, candidate missing tag → reject
- (void)test828_isDispatchable_wildcardRequestCandidateMissingTag {
    NSError *error;
    CSCapUrn *candidate = [CSCapUrn fromString:@"cap:in=\"media:\";infer;out=\"media:enc=utf8\"" error:&error];
    CSCapUrn *request = [CSCapUrn fromString:@"cap:in=\"media:\";candle=*;infer;out=\"media:enc=utf8\"" error:&error];
    XCTAssertNotNil(candidate);
    XCTAssertNotNil(request);
    XCTAssertFalse([candidate isDispatchable:request], @"Candidate missing candle tag should NOT dispatch request requiring candle=*");
}

// TEST829: is_dispatchable — wildcard * tag in request, candidate has tag → accept
- (void)test829_isDispatchable_wildcardRequestCandidateHasTag {
    NSError *error;
    CSCapUrn *candidate = [CSCapUrn fromString:@"cap:candle=v2;in=\"media:\";infer;out=\"media:enc=utf8\"" error:&error];
    CSCapUrn *request = [CSCapUrn fromString:@"cap:in=\"media:\";candle=*;infer;out=\"media:enc=utf8\"" error:&error];
    XCTAssertNotNil(candidate);
    XCTAssertNotNil(request);
    XCTAssertTrue([candidate isDispatchable:request], @"Candidate with candle=v2 should dispatch request requiring candle=*");
}

// TEST830: is_dispatchable — candidate extra tags are refinement, always OK
- (void)test830_isDispatchable_candidateExtraTags {
    NSError *error;
    CSCapUrn *candidate = [CSCapUrn fromString:@"cap:backend=mlx;in=\"media:document;ext=pdf\";extract;out=\"media:enc=utf8\"" error:&error];
    CSCapUrn *request = [CSCapUrn fromString:@"cap:in=\"media:document;ext=pdf\";extract;out=\"media:enc=utf8\"" error:&error];
    XCTAssertNotNil(candidate);
    XCTAssertNotNil(request);
    XCTAssertTrue([candidate isDispatchable:request], @"Candidate with extra backend tag should still dispatch");
}

// TEST831: is_dispatchable — cross-backend mismatch prevented
- (void)test831_isDispatchable_crossBackendMismatch {
    NSError *error;
    CSCapUrn *ggufCandidate = [CSCapUrn fromString:@"cap:gguf=*;in=\"media:enc=utf8;model-spec;gguf\";infer;out=\"media:enc=utf8\"" error:&error];
    CSCapUrn *candleRequest = [CSCapUrn fromString:@"cap:candle=*;in=\"media:enc=utf8;model-spec;candle\";infer;out=\"media:enc=utf8\"" error:&error];
    XCTAssertNotNil(ggufCandidate);
    XCTAssertNotNil(candleRequest);
    XCTAssertFalse([ggufCandidate isDispatchable:candleRequest], @"GGUF candidate must not dispatch candle request");
}

// TEST832: is_dispatchable is NOT symmetric
- (void)test832_isDispatchable_asymmetric {
    NSError *error;
    CSCapUrn *broad = [CSCapUrn fromString:@"cap:in=\"media:\";process;out=\"media:enc=utf8;record\"" error:&error];
    CSCapUrn *narrow = [CSCapUrn fromString:@"cap:in=\"media:document;ext=pdf\";process;out=\"media:enc=utf8\"" error:&error];
    XCTAssertNotNil(broad);
    XCTAssertNotNil(narrow);
    XCTAssertTrue([broad isDispatchable:narrow], @"Broad candidate should dispatch narrow request");
    XCTAssertFalse([narrow isDispatchable:broad], @"Narrow candidate should NOT dispatch broad request");
}

// TEST833: is_comparable — both directions checked
- (void)test833_isComparable_symmetric {
    NSError *error;
    CSCapUrn *a = [CSCapUrn fromString:@"cap:in=\"media:document;ext=pdf\";extract;out=\"media:enc=utf8\"" error:&error];
    CSCapUrn *b = [CSCapUrn fromString:@"cap:in=\"media:document;ext=pdf\";extract;out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNotNil(a);
    XCTAssertNotNil(b);
    XCTAssertTrue([a isComparable:b]);
    XCTAssertTrue([b isComparable:a]);
}

// TEST834: is_comparable — unrelated caps are NOT comparable
- (void)test834_isComparable_unrelated {
    NSError *error;
    CSCapUrn *a = [CSCapUrn fromString:@"cap:in=\"media:document;ext=pdf\";extract;out=\"media:enc=utf8\"" error:&error];
    CSCapUrn *b = [CSCapUrn fromString:@"cap:in=\"media:audio\";transcribe;out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNotNil(a);
    XCTAssertNotNil(b);
    XCTAssertFalse([a isComparable:b]);
    XCTAssertFalse([b isComparable:a]);
}

// TEST835: is_equivalent — identical caps
- (void)test835_isEquivalent_identical {
    NSError *error;
    CSCapUrn *a = [CSCapUrn fromString:@"cap:in=\"media:document;ext=pdf\";extract;out=\"media:enc=utf8\"" error:&error];
    CSCapUrn *b = [CSCapUrn fromString:@"cap:in=\"media:document;ext=pdf\";extract;out=\"media:enc=utf8\"" error:&error];
    XCTAssertNotNil(a);
    XCTAssertNotNil(b);
    XCTAssertTrue([a isEquivalent:b]);
}

// TEST836: is_equivalent — non-equivalent comparable caps
- (void)test836_isEquivalent_nonEquivalent {
    NSError *error;
    CSCapUrn *a = [CSCapUrn fromString:@"cap:in=\"media:document;ext=pdf\";extract;out=\"media:enc=utf8\"" error:&error];
    CSCapUrn *b = [CSCapUrn fromString:@"cap:in=\"media:document;ext=pdf\";extract;out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNotNil(a);
    XCTAssertNotNil(b);
    XCTAssertTrue([a isComparable:b], @"Should be comparable");
    XCTAssertFalse([a isEquivalent:b], @"Should NOT be equivalent — different specificity");
}

// TEST837: is_dispatchable — op tag mismatch rejects
- (void)test837_isDispatchable_opTagMismatch {
    NSError *error;
    CSCapUrn *candidate = [CSCapUrn fromString:@"cap:in=\"media:document;ext=pdf\";extract;out=\"media:enc=utf8\"" error:&error];
    CSCapUrn *request = [CSCapUrn fromString:@"cap:in=\"media:document;ext=pdf\";transform;out=\"media:enc=utf8\"" error:&error];
    XCTAssertNotNil(candidate);
    XCTAssertNotNil(request);
    XCTAssertFalse([candidate isDispatchable:request], @"Different op tags should prevent dispatch");
}

// TEST838: is_dispatchable — request with wildcard output accepts any candidate output
- (void)test838_isDispatchable_requestWildcardOutput {
    NSError *error;
    CSCapUrn *candidate = [CSCapUrn fromString:@"cap:in=\"media:document;ext=pdf\";extract;out=\"media:enc=utf8;record\"" error:&error];
    CSCapUrn *request = [CSCapUrn fromString:@"cap:in=\"media:document;ext=pdf\";extract;out=\"media:\"" error:&error];
    XCTAssertNotNil(candidate);
    XCTAssertNotNil(request);
    XCTAssertTrue([candidate isDispatchable:request], @"Request with wildcard output should accept any candidate output");
}

// TEST014: Test that escape sequences round-trip correctly
- (void)test014_roundTripEscapes {
    NSError *error;
    CSCapUrn *cap = [CSCapUrn fromString:@"cap:in=\"media:void\";key=\"value\\\"with\\\\escapes\";out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNotNil(cap);
    XCTAssertEqualObjects([cap exactValue:@"key"], @"value\"with\\escapes");
    NSString *serialized = [cap toString];
    CSCapUrn *reparsed = [CSCapUrn fromString:serialized error:&error];
    XCTAssertNotNil(reparsed);
    XCTAssertEqualObjects([cap toString], [reparsed toString]);
}

// TEST018: Test that quoted values with different case do NOT match (case-sensitive)
- (void)test018_matchingCaseSensitiveValues {
    NSError *error;
    CSCapUrn *cap1 = [CSCapUrn fromString:testUrn(@"key=\"Value\"") error:&error];
    CSCapUrn *cap2 = [CSCapUrn fromString:testUrn(@"key=\"value\"") error:&error];
    XCTAssertNotNil(cap1);
    XCTAssertNotNil(cap2);
    XCTAssertFalse([cap1 accepts:cap2]);
    XCTAssertFalse([cap2 accepts:cap1]);

    // Same case should match
    CSCapUrn *cap3 = [CSCapUrn fromString:testUrn(@"key=\"Value\"") error:&error];
    XCTAssertTrue([cap1 accepts:cap3]);
}

// TEST021: Test builder creates cap URN with correct tags and direction specs
- (void)test021_builder {
    NSError *error;
    CSCapUrn *cap = [[[[[[[CSCapUrnBuilder builder]
        inSpec:@"media:void"]
        outSpec:@"media:enc=utf8;record"]
        marker:@"generate"]
        tag:@"target" value:@"thumbnail"]
        tag:@"ext" value:@"pdf"]
        build:&error];

    XCTAssertNotNil(cap);
    XCTAssertNil(error);
    XCTAssertTrue([cap hasMarkerTag:@"generate"]);
    XCTAssertEqualObjects([cap getInSpec], @"media:void");
    XCTAssertEqualObjects([cap getOutSpec], @"media:enc=utf8;record");
}

// TEST022: Test builder requires both in_spec and out_spec
- (void)test022_builderRequiresDirection {
    NSError *error;

    // Missing in_spec should fail
    CSCapUrn *result1 = [[[[CSCapUrnBuilder builder]
        outSpec:@"media:enc=utf8;record"]
        tag:@"op" value:@"test"]
        build:&error];
    XCTAssertNil(result1);

    // Missing out_spec should fail
    error = nil;
    CSCapUrn *result2 = [[[[CSCapUrnBuilder builder]
        inSpec:@"media:void"]
        tag:@"op" value:@"test"]
        build:&error];
    XCTAssertNil(result2);

    // Both present should succeed
    error = nil;
    CSCapUrn *result3 = [[[[CSCapUrnBuilder builder]
        inSpec:@"media:void"]
        outSpec:@"media:enc=utf8;record"]
        build:&error];
    XCTAssertNotNil(result3);
}

// TEST0023: Test builder lowercases keys but preserves value case
- (void)test0023_builderPreservesCase {
    NSError *error;
    CSCapUrn *cap = [[[[[CSCapUrnBuilder builder]
        inSpec:@"media:void"]
        outSpec:@"media:enc=utf8;record"]
        tag:@"KEY" value:@"ValueWithCase"]
        build:&error];

    XCTAssertNotNil(cap);
    // Key is lowercase
    XCTAssertEqualObjects([cap exactValue:@"key"], @"ValueWithCase");
}

// TEST023B: Builder rejects reserved structural keys on tag/marker helpers
- (void)test6544_b_builderRejectsStructuralKeys {
    XCTAssertThrowsSpecificNamed([[[CSCapUrnBuilder builder] tag:@"in" value:@"media:void"] build:nil], NSException, NSInvalidArgumentException);
    XCTAssertThrowsSpecificNamed([[[CSCapUrnBuilder builder] marker:@"effect"] build:nil], NSException, NSInvalidArgumentException);

    NSError *error = nil;
    CSCapUrn *invalid = [[[[[CSCapUrnBuilder builder]
        inSpec:@"media:void"]
        outSpec:@"media:enc=utf8;record"]
        tag:@"123" value:@"value"]
        build:&error];
    XCTAssertNil(invalid);
    XCTAssertEqual(error.code, CSCapUrnErrorInvalidCharacter);
}

// TEST025: find_best_match chooses the serving cap closest to the request: an exact match over a refinement
- (void)test025_bestMatch {
    NSError *error;
    CSCapUrn *op = [CSCapUrn fromString:testUrn(@"op") error:&error];
    CSCapUrn *pdf = [CSCapUrn fromString:testUrn(@"generate;ext=pdf") error:&error];
    CSCapUrn *generate = [CSCapUrn fromString:testUrn(@"generate") error:&error];
    CSCapUrn *request = [CSCapUrn fromString:testUrn(@"generate") error:&error];
    XCTAssertNotNil(op);
    XCTAssertNotNil(pdf);
    XCTAssertNotNil(generate);
    XCTAssertNotNil(request);

    // Both generate caps serve the request; the pdf one is more specific.
    XCTAssertTrue([pdf isDispatchable:request]);
    XCTAssertTrue([generate isDispatchable:request]);
    XCTAssertGreaterThan(pdf.specificity, generate.specificity);

    // The exact match wins over the more specific refinement, though it is
    // registered after it.
    NSArray<CSCapUrn *> *withExact = @[op, pdf, generate];
    XCTAssertEqual([CSCapMatcher findBestMatchInCaps:withExact forRequest:request], generate);

    // A refinement is chosen when nothing matches exactly.
    NSArray<CSCapUrn *> *withoutExact = @[op, pdf];
    XCTAssertEqual([CSCapMatcher findBestMatchInCaps:withoutExact forRequest:request], pdf);
}

// TEST563: CapMatcher::find_all_matches returns every serving cap in ranking order, closest to the request first
- (void)test563_findAllMatches {
    NSError *error;
    CSCapUrn *pdf = [CSCapUrn fromString:@"cap:in=\"media:void\";test;ext=pdf;out=\"media:void\"" error:&error];
    CSCapUrn *exact = [CSCapUrn fromString:@"cap:in=\"media:void\";test;out=\"media:void\"" error:&error];
    CSCapUrn *different = [CSCapUrn fromString:@"cap:in=\"media:void\";different;out=\"media:void\"" error:&error];
    CSCapUrn *request = [CSCapUrn fromString:@"cap:in=\"media:void\";test;out=\"media:void\"" error:&error];
    XCTAssertNotNil(pdf);
    XCTAssertNotNil(exact);
    XCTAssertNotNil(different);
    XCTAssertNotNil(request);

    NSArray<CSCapUrn *> *matches = [CSCapMatcher findAllMatchesInCaps:@[pdf, exact, different] forRequest:request];

    // The two test caps serve the request; the different one does not. The
    // exact match ranks before the more specific refinement.
    XCTAssertEqual(matches.count, 2u);
    XCTAssertEqual(matches[0], exact);
    XCTAssertEqual(matches[1], pdf);
}

// TEST564: CapMatcher::are_compatible detects bidirectional overlap
- (void)test564_areCompatible {
    NSError *error;
    CSCapUrn *test = [CSCapUrn fromString:@"cap:in=\"media:void\";test;out=\"media:void\"" error:&error];
    CSCapUrn *pdf = [CSCapUrn fromString:@"cap:in=\"media:void\";test;ext=pdf;out=\"media:void\"" error:&error];
    CSCapUrn *different = [CSCapUrn fromString:@"cap:in=\"media:void\";different;out=\"media:void\"" error:&error];
    XCTAssertNotNil(test);
    XCTAssertNotNil(pdf);
    XCTAssertNotNil(different);

    // test is on one chain with test;ext=pdf
    XCTAssertTrue([CSCapMatcher areCompatible:@[test] with:@[pdf]]);
    // test and different are not
    XCTAssertFalse([CSCapMatcher areCompatible:@[test] with:@[different]]);
    // Empty sets are not compatible
    XCTAssertFalse([CSCapMatcher areCompatible:@[] with:@[test]]);
    XCTAssertFalse([CSCapMatcher areCompatible:@[test] with:@[]]);
}

// TEST477: CapMatcher keeps the first registered of candidates the ranking cannot tell apart
- (void)test477_matcherFirstRegisteredOfEqualRankWins {
    NSError *error;
    CSCapUrn *zeta = [CSCapUrn fromString:@"cap:engine=zeta;in=\"media:document;ext=pdf\";out=\"media:ext=png;image\";thumbnail" error:&error];
    CSCapUrn *alpha = [CSCapUrn fromString:@"cap:engine=alpha;in=\"media:document;ext=pdf\";out=\"media:ext=png;image\";thumbnail" error:&error];
    CSCapUrn *request = [CSCapUrn fromString:@"cap:in=\"media:document;ext=pdf\";out=\"media:ext=png;image\";thumbnail" error:&error];
    XCTAssertNotNil(zeta);
    XCTAssertNotNil(alpha);
    XCTAssertNotNil(request);

    // Both serve the request, and they rank alike.
    XCTAssertTrue([zeta isDispatchable:request]);
    XCTAssertTrue([alpha isDispatchable:request]);
    XCTAssertEqual(zeta.specificity, alpha.specificity);

    for (NSArray<CSCapUrn *> *order in @[@[zeta, alpha], @[alpha, zeta]]) {
        XCTAssertEqual([CSCapMatcher findBestMatchInCaps:order forRequest:request], order[0]);
        NSArray<CSCapUrn *> *matches = [CSCapMatcher findAllMatchesInCaps:order forRequest:request];
        XCTAssertEqual(matches.count, 2u);
        XCTAssertEqual(matches[0], order[0]);
        XCTAssertEqual(matches[1], order[1]);
    }
}

// TEST484: CapMatcher chooses among the caps that serve the request, never among those the request accepts as a pattern
- (void)test484_matcherRanksServingCapsNotAcceptedOnes {
    NSError *error;
    CSCapUrn *request = [CSCapUrn fromString:@"cap:extract;in=\"media:document;ext=pdf\";out=media:record" error:&error];
    // Takes any document, so it takes the pdf the request sends.
    CSCapUrn *broader = [CSCapUrn fromString:@"cap:extract;in=media:document;out=media:record" error:&error];
    // Takes only a version-2 pdf, so not every pdf the request may send.
    CSCapUrn *narrower = [CSCapUrn fromString:@"cap:extract;in=\"media:document;ext=pdf;v=2\";out=media:record" error:&error];
    XCTAssertNotNil(request);
    XCTAssertNotNil(broader);
    XCTAssertNotNil(narrower);

    XCTAssertTrue([broader isDispatchable:request]);
    XCTAssertFalse([narrower isDispatchable:request]);
    // Read as a pattern, the request fits the narrower cap and not the broader
    // one, and the narrower one is the more specific.
    XCTAssertTrue([request accepts:narrower]);
    XCTAssertFalse([request accepts:broader]);
    XCTAssertGreaterThan(narrower.specificity, broader.specificity);

    NSArray<CSCapUrn *> *registered = @[broader, narrower];
    XCTAssertEqual([CSCapMatcher findBestMatchInCaps:registered forRequest:request], broader);
    NSArray<CSCapUrn *> *matches = [CSCapMatcher findAllMatchesInCaps:registered forRequest:request];
    XCTAssertEqual(matches.count, 1u);
    XCTAssertEqual(matches[0], broader);

    // Nothing serves when only the narrower cap is registered.
    XCTAssertNil([CSCapMatcher findBestMatchInCaps:@[narrower] forRequest:request]);
    XCTAssertEqual([CSCapMatcher findAllMatchesInCaps:@[narrower] forRequest:request].count, 0u);
}

// TEST034: Test empty values are rejected
- (void)test034_emptyValueError {
    NSError *error;
    CSCapUrn *result1 = [CSCapUrn fromString:testUrn(@"key=") error:&error];
    XCTAssertNil(result1);

    error = nil;
    CSCapUrn *result2 = [CSCapUrn fromString:testUrn(@"key=;other=value") error:&error];
    XCTAssertNil(result2);
}

// TEST037: Test with_tag rejects empty value
- (void)test037_withTagRejectsEmptyValue {
    NSError *error;
    CSCapUrn *cap = [CSCapUrn fromString:testUrn(@"") error:&error];
    XCTAssertNotNil(cap);
    XCTAssertNil([cap withTag:@"key" constraint:[CSTagConstraint exact:@""] error:&error]);
    XCTAssertEqual(error.code, CSCapUrnErrorEmptyTag);
}

// TEST047: Matching semantics - thumbnail fallback with void input
- (void)test047_matchingSemantics_thumbnailVoidInput {
    NSError *error;
    NSString *outBin = @"media:binary";
    CSCapUrn *cap = [CSCapUrn fromString:[NSString stringWithFormat:
        @"cap:in=\"media:void\";generate-thumbnail;out=\"%@\"", outBin] error:&error];
    CSCapUrn *request = [CSCapUrn fromString:[NSString stringWithFormat:
        @"cap:ext=wav;in=\"media:void\";generate-thumbnail;out=\"%@\"", outBin] error:&error];
    XCTAssertNotNil(cap);
    XCTAssertNotNil(request);
    XCTAssertTrue([cap accepts:request],
                  @"Thumbnail fallback with void input should match");
}

#pragma mark - CapKind classifier tests (test1800–test1805)
//
// Mirrored across every language port (Rust, Go, Python, Swift/ObjC,
// JS) under the SAME numbers. Any divergence is a wire-level
// inconsistency — the kind taxonomy is part of the protocol's public
// surface, not a per-port detail.

// TEST1800: Identity classifier — only explicit effect=none qualifies.
// Adding any tag (even one that doesn't constrain in/out) demotes
// the cap to Transform because the operation/metadata axis is no
// longer fully generic.
- (void)test1800_kind_identity_only_for_bare_cap {
    NSError *error = nil;

    CSCapUrn *identity = [CSCapUrn fromString:@"cap:effect=none" error:&error];
    XCTAssertNotNil(identity, @"%@", error.localizedDescription);
    XCTAssertEqual([identity kind], CSCapKindIdentity);

    NSArray<NSString *> *spellings = @[
        @"cap:in=media:;out=media:;effect=none",
        @"cap:effect=none;in=*;out=*",
        @"cap:effect=none;in=media:",
        @"cap:effect=none;out=media:",
    ];
    for (NSString *spelling in spellings) {
        CSCapUrn *cap = [CSCapUrn fromString:spelling error:&error];
        XCTAssertNotNil(cap, @"%@: %@", spelling, error.localizedDescription);
        XCTAssertEqual([cap kind], CSCapKindIdentity,
                       @"%@ should classify as Identity (canonical form is `cap:effect=none`)",
                       spelling);
    }

    CSCapUrn *generic = [CSCapUrn fromString:@"cap:" error:&error];
    XCTAssertNil(generic);
    XCTAssertEqual(error.code, CSCapUrnErrorIllegalDeclaration);

    CSCapUrn *withOp = [CSCapUrn fromString:@"cap:passthrough" error:&error];
    XCTAssertNotNil(withOp);
    XCTAssertEqual([withOp kind], CSCapKindTransform,
                   @"cap:passthrough specifies the operation axis — not Identity");
}

// TEST1801: Source classifier — in=media:void, out non-void.
- (void)test1801_kind_source_when_input_is_void {
    NSError *error = nil;

    CSCapUrn *warm = [CSCapUrn fromString:@"cap:in=\"media:void\";out=\"media:model-artifact\";warm" error:&error];
    XCTAssertNotNil(warm);
    XCTAssertEqual([warm kind], CSCapKindSource);

    CSCapUrn *gen = [CSCapUrn fromString:@"cap:in=\"media:void\";out=\"media:enc=utf8\"" error:&error];
    XCTAssertNotNil(gen);
    XCTAssertEqual([gen kind], CSCapKindSource);
}

// TEST1802: Sink classifier — out=media:void, in non-void.
- (void)test1802_kind_sink_when_output_is_void {
    NSError *error = nil;

    CSCapUrn *discard = [CSCapUrn fromString:@"cap:discard;in=media:;out=media:void" error:&error];
    XCTAssertNotNil(discard);
    XCTAssertEqual([discard kind], CSCapKindSink);

    CSCapUrn *log = [CSCapUrn fromString:@"cap:in=\"media:enc=utf8;fmt=json\";log;out=media:void" error:&error];
    XCTAssertNotNil(log);
    XCTAssertEqual([log kind], CSCapKindSink);
}

// TEST1803: Effect classifier — both sides void. Reads as `() → ()`.
- (void)test1803_kind_effect_when_both_sides_void {
    NSError *error = nil;

    CSCapUrn *ping = [CSCapUrn fromString:@"cap:in=media:void;out=media:void;ping" error:&error];
    XCTAssertNotNil(ping);
    XCTAssertEqual([ping kind], CSCapKindEffect);

    CSCapUrn *bare = [CSCapUrn fromString:@"cap:in=media:void;out=media:void" error:&error];
    XCTAssertNotNil(bare);
    XCTAssertEqual([bare kind], CSCapKindEffect);
}

// TEST1804: Transform classifier — at least one side non-void, and the cap is not the bare identity. The default kind for ordinary data-processing caps.
- (void)test1804_kind_transform_for_normal_data_processors {
    NSError *error = nil;

    CSCapUrn *extract = [CSCapUrn fromString:@"cap:extract;in=\"media:document;ext=pdf\";out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNotNil(extract);
    XCTAssertEqual([extract kind], CSCapKindTransform);

    CSCapUrn *labeled = [CSCapUrn fromString:@"cap:passthrough;in=media:;out=media:" error:&error];
    XCTAssertNotNil(labeled);
    XCTAssertEqual([labeled kind], CSCapKindTransform);
}

// TEST1805: Kind is invariant under canonicalization. The same morphism written in many surface forms must classify the same way once parsed. This pins the rule that kind is a property of the cap as a structured object, not of any particular spelling.
- (void)test1805_kind_invariant_under_canonical_spellings {
    NSError *error = nil;

    NSArray *cases = @[
        @[@"cap:effect=none", @"cap:in=media:;out=media:;effect=none", @(CSCapKindIdentity)],
        @[@"cap:extract;in=\"media:document;ext=pdf\";out=media:record",
          @"cap:extract;in=\"media:document;ext=pdf\";out=\"media:record\"",
          @(CSCapKindTransform)],
        @[@"cap:in=media:void;out=media:record;warm",
          @"cap:warm;out=media:record;in=media:void",
          @(CSCapKindSource)],
    ];

    for (NSArray *c in cases) {
        NSString *a = c[0];
        NSString *b = c[1];
        CSCapKind expected = (CSCapKind)[c[2] integerValue];

        CSCapUrn *capA = [CSCapUrn fromString:a error:&error];
        XCTAssertNotNil(capA, @"%@", a);
        CSCapUrn *capB = [CSCapUrn fromString:b error:&error];
        XCTAssertNotNil(capB, @"%@", b);

        CSCapKind kindA = [capA kind];
        CSCapKind kindB = [capB kind];

        XCTAssertEqual(kindA, expected, @"%@ should classify as %@", a, CSCapKindToString(expected));
        XCTAssertEqual(kindB, expected, @"%@ should classify as %@", b, CSCapKindToString(expected));
        XCTAssertEqual(kindA, kindB,
                       @"%@ and %@ parse to the same cap and must classify identically",
                       a, b);
    }
}

// TEST125: effect=none preserves runtime media identity
- (void)test125_effectNonePreservesRuntimeMedia {
    NSError *error = nil;
    CSCapUrn *decimate = [CSCapUrn fromString:@"cap:decimate-sequence;effect=none" error:&error];
    XCTAssertNotNil(decimate, @"%@", error.localizedDescription);

    CSMediaUrn *png = [CSMediaUrn fromString:@"media:ext=png;image" error:&error];
    XCTAssertNotNil(png, @"%@", error.localizedDescription);
    CSMediaUrn *pdf = [CSMediaUrn fromString:@"media:document;ext=pdf" error:&error];
    XCTAssertNotNil(pdf, @"%@", error.localizedDescription);

    XCTAssertEqualObjects([[decimate inferRuntimeOutputMedia:png error:&error] toString], @"media:ext=png;image");
    XCTAssertNil(error);
    XCTAssertEqualObjects([[decimate inferRuntimeOutputMedia:pdf error:&error] toString], @"media:document;ext=pdf");
    XCTAssertNil(error);
}

// TEST126: default effect=declared uses the declared output
- (void)test126_effectDeclaredUsesDeclaredOutput {
    NSError *error = nil;
    CSCapUrn *resize = [CSCapUrn fromString:@"cap:in=media:image;resize;out=media:image" error:&error];
    XCTAssertNotNil(resize, @"%@", error.localizedDescription);
    CSMediaUrn *png = [CSMediaUrn fromString:@"media:ext=png;image;width=4000" error:&error];
    XCTAssertNotNil(png, @"%@", error.localizedDescription);

    CSMediaUrn *result = [resize inferRuntimeOutputMedia:png error:&error];
    XCTAssertNotNil(result, @"%@", error.localizedDescription);
    XCTAssertEqualObjects([result toString], @"media:image");
}

// TEST655 variant: patch effect applies the declared media delta to runtime input
- (void)test6547_effectPatchAppliesMediaDelta {
    NSError *error = nil;
    CSCapUrn *patch = [CSCapUrn fromString:@"cap:in=media:image;effect=patch;resize;out=media:image;thumbnail" error:&error];
    XCTAssertNotNil(patch, @"%@", error.localizedDescription);
    CSMediaUrn *runtime = [CSMediaUrn fromString:@"media:ext=png;image" error:&error];
    XCTAssertNotNil(runtime, @"%@", error.localizedDescription);

    CSMediaUrn *result = [patch inferRuntimeOutputMedia:runtime error:&error];
    XCTAssertNotNil(result, @"%@", error.localizedDescription);
    XCTAssertEqualObjects([result toString], @"media:ext=png;image");
}

// TEST8121: isConformantRuntimeOutput — effect=declared holds an emission to
// the declared output read complete: what it does not mention, the cap does not
// give
- (void)test8121_effectConformanceDeclaredOutputIsComplete {
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:@"cap:extract;in=\"media:document;ext=pdf\";out=\"media:record\"" error:&error];
    XCTAssertNotNil(cap, @"%@", error.localizedDescription);
    CSMediaUrn *input = [CSMediaUrn fromString:@"media:document;ext=pdf" error:&error];
    XCTAssertNotNil(input, @"%@", error.localizedDescription);

    CSMediaUrn *declared = [CSMediaUrn fromString:@"media:record" error:&error];
    XCTAssertTrue([cap isConformantRuntimeOutput:input runtimeOutput:declared error:&error],
                  @"emitting exactly the declared out is conformant: %@", error.localizedDescription);

    error = nil;
    CSMediaUrn *saysMore = [CSMediaUrn fromString:@"media:enc=utf8;fmt=json;record" error:&error];
    XCTAssertFalse([cap isConformantRuntimeOutput:input runtimeOutput:saysMore error:&error],
                   @"an emission saying more than the declared out is not what the cap gives");
    XCTAssertNil(error, @"a clean nonconformant emission is NO without an error");

    error = nil;
    CSMediaUrn *moreGeneric = [CSMediaUrn fromString:@"media:" error:&error];
    XCTAssertFalse([cap isConformantRuntimeOutput:input runtimeOutput:moreGeneric error:&error],
                   @"a more generic emission than the declared out is a violation");
    XCTAssertNil(error, @"a clean nonconformant emission is NO without an error");

    CSMediaUrn *unrelated = [CSMediaUrn fromString:@"media:ext=png;image" error:&error];
    XCTAssertFalse([cap isConformantRuntimeOutput:input runtimeOutput:unrelated error:&error],
                   @"an unrelated emission is a violation");
}

// TEST8122: isConformantRuntimeOutput — effect=none requires the emission
// to be tag-equivalent to the runtime input; MORE specific is still a lie
- (void)test8122_effectConformanceNoneRequiresEquivalence {
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:@"cap:decimate-sequence;effect=none" error:&error];
    XCTAssertNotNil(cap, @"%@", error.localizedDescription);
    CSMediaUrn *input = [CSMediaUrn fromString:@"media:ext=png;image" error:&error];
    XCTAssertNotNil(input, @"%@", error.localizedDescription);

    XCTAssertTrue([cap isConformantRuntimeOutput:input runtimeOutput:input error:&error],
                  @"emitting exactly the runtime input type is conformant: %@", error.localizedDescription);

    CSMediaUrn *moreSpecific = [CSMediaUrn fromString:@"media:ext=png;image;width=64" error:&error];
    XCTAssertFalse([cap isConformantRuntimeOutput:input runtimeOutput:moreSpecific error:&error],
                   @"effect=none promises the output type IS the input type; more specific is a lie");

    CSMediaUrn *moreGeneric = [CSMediaUrn fromString:@"media:image" error:&error];
    XCTAssertFalse([cap isConformantRuntimeOutput:input runtimeOutput:moreGeneric error:&error],
                   @"a more generic emission is a violation");

    // A nonconforming runtime input is an upstream contract break,
    // surfaced through *error — not as a clean NO.
    CSCapUrn *strict = [CSCapUrn fromString:@"cap:effect=none;in=\"media:image\";out=\"media:image\"" error:&error];
    XCTAssertNotNil(strict, @"%@", error.localizedDescription);
    CSMediaUrn *nonImage = [CSMediaUrn fromString:@"media:document;ext=pdf" error:&error];
    error = nil;
    XCTAssertFalse([strict isConformantRuntimeOutput:nonImage runtimeOutput:nonImage error:&error]);
    XCTAssertNotNil(error, @"a nonconforming runtime input must surface an error, not a clean NO");
}

// TEST8123: isConformantRuntimeOutput — effect=patch requires exactly the
// delta-patched input type
- (void)test8123_effectConformancePatchRequiresPatchedInput {
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:@"cap:convert;effect=patch;in=\"media:ext=jpeg;image\";out=\"media:ext=png;image\"" error:&error];
    XCTAssertNotNil(cap, @"%@", error.localizedDescription);
    CSMediaUrn *input = [CSMediaUrn fromString:@"media:ext=jpeg;image;width=64" error:&error];
    XCTAssertNotNil(input, @"%@", error.localizedDescription);

    CSMediaUrn *patched = [CSMediaUrn fromString:@"media:ext=png;image;width=64" error:&error];
    XCTAssertTrue([cap isConformantRuntimeOutput:input runtimeOutput:patched error:&error],
                  @"the delta-patched input type (preserved tags intact) is conformant: %@", error.localizedDescription);

    CSMediaUrn *bareDeclared = [CSMediaUrn fromString:@"media:ext=png;image" error:&error];
    XCTAssertFalse([cap isConformantRuntimeOutput:input runtimeOutput:bareDeclared error:&error],
                   @"dropping the preserved width tag violates the patch promise");

    XCTAssertFalse([cap isConformantRuntimeOutput:input runtimeOutput:input error:&error],
                   @"emitting the unpatched input type is a violation");
}

- (CSCapUrn *)parsedCap:(NSString *)text {
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:text error:&error];
    XCTAssertNotNil(cap, @"%@: %@", text, error);
    return cap;
}

// TEST7213: a declared output says what the cap gives, read complete: a cap
// declaring out=media: gives a thing with no tags, so it serves no call that
// needs some ext and could not; an effect=none cap gives what it is sent, so it
// could
- (void)test7213_declaredOutputIsReadCompleteInDispatch {
    CSCapUrn *declared = [self parsedCap:@"cap:op=a"];
    CSCapUrn *call = [self parsedCap:@"cap:op=a;out=\"media:ext\""];
    XCTAssertFalse([declared isDispatchable:call]);
    XCTAssertFalse([declared mayDispatch:call]);

    CSCapUrn *passesThrough = [self parsedCap:@"cap:effect=none;op=a"];
    CSCapUrn *anyEffect = [self parsedCap:@"cap:?effect;op=a;out=\"media:ext\""];
    XCTAssertFalse([passesThrough isDispatchable:anyEffect], @"it is sent anything");
    XCTAssertTrue([passesThrough mayDispatch:anyEffect], @"what it is sent may have an ext");
}

// TEST7214: what a cap gives is what its effect makes of what the call sends:
// the identity gives what it is sent, a patch converter keeps the shape it is
// sent, and an identity on pdfs cannot give a png
- (void)test7214_dispatchComparesWhatTheCapGivesForWhatIsSent {
    CSCapUrn *identity = [self parsedCap:@"cap:effect=none;op=a"];
    XCTAssertTrue([identity isDispatchable:[self parsedCap:@"cap:effect=none;in=\"media:ext\";op=a;out=\"media:ext\""]]);

    CSCapUrn *jsonToYaml = [self parsedCap:@"cap:effect=patch;in=\"media:enc=utf8;fmt=json\";op=a;out=\"media:enc=utf8;fmt=yaml\""];
    CSCapUrn *listCall = [self parsedCap:@"cap:effect=patch;in=\"media:enc=utf8;fmt=json;list\";op=a;out=\"media:enc=utf8;fmt=yaml;list\""];
    XCTAssertTrue([jsonToYaml isDispatchable:listCall], @"a list converted is a list");

    CSCapUrn *pdfIdentity = [self parsedCap:@"cap:effect=none;in=\"media:ext=pdf\";op=a"];
    CSCapUrn *pngCall = [self parsedCap:@"cap:?effect;in=\"media:ext\";op=a;out=\"media:ext=png\""];
    XCTAssertFalse([pdfIdentity mayDispatch:pngCall], @"what it gives is a pdf");
}

// TEST7215: a pattern over caps fits a cap when everything the cap gives is of
// the type the pattern's output names; a pattern that names no output asks
// nothing of it
- (void)test7215_aPatternFitsWhatACapGives {
    CSCapUrn *givesPdf = [self parsedCap:@"cap:op=a;out=\"media:ext=pdf\""];
    CSCapUrn *givesPdfDocument = [self parsedCap:@"cap:op=a;out=\"media:document;ext=pdf\""];
    CSCapUrn *givesAnything = [self parsedCap:@"cap:op=a"];

    CSCapUrn *wantsPdf = [self parsedCap:@"cap:op=a;out=\"media:ext=pdf\""];
    XCTAssertTrue([wantsPdf accepts:givesPdf]);
    XCTAssertTrue([wantsPdf accepts:givesPdfDocument]);
    XCTAssertFalse([wantsPdf accepts:givesAnything], @"a thing with no tags is no pdf");

    CSCapUrn *any = [self parsedCap:@"cap:op=a"];
    for (CSCapUrn *cap in @[givesPdf, givesPdfDocument, givesAnything]) {
        XCTAssertTrue([any accepts:cap], @"%@", [cap toString]);
    }
}

// TEST0127: invalid effect=none declarations fail hard
- (void)test0127_invalidEffectNoneFailsHard {
    NSError *error = nil;
    CSCapUrn *invalid = [CSCapUrn fromString:@"cap:in=\"media:document;ext=pdf\";out=\"media:enc=utf8\";effect=none" error:&error];
    XCTAssertNil(invalid);
    XCTAssertEqual(error.code, CSCapUrnErrorIllegalDeclaration);
}

// TEST128: omitted effect means declared; unconstrained effect must be explicit
- (void)test128_effectDispatchRequiresExplicitWildcard {
    NSError *error = nil;
    CSCapUrn *declaredCandidate = [CSCapUrn fromString:@"cap:thumbnail" error:&error];
    XCTAssertNotNil(declaredCandidate, @"%@", error.localizedDescription);
    XCTAssertEqual([declaredCandidate effect], CSCapEffectDeclared);

    CSCapUrn *noneCandidate = [CSCapUrn fromString:@"cap:effect=none" error:&error];
    XCTAssertNotNil(noneCandidate, @"%@", error.localizedDescription);

    CSCapUrn *explicitAnyRequest = [CSCapUrn fromString:@"cap:?effect" error:&error];
    XCTAssertNotNil(explicitAnyRequest, @"%@", error.localizedDescription);

    XCTAssertTrue([declaredCandidate isDispatchable:explicitAnyRequest]);
    XCTAssertTrue([noneCandidate isDispatchable:explicitAnyRequest]);
    XCTAssertFalse([noneCandidate isDispatchable:declaredCandidate]);
}

#pragma mark - Truth-table specificity tests (test1820–test1824)
//
// Mirrored across every language port (Rust, Go, Python, Swift/ObjC,
// JS) under the SAME numbers. Specificity must be the truth-table
// sum across all three axes using the six-form ladder:
//
//   ?x or missing     -> 0   (no constraint)
//   x?=v              -> 1   (absent OR not v)
//   x (=x=*) marker   -> 2   (must-have-any)
//   x!=v              -> 3   (present and not v)
//   x=v exact         -> 4   (must-have-this-value)
//   !x                -> 5   (must-not-have)

// TEST1820: A `?`-valued cap-tag scores 0. Same as missing.
- (void)test1820_specificity_question_is_zero {
    NSError *error = nil;

    CSCapUrn *bare = [CSCapUrn fromString:@"cap:?effect" error:&error];
    XCTAssertNotNil(bare);
    XCTAssertEqual([bare specificity], 0u);

    CSCapUrn *withQ = [CSCapUrn fromString:@"cap:?target" error:&error];
    XCTAssertNotNil(withQ);
    XCTAssertEqual([withQ specificity], 0u,
        @"?x must score 0 (explicit no-constraint, same as missing)");
}

// TEST1821: A `!`-valued cap-tag scores 5 (top of negative chain).
- (void)test1821_specificity_must_not_have_is_five {
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:@"cap:!constrained" error:&error];
    XCTAssertNotNil(cap);
    XCTAssertEqual([cap specificity], 5u,
        @"!constrained (must-not-have) must score 5");
}

// TEST1822: A `*`-valued cap-tag (including bare markers) scores 2.
- (void)test1822_specificity_must_have_any_is_two {
    NSError *error = nil;

    CSCapUrn *bareMarker = [CSCapUrn fromString:@"cap:extract" error:&error];
    XCTAssertNotNil(bareMarker);
    XCTAssertEqual([bareMarker specificity], 2u,
        @"bare `extract` parses as extract=* (must-have-any) and scores 2");

    CSCapUrn *explicitStar = [CSCapUrn fromString:@"cap:extract=*" error:&error];
    XCTAssertNotNil(explicitStar);
    XCTAssertEqual([explicitStar specificity], 2u,
        @"explicit key=* must score 2 (same as bare marker)");

    XCTAssertEqual([bareMarker specificity], [explicitStar specificity],
        @"bare marker and explicit key=* are the same form and must score identically");
}

// TEST1823: An exact-valued cap-tag scores 4.
- (void)test1823_specificity_exact_value_is_four {
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:@"cap:target=metadata" error:&error];
    XCTAssertNotNil(cap);
    XCTAssertEqual([cap specificity], 4u,
        @"target=metadata (exact value) must score 4");
}

// TEST1824: All six forms compose additively on a single cap. This pins the truth-table sum across the y axis as a whole.
- (void)test1824_specificity_combined_y_axis {
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:@"cap:!constrained;?target;extract;stage!=alpha;target2=metadata;ver?=draft" error:&error];
    XCTAssertNotNil(cap);
    XCTAssertEqual([cap specificity], 15u,
        @"y combining all six forms (0+1+2+3+4+5) must sum to 15");
}

#pragma mark - Six-form canonicalization tests (test1830–test1835)

// TEST1830: ?x ≡ x? ≡ x=? all canonicalize to ?x.
- (void)test1830_canonicalize_no_constraint {
    NSError *error = nil;
    NSString *canonical = @"cap:?x";
    for (NSString *input in @[@"cap:?x", @"cap:x?", @"cap:x=?"]) {
        CSCapUrn *cap = [CSCapUrn fromString:input error:&error];
        XCTAssertNotNil(cap, @"input %@ must parse", input);
        XCTAssertEqualObjects([cap toString], canonical,
            @"input %@ must canonicalize to %@", input, canonical);
    }
}

// TEST1831: ?x=v, x?=v and x=?v all canonicalize to x?=v; a quoted x="?v" is the exact value ?v.
- (void)test1831_canonicalize_absent_or_not_value {
    NSError *error = nil;
    NSString *canonical = @"cap:x?=foo";
    for (NSString *input in @[@"cap:?x=foo", @"cap:x?=foo", @"cap:x=?foo"]) {
        CSCapUrn *cap = [CSCapUrn fromString:input error:&error];
        XCTAssertNotNil(cap, @"input %@ must parse", input);
        XCTAssertEqualObjects([cap toString], canonical,
            @"input %@ must canonicalize to %@", input, canonical);
    }

    // A quoted value is literal: the exact value `?foo`.
    CSCapUrn *literal = [CSCapUrn fromString:@"cap:x=\"?foo\"" error:&error];
    XCTAssertNotNil(literal);
    XCTAssertEqualObjects([literal toString], @"cap:x=\"?foo\"");
    XCTAssertEqualObjects([literal getTag:@"x"], [CSTagConstraint exact:@"?foo"]);
}

// TEST1832: x ≡ x=* both canonicalize to bare x.
- (void)test1832_canonicalize_must_have_any {
    NSError *error = nil;
    NSString *canonical = @"cap:x";
    for (NSString *input in @[@"cap:x", @"cap:x=*"]) {
        CSCapUrn *cap = [CSCapUrn fromString:input error:&error];
        XCTAssertNotNil(cap, @"input %@ must parse", input);
        XCTAssertEqualObjects([cap toString], canonical,
            @"input %@ must canonicalize to %@", input, canonical);
    }
}

// TEST1833: !x=v, x!=v and x=!v all canonicalize to x!=v; a quoted x="!v" is the exact value !v.
- (void)test1833_canonicalize_present_not_value {
    NSError *error = nil;
    NSString *canonical = @"cap:x!=foo";
    for (NSString *input in @[@"cap:!x=foo", @"cap:x!=foo", @"cap:x=!foo"]) {
        CSCapUrn *cap = [CSCapUrn fromString:input error:&error];
        XCTAssertNotNil(cap, @"input %@ must parse", input);
        XCTAssertEqualObjects([cap toString], canonical,
            @"input %@ must canonicalize to %@", input, canonical);
    }

    // A quoted value is literal: the exact value `!foo`.
    CSCapUrn *literal = [CSCapUrn fromString:@"cap:x=\"!foo\"" error:&error];
    XCTAssertNotNil(literal);
    XCTAssertEqualObjects([literal toString], @"cap:x=\"!foo\"");
    XCTAssertEqualObjects([literal getTag:@"x"], [CSTagConstraint exact:@"!foo"]);
}

// TEST1834: Canonicalize exact value
- (void)test1834_canonicalize_exact_value {
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:@"cap:x=foo" error:&error];
    XCTAssertNotNil(cap);
    XCTAssertEqualObjects([cap toString], @"cap:x=foo");
}

// TEST1835: !x ≡ x! ≡ x=! all canonicalize to !x.
- (void)test1835_canonicalize_must_not_have {
    NSError *error = nil;
    NSString *canonical = @"cap:!x";
    for (NSString *input in @[@"cap:!x", @"cap:x!", @"cap:x=!"]) {
        CSCapUrn *cap = [CSCapUrn fromString:input error:&error];
        XCTAssertNotNil(cap, @"input %@ must parse", input);
        XCTAssertEqualObjects([cap toString], canonical,
            @"input %@ must canonicalize to %@", input, canonical);
    }
}

// TEST1842: Full 6×6 truth table — rule B, the matrix capdag/formal proves.
- (void)test1842_truth_table_full_cross_product {
    NSError *error = nil;
    NSArray *forms = @[@"", @"?x", @"x?=v", @"x", @"x!=v", @"x=v", @"!x"];
    BOOL expected[7][7] = {
        // Each form means the set of states it allows; the cap fits when, key
        // by key, its set lies inside the pattern's (tagged-urn formal,
        // `tagMatch_iff_allows`). The cap's own tags are complete, so a key it
        // does not mention it does not have: its "missing" row is the row of
        // `!x` (`Constraint.closed`), not of "anything".
        // miss   ?x    x?=v   x      x!=v   x=v    !x
        {YES,  YES,  YES,  NO,    NO,    NO,    YES},   // missing
        {YES,  YES,  NO,   NO,    NO,    NO,    NO},    // ?x
        {YES,  YES,  YES,  NO,    NO,    NO,    NO},    // x?=v
        {YES,  YES,  NO,   YES,   NO,    NO,    NO},    // x
        {YES,  YES,  YES,  YES,   YES,   NO,    NO},    // x!=v
        {YES,  YES,  NO,   YES,   NO,    YES,   NO},    // x=v
        {YES,  YES,  YES,  NO,    NO,    NO,    YES},   // !x
    };
    for (NSUInteger i = 0; i < forms.count; i++) {
        for (NSUInteger j = 0; j < forms.count; j++) {
            NSString *instForm = forms[i];
            NSString *pattForm = forms[j];
            NSString *instStr = instForm.length == 0 ? @"cap:base" : [@"cap:base;" stringByAppendingString:instForm];
            NSString *pattStr = pattForm.length == 0 ? @"cap:base" : [@"cap:base;" stringByAppendingString:pattForm];
            CSCapUrn *inst = [CSCapUrn fromString:instStr error:&error];
            CSCapUrn *patt = [CSCapUrn fromString:pattStr error:&error];
            XCTAssertNotNil(inst);
            XCTAssertNotNil(patt);
            BOOL actual = [patt accepts:inst];
            XCTAssertEqual(actual, expected[i][j],
                @"cell (inst=%@, patt=%@) expected %d got %d",
                instForm, pattForm, expected[i][j], actual);
        }
    }
}

// TEST6734: Invalid qualifier combinations must be rejected.
- (void)test6734_reject_invalid_combinations {
    NSError *error = nil;
    NSArray *invalid = @[
        @"cap:?x?=v", @"cap:!x!=v", @"cap:?!x", @"cap:!?x",
        @"cap:?x=*", @"cap:!x=*",
        @"cap:?x=?", @"cap:?x=!", @"cap:!x=?", @"cap:!x=!",
        @"cap:?", @"cap:!",
    ];
    for (NSString *input in invalid) {
        error = nil;
        CSCapUrn *cap = [CSCapUrn fromString:input error:&error];
        XCTAssertNil(cap, @"input %@ must be rejected", input);
    }
}

// TEST6735: out-axis difference dominates combined in+y differences.
- (void)test6735_axis_weighting_out_dominates {
    NSError *error = nil;
    CSCapUrn *bigOut = [CSCapUrn fromString:@"cap:in=media:;out=\"media:enc=utf8;record\"" error:&error];
    XCTAssertNotNil(bigOut);
    CSCapUrn *bigInAndY = [CSCapUrn fromString:
        @"cap:in=\"media:document;ext=pdf\";out=media:record;!constrained;?target;extract;stage!=alpha;target2=metadata;ver?=draft"
        error:&error];
    XCTAssertNotNil(bigInAndY);
    XCTAssertGreaterThan([bigOut specificity], [bigInAndY specificity],
        @"out-axis difference must dominate combined in+y differences");
}

// TEST1845: With equal out-axis, in-axis dominates over y-axis.
- (void)test1845_axis_weighting_in_dominates_y {
    NSError *error = nil;
    CSCapUrn *bigIn = [CSCapUrn fromString:@"cap:in=\"media:document;ext=pdf\";out=media:record" error:&error];
    XCTAssertNotNil(bigIn);
    CSCapUrn *bigY = [CSCapUrn fromString:
        @"cap:in=media:;out=media:record;!constrained;?target;extract;stage!=alpha;target2=metadata;ver?=draft"
        error:&error];
    XCTAssertNotNil(bigY);
    XCTAssertGreaterThan([bigIn specificity], [bigY specificity],
        @"in-axis difference must dominate y-axis");
}

// TEST6736: Decoded layout — 10000*out + 100*in + y.
- (void)test6736_axis_weighting_decoded_layout {
    NSError *error = nil;
    CSCapUrn *cap = [CSCapUrn fromString:@"cap:in=\"media:a;b\";out=\"media:a;b;c;d\";extract" error:&error];
    XCTAssertNotNil(cap);
    // out=4 markers (8), in=2 markers (4), y=1 marker (2)
    // 10000*8 + 100*4 + 2 = 80402
    XCTAssertEqual([cap specificity], (NSUInteger)(10000*8 + 100*4 + 2));
}

// TEST8070: Cap and media URNs order by their structure, never by their text: a tag key that begins another (`a`, `a-x`) comes first, though as text `a-x=` sorts first
- (void)test8070_capAndMediaUrnsOrderStructurallyNotByText {
    NSError *error = nil;
    CSCapUrn *plain = [CSCapUrn fromString:@"cap:a=b;in=\"media:format-a\";out=\"media:format-c\"" error:&error];
    XCTAssertNotNil(plain, @"%@", error);
    CSCapUrn *dashed = [CSCapUrn fromString:@"cap:a-x=c;in=\"media:format-a\";out=\"media:format-c\"" error:&error];
    XCTAssertNotNil(dashed, @"%@", error);

    XCTAssertEqual([[dashed toString] compare:[plain toString] options:NSLiteralSearch], NSOrderedAscending,
                   @"as text the dashed cap sorts first");
    XCTAssertEqual([plain compareStructurally:dashed], NSOrderedAscending);
    XCTAssertEqual([dashed compareStructurally:plain], NSOrderedDescending);
    XCTAssertEqual([plain compareStructurally:plain], NSOrderedSame);

    CSMediaUrn *mediaPlain = [CSMediaUrn fromString:@"media:a=b" error:&error];
    CSMediaUrn *mediaDashed = [CSMediaUrn fromString:@"media:a-x=c" error:&error];
    XCTAssertEqual([mediaPlain compareStructurally:mediaDashed], NSOrderedAscending);
    XCTAssertEqual([mediaDashed compareStructurally:mediaPlain], NSOrderedDescending);

    // A URN whose tags are a prefix of another's comes first.
    CSMediaUrn *shorter = [CSMediaUrn fromString:@"media:a=b" error:&error];
    CSMediaUrn *longer = [CSMediaUrn fromString:@"media:a=b;z=y" error:&error];
    XCTAssertEqual([shorter compareStructurally:longer], NSOrderedAscending);

    // The in side decides before the out side and the other tags.
    CSCapUrn *inFirst = [CSCapUrn fromString:@"cap:z=z;in=\"media:format-a\";out=\"media:format-z\"" error:&error];
    CSCapUrn *inLater = [CSCapUrn fromString:@"cap:a=a;in=\"media:format-b\";out=\"media:format-a\"" error:&error];
    XCTAssertEqual([inFirst compareStructurally:inLater], NSOrderedAscending);

    // Code point order, not UTF-16 order: U+FF5E is below U+1F600, whose
    // UTF-16 form begins with the surrogate 0xD83D, below 0xFF5E.
    XCTAssertEqual(CSCompareCodePoints(@"～", @"\U0001F600"), NSOrderedAscending);
    XCTAssertEqual(CSCompareCodePoints(@"\U0001F600", @"～"), NSOrderedDescending);
    XCTAssertEqual(CSCompareCodePoints(@"a", @"a-x"), NSOrderedAscending);
}

// TEST6759: fromInSpec and fromTags read direction tags as parsing does: * is media:, an empty spec is refused, and a cap-tag map naming a structural key is refused
- (void)test6759_constructorsNormalizeDirectionsLikeParsing {
    NSError *error = nil;
    CSCapUrn *made = [CSCapUrn fromInSpec:@"*" outSpec:@"media:record" effect:@"declared"
                                     tags:@{@"op": [CSTagConstraint present]} error:&error];
    XCTAssertNotNil(made, @"%@", error);
    XCTAssertEqualObjects(made, [CSCapUrn fromString:@"cap:op;out=media:record" error:nil]);

    CSCapUrn *fromTags = [CSCapUrn fromTags:@{@"op": [CSTagConstraint present],
                                              @"in": [CSTagConstraint present],
                                              @"out": [CSTagConstraint present]} error:&error];
    XCTAssertNotNil(fromTags, @"%@", error);
    XCTAssertEqualObjects(fromTags, [CSCapUrn fromString:@"cap:in=*;op;out=*" error:nil]);

    error = nil;
    XCTAssertNil([CSCapUrn fromInSpec:@"" outSpec:@"media:record" effect:@"declared"
                                 tags:@{@"op": [CSTagConstraint present]} error:&error]);
    XCTAssertEqual(error.code, CSCapUrnErrorInvalidInSpec);

    error = nil;
    NSDictionary<NSString *, CSTagConstraint *> *namingIn = @{@"op": [CSTagConstraint present],
                                                              @"in": [CSTagConstraint exact:@"media:pdf"]};
    XCTAssertNil([CSCapUrn fromInSpec:@"media:pdf" outSpec:@"media:record" effect:@"declared"
                                 tags:namingIn error:&error]);
    XCTAssertEqual(error.code, CSCapUrnErrorInvalidTagFormat);
}

// TEST6760: A quoted * in a direction tag and a quoted ? as the effect are literal values, which a cap refuses
- (void)test6760_quotedStructuralSigilsAreLiteral {
    NSError *error = nil;
    XCTAssertNil([CSCapUrn fromString:@"cap:in=\"*\";op" error:&error]);
    XCTAssertEqual(error.code, CSCapUrnErrorInvalidInSpec);
    error = nil;
    XCTAssertNil([CSCapUrn fromString:@"cap:effect=\"?\";op" error:&error]);
    XCTAssertEqual(error.code, CSCapUrnErrorInvalidEffect);
    // Unquoted, they are the marker and the unconstrained effect.
    XCTAssertEqualObjects([[CSCapUrn fromString:@"cap:in=*;op" error:nil] getInSpec], @"media:");
    XCTAssertEqual([[CSCapUrn fromString:@"cap:effect=?;op" error:nil] effect], CSCapEffectAny);
}

// TEST6761: A missing direction and a direction that is no media URN say what the validation rules say
- (void)test6761_cu1Cu2Messages {
    NSError *error = nil;
    XCTAssertNil([[[CSCapUrnBuilder builder] outSpec:@"media:"] build:&error]);
    XCTAssertEqualObjects(error.localizedDescription, @"Cap URN requires 'in' tag");
    error = nil;
    XCTAssertNil([[[CSCapUrnBuilder builder] inSpec:@"media:"] build:&error]);
    XCTAssertEqualObjects(error.localizedDescription, @"Cap URN requires 'out' tag");

    error = nil;
    XCTAssertNil([CSCapUrn fromString:@"cap:in=invalid;op" error:&error]);
    XCTAssertEqualObjects(error.localizedDescription, @"Invalid 'in' media URN: invalid. Must start with 'media:' or be '*'");
    error = nil;
    XCTAssertNil([CSCapUrn fromString:@"cap:in=\"media:void;x\";op" error:&error]);
    XCTAssertTrue([error.localizedDescription hasPrefix:@"Invalid 'in' media URN: media:void;x: "], @"%@", error.localizedDescription);
    error = nil;
    XCTAssertNil([CSCapUrn fromString:@"cap:op;out=invalid" error:&error]);
    XCTAssertEqualObjects(error.localizedDescription, @"Invalid 'out' media URN: invalid. Must start with 'media:' or be '*'");
}

// TEST6762: Every surface form the cap URN docs give canonicalizes to the canonical form they give, which reads back as itself
- (void)test6762_documentedCanonicalForms {
    NSArray<NSArray<NSString *> *> *pairs = @[
        @[@"cap:test", @"cap:test"],
        @[@"cap:in=media:;test;out=media:", @"cap:test"],
        @[@"cap:in=*;test;out=*", @"cap:test"],
        @[@"cap:in=media:pdf;extract;out=media:record", @"cap:extract;in=media:pdf;out=media:record"],
        @[@"cap:in=media:;out=media:;effect=none", @"cap:effect=none"],
        @[@"cap:effect=none", @"cap:effect=none"],
        @[@"cap:extract;in=\"media:document;ext=pdf\";out=media:record", @"cap:extract;in=\"media:document;ext=pdf\";out=media:record"],
        @[@"cap:in=\"media:enc=utf8\";out=\"media:enc=utf8;fmt=json;record\";prompt", @"cap:in=\"media:enc=utf8\";out=\"media:enc=utf8;fmt=json;record\";prompt"],
        @[@"cap:in=media:;out=media:;transform", @"cap:transform"],
        @[@"cap:in=\"media:document;ext=pdf\";extract;out=\"media:record\"", @"cap:extract;in=\"media:document;ext=pdf\";out=media:record"],
        @[@"cap:in=media:;generate;out=\"media:enc=utf8\"", @"cap:generate;out=\"media:enc=utf8\""],
    ];
    for (NSArray<NSString *> *pair in pairs) {
        NSError *error = nil;
        CSCapUrn *cap = [CSCapUrn fromString:pair[0] error:&error];
        XCTAssertNotNil(cap, @"%@: %@", pair[0], error);
        XCTAssertEqualObjects([cap toString], pair[1], @"%@", pair[0]);
        XCTAssertEqualObjects([CSCapUrn fromString:pair[1] error:nil], cap, @"%@ reads back", pair[1]);
    }

    NSError *error = nil;
    XCTAssertNil([CSCapUrn fromString:@"cap:effect=none;in=\"media:document;ext=pdf\";out=\"media:enc=utf8\"" error:&error]);
    XCTAssertEqual(error.code, CSCapUrnErrorIllegalDeclaration);

    // The accessor example: the direction specs and the kind.
    CSCapUrn *cap = [CSCapUrn fromString:@"cap:extract;in=\"media:document;ext=pdf\";out=media:record" error:nil];
    XCTAssertEqualObjects([cap getInSpec], @"media:document;ext=pdf");
    XCTAssertEqualObjects([cap getOutSpec], @"media:record");
    XCTAssertTrue([cap hasMarkerTag:@"extract"]);
    XCTAssertEqual([cap kind], CSCapKindTransform);
}

// TEST6763: The ranking docs' worked examples hold: each candidate's specificity, that it serves the request, the order find_all_matches gives and the choice select makes
- (void)test6763_documentedRankingExamples {
    CSCapUrn *(^p)(NSString *) = ^CSCapUrn *(NSString *s) {
        NSError *error = nil;
        CSCapUrn *cap = [CSCapUrn fromString:s error:&error];
        XCTAssertNotNil(cap, @"%@: %@", s, error);
        return cap;
    };

    // Exact match preferred.
    CSCapUrn *request = p(@"cap:extract;in=media:pdf;out=media:record");
    CSCapUrn *a = p(@"cap:extract;in=media:pdf;out=media:record");
    CSCapUrn *b = p(@"cap:extract;in=media:pdf;out=media:record;v=2");
    CSCapUrn *c = p(@"cap:extract;out=media:record");
    XCTAssertEqual(request.specificity, 20202u);
    XCTAssertEqual(a.specificity, 20202u);
    XCTAssertEqual(b.specificity, 20206u);
    XCTAssertEqual(c.specificity, 20002u);
    NSArray<CSCapUrn *> *caps = @[c, b, a];
    for (CSCapUrn *cap in caps) XCTAssertTrue([cap isDispatchable:request], @"%@", cap);
    NSArray<CSCapUrn *> *all = [CSCapMatcher findAllMatchesInCaps:caps forRequest:request];
    XCTAssertEqual(all.count, 3u);
    XCTAssertTrue(all[0] == a && all[1] == b && all[2] == c);
    XCTAssertEqual([CSCapUrn selectFromCandidates:caps forRequest:request], 2u);

    // Refinement when no exact match.
    request = p(@"cap:convert;in=media:image;out=media:image");
    a = p(@"cap:convert;in=media:image;out=\"media:ext=png;image\"");
    b = p(@"cap:convert;in=media:image;out=\"media:ext=jpeg;image\"");
    c = p(@"cap:convert;in=media:image;out=media:image");
    XCTAssertEqual(request.specificity, 20202u);
    XCTAssertEqual(a.specificity, 60202u);
    XCTAssertEqual(b.specificity, 60202u);
    XCTAssertEqual(c.specificity, 20202u);
    caps = @[a, b, c];
    for (CSCapUrn *cap in caps) XCTAssertTrue([cap isDispatchable:request], @"%@", cap);
    XCTAssertFalse([p(@"cap:convert;in=media:pdf;out=media:image") isDispatchable:request],
        @"a cap that takes only PDFs does not serve a request that sends any image");
    all = [CSCapMatcher findAllMatchesInCaps:caps forRequest:request];
    XCTAssertEqual(all.count, 3u);
    XCTAssertTrue(all[0] == c && all[1] == a && all[2] == b);
    XCTAssertEqual([CSCapUrn selectFromCandidates:caps forRequest:request], 2u);
    // Without C, A and B tie, and the first in the list is chosen.
    NSArray<CSCapUrn *> *aThenB = @[a, b];
    NSArray<CSCapUrn *> *bThenA = @[b, a];
    XCTAssertEqual([CSCapUrn selectFromCandidates:aThenB forRequest:request], 0u);
    XCTAssertEqual([CSCapUrn selectFromCandidates:bThenA forRequest:request], 0u);

    // Fallback only.
    request = p(@"cap:extract;format=json;in=\"media:pdf;v=2.0\";out=media:record");
    a = p(@"cap:extract;format=json;in=media:pdf;out=media:record");
    b = p(@"cap:extract;format=json;out=media:record");
    XCTAssertEqual(request.specificity, 20606u);
    XCTAssertEqual(a.specificity, 20206u);
    XCTAssertEqual(b.specificity, 20006u);
    caps = @[b, a];
    for (CSCapUrn *cap in caps) XCTAssertTrue([cap isDispatchable:request], @"%@", cap);
    all = [CSCapMatcher findAllMatchesInCaps:caps forRequest:request];
    XCTAssertEqual(all.count, 2u);
    XCTAssertTrue(all[0] == a && all[1] == b);
    XCTAssertEqual([CSCapUrn selectFromCandidates:caps forRequest:request], 1u);
}

// TEST7460: every capdag library reads the standard cap URNs capdag-go
// writes: each one its fixture holds parses as a cap URN
- (void)test7460_everyLibraryReadsTheStandardCapUrnsGoWrites {
    NSString *path = [NSString stringWithUTF8String:__FILE__];
    path = [[[path stringByDeletingLastPathComponent] stringByDeletingLastPathComponent]
            stringByAppendingPathComponent:@"Fixtures/standard_caps/go.json"];
    NSData *raw = [NSData dataWithContentsOfFile:path];
    XCTAssertNotNil(raw, @"the fixture is at %@", path);
    NSError *error = nil;
    NSDictionary<NSString *, NSString *> *held = [NSJSONSerialization JSONObjectWithData:raw options:0 error:&error];
    XCTAssertNotNil(held, @"the fixture is JSON: %@", error);
    XCTAssertGreaterThan(held.count, 0u, @"the fixture holds the standard caps capdag-go writes");
    for (NSString *name in held) {
        NSError *parseError = nil;
        CSCapUrn *parsed = [CSCapUrn fromString:held[name] error:&parseError];
        XCTAssertNotNil(parsed, @"the standard cap %@ parses: %@: %@", name, held[name], parseError);
    }
}

@end
