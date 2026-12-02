//
//  CSMediaUrnTests.m
//  Tests for CSMediaUrn lub and predicates
//  NOTE: withList/withoutList removed — list tag is semantic, shape uses is_sequence.
//

#import <XCTest/XCTest.h>
#import "CapDAG.h"
@import TaggedUrn;

@interface CSMediaUrnTests : XCTestCase
@end

@implementation CSMediaUrnTests

#pragma mark - Least Upper Bound (LUB)

// TEST852: LUB of identical URNs returns the same URN
- (void)test852_lub_identical {
    NSError *error;
    CSMediaUrn *pdf = [CSMediaUrn fromString:@"media:document;ext=pdf" error:&error];
    XCTAssertNotNil(pdf);
    CSMediaUrn *lub = [CSMediaUrn lub:@[pdf, pdf]];
    XCTAssertTrue([lub isEquivalentTo:pdf]);
}

// TEST853: LUB keeps a shared key with differing values as the set of them: both inputs
// HAVE an ext (pdf vs png), so the bound is media:ext=pdf|png, which generic caps like
// in="media:ext" accept — not the trivial media:. The image marker is only on one side.
- (void)test853_lub_shared_key_keeps_the_values {
    NSError *error;
    CSMediaUrn *pdf = [CSMediaUrn fromString:@"media:document;ext=pdf" error:&error];
    CSMediaUrn *png = [CSMediaUrn fromString:@"media:ext=png;image" error:&error];
    XCTAssertNotNil(pdf);
    XCTAssertNotNil(png);
    CSMediaUrn *lub = [CSMediaUrn lub:@[pdf, png]];
    XCTAssertEqualObjects([lub toString], @"media:ext=pdf|png");
    CSMediaUrn *anyExt = [CSMediaUrn fromString:@"media:ext" error:&error];
    XCTAssertNotNil(anyExt);
    XCTAssertTrue([lub conformsTo:anyExt]);
    XCTAssertTrue([pdf conformsTo:lub]);
    XCTAssertTrue([png conformsTo:lub]);
}

// TEST854: LUB keeps common tags, drops differing ones. Both inputs are UTF-8 text
// (shared enc=utf8) but differ in structure (list vs record).
- (void)test854_lub_partial_overlap {
    NSError *error;
    CSMediaUrn *textList = [CSMediaUrn fromString:@"media:enc=utf8;list" error:&error];
    CSMediaUrn *textRecord = [CSMediaUrn fromString:@"media:enc=utf8;record" error:&error];
    XCTAssertNotNil(textList);
    XCTAssertNotNil(textRecord);
    CSMediaUrn *lub = [CSMediaUrn lub:@[textList, textRecord]];
    CSMediaUrn *expected = [CSMediaUrn fromString:@"media:enc=utf8" error:&error];
    XCTAssertNotNil(expected);
    XCTAssertTrue([lub isEquivalentTo:expected],
        @"LUB should be media:enc=utf8 but got %@", [lub toString]);
}

// TEST855: LUB of list and non-list drops list tag
- (void)test855_lub_list_vs_scalar {
    NSError *error;
    CSMediaUrn *jsonList = [CSMediaUrn fromString:@"media:enc=utf8;fmt=json;list" error:&error];
    CSMediaUrn *jsonScalar = [CSMediaUrn fromString:@"media:enc=utf8;fmt=json" error:&error];
    XCTAssertNotNil(jsonList);
    XCTAssertNotNil(jsonScalar);
    CSMediaUrn *lub = [CSMediaUrn lub:@[jsonList, jsonScalar]];
    CSMediaUrn *expected = [CSMediaUrn fromString:@"media:enc=utf8;fmt=json" error:&error];
    XCTAssertNotNil(expected);
    XCTAssertTrue([lub isEquivalentTo:expected],
        @"LUB should drop list tag, got %@", [lub toString]);
}

// TEST856: LUB of empty input returns universal type
- (void)test856_lub_empty {
    NSError *error;
    CSMediaUrn *lub = [CSMediaUrn lub:@[]];
    CSMediaUrn *universal = [CSMediaUrn fromString:@"media:" error:&error];
    XCTAssertNotNil(universal);
    XCTAssertTrue([lub isEquivalentTo:universal]);
}

// TEST857: LUB of single input returns that input
- (void)test857_lub_single {
    NSError *error;
    CSMediaUrn *pdf = [CSMediaUrn fromString:@"media:document;ext=pdf" error:&error];
    XCTAssertNotNil(pdf);
    CSMediaUrn *lub = [CSMediaUrn lub:@[pdf]];
    XCTAssertTrue([lub isEquivalentTo:pdf]);
}

// TEST858: LUB with three+ inputs narrows correctly
- (void)test858_lub_three_inputs {
    NSError *error;
    CSMediaUrn *a = [CSMediaUrn fromString:@"media:enc=utf8;fmt=json;list;record" error:&error];
    CSMediaUrn *b = [CSMediaUrn fromString:@"media:enc=utf8;fmt=csv;list;record" error:&error];
    CSMediaUrn *c = [CSMediaUrn fromString:@"media:enc=utf8;fmt=ndjson;list" error:&error];
    XCTAssertNotNil(a);
    XCTAssertNotNil(b);
    XCTAssertNotNil(c);
    CSMediaUrn *lub = [CSMediaUrn lub:@[a, b, c]];
    // All three are UTF-8 lists and all three HAVE a fmt (json/csv/ndjson — differing
    // values → one of them); record is on a and b only → dropped.
    XCTAssertEqualObjects([lub toString], @"media:enc=utf8;fmt=csv|json|ndjson;list");
    XCTAssertTrue([a conformsTo:lub]);
    XCTAssertTrue([b conformsTo:lub]);
    XCTAssertTrue([c conformsTo:lub]);
}

// TEST859: LUB with valued tags (non-marker) that differ keeps both values
- (void)test859_lub_valued_tags {
    NSError *error;
    CSMediaUrn *v1 = [CSMediaUrn fromString:@"media:ext=png;image" error:&error];
    CSMediaUrn *v2 = [CSMediaUrn fromString:@"media:ext=jpeg;image" error:&error];
    XCTAssertNotNil(v1);
    XCTAssertNotNil(v2);
    CSMediaUrn *lub = [CSMediaUrn lub:@[v1, v2]];
    XCTAssertEqualObjects([lub toString], @"media:ext=jpeg|png;image");
}

#pragma mark - Shapes and bookends

/// The canonical texts of media URNs, sorted.
static NSArray<NSString *> *CSMediaTexts(NSArray<CSMediaUrn *> *urns) {
    NSMutableArray<NSString *> *texts = [NSMutableArray arrayWithCapacity:urns.count];
    for (CSMediaUrn *urn in urns) [texts addObject:[urn toString]];
    return [texts sortedArrayUsingSelector:@selector(compare:)];
}

// TEST7231: a media type splits into the shapes it may have — absence apart from presence,
// each value of a set apart — and ends on the bookends those shapes are, read complete; one
// shape that is no bookend ends it on none.
- (void)test7231_aMediaTypeSplitsIntoItsShapesAndEndsOnTheirBookends {
    NSError *error = nil;
    CSMediaUrn *maybeList = [CSMediaUrn fromString:@"media:enc=utf8;fmt=json;?list" error:&error];
    XCTAssertNotNil(maybeList, @"%@", error);
    XCTAssertEqualObjects(CSMediaTexts([maybeList splits]),
                          (@[@"media:enc=utf8;fmt=json;!list", @"media:enc=utf8;fmt=json;list"]),
                          @"absence apart from presence");
    CSMediaUrn *images = [CSMediaUrn fromString:@"media:ext=jpeg|png;image" error:&error];
    XCTAssertNotNil(images, @"%@", error);
    XCTAssertEqualObjects(CSMediaTexts([images splits]),
                          (@[@"media:ext=jpeg;image", @"media:ext=png;image"]),
                          @"each value of the set apart");

    CSMediaUrn *saved = [CSMediaUrn fromString:@"media:enc=utf8;ext=json;fmt=json;?list;?record" error:&error];
    XCTAssertNotNil(saved, @"%@", error);
    NSMutableArray<CSMediaUrn *> *files = [NSMutableArray array];
    for (NSString *text in @[@"media:enc=utf8;ext=json;fmt=json",
                             @"media:enc=utf8;ext=json;fmt=json;list",
                             @"media:enc=utf8;ext=json;fmt=json;record",
                             @"media:enc=utf8;ext=json;fmt=json;list;record"]) {
        CSMediaUrn *file = [CSMediaUrn fromString:text error:&error];
        XCTAssertNotNil(file, @"%@", error);
        [files addObject:file];
    }
    NSArray<CSMediaUrn *> *ends = [saved endsOn:files];
    XCTAssertNotNil(ends, @"every shape is one of the bookends");
    XCTAssertEqualObjects(CSMediaTexts(ends), CSMediaTexts(files), @"one bookend for each shape");
    XCTAssertNil([saved endsOn:[files subarrayWithRange:NSMakeRange(1, files.count - 1)]],
                 @"without a file type for JSON that is neither a list nor a record, one shape is no bookend");
}

#pragma mark - Parsing & Prefix

// TEST060: Test wrong prefix fails with InvalidPrefix error showing expected and actual prefix
- (void)test060_wrong_prefix_fails {
    NSError *error;
    CSMediaUrn *result = [CSMediaUrn fromString:@"cap:string" error:&error];
    XCTAssertNil(result);
    XCTAssertNotNil(error);
    XCTAssertEqual(error.code, CSMediaUrnErrorInvalidPrefix);
}

#pragma mark - Predicates

// TEST061: REMOVED — the binary/text distinction no longer exists in the
// vocabulary (isBinary was deleted from CSMediaUrn; everything is bytes).
// Encoding is now expressed by the orthogonal `enc=` tag, exercised by
// test067 (get_tag("enc")). No replacement assertion is meaningful here.

// TEST062: Test is_record returns true when record marker tag is present indicating key-value structure
- (void)test062_is_record {
    NSError *e;
    XCTAssertTrue([[CSMediaUrn fromString:CSMediaObject error:&e] isRecord]);
    XCTAssertTrue([[CSMediaUrn fromString:@"media:custom;record" error:&e] isRecord]);
    XCTAssertTrue([[CSMediaUrn fromString:CSMediaJson error:&e] isRecord]);
    // Without record marker
    XCTAssertFalse([[CSMediaUrn fromString:@"media:enc=utf8" error:&e] isRecord]);
    XCTAssertFalse([[CSMediaUrn fromString:CSMediaString error:&e] isRecord]);
    XCTAssertFalse([[CSMediaUrn fromString:CSMediaStringList error:&e] isRecord]);
}

// TEST063: Test is_scalar returns true when list marker tag is absent (scalar is default)
- (void)test063_is_scalar {
    NSError *e;
    XCTAssertTrue([[CSMediaUrn fromString:CSMediaString error:&e] isScalar]);
    XCTAssertTrue([[CSMediaUrn fromString:CSMediaInteger error:&e] isScalar]);
    XCTAssertTrue([[CSMediaUrn fromString:CSMediaNumber error:&e] isScalar]);
    XCTAssertTrue([[CSMediaUrn fromString:CSMediaBoolean error:&e] isScalar]);
    XCTAssertTrue([[CSMediaUrn fromString:CSMediaObject error:&e] isScalar]);
    XCTAssertTrue([[CSMediaUrn fromString:@"media:enc=utf8" error:&e] isScalar]);
    // With list marker
    XCTAssertFalse([[CSMediaUrn fromString:CSMediaStringList error:&e] isScalar]);
    XCTAssertFalse([[CSMediaUrn fromString:CSMediaObjectList error:&e] isScalar]);
}

// TEST064: Test is_list returns true when list marker tag is present indicating ordered collection
- (void)test064_is_list {
    NSError *e;
    XCTAssertTrue([[CSMediaUrn fromString:CSMediaStringList error:&e] isList]);
    XCTAssertTrue([[CSMediaUrn fromString:CSMediaIntegerList error:&e] isList]);
    XCTAssertTrue([[CSMediaUrn fromString:CSMediaObjectList error:&e] isList]);
    XCTAssertTrue([[CSMediaUrn fromString:@"media:custom;list" error:&e] isList]);
    // Without list marker
    XCTAssertFalse([[CSMediaUrn fromString:CSMediaString error:&e] isList]);
    XCTAssertFalse([[CSMediaUrn fromString:CSMediaObject error:&e] isList]);
}

// TEST065: Test is_opaque returns true when record marker is absent (opaque is default)
- (void)test065_is_opaque {
    NSError *e;
    XCTAssertTrue([[CSMediaUrn fromString:CSMediaString error:&e] isOpaque]);
    XCTAssertTrue([[CSMediaUrn fromString:CSMediaStringList error:&e] isOpaque]);
    XCTAssertTrue([[CSMediaUrn fromString:CSMediaPdf error:&e] isOpaque]);
    XCTAssertTrue([[CSMediaUrn fromString:@"media:enc=utf8" error:&e] isOpaque]);
    // With record marker
    XCTAssertFalse([[CSMediaUrn fromString:CSMediaObject error:&e] isOpaque]);
    XCTAssertFalse([[CSMediaUrn fromString:CSMediaJson error:&e] isOpaque]);
    XCTAssertFalse([[CSMediaUrn fromString:CSMediaObjectList error:&e] isOpaque]);
}

// TEST066: Test is_json returns true only when json marker tag is present for JSON representation
- (void)test066_is_json {
    NSError *e;
    XCTAssertTrue([[CSMediaUrn fromString:CSMediaJson error:&e] isJson]);
    XCTAssertTrue([[CSMediaUrn fromString:@"media:custom;enc=utf8;fmt=json" error:&e] isJson]);
    // record alone does not mean JSON
    XCTAssertFalse([[CSMediaUrn fromString:CSMediaObject error:&e] isJson]);
    XCTAssertFalse([[CSMediaUrn fromString:@"media:enc=utf8" error:&e] isJson]);
}

// TEST067: A media is characters iff it declares an encoding (`enc=`). Every textual value carries it — free text and the textual serializations alike (a JSON record is UTF-8) — while a boolean, a number, an image and the top type do not. What a text is for is `text`'s to say (TEST1973), never enc's.
- (void)test067_is_text {
    NSError *e;
    // Has enc= → characters
    XCTAssertNotNil([[CSMediaUrn fromString:CSMediaString error:&e] getTag:@"enc"]);   // media:enc=utf8
    XCTAssertEqualObjects([[CSMediaUrn fromString:CSMediaJson error:&e] exactValue:@"enc"], @"utf8", @"a JSON record is UTF-8");
    // No enc= → not characters
    XCTAssertNil([[CSMediaUrn fromString:CSMediaBoolean error:&e] getTag:@"enc"]);     // media:bool — its own kind
    XCTAssertNil([[CSMediaUrn fromString:CSMediaInteger error:&e] getTag:@"enc"]);     // media:integer;numeric
    XCTAssertNil([[CSMediaUrn fromString:CSMediaIdentity error:&e] getTag:@"enc"]);    // media:
    XCTAssertNil([[CSMediaUrn fromString:CSMediaPng error:&e] getTag:@"enc"]);         // media:ext=png;image
    XCTAssertNil([[CSMediaUrn fromString:CSMediaObject error:&e] getTag:@"enc"]);      // media:record
}

// TEST1973: Prose is UTF-8 text written to be read. Every prose file type, a document page and the kinds of prose conform to MEDIA_PLAIN_TEXT; a bare UTF-8 string, markup, serialized data and pip requirements do not. Every textual value — prose and the textual serializations alike — is a UTF-8 string and conforms to MEDIA_STRING.
- (void)test1973_plain_text_and_utf8_strings {
    NSError *e;
    CSMediaUrn *plain = [CSMediaUrn fromString:CSMediaPlainText error:&e];
    CSMediaUrn *string = [CSMediaUrn fromString:CSMediaString error:&e];
    XCTAssertNotNil(plain);
    XCTAssertNotNil(string);
    for (NSString *urn in @[CSMediaTxt, CSMediaMd, CSMediaRst, CSMediaLog, CSMediaTextablePage,
                            @"media:enc=utf8;text=prose;text-kind=digitized",
                            @"media:enc=utf8;text=prose;text-kind=image-description"]) {
        XCTAssertTrue([[CSMediaUrn fromString:urn error:&e] conformsTo:plain], @"%@ is prose", urn);
    }
    for (NSString *urn in @[CSMediaString, CSMediaHtml, CSMediaJson, CSMediaYaml, CSMediaCsv, @"media:code;enc=utf8;python",
                            @"media:enc=utf8;ext=txt;text=pip-requirements"]) {
        XCTAssertFalse([[CSMediaUrn fromString:urn error:&e] conformsTo:plain], @"%@ is not prose", urn);
    }
    for (NSString *urn in @[CSMediaPlainText, CSMediaTxt, CSMediaHtml, CSMediaJson, CSMediaJsonList, CSMediaYaml, CSMediaCsv]) {
        XCTAssertTrue([[CSMediaUrn fromString:urn error:&e] conformsTo:string], @"%@ is a UTF-8 string", urn);
    }
    for (NSString *urn in @[CSMediaBoolean, CSMediaInteger, CSMediaPng, CSMediaObject]) {
        XCTAssertFalse([[CSMediaUrn fromString:urn error:&e] conformsTo:string], @"%@ is not characters", urn);
    }
}

// TEST068: is_void is true only for the void marker: media:void; not media:!void (must not be void), media:?void (unconstrained), a URN with no void tag, or media:
- (void)test068_is_void {
    NSError *e = nil;
    XCTAssertTrue([[CSMediaUrn fromString:CSMediaVoid error:&e] isVoid]);
    for (NSString *s in @[@"media:!void", @"media:?void", @"media:string", @"media:"]) {
        CSMediaUrn *urn = [CSMediaUrn fromString:s error:&e];
        XCTAssertNotNil(urn, @"%@: %@", s, e);
        XCTAssertFalse([urn isVoid], @"%@", s);
    }
}

// TEST546: is_image returns true only when image marker tag is present; a format conforms to its own medium and to no other
- (void)test546_is_image {
    NSError *e;
    XCTAssertTrue([[CSMediaUrn fromString:CSMediaPng error:&e] isImage]);
    XCTAssertTrue([[CSMediaUrn fromString:@"media:ext=jpg;image" error:&e] isImage]);
    XCTAssertTrue([[CSMediaUrn fromString:@"media:ext=jpg;image" error:&e] isImage]);
    XCTAssertFalse([[CSMediaUrn fromString:CSMediaPdf error:&e] isImage]);
    XCTAssertFalse([[CSMediaUrn fromString:CSMediaString error:&e] isImage]);
    XCTAssertFalse([[CSMediaUrn fromString:CSMediaAudio error:&e] isImage]);
    XCTAssertFalse([[CSMediaUrn fromString:CSMediaVideo error:&e] isImage]);

    // The medium itself, and what its formats are to it.
    CSMediaUrn *image = [CSMediaUrn fromString:CSMediaImage error:&e];
    CSMediaUrn *document = [CSMediaUrn fromString:CSMediaDocument error:&e];
    CSMediaUrn *png = [CSMediaUrn fromString:CSMediaPng error:&e];
    CSMediaUrn *pdf = [CSMediaUrn fromString:CSMediaPdf error:&e];
    XCTAssertNotNil(image);
    XCTAssertNotNil(document);
    XCTAssertTrue([image isImage]);
    XCTAssertFalse([document isImage]);
    XCTAssertTrue([png conformsTo:image]);
    XCTAssertTrue([pdf conformsTo:document]);
    XCTAssertFalse([png conformsTo:document]);
    XCTAssertFalse([pdf conformsTo:image]);
    // The medium is wider than any one format of it.
    XCTAssertFalse([image conformsTo:png]);
}

// TEST547: is_audio returns true only when audio marker tag is present
- (void)test547_is_audio {
    NSError *e;
    XCTAssertTrue([[CSMediaUrn fromString:CSMediaAudio error:&e] isAudio]);
    XCTAssertTrue([[CSMediaUrn fromString:CSMediaWav error:&e] isAudio]);
    XCTAssertTrue([[CSMediaUrn fromString:@"media:audio;ext=mp3" error:&e] isAudio]);
    XCTAssertFalse([[CSMediaUrn fromString:CSMediaVideo error:&e] isAudio]);
    XCTAssertFalse([[CSMediaUrn fromString:CSMediaPng error:&e] isAudio]);
    XCTAssertFalse([[CSMediaUrn fromString:CSMediaString error:&e] isAudio]);
}

// TEST548: is_video returns true only when video marker tag is present
- (void)test548_is_video {
    NSError *e;
    XCTAssertTrue([[CSMediaUrn fromString:CSMediaVideo error:&e] isVideo]);
    XCTAssertTrue([[CSMediaUrn fromString:@"media:ext=mp4;video" error:&e] isVideo]);
    XCTAssertFalse([[CSMediaUrn fromString:CSMediaAudio error:&e] isVideo]);
    XCTAssertFalse([[CSMediaUrn fromString:CSMediaPng error:&e] isVideo]);
    XCTAssertFalse([[CSMediaUrn fromString:CSMediaString error:&e] isVideo]);
}

// TEST549: is_numeric returns true only when numeric marker tag is present
- (void)test549_is_numeric {
    NSError *e;
    XCTAssertTrue([[CSMediaUrn fromString:CSMediaInteger error:&e] isNumeric]);
    XCTAssertTrue([[CSMediaUrn fromString:CSMediaNumber error:&e] isNumeric]);
    XCTAssertTrue([[CSMediaUrn fromString:CSMediaIntegerList error:&e] isNumeric]);
    XCTAssertTrue([[CSMediaUrn fromString:CSMediaNumberList error:&e] isNumeric]);
    XCTAssertFalse([[CSMediaUrn fromString:CSMediaString error:&e] isNumeric]);
    XCTAssertFalse([[CSMediaUrn fromString:CSMediaBoolean error:&e] isNumeric]);
    XCTAssertFalse([[CSMediaUrn fromString:CSMediaIdentity error:&e] isNumeric]);
}

// TEST550: is_bool returns true only when bool marker tag is present
- (void)test550_is_bool {
    NSError *e;
    XCTAssertTrue([[CSMediaUrn fromString:CSMediaBoolean error:&e] isBool]);
    XCTAssertTrue([[CSMediaUrn fromString:CSMediaBooleanList error:&e] isBool]);
    // CSMediaDecision is now a JSON record, not a bool type
    XCTAssertFalse([[CSMediaUrn fromString:CSMediaDecision error:&e] isBool]);
    XCTAssertFalse([[CSMediaUrn fromString:CSMediaString error:&e] isBool]);
    XCTAssertFalse([[CSMediaUrn fromString:CSMediaInteger error:&e] isBool]);
    XCTAssertFalse([[CSMediaUrn fromString:CSMediaIdentity error:&e] isBool]);
}

// TEST551: is_file_path returns true for the single file-path media URN, false for everything else. There is no "array" variant — cardinality is carried by is_sequence on the wire, not by URN tags.
- (void)test551_is_file_path {
    NSError *e;
    XCTAssertTrue([[CSMediaUrn fromString:CSMediaFilePath error:&e] isFilePath]);
    XCTAssertFalse([[CSMediaUrn fromString:CSMediaString error:&e] isFilePath]);
    XCTAssertFalse([[CSMediaUrn fromString:CSMediaIdentity error:&e] isFilePath]);
}

// TEST555: with_tag adds a tag and without_tag removes it
- (void)test555_with_tag_and_without_tag {
    NSError *e;
    CSMediaUrn *urn = [CSMediaUrn fromString:@"media:string" error:&e];
    XCTAssertNotNil(urn);
    CSMediaUrn *withExt = [urn withTag:@"ext" constraint:[CSTagConstraint exact:@"pdf"] error:nil];
    XCTAssertEqualObjects([withExt exactValue:@"ext"], @"pdf");
    // Original unchanged
    XCTAssertNil([urn getTag:@"ext"]);

    // Remove the tag
    CSMediaUrn *withoutExt = [withExt withoutTag:@"ext"];
    XCTAssertNil([withoutExt getTag:@"ext"]);
    // Removing non-existent tag is a no-op
    CSMediaUrn *same = [urn withoutTag:@"nonexistent"];
    XCTAssertTrue([same isEquivalentTo:urn]);
}

// TEST558: predicates are consistent with constants — every constant triggers exactly the expected predicates
- (void)test558_predicate_constant_consistency {
    NSError *e;
    CSMediaUrn *intUrn = [CSMediaUrn fromString:CSMediaInteger error:&e];
    XCTAssertTrue([intUrn isNumeric]);
    XCTAssertNil([intUrn getTag:@"enc"], @"media:integer;numeric carries no enc=");
    XCTAssertTrue([intUrn isScalar]);
    XCTAssertFalse([intUrn isBool]);
    XCTAssertFalse([intUrn isImage]);
    XCTAssertFalse([intUrn isList]);

    CSMediaUrn *boolUrn = [CSMediaUrn fromString:CSMediaBoolean error:&e];
    XCTAssertTrue([boolUrn isBool]);
    XCTAssertNil([boolUrn getTag:@"enc"], @"media:bool is its own kind, not text");
    XCTAssertTrue([boolUrn isScalar]);
    XCTAssertFalse([boolUrn isNumeric]);

    CSMediaUrn *jsonUrn = [CSMediaUrn fromString:CSMediaJson error:&e];
    XCTAssertTrue([jsonUrn isJson]);
    XCTAssertEqualObjects([jsonUrn exactValue:@"enc"], @"utf8", @"JSON is characters: MEDIA_JSON carries enc=utf8");
    XCTAssertTrue([jsonUrn isRecord]);
    XCTAssertTrue([jsonUrn isScalar], @"MEDIA_JSON is a scalar record (single object)");
    XCTAssertFalse([jsonUrn isList]);

    CSMediaUrn *voidUrn = [CSMediaUrn fromString:CSMediaVoid error:&e];
    XCTAssertTrue([voidUrn isVoid]);
    XCTAssertNil([voidUrn getTag:@"enc"], @"void carries no enc= tag");
    XCTAssertFalse([voidUrn isNumeric]);
}

#pragma mark - Roundtrip & Conformance

// TEST071: Test to_string roundtrip ensures serialization and deserialization preserve URN structure
- (void)test071_to_string_roundtrip {
    NSError *e;
    CSMediaUrn *urn = [CSMediaUrn fromString:@"media:string" error:&e];
    XCTAssertNotNil(urn);
    NSString *s = [urn toString];
    CSMediaUrn *urn2 = [CSMediaUrn fromString:s error:&e];
    XCTAssertNotNil(urn2);
    XCTAssertTrue([urn isEquivalentTo:urn2]);
}

// TEST072: Test all media URN constants parse successfully as valid media URNs
- (void)test072_constants_parse {
    NSError *e;
    XCTAssertNotNil([CSMediaUrn fromString:CSMediaVoid error:&e]);
    XCTAssertNotNil([CSMediaUrn fromString:CSMediaString error:&e]);
    XCTAssertNotNil([CSMediaUrn fromString:CSMediaInteger error:&e]);
    XCTAssertNotNil([CSMediaUrn fromString:CSMediaNumber error:&e]);
    XCTAssertNotNil([CSMediaUrn fromString:CSMediaBoolean error:&e]);
    XCTAssertNotNil([CSMediaUrn fromString:CSMediaObject error:&e]);
    XCTAssertNotNil([CSMediaUrn fromString:CSMediaIdentity error:&e]);
    XCTAssertNotNil([CSMediaUrn fromString:CSMediaList error:&e]);
    XCTAssertNotNil([CSMediaUrn fromString:CSMediaStringList error:&e]);
    XCTAssertNotNil([CSMediaUrn fromString:CSMediaIntegerList error:&e]);
    XCTAssertNotNil([CSMediaUrn fromString:CSMediaNumberList error:&e]);
    XCTAssertNotNil([CSMediaUrn fromString:CSMediaBooleanList error:&e]);
    XCTAssertNotNil([CSMediaUrn fromString:CSMediaObjectList error:&e]);
    XCTAssertNotNil([CSMediaUrn fromString:CSMediaPng error:&e]);
    XCTAssertNotNil([CSMediaUrn fromString:CSMediaAudio error:&e]);
    XCTAssertNotNil([CSMediaUrn fromString:CSMediaVideo error:&e]);
    XCTAssertNotNil([CSMediaUrn fromString:CSMediaPdf error:&e]);
    XCTAssertNotNil([CSMediaUrn fromString:CSMediaEpub error:&e]);
    XCTAssertNotNil([CSMediaUrn fromString:CSMediaMd error:&e]);
    XCTAssertNotNil([CSMediaUrn fromString:CSMediaTxt error:&e]);
    XCTAssertNotNil([CSMediaUrn fromString:CSMediaRst error:&e]);
    XCTAssertNotNil([CSMediaUrn fromString:CSMediaLog error:&e]);
    XCTAssertNotNil([CSMediaUrn fromString:CSMediaHtml error:&e]);
    XCTAssertNotNil([CSMediaUrn fromString:CSMediaXml error:&e]);
    XCTAssertNotNil([CSMediaUrn fromString:CSMediaJson error:&e]);
    XCTAssertNotNil([CSMediaUrn fromString:CSMediaYaml error:&e]);
}

// TEST074: Test media URN conforms_to using tagged URN semantics with specific and generic requirements
- (void)test074_media_urn_matching {
    NSError *e;
    // CSMediaPdf is now "media:document;ext=pdf" — the request must also use the ext= form.
    CSMediaUrn *pdfListing = [CSMediaUrn fromString:CSMediaPdf error:&e];
    CSMediaUrn *pdfReq = [CSMediaUrn fromString:@"media:document;ext=pdf" error:&e];
    XCTAssertTrue([pdfListing conformsTo:pdfReq]);

    // CSMediaMd is now "media:enc=utf8;ext=md;text=prose" — request with just ext=md tag.
    CSMediaUrn *mdListing = [CSMediaUrn fromString:CSMediaMd error:&e];
    CSMediaUrn *mdReq = [CSMediaUrn fromString:@"media:ext=md;text=prose" error:&e];
    XCTAssertTrue([mdListing conformsTo:mdReq]);

    CSMediaUrn *strUrn = [CSMediaUrn fromString:CSMediaString error:&e];
    CSMediaUrn *strReq = [CSMediaUrn fromString:CSMediaString error:&e];
    XCTAssertTrue([strUrn conformsTo:strReq]);
}

// TEST075: Test accepts with implicit wildcards where handlers with fewer tags can handle more requests
- (void)test075_matching {
    NSError *e;
    CSMediaUrn *handler = [CSMediaUrn fromString:@"media:string" error:&e];
    CSMediaUrn *request = [CSMediaUrn fromString:@"media:string" error:&e];
    XCTAssertTrue([handler accepts:request]);

    CSMediaUrn *same = [CSMediaUrn fromString:@"media:string" error:&e];
    XCTAssertTrue([handler accepts:same]);
}

// TEST076: Test specificity increases with more tags for ranking conformance
- (void)test076_specificity {
    NSError *e;
    CSMediaUrn *urn1 = [CSMediaUrn fromString:@"media:string" error:&e];
    CSMediaUrn *urn2 = [CSMediaUrn fromString:@"media:enc=utf8" error:&e];
    CSMediaUrn *urn3 = [CSMediaUrn fromString:@"media:enc=utf8;numeric" error:&e];

    NSInteger s1 = [urn1 specificity];
    NSInteger s2 = [urn2 specificity];
    NSInteger s3 = [urn3 specificity];

    XCTAssertGreaterThanOrEqual(s2, s1);
    XCTAssertGreaterThanOrEqual(s3, s2);
}

// TEST078: conforms_to behavior between MEDIA_OBJECT and MEDIA_STRING
- (void)test078_object_does_not_conform_to_string {
    NSError *e;
    CSMediaUrn *strUrn = [CSMediaUrn fromString:CSMediaString error:&e];
    CSMediaUrn *objUrn = [CSMediaUrn fromString:CSMediaObject error:&e];

    XCTAssertTrue([strUrn conformsTo:strUrn], @"string conforms to string");
    XCTAssertTrue([objUrn conformsTo:objUrn], @"object conforms to object");
    XCTAssertFalse([objUrn conformsTo:strUrn],
        @"MEDIA_OBJECT should NOT conform to MEDIA_STRING (missing enc=utf8)");
}

// TEST304: Test MEDIA_AVAILABILITY_OUTPUT constant parses as valid media URN with correct tags
- (void)test304_media_availability_output_constant {
    NSError *e;
    CSMediaUrn *urn = [CSMediaUrn fromString:CSMediaAvailabilityOutput error:&e];
    XCTAssertNotNil(urn);
    XCTAssertEqualObjects([urn exactValue:@"fmt"], @"json", @"model-availability is a JSON record");
    XCTAssertEqualObjects([urn exactValue:@"enc"], @"utf8", @"a JSON record is UTF-8");
    XCTAssertNil([urn getTag:@"text"], @"a JSON record is not a text");
    XCTAssertTrue([urn isRecord], @"model-availability must have record marker");
    CSMediaUrn *reparsed = [CSMediaUrn fromString:[urn toString] error:&e];
    XCTAssertTrue([urn conformsTo:reparsed], @"roundtrip must conform to original");
}

// TEST305: Test MEDIA_PATH_OUTPUT constant parses as valid media URN with correct tags
- (void)test305_media_path_output_constant {
    NSError *e;
    CSMediaUrn *urn = [CSMediaUrn fromString:CSMediaPathOutput error:&e];
    XCTAssertNotNil(urn);
    XCTAssertEqualObjects([urn exactValue:@"fmt"], @"json", @"model-path is a JSON record");
    XCTAssertEqualObjects([urn exactValue:@"enc"], @"utf8", @"a JSON record is UTF-8");
    XCTAssertNil([urn getTag:@"text"], @"a JSON record is not a text");
    XCTAssertTrue([urn isRecord], @"model-path must have record marker");
    CSMediaUrn *reparsed = [CSMediaUrn fromString:[urn toString] error:&e];
    XCTAssertTrue([urn conformsTo:reparsed], @"roundtrip must conform to original");
}

// TEST306: Test MEDIA_AVAILABILITY_OUTPUT and MEDIA_PATH_OUTPUT are distinct URNs
- (void)test306_availability_and_path_output_distinct {
    NSError *e;
    XCTAssertFalse([CSMediaAvailabilityOutput isEqualToString:CSMediaPathOutput],
        @"availability and path output must be distinct media URNs");
    CSMediaUrn *avail = [CSMediaUrn fromString:CSMediaAvailabilityOutput error:&e];
    CSMediaUrn *path = [CSMediaUrn fromString:CSMediaPathOutput error:&e];
    XCTAssertFalse([avail conformsTo:path],
        @"availability must not conform to path");
}

// TEST1810: media:void is atomic — refinements are parse errors. Mirrored across every language port (Rust, Go, Python, Swift/ObjC, JS) under the SAME number. Any divergence is a wire-level inconsistency — the unit type's atomicity is part of the protocol's deepest layer, not a per-port detail. The bare `media:void` parses successfully; any combination with another tag (marker or key=value) MUST fail with VoidNotAtomic. This forecloses a fake taxonomy of unit values; reasons or labels for *why* void is used belong on the cap URN's non-directional tags or in cap args.
- (void)test1810_media_void_is_atomic {
    NSError *error = nil;

    // Bare void: must parse successfully.
    CSMediaUrn *bare = [CSMediaUrn fromString:@"media:void" error:&error];
    XCTAssertNotNil(bare, @"bare `media:void` must parse — it is the unit type");
    XCTAssertTrue([bare isVoid]);

    // Every refinement must fail with CSMediaUrnErrorVoidNotAtomic.
    NSArray<NSString *> *badInputs = @[
        @"media:void;text",
        @"media:void;pdf",
        @"media:void;audio",
        @"media:void;reason=warmup",
        @"media:void;heartbeat",
        @"media:void;manual",
        // Order must not matter — the parser canonicalizes tags.
        @"media:warmup;void",
        @"media:reason=foo;void",
    ];
    for (NSString *input in badInputs) {
        NSError *err = nil;
        CSMediaUrn *result = [CSMediaUrn fromString:input error:&err];
        XCTAssertNil(result, @"%@: expected parse error, got %@", input, [result description]);
        XCTAssertNotNil(err, @"%@: error must be populated", input);
        XCTAssertEqualObjects(err.domain, CSMediaUrnErrorDomain,
                              @"%@: wrong error domain", input);
        XCTAssertEqual(err.code, CSMediaUrnErrorVoidNotAtomic,
                       @"%@: expected CSMediaUrnErrorVoidNotAtomic, got code %ld (%@)",
                       input, (long)err.code, err.localizedDescription);
    }
}

// TEST1811: atomicity belongs to the void marker alone. media:void;enc=utf8 is refused with VoidNotAtomic, naming enc; media:!void;enc=utf8 (must not be void) and media:?void;enc=utf8 (void left open) name void without the marker, so each parses as an ordinary media URN that is not void.
- (void)test1811_void_atomicity_reads_the_marker {
    NSError *err = nil;
    XCTAssertNil([CSMediaUrn fromString:@"media:void;enc=utf8" error:&err]);
    XCTAssertEqualObjects(err.domain, CSMediaUrnErrorDomain);
    XCTAssertEqual(err.code, CSMediaUrnErrorVoidNotAtomic, @"%@", err.localizedDescription);
    XCTAssertTrue([err.localizedDescription containsString:@"extra tag(s): enc."], @"%@", err.localizedDescription);

    for (NSString *input in @[@"media:!void;enc=utf8", @"media:?void;enc=utf8"]) {
        NSError *e = nil;
        CSMediaUrn *urn = [CSMediaUrn fromString:input error:&e];
        XCTAssertNotNil(urn, @"%@ must parse: it does not say void (%@)", input, e);
        XCTAssertFalse([urn isVoid], @"%@ is not void", input);
        XCTAssertEqualObjects([urn exactValue:@"enc"], @"utf8", @"%@ keeps its other tags", input);
    }
}

// TEST1812: every marker predicate reads its marker, never the key's presence. For each marker x, the predicate is true for media:x and false for media:!x (must not have x) and media:?x (x left open); the negated predicates (is_scalar, is_opaque) are the reverse. The Objective-C library has no live-feed predicate.
- (void)test1812_marker_predicates_read_the_marker {
    NSDictionary<NSString *, BOOL (^)(CSMediaUrn *)> *predicates = @{
        @"list": ^BOOL(CSMediaUrn *u) { return [u isList]; },
        @"record": ^BOOL(CSMediaUrn *u) { return [u isRecord]; },
        @"image": ^BOOL(CSMediaUrn *u) { return [u isImage]; },
        @"audio": ^BOOL(CSMediaUrn *u) { return [u isAudio]; },
        @"video": ^BOOL(CSMediaUrn *u) { return [u isVideo]; },
        @"numeric": ^BOOL(CSMediaUrn *u) { return [u isNumeric]; },
        @"bool": ^BOOL(CSMediaUrn *u) { return [u isBool]; },
        @"void": ^BOOL(CSMediaUrn *u) { return [u isVoid]; },
        @"file-path": ^BOOL(CSMediaUrn *u) { return [u isFilePath]; },
    };
    NSDictionary<NSString *, BOOL (^)(CSMediaUrn *)> *negated = @{
        @"list": ^BOOL(CSMediaUrn *u) { return [u isScalar]; },
        @"record": ^BOOL(CSMediaUrn *u) { return [u isOpaque]; },
    };
    CSMediaUrn *(^parse)(NSString *) = ^CSMediaUrn *(NSString *s) {
        NSError *e = nil;
        CSMediaUrn *urn = [CSMediaUrn fromString:s error:&e];
        XCTAssertNotNil(urn, @"%@: %@", s, e);
        return urn;
    };
    for (NSString *marker in predicates) {
        BOOL (^predicate)(CSMediaUrn *) = predicates[marker];
        NSString *bare = [@"media:" stringByAppendingString:marker];
        NSString *absent = [@"media:!" stringByAppendingString:marker];
        NSString *open = [@"media:?" stringByAppendingString:marker];
        XCTAssertTrue(predicate(parse(bare)), @"%@", bare);
        XCTAssertFalse(predicate(parse(absent)), @"%@", absent);
        XCTAssertFalse(predicate(parse(open)), @"%@", open);
    }
    for (NSString *marker in negated) {
        BOOL (^predicate)(CSMediaUrn *) = negated[marker];
        NSString *bare = [@"media:" stringByAppendingString:marker];
        NSString *absent = [@"media:!" stringByAppendingString:marker];
        NSString *open = [@"media:?" stringByAppendingString:marker];
        XCTAssertFalse(predicate(parse(bare)), @"%@", bare);
        XCTAssertTrue(predicate(parse(absent)), @"%@", absent);
        XCTAssertTrue(predicate(parse(open)), @"%@", open);
    }
}

// TEST7212: a media URN written as a reference resolves to the published definition without every tag that lets its key be absent (!k, ?k, k?=v); a tag that requires its key (k, k=v, k!=v) stays, and a URN with none is its own base.
- (void)test7212_referenceBaseDropsTagsAdmittingAbsence {
    NSArray<NSArray<NSString *> *> *cases = @[
        @[@"media:enc=utf8;fmt=json;!ext", @"media:enc=utf8;fmt=json"],
        @[@"media:enc=utf8;fmt=json;?list;?record", @"media:enc=utf8;fmt=json"],
        @[@"media:enc=utf8;fmt=json;list;record;!ext", @"media:enc=utf8;fmt=json;list;record"],
        @[@"media:ext?=pdf;image", @"media:image"],
        @[@"media:ext!=pdf;image", @"media:ext!=pdf;image"],
        @[@"media:enc=utf8;fmt=json", @"media:enc=utf8;fmt=json"],
        @[@"media:!void", @"media:"],
        @[@"media:void", @"media:void"],
    ];
    for (NSArray<NSString *> *c in cases) {
        NSError *error = nil;
        CSMediaUrn *reference = [CSMediaUrn fromString:c[0] error:&error];
        XCTAssertNotNil(reference, @"%@: %@", c[0], error);
        CSMediaUrn *base = [CSMediaUrn fromString:c[1] error:&error];
        XCTAssertNotNil(base, @"%@: %@", c[1], error);
        XCTAssertEqualObjects([[reference referenceBase] toString], [base toString], @"%@", c[0]);
    }
}

// TEST8518: two media URNs with one tag set are equal, hash alike and are one member of a set,
// whatever order their tags were written in: a media URN is told apart by its parsed tags, never
// by its text
- (void)test8518_mediaUrnEqualityIsStructural {
    NSError *error = nil;
    CSMediaUrn *ba = [CSMediaUrn fromString:@"media:b;a" error:&error];
    XCTAssertNotNil(ba, @"%@", error);
    CSMediaUrn *ab = [CSMediaUrn fromString:@"media:a;b" error:&error];
    XCTAssertNotNil(ab, @"%@", error);
    XCTAssertEqualObjects(ba, ab);
    XCTAssertEqual(ba.hash, ab.hash);
    NSSet<CSMediaUrn *> *both = [NSSet setWithObjects:ba, ab, nil];
    XCTAssertEqual(both.count, 1u, @"one tag set is one member of a set");
    NSDictionary<CSMediaUrn *, NSString *> *byUrn = @{ba: @"first"};
    XCTAssertEqualObjects(byUrn[ab], @"first", @"a media URN keys a dictionary by its tags");
    CSMediaUrn *other = [CSMediaUrn fromString:@"media:a;c" error:&error];
    XCTAssertNotEqualObjects(ba, other);
}

@end
