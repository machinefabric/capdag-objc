//
//  CSMediaDefTests.m
//  Tests for CSMediaDef metadata propagation
//

#import <XCTest/XCTest.h>
#import "CSMediaDef.h"
#import "CSFabricRegistry.h"
#import "CSDim.h"

@interface CSMediaDefTests : XCTestCase
@end

static CSFabricRegistry *registryWithSpecs(NSArray<NSDictionary *> *specs) {
    CSFabricRegistry *registry = [[CSFabricRegistry alloc] initForTest];
    for (NSDictionary *spec in specs) {
        NSError *seedError = nil;
        if (![registry addMediaDef:spec error:&seedError]) {
            [NSException raise:NSInternalInconsistencyException
                        format:@"a test media def is cached: %@", seedError.localizedDescription];
        }
    }
    return registry;
}

/// The one definition a media URN naming one kind resolves to: nil when the
/// resolution failed (its error says why), and raised when it gave more than
/// one, since a URN of one kind resolves to one definition.
static CSMediaDef *_Nullable soleDefinition(NSArray<CSMediaDef *> *_Nullable definitions) {
    if (definitions == nil) return nil;
    if (definitions.count != 1) {
        [NSException raise:NSInternalInconsistencyException
                    format:@"a URN of one kind resolves to one definition, not %lu", (unsigned long)definitions.count];
    }
    return definitions.firstObject;
}


@implementation CSMediaDefTests

// TEST6403: Metadata propagation from object def
- (void)test6403_MetadataPropagationFromObjectDef {
    // Create a media definition with metadata
    NSArray<NSDictionary *> *mediaDefs = @[
        @{
            @"urn": @"media:custom-setting",
            @"media_type": @"text/plain",
            @"profile_uri": @"https://example.com/schema",
            @"title": @"Custom Setting",
            @"description": @"A custom setting",
            @"metadata": @{
                @"category_key": @"interface",
                @"ui_type": @"SETTING_UI_TYPE_CHECKBOX",
                @"subcategory_key": @"appearance",
                @"display_index": @5
            }
        }
    ];

    NSError *error = nil;
    CSMediaDef *resolved = soleDefinition(CSResolveMediaUrn(@"media:custom-setting", registryWithSpecs(mediaDefs), &error));

    XCTAssertNil(error, @"Should not have error");
    XCTAssertNotNil(resolved, @"Should resolve successfully");
    XCTAssertNotNil(resolved.metadata, @"Should have metadata");
    XCTAssertEqualObjects(resolved.metadata[@"category_key"], @"interface", @"Should have category_key");
    XCTAssertEqualObjects(resolved.metadata[@"ui_type"], @"SETTING_UI_TYPE_CHECKBOX", @"Should have ui_type");
    XCTAssertEqualObjects(resolved.metadata[@"subcategory_key"], @"appearance", @"Should have subcategory_key");
    XCTAssertEqualObjects(resolved.metadata[@"display_index"], @5, @"Should have display_index");
}

// TEST6405: Metadata nil by default
- (void)test6405_MetadataNilByDefault {
    // Media defs without metadata field should have nil metadata
    NSArray<NSDictionary *> *mediaDefs = @[
        @{
            @"urn": CSMediaString,
            @"media_type": @"text/plain",
            @"profile_uri": @"https://capdag.com/schema/string"
        }
    ];

    NSError *error = nil;
    CSMediaDef *resolved = soleDefinition(CSResolveMediaUrn(CSMediaString, registryWithSpecs(mediaDefs), &error));

    XCTAssertNil(error, @"Should not have error");
    XCTAssertNotNil(resolved, @"Should resolve successfully");
    XCTAssertNil(resolved.metadata, @"Should have nil metadata when not provided");
}

// TEST106: Metadata with validation
- (void)test106_MetadataWithValidation {
    // Ensure metadata and validation can coexist
    NSArray<NSDictionary *> *mediaDefs = @[
        @{
            @"urn": @"media:bounded-number;numeric",
            @"media_type": @"text/plain",
            @"profile_uri": @"https://example.com/schema",
            @"title": @"Bounded Number",
            @"validation": @{
                @"min": @0,
                @"max": @100
            },
            @"metadata": @{
                @"category_key": @"inference",
                @"ui_type": @"SETTING_UI_TYPE_SLIDER"
            }
        }
    ];

    NSError *error = nil;
    CSMediaDef *resolved = soleDefinition(CSResolveMediaUrn(@"media:bounded-number;numeric", registryWithSpecs(mediaDefs), &error));

    XCTAssertNil(error, @"Should not have error");
    XCTAssertNotNil(resolved, @"Should resolve successfully");

    // Verify validation
    XCTAssertNotNil(resolved.validation, @"Should have validation");
    XCTAssertEqualObjects(resolved.validation.min, @0, @"Should have min validation");
    XCTAssertEqualObjects(resolved.validation.max, @100, @"Should have max validation");

    // Verify metadata
    XCTAssertNotNil(resolved.metadata, @"Should have metadata");
    XCTAssertEqualObjects(resolved.metadata[@"category_key"], @"inference", @"Should have category_key");
    XCTAssertEqualObjects(resolved.metadata[@"ui_type"], @"SETTING_UI_TYPE_SLIDER", @"Should have ui_type");
}

// TEST6424: Resolve media urn not found
- (void)test6424_ResolveMediaUrnNotFound {
    // Should fail hard for unknown media URNs
    NSError *error = nil;
    CSMediaDef *resolved = soleDefinition(CSResolveMediaUrn(@"media:unknown;type", registryWithSpecs(@[]), &error));

    XCTAssertNotNil(error, @"Should have error for unknown media URN");
    XCTAssertNil(resolved, @"Should not resolve unknown media URN");
    XCTAssertEqual(error.code, CSMediaDefErrorUnresolvableMediaUrn, @"Should be UNRESOLVABLE_MEDIA_URN error");
}

// Extensions field tests

- (void)test6425_ExtensionsPropagationFromObjectDef {
    // Create a media definition with extensions array
    NSArray<NSDictionary *> *mediaDefs = @[
        @{
            @"urn": @"media:document;ext=pdf",
            @"media_type": @"application/pdf",
            @"profile_uri": @"https://capdag.com/schema/pdf",
            @"title": @"PDF Document",
            @"description": @"A PDF document",
            @"extensions": @[@"pdf"]
        }
    ];

    NSError *error = nil;
    CSMediaDef *resolved = soleDefinition(CSResolveMediaUrn(@"media:document;ext=pdf", registryWithSpecs(mediaDefs), &error));

    XCTAssertNil(error, @"Should not have error");
    XCTAssertNotNil(resolved, @"Should resolve successfully");
    XCTAssertNotNil(resolved.extensions, @"Should have extensions array");
    XCTAssertEqual(resolved.extensions.count, 1, @"Should have one extension");
    XCTAssertEqualObjects(resolved.extensions[0], @"pdf", @"Should have pdf extension");
}

// TEST6426: Extensions empty when not set
- (void)test6426_ExtensionsEmptyWhenNotSet {
    // Media defs without extensions field should have empty array
    NSArray<NSDictionary *> *mediaDefs = @[
        @{
            @"urn": @"media:enc=utf8;text",
            @"media_type": @"text/plain",
            @"profile_uri": @"https://example.com"
        }
    ];

    NSError *error = nil;
    CSMediaDef *resolved = soleDefinition(CSResolveMediaUrn(@"media:enc=utf8;text", registryWithSpecs(mediaDefs), &error));

    XCTAssertNil(error, @"Should not have error");
    XCTAssertNotNil(resolved, @"Should resolve successfully");
    XCTAssertNotNil(resolved.extensions, @"Extensions should not be nil");
    XCTAssertEqual(resolved.extensions.count, 0, @"Should have empty extensions array when not provided");
}

// TEST893: Test extensions can coexist with metadata and validation
- (void)test893_ExtensionsWithMetadataAndValidation {
    // Ensure extensions, metadata, and validation can coexist
    NSArray<NSDictionary *> *mediaDefs = @[
        @{
            @"urn": @"media:custom-output",
            @"media_type": @"application/json",
            @"profile_uri": @"https://example.com/schema",
            @"title": @"Custom Output",
            @"validation": @{
                @"min_length": @1,
                @"max_length": @1000
            },
            @"metadata": @{
                @"category": @"output"
            },
            @"extensions": @[@"json"]
        }
    ];

    NSError *error = nil;
    CSMediaDef *resolved = soleDefinition(CSResolveMediaUrn(@"media:custom-output", registryWithSpecs(mediaDefs), &error));

    XCTAssertNil(error, @"Should not have error");
    XCTAssertNotNil(resolved, @"Should resolve successfully");

    // Verify all fields are present
    XCTAssertNotNil(resolved.validation, @"Should have validation");
    XCTAssertNotNil(resolved.metadata, @"Should have metadata");
    XCTAssertEqual(resolved.extensions.count, 1, @"Should have one extension");
    XCTAssertEqualObjects(resolved.extensions[0], @"json", @"Should have json extension");
}

// TEST894: Test multiple extensions in a media def
- (void)test894_MultipleExtensions {
    // Test multiple extensions in a media def
    NSArray<NSDictionary *> *mediaDefs = @[
        @{
            @"urn": @"media:ext=jpeg;image",
            @"media_type": @"image/jpeg",
            @"profile_uri": @"https://capdag.com/schema/jpeg",
            @"title": @"JPEG Image",
            @"description": @"JPEG image data",
            @"extensions": @[@"jpg", @"jpeg"]
        }
    ];

    NSError *error = nil;
    CSMediaDef *resolved = soleDefinition(CSResolveMediaUrn(@"media:ext=jpeg;image", registryWithSpecs(mediaDefs), &error));

    XCTAssertNil(error, @"Should not have error");
    XCTAssertNotNil(resolved, @"Should resolve successfully");
    XCTAssertNotNil(resolved.extensions, @"Should have extensions array");
    XCTAssertEqual(resolved.extensions.count, 2, @"Should have two extensions");
    XCTAssertEqualObjects(resolved.extensions[0], @"jpg", @"Should have jpg extension first");
    XCTAssertEqualObjects(resolved.extensions[1], @"jpeg", @"Should have jpeg extension second");
}

// Duplicate URN validation tests

// `CSValidateNoMediaDefDuplicates` was removed when inline cap
// `media_defs` arrays were dropped. The function validated an
// inline-array invariant that no longer arises — caps reference
// media URNs and the unified `CSFabricRegistry` is the source of
// truth. The four duplicate-array tests that lived here are
// intentionally absent.

#pragma mark - ResolvedMediaDef predicate tests

// TEST099: The identity media (`media:`) carries no encoding, no record marker, and no format. The old is_binary() delegate is gone (binary/text is no longer a distinction); a media is text-representable iff it declares enc=.
- (void)test099_resolved_is_binary {
    NSArray<NSDictionary *> *specs = @[@{
        @"urn": @"media:",
        @"media_type": @"application/octet-stream",
        @"title": @"Binary"
    }];
    NSError *error = nil;
    CSMediaDef *resolved = soleDefinition(CSResolveMediaUrn(@"media:", registryWithSpecs(specs), &error));
    XCTAssertNotNil(resolved);
    XCTAssertFalse(CSMediaUrnHasEncoding(resolved.mediaUrn), @"media: has no enc=");
    XCTAssertFalse([resolved isRecord]);
    XCTAssertFalse([resolved isJSON]);
}

// TEST100: Test ResolvedMediaDef is_record returns true when record marker is present
- (void)test100_resolved_is_record {
    NSArray<NSDictionary *> *specs = @[@{
        @"urn": @"media:enc=utf8;record",
        @"media_type": @"application/json",
        @"title": @"Object"
    }];
    NSError *error = nil;
    CSMediaDef *resolved = soleDefinition(CSResolveMediaUrn(@"media:enc=utf8;record", registryWithSpecs(specs), &error));
    XCTAssertNotNil(resolved);
    XCTAssertTrue([resolved isRecord]);
    XCTAssertTrue([resolved isScalar], @"record without list marker is scalar");
    XCTAssertFalse([resolved isList]);
}

// TEST101: Test ResolvedMediaDef is_scalar returns true when list marker is absent
- (void)test101_resolved_is_scalar {
    NSArray<NSDictionary *> *specs = @[@{
        @"urn": @"media:enc=utf8",
        @"media_type": @"text/plain",
        @"title": @"String"
    }];
    NSError *error = nil;
    CSMediaDef *resolved = soleDefinition(CSResolveMediaUrn(@"media:enc=utf8", registryWithSpecs(specs), &error));
    XCTAssertNotNil(resolved);
    XCTAssertTrue([resolved isScalar]);
    XCTAssertFalse([resolved isRecord]);
    XCTAssertFalse([resolved isList]);
}

// TEST102: Test ResolvedMediaDef is_list returns true when list marker is present
- (void)test102_resolved_is_list {
    NSArray<NSDictionary *> *specs = @[@{
        @"urn": @"media:enc=utf8;list",
        @"media_type": @"application/json",
        @"title": @"String Array"
    }];
    NSError *error = nil;
    CSMediaDef *resolved = soleDefinition(CSResolveMediaUrn(@"media:enc=utf8;list", registryWithSpecs(specs), &error));
    XCTAssertNotNil(resolved);
    XCTAssertTrue([resolved isList]);
    XCTAssertFalse([resolved isRecord]);
    XCTAssertFalse([resolved isScalar]);
}

// TEST103: Test ResolvedMediaDef is_json returns true when json tag is present
- (void)test103_resolved_is_json {
    NSArray<NSDictionary *> *specs = @[@{
        @"urn": @"media:enc=utf8;fmt=json;record",
        @"media_type": @"application/json",
        @"title": @"JSON"
    }];
    NSError *error = nil;
    CSMediaDef *resolved = soleDefinition(CSResolveMediaUrn(@"media:enc=utf8;fmt=json;record", registryWithSpecs(specs), &error));
    XCTAssertNotNil(resolved);
    XCTAssertTrue([resolved isJSON]);
    XCTAssertTrue([resolved isRecord]);
}

// TEST104: Text-representability is now carried by the orthogonal `enc=` tag. The old is_text()/is_binary() delegates on ResolvedMediaDef are gone; a media is text iff its URN declares an encoding. `media:enc=utf8` is plain UTF-8 text — has enc, is not JSON.
- (void)test104_resolved_is_text {
    NSArray<NSDictionary *> *specs = @[@{
        @"urn": @"media:enc=utf8",
        @"media_type": @"text/plain",
        @"title": @"Text"
    }];
    NSError *error = nil;
    CSMediaDef *resolved = soleDefinition(CSResolveMediaUrn(@"media:enc=utf8", registryWithSpecs(specs), &error));
    XCTAssertNotNil(resolved);
    XCTAssertTrue(CSMediaUrnHasEncoding(resolved.mediaUrn), @"media:enc=utf8 is text-representable");
    XCTAssertFalse([resolved isJSON]);
}

#pragma mark - Resolve custom media defs from the registry

// TEST6282: Test resolving a custom media URN from a registry-seeded media def
- (void)test6282_resolve_custom_media_def {
    NSArray<NSDictionary *> *specs = @[@{
        @"urn": @"media:custom-spec;enc=utf8;fmt=json",
        @"media_type": @"application/json",
        @"title": @"Custom Spec",
        @"profile_uri": @"https://example.com/schema"
    }];
    NSError *error = nil;
    CSMediaDef *resolved = soleDefinition(CSResolveMediaUrn(@"media:custom-spec;enc=utf8;fmt=json", registryWithSpecs(specs), &error));
    XCTAssertNotNil(resolved);
    XCTAssertNil(error);
    XCTAssertEqualObjects(resolved.mediaUrn, @"media:custom-spec;enc=utf8;fmt=json");
    XCTAssertEqualObjects(resolved.contentType, @"application/json");
    XCTAssertEqualObjects(resolved.profile, @"https://example.com/schema");
    XCTAssertNil(resolved.schema);
}

// TEST6283: Test resolving a custom record media def carrying a schema from a registry-seeded media def
- (void)test6283_resolve_custom_with_schema {
    NSDictionary *schema = @{
        @"type": @"object",
        @"properties": @{
            @"name": @{@"type": @"string"}
        }
    };
    NSArray<NSDictionary *> *specs = @[@{
        @"urn": @"media:enc=utf8;fmt=json;output-spec;record",
        @"media_type": @"application/json",
        @"title": @"Output Spec",
        @"profile_uri": @"https://example.com/schema/output",
        @"schema": schema
    }];
    NSError *error = nil;
    CSMediaDef *resolved = soleDefinition(CSResolveMediaUrn(@"media:enc=utf8;fmt=json;output-spec;record", registryWithSpecs(specs), &error));
    XCTAssertNotNil(resolved);
    XCTAssertEqualObjects(resolved.mediaUrn, @"media:enc=utf8;fmt=json;output-spec;record");
    XCTAssertEqualObjects(resolved.contentType, @"application/json");
    XCTAssertEqualObjects(resolved.profile, @"https://example.com/schema/output");
    XCTAssertNotNil(resolved.schema);
    XCTAssertEqualObjects(resolved.schema[@"type"], @"object");
}

// TEST6287: Test local media_defs definition overrides registry definition for same URN
- (void)test6287_local_overrides_registry {
    NSArray<NSDictionary *> *specs = @[@{
        @"urn": @"media:enc=utf8",
        @"media_type": @"application/json",
        @"title": @"Custom String",
        @"profile_uri": @"https://custom.example.com/str"
    }];
    NSError *error = nil;
    CSMediaDef *resolved = soleDefinition(CSResolveMediaUrn(@"media:enc=utf8", registryWithSpecs(specs), &error));
    XCTAssertNotNil(resolved);
    XCTAssertEqualObjects(resolved.contentType, @"application/json");
    XCTAssertEqualObjects(resolved.profile, @"https://custom.example.com/str");
}

// TEST1970: a media def's `dims` survive from the registry body through the
// stored def to the resolved CSMediaDef and back to the wire, in order; a media
// def built from no dim carries none; an entry with a key this capdag does not
// know is refused. (CSMediaDef has no JSON form of its own here: the stored def
// is the registry's JSON, and the dims' wire form is CSDimRef's.)
- (void)test1970_mediaDefDimsSurviveAndRefuseUnknownKeys {
    NSString *body = @"{\"urn\":\"media:document;ext=pdf\",\"version\":2,\"media_type\":\"application/pdf\",\"title\":\"PDF Document\",\"documentation\":\"Only about PDFs.\",\"dims\":[{\"dim\":\"file-type\",\"value\":\"pdf\"},{\"dim\":\"medium\",\"value\":\"document\"}],\"extensions\":[\"pdf\"]}";
    NSDictionary *stored = [NSJSONSerialization JSONObjectWithData:[body dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    NSArray *expected = @[[CSDimRef refWithDim:@"file-type" value:@"pdf"], [CSDimRef refWithDim:@"medium" value:@"document"]];
    CSFabricRegistry *registry = registryWithSpecs(@[stored]);
    XCTAssertEqualObjects([registry getCachedMediaDef:@"media:document;ext=pdf" error:nil][@"dims"], stored[@"dims"]);
    NSError *error = nil;
    CSMediaDef *def = soleDefinition(CSResolveMediaUrn(@"media:document;ext=pdf", registry, &error));
    XCTAssertNotNil(def, @"%@", error);
    XCTAssertEqualObjects(def.dims, expected);
    NSArray *wire = [CSDimRef dictionariesFromRefs:def.dims];
    XCTAssertEqualObjects(wire, (@[@{@"dim": @"file-type", @"value": @"pdf"}, @{@"dim": @"medium", @"value": @"document"}]));
    XCTAssertEqualObjects([CSDimRef refsFromField:wire owner:@"media def 'media:document;ext=pdf'" error:&error], expected, @"%@", error);

    CSMediaDef *bare = soleDefinition(CSResolveMediaUrn(@"media:void", registryWithSpecs(@[@{@"urn": @"media:void", @"media_type": @"application/x-void", @"title": @"Void"}]), &error));
    XCTAssertNotNil(bare, @"%@", error);
    XCTAssertEqualObjects(bare.dims, @[]);

    NSString *extra = [body stringByReplacingOccurrencesOfString:@"\"value\":\"pdf\"}" withString:@"\"value\":\"pdf\",\"title\":\"PDF\"}"];
    NSDictionary *extraStored = [NSJSONSerialization JSONObjectWithData:[extra dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    error = nil;
    XCTAssertNil(soleDefinition(CSResolveMediaUrn(@"media:document;ext=pdf", registryWithSpecs(@[extraStored]), &error)), @"an unknown dims key is refused");
    XCTAssertTrue([error.localizedDescription containsString:@"title"], @"%@", error);
}


// TEST8516: a media URN naming a set of values resolves to the definition of
// each shape of its base, in the shapes' order, each carrying its
// definition's URN; a URN with a shape the registry has no definition of is
// refused, naming the URN and the shape.
- (void)test8516_aSetOfValuesResolvesToTheDefinitionOfEachShape {
    NSArray<NSDictionary *> *specs = @[
        @{@"urn": @"media:enc=utf8;text=prose", @"media_type": @"text/plain", @"title": @"Prose"},
        @{@"urn": @"media:enc=utf8;text=pip-requirements", @"media_type": @"text/plain", @"title": @"Pip Requirements"},
    ];
    NSError *error = nil;
    NSArray<CSMediaDef *> *definitions = CSResolveMediaUrn(@"media:enc=utf8;text=prose|pip-requirements;!ext",
                                                           registryWithSpecs(specs), &error);
    XCTAssertNotNil(definitions, @"%@", error);
    XCTAssertEqualObjects([definitions valueForKey:@"mediaUrn"],
                          (@[@"media:enc=utf8;text=pip-requirements", @"media:enc=utf8;text=prose"]));
    XCTAssertEqualObjects([definitions valueForKey:@"title"], (@[@"Pip Requirements", @"Prose"]));

    error = nil;
    XCTAssertNil(CSResolveMediaUrn(@"media:enc=utf8;text=prose|pip-requirements;!ext", registryWithSpecs(@[specs[0]]), &error));
    XCTAssertEqual(error.code, CSMediaDefErrorUnresolvableMediaUrn, @"%@", error);
    XCTAssertEqualObjects(error.userInfo[CSMediaDefErrorMediaUrnKey], @"media:enc=utf8;text=prose|pip-requirements;!ext");
    XCTAssertEqualObjects(error.userInfo[CSMediaDefErrorShapeKey], @"media:enc=utf8;text=pip-requirements");
}

// TEST7242: A resolved media definition's kind predicates read the marker: !x and ?x are not x
- (void)test7242_mediaDefKindPredicatesReadTheMarker {
    NSDictionary<NSString *, BOOL (^)(NSString *)> *predicates = @{
        @"image": ^BOOL(NSString *u) { return CSMediaUrnIsImage(u); },
        @"audio": ^BOOL(NSString *u) { return CSMediaUrnIsAudio(u); },
        @"video": ^BOOL(NSString *u) { return CSMediaUrnIsVideo(u); },
        @"numeric": ^BOOL(NSString *u) { return CSMediaUrnIsNumeric(u); },
        @"bool": ^BOOL(NSString *u) { return CSMediaUrnIsBool(u); },
        @"record": ^BOOL(NSString *u) { return CSMediaUrnIsRecord(u); },
        @"list": ^BOOL(NSString *u) { return CSMediaUrnIsList(u); },
    };
    [predicates enumerateKeysAndObjectsUsingBlock:^(NSString *marker, BOOL (^predicate)(NSString *), BOOL *stop) {
        XCTAssertTrue(predicate([@"media:" stringByAppendingString:marker]), @"media:%@", marker);
        XCTAssertFalse(predicate([@"media:!" stringByAppendingString:marker]), @"media:!%@", marker);
        XCTAssertFalse(predicate([@"media:?" stringByAppendingString:marker]), @"media:?%@", marker);
    }];

    // An encoding counts only where the URN guarantees one.
    XCTAssertTrue(CSMediaUrnHasEncoding(@"media:enc=utf8"));
    XCTAssertTrue(CSMediaUrnHasEncoding(@"media:enc"));
    XCTAssertFalse(CSMediaUrnHasEncoding(@"media:?enc"));
    XCTAssertFalse(CSMediaUrnHasEncoding(@"media:!enc"));
}

@end
