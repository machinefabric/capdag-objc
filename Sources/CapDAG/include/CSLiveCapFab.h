//
//  CSLiveCapFab.h
//  CapDAG
//
//  Precomputed capability graph for path finding.
//  Mirrors Rust: src/planner/live_cap_fab.rs
//
//  Design:
//  1. Store MediaUrn/CapUrn directly (not strings) — avoids reparsing.
//  2. Exact matching for targets (isEquivalentTo:), satisfies: for traversal.
//     A node that may have several shapes (`…;fmt=json;?list;?record`) ends on
//     the bookends its shapes are, read complete (-[CSMediaUrn endsOn:]), and a
//     route reaching it reaches each of them.
//  3. Deterministic ordering: (cap_step_count, specificity desc, urn lex).
//

#import <Foundation/Foundation.h>
#import "CSCardinality.h"
#import "CSPlanBuilder.h"

@class CSCap;
@class CSMediaUrn;
@class CSCapUrn;

NS_ASSUME_NONNULL_BEGIN

/// The domain of the planner's refusals.
extern NSErrorDomain const CSLiveCapFabErrorDomain;

typedef NS_ERROR_ENUM(CSLiveCapFabErrorDomain, CSLiveCapFabErrorCode) {
    /// A plan was asked to begin on content that is neither a file type, a
    /// media definition that lists file extensions, nor a live feed's content.
    /// The description names the source. Mirrors Rust
    /// `PlanError::SourceNotAFileType`.
    CSLiveCapFabErrorSourceNotAFileType = 1,
};

// MARK: - Edge Type

/// Type of edge in the live capability graph
typedef NS_ENUM(NSInteger, CSLiveMachinePlanEdgeType) {
    /// A real capability that transforms media
    CSLiveMachinePlanEdgeTypeCap,
    /// Fan-out: splits a list into individual items
    CSLiveMachinePlanEdgeTypeForEach,
    /// Collect: scalar → list (standalone or after ForEach)
    CSLiveMachinePlanEdgeTypeCollect,
};

// MARK: - LiveMachinePlanEdge

/// An edge in the live capability graph.
/// Represents either a real capability or a cardinality transition.
@interface CSLiveMachinePlanEdge : NSObject

/// Input media type (what this edge consumes)
@property (nonatomic, strong, readonly) CSMediaUrn *fromSpec;
/// Output media type (what this edge produces)
@property (nonatomic, strong, readonly) CSMediaUrn *toSpec;
/// Type of edge
@property (nonatomic, assign, readonly) CSLiveMachinePlanEdgeType edgeType;
/// Whether the cap's main input expects a sequence
@property (nonatomic, assign, readonly) BOOL inputIsSequence;
/// Whether the output this edge reaches produces a sequence
@property (nonatomic, assign, readonly) BOOL outputIsSequence;
/// The output this edge reaches, when it is not the cap's main one: that
/// output's media URN, its identity in the definition. nil: the main output.
@property (nonatomic, strong, readonly, nullable) CSMediaUrn *outputUrn;

/// Cap URN (for Cap edges only; nil for cardinality transitions)
@property (nonatomic, strong, readonly, nullable) CSCapUrn *capUrn;
/// Cap title (for Cap edges only)
@property (nonatomic, copy, readonly, nullable) NSString *capTitle;
/// Specificity score (0 for cardinality transitions)
@property (nonatomic, assign, readonly) NSUInteger specificity;

/// Human-readable title
- (NSString *)title;

/// Whether this is a real cap edge (not a cardinality transition)
- (BOOL)isCap;

/// Create a cap edge
+ (instancetype)capEdgeFrom:(CSMediaUrn *)from
                         to:(CSMediaUrn *)to
                     capUrn:(CSCapUrn *)capUrn
                      title:(NSString *)title
                specificity:(NSUInteger)specificity
            inputIsSequence:(BOOL)inputIsSeq
           outputIsSequence:(BOOL)outputIsSeq
                  outputUrn:(nullable CSMediaUrn *)outputUrn;

/// Create a ForEach edge (list -> item)
+ (instancetype)forEachEdgeFrom:(CSMediaUrn *)from to:(CSMediaUrn *)to;

/// Create a Collect edge (item -> list)
+ (instancetype)collectEdgeFrom:(CSMediaUrn *)from to:(CSMediaUrn *)to;

@end

// MARK: - LiveCapFab

/// Precomputed capability graph for path finding and reachability queries.
/// Maintains a persistent graph structure updated when capabilities change.
@interface CSLiveCapFab : NSObject

/// Create a new empty graph
+ (instancetype)graph;

/// Clear the graph completely
- (void)clear;

/// Whether `urn` is a node that ends on bookends: every shape it may have is a
/// file type, so whatever a route reaching it gives can sit on disk as a file.
///
/// Strand bookends (transmute source or target) MUST end on bookends. Internal
/// URNs that appear as cap inputs/outputs but do not name a concrete file
/// format (wildcards like `media:enc=utf8`, primitives like
/// `media:integer;numeric`, role markers like `media:enc=utf8;page`) are
/// tracked as nodes for path finding but end on no bookend and never appear as
/// transmute sources/targets.
/// Mirrors Rust: LiveCapFab::is_bookend
- (BOOL)isBookend:(CSMediaUrn *)urn;

/// The bookends `node` ends on, one for each shape it may have, in structural
/// order; empty when it ends on none.
/// Mirrors Rust: LiveCapFab::ends_on
- (NSArray<CSMediaUrn *> *)endsOn:(CSMediaUrn *)node;

/// Every bookend this graph knows, in structural order: the file types a plan
/// may begin on (admitsSource:isSequence:error:) and end on, each a media
/// definition that lists file extensions.
/// Mirrors Rust: LiveCapFab::bookends
- (NSArray<CSMediaUrn *> *)bookends;

/// Rebuild from a list of capabilities (replaces current contents).
/// Cardinality transitions (ForEach/Collect) are synthesized during traversal.
///
/// `bookendUrns` are the bookends, media URNs whose definition lists at least
/// one file extension, in any order. Each node of the graph is marked with the bookends among them it
/// ends on, once per sync; lookups during traversal are dictionary hits with
/// no registry calls.
/// Mirrors Rust: LiveCapFab::sync_from_caps
- (void)syncFromCaps:(NSArray<CSCap *> *)caps bookendUrns:(NSArray<CSMediaUrn *> *)bookendUrns;

/// Recompute which nodes end on bookends, and on which, from `bookendUrns`
/// (as syncFromCaps:bookendUrns: takes them). For callers that
/// build the graph with addCap: and set its bookends apart from a full sync.
/// Mirrors Rust: LiveCapFab::set_bookends
- (void)setBookends:(NSArray<CSMediaUrn *> *)bookendUrns;

/// Rebuild from cap URN strings using the registry.
/// Looks up Cap definitions from the registry, by equivalence; skips identity
/// caps. A definition the cache does not hold is fetched before the graph is
/// built, every one at once, and the fetch writes it to the cache; a cap the
/// fabric manifest defines no definition of is dropped, said once. Each node
/// is then marked with the bookends it ends on, read from the registry as the
/// whole fabric's graph reads them (bookendsIn:completion:), whatever the
/// cache holds. When they cannot be had, it completes with the registry's
/// error.
/// Mirrors Rust: LiveCapFab::sync_from_cap_urns
- (void)syncFromCapUrns:(NSArray<NSString *> *)capUrns
               registry:(CSFabricRegistry *)registry
             completion:(void (^)(NSError *_Nullable error))completion;

/// The bookends of this graph in `registry`'s fabric: the media definitions
/// the manifest publishes that list file extensions (CSStoredMediaDefIsBookend),
/// whatever their URNs' tags. Each of the fabric's file types
/// (-[CSFabricRegistry fileTypeBookends:]), so a plan may begin on any type a
/// file is detected as, and each one a shape of a node is, so a plan may begin
/// or end on any file type a cap takes or gives, in structural order.
///
/// Nothing comes from what the cache happens to hold: the definitions not
/// cached are fetched. One that cannot be had completes with the error naming
/// it, never a set with a part of the fabric's file types missing.
/// Mirrors Rust: LiveCapFab::bookends_in
- (void)bookendsIn:(CSFabricRegistry *)registry
        completion:(void (^)(NSArray<CSMediaUrn *> *_Nullable bookends, NSError *_Nullable error))completion;

/// The graph of the whole fabric: every cap the registry's pinned manifest
/// names (-[CSFabricRegistry getManifestCaps:]), each node marked with the
/// bookends it ends on: for each shape it may have, the bookend that shape
/// is, read complete.
///
/// Its bookends are read from the registry (bookendsIn:completion:). It knows
/// the content each of the fabric's live feeds delivers (-[CSFabricRegistry
/// liveSourceDefs:]), which a plan begins on as a sequence.
///
/// Nothing comes from what the cache happens to hold: the caps and the media
/// definitions not cached are fetched. A cap or a definition that cannot be
/// had completes with the error naming it, never a graph with a part of the
/// fabric missing.
/// Mirrors Rust: LiveCapFab::from_fabric
+ (void)fromFabric:(CSFabricRegistry *)registry
        completion:(void (^)(CSLiveCapFab *_Nullable fab, NSError *_Nullable error))completion;

/// Add a single capability as an edge. Skips empty specs and identity caps.
- (void)addCap:(CSCap *)cap;

/// Number of unique media URN nodes
- (NSUInteger)nodeCount;

/// Number of edges (cap + cardinality transitions)
- (NSUInteger)edgeCount;

/// BFS: find all reachable targets from source, up to maxDepth.
/// isSequence indicates whether the source data is a sequence (multiple items) or scalar.
/// The targets are the bookends the reached nodes end on (endsOn:), one target
/// for each bookend: its shortest route, and the routes to every node that
/// ends on it counted together.
/// Returns targets sorted by (min_path_length, display_name). A source a plan
/// may not begin on is refused, and a live feed's content is planned as a
/// sequence (admitsSource:isSequence:error:): refused, nil with the error.
- (nullable NSArray<CSReachableTargetInfo *> *)getReachableTargetsFromSource:(CSMediaUrn *)source
                                                                   maxDepth:(NSUInteger)maxDepth
                                                                 isSequence:(BOOL)isSequence
                                                                      error:(NSError *_Nullable *_Nullable)error;

/// DFS: find all paths to exact target. A path ends at a node that is the
/// target (isEquivalentTo:) or ends on bookends one of which is.
/// isSequence indicates whether the source data is a sequence (multiple items) or scalar.
/// Returns paths sorted by (cap_step_count, specificity desc, urn lex).
/// A source a plan may not begin on is refused, and a live feed's content is
/// planned as a sequence (admitsSource:isSequence:error:): refused, nil with
/// the error.
- (nullable NSArray<CSStrand *> *)findPathsToExactTarget:(CSMediaUrn *)source
                                                  target:(CSMediaUrn *)target
                                                maxDepth:(NSUInteger)maxDepth
                                                maxPaths:(NSUInteger)maxPaths
                                              isSequence:(BOOL)isSequence
                                                   error:(NSError *_Nullable *_Nullable)error;

/// The content each live feed of the fabric delivers: a live media
/// definition's `metadata.content` (-[CSFabricRegistry liveSourceDefs:]). A
/// plan begins on one of them as a sequence. A graph knows none until it is
/// told. Mirrors Rust: LiveCapFab::set_live_contents
- (void)setLiveContents:(NSArray<CSMediaUrn *> *)contents;

/// The fabric's live outputs, each `@[reference, content]`
/// (-[CSFabricRegistry liveOutputDefs:]). A route may end on one's content as
/// a sequence. A graph knows none until it is told.
/// Mirrors Rust: LiveCapFab::set_live_outputs
- (void)setLiveOutputs:(NSArray<NSArray<CSMediaUrn *> *> *)outputs;

/// The live output a route ending at `node` feeds, by its reference: the one
/// live output whose content `node`, read complete, is wholly inside. Nil
/// when no output's content holds it, or when several do: a node inside
/// different outputs' contents is a step on the way.
/// Mirrors Rust: LiveCapFab::output_fed
- (nullable CSMediaUrn *)outputFed:(CSMediaUrn *)node;

/// Whether a route arrives at `target` at `node`, holding a sequence when
/// `isSequence`: the node is inside the target and ends a plan, all one way:
/// it ends on bookends, or, arriving as a sequence, it is wholly inside one
/// live output's content (outputFed:).
/// Mirrors Rust: LiveCapFab::arrives
- (BOOL)arrivesAt:(CSMediaUrn *)node isSequence:(BOOL)isSequence target:(CSMediaUrn *)target;

/// Whether a plan may begin on `source`, and how: `*isSequence` is the
/// cardinality the caller asks for, and is set to the one to plan with. The one
/// place a source is admitted: every search asks it before anything is
/// searched. Mirrors Rust: LiveCapFab::admits_source
///
/// - A file type is planned as asked: what `source` is labelled ends on
///   bookends, each shape it may have, read complete, a media definition that
///   lists file extensions (-[CSMediaUrn endsOn:]).
/// - A live feed's content, equivalent to what a live media definition pairs
///   with its feed (setLiveContents:), is planned as a sequence, what a feed
///   delivers, whatever was asked.
/// - Any other source, content no live feed delivers, is a step on the way
///   that a plan never begins on: it becomes a file only through a save cap.
///   Refused, NO with a CSLiveCapFabErrorSourceNotAFileType error naming it.
///
/// A plan ends only on a bookend, whatever it begins on.
- (BOOL)admitsSource:(CSMediaUrn *)source
          isSequence:(BOOL *)isSequence
               error:(NSError *_Nullable *_Nullable)error;

@end

NS_ASSUME_NONNULL_END
