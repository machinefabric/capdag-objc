//
//  CSFileMediaDetection.h
//  CapDAG
//
//  What a file is: the one detection every host runs.
//
//  A file's extension names the file media types the fabric declares for it
//  (its candidates: every definition of the pinned manifest that carries the
//  `ext=` file-type tag and lists the extension, in the structural order of
//  their URNs, -[CSFabricRegistry fileMediaForExtension:completion:]). Each
//  candidate is the kind a file may be, read complete: a key it does not name
//  the file does not have. Its content decides between them, by the proved
//  model (capdag/formal/CapDAG/Detect.lean, generated into the
//  CapDAGFormalProgram target):
//
//  - a candidate whose definition declares validation rules the content fails
//    never stands;
//  - a candidate under a cartridge's content-inspection adapter stands only if
//    a consulted cartridge claims the file as it, or as a kind inside it (the
//    adapter speaks for its whole domain);
//  - any other candidate stands if the content met rules it declares, or if it
//    is a base of the extension that no proven candidate is disjoint from: the
//    extension presumes it, and what the bytes prove (rules met, or a
//    cartridge's claim) outweighs that presumption.
//
//  A file two of whose standing candidates no file can be at once is refused,
//  naming both (CSInputResolverErrorTwoKinds): either nothing in its bytes
//  proves either, or its bytes prove both. Of what stands, each line of
//  refinement keeps only its most specific member. A `list` tag stays: it says
//  what the content is (a CSV file is a list of records), never how many
//  values are in transit. What is left is what the file is; more than one is a
//  genuine alternative a host may offer. CSPrimaryMedia picks the one a host
//  that cannot ask uses, of what detection settled.
//
//  Without the bytes (a source named by its extension, a host with no file in
//  hand) a file is one of the kinds its extension names, and so the least type
//  that holds them all, their join (CSExtensionType); an extension whose join
//  has a shape that is no file type names no source and is refused, naming
//  its kinds (CSInputResolverErrorNamesNoSource).
//
//  What this module does itself is the I/O the model is handed: reading the
//  content, evaluating each definition's rules against it, and asking the
//  cartridges.
//
//  Mirrors Rust: capdag/src/input_resolver/detection.rs
//

#import <Foundation/Foundation.h>

@class CSFabricRegistry;
@class CSMediaUrn;

NS_ASSUME_NONNULL_BEGIN

/// The most of a file's content that is read to tell what it is (100 KiB).
/// Mirrors Rust MAX_CONTENT_INSPECTION_BYTES.
FOUNDATION_EXPORT const NSUInteger CSMaxContentInspectionBytes;

#pragma mark - Cartridges

/// Asks one cartridge what a file is, through its adapter-selection cap. The
/// host implements it: it is the side that can reach the cartridges.
/// Mirrors Rust: trait CartridgeAdapterInvoker
@protocol CSCartridgeAdapterInvoker <NSObject>

/// Ask cartridge `cartridgeId` what the file at `filePath` is. The completion
/// gets the media URNs the cartridge claims the file as; nil claims and nil
/// error when the cartridge declines the file; an error when it cannot be
/// asked.
- (void)invokeAdapterSelectionForCartridge:(NSString *)cartridgeId
                                  filePath:(NSString *)filePath
                                completion:(void (^)(NSArray<NSString *> *_Nullable claims,
                                                     NSError *_Nullable error))completion;

@end

/// One cartridge's content-inspection adapter: the cartridge, and the media
/// URN its adapter speaks for.
@interface CSCartridgeAdapter : NSObject

@property (nonatomic, copy, readonly) NSString *cartridgeId;
@property (nonatomic, strong, readonly) CSMediaUrn *adapterUrn;

+ (instancetype)adapterWithCartridgeId:(NSString *)cartridgeId adapterUrn:(CSMediaUrn *)adapterUrn;

@end

/// Where a host's content-inspection adapters come from: which cartridges to
/// consult for a file whose candidates these are.
/// Mirrors Rust: trait AdapterSource
@protocol CSAdapterSource <NSObject>

- (NSArray<CSCartridgeAdapter *> *)adaptersForCandidates:(NSArray<CSMediaUrn *> *)candidates;

@end

/// A host with no content-inspection adapters. Mirrors Rust: NoAdapters
@interface CSNoAdapters : NSObject <CSAdapterSource>
@end

/// A host that asks no cartridge: it has none to ask. Being asked is a broken
/// invariant (a host with no adapters was asked to consult a cartridge), and
/// raises NSInternalInconsistencyException. Mirrors Rust: NoInvoker
@interface CSNoInvoker : NSObject <CSCartridgeAdapterInvoker>
@end

#pragma mark - What a file is

/// What a file is. Mirrors Rust: FileMedia
@interface CSFileMedia : NSObject

@property (nonatomic, copy, readonly) NSString *path;
@property (nonatomic, readonly) uint64_t sizeBytes;
/// The file's extension, lowercased.
@property (nonatomic, copy, readonly) NSString *extension;
/// Every file media type the fabric declares for the extension.
@property (nonatomic, copy, readonly) NSArray<NSString *> *candidates;
/// What the file is: one entry, or several genuine alternatives, in the
/// candidates' order. Never empty.
@property (nonatomic, copy, readonly) NSArray<NSString *> *media;

+ (instancetype)fileMediaWithPath:(NSString *)path
                        sizeBytes:(uint64_t)sizeBytes
                        extension:(NSString *)extension
                       candidates:(NSArray<NSString *> *)candidates
                            media:(NSArray<NSString *> *)media;

/// The one media a host that cannot ask labels the file with: the primary of
/// what detection settled (CSPrimaryMedia).
- (NSString *)primary;

@end

/// One file media type a file's extension names, with the validation rules its
/// definition declares (the definition's `validation` object, or nil).
/// Mirrors Rust: FileMediaCandidate
@interface CSFileMediaCandidate : NSObject
@property (nonatomic, strong) CSMediaUrn *urn;
@property (nonatomic, copy, nullable) NSDictionary *validation;
@end

/// Two standing candidates no file is both, for which detection refuses a
/// file: both unproven, or both proven by its bytes.
/// Mirrors Rust: TwoKinds
@interface CSTwoKinds : NSObject
@property (nonatomic, strong, readonly) CSMediaUrn *first;
@property (nonatomic, strong, readonly) CSMediaUrn *second;
/// Whether the file's bytes prove both; otherwise nothing proves either.
@property (nonatomic, readonly) BOOL proven;
@end

/// The candidates that stand (the model's `stands`), in the candidates'
/// order, given what was read of the file (`content`, at most the inspection
/// window, and `whole`, whether it is the whole file), the consulted adapters'
/// URNs and what their cartridges claimed. nil with `refused` set when two standing candidates are kinds no
/// file is at once (the model's `refusal`); nil with `failure` set when a
/// definition's rules cannot be read, naming it.
/// Mirrors Rust: surviving_candidates
NSArray<CSMediaUrn *> *_Nullable CSSurvivingCandidates(NSData *content,
                                                       BOOL whole,
                                                       NSArray<CSFileMediaCandidate *> *candidates,
                                                       NSArray<CSMediaUrn *> *owners,
                                                       NSArray<CSMediaUrn *> *claims,
                                                       CSTwoKinds *_Nullable *_Nonnull refused,
                                                       NSString *_Nullable *_Nonnull failure);

/// Of what stands, the most specific member of each line of refinement (the
/// model's `mostSpecific`), in order, written as capdag writes media URNs.
/// Mirrors Rust: settle, with no value adapters
NSArray<NSString *> *CSSettle(NSArray<CSMediaUrn *> *survivors);

/// The one media a host that cannot ask uses, of what detection settled
/// (CSFileMedia.media): the most specific, the first of them on a tie (the
/// model's `primary`). It is taken only of what detection settles, never of
/// the kinds an extension names (CSExtensionMedia), which it would choose
/// among by their order: a file known by its name alone is their join
/// (CSExtensionType). nil with no error only for an empty list; nil with
/// `error` set when a member is no media URN, naming it.
/// Mirrors Rust: primary_media
NSString *_Nullable CSPrimaryMedia(NSArray<NSString *> *media, NSError *_Nullable *_Nullable error);

/// What a file is, by its extension and its content: the one detection every
/// host runs (see the top of this header). A host with no cartridges passes
/// CSNoAdapters and CSNoInvoker. The completion gets what the file is, or an
/// error in CSInputResolverErrorDomain: NoExtension, UnknownExtension (the
/// fabric declares no file type for the extension), FabricUnavailable (the
/// fabric's file types could not be loaded; the reason says why), NotFound,
/// PermissionDenied, IOError, TwoKinds (two standing candidates are kinds no
/// file is at once), or InspectionFailed (its content is none of the
/// candidates, a definition declares an invalid validation pattern, or a
/// definition has no valid URN).
///
/// This library has no value adapters (Rust's ValueAdapterRegistry): what
/// stands is kept as the fabric declares it, as the reference does with an
/// empty value adapter registry.
/// Mirrors Rust: detect_file_media
void CSDetectFileMedia(NSString *path,
                       CSFabricRegistry *registry,
                       id<CSAdapterSource> adapters,
                       id<CSCartridgeAdapterInvoker> invoker,
                       void (^completion)(CSFileMedia *_Nullable found, NSError *_Nullable error));

/// What a file with this extension may be before its content is read: the
/// kinds its extension names, in the candidates' order, each read complete.
/// With no rules read and no cartridge asked, the model's rule keeps every
/// base (`bases_stand`). A file of the extension is one of them, and their
/// join is what it is by its name alone (CSExtensionType); none of them is
/// what it is by its name. Errors as CSDetectFileMedia's, before any content
/// is read. Mirrors Rust: extension_media
void CSExtensionMedia(NSString *extension,
                      CSFabricRegistry *registry,
                      void (^completion)(NSArray<NSString *> *_Nullable media, NSError *_Nullable error));

/// What a file is by its extension alone, for a host without its bytes: the
/// join of the kinds its extension names (CSExtensionMedia), the least type
/// that holds every one of them (`.txt` is
/// `media:enc=utf8;ext=txt;text=prose|pip-requirements`). A plan begins on it
/// only when every shape it may have, read complete, is a file type of the
/// fabric, as the planner admits a source (-[CSMediaUrn endsOn:] over
/// -[CSFabricRegistry fileTypeBookends:]); an extension whose join has a shape
/// that is no file type names no source, and is refused naming its kinds
/// (CSInputResolverErrorNamesNoSource): `.ts`, TypeScript or a transport
/// stream, joins to a type one of whose shapes is UTF-8 text with `ext=ts`.
/// Other errors as CSExtensionMedia's, and FabricUnavailable when the
/// fabric's file types cannot be had. A host with the file in hand detects it
/// (CSDetectFileMedia) instead. Mirrors Rust: extension_type
void CSExtensionType(NSString *extension,
                     CSFabricRegistry *registry,
                     void (^completion)(CSMediaUrn *_Nullable type, NSError *_Nullable error));

NS_ASSUME_NONNULL_END
