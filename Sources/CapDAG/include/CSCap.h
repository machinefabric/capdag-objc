//
//  CSCap.h
//  Formal cap definition
//
//  This defines the structure for formal cap definitions that include
//  the cap URN, versioning, and metadata. Caps are general-purpose
//  and do not assume any specific domain like files or documents.
//
//  NOTE: All type information is conveyed via mediaDef fields that
//  contain spec IDs (e.g., "media:string") which resolve to
//  Media defs are resolved through CSFabricRegistry, not embedded.
//

#import <Foundation/Foundation.h>
#import "CSCapUrn.h"

@class CSMediaUrn;

NS_ASSUME_NONNULL_BEGIN

/**
 * Media validation rules
 */
@interface CSMediaValidation : NSObject <NSCopying, NSCoding>

@property (nonatomic, readonly, nullable) NSNumber *min;
@property (nonatomic, readonly, nullable) NSNumber *max;
@property (nonatomic, readonly, nullable) NSNumber *minLength;
@property (nonatomic, readonly, nullable) NSNumber *maxLength;
@property (nonatomic, readonly, nullable) NSString *pattern;
@property (nonatomic, readonly, nullable) NSArray<NSString *> *allowedValues;
/// A byte signature (`hex`, `offset`, an optional `stride`), as the definition
/// writes it: bytes a file of the type holds at a fixed place. A string value
/// is held to it by its UTF-8 bytes, and no other value bears one.
@property (nonatomic, readonly, nullable) NSDictionary *signature;

+ (instancetype)validationWithMin:(nullable NSNumber *)min
                              max:(nullable NSNumber *)max
                        minLength:(nullable NSNumber *)minLength
                        maxLength:(nullable NSNumber *)maxLength
                          pattern:(nullable NSString *)pattern
                    allowedValues:(nullable NSArray<NSString *> *)allowedValues;
+ (nullable instancetype)validationWithDictionary:(NSDictionary * _Nonnull)dictionary error:(NSError * _Nullable * _Nullable)error NS_SWIFT_NAME(init(dictionary:error:));

/**
 * Convert validation to dictionary representation
 * @return Dictionary representation of the validation
 */
- (NSDictionary * _Nonnull)toDictionary;

@end

/// A byte signature's bytes, or nil with *failure naming the field and what is
/// wrong: `hex` an even number of lower-case hexadecimal digits, `offset` a
/// whole number from 0, and `stride`, when it has one, a positive whole number.
/// Mirrors Rust `ByteSignature::bytes`.
FOUNDATION_EXPORT NSData *_Nullable CSByteSignatureBytes(id signature, NSString *_Nullable *_Nullable failure);

/// Whether `content` holds a signature CSByteSignatureBytes reads (`expected`
/// its bytes): its bytes at its offset and, with a stride, at every
/// `offset + k·stride` whose whole signature `content` holds. Bytes shorter than
/// offset and signature do not hold it. Mirrors Rust `ByteSignature::held_by`.
FOUNDATION_EXPORT BOOL CSByteSignatureHeldBy(NSDictionary *signature, NSData *expected, NSData *content);

/// How a signature is named where a value breaks it: "signature '<hex>' at
/// <offset>[ every <stride>]".
FOUNDATION_EXPORT NSString *CSByteSignatureDescription(NSDictionary *signature);

#pragma mark - CSArgSource

/**
 * Distribution channel for a cartridge — mirrors capdag's CartridgeChannel.
 *
 * A missing or unrecognized channel value is a hard parse error; there are
 * no defaults. The wire representation is lowercase: "release" / "nightly".
 * `(registryURL, channel, name, version)` is the cartridge's full identity.
 */
typedef NS_ENUM(NSInteger, CSCartridgeChannel) {
    CSCartridgeChannelRelease,
    CSCartridgeChannelNightly,
};

/**
 * Source type enum for CSArgSource
 */
typedef NS_ENUM(NSInteger, CSArgSourceType) {
    CSArgSourceTypeStdin,
    CSArgSourceTypePosition,
    CSArgSourceTypeCliFlag
};

/**
 * Specifies how an argument can be provided
 */
@interface CSArgSource : NSObject <NSCopying, NSCoding>

/// The type of this source
@property (nonatomic, readonly) CSArgSourceType type;

/// For stdin type - the media URN expected on stdin
@property (nonatomic, readonly, nullable) NSString *stdinMediaUrn;

/// For position type - the positional index (-1 if not set)
@property (nonatomic, readonly) NSInteger position;

/// For cli_flag type - the CLI flag string
@property (nonatomic, readonly, nullable) NSString *cliFlag;

/**
 * Create a stdin source
 * @param mediaUrn The media URN expected on stdin
 * @return A new CSArgSource instance
 */
+ (instancetype)stdinSourceWithMediaUrn:(NSString *)mediaUrn;

/**
 * Create a position source
 * @param position The positional index
 * @return A new CSArgSource instance
 */
+ (instancetype)positionSource:(NSInteger)position;

/**
 * Create a cli_flag source
 * @param cliFlag The CLI flag string
 * @return A new CSArgSource instance
 */
+ (instancetype)cliFlagSource:(NSString *)cliFlag;

/**
 * Create from dictionary representation
 * @param dictionary The dictionary containing source data
 * @param error Pointer to NSError for error reporting
 * @return A new CSArgSource instance, or nil if parsing fails
 */
+ (nullable instancetype)sourceWithDictionary:(NSDictionary *)dictionary error:(NSError * _Nullable * _Nullable)error;

/**
 * Convert to dictionary representation
 * @return Dictionary representation of the source
 */
- (NSDictionary *)toDictionary;

/**
 * Check if this is a stdin source
 */
- (BOOL)isStdin;

/**
 * Check if this is a position source
 */
- (BOOL)isPosition;

/**
 * Check if this is a cli_flag source
 */
- (BOOL)isCliFlag;

@end

#pragma mark - CSCapArg

/**
 * Unified argument definition with sources
 */
@interface CSCapArg : NSObject <NSCopying, NSCoding>

/// Unique identifier (media URN)
@property (nonatomic, readonly) NSString *mediaUrn;

/// The label a machine selects this arg by: unique within the cap, and
/// nothing more than a label — the arg is identified by its media URN, and no
/// relation between the two is ever assumed (RULE17).
@property (nonatomic, readonly) NSString *name;

/// The media type a value bound to this arg must conform to, when that is not
/// the arg's own URN: two args may then accept one type and stay two args.
/// The main input says what it accepts through its stdin source, so an arg
/// never has both (RULE18).
@property (nonatomic, readonly, nullable) NSString *accepts;

/// Whether this argument is required
@property (nonatomic, readonly) BOOL required;

/// Whether this argument carries a sequence of items (YES) or a single item (NO, default)
@property (nonatomic, readonly) BOOL isSequence;

/// Whether this argument is consumed WITHOUT a length promise (a feed): the cap
/// processes items as they arrive and may be wired live to an unbounded
/// producer. Orthogonal to isSequence (cardinality), not part of the URN. Only
/// the main input may stream (validation RULE14). Default NO.
@property (nonatomic, readonly) BOOL streaming;

/// Array of sources for this argument
@property (nonatomic, readonly) NSArray<CSArgSource *> *sources;

/// Optional description
@property (nonatomic, readonly, nullable) NSString *argDescription;

/// Optional default value
@property (nonatomic, readonly, nullable) id defaultValue;

/// Optional metadata
@property (nonatomic, readonly, nullable) id metadata;

/**
 * Create an argument with minimal fields
 * @param mediaUrn The media URN identifier
 * @param name The label a machine selects it by
 * @param required Whether this argument is required
 * @param sources Array of sources
 * @return A new CSCapArg instance
 */
+ (instancetype)argWithMediaUrn:(NSString *)mediaUrn
                           name:(NSString *)name
                       required:(BOOL)required
                        sources:(NSArray<CSArgSource *> *)sources;

/**
 * Create an argument with all fields
 * @param mediaUrn The media URN identifier
 * @param name The label a machine selects it by
 * @param required Whether this argument is required
 * @param sources Array of sources
 * @param argDescription Optional description
 * @param defaultValue Optional default value
 * @return A new CSCapArg instance
 */
+ (instancetype)argWithMediaUrn:(NSString *)mediaUrn
                           name:(NSString *)name
                       required:(BOOL)required
                        sources:(NSArray<CSArgSource *> *)sources
                 argDescription:(nullable NSString *)argDescription
                   defaultValue:(nullable id)defaultValue;

/** This argument, accepting `accepts` where its own URN would be taken. */
- (instancetype)argAccepting:(nullable NSString *)accepts;

/** This argument, taking a sequence of items (YES) or one item (NO). */
- (instancetype)argAsSequence:(BOOL)isSequence;

/**
 * The type a value bound to this arg must conform to: its stdin source's URN,
 * else what it accepts, else its own URN.
 */
- (NSString *)acceptedUrn;

/**
 * Create from dictionary representation
 * @param dictionary The dictionary containing argument data
 * @param error Pointer to NSError for error reporting
 * @return A new CSCapArg instance, or nil if parsing fails
 */
+ (nullable instancetype)argWithDictionary:(NSDictionary *)dictionary error:(NSError * _Nullable * _Nullable)error;

/**
 * Convert to dictionary representation
 * @return Dictionary representation of the argument
 */
- (NSDictionary *)toDictionary;

/**
 * Check if this argument has a stdin source
 */
- (BOOL)hasStdinSource;

/**
 * Get the stdin media URN if present
 * @return The stdin media URN or nil
 */
- (nullable NSString *)getStdinMediaUrn;

/**
 * The media URN the runtime demuxes this argument's input stream by: its
 * stdin source URN if it declares one, otherwise its declared slot media
 * URN. A cap need not declare any stdin source at all — a producer-fed
 * argument may be delivered by its declared URN — so this never assumes a
 * stdin source exists.
 * Mirrors Rust: CapArg::stream_urn()
 * @return The stream media URN
 */
- (NSString *)streamUrn;

/**
 * Whether this argument is the cap's MAIN input relative to inSpec (the cap
 * URN's in= value): it declares a stdin source whose URN is in=. The main
 * input is always the value piped in on stdin (like a Unix command's stdin),
 * so the main argument always declares a stdin source carrying in=. Its
 * DECLARED slot URN may differ from that stdin URN (e.g. a file-path slot
 * whose piped content is a pdf-stream) — the stdin URN, not the slot URN,
 * is in=. The main input may ALSO be delivered by position/cli-flag, but
 * stdin is the defining route. Compared by tagged-URN equivalence, never as
 * strings.
 * Mirrors Rust: CapArg::is_main_input(&in_spec)
 * @param inSpec The cap URN's in= spec as a parsed media URN
 * @return YES if this argument is the cap's main input
 */
- (BOOL)isMainInputForInSpec:(CSMediaUrn *)inSpec;

/**
 * Check if this argument has a position source
 */
- (BOOL)hasPositionSource;

/**
 * Get the position if present
 * @return The position as NSNumber or nil
 */
- (nullable NSNumber *)getPosition;

/**
 * Check if this argument has a cli_flag source
 */
- (BOOL)hasCliFlagSource;

/**
 * Get the cli_flag if present
 * @return The cli_flag or nil
 */
- (nullable NSString *)getCliFlag;

/**
 * Get the metadata
 * @return The metadata JSON value or nil
 */
- (nullable id)getMetadata;

/**
 * Set the metadata
 * @param metadata The metadata JSON value
 */
- (void)setMetadata:(nullable id)metadata;

/**
 * Clear the metadata
 */
- (void)clearMetadata;

@end

#pragma mark - CSCapOutput

/**
 * Output definition
 */
/// What an output carries when it carries the main input's type unchanged
/// (a router's branches): the wire value of `carries`.
FOUNDATION_EXPORT NSString * const CSOutputCarriesInput;

@interface CSCapOutput : NSObject <NSCopying, NSCoding>

/// The output's media URN: its identity, unique within the cap (RULE20).
@property (nonatomic, readonly) NSString *mediaUrn;
/// The label a machine takes this output by: unique within the cap (RULE19).
@property (nonatomic, readonly) NSString *name;
@property (nonatomic, readonly) NSString *outputDescription;
/// The cap may end without producing this output; what needs it is skipped.
@property (nonatomic, readonly) BOOL optional;
/// CSOutputCarriesInput when the output carries the main input's type, nil
/// when it carries its own URN. Only a non-main output of a cap that takes an
/// input may (RULE22).
@property (nonatomic, readonly, nullable) NSString *carries;
/// Whether this output produces a sequence of items (YES) or a single item (NO, default)
@property (nonatomic, readonly) BOOL isSequence;
/// Whether this output MAY be emitted without a length promise (unbounded). A
/// non-streaming consumer downstream is fed the bounded whole after this cap
/// ends; the runtime refuses an unbounded emission from an output that did not
/// declare this. Default NO.
@property (nonatomic, readonly) BOOL streaming;
@property (nonatomic, readonly, nullable) id metadata;

/**
 * Create an output with media URN
 * @param mediaUrn Media URN (e.g., "media:object")
 * @param name The label a machine takes it by
 * @param outputDescription Description of the output
 * @return A new CSCapOutput instance
 */
+ (instancetype)outputWithMediaUrn:(NSString * _Nonnull)mediaUrn
                              name:(NSString * _Nonnull)name
                 outputDescription:(NSString * _Nonnull)outputDescription;

/** This output, optional (YES) or always produced (NO). */
- (instancetype)outputAsOptional:(BOOL)optional;

/** This output, declared to carry the main input's type unchanged. */
- (instancetype)outputCarryingInput;

/** This output, producing a sequence of items (YES) or one item (NO). */
- (instancetype)outputAsSequence:(BOOL)isSequence;

+ (instancetype)outputWithDictionary:(NSDictionary * _Nonnull)dictionary error:(NSError * _Nullable * _Nullable)error NS_SWIFT_NAME(init(dictionary:error:));

/**
 * Convert output to dictionary representation
 * @return Dictionary representation of the output
 */
- (NSDictionary * _Nonnull)toDictionary;

/**
 * Get the metadata JSON
 * @return The metadata JSON value or nil
 */
- (nullable id)getMetadata;

/**
 * Set the metadata JSON
 * @param metadata The metadata JSON value
 */
- (void)setMetadata:(nullable id)metadata;

/**
 * Clear the metadata JSON
 */
- (void)clearMetadata;

@end

#pragma mark - CSRegisteredBy

/**
 * Registration attribution - who registered a capability and when
 */
@interface CSRegisteredBy : NSObject <NSCopying, NSCoding>

/// Username of the user who registered this capability
@property (nonatomic, readonly) NSString *username;

/// ISO 8601 timestamp of when the capability was registered
@property (nonatomic, readonly) NSString *registeredAt;

/**
 * Create a new registration attribution
 * @param username The username of the user who registered this capability
 * @param registeredAt ISO 8601 timestamp of when the capability was registered
 * @return A new CSRegisteredBy instance
 */
+ (instancetype)registeredByWithUsername:(NSString *)username
                            registeredAt:(NSString *)registeredAt;

/**
 * Create from a dictionary representation
 * @param dictionary The dictionary containing registration data
 * @param error Error pointer for validation errors
 * @return A new CSRegisteredBy instance or nil on error
 */
+ (nullable instancetype)registeredByWithDictionary:(NSDictionary *)dictionary
                                              error:(NSError * _Nullable * _Nullable)error;

/**
 * Convert to dictionary representation
 * @return Dictionary representation of the registration attribution
 */
- (NSDictionary *)toDictionary;

@end

@class CSMediaDef;
@class CSDimRef;

#pragma mark - CSCap

/**
 * Formal cap definition.
 *
 * Caps reference media URNs only — media defs themselves are
 * resolved through the unified `CSFabricRegistry`. Cap definitions
 * never embed media defs.
 */
@interface CSCap : NSObject <NSCopying, NSCoding>

/// Formal cap URN with hierarchical naming
@property (nonatomic, readonly) CSCapUrn *capUrn;

/// Per-definition version. 0 means v0 (pre-versioning). >= 1 means the cap is
/// published at a versioned path and pinned by the manifest at that defver.
/// Omitted from serialization when 0; deserialized as 0 when absent.
@property (nonatomic) uint32_t version;

/// Human-readable title of the capability (required)
@property (nonatomic, readonly) NSString *title;

/// Optional description
@property (nonatomic, readonly, nullable) NSString *capDescription;

/// Optional long-form markdown documentation.
///
/// Rendered in capability info panels, the cap navigator,
/// capdag-dot-com, and anywhere else a rich-text explanation of the
/// cap is useful. Authored as a triple-quoted literal string in the
/// source TOML so newlines and markdown punctuation pass through
/// unchanged.
///
/// Only what is specific to this cap: what the dims it was built from mean is
/// documented with each dim (see `dims`).
@property (nonatomic, readonly, nullable) NSString *documentation;

/// The dims this cap was built from, and the value chosen from each, in the
/// order its source references them (JSON: `dims`). Each dim is published on
/// its own (`-[CSFabricRegistry getDim:completion:]`) with its documentation
/// and each value's; a reader shows that beside `documentation`. Empty when the
/// cap was built from no dim, and then omitted from serialization. Names each
/// dim at most once (`CSCheckDimRefs`). Descriptive only: matching and
/// dispatch never read it.
@property (nonatomic, copy) NSArray<CSDimRef *> *dims;

/// Optional metadata as key-value pairs
@property (nonatomic, readonly) NSDictionary<NSString *, NSString *> *metadata;

/// Globally-unique names that select this cap in both the capdag CLI and the
/// direct cartridge CLI. Replaces the former non-unique `command`. At least
/// one; uniqueness is enforced at publish.
@property (nonatomic, readonly) NSArray<NSString *> *aliases;

/// YES when this cap is a generic-input dispatch umbrella: a valid alias target
/// never backed by a cartridge and never a runnable graph edge. Absent in the
/// wire form means NO.
@property (nonatomic, readonly) BOOL isAbstract;

/// Whether the cap's main input is an instruction and not a text to work on
/// (metadata main_input, whose one value is "instruction"): text generated from a
/// prompt. The planner takes no such cap as a step by itself; a machine that names
/// it runs it. A cap that says nothing works on what it is given.
- (BOOL)takesInstruction;

/// Cap arguments (new unified args array)
@property (nonatomic, readonly) NSArray<CSCapArg *> *args;

/// Every output the cap declares: exactly one is the main output, the one
/// whose media URN is the cap URN's out= (none when out= is media:void).
@property (nonatomic, readonly) NSArray<CSCapOutput *> *outputs;

/// Arbitrary metadata as JSON object
@property (nonatomic, readonly, nullable) NSDictionary *metadataJSON;

/// Registration attribution - who registered this capability and when
@property (nonatomic, readonly, nullable) CSRegisteredBy *registeredBy;

/// Model types this cap supports (JSON: `supported_model_types`).
/// Omitted from serialization when empty.
@property (nonatomic, readonly) NSArray<NSString *> *supportedModelTypes;

/// The cap's model-spec argument into `*outArg`: the one whose media URN
/// conforms to `CSMediaModelSpec`, or nil when the cap takes no model spec.
/// NO, with `*error` naming the cap, when it declares two. Mirrors Rust
/// `Cap::model_spec_arg`.
- (BOOL)modelSpecArg:(CSCapArg *_Nullable *_Nonnull)outArg error:(NSError *_Nullable *_Nullable)error;

/// The model a run of this cap uses when none is named into `*outSpec`: its
/// model-spec argument's `defaultValue`, the value a run applies; nil when the
/// cap takes no model spec or the argument declares no default. Mirrors Rust
/// `Cap::default_model_spec`.
- (BOOL)defaultModelSpec:(NSString *_Nullable *_Nonnull)outSpec error:(NSError *_Nullable *_Nullable)error;


/**
 * Create a fully specified cap.
 *
 * Caps reference media URNs only; the unified `CSFabricRegistry`
 * resolves them. There is no inline media-defs parameter.
 */
+ (instancetype)capWithUrn:(CSCapUrn * _Nonnull)capUrn
                     title:(NSString * _Nonnull)title
                   aliases:(NSArray<NSString *> * _Nonnull)aliases
               description:(nullable NSString *)description
             documentation:(nullable NSString *)documentation
                  metadata:(NSDictionary<NSString *, NSString *> * _Nonnull)metadata
                      args:(NSArray<CSCapArg *> * _Nonnull)args
                   outputs:(NSArray<CSCapOutput *> * _Nonnull)outputs
              metadataJSON:(nullable NSDictionary *)metadataJSON;

/**
 * The standard definition of CAP_IDENTITY: the categorical identity, which
 * echoes its input unchanged — its one arg `input` and its one output
 * `output`, both `media:`. Mandatory in every capability set; every capdag
 * implementation defines it the same.
 */
+ (instancetype)identityCap;

/**
 * Create a cap with URN, title and aliases (minimal constructor)
 * @param capUrn The cap URN
 * @param title The human-readable title (required)
 * @param aliases The globally-unique alias names (at least one)
 * @return A new CSCap instance
 */
+ (instancetype)capWithUrn:(CSCapUrn * _Nonnull)capUrn
                     title:(NSString * _Nonnull)title
                   aliases:(NSArray<NSString *> * _Nonnull)aliases;

/**
 * Create a cap from a dictionary representation
 * @param dictionary The dictionary containing cap data
 * @param error Pointer to NSError for error reporting
 * @return A new CSCap instance, or nil if parsing fails
 */
+ (instancetype)capWithDictionary:(NSDictionary * _Nonnull)dictionary error:(NSError * _Nullable * _Nullable)error NS_SWIFT_NAME(init(dictionary:error:));

/**
 * Convert cap to dictionary representation
 * @return Dictionary representation of the cap
 */
- (NSDictionary * _Nonnull)toDictionary;


/**
 * Whether this cap, as a candidate, can serve the request
 * (-[CSCapUrn isDispatchable:]).
 * @param request The request string
 * @return YES if this cap serves the request
 */
- (BOOL)acceptsRequest:(NSString * _Nonnull)request;

/**
 * Check if this cap conforms to the given request pattern
 * Equivalent to [request.capUrn accepts:self.capUrn]
 * @param request The request cap URN
 * @return YES if this cap conforms to the request
 */
- (BOOL)conformsToRequest:(CSCapUrn * _Nonnull)request;

/**
 * Check if this cap is more specific than another
 * @param other The other cap to compare with
 * @return YES if this cap is more specific
 */
- (BOOL)isMoreSpecificThan:(CSCap * _Nonnull)other;

/**
 * Get a metadata value by key
 * @param key The metadata key
 * @return The metadata value or nil if not found
 */
- (nullable NSString *)metadataForKey:(NSString * _Nonnull)key;

/**
 * Check if this cap has specific metadata
 * @param key The metadata key to check
 * @return YES if the metadata key exists
 */
- (BOOL)hasMetadataForKey:(NSString * _Nonnull)key;

/**
 * Get the cap URN as a string
 * @return The cap URN string
 */
- (NSString *)urnString;

/**
 * Get the cap's aliases (globally-unique selection names).
 * @return The alias array (never empty)
 */
- (NSArray<NSString *> *)getAliases;

/**
 * The primary (first) alias, for single-name display.
 * @return The first alias, or an empty string if somehow none.
 */
- (NSString *)primaryAlias;

/**
 * Whether name is one of this cap's aliases (exact match).
 * @param name The alias to test
 * @return YES if present
 */
- (BOOL)hasAlias:(NSString * _Nonnull)name;

/** Every output the cap declares. */
- (NSArray<CSCapOutput *> *)getOutputs;

/**
 * The main output: the one whose media URN is the cap URN's out=, by
 * tagged-URN equivalence. Nil for a cap whose out= is media:void (RULE21).
 */
- (nullable CSCapOutput *)mainOutput;

/** The output a media URN identifies, by tagged-URN equivalence, or nil. */
- (nullable CSCapOutput *)outputByUrn:(NSString * _Nonnull)mediaUrn;

/** The output a machine names, or nil. */
- (nullable CSCapOutput *)outputNamed:(NSString * _Nonnull)name;

/** The argument a machine names, or nil. */
- (nullable CSCapArg *)argNamed:(NSString * _Nonnull)name;

/** Replace the outputs this cap declares. */
- (void)setOutputs:(NSArray<CSCapOutput *> * _Nonnull)outputs;

/** Add an output. */
- (void)addOutput:(CSCapOutput * _Nonnull)output;

/**
 * Get all arguments
 * @return Array of all arguments
 */
- (NSArray<CSCapArg *> *)getArgs;

/**
 * Get required arguments
 * @return Array of required arguments
 */
- (NSArray<CSCapArg *> *)getRequiredArgs;

/**
 * Get optional arguments
 * @return Array of optional arguments
 */
- (NSArray<CSCapArg *> *)getOptionalArgs;

/**
 * Add an argument
 * @param arg The argument to add
 */
- (void)addArg:(CSCapArg * _Nonnull)arg;

/**
 * Return the argument whose stdin source is equivalent to this cap's in= spec.
 * Void-input caps return nil. A non-void cap without this argument violates the
 * registry invariant and raises NSInternalInconsistencyException.
 */
- (nullable CSCapArg *)mainInputArg;

/** Cardinality of the declared main input. Void-input caps are scalar. */
- (BOOL)primaryInputIsSequence;

/** Whether the declared main input is consumed without a length promise
 *  (CSCapArg.streaming). Void-input caps do not stream. */
- (BOOL)primaryInputStreams;

/** Whether the main output may be emitted without a length promise
 *  (CSCapOutput.streaming). A cap without one does not stream. */
- (BOOL)outputStreams;

/**
 * Find an argument by media URN
 * @param mediaUrn The media URN to find
 * @return The argument or nil if not found
 */
- (nullable CSCapArg *)findArgByMediaUrn:(NSString * _Nonnull)mediaUrn;

/**
 * Get positional arguments (sorted by position)
 * @return Array of arguments with position sources
 */
- (NSArray<CSCapArg *> *)getPositionalArgs;

/**
 * Get flag arguments
 * @return Array of arguments with cli_flag sources
 */
- (NSArray<CSCapArg *> *)getFlagArgs;

/**
 * Get stdin media URN from args (first stdin source found)
 * @return The stdin media URN or nil
 */
- (nullable NSString *)getStdinMediaUrn;

/**
 * Check if this cap accepts stdin
 * @return YES if any argument has a stdin source
 */
- (BOOL)acceptsStdin;

/**
 * Get the metadata JSON
 * @return The metadata JSON dictionary or nil
 */
- (nullable NSDictionary *)getMetadataJSON;

/**
 * Set the metadata JSON
 * @param metadata The metadata JSON dictionary
 */
- (void)setMetadataJSON:(nullable NSDictionary *)metadata;

/**
 * Clear the metadata JSON
 */
- (void)clearMetadataJSON;

@end

NS_ASSUME_NONNULL_END
