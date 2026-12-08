//
//  CSFabricRegistry.h
//  CapDAG
//
//  Unified Fabric Registry — replaces what used to be a separate
//  cap registry and media-URN registry. Holds cap definitions, media
//  defs, aliases and dims together with a single HTTP client and one
//  disk cache: the folder of the fabric manifest version the registry is
//  pinned at, `<NSCachesDirectory>/capdag/<charter slug>/v<N>/`, holding
//  `manifest.json`, `media_index.json` (which of the manifest's media
//  definitions are file types and which are live feeds, with the hash of the
//  manifest file they were worked out from), `ends_on.json` (which of them each
//  graph node asked about ends on, with the same hash) and `caps/`, `media/`, `aliases/` and `dims/`, each
//  definition at `<kind>/<sha256 of its key>/<defver>.json`.
//

#import <Foundation/Foundation.h>

@class CSCap, CSCapUrn, CSMediaUrn, CSStoredDim, CSCharter;

NS_ASSUME_NONNULL_BEGIN

/// The domain of every error this registry reports.
extern NSErrorDomain const CSFabricRegistryErrorDomain;

/// The codes of the registry's dim errors (domain
/// `CSFabricRegistryErrorDomain`). The reference's error kind is named with
/// each.
typedef NS_ERROR_ENUM(CSFabricRegistryErrorDomain, CSFabricRegistryDimErrorCode) {
    /// ValidationError: a string that is no dim name was asked for.
    CSFabricRegistryErrorInvalidDimName = 1050,
    /// NotFound: the pinned manifest does not list the dim. Decided before
    /// any fetch.
    CSFabricRegistryErrorDimNotInManifest = 1052,
    /// ParseError: a dim body the registry served is not the dim asked for
    /// (unparseable, an unknown field, another name, another version).
    CSFabricRegistryErrorDimParse = 1053,
    /// ValidationError: a dim body does not hold (`-[CSStoredDim validate:]`).
    CSFabricRegistryErrorDimInvalid = 1054,
    /// ValidationError: a definition names a value its dim does not declare.
    CSFabricRegistryErrorDimValueUndeclared = 1055,
    /// ValidationError: a definition's `dims` names a dim twice, or a non-dim.
    CSFabricRegistryErrorDimRefsInvalid = 1056,
    /// CacheError: a fetched dim could not be written to the disk cache.
    CSFabricRegistryErrorDimUnavailable = 1057,
    /// The manifest is not one this library reads (for one, it has no `dims`
    /// map).
    CSFabricRegistryErrorManifestInvalid = 1059,
};

/// The codes of what a fetch from the registry came to (domain
/// `CSFabricRegistryErrorDomain`).
typedef NS_ERROR_ENUM(CSFabricRegistryErrorDomain, CSFabricRegistryFetchErrorCode) {
    /// NotFound: the registry's answer is that it does not hold the object —
    /// it answered 404 (or 410) for it. Nothing else is reported as missing.
    CSFabricRegistryErrorNotFound = 1060,
    /// FetchFailed: the fetch brought back no body — the registry refused it,
    /// or did not answer. The userInfo carries what was fetched, the URL, the
    /// manifest version and the cause (the `CSFabricFetch…Key` keys).
    CSFabricRegistryErrorFetchFailed = 1061,
    /// Pending: the pinned manifest names the definition, it is not in
    /// memory, and it has not been fetched. Only a synchronous lookup says
    /// this.
    CSFabricRegistryErrorPending = 1062,
};

/// userInfo keys of a `CSFabricRegistryErrorFetchFailed` error: what was
/// fetched (NSString), its URL (NSString), the fabric manifest version
/// (NSNumber), the cause (NSString: `status`, `timed_out` or `transport`),
/// and for `status` the HTTP status (NSNumber).
extern NSString * const CSFabricFetchWhatKey;
extern NSString * const CSFabricFetchURLKey;
extern NSString * const CSFabricFetchManifestVersionKey;
extern NSString * const CSFabricFetchCauseKey;
extern NSString * const CSFabricFetchStatusKey;

/// The code of the registry's disk-cache errors (domain
/// `CSFabricRegistryErrorDomain`; the reference's CacheError): a cache file or
/// folder that cannot be read, written, made or removed, and a cache entry or
/// cached manifest that is corrupt — there, but unreadable, unparseable, or
/// not the definition and version its path names. A corrupt entry's message
/// names its file and says to remove it, or run `capdag cache clear`; the
/// file is left where it is.
typedef NS_ERROR_ENUM(CSFabricRegistryErrorDomain, CSFabricRegistryCacheErrorCode) {
    CSFabricRegistryErrorCache = 1063,
};

/// The code of the error that says the fabric's file media types cannot be
/// told (domain `CSFabricRegistryErrorDomain`; the reference's FileTypes): a
/// file media definition of the pinned manifest could not be loaded (the
/// message names every one and why), or the manifest names a media definition
/// by something that is no media URN (the message names the manifest version
/// and the entry).
typedef NS_ERROR_ENUM(CSFabricRegistryErrorDomain, CSFabricRegistryFileTypesErrorCode) {
    CSFabricRegistryErrorFileTypes = 1064,
};

/// The code of the error that says the fabric's capabilities are not all known
/// (domain `CSFabricRegistryErrorDomain`; the reference's Caps): a cap the
/// pinned manifest names could not be loaded. The message names every one and
/// why.
typedef NS_ERROR_ENUM(CSFabricRegistryErrorDomain, CSFabricRegistryCapsErrorCode) {
    CSFabricRegistryErrorCaps = 1065,
};

/// The code of the error that says a stored media definition is not one this
/// library reads (domain `CSFabricRegistryErrorDomain`; the reference's
/// ParseError): its `extensions` is not a list of strings, or its `title` is
/// not a non-empty string.
typedef NS_ERROR_ENUM(CSFabricRegistryErrorDomain, CSFabricRegistryMediaDefErrorCode) {
    CSFabricRegistryErrorMediaDefInvalid = 1066,
};

/// The kind of thing a fabric alias resolves to. An alias target is always a
/// URN; the kind is determined by the URN prefix.
typedef NS_ENUM(NSInteger, CSAliasTargetKind) {
    CSAliasTargetKindCap,
    CSAliasTargetKindMedia,
};

/// A contiguous token "looks like a URN" iff it contains ':'. Every tagged
/// URN has the shape prefix:..., so the presence of ':' is the unambiguous
/// discriminator between a URN and an alias name.
BOOL CSTokenIsURN(NSString *token);

/// Complement of CSTokenIsURN: a colon-free token is an alias candidate
/// (still subject to CSNormalizeAliasName validation).
BOOL CSIsAliasToken(NSString *token);

/// Normalize and validate an alias name. Lowercases the input, then requires
/// it non-empty, free of ':' (so it can never look like a tagged URN), free
/// of whitespace, and matching [a-z0-9._-]+. Returns the canonical lowercased
/// name, or nil + error — there is no lenient path.
NSString *_Nullable CSNormalizeAliasName(NSString *name, NSError *_Nullable *_Nullable error);

/// Classify an alias target URN by prefix. Returns YES + writes *outKind on a
/// cap or media URN; returns NO for anything else.
BOOL CSClassifyAliasTarget(NSString *target, CSAliasTargetKind *_Nullable outKind);

/// Whether a value of the stored media definition `definition` (a spec
/// dictionary this registry holds) can begin or end a planned machine (a
/// strand bookend): its `extensions` list a file extension, so it can be read
/// from a file or saved as one. The one rule every planner graph marks its
/// bookends by. Answers YES and writes *outIsBookend; answers NO with a
/// `CSFabricRegistryErrorMediaDefInvalid` error naming the definition when its
/// `extensions` is there and is not a list of strings. Mirrors Rust
/// `StoredMediaDef::is_bookend`.
BOOL CSStoredMediaDefIsBookend(NSDictionary *definition, BOOL *outIsBookend, NSError *_Nullable *_Nullable error);

/**
 * CSFabricRegistryConfig: what a fabric registry client is asked to use.
 *
 * The ANCHOR names the registry and is all a client is told; where its
 * manifest and definitions are, and the folder its cache lives in, come from
 * the registry's charter. Sources, in priority order: +configWithAnchor:, then
 * CDG_FABRIC_REGISTRY_URL, then MachineFabric's production fabric.
 */
@interface CSFabricRegistryConfig : NSObject

/** The anchor of the fabric registry (e.g. "https://fabric.capdag.com"). */
@property (nonatomic, copy) NSString *anchor;

/// The anchor from CDG_FABRIC_REGISTRY_URL, falling back to
/// https://fabric.capdag.com.
+ (instancetype)defaultConfig;

/// The fabric registry chartered at `anchor`.
+ (instancetype)configWithAnchor:(NSString *)anchor;

@end

/**
 * CSFabricRegistry: unified registry for cap definitions AND media
 * specs, with local caching.
 *
 * Atomic cap fetch: a cap is only cached after every media URN it
 * references (in_spec, out_spec, every arg.media_urn, every stdin
 * source, output.media_urn) has also been successfully fetched. The
 * bare `media:` wildcard is excluded from the recursive fetch.
 *
 * A cap or media def is likewise cached only once every dim it names
 * (`dims`) is cached, at the version the manifest pins, with the value it
 * names — so a reader holding a cached definition can always read the
 * documentation of the dims it was built from (`getCachedDim:`).
 *
 * The file media types an extension names come from the whole pinned
 * manifest (fileMediaForExtension:completion:): every media definition whose
 * URN carries the `ext=` file-type tag. They load the first time a file's
 * type is asked, never at construction.
 */
/// What the planner needs of a fabric registry.
///
/// Declared beside the registry rather than beside its consumer so that the one
/// real implementer is compiled against it: a protocol whose only implementer
/// does not conform is not a contract, it is a crash waiting for the first
/// caller. `CSFabricRegistry` below conforms.
@protocol CSFabricRegistryProtocol <NSObject>
- (void)getCachedCaps:(void (^)(NSArray<CSCap *> * _Nullable caps, NSError * _Nullable error))completion;
- (void)getMediaDef:(NSString *)urn completion:(void (^)(NSDictionary * _Nullable spec, NSError * _Nullable error))completion;
@end

@interface CSFabricRegistry : NSObject <CSFabricRegistryProtocol>

/** The current registry configuration */
@property (nonatomic, readonly) CSFabricRegistryConfig *config;

/// The charter of the registry this client reads: its slug names the cache
/// folder, and its locations are where every object is fetched from.
@property (nonatomic, readonly) CSCharter *charter;

/// The fabric manifest version this registry is pinned to.
@property (nonatomic, readonly) uint32_t manifestVersion;

/// Initialize with default configuration.
- (instancetype)init;

/// Initialize with the supplied configuration. The registry's charter is
/// resolved first — the one stored in the cache when one is stored for this
/// anchor, else fetched from the anchor and stored — and everything after it
/// is read from the charter. Blocks on the network when the charter or the
/// pinned manifest is not cached, and raises when neither disk nor network
/// supplies them. Then reads from the disk cache each definition the manifest
/// pins. Raises `CSFabricRegistryCacheError` when the cache cannot be used: a
/// cached manifest or entry that is corrupt (the reason names the file), or a
/// cache folder or file that cannot be made; the NSError
/// (`CSFabricRegistryErrorCache`) is in the exception's userInfo under
/// NSUnderlyingErrorKey.
- (instancetype)initWithConfig:(CSFabricRegistryConfig *)config;

/// Initialize against the fabric registry chartered at `anchor`.
- (instancetype)initWithAnchor:(NSString *)anchor;

/// Test constructor: empty registry pinned at manifest v1 so test helpers flow
/// caps/media/aliases into the manifest at their declared version. Its charter
/// is +publisherLayoutCharterForAnchor:slug: of the default anchor, its cache
/// folder `<capdagCacheRoot>/test-fabric/v1`, and it never touches the network.
- (instancetype)initForTest;

/// The directory every registry's cache folder lives under:
/// `<NSCachesDirectory>/capdag`. A registry's own folder is its charter's
/// slug, so two registries never share one, whatever their URLs look like — a
/// cache populated from one fabric can never satisfy lookups against another,
/// which serves DIFFERENT bytes for the same URN and version.
+ (NSString *)capdagCacheRoot;

/// The cache folder of the manifest version this registry is pinned at,
/// `<capdagCacheRoot>/<charter slug>/v<N>`. Definitions live at
/// `<kind>/<sha256>/<defver>.json` and the manifest at `manifest.json`. Each
/// entry is replaced whole (written to `.<entry>.<pid>-<n>.tmp` beside it and
/// renamed over it), so a reader never sees part of one. Exposed so admin
/// surfaces can report the folder they clear. Mirrors Rust `cache_dir`.
@property (nonatomic, readonly, copy) NSString *cacheDirectory;

/// The charter of a fabric published at `anchor` the way the publisher lays a
/// fabric out (`fabric/src/fabric.js`), named `slug`. For a registry that is
/// never fetched: the test constructors, and tests of where things are.
+ (CSCharter *)publisherLayoutCharterForAnchor:(NSString *)anchor slug:(NSString *)slug;

/// The charter of the fabric registry at `anchor`: the one stored under
/// `cacheRoot` for it, else fetched from the anchor and stored in the folder
/// its slug names. A fabric's contents carry no signature, so no content
/// environment is expected of its charter. Mirrors Rust `resolve_charter`
/// (which also verifies the signature; see CSCharter.h).
+ (nullable CSCharter *)resolveCharterForAnchor:(NSString *)anchor
                                      cacheRoot:(NSString *)cacheRoot
                                        session:(NSURLSession *)session
                                          error:(NSError *_Nullable *_Nullable)error;

// MARK: Cap surface

/// Get a cap from the in-memory cache or fetch it (atomically — see
/// class-level docs). Completion always fires with cap or error.
- (void)getCapWithUrn:(NSString *)urn
           completion:(void (^)(CSCap *_Nullable cap, NSError *_Nullable error))completion;

/// Get multiple caps. Fails if any cap is not available.
- (void)getCapsWithUrns:(NSArray<NSString *> *)urns
             completion:(void (^)(NSArray<CSCap *> *_Nullable caps, NSError *_Nullable error))completion;

/// Validate a local cap against its canonical definition.
- (void)validateCap:(CSCap *)cap completion:(void (^)(NSError * _Nullable error))completion;

/// Why `cap` cannot be held under the pinned manifest: one line for each
/// shape of a media URN it names that the manifest holds no definition of,
/// "cap '<c>' references media URN '<m>', whose shape '<s>' is not in manifest
/// v<N>", as fetching the cap from the registry refuses it. Empty when every
/// shape is published. A cap a cartridge declares itself (a development
/// cartridge's) names the fabric's types, so it is held to this before it is
/// used. Nil, with the error naming it, when a media URN the cap names does
/// not parse. Synchronous, network-free. Mirrors Rust `unpublished_shapes`.
- (nullable NSArray<NSString *> *)unpublishedShapesForCap:(CSCap *)cap
                                                    error:(NSError *_Nullable *_Nullable)error
    NS_SWIFT_NAME(unpublishedShapes(for:));

/// Check whether a cap URN is currently in the in-memory cap cache.
/// Synchronous, network-free.
- (BOOL)capExists:(NSString *)urn;

/// All currently cached caps (snapshot).
- (NSArray<CSCap *> *)getCachedCaps;

/// The cached caps, delivered to a completion block — the `CSFabricRegistryProtocol`
/// form. The cache is already in memory, so this completes synchronously on the
/// calling thread; the block exists because the protocol's other member genuinely
/// needs one.
- (void)getCachedCaps:(void (^)(NSArray<CSCap *> * _Nullable caps, NSError * _Nullable error))completion;

/// Every cap the pinned manifest names — the whole capability graph of the
/// fabric — in URN order.
///
/// The caps not in memory yet are fetched, 16 at a time, each with the media
/// definitions and dims it names (getCapWithUrn:completion:'s atomic fetch),
/// and kept in this manifest version's cache; a later call fetches nothing.
/// What it answers never depends on what earlier calls happened to fetch.
///
/// A cap that cannot be had fails the call (`CSFabricRegistryErrorCaps`,
/// naming each one and why: a refused or unanswered fetch, a definition the
/// registry does not hold): an answer from part of the fabric's caps would be
/// a wrong answer. Mirrors Rust `manifest_caps`.
- (void)getManifestCaps:(void (^)(NSArray<CSCap *> *_Nullable caps, NSError *_Nullable error))completion;

// MARK: Media-def surface

/// Every media URN the pinned manifest publishes a definition for, in no
/// particular order. Nothing is fetched: the definitions themselves are had
/// with getMediaDef:completion:. A manifest entry that is no media URN is a
/// `CSFabricRegistryErrorManifestInvalid` error naming the manifest version and
/// the entry. Mirrors Rust `manifest_media_urns`.
- (nullable NSArray<CSMediaUrn *> *)manifestMediaUrns:(NSError *_Nullable *_Nullable)error;

/// Each of `nodes` that ends on the media the pinned manifest publishes, keyed
/// by the node's URN (-[CSMediaUrn toString]), with what the proved model's
/// endsOn answers for it: for each of its parts, the first published
/// definition the same as it, read complete, in structural order. `media:`
/// takes anything and names no definition, so it is not among them.
///
/// The answers are worked out once per node for the manifest this registry is
/// pinned at, and kept beside its manifest file (`ends_on.json`, with the
/// sha256 of the manifest file): a node asked about before, by this program
/// or an earlier one, is answered without reading the manifest's media at all.
/// A manifest entry that is no media URN is a
/// `CSFabricRegistryErrorManifestInvalid` error, and kept answers that cannot
/// be read a `CSFabricRegistryErrorCache` error, naming them. Mirrors Rust
/// `nodes_ending_on_published`.
- (nullable NSDictionary<NSString *, NSArray<CSMediaUrn *> *> *)nodesEndingOnPublished:(NSArray<CSMediaUrn *> *)nodes
                                                                                  error:(NSError *_Nullable *_Nullable)error;

/// The fabric's file types that are bookends: every media definition the
/// pinned manifest publishes with an `ext` tag that lists file extensions
/// (CSStoredMediaDefIsBookend), the types a file is detected as, in the
/// structural order of their URNs (-[CSMediaUrn structuralCompare:]), each once
/// up to equivalence. They are loaded as fileMediaForExtension:completion: loads them, so
/// a definition that cannot be had fails the call, naming each one and why. A
/// definition that lists extensions and carries no `ext` tag is a bookend too,
/// and is not among them. Mirrors Rust `file_type_bookends`.
- (void)fileTypeBookends:(void (^)(NSArray<CSMediaUrn *> *_Nullable bookends, NSError *_Nullable error))completion;

/// Every live-source definition the pinned manifest declares: media
/// definitions in the live reference family (CSMediaUrnIsLiveFeed) with the
/// content they pair with their feed (`metadata.content`), what a resolved
/// feed delivers and what a plan begins on as a sequence. Read from the
/// manifest's media index, never the cache alone: no cap names a live
/// reference, so nothing else loads them. The index is read from the manifest
/// once (as fileMediaForExtension:completion: reads it) and held in memory, so
/// asking again parses none of the manifest's media URNs; a manifest entry
/// that is no media URN completes with a `CSFabricRegistryErrorManifestInvalid`
/// error naming it. Each definition is had through
/// getMediaDef:completion:. `@[reference_urn, content_urn, title]` triples,
/// sorted by reference. A definition that cannot be had completes with its
/// error; a live definition without a content pairing is a fabric defect and
/// a CSFabricRegistryErrorCache error. Mirrors Rust `live_source_defs`.
- (void)liveSourceDefs:(void (^)(NSArray<NSArray<NSString *> *> *_Nullable defs, NSError *_Nullable error))completion;

/// Every live output the pinned manifest declares (`metadata.direction =
/// "out"`): `@[reference, content, title]`, the content what the output takes,
/// in reference order. A live definition that says no direction, or another
/// than "in" or "out", is a CSFabricRegistryErrorCache error naming it.
/// Mirrors Rust `live_output_defs`.
- (void)liveOutputDefs:(void (^)(NSArray<NSArray<NSString *> *> *_Nullable defs, NSError *_Nullable error))completion;

/// Get a media def from the in-memory cache or fetch it.
- (void)getMediaDef:(NSString *)urn
          completion:(void (^)(NSDictionary * _Nullable spec, NSError * _Nullable error))completion;

/// Synchronous in-memory lookup of a media def; never touches the network.
/// The def, or nil with `error` saying why it is not at hand: the registry
/// holds none (the manifest does not name it, or its fetch was answered 404),
/// its last fetch was refused or got no answer (`FetchFailed`, with the URL,
/// the status and the manifest version), or it has not been fetched
/// (`Pending`).
- (nullable NSDictionary *)getCachedMediaDef:(NSString *)urn error:(NSError * _Nullable * _Nullable)error;

/// The cached definitions a media URN resolves to: the definition of each
/// shape of its base (`-[CSMediaUrn referenceBase]`, cut by
/// `-[CSMediaUrn splits]`), in the shapes' order. A URN naming one kind gives
/// one; `media:enc=utf8;text=prose|pip-requirements;!ext` gives the pip
/// requirements definition and the prose definition. Synchronous, never
/// touches the network. A URN that does not parse is an error naming it; a
/// shape not at hand is what getCachedMediaDef:error: says of it. Mirrors Rust
/// `get_cached_shape_defs`.
- (nullable NSArray<NSDictionary *> *)getCachedShapeDefs:(NSString *)urn error:(NSError * _Nullable * _Nullable)error;

/// The title of a media URN, as a cap side is titled: the title of each
/// definition it resolves to (getCachedShapeDefs:error:), joined by " or ".
/// A definition whose `title` is not a string, or is empty, is a
/// `CSFabricRegistryErrorMediaDefInvalid` error naming it. Mirrors Rust
/// `get_cached_media_title`.
- (nullable NSString *)getCachedMediaTitle:(NSString *)urn error:(NSError * _Nullable * _Nullable)error;

/// Insert a media def directly into the in-memory cache and register it in
/// the manifest at its declared version. Used for tests and for hydrating from
/// local sources (e.g. cartridge manifests). The manifest is then no longer
/// the file it was read from, so its file types are worked out from it in
/// memory and not kept beside the cached manifest. The def is held under its
/// URN's canonical text; a def without a 'urn' string, or whose URN does not
/// parse, is refused with an error naming it, and nothing is cached. A def at
/// version 0 is listed at the pinned manifest version.
- (BOOL)addMediaDef:(NSDictionary *)spec error:(NSError *_Nullable *_Nullable)error;

/// Name a media definition in the manifest at `defver` without caching it:
/// the registry fetches it from its `definition` location when it is first
/// needed. The manifest is then no longer the file it was read from (see
/// addMediaDef:error:). Test helper; mirrors Rust `list_media_in_manifest_for_test`.
- (void)listMediaInManifestForTest:(NSString *)urn defver:(uint32_t)defver;

/// Name a cap in the manifest at `defver` without caching it: the registry
/// fetches it from its `definition` location when it is first needed. Test
/// helper; mirrors Rust `list_cap_in_manifest_for_test`.
- (void)listCapInManifestForTest:(NSString *)urn defver:(uint32_t)defver;

/// The file the cache keeps the cap `urn` at `defver` in. Test helper.
- (NSString *)capCacheFileForTest:(NSString *)urn defver:(uint32_t)defver;

/// The file media types a file with this extension can be: every media
/// definition (a spec dictionary) of the pinned manifest whose URN carries the
/// `ext=` file-type tag and whose `extensions` list the extension (any case),
/// in the structural order of their URNs (-[CSMediaUrn structuralCompare:]),
/// each once up to equivalence. Empty when the fabric declares no file type
/// for it. A
/// definition without the `ext=` tag is content, never a file type, whatever
/// extensions it lists.
///
/// The first call loads every file media definition the manifest names: those
/// not cached are fetched, 16 at a time, into this manifest version's cache.
/// Which of the manifest's media definitions are file types is read from its
/// media index: worked out once and kept beside the cached manifest
/// (`media_index.json`, with the sha256 of the manifest file), read back while
/// that file is unchanged, and held in memory once read; a kept index that
/// cannot be read is a `CSFabricRegistryErrorCache` error naming its file.
/// Later calls answer from memory; calls made while the types load are
/// answered when they have loaded. A definition that cannot be had fails the
/// call (`CSFabricRegistryErrorFileTypes`, naming each one and why), and a
/// manifest entry that is no media URN fails it with
/// `CSFabricRegistryErrorManifestInvalid`, naming the entry: an answer from
/// part of the fabric's file types would be a wrong answer. Mirrors Rust
/// `file_media_for_extension`.
- (void)fileMediaForExtension:(NSString *)extension
                   completion:(void (^)(NSArray<NSDictionary *> *_Nullable definitions, NSError *_Nullable error))completion;

// MARK: Alias surface

/// Resolve an alias to the cap or media URN it points at (untyped): the
/// completion fires with whatever the alias targets, or an error.
- (void)resolveAlias:(NSString *)name
          completion:(void (^)(NSString *_Nullable target, NSError *_Nullable error))completion;

/// Resolve an alias and assert its target kind. The completion fires with the
/// target URN, or an error if the resolved target is the wrong kind. Pass a
/// negative `expected` (e.g. -1) to accept either kind.
- (void)resolveAliasTyped:(NSString *)name
                 expected:(NSInteger)expected
               completion:(void (^)(NSString *_Nullable target, NSError *_Nullable error))completion;

/// Fetch the full stored alias dict ({name,target,version}) for a name.
- (void)getAlias:(NSString *)name
      completion:(void (^)(NSDictionary *_Nullable alias, NSError *_Nullable error))completion;

/// Look up an alias name's pinned defver under the manifest. Returns 0 and
/// writes *error if the name is malformed or absent from the manifest.
- (uint32_t)aliasDefverFor:(NSString *)name error:(NSError *_Nullable *_Nullable)error;

/// Resolve a cap URN to its pinned defver under the manifest. Returns YES and
/// writes *outDefver on success; returns NO and writes *error when the URN is
/// malformed or not part of the pinned snapshot (a hard NotFound — never a
/// silent flat-path fallback). Mirrors Rust cap_defver_for.
- (BOOL)capDefverFor:(NSString *)urn
              defver:(uint32_t *)outDefver
               error:(NSError *_Nullable *_Nullable)error;

/// Resolve a media URN to its pinned defver under the manifest. Same contract as
/// capDefverFor:defver:error:. The bare `media:` wildcard resolves to 0. Mirrors
/// Rust media_defver_for.
- (BOOL)mediaDefverFor:(NSString *)urn
                defver:(uint32_t *)outDefver
                 error:(NSError *_Nullable *_Nullable)error;

/// Insert an alias ({name,target,version}) directly into the in-memory cache
/// and register its defver in the manifest (test helper). The alias is held,
/// and listed, under its normalized name (CSNormalizeAliasName), and its
/// `name` is that name. An alias whose name is missing or no alias name, or
/// whose version is not a number, is refused with an error naming it, and
/// nothing is cached or listed.
- (BOOL)insertCachedAliasForTest:(NSDictionary *)alias error:(NSError *_Nullable *_Nullable)error;

// MARK: Dim surface

/// A dim's definition — its title, documentation and values, each value with
/// its own — by name, at the version the pinned manifest names: from the
/// cache, else fetched from the registry (`dims/<sha256-of-name>/<defver>.json`)
/// and cached. A string that is no dim name is refused
/// (`CSFabricRegistryErrorInvalidDimName`); a name the manifest does not list is
/// `CSFabricRegistryErrorDimNotInManifest`, decided before any fetch.
- (void)getDim:(NSString *)name
    completion:(void (^)(CSStoredDim *_Nullable dim, NSError *_Nullable error))completion;

/// Synchronous, in-memory-only dim lookup. Every dim a cached cap or media def
/// names is cached with it, so a reader holding a definition from this registry
/// finds its dims here.
- (nullable CSStoredDim *)getCachedDim:(NSString *)name;

/// Look up a dim name's pinned defver under the manifest without fetching the
/// body. Returns 0 and writes *error at v0 or when the manifest does not list
/// the name.
- (uint32_t)dimDefverFor:(NSString *)name error:(NSError *_Nullable *_Nullable)error;

/// Insert a dim directly into the in-memory cache and register its defver in
/// the manifest, bypassing the network (test helper; mirrors
/// insertCachedAliasForTest:error:). A dim whose name is no dim name is
/// refused (`CSFabricRegistryErrorInvalidDimName`, naming it), and nothing is
/// cached or listed.
- (BOOL)insertCachedDimForTest:(CSStoredDim *)dim error:(NSError *_Nullable *_Nullable)error;

/// Insert a cap directly into the in-memory cap cache and register its defver
/// in the manifest (test helper), both under its URN's canonical text. A cap
/// at version 0 is listed at the pinned manifest version.
- (void)insertCachedCapForTest:(CSCap *)cap;

/// The registry-snapshot manifest as a dict ({version,previous,caps,media,
/// aliases,dims}). Test/diagnostic surface.
- (NSDictionary *)manifestDictionary;

// MARK: Cache lifecycle

/// Invalidate every cache of this registry's manifest version: the in-memory
/// definitions and its whole folder on disk, including the cached manifest, so
/// every definition is fetched again (and a registry constructed afterwards
/// fetches the manifest again). Each kind's folder is emptied, never removed;
/// every file at the top of the version's folder (the manifest, the file types
/// kept beside it, and temporary files a killed writer left) is removed; the folders of the layout before
/// per-version folders (`caps`, `media`, `aliases`, `dims` and `manifests`
/// directly in the registry's folder) are removed; other manifest versions'
/// folders and the stored charter are kept. Processes clearing the same cache
/// at once do not fail each other. Answers NO with a
/// `CSFabricRegistryErrorCache` error naming the path that could not be made,
/// read or removed. Mirrors Rust `clear_cache`.
- (BOOL)clearCache:(NSError *_Nullable *_Nullable)error;

@end

/// Convenience function — validates a cap against its canonical
/// definition through the supplied registry.
void CSValidateCapCanonical(CSFabricRegistry *registry, CSCap *cap,
                            void (^completion)(NSError * _Nullable error));

NS_ASSUME_NONNULL_END