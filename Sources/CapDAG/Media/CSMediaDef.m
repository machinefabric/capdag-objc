//
//  CSMediaDef.m
//  MediaDef parsing and handling
//

#import "CSMediaDef.h"
#import "CSCapUrn.h"
#import "CSCap.h"
#import "CSMediaUrn.h"
#import "CSFabricRegistry.h"
#import "CSDim.h"
@import TaggedUrn;

NSErrorDomain const CSMediaDefErrorDomain = @"CSMediaDefErrorDomain";
NSString * const CSMediaDefErrorMediaUrnKey = @"CSMediaDefErrorMediaUrn";
NSString * const CSMediaDefErrorShapeKey = @"CSMediaDefErrorShape";

// ============================================================================
// BUILT-IN MEDIA URN CONSTANTS
// ============================================================================

NSString * const CSMediaString = @"media:enc=utf8";
NSString * const CSMediaInteger = @"media:integer;numeric";
NSString * const CSMediaNumber = @"media:numeric";
NSString * const CSMediaBoolean = @"media:bool";
NSString * const CSMediaObject = @"media:record";
NSString * const CSMediaList = @"media:list";
NSString * const CSMediaStringList = @"media:enc=utf8;list";
NSString * const CSMediaIntegerList = @"media:integer;list;numeric";
NSString * const CSMediaNumberList = @"media:list;numeric";
NSString * const CSMediaBooleanList = @"media:bool;list";
NSString * const CSMediaObjectList = @"media:list;record";
NSString * const CSMediaIdentity = @"media:";
NSString * const CSMediaVoid = @"media:void";
// Semantic content types
// The mediums: the type every format of that medium conforms to.
NSString * const CSMediaImage = @"media:image";
NSString * const CSMediaAudio = @"media:audio";
NSString * const CSMediaVideo = @"media:video";
NSString * const CSMediaDocument = @"media:document";
NSString * const CSMediaPng = @"media:ext=png;image";
NSString * const CSMediaJpeg = @"media:ext=jpeg;image";
NSString * const CSMediaGif = @"media:ext=gif;image";
NSString * const CSMediaBmp = @"media:ext=bmp;image";
NSString * const CSMediaTiff = @"media:ext=tiff;image";
NSString * const CSMediaWebp = @"media:ext=webp;image";
NSString * const CSMediaWav = @"media:audio;ext=wav";
NSString * const CSMediaMp3 = @"media:audio;ext=mp3";
NSString * const CSMediaFlac = @"media:audio;ext=flac";
NSString * const CSMediaOgg = @"media:audio;ext=ogg";
NSString * const CSMediaAac = @"media:audio;ext=aac";
NSString * const CSMediaM4a = @"media:audio;ext=m4a";
NSString * const CSMediaAiff = @"media:audio;ext=aiff";
NSString * const CSMediaOpus = @"media:audio;ext=opus";
NSString * const CSMediaMp4 = @"media:ext=mp4;video";
NSString * const CSMediaMov = @"media:ext=mov;video";
NSString * const CSMediaWebm = @"media:ext=webm;video";
NSString * const CSMediaMkv = @"media:ext=mkv;video";
// Semantic AI input types
NSString * const CSMediaTextablePage = @"media:enc=utf8;page;text=prose";
// Document types (PRIMARY naming - type IS the format)
NSString * const CSMediaPdf = @"media:document;ext=pdf";
NSString * const CSMediaEpub = @"media:document;ext=epub";
// Text format types (PRIMARY naming - type IS the format)
NSString * const CSMediaMd = @"media:enc=utf8;ext=md;text=prose";
NSString * const CSMediaTxt = @"media:enc=utf8;ext=txt;text=prose";
NSString * const CSMediaRst = @"media:enc=utf8;ext=rst;text=prose";
NSString * const CSMediaLog = @"media:enc=utf8;ext=log;text=prose";
NSString * const CSMediaHtml = @"media:enc=utf8;ext=html";
NSString * const CSMediaXml = @"media:enc=utf8;ext=xml";
NSString * const CSMediaJson = @"media:enc=utf8;fmt=json;record";
NSString * const CSMediaJsonSchema = @"media:enc=utf8;fmt=json;json-schema;record";
NSString * const CSMediaYaml = @"media:enc=utf8;fmt=yaml;record";
// Semantic input types
NSString * const CSMediaModelSpec = @"media:enc=utf8;model-spec";
NSString * const CSMediaModelRepo = @"media:enc=utf8;fmt=json;model-repo;record";
NSString * const CSMediaHfToken = @"media:enc=utf8;hf-token;secret";
NSString * const CSMediaModelArchList = @"media:enc=utf8;fmt=json;model-arch-list;record";
NSString * const CSMediaModelSearchRequest = @"media:enc=utf8;fmt=json;model-search-request;record";
NSString * const CSMediaModelSearchResponse = @"media:enc=utf8;fmt=json;model-search-response;record";
NSString * const CSMediaModelFilterResolution = @"media:enc=utf8;fmt=json;model-filter-resolution;record";
// Backend-narrowed model-spec supertypes
NSString * const CSMediaModelSpecCandle = @"media:candle;enc=utf8;model-spec";
NSString * const CSMediaModelSpecGguf = @"media:enc=utf8;gguf;model-spec";
NSString * const CSMediaModelSpecMlx = @"media:enc=utf8;mlx;model-spec";
// Backend+use-case specific model-spec variants
NSString * const CSMediaModelSpecGgufVision = @"media:enc=utf8;gguf;model-spec;vision";
NSString * const CSMediaModelSpecGgufLlm = @"media:enc=utf8;gguf;llm;model-spec";
NSString * const CSMediaModelSpecGgufEmbeddings = @"media:embeddings;enc=utf8;gguf;model-spec";
NSString * const CSMediaModelSpecMlxVision = @"media:enc=utf8;mlx;model-spec;vision";
NSString * const CSMediaModelSpecMlxLlm = @"media:enc=utf8;llm;mlx;model-spec";
NSString * const CSMediaModelSpecMlxEmbeddings = @"media:embeddings;enc=utf8;mlx;model-spec";
NSString * const CSMediaModelSpecCandleVision = @"media:candle;enc=utf8;model-spec;vision";
NSString * const CSMediaModelSpecCandleEmbeddings = @"media:candle;embeddings;enc=utf8;model-spec";
NSString * const CSMediaModelSpecCandleImageEmbeddings = @"media:candle;enc=utf8;image-embeddings;model-spec";
NSString * const CSMediaModelSpecCandleTranscription = @"media:candle;enc=utf8;model-spec;transcription";
// File path type — single URN; cardinality lives on is_sequence.
NSString * const CSMediaFilePath = @"media:enc=utf8;file-path";
// Semantic input types (continued)
NSString * const CSMediaMlxModelPath = @"media:enc=utf8;mlx-model-path";
// Semantic output types
NSString * const CSMediaImageDescription = @"media:enc=utf8;text=prose;text-kind=image-description";
NSString * const CSMediaModelDim = @"media:integer;model-dim;numeric";
NSString * const CSMediaDownloadOutput = @"media:download-result;enc=utf8;fmt=json;record";
NSString * const CSMediaListOutput = @"media:enc=utf8;fmt=json;model-list;record";
NSString * const CSMediaStatusOutput = @"media:enc=utf8;fmt=json;model-status;record";
NSString * const CSMediaContentsOutput = @"media:enc=utf8;fmt=json;model-contents;record";
NSString * const CSMediaAvailabilityOutput = @"media:enc=utf8;fmt=json;model-availability;record";
NSString * const CSMediaPathOutput = @"media:enc=utf8;fmt=json;model-path;record";
NSString * const CSMediaEmbeddingVector = @"media:embedding-vector;enc=utf8;fmt=json;record";
NSString * const CSMediaCaptionOutput = @"media:enc=utf8;image-caption;record";
NSString * const CSMediaPlainText = @"media:enc=utf8;text=prose";
NSString * const CSMediaTranscriptOutput = @"media:enc=utf8;fmt=json;record;transcript";
NSString * const CSMediaDecision = @"media:decision;enc=utf8;fmt=json;record";
NSString * const CSMediaAdapterSelection = @"media:adapter-selection;enc=utf8;fmt=json;record";
// Fabric registry lookup wire types
NSString * const CSMediaCapUrn = @"media:cap-urn;enc=utf8";
NSString * const CSMediaMediaUrn = @"media:enc=utf8;media-urn";
NSString * const CSMediaCapDefinition = @"media:cap-definition;enc=utf8;fmt=json;record";
NSString * const CSMediaMediaDefinition = @"media:enc=utf8;fmt=json;media-definition;record";
// Fabric registry per-definition version (defver). Carried as data alongside a
// URN when a cap looks up a definition pinned to a specific manifest snapshot.
// Absent ⇒ resolved under the lookup cartridge's pinned fabric manifest.
NSString * const CSMediaFabricDefver = @"media:defver;enc=utf8";
// Fabric lookup caps (implemented by fetchcartridge)
NSString * const CSCapLookupCapFabric =
    @"cap:in=\"media:cap-urn;enc=utf8\";fabric;lookup-cap;out=\"media:cap-definition;enc=utf8;fmt=json;record\"";
NSString * const CSCapLookupMediaDefFabric =
    @"cap:in=\"media:enc=utf8;media-urn\";fabric;lookup-media-def;out=\"media:enc=utf8;fmt=json;media-definition;record\"";
// Format-specific variants for JSON, YAML, CSV
NSString * const CSMediaJsonValue = @"media:enc=utf8;fmt=json";
NSString * const CSMediaJsonRecord = @"media:enc=utf8;fmt=json;record";
NSString * const CSMediaJsonList = @"media:enc=utf8;fmt=json;list";
NSString * const CSMediaJsonListRecord = @"media:enc=utf8;fmt=json;list;record";
NSString * const CSMediaYamlValue = @"media:enc=utf8;fmt=yaml";
NSString * const CSMediaYamlRecord = @"media:enc=utf8;fmt=yaml;record";
NSString * const CSMediaYamlList = @"media:enc=utf8;fmt=yaml;list";
NSString * const CSMediaYamlListRecord = @"media:enc=utf8;fmt=yaml;list;record";
NSString * const CSMediaCsv = @"media:enc=utf8;fmt=csv;list;record";
NSString * const CSMediaCsvList = @"media:enc=utf8;fmt=csv;list;record";

// ============================================================================
// SCHEMA URL CONFIGURATION
// ============================================================================

// Base URL for capdag schemas.
static NSString * const CSDefaultSchemaBase = @"https://capdag.com/schema";

/**
 * Get a profile URL for the given profile name
 *
 * @param profileName The profile name (e.g., "string", "integer")
 * @return The full profile URL
 */
NSString *CSGetProfileURL(NSString *profileName) {
    return [NSString stringWithFormat:@"%@/%@", CSDefaultSchemaBase, profileName];
}

// ============================================================================
// BUILTIN MEDIA URN DEFINITIONS
// ============================================================================

// ============================================================================
// MEDIA DEFINITION IMPLEMENTATION
// ============================================================================

@interface CSMediaDef ()
@property (nonatomic, readwrite) NSString *contentType;
@property (nonatomic, readwrite, nullable) NSString *profile;
@property (nonatomic, readwrite, nullable) NSDictionary *schema;
@property (nonatomic, readwrite, nullable) NSString *title;
@property (nonatomic, readwrite, nullable) NSString *descriptionText;
@property (nonatomic, readwrite, nullable) NSString *documentation;
@property (nonatomic, readwrite) NSArray<CSDimRef *> *dims;
@property (nonatomic, readwrite, nullable) NSString *mediaUrn;
@property (nonatomic, readwrite, nullable) CSMediaValidation *validation;
@property (nonatomic, readwrite, nullable) NSDictionary *metadata;
@property (nonatomic, readwrite) NSArray<NSString *> *extensions;
@end

/// Helper to check if a media URN has a marker tag (present, written as just the key).
/// Requires a valid, non-empty media URN - fails hard otherwise.
/// Nil/empty/whitespace validation is handled by CSTaggedUrn.
static BOOL CSMediaUrnHasMarkerTag(NSString *mediaUrn, NSString *tagName) {
    NSError *error = nil;
    CSTaggedUrn *parsed = [CSTaggedUrn fromString:mediaUrn error:&error];
    if (parsed == nil || error != nil) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Failed to parse media URN '%@': %@ - this indicates the CSMediaDef was not resolved via CSResolveMediaUrn", mediaUrn, error.localizedDescription];
    }
    return [parsed hasMarkerTag:tagName];
}

/// Helper to read the exact value a media URN string writes for a tag (nil if it does not
/// mention the tag or constrains it in another form).
/// Requires a valid, non-empty media URN - fails hard otherwise.
static NSString * _Nullable CSMediaUrnTagValue(NSString *mediaUrn, NSString *tagName) {
    NSError *error = nil;
    CSTaggedUrn *parsed = [CSTaggedUrn fromString:mediaUrn error:&error];
    if (parsed == nil || error != nil) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Failed to parse media URN '%@': %@ - this indicates the CSMediaDef was not resolved via CSResolveMediaUrn", mediaUrn, error.localizedDescription];
    }
    return [parsed getTag:tagName].exactValue;
}

/// Public function to check if a media URN is text-representable, i.e. it
/// guarantees a character encoding: it conforms to `media:enc` (`enc=utf8`,
/// `enc`, `enc!=ascii` do; `?enc`, `!enc` and `enc?=utf8` do not). Replaces
/// the old textable-based text/binary distinction (everything is bytes at the
/// wire level; text is the orthogonal `enc=` axis).
/// Validation is handled by CSTaggedUrn.
BOOL CSMediaUrnHasEncoding(NSString *mediaUrn) {
    NSError *error = nil;
    CSTaggedUrn *parsed = [CSTaggedUrn fromString:mediaUrn error:&error];
    if (parsed == nil) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Failed to parse media URN '%@': %@ - this indicates the CSMediaDef was not resolved via CSResolveMediaUrn", mediaUrn, error.localizedDescription];
    }
    CSTaggedUrn *anyEncoding = [CSTaggedUrn fromString:@"media:enc" error:&error];
    if (anyEncoding == nil) {
        [NSException raise:NSInternalInconsistencyException format:@"media:enc does not parse: %@", error.localizedDescription];
    }
    BOOL encoded = [parsed conformsTo:anyEncoding error:&error];
    if (error != nil) {
        [NSException raise:NSInternalInconsistencyException
                    format:@"media URN '%@' does not compare with media:enc: %@", mediaUrn, error.localizedDescription];
    }
    return encoded;
}

/// Public function to check if a media URN represents JSON content
/// (carries the `fmt=json` content-format tag).
/// Validation is handled by CSTaggedUrn.
BOOL CSMediaUrnIsJson(NSString *mediaUrn) {
    return [CSMediaUrnTagValue(mediaUrn, @"fmt") isEqualToString:@"json"];
}

/// Public function to check if a media URN represents a list (has list marker tag).
/// Validation is handled by CSTaggedUrn.
BOOL CSMediaUrnIsList(NSString *mediaUrn) {
    return CSMediaUrnHasMarkerTag(mediaUrn, @"list");
}

/// Public function to check if a media URN represents a record (has record marker tag).
/// Validation is handled by CSTaggedUrn.
BOOL CSMediaUrnIsRecord(NSString *mediaUrn) {
    return CSMediaUrnHasMarkerTag(mediaUrn, @"record");
}

/// Public function to check if a media URN is opaque (no record marker tag).
/// Validation is handled by CSTaggedUrn.
BOOL CSMediaUrnIsOpaque(NSString *mediaUrn) {
    return !CSMediaUrnHasMarkerTag(mediaUrn, @"record");
}

/// Public function to check if a media URN represents a scalar (no list marker tag).
/// Validation is handled by CSTaggedUrn.
BOOL CSMediaUrnIsScalar(NSString *mediaUrn) {
    return !CSMediaUrnHasMarkerTag(mediaUrn, @"list");
}

/// Public function to check if a media URN represents image data.
/// Validation is handled by CSTaggedUrn.
BOOL CSMediaUrnIsImage(NSString *mediaUrn) {
    return CSMediaUrnHasMarkerTag(mediaUrn, @"image");
}

/// Public function to check if a media URN represents audio data.
/// Validation is handled by CSTaggedUrn.
BOOL CSMediaUrnIsAudio(NSString *mediaUrn) {
    return CSMediaUrnHasMarkerTag(mediaUrn, @"audio");
}

/// Public function to check if a media URN represents video data.
/// Validation is handled by CSTaggedUrn.
BOOL CSMediaUrnIsVideo(NSString *mediaUrn) {
    return CSMediaUrnHasMarkerTag(mediaUrn, @"video");
}

/// Public function to check if a media URN represents numeric data.
/// Validation is handled by CSTaggedUrn.
BOOL CSMediaUrnIsNumeric(NSString *mediaUrn) {
    return CSMediaUrnHasMarkerTag(mediaUrn, @"numeric");
}

/// Public function to check if a media URN represents boolean data.
/// Validation is handled by CSTaggedUrn.
BOOL CSMediaUrnIsBool(NSString *mediaUrn) {
    return CSMediaUrnHasMarkerTag(mediaUrn, @"bool");
}

/// Public function to check if a media URN represents a file path.
/// Cardinality (single file vs many) is carried by is_sequence, not URN tags.
BOOL CSMediaUrnIsFilePath(NSString *mediaUrn) {
    return CSMediaUrnHasMarkerTag(mediaUrn, @"file-path");
}

/// Public function to check if a media URN is a live-feed reference (13.2
/// §Reference Media, live family). Canonical membership predicate — callers
/// must not test the 'live' tag themselves.
BOOL CSMediaUrnIsLiveFeed(NSString *mediaUrn) {
    return CSMediaUrnHasMarkerTag(mediaUrn, @"live");
}

/// Public function to check if a media URN represents a model specification.
BOOL CSMediaUrnIsModelSpec(NSString *mediaUrn) {
    return CSMediaUrnHasMarkerTag(mediaUrn, @"model-spec");
}

@implementation CSMediaDef

+ (instancetype)withContentType:(NSString *)contentType
                        profile:(nullable NSString *)profile
                         schema:(nullable NSDictionary *)schema {
    return [self withContentType:contentType profile:profile schema:schema title:nil descriptionText:nil];
}

+ (instancetype)withContentType:(NSString *)contentType
                        profile:(nullable NSString *)profile
                         schema:(nullable NSDictionary *)schema
                          title:(nullable NSString *)title
                descriptionText:(nullable NSString *)descriptionText {
    return [self withContentType:contentType profile:profile schema:schema title:title descriptionText:descriptionText validation:nil];
}

+ (instancetype)withContentType:(NSString *)contentType
                        profile:(nullable NSString *)profile
                         schema:(nullable NSDictionary *)schema
                          title:(nullable NSString *)title
                descriptionText:(nullable NSString *)descriptionText
                     validation:(nullable CSMediaValidation *)validation {
    return [self withContentType:contentType profile:profile schema:schema title:title descriptionText:descriptionText documentation:nil validation:validation metadata:nil extensions:@[]];
}

+ (instancetype)withContentType:(NSString *)contentType
                        profile:(nullable NSString *)profile
                         schema:(nullable NSDictionary *)schema
                          title:(nullable NSString *)title
                descriptionText:(nullable NSString *)descriptionText
                  documentation:(nullable NSString *)documentation
                     validation:(nullable CSMediaValidation *)validation
                       metadata:(nullable NSDictionary *)metadata
                     extensions:(NSArray<NSString *> *)extensions {
    CSMediaDef *spec = [[CSMediaDef alloc] init];
    spec.contentType = contentType;
    spec.profile = profile;
    spec.schema = schema;
    spec.title = title;
    spec.descriptionText = descriptionText;
    spec.documentation = documentation;
    spec.dims = @[];
    spec.validation = validation;
    spec.metadata = metadata;
    spec.extensions = extensions ?: @[];
    return spec;
}

+ (instancetype)withContentType:(NSString *)contentType profile:(nullable NSString *)profile {
    return [self withContentType:contentType profile:profile schema:nil];
}

- (BOOL)isRecord {
    return CSMediaUrnHasMarkerTag(self.mediaUrn, @"record");
}

- (BOOL)isOpaque {
    return !CSMediaUrnHasMarkerTag(self.mediaUrn, @"record");
}

- (BOOL)isScalar {
    return !CSMediaUrnHasMarkerTag(self.mediaUrn, @"list");
}

- (BOOL)isList {
    return CSMediaUrnHasMarkerTag(self.mediaUrn, @"list");
}

- (BOOL)isJSON {
    return [CSMediaUrnTagValue(self.mediaUrn, @"fmt") isEqualToString:@"json"];
}

- (NSString *)primaryType {
    NSArray<NSString *> *parts = [self.contentType componentsSeparatedByString:@"/"];
    return [parts firstObject] ?: self.contentType;
}

- (nullable NSString *)subtype {
    NSArray<NSString *> *parts = [self.contentType componentsSeparatedByString:@"/"];
    if (parts.count > 1) {
        return parts[1];
    }
    return nil;
}

- (NSString *)toString {
    // Canonical format: <media-type>; profile="<url>" (no content-type: prefix)
    if (self.profile) {
        return [NSString stringWithFormat:@"%@; profile=\"%@\"", self.contentType, self.profile];
    }
    return self.contentType;
}

- (NSString *)description {
    return [self toString];
}

@end

// ============================================================================
// MEDIA URN RESOLUTION
// ============================================================================

/// The CSMediaDef of the stored definition `def` the registry holds for
/// `shape`, or nil with an error naming the definition when it cannot be read:
/// a dims entry this capdag does not know, validation it cannot read, or no
/// media type.
static CSMediaDef * _Nullable CSMediaDefOfStored(NSDictionary *def, NSString *shape, NSError * _Nullable * _Nullable error) {
    NSString *mediaType = def[@"media_type"] ?: def[@"mediaType"];
    NSString *profileUri = def[@"profile_uri"] ?: def[@"profileUri"];
    NSDictionary *schema = def[@"schema"];
    NSString *title = def[@"title"];
    NSString *descriptionText = def[@"description"];

    NSString *documentation = nil;
    id documentationField = def[@"documentation"];
    if ([documentationField isKindOfClass:[NSString class]] && [(NSString *)documentationField length] > 0) {
        documentation = (NSString *)documentationField;
    }

    // The dims the media def was built from; an entry with a key this capdag
    // does not know is refused, never dropped.
    NSError *dimsError = nil;
    NSArray<CSDimRef *> *dims = [CSDimRef refsFromField:def[@"dims"]
                                                  owner:[NSString stringWithFormat:@"media def '%@'", shape]
                                                  error:&dimsError];
    if (!dims) {
        if (error) {
            *error = [NSError errorWithDomain:CSMediaDefErrorDomain
                                         code:CSMediaDefErrorUnresolvableMediaUrn
                                     userInfo:@{NSLocalizedDescriptionKey: dimsError.localizedDescription,
                                                NSUnderlyingErrorKey: dimsError}];
        }
        return nil;
    }

    CSMediaValidation *validation = nil;
    NSDictionary *validationDict = def[@"validation"];
    if (validationDict && [validationDict isKindOfClass:[NSDictionary class]]) {
        NSError *validationError = nil;
        validation = [CSMediaValidation validationWithDictionary:validationDict error:&validationError];
        if (!validation) {
            if (error) {
                *error = [NSError errorWithDomain:CSMediaDefErrorDomain
                                             code:CSMediaDefErrorUnresolvableMediaUrn
                                         userInfo:@{
                    NSLocalizedDescriptionKey: [NSString stringWithFormat:@"media def '%@' declares validation that cannot be read: %@",
                                                shape, validationError.localizedDescription],
                    NSUnderlyingErrorKey: validationError,
                }];
            }
            return nil;
        }
    }

    NSDictionary *metadata = nil;
    id metadataValue = def[@"metadata"];
    if (metadataValue && [metadataValue isKindOfClass:[NSDictionary class]]) {
        metadata = (NSDictionary *)metadataValue;
    }

    NSArray<NSString *> *extensions = @[];
    id extensionsValue = def[@"extensions"];
    if (extensionsValue && [extensionsValue isKindOfClass:[NSArray class]]) {
        extensions = (NSArray<NSString *> *)extensionsValue;
    }

    if (!mediaType) {
        if (error) {
            *error = [NSError errorWithDomain:CSMediaDefErrorDomain
                                         code:CSMediaDefErrorUnresolvableMediaUrn
                                     userInfo:@{NSLocalizedDescriptionKey:
                                                    [NSString stringWithFormat:@"media def '%@' has no media_type", shape]}];
        }
        return nil;
    }

    CSMediaDef *spec = [CSMediaDef withContentType:mediaType
                                              profile:profileUri
                                               schema:schema
                                                title:title
                                      descriptionText:descriptionText
                                        documentation:documentation
                                           validation:validation
                                             metadata:metadata
                                           extensions:extensions];
    spec.mediaUrn = shape;
    spec.dims = dims;
    return spec;
}

NSArray<CSMediaDef *> * _Nullable CSResolveMediaUrn(NSString *mediaUrn,
                                                    CSFabricRegistry *registry,
                                                    NSError * _Nullable * _Nullable error) {
    NSError *parseError = nil;
    CSMediaUrn *parsed = [CSMediaUrn fromString:mediaUrn error:&parseError];
    if (!parsed) {
        if (error) {
            NSMutableDictionary *info = [NSMutableDictionary dictionaryWithDictionary:@{
                NSLocalizedDescriptionKey: [NSString stringWithFormat:@"media URN '%@' does not parse: %@",
                                            mediaUrn, parseError.localizedDescription],
                CSMediaDefErrorMediaUrnKey: mediaUrn,
            }];
            if (parseError) info[NSUnderlyingErrorKey] = parseError;
            *error = [NSError errorWithDomain:CSMediaDefErrorDomain
                                         code:CSMediaDefErrorMalformedMediaUrn
                                     userInfo:info];
        }
        return nil;
    }

    NSMutableArray<CSMediaDef *> *definitions = [NSMutableArray array];
    for (CSMediaUrn *shapeUrn in [[parsed referenceBase] splits]) {
        NSString *shape = [shapeUrn toString];
        // The registry's own account of why the definition is not at hand —
        // absent, its fetch refused, or not fetched yet — travels as the
        // underlying error, and the message says it.
        NSError *lookupError = nil;
        NSDictionary *def = [registry getCachedMediaDef:shape error:&lookupError];
        if (!def) {
            if (error) {
                NSMutableDictionary *info = [NSMutableDictionary dictionaryWithDictionary:@{
                    NSLocalizedDescriptionKey: [NSString stringWithFormat:@"media URN '%@' has no definition of its shape '%@': %@",
                                                mediaUrn, shape, lookupError.localizedDescription],
                    CSMediaDefErrorMediaUrnKey: mediaUrn,
                    CSMediaDefErrorShapeKey: shape,
                }];
                if (lookupError) info[NSUnderlyingErrorKey] = lookupError;
                *error = [NSError errorWithDomain:CSMediaDefErrorDomain
                                             code:CSMediaDefErrorUnresolvableMediaUrn
                                         userInfo:info];
            }
            return nil;
        }
        CSMediaDef *definition = CSMediaDefOfStored(def, shape, error);
        if (!definition) return nil;
        [definitions addObject:definition];
    }
    return definitions;
}

