//
//  CSLiveCapFab.m
//  CapDAG
//
//  Precomputed capability graph for path finding.
//  Mirrors Rust: src/planner/live_cap_fab.rs (1466 lines)
//

#import "CSLiveCapFab.h"
#import "CSCap.h"
#import "CSCapUrn.h"
#import "CSMediaUrn.h"
#import "CSStandardCaps.h"
#import "CSCardinality.h"

// =============================================================================
// CSLiveMachinePlanEdge
// =============================================================================

@interface CSLiveMachinePlanEdge ()
@property (nonatomic, strong, readwrite) CSMediaUrn *fromSpec;
@property (nonatomic, strong, readwrite) CSMediaUrn *toSpec;
@property (nonatomic, assign, readwrite) CSLiveMachinePlanEdgeType edgeType;
@property (nonatomic, assign, readwrite) BOOL inputIsSequence;
@property (nonatomic, assign, readwrite) BOOL outputIsSequence;
@property (nonatomic, strong, readwrite, nullable) CSMediaUrn *outputUrn;
@property (nonatomic, strong, readwrite, nullable) CSCapUrn *capUrn;
@property (nonatomic, copy, readwrite, nullable) NSString *capTitle;
@property (nonatomic, assign, readwrite) NSUInteger specificity;
@end

@implementation CSLiveMachinePlanEdge

+ (instancetype)capEdgeFrom:(CSMediaUrn *)from
                         to:(CSMediaUrn *)to
                     capUrn:(CSCapUrn *)capUrn
                      title:(NSString *)title
                specificity:(NSUInteger)specificity
           inputIsSequence:(BOOL)inputIsSeq
          outputIsSequence:(BOOL)outputIsSeq
                 outputUrn:(nullable CSMediaUrn *)outputUrn {
    CSLiveMachinePlanEdge *edge = [[CSLiveMachinePlanEdge alloc] init];
    edge.fromSpec = from;
    edge.toSpec = to;
    edge.edgeType = CSLiveMachinePlanEdgeTypeCap;
    edge.capUrn = capUrn;
    edge.capTitle = title;
    edge.specificity = specificity;
    edge.inputIsSequence = inputIsSeq;
    edge.outputIsSequence = outputIsSeq;
    edge.outputUrn = outputUrn;
    return edge;
}

+ (instancetype)forEachEdgeFrom:(CSMediaUrn *)from to:(CSMediaUrn *)to {
    CSLiveMachinePlanEdge *edge = [[CSLiveMachinePlanEdge alloc] init];
    edge.fromSpec = from;
    edge.toSpec = to;
    edge.edgeType = CSLiveMachinePlanEdgeTypeForEach;
    edge.inputIsSequence = YES;
    edge.outputIsSequence = NO;
    edge.specificity = 0;
    return edge;
}

+ (instancetype)collectEdgeFrom:(CSMediaUrn *)from to:(CSMediaUrn *)to {
    CSLiveMachinePlanEdge *edge = [[CSLiveMachinePlanEdge alloc] init];
    edge.fromSpec = from;
    edge.toSpec = to;
    edge.edgeType = CSLiveMachinePlanEdgeTypeCollect;
    edge.inputIsSequence = NO;
    edge.outputIsSequence = YES;
    edge.specificity = 0;
    return edge;
}

- (NSString *)title {
    switch (self.edgeType) {
        case CSLiveMachinePlanEdgeTypeCap:
            return self.capTitle ?: @"(unknown cap)";
        case CSLiveMachinePlanEdgeTypeForEach:
            return @"ForEach (iterate over list)";
        case CSLiveMachinePlanEdgeTypeCollect:
            return @"Collect (scalar to list)";
    }
}

- (BOOL)isCap {
    return self.edgeType == CSLiveMachinePlanEdgeTypeCap;
}

@end

// =============================================================================
// CSLiveCapFab
// =============================================================================

@interface CSLiveCapFab ()
/// All edges in the graph
@property (nonatomic, strong) NSMutableArray<CSLiveMachinePlanEdge *> *edges;
/// Index: from_spec -> edge indices. Every index of this graph is keyed by
/// parsed URNs, told apart by their tags, never by their text.
@property (nonatomic, strong) NSMutableDictionary<CSMediaUrn *, NSMutableArray<NSNumber *> *> *outgoing;
/// Index: to_spec -> edge indices
@property (nonatomic, strong) NSMutableDictionary<CSMediaUrn *, NSMutableArray<NSNumber *> *> *incoming;
/// All unique media URN nodes
@property (nonatomic, strong) NSMutableSet<CSMediaUrn *> *nodes;
/// Cap URN -> edge indices (for removal)
@property (nonatomic, strong) NSMutableDictionary<CSCapUrn *, NSMutableArray<NSNumber *> *> *capToEdges;
/// The nodes that end on bookends (sources or targets of a transmute), each
/// with the bookends it ends on: one for each shape the
/// node may have, the published file type that shape is read complete
/// (-[CSMediaUrn endsOn:]), in structural order. A node of one shape that is a
/// file type ends on that file type; a node any of whose shapes is no file
/// type ends on none and is not listed.
///
/// Computed at sync time from the bookends the graph is given
/// (syncFromCaps:bookendUrns:, setBookends:) or reads from its registry
/// (syncFromCapUrns:registry:completion:, fromFabric:completion:). The graph is
/// rebuilt on every cap-set change: a media def given extensions becomes a
/// bookend after the next sync; one whose extensions are removed stops being one.
@property (nonatomic, strong) NSDictionary<CSMediaUrn *, NSArray<CSMediaUrn *> *> *bookendNodes;
/// Every bookend this graph knows, in structural order: each media definition
/// it was given, or read from the registry, that lists a file extension. A plan's
/// source is held to them (admitsSource:isSequence:error:), whether or not it is a node.
@property (nonatomic, strong) NSArray<CSMediaUrn *> *knownBookends;
/// The content each live feed of the fabric delivers (a live media
/// definition's metadata.content), in structural order: a plan begins on one
/// as a sequence (admitsSource:isSequence:error:).
@property (nonatomic, strong) NSArray<CSMediaUrn *> *liveContents;
/// Each live output of the fabric, `@[reference, content]` (a live output
/// definition's metadata.content), in reference order: a route whose node is
/// wholly inside one output's content, arriving as a sequence, ends there.
@property (nonatomic, strong) NSArray<NSArray<CSMediaUrn *> *> *liveOutputs;
/// Cached identity URN for skip checks
@property (nonatomic, strong, nullable) CSCapUrn *identityUrn;
- (BOOL)canFollowForEach:(CSLiveMachinePlanEdge *)edge;
@end

/// The edge as the proved model reads a step of a route; nil for a Collect, which
/// the model does not hold and no search synthesizes.
static CSRouteStep *_Nullable CSEdgeRouteStep(CSLiveMachinePlanEdge *edge) {
    switch (edge.edgeType) {
        case CSLiveMachinePlanEdgeTypeCap:
            return [CSRouteStep stepOfCap:edge.capUrn
                                    gives:edge.toSpec
                                takesMany:edge.inputIsSequence
                                givesMany:edge.outputIsSequence];
        case CSLiveMachinePlanEdgeTypeForEach:
            return [CSRouteStep forEachStep];
        case CSLiveMachinePlanEdgeTypeCollect:
            return nil;
    }
}

/// Whether a route arrives with a sequence after `edge`, given whether it did
/// before: a sequence-taking cap folds what came before, and a cap that takes one
/// value inside a ForEach runs per item.
/// Mirrors Rust: arrives_as_sequence_after_cap
static BOOL CSArrivesAsSequenceAfter(CSLiveMachinePlanEdge *edge, BOOL before) {
    switch (edge.edgeType) {
        case CSLiveMachinePlanEdgeTypeCap:
            return (!before || edge.inputIsSequence) ? edge.outputIsSequence : YES;
        case CSLiveMachinePlanEdgeTypeForEach:
            return before;
        case CSLiveMachinePlanEdgeTypeCollect:
            return YES;
    }
}

NSErrorDomain const CSLiveCapFabErrorDomain = @"CSLiveCapFabErrorDomain";

/// A state of a search: the media reached, whether it is a sequence, and whether the step
/// that reached it was a ForEach (whose scalar cap must come next). Equal, and hashed alike,
/// by the parsed media URN and the two flags, never by the URN's text.
/// Mirrors Rust: the path search's (MediaUrn, bool, bool) state.
@interface CSSearchState : NSObject <NSCopying>
@property (nonatomic, strong, readonly) CSMediaUrn *media;
@property (nonatomic, readonly) BOOL isSequence;
@property (nonatomic, readonly) BOOL pendingForEach;
+ (instancetype)media:(CSMediaUrn *)media isSequence:(BOOL)isSequence pendingForEach:(BOOL)pendingForEach;
@end

@implementation CSSearchState

+ (instancetype)media:(CSMediaUrn *)media isSequence:(BOOL)isSequence pendingForEach:(BOOL)pendingForEach {
    CSSearchState *state = [[CSSearchState alloc] init];
    state->_media = media;
    state->_isSequence = isSequence;
    state->_pendingForEach = pendingForEach;
    return state;
}

- (BOOL)isEqual:(id)object {
    if (self == object) return YES;
    if (![object isKindOfClass:[CSSearchState class]]) return NO;
    CSSearchState *other = (CSSearchState *)object;
    return self.isSequence == other.isSequence && self.pendingForEach == other.pendingForEach
        && [self.media isEqual:other.media];
}

- (NSUInteger)hash {
    return [self.media hash] ^ ((NSUInteger)self.isSequence << 1) ^ ((NSUInteger)self.pendingForEach << 2);
}

/// Immutable: a state is its own copy.
- (id)copyWithZone:(NSZone *)zone {
    return self;
}

@end

@implementation CSLiveCapFab

+ (instancetype)graph {
    CSLiveCapFab *graph = [[CSLiveCapFab alloc] init];
    graph.edges = [NSMutableArray array];
    graph.outgoing = [NSMutableDictionary dictionary];
    graph.incoming = [NSMutableDictionary dictionary];
    graph.nodes = [NSMutableSet set];
    graph.capToEdges = [NSMutableDictionary dictionary];
    graph.bookendNodes = @{};
    graph.knownBookends = @[];
    graph.liveContents = @[];
    graph.liveOutputs = @[];
    // Parse identity URN once
    NSError *error = nil;
    graph.identityUrn = [CSCapUrn fromString:CSCapIdentity error:&error];
    return graph;
}

- (void)clear {
    [self.edges removeAllObjects];
    [self.outgoing removeAllObjects];
    [self.incoming removeAllObjects];
    [self.nodes removeAllObjects];
    [self.capToEdges removeAllObjects];
    self.bookendNodes = @{};
    self.knownBookends = @[];
    self.liveContents = @[];
    self.liveOutputs = @[];
}

// MARK: - Bookends

- (BOOL)isBookend:(CSMediaUrn *)urn {
    return self.bookendNodes[urn] != nil;
}

- (NSArray<CSMediaUrn *> *)endsOn:(CSMediaUrn *)node {
    return self.bookendNodes[node] ?: @[];
}

- (NSArray<CSMediaUrn *> *)bookends {
    return self.knownBookends;
}

/// Whether a route reaching `node` reaches `target`: what the node holds, read
/// complete, is inside the target, read open. A node that may also be something
/// outside the target (`…;?list;?record` for a JSON record target) does not reach
/// it: a possibility is no guarantee.
/// Mirrors Rust: LiveCapFab::reaches
static BOOL CSNodeReaches(CSMediaUrn *node, CSMediaUrn *target) {
    return [node satisfies:target];
}

/// Whether a route arrives at `target` at `node`, holding a sequence when
/// `isSequence`: the node is inside the target (CSNodeReaches) and ends a plan,
/// all one way: it ends on bookends (isBookend:), or, arriving as a sequence, it
/// is wholly inside one live output's content (outputFed:). A node inside the
/// target that ends neither way (content no file holds, such as JSON a save cap
/// has yet to write) is a step on the way, searched past like any other. A
/// target that names a live output's reference is that output's content, and
/// only a route ending on that output arrives at it.
/// Mirrors Rust: LiveCapFab::arrives
- (BOOL)arrivesAt:(CSMediaUrn *)node isSequence:(BOOL)isSequence target:(CSMediaUrn *)target {
    for (NSArray<CSMediaUrn *> *output in self.liveOutputs) {
        if ([output[0] isEquivalentTo:target]) {
            CSMediaUrn *fed = [self outputFed:node];
            return isSequence && fed != nil && [fed isEquivalentTo:target];
        }
    }
    return CSNodeReaches(node, target) && ([self isBookend:node] || (isSequence && [self outputFed:node] != nil));
}

/// What of a route that ends at `node`, holding a sequence when `isSequence`,
/// answers `target`; nil when it does not end there. It is what the route gives
/// where it arrives (arrivesAt:isSequence:target:); and when no file type is
/// inside the target (`holdsFile`), a route whose last step is a save cap, read
/// from its declaration, is answered by the value that cap takes: the transcript
/// a `.json` file is saved from. The proved model decides both
/// (+[CSCapUrn routeAnswerTo:holdsFile:given:lastCap:taken:]). `last` is that
/// step's edge, nil when there is none to ask of.
/// Mirrors Rust: LiveCapFab::answer
- (nullable CSMediaUrn *)answerAt:(CSMediaUrn *)node
                       isSequence:(BOOL)isSequence
                             last:(nullable CSLiveMachinePlanEdge *)last
                           target:(CSMediaUrn *)target
                        holdsFile:(BOOL)holdsFile {
    for (NSArray<CSMediaUrn *> *output in self.liveOutputs) {
        if ([output[0] isEquivalentTo:target]) {
            return [self arrivesAt:node isSequence:isSequence target:target] ? node : nil;
        }
    }
    if (![self isBookend:node] && !(isSequence && [self outputFed:node] != nil)) return nil;
    BOOL saves = !holdsFile && last != nil && last.edgeType == CSLiveMachinePlanEdgeTypeCap && last.outputUrn == nil;
    return [CSCapUrn routeAnswerTo:target
                         holdsFile:holdsFile
                             given:node
                           lastCap:saves ? last.capUrn : nil
                             taken:saves ? last.fromSpec : nil];
}

/// Whether one save of `node` answers `target`.
/// Mirrors Rust: LiveCapFab::a_save_answers
- (BOOL)aSaveOf:(CSMediaUrn *)node answers:(CSMediaUrn *)target holdsFile:(BOOL)holdsFile {
    if (holdsFile || !CSNodeReaches(node, target)) return NO;
    for (NSDictionary *edgeDict in [self getOutgoingEdges:node isSequence:NO]) {
        CSLiveMachinePlanEdge *edge = edgeDict[@"edge"];
        CSMediaUrn *answer = [self answerAt:edge.toSpec
                                 isSequence:[edgeDict[@"isSequence"] boolValue]
                                       last:edge
                                     target:target
                                  holdsFile:holdsFile];
        if (answer != nil && ![answer isEquivalentTo:edge.toSpec]) return YES;
    }
    return NO;
}

- (nullable CSMediaUrn *)outputFed:(CSMediaUrn *)node {
    CSMediaUrn *fed = nil;
    for (NSArray<CSMediaUrn *> *output in self.liveOutputs) {
        if ([node satisfies:output[1]]) {
            if (fed) return nil;
            fed = output[0];
        }
    }
    return fed;
}

- (void)setLiveOutputs:(NSArray<NSArray<CSMediaUrn *> *> *)outputs {
    NSArray<NSArray<CSMediaUrn *> *> *sorted = [outputs sortedArrayUsingComparator:^NSComparisonResult(NSArray<CSMediaUrn *> *a, NSArray<CSMediaUrn *> *b) {
        NSComparisonResult byReference = [a[0] compareStructurally:b[0]];
        return byReference != NSOrderedSame ? byReference : [a[1] compareStructurally:b[1]];
    }];
    NSMutableArray<NSArray<CSMediaUrn *> *> *distinct = [NSMutableArray arrayWithCapacity:sorted.count];
    for (NSArray<CSMediaUrn *> *output in sorted) {
        NSArray<CSMediaUrn *> *last = distinct.lastObject;
        if (last == nil || [last[0] compareStructurally:output[0]] != NSOrderedSame
            || [last[1] compareStructurally:output[1]] != NSOrderedSame) {
            [distinct addObject:output];
        }
    }
    _liveOutputs = distinct;
}

/// `urns` in structural order, each named once.
static NSArray<CSMediaUrn *> *CSSortedDistinctMedia(NSArray<CSMediaUrn *> *urns) {
    NSArray<CSMediaUrn *> *sorted = [urns sortedArrayUsingComparator:^NSComparisonResult(CSMediaUrn *a, CSMediaUrn *b) {
        return [a compareStructurally:b];
    }];
    NSMutableArray<CSMediaUrn *> *distinct = [NSMutableArray arrayWithCapacity:sorted.count];
    for (CSMediaUrn *urn in sorted) {
        if (distinct.lastObject == nil || [distinct.lastObject compareStructurally:urn] != NSOrderedSame) {
            [distinct addObject:urn];
        }
    }
    return distinct;
}

/// Each of `nodes` that ends on `bookends` (in structural order), with the
/// bookends it ends on, each named once.
/// Mirrors Rust: LiveCapFab::nodes_ending_on
+ (NSDictionary<CSMediaUrn *, NSArray<CSMediaUrn *> *> *)nodes:(NSSet<CSMediaUrn *> *)nodes
                                                        endingOn:(NSArray<CSMediaUrn *> *)bookends {
    NSMutableDictionary<CSMediaUrn *, NSArray<CSMediaUrn *> *> *ending = [NSMutableDictionary dictionary];
    for (CSMediaUrn *node in nodes) {
        NSArray<CSMediaUrn *> *ends = [node endsOn:bookends];
        if (ends == nil) continue;
        ending[node] = CSSortedDistinctMedia(ends);
    }
    return ending;
}

- (void)setBookends:(NSArray<CSMediaUrn *> *)bookendUrns {
    NSArray<CSMediaUrn *> *bookends = CSSortedDistinctMedia(bookendUrns);
    self.bookendNodes = [CSLiveCapFab nodes:self.nodes endingOn:bookends];
    self.knownBookends = bookends;
}

- (void)setLiveContents:(NSArray<CSMediaUrn *> *)contents {
    _liveContents = CSSortedDistinctMedia(contents);
}

- (BOOL)admitsSource:(CSMediaUrn *)source isSequence:(BOOL *)isSequence error:(NSError **)error {
    if ([source endsOn:self.knownBookends] != nil) {
        return YES;
    }
    for (CSMediaUrn *content in self.liveContents) {
        if ([content isEquivalentTo:source]) {
            *isSequence = YES;
            return YES;
        }
    }
    if (error) {
        *error = [NSError errorWithDomain:CSLiveCapFabErrorDomain
                                     code:CSLiveCapFabErrorSourceNotAFileType
                                 userInfo:@{NSLocalizedDescriptionKey:
                                                [NSString stringWithFormat:@"'%@' is neither a file type nor a live feed's content: "
                                                                           @"a plan begins on a media type that lists file extensions, "
                                                                           @"or on what a live feed delivers",
                                                                           [source toString]]}];
    }
    return NO;
}

// MARK: - Sync

- (void)syncFromCaps:(NSArray<CSCap *> *)caps bookendUrns:(NSArray<CSMediaUrn *> *)bookendUrns {
    [self clear];
    for (CSCap *cap in caps) {
        [self addCap:cap];
    }
    // Cardinality transitions (ForEach/Collect) are synthesized dynamically in getOutgoingEdges:isSequence:
    [self setBookends:bookendUrns];
}

- (void)syncFromCapUrns:(NSArray<NSString *> *)capUrns
               registry:(CSFabricRegistry *)registry
             completion:(void (^)(NSError *_Nullable error))completion {
    [self clear];

    [registry getCachedCaps:^(NSArray<CSCap *> * _Nullable allCaps, NSError * _Nullable error) {
        if (error || !allCaps) {
            completion(error);
            return;
        }

        // Each advertised cap, in the order advertised, with its definition
        // when the cache holds it. The definition is the registry's cap
        // EQUIVALENT to what the cartridge reports, never one that merely
        // dispatches it (a wildcard cap would be taken for a specific one).
        NSMutableArray<NSString *> *advertised = [NSMutableArray array];
        NSMutableDictionary<NSNumber *, CSCap *> *definitions = [NSMutableDictionary dictionary];
        for (NSString *capUrnStr in capUrns) {
            NSError *parseError = nil;
            CSCapUrn *capUrn = [CSCapUrn fromString:capUrnStr error:&parseError];
            if (!capUrn) continue;

            // Skip identity caps
            if (self.identityUrn && [capUrn isEquivalent:self.identityUrn]) {
                continue;
            }
            NSNumber *position = @(advertised.count);
            [advertised addObject:capUrnStr];
            for (CSCap *registryCap in allCaps) {
                if ([capUrn isEquivalent:registryCap.capUrn]) {
                    definitions[position] = registryCap;
                    break;
                }
            }
        }

        // Every definition the cache does not hold is fetched now, all at
        // once, before the graph is built: the fetch writes it to the cache,
        // so this graph holds it and a later one finds it cached.
        dispatch_group_t fetching = dispatch_group_create();
        NSLock *gathered = [[NSLock alloc] init];
        NSMutableDictionary<NSNumber *, NSError *> *failures = [NSMutableDictionary dictionary];
        for (NSUInteger index = 0; index < advertised.count; index++) {
            NSNumber *position = @(index);
            if (definitions[position]) continue;
            dispatch_group_enter(fetching);
            [registry getCapWithUrn:advertised[index] completion:^(CSCap *_Nullable cap, NSError *_Nullable fetchError) {
                [gathered lock];
                if (cap) {
                    definitions[position] = cap;
                } else {
                    failures[position] = fetchError;
                }
                [gathered unlock];
                dispatch_group_leave(fetching);
            }];
        }
        dispatch_group_notify(fetching, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            for (NSUInteger index = 0; index < advertised.count; index++) {
                NSNumber *position = @(index);
                CSCap *cap = definitions[position];
                if (cap) {
                    [self addCap:cap];
                    continue;
                }
                NSError *failure = failures[position];
                if ([failure.domain isEqualToString:CSFabricRegistryErrorDomain]
                    && failure.code == CSFabricRegistryErrorNotFound) {
                    // The fabric defines no definition of it: dropped, said once.
                    NSLog(@"[LiveCapFab] dropped: the cartridge advertises '%@', a cap the fabric defines no definition of (%@)",
                          advertised[index], failure.localizedDescription);
                    continue;
                }
                completion(failure);
                return;
            }

            // Cardinality transitions (ForEach/Collect) are synthesized dynamically in getOutgoingEdges:isSequence:
            [self bookendsIn:registry completion:^(NSArray<CSMediaUrn *> *bookends, NSError *bookendsError) {
                if (!bookends) {
                    completion(bookendsError);
                    return;
                }
                [self setBookends:bookends];
                completion(nil);
            }];
        });
    }];
}

- (void)bookendsIn:(CSFabricRegistry *)registry
        completion:(void (^)(NSArray<CSMediaUrn *> *_Nullable bookends, NSError *_Nullable error))completion {
    // Which published definitions the shapes of the nodes are is the proved
    // endsOn's answer for each node, which the registry works out once per
    // node for its manifest and keeps.
    NSError *endsError = nil;
    NSDictionary<NSString *, NSArray<CSMediaUrn *> *> *shapesOfNodes =
        [registry nodesEndingOnPublished:self.nodes.allObjects error:&endsError];
    if (!shapesOfNodes) {
        completion(nil, endsError);
        return;
    }
    // Every definition a node's shape is, each had once, in structural order.
    NSMutableArray<CSMediaUrn *> *everyShape = [NSMutableArray array];
    for (NSArray<CSMediaUrn *> *nodeShapes in shapesOfNodes.allValues) {
        [everyShape addObjectsFromArray:nodeShapes];
    }
    NSArray<CSMediaUrn *> *shapes = CSSortedDistinctMedia(everyShape);
    [registry fileTypeBookends:^(NSArray<CSMediaUrn *> *fileTypes, NSError *fileTypesError) {
        if (!fileTypes) {
            completion(nil, fileTypesError);
            return;
        }
        NSMutableDictionary<CSMediaUrn *, NSNumber *> *isBookend = [NSMutableDictionary dictionaryWithCapacity:shapes.count];
        NSMutableDictionary<CSMediaUrn *, NSError *> *failures = [NSMutableDictionary dictionary];
        dispatch_group_t group = dispatch_group_create();
        for (CSMediaUrn *shape in shapes) {
            dispatch_group_enter(group);
            [registry getMediaDef:[shape toString] completion:^(NSDictionary *definition, NSError *error) {
                if (definition == nil && error == nil) {
                    [NSException raise:NSInternalInconsistencyException
                                format:@"fabric registry contract: the lookup of media def '%@' completed with neither a definition nor an error",
                                       shape];
                }
                BOOL bookend = NO;
                NSError *bookendError = error;
                BOOL known = definition != nil && CSStoredMediaDefIsBookend(definition, &bookend, &bookendError);
                @synchronized (isBookend) {
                    if (known) {
                        isBookend[shape] = @(bookend);
                    } else {
                        failures[shape] = bookendError;
                    }
                }
                dispatch_group_leave(group);
            }];
        }
        dispatch_group_notify(group, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            // The first definition, in URN order, that could not be had or read.
            for (CSMediaUrn *shape in shapes) {
                if (failures[shape] != nil) {
                    completion(nil, failures[shape]);
                    return;
                }
            }
            NSMutableArray<CSMediaUrn *> *bookends = [fileTypes mutableCopy];
            for (CSMediaUrn *shape in shapes) {
                if ([isBookend[shape] boolValue]) {
                    [bookends addObject:shape];
                }
            }
            completion(CSSortedDistinctMedia(bookends), nil);
        });
    }];
}

+ (void)fromFabric:(CSFabricRegistry *)registry
        completion:(void (^)(CSLiveCapFab *_Nullable fab, NSError *_Nullable error))completion {
    [registry getManifestCaps:^(NSArray<CSCap *> *caps, NSError *capsError) {
        if (!caps) {
            completion(nil, capsError);
            return;
        }
        CSLiveCapFab *fab = [CSLiveCapFab graph];
        for (CSCap *cap in caps) {
            [fab addCap:cap];
        }
        [fab bookendsIn:registry completion:^(NSArray<CSMediaUrn *> *bookends, NSError *bookendsError) {
            if (!bookends) {
                completion(nil, bookendsError);
                return;
            }
            [fab setBookends:bookends];
            [registry liveSourceDefs:^(NSArray<NSArray<NSString *> *> *defs, NSError *liveError) {
                if (!defs) {
                    completion(nil, liveError);
                    return;
                }
                NSMutableArray<CSMediaUrn *> *contents = [NSMutableArray arrayWithCapacity:defs.count];
                for (NSArray<NSString *> *def in defs) {
                    NSError *parseError = nil;
                    CSMediaUrn *content = [CSMediaUrn fromString:def[1] error:&parseError];
                    if (!content) {
                        completion(nil, parseError);
                        return;
                    }
                    [contents addObject:content];
                }
                fab.liveContents = contents;
                [registry liveOutputDefs:^(NSArray<NSArray<NSString *> *> *outputDefs, NSError *outputsError) {
                    if (!outputDefs) {
                        completion(nil, outputsError);
                        return;
                    }
                    NSMutableArray<NSArray<CSMediaUrn *> *> *outputs = [NSMutableArray arrayWithCapacity:outputDefs.count];
                    for (NSArray<NSString *> *def in outputDefs) {
                        NSError *parseError = nil;
                        CSMediaUrn *reference = [CSMediaUrn fromString:def[0] error:&parseError];
                        CSMediaUrn *content = reference ? [CSMediaUrn fromString:def[1] error:&parseError] : nil;
                        if (!content) {
                            completion(nil, parseError);
                            return;
                        }
                        [outputs addObject:@[reference, content]];
                    }
                    [fab setLiveOutputs:outputs];
                    completion(fab, nil);
                }];
            }];
        }];
    }];
}

// MARK: - Add Cap

- (void)addCap:(CSCap *)cap {
    // Abstract caps are dispatch umbrellas, backed by no cartridge and never a
    // runnable edge. Nor is a cap whose main input is an instruction a step the
    // planner takes by itself: nothing in a text's type tells a prompt from a
    // report. A machine that names either runs it.
    if (cap.isAbstract || [cap takesInstruction]) {
        return;
    }

    NSString *inSpecStr = [cap.capUrn getInSpec];
    NSString *outSpecStr = [cap.capUrn getOutSpec];

    // Skip caps with empty specs
    if (inSpecStr.length == 0 || outSpecStr.length == 0) {
        return;
    }

    // Skip identity caps
    if (self.identityUrn && [cap.capUrn isEquivalent:self.identityUrn]) {
        return;
    }

    // Parse media URNs
    NSError *error = nil;
    CSMediaUrn *fromSpec = [CSMediaUrn fromString:inSpecStr error:&error];
    if (!fromSpec) return;

    error = nil;
    CSMediaUrn *toSpec = [CSMediaUrn fromString:outSpecStr error:&error];
    if (!toSpec) return;

    // A sink (`out=media:void`) produces nothing, so a path cannot go on through
    // it: it has no main output, and declares no other. An edge to `media:void`
    // would be one to a value that never exists, and since every type conforms to
    // `media:`, a path could continue from it into any cap that takes anything.
    if ([toSpec isVoid]) return;

    // Cardinality follows the declared main input, never argument order.
    BOOL inputIsSeq = [cap primaryInputIsSequence];
    CSCapOutput *main = [cap mainOutput];
    BOOL outputIsSeq = main ? main.isSequence : NO;
    [self pushEdgeOfCap:cap from:fromSpec to:toSpec inputIsSequence:inputIsSeq outputIsSequence:outputIsSeq outputUrn:nil];

    // Every other output the cap declares is reachable too: an edge from the
    // cap's input to that output's own type. An output that carries the input
    // unchanged (a router's) has no type of its own to reach.
    for (CSCapOutput *output in [cap getOutputs]) {
        if (output.carries != nil) continue;
        if (main != nil && [main.mediaUrn isEqualToString:output.mediaUrn]) continue;
        NSError *outputError = nil;
        CSMediaUrn *outputUrn = [CSMediaUrn fromString:output.mediaUrn error:&outputError];
        if (outputUrn == nil) {
            [NSException raise:NSInternalInconsistencyException
                        format:@"cap registry invariant: output media_urn '%@' of '%@' is a valid media URN: %@",
                               output.mediaUrn, cap.capUrn, outputError.localizedDescription];
        }
        [self pushEdgeOfCap:cap from:fromSpec to:outputUrn inputIsSequence:inputIsSeq outputIsSequence:output.isSequence outputUrn:outputUrn];
    }
}

/// Store one edge of `cap`, from its input to one of its outputs.
- (void)pushEdgeOfCap:(CSCap *)cap
                 from:(CSMediaUrn *)fromSpec
                   to:(CSMediaUrn *)toSpec
      inputIsSequence:(BOOL)inputIsSeq
     outputIsSequence:(BOOL)outputIsSeq
            outputUrn:(nullable CSMediaUrn *)outputUrn {
    NSUInteger edgeIdx = self.edges.count;
    CSLiveMachinePlanEdge *edge = [CSLiveMachinePlanEdge capEdgeFrom:fromSpec
                                                  to:toSpec
                                              capUrn:cap.capUrn
                                               title:cap.title
                                         specificity:(NSUInteger)[cap.capUrn specificity]
                                    inputIsSequence:inputIsSeq
                                   outputIsSequence:outputIsSeq
                                          outputUrn:outputUrn];
    [self.edges addObject:edge];

    // Update indices
    if (!self.outgoing[fromSpec]) {
        self.outgoing[fromSpec] = [NSMutableArray array];
    }
    [self.outgoing[fromSpec] addObject:@(edgeIdx)];

    if (!self.incoming[toSpec]) {
        self.incoming[toSpec] = [NSMutableArray array];
    }
    [self.incoming[toSpec] addObject:@(edgeIdx)];

    [self.nodes addObject:fromSpec];
    [self.nodes addObject:toSpec];

    if (!self.capToEdges[cap.capUrn]) {
        self.capToEdges[cap.capUrn] = [NSMutableArray array];
    }
    [self.capToEdges[cap.capUrn] addObject:@(edgeIdx)];
}

// MARK: - Stats

- (NSUInteger)nodeCount {
    return self.nodes.count;
}

- (NSUInteger)edgeCount {
    return self.edges.count;
}

// MARK: - Outgoing Edges (satisfies matching)

/// Get all outgoing edges from source, with cardinality transitions synthesized dynamically.
/// A source is what a step gave or a file's detected type, a complete thing: what it does
/// not mention it does not have, so cap edges are matched on satisfies. ForEach/Collect are
/// synthesized based on isSequence.
/// Returns array of dictionaries with @"edge" (CSLiveMachinePlanEdge) and @"isSequence" (NSNumber BOOL).
- (NSArray<NSDictionary *> *)getOutgoingEdges:(CSMediaUrn *)source isSequence:(BOOL)isSequence {
    NSMutableArray<NSDictionary *> *result = [NSMutableArray array];

    for (CSLiveMachinePlanEdge *edge in self.edges) {
        NSAssert(edge.edgeType == CSLiveMachinePlanEdgeTypeCap,
                 @"Non-cap edge found in graph storage: %@", edge);
        if (![source satisfies:edge.fromSpec]) continue;

        // Cardinality compatibility:
        // sequence data → scalar cap: needs ForEach first, skip direct match
        // scalar data → sequence cap: single item wraps into 1-item sequence, OK
        if (isSequence && !edge.inputIsSequence) continue;

        // The main output's runtime type follows the cap URN's effect: what the cap gives
        // for what it is sent (an effect=patch cap keeps what it does not change). Any
        // other output gives its own type.
        // Mirrors Rust: LiveCapFab::get_outgoing_edges
        CSLiveMachinePlanEdge *taken = edge;
        if (edge.outputUrn == nil) {
            NSError *error = nil;
            CSMediaUrn *given = [edge.capUrn inferRuntimeOutputMedia:source error:&error];
            if (!given) continue;
            taken = [CSLiveMachinePlanEdge capEdgeFrom:source
                                                    to:given
                                                capUrn:edge.capUrn
                                                 title:edge.capTitle
                                           specificity:edge.specificity
                                      inputIsSequence:edge.inputIsSequence
                                     outputIsSequence:edge.outputIsSequence
                                            outputUrn:nil];
        }
        [result addObject:@{@"edge": taken, @"isSequence": @(taken.outputIsSequence)}];
    }

    // Synthesize ForEach when data is a sequence
    if (isSequence) {
        // Check if any scalar cap could consume items after ForEach
        BOOL hasScalarConsumers = NO;
        for (CSLiveMachinePlanEdge *edge in self.edges) {
            if (!edge.inputIsSequence && [source satisfies:edge.fromSpec]) {
                hasScalarConsumers = YES;
                break;
            }
        }
        if (hasScalarConsumers) {
            CSLiveMachinePlanEdge *foreachEdge = [CSLiveMachinePlanEdge forEachEdgeFrom:source to:source];
            [result addObject:@{@"edge": foreachEdge, @"isSequence": @NO}];
        }
    }

    return result;
}

// MARK: - Cardinality Transitions
// insertCardinalityTransitions removed — ForEach/Collect are synthesized dynamically
// in getOutgoingEdges:isSequence: based on the current is_sequence state.

// insertCollectEdgesForExistingLists removed — Collect edges are synthesized dynamically.

// MARK: - Reachable Targets (BFS)

- (NSArray<CSReachableTargetInfo *> *)getReachableTargetsFromSource:(CSMediaUrn *)source
                                                          maxDepth:(NSUInteger)maxDepth
                                                        isSequence:(BOOL)isSequence
                                                             error:(NSError **)error {
    if (![self admitsSource:source isSequence:&isSequence error:error]) {
        return nil;
    }
    // Keyed by the parsed media URN, never its text.
    NSMutableDictionary<CSMediaUrn *, CSReachableTargetInfo *> *results = [NSMutableDictionary dictionary];
    // The targets some route reaches as a sequence, not waiting on a ForEach:
    // they may end on a live output.
    NSMutableSet<CSMediaUrn *> *reachedSequence = [NSMutableSet set];
    // Visited also tracks a synthesized ForEach awaiting its body cap.
    NSMutableSet<NSArray *> *visited = [NSMutableSet set];
    // Queue entries: [CSMediaUrn, depth, isSequence, pendingForEach, arrivesSequence].
    // The last says whether the route so far arrives with a sequence: a value is
    // alone when it is no sequence and no item of a map.
    NSMutableArray<NSArray *> *queue = [NSMutableArray array];

    [queue addObject:@[source, @0, @(isSequence), @NO, @(isSequence)]];
    [visited addObject:@[[CSSearchState media:source isSequence:isSequence pendingForEach:NO], @(isSequence)]];

    while (queue.count > 0) {
        NSArray *item = queue.firstObject;
        [queue removeObjectAtIndex:0];

        CSMediaUrn *current = item[0];
        NSUInteger depth = [item[1] unsignedIntegerValue];
        BOOL currentIsSequence = [item[2] boolValue];
        BOOL pendingForEach = [item[3] boolValue];
        BOOL arrivesSequence = [item[4] boolValue];

        if (depth >= maxDepth) continue;

        NSArray<NSDictionary *> *outEdges = [self getOutgoingEdges:current isSequence:currentIsSequence];
        for (NSDictionary *edgeDict in outEdges) {
            CSLiveMachinePlanEdge *edge = edgeDict[@"edge"];
            if (pendingForEach && ![self canFollowForEach:edge]) {
                continue;
            }
            // A join of one value is no step, and a step that gives back the type and
            // count in hand reaches nothing else.
            CSRouteStep *routeStep = CSEdgeRouteStep(edge);
            if (routeStep != nil && ![CSCapUrn step:routeStep
                                        reachesFrom:current
                                         isSequence:currentIsSequence
                                              alone:!currentIsSequence && !arrivesSequence]) {
                continue;
            }
            BOOL nextIsSequence = [edgeDict[@"isSequence"] boolValue];
            BOOL nextArrives = CSArrivesAsSequenceAfter(edge, arrivesSequence);
            NSUInteger newDepth = depth + 1;

            BOOL nextPendingForEach = edge.edgeType == CSLiveMachinePlanEdgeTypeForEach;
            if (!nextPendingForEach) {
                // A ForEach boundary is not a result; only complete cap
                // transitions contribute reachable targets.
                CSReachableTargetInfo *info = results[edge.toSpec];
                if (!info) {
                    info = [[CSReachableTargetInfo alloc] init];
                    info.mediaUrn = [edge.toSpec toString];
                    info.displayName = [edge.toSpec toString];
                    info.minDepth = newDepth;
                    info.pathCount = 0;
                    results[edge.toSpec] = info;
                }
                info.pathCount += 1;
                if (nextIsSequence) {
                    [reachedSequence addObject:edge.toSpec];
                }
            }

            NSArray *nextKey = @[[CSSearchState media:edge.toSpec isSequence:nextIsSequence pendingForEach:nextPendingForEach], @(nextArrives)];
            if (![visited containsObject:nextKey]) {
                [visited addObject:nextKey];
                [queue addObject:@[edge.toSpec, @(newDepth), @(nextIsSequence), @(nextPendingForEach), @(nextArrives)]];
            }
        }
    }

    // The targets are the bookends the reached nodes end on. Reachability in the
    // cap graph includes URNs that exist only as cap-input wildcards (e.g.
    // `media:enc=utf8`, `media:integer;numeric`). Such URNs describe the value
    // type a cap accepts, not a file format that can sit on disk, so they are
    // never valid transmute targets. A node that may have several shapes
    // reaches each bookend it ends on, one target each. The bookends are
    // precomputed at sync time from the live media registry — no registry call
    // here.
    NSMutableArray<CSReachableTargetInfo *> *targets = [NSMutableArray array];
    for (CSMediaUrn *reachedNode in results) {
        // A node equivalent to the source is not listed: a round trip offers
        // what the source already is.
        if ([reachedNode isEquivalentTo:source]) continue;
        NSArray<CSMediaUrn *> *bookends = self.bookendNodes[reachedNode] ?: @[];
        // A route reaching it as a sequence may end on a live output.
        CSMediaUrn *output = [reachedSequence containsObject:reachedNode] ? [self outputFed:reachedNode] : nil;
        if (bookends.count == 0 && output == nil) continue;
        CSReachableTargetInfo *target = results[reachedNode];
        target.output = [output toString];
        NSMutableArray<NSString *> *bookendTexts = [NSMutableArray arrayWithCapacity:bookends.count];
        for (CSMediaUrn *bookend in bookends) {
            [bookendTexts addObject:[bookend toString]];
        }
        target.bookends = bookendTexts;
        [targets addObject:target];
    }

    // Sort by (minDepth, displayName)
    NSArray<CSReachableTargetInfo *> *sorted = [targets sortedArrayUsingComparator:
        ^NSComparisonResult(CSReachableTargetInfo *a, CSReachableTargetInfo *b) {
            if (a.minDepth != b.minDepth) {
                return a.minDepth < b.minDepth ? NSOrderedAscending : NSOrderedDescending;
            }
            return [a.displayName compare:b.displayName];
        }];

    return sorted;
}

// MARK: - Path Finding (DFS with exact target matching)

/// How few steps each search state reachable from the source is from the target, by state,
/// for the states the target is reachable from within maxDepth of the source; nil when no step
/// reaches the target at all. The states are found forward from the source over the edges
/// getOutgoingEdges:isSequence: gives, and the distances backward over those same steps from the
/// states that arrive at the target, and from those one save of which answers it
/// (aSaveOf:answers:holdsFile:), one step away. A state missing from the result cannot reach the
/// target but by the save that answers it; one at distance d cannot reach it in fewer than d steps.
- (nullable NSDictionary<CSSearchState *, NSNumber *> *)distancesToExactTarget:(CSMediaUrn *)target
                                                                     holdsFile:(BOOL)holdsFile
                                                                    fromSource:(CSMediaUrn *)source
                                                                      maxDepth:(NSUInteger)maxDepth
                                                                    isSequence:(BOOL)isSequence {
    NSMutableDictionary<CSSearchState *, NSMutableArray<CSSearchState *> *> *stepsInto = [NSMutableDictionary dictionary];
    NSMutableSet<CSSearchState *> *targetStates = [NSMutableSet set];
    NSMutableSet<CSSearchState *> *savedFrom = [NSMutableSet set];
    CSSearchState *startKey = [CSSearchState media:source isSequence:isSequence pendingForEach:NO];
    NSMutableSet<CSSearchState *> *seen = [NSMutableSet setWithObject:startKey];
    // Queue entries: [CSMediaUrn, depth, isSequence, pendingForEach]
    NSMutableArray<NSArray *> *queue = [NSMutableArray arrayWithObject:@[source, @0, @(isSequence), @NO]];

    while (queue.count > 0) {
        NSArray *item = queue.firstObject;
        [queue removeObjectAtIndex:0];
        CSMediaUrn *current = item[0];
        NSUInteger depth = [item[1] unsignedIntegerValue];
        BOOL currentIsSequence = [item[2] boolValue];
        BOOL pendingForEach = [item[3] boolValue];
        if (depth >= maxDepth) continue;

        CSSearchState *fromKey = [CSSearchState media:current isSequence:currentIsSequence pendingForEach:pendingForEach];
        if (!currentIsSequence && [self aSaveOf:current answers:target holdsFile:holdsFile]) {
            [savedFrom addObject:fromKey];
        }
        for (NSDictionary *edgeDict in [self getOutgoingEdges:current isSequence:currentIsSequence]) {
            CSLiveMachinePlanEdge *edge = edgeDict[@"edge"];
            if (pendingForEach && ![self canFollowForEach:edge]) continue;
            BOOL nextIsSequence = [edgeDict[@"isSequence"] boolValue];
            BOOL nextPendingForEach = edge.edgeType == CSLiveMachinePlanEdgeTypeForEach;
            CSSearchState *nextKey = [CSSearchState media:edge.toSpec isSequence:nextIsSequence pendingForEach:nextPendingForEach];
            NSMutableArray<CSSearchState *> *into = stepsInto[nextKey];
            if (!into) {
                into = [NSMutableArray array];
                stepsInto[nextKey] = into;
            }
            [into addObject:fromKey];
            // The target: media inside it that ends on bookends, reached by a step, not
            // waiting on a ForEach's cap.
            if (!nextPendingForEach && [self arrivesAt:edge.toSpec isSequence:nextIsSequence target:target]) {
                [targetStates addObject:nextKey];
            }
            if (![seen containsObject:nextKey]) {
                [seen addObject:nextKey];
                [queue addObject:@[edge.toSpec, @(depth + 1), @(nextIsSequence), @(nextPendingForEach)]];
            }
        }
    }

    if (targetStates.count == 0 && savedFrom.count == 0) return nil;
    NSMutableDictionary<CSSearchState *, NSNumber *> *distances = [NSMutableDictionary dictionary];
    NSMutableArray<CSSearchState *> *backward = [NSMutableArray array];
    for (CSSearchState *key in targetStates) {
        distances[key] = @0;
        [backward addObject:key];
    }
    for (CSSearchState *key in savedFrom) {
        if (distances[key] != nil) continue;
        distances[key] = @1;
        [backward addObject:key];
    }
    while (backward.count > 0) {
        CSSearchState *key = backward.firstObject;
        [backward removeObjectAtIndex:0];
        NSNumber *distance = @([distances[key] unsignedIntegerValue] + 1);
        for (CSSearchState *before in stepsInto[key]) {
            if (distances[before] == nil) {
                distances[before] = distance;
                [backward addObject:before];
            }
        }
    }
    return distances;
}

- (NSArray<CSStrand *> *)findPathsToExactTarget:(CSMediaUrn *)source
                                                   target:(CSMediaUrn *)target
                                                 maxDepth:(NSUInteger)maxDepth
                                                 maxPaths:(NSUInteger)maxPaths
                                               isSequence:(BOOL)isSequence
                                                    error:(NSError **)error {
    if (![self admitsSource:source isSequence:&isSequence error:error]) {
        return nil;
    }

    // The search steps only into states the target is within reach of.
    BOOL holdsFile = [target holdsFile:self.bookends];
    NSDictionary<CSSearchState *, NSNumber *> *distances = [self distancesToExactTarget:target
                                                                          holdsFile:holdsFile
                                                                         fromSource:source
                                                                           maxDepth:maxDepth
                                                                         isSequence:isSequence];
    if (distances == nil) {
        return @[];
    }

    NSMutableArray<CSStrand *> *allPaths = [NSMutableArray array];
    NSMutableArray<CSStrandStep *> *currentPath = [NSMutableArray array];
    NSMutableSet<CSSearchState *> *visited = [NSMutableSet set];

    [self dfsFindPaths:source
                target:target
             holdsFile:holdsFile
                  last:nil
      sourceIsSequence:isSequence
                 taken:[NSMutableArray array]
               current:source
             distances:distances
           currentPath:currentPath
               visited:visited
              allPaths:allPaths
              maxDepth:maxDepth
              maxPaths:maxPaths
            isSequence:isSequence];

    return [CSLiveCapFab inRouteOrder:allPaths to:target sourceIsSequence:isSequence];
}

/// A media URN a route holds as text.
static CSMediaUrn *CSRouteMedia(NSString *text) {
    NSError *error = nil;
    CSMediaUrn *media = [CSMediaUrn fromString:text error:&error];
    if (!media) {
        @throw [NSException exceptionWithName:NSInternalInconsistencyException
                                       reason:[NSString stringWithFormat:@"capdag: a route holds %@, which is no media URN: %@",
                                               text, error.localizedDescription]
                                     userInfo:nil];
    }
    return media;
}

/// What of `route`, found for `target`, answers it: what the route gives, or the
/// value its last cap saves.
/// Mirrors Rust: LiveCapFab::route_answer
+ (CSMediaUrn *)answerOf:(CSStrand *)route to:(CSMediaUrn *)target {
    CSMediaUrn *given = CSRouteMedia(route.targetMediaUrn);
    if (CSNodeReaches(given, target)) return given;
    CSStrandStep *last = route.steps.lastObject;
    if ([last isCap] && last.outputUrn == nil) {
        CSMediaUrn *taken = CSRouteMedia(last.fromSpec);
        if (CSNodeReaches(taken, target)) return taken;
    }
    // A target that names a live output is its content, which the route gives.
    return given;
}

/// The routes to `target` in the proved model's order (routesInOrder): the nearest
/// to what was asked first, measured as dispatch ranks caps by what of the route
/// answers the target (answerOf:to:); then fewer cap steps, the joins of a route
/// that gives one result for the whole not counted; then one result for the whole
/// before one for each part; then the higher total specificity. Routes equal in all
/// of these keep comparePaths' structural order, which they are handed to the model in.
/// Mirrors Rust: LiveCapFab::in_route_order
+ (NSArray<CSStrand *> *)inRouteOrder:(NSMutableArray<CSStrand *> *)routes
                                   to:(CSMediaUrn *)target
                     sourceIsSequence:(BOOL)sourceIsSequence {
    [routes sortUsingComparator:^NSComparisonResult(CSStrand *a, CSStrand *b) {
        return [CSLiveCapFab comparePaths:a with:b];
    }];
    NSMutableArray<NSArray<CSRouteStep *> *> *given = [NSMutableArray arrayWithCapacity:routes.count];
    NSMutableArray<CSMediaUrn *> *answers = [NSMutableArray arrayWithCapacity:routes.count];
    for (CSStrand *route in routes) {
        NSMutableArray<CSRouteStep *> *steps = [NSMutableArray array];
        for (CSStrandStep *step in route.steps) {
            if (step.stepType == CSStrandStepTypeForEach) [steps addObject:[CSRouteStep forEachStep]];
            if (![step isCap]) continue;
            NSError *error = nil;
            CSCapUrn *capUrn = [CSCapUrn fromString:step.capUrn error:&error];
            if (!capUrn) {
                @throw [NSException exceptionWithName:NSInternalInconsistencyException
                                               reason:[NSString stringWithFormat:@"capdag: a route's step is %@, which is no cap URN: %@",
                                                       step.capUrn, error.localizedDescription]
                                             userInfo:nil];
            }
            [steps addObject:[CSRouteStep stepOfCap:capUrn
                                              gives:CSRouteMedia(step.toSpec)
                                          takesMany:step.inputIsSequence
                                          givesMany:step.outputIsSequence]];
        }
        [given addObject:steps];
        [answers addObject:[CSLiveCapFab answerOf:route to:target]];
    }
    NSMutableArray<CSStrand *> *ordered = [NSMutableArray arrayWithCapacity:routes.count];
    for (NSNumber *index in [CSCapUrn routesInOrderTo:target sourceIsSequence:sourceIsSequence routes:given answers:answers]) {
        [ordered addObject:routes[index.unsignedIntegerValue]];
    }
    return ordered;
}

- (void)dfsFindPaths:(CSMediaUrn *)source
              target:(CSMediaUrn *)target
           holdsFile:(BOOL)holdsFile
                last:(nullable CSLiveMachinePlanEdge *)last
    sourceIsSequence:(BOOL)sourceIsSequence
               taken:(NSMutableArray<CSRouteStep *> *)taken
             current:(CSMediaUrn *)current
           distances:(NSDictionary<CSSearchState *, NSNumber *> *)distances
         currentPath:(NSMutableArray<CSStrandStep *> *)currentPath
             visited:(NSMutableSet<CSSearchState *> *)visited
            allPaths:(NSMutableArray<CSStrand *> *)allPaths
            maxDepth:(NSUInteger)maxDepth
            maxPaths:(NSUInteger)maxPaths
          isSequence:(BOOL)isSequence {

    if (allPaths.count >= maxPaths) return;

    BOOL pendingForEach = currentPath.count > 0 &&
        currentPath.lastObject.stepType == CSStrandStepTypeForEach;

    // A route ends where something of it answers the target
    // (answerAt:isSequence:last:target:holdsFile:). Not at the starting node (empty path): a path
    // takes at least one step. A ForEach boundary is incomplete until its scalar body cap
    // follows it.
    if (currentPath.count > 0 && !pendingForEach &&
        [self answerAt:current isSequence:isSequence last:last target:target holdsFile:holdsFile] != nil) {
        NSMutableArray<NSString *> *titles = [NSMutableArray array];
        NSInteger capStepCount = 0;
        for (CSStrandStep *step in currentPath) {
            [titles addObject:[step title]];
            if ([step isCap]) capStepCount++;
        }

        CSStrand *path = [[CSStrand alloc] init];
        path.sourceMediaUrn = [source toString];
        // What the route gives: inside the target asked for, or the file a value
        // inside it is saved as.
        path.targetMediaUrn = [current toString];
        path.steps = [currentPath copy];
        path.totalSteps = (NSInteger)currentPath.count;
        path.capStepCount = capStepCount;
        path.pathDescription = [titles componentsJoinedByString:@" → "];
        [allPaths addObject:path];
        // The search goes on past a node that arrives while depth remains: a route
        // may pass through nodes inside the target before its end.
        if (allPaths.count >= maxPaths) return;
    }

    if (currentPath.count >= maxDepth) return;

    // A route never steps into a state equivalent to one it has been at, its start
    // included, but for a last step that keeps the type and count in hand
    // (CSStepUseLast, below).
    CSSearchState *currentKey = [CSSearchState media:current isSequence:isSequence pendingForEach:pendingForEach];
    [visited addObject:currentKey];

    // The steps a route through the next state has left to reach the target.
    NSUInteger stepsLeft = maxDepth - currentPath.count - 1;

    // Explore outgoing edges
    NSArray<NSDictionary *> *outEdges = [self getOutgoingEdges:current isSequence:isSequence];
    for (NSDictionary *edgeDict in outEdges) {
        CSLiveMachinePlanEdge *edge = edgeDict[@"edge"];
        if (pendingForEach && ![self canFollowForEach:edge]) {
            continue;
        }
        BOOL nextIsSequence = [edgeDict[@"isSequence"] boolValue];
        // A state the target is not within the steps left of ends nowhere: it is not entered,
        // but by a save that answers the target.
        NSNumber *distance = distances[[CSSearchState media:edge.toSpec
                                                 isSequence:nextIsSequence
                                             pendingForEach:edge.edgeType == CSLiveMachinePlanEdgeTypeForEach]];
        BOOL leadsThere = distance != nil && distance.unsignedIntegerValue <= stepsLeft;
        if (!leadsThere && [self answerAt:edge.toSpec isSequence:nextIsSequence last:edge target:target holdsFile:holdsFile] == nil) {
            continue;
        }
        CSSearchState *nextKey = [CSSearchState media:edge.toSpec
                                           isSequence:nextIsSequence
                                       pendingForEach:edge.edgeType == CSLiveMachinePlanEdgeTypeForEach];

        // What the planner makes of the step: none where it would join one value or
        // use a cap again; where it keeps the type and count in hand, the last of the
        // route.
        CSRouteStep *routeStep = CSEdgeRouteStep(edge);
        CSStepUse use = routeStep == nil ? CSStepUseGoesOn : [CSCapUrn useOfStep:routeStep
                                                                      afterPath:taken
                                                               sourceIsSequence:sourceIsSequence
                                                                           here:current];

        if (use == CSStepUseLast || (use == CSStepUseGoesOn && ![visited containsObject:nextKey])) {
            // Convert edge type to step info
            CSStrandStep *step = [[CSStrandStep alloc] init];
            step.fromSpec = [edge.fromSpec toString];
            step.toSpec = [edge.toSpec toString];

            switch (edge.edgeType) {
                case CSLiveMachinePlanEdgeTypeCap:
                    step.stepType = CSStrandStepTypeCap;
                    step.capUrn = [edge.capUrn toString];
                    step.specificity = edge.specificity;
                    step.inputIsSequence = edge.inputIsSequence;
                    step.outputIsSequence = edge.outputIsSequence;
                    step.outputUrn = [edge.outputUrn toString];
                    break;
                case CSLiveMachinePlanEdgeTypeForEach:
                    step.stepType = CSStrandStepTypeForEach;
                    step.mediaUrn = [edge.toSpec toString];
                    break;
                case CSLiveMachinePlanEdgeTypeCollect:
                    step.stepType = CSStrandStepTypeCollect;
                    step.mediaUrn = [edge.fromSpec toString];
                    break;
            }

            [currentPath addObject:step];
            if (routeStep != nil) [taken addObject:routeStep];

            [self dfsFindPaths:source
                        target:target
                     holdsFile:holdsFile
                          last:edge
              sourceIsSequence:sourceIsSequence
                         taken:taken
                       current:edge.toSpec
                     distances:distances
                   currentPath:currentPath
                       visited:visited
                      allPaths:allPaths
                      // Nothing follows a last step.
                      maxDepth:use == CSStepUseLast ? currentPath.count : maxDepth
                      maxPaths:maxPaths
                    isSequence:nextIsSequence];

            [currentPath removeLastObject];
            if (routeStep != nil) [taken removeLastObject];
        }
    }

    // Remove from visited for backtracking (enables multiple paths through same node)
    [visited removeObject:currentKey];
}

- (BOOL)canFollowForEach:(CSLiveMachinePlanEdge *)edge {
    return edge.edgeType == CSLiveMachinePlanEdgeTypeCap && !edge.inputIsSequence;
}

// MARK: - Path Comparison (Deterministic Ordering)

/// Sort by: cap_step_count asc, total specificity desc, then the steps compared
/// structurally in turn, the shorter path first when one is a prefix of the
/// other. No URN is compared as text.
/// Mirrors Rust: LiveCapFab::compare_paths
+ (NSComparisonResult)comparePaths:(CSStrand *)a with:(CSStrand *)b {
    // 1. Fewer cap steps first
    if (a.capStepCount != b.capStepCount) {
        return a.capStepCount < b.capStepCount ? NSOrderedAscending : NSOrderedDescending;
    }

    // 2. Higher total specificity first
    NSUInteger specA = 0, specB = 0;
    for (CSStrandStep *step in a.steps) {
        specA += step.specificity;
    }
    for (CSStrandStep *step in b.steps) {
        specB += step.specificity;
    }
    if (specA != specB) {
        return specA > specB ? NSOrderedAscending : NSOrderedDescending;
    }

    // 3. Step by step, structurally
    NSUInteger minCount = MIN(a.steps.count, b.steps.count);
    for (NSUInteger i = 0; i < minCount; i++) {
        NSComparisonResult cmp = [self compareStep:a.steps[i] with:b.steps[i]];
        if (cmp != NSOrderedSame) return cmp;
    }

    // Shorter path first if all steps match so far
    if (a.steps.count != b.steps.count) {
        return a.steps.count < b.steps.count ? NSOrderedAscending : NSOrderedDescending;
    }

    return NSOrderedSame;
}

/// A step's place in the structural step order: a cap, then a ForEach, then a Collect.
+ (NSInteger)stepRank:(CSStrandStepType)stepType {
    switch (stepType) {
        case CSStrandStepTypeCap:
            return 0;
        case CSStrandStepTypeForEach:
            return 1;
        case CSStrandStepTypeCollect:
            return 2;
    }
    [NSException raise:NSInternalInconsistencyException
                format:@"strand step invariant: no step type %ld", (long)stepType];
    return -1;
}

/// A media URN a planned step carries. The planner wrote it from a parsed URN,
/// so one that does not parse is a broken invariant.
+ (CSMediaUrn *)stepMedia:(nullable NSString *)text {
    NSError *error = nil;
    CSMediaUrn *media = text != nil ? [CSMediaUrn fromString:text error:&error] : nil;
    if (media == nil) {
        [NSException raise:NSInternalInconsistencyException
                    format:@"strand step invariant: '%@' parses as a media URN: %@",
                           text, error.localizedDescription];
    }
    return media;
}

/// A cap URN a planned cap step carries; one that does not parse is a broken invariant.
+ (CSCapUrn *)stepCap:(nullable NSString *)text {
    NSError *error = nil;
    CSCapUrn *cap = text != nil ? [CSCapUrn fromString:text error:&error] : nil;
    if (cap == nil) {
        [NSException raise:NSInternalInconsistencyException
                    format:@"strand step invariant: '%@' parses as a cap URN: %@",
                           text, error.localizedDescription];
    }
    return cap;
}

/// Structural comparison of two strand steps: by rank; caps by their cap URNs'
/// structural order and then the output they take (the main output, nil,
/// before a named one); ForEach and Collect by their media URN; then each
/// step's fromSpec and toSpec as media URNs.
/// Mirrors Rust: LiveCapFab::compare_steps
+ (NSComparisonResult)compareStep:(CSStrandStep *)a with:(CSStrandStep *)b {
    NSInteger rankA = [self stepRank:a.stepType];
    NSInteger rankB = [self stepRank:b.stepType];
    if (rankA != rankB) {
        return rankA < rankB ? NSOrderedAscending : NSOrderedDescending;
    }

    if (a.stepType == CSStrandStepTypeCap) {
        NSComparisonResult byCap = [[self stepCap:a.capUrn] compareStructurally:[self stepCap:b.capUrn]];
        if (byCap != NSOrderedSame) return byCap;
        if (a.outputUrn == nil || b.outputUrn == nil) {
            if (a.outputUrn != nil || b.outputUrn != nil) {
                return a.outputUrn == nil ? NSOrderedAscending : NSOrderedDescending;
            }
        } else {
            NSComparisonResult byOutput =
                [[self stepMedia:a.outputUrn] compareStructurally:[self stepMedia:b.outputUrn]];
            if (byOutput != NSOrderedSame) return byOutput;
        }
    } else {
        NSComparisonResult byMedia =
            [[self stepMedia:a.mediaUrn] compareStructurally:[self stepMedia:b.mediaUrn]];
        if (byMedia != NSOrderedSame) return byMedia;
    }

    NSComparisonResult byFrom = [[self stepMedia:a.fromSpec] compareStructurally:[self stepMedia:b.fromSpec]];
    if (byFrom != NSOrderedSame) return byFrom;
    return [[self stepMedia:a.toSpec] compareStructurally:[self stepMedia:b.toSpec]];
}

@end
