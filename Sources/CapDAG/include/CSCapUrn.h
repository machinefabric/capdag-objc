//
//  CSCapUrn.h
//  Flat Tag-Based Cap Identifier System with Required Direction
//
//  This provides a flat, tag-based cap URN system with structural direction (in→out),
//  pattern matching, and graded specificity comparison.
//
//  Structural coordinates:
//  - inSpec: input media URN (defaults to "media:")
//  - outSpec: output media URN (defaults to "media:")
//  - effect: runtime media relation ("declared" by default)
//
//  Every other tag is a cap-tag, stored as the constraint it writes
//  (tagged-urn's CSTagConstraint):
//    K=v  - exact: must have key K with exact value v
//    K    - present (also K=*): must have key K with any value
//    !K   - absent (also K=!): must NOT have key K
//    ?K   - unconstrained (also K=?): no constraint on key K
//    K?=v - optionalNot: absent, or present and not v
//    K!=v - presentNot: present and not v
//
//  Uses CSTaggedUrn for parsing to ensure consistency across implementations.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class CSTaggedUrn;
@class CSTagConstraint;
@class CSMediaUrn;

/// Functional category of a cap, derived from all four structural axes
/// (`in`, `out`, `effect`, and the remaining tags). The classification is
/// **logical** — the dispatch protocol does not branch on `CSCapKind`.
/// Exposed so tools, UIs, planners, and tests can reason about a
/// cap's role without re-deriving the rules.
///
/// `media:void` is the **unit type** (no meaningful value).
/// `media:` is the **top type** (universal wildcard). With those
/// anchors the five kinds fall out:
///
///   Identity   in=media:, out=media:, effect=none, no other tags →  A → A
///   Source     in=media:void, out!=void              →  () → B
///   Sink       in!=void, out=media:void              →  A → ()
///   Effect     in=media:void, out=media:void         →  () → ()
///   Transform  anything else
///
/// Identity is the explicit `effect=none` cap on every axis: input wide
/// open, output wide open, no operation/metadata tags, and no runtime
/// media/type change.
typedef NS_ENUM(NSInteger, CSCapKind) {
    CSCapKindIdentity,
    CSCapKindSource,
    CSCapKindSink,
    CSCapKindEffect,
    CSCapKindTransform,
};

typedef NS_ENUM(NSInteger, CSCapEffect) {
    CSCapEffectDeclared,
    CSCapEffectNone,
    CSCapEffectPatch,
    CSCapEffectAny,
};

/// Stable wire/log/UI label for a CSCapKind value (snake_case to
/// match other capdag enum serializations on the wire).
FOUNDATION_EXPORT NSString *CSCapKindToString(CSCapKind kind);

/// Per-axis weights for cap-URN specificity. Two orders of magnitude
/// separate each axis to keep them in distinct digit slots while
/// folding into a single comparable integer.
///   spec_C(c) = WeightOut*spec_U(out) + WeightIn*spec_U(in) + spec_U(y)
static const NSUInteger CSCapUrnWeightOut = 10000;
static const NSUInteger CSCapUrnWeightIn  = 100;

@class CSCapUrn;

/// What the planner makes of a step of a route (CapDAG.StepUse).
typedef NS_ENUM(NSInteger, CSStepUse) {
    /// It is no step here: it would join one value, or the route has used its cap.
    CSStepUseRefused,
    /// It is a step, and the route may go on from it.
    CSStepUseGoesOn,
    /// It is a step only where the route ends with it: it keeps what is in hand at
    /// its type and count, and makes something else of the same form.
    CSStepUseLast,
};

/// A step of a planned route as the proved model reads it: a cap with what it
/// gives here, and whether it takes and gives a sequence; or a ForEach, which runs
/// what follows once for each item.
@interface CSRouteStep : NSObject
/// The cap; nil for a ForEach.
@property (nonatomic, strong, readonly, nullable) CSCapUrn *cap;
/// What the cap gives here; nil for a ForEach.
@property (nonatomic, strong, readonly, nullable) CSMediaUrn *gives;
@property (nonatomic, assign, readonly) BOOL takesMany;
@property (nonatomic, assign, readonly) BOOL givesMany;
+ (instancetype _Nonnull)stepOfCap:(CSCapUrn * _Nonnull)cap
                             gives:(CSMediaUrn * _Nonnull)gives
                         takesMany:(BOOL)takesMany
                         givesMany:(BOOL)givesMany;
+ (instancetype _Nonnull)forEachStep;
@end

/**
 * A cap URN with direction (in→out), effect, and optional tags
 *
 * Direction and effect are integral to a cap's identity.
 * An omitted `in` or `out`, or one written as a marker (`in`, `in=*`), is the
 * top media `media:`; an exact value is a media URN, kept in canonical form;
 * any other form is refused, and so is a quoted `in="*"`, the literal value `*`.
 * Omitted `effect` defaults to `declared`.
 *
 * Examples:
 * - cap:in="media:void";generate;out="media:binary";target=thumbnail
 * - cap:in="media:binary";extract;out="media:object";target=metadata
 * - cap:in="media:string";embed;out="media:number-array"
 */
@interface CSCapUrn : NSObject <NSCopying, NSSecureCoding>

/// A cap is made by parsing or by the constructors below, which validate it; there is no empty one.
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

/// The input media URN, in canonical form - e.g., "media:void", "media:string", or "media:"
@property (nonatomic, readonly) NSString *inSpec;

/// The output media URN, in canonical form - e.g., "media:record", "media:", or "media:void"
@property (nonatomic, readonly) NSString *outSpec;

/// The effect coordinate. Omitted `effect` defaults to `declared`.
@property (nonatomic, readonly) NSString *effectSpec;

/// The cap-tags, each as the constraint it writes (excludes in, out and effect)
@property (nonatomic, readonly) NSDictionary<NSString *, CSTagConstraint *> *tags;

/**
 * Create a cap URN from a string
 * Format: cap:in="<media-urn>";out="<media-urn>";key1=value1;...
 * `in` and `out` may be omitted; they default to `media:`.
 * `effect` may be omitted; it defaults to `declared`.
 *
 * Uses CSTaggedUrn for parsing to ensure consistency with tagged-urn library.
 *
 * @param string The cap URN string (e.g., "cap:in=\"media:void\";generate;out=\"media:object\"")
 * @param error Error if the string format is invalid or in/out missing/invalid
 * @return A new CSCapUrn instance or nil if invalid
 */
+ (nullable instancetype)fromString:(NSString * _Nonnull)string error:(NSError * _Nullable * _Nullable)error;

/**
 * Create a cap URN from a tag map, as string parsing reads one: `in`, `out`
 * and `effect` are taken out of it and read exactly as fromString reads them,
 * and the rest are the cap-tags.
 *
 * @param tags Every tag, each as a constraint
 * @param error Error if a direction, the effect or a cap-tag is refused
 * @return A new CSCapUrn instance or nil if invalid
 */
+ (nullable instancetype)fromTags:(NSDictionary<NSString *, CSTagConstraint *> * _Nonnull)tags error:(NSError * _Nullable * _Nullable)error;

/**
 * Create a cap URN from its direction specs, effect and cap-tags.
 * `inSpec` and `outSpec` are media URNs, kept in canonical form; `*` and
 * `media:` are both the top media `media:`, as in parsing, and an empty spec
 * is refused. `effect` is declared, none, patch or `?`. The cap-tags may not
 * name `in`, `out` or `effect`.
 * Mirrors Rust: CapUrn::new
 */
+ (nullable instancetype)fromInSpec:(NSString * _Nonnull)inSpec
                            outSpec:(NSString * _Nonnull)outSpec
                             effect:(NSString * _Nonnull)effect
                               tags:(NSDictionary<NSString *, CSTagConstraint *> * _Nonnull)tags
                              error:(NSError * _Nullable * _Nullable)error;

/**
 * Get the input spec ID
 * @return The input spec ID
 */
- (NSString *)getInSpec;

/**
 * Get the output spec ID
 * @return The output spec ID
 */
- (NSString *)getOutSpec;

/**
 * Get the effect coordinate string.
 * @return The canonical effect coordinate (`declared`, `none`, `patch`, or `?`)
 */
- (NSString *)getEffectSpec;

/**
 * Get the parsed effect coordinate.
 * @return The parsed effect enum
 */
- (CSCapEffect)effect;

/**
 * Functional category of this cap, derived from all four structural axes:
 * `in`, `out`, `effect`, and the rest of the tags. See CSCapKind doc for the
 * full taxonomy. Identity requires top/top, explicit `effect=none`, and no
 * extra tags.
 *
 * Aborts (NSAssert) if either side is not a valid media URN — that
 * only happens on internally inconsistent state since CSCapUrn
 * construction validates both sides.
 */
- (CSCapKind)kind;

/**
 * The constraint this cap writes for the cap-tag `key`, or nil when it does
 * not mention it. Key is normalized to lowercase. The direction and the
 * effect are not cap-tags: they are read with getInSpec, getOutSpec and
 * effect.
 */
- (nullable CSTagConstraint *)getTag:(NSString * _Nonnull)key;

/**
 * The exact value this cap writes for the cap-tag `key` (`key=value`); nil
 * when it does not mention the key or constrains it in another form.
 */
- (nullable NSString *)exactValue:(NSString * _Nonnull)key;

/**
 * Whether this cap writes the exact value `value` for the cap-tag `key`
 * (`key=value`). Key is normalized to lowercase; value comparison is
 * case-sensitive.
 */
- (BOOL)hasTag:(NSString * _Nonnull)key withValue:(NSString * _Nonnull)value;

/**
 * Whether the cap-tag `tagName` is present as a marker (written as just the
 * key). Example: `cap:constrained;...` has marker tag "constrained".
 */
- (BOOL)hasMarkerTag:(NSString * _Nonnull)tagName;

/**
 * Infer the runtime output media for this cap from a concrete runtime input:
 * what the cap gives for it, computed by the proved model (CapDAG.Exec.capGives,
 * which is Cap.gives).
 *
 * `effect=declared` returns the declared output media.
 * `effect=none` returns the runtime input unchanged.
 * `effect=patch` returns the runtime input with the keys the declared input and
 * output disagree on set to what the output says.
 *
 * @param runtimeInput The concrete runtime input media URN
 * @param error Error if the effect declaration is invalid or cannot be applied
 * @return The inferred runtime output media or nil on error
 */
- (nullable CSMediaUrn *)inferRuntimeOutputMedia:(CSMediaUrn * _Nonnull)runtimeInput error:(NSError * _Nullable * _Nullable)error;

/**
 * THE effect-audit predicate: does an actually-emitted runtime output keep this
 * cap's effect contract for the given runtime input? Every check of "did the
 * cap emit what its effect promised" goes through this, so the contract has one
 * definition — the proved model's (CapDAG.Exec.audit, which is Cap.audits).
 * Both media are those of values that exist, read complete.
 *
 * effect=declared promises its declared out=, read complete — what it does not
 * mention, the cap does not give — so the emission must be inside it: a cap
 * declaring out=media:record may emit media:record, and not
 * media:enc=utf8;fmt=json;record. effect=none / effect=patch give exactly what
 * their effect makes of the input, so the emission must be that.
 *
 * @param runtimeInput The concrete runtime input media URN
 * @param runtimeOutput The media URN the cap actually emitted
 * @param error Set when the inference itself is impossible (nonconforming
 *        runtime input, unconstrained ?effect, inconsistent URN state) — an
 *        upstream contract break, not an emission mismatch. A clean
 *        nonconformant emission returns NO with no error.
 * @return YES iff the emission satisfies the effect contract
 */
- (BOOL)isConformantRuntimeOutput:(CSMediaUrn * _Nonnull)runtimeInput
                    runtimeOutput:(CSMediaUrn * _Nonnull)runtimeOutput
                            error:(NSError * _Nullable * _Nullable)error;

/**
 * Is `stated`, what a handler says this effect=declared cap gave, inside the
 * declared out= read complete? The proved model's audit (CapDAG.Exec.audit,
 * which is Cap.audits): a declared cap gives its output whatever it is sent, so
 * the answer does not depend on the input.
 *
 * @param stated The label the handler states
 * @param error Set for any other effect: what an effect=none or effect=patch
 *        cap gives is fixed by what it is sent, and ?effect says nothing of it.
 *        Swift throws only when it is set, and otherwise returns the answer.
 * @return YES iff `stated` is inside the declared output
 */
- (BOOL)declaredOutputHolds:(CSMediaUrn * _Nonnull)stated
                      error:(NSError * _Nullable * _Nullable)error
    __attribute__((swift_error(nonnull_error)));

/**
 * Add or replace a cap-tag. The key must be an identifier; the constraint one
 * a URN can write; a structural key (`in`, `out`, `effect`) is refused —
 * those change with withInSpec:, withOutSpec: and withEffect:.
 *
 * @return The new cap, or nil with an error naming what was refused
 */
- (nullable CSCapUrn *)withTag:(NSString * _Nonnull)key
                    constraint:(CSTagConstraint * _Nonnull)constraint
                         error:(NSError * _Nullable * _Nullable)error;

/**
 * Create a new cap URN with a changed input spec
 * @param inSpec The new input spec ID
 * @return A new CSCapUrn instance with the changed inSpec
 */
- (CSCapUrn * _Nonnull)withInSpec:(NSString * _Nonnull)inSpec;

/**
 * Create a new cap URN with a changed output spec
 * @param outSpec The new output spec ID
 * @return A new CSCapUrn instance with the changed outSpec
 */
- (CSCapUrn * _Nonnull)withOutSpec:(NSString * _Nonnull)outSpec;

/**
 * Create a new cap URN with a non-structural tag removed.
 * Reserved structural keys (`in`, `out`, `effect`) are illegal here and raise
 * `NSInvalidArgumentException`. Structural coordinates cannot be removed.
 *
 * @param key The tag key to remove
 * @return A new CSCapUrn instance with the tag removed
 */
- (CSCapUrn * _Nonnull)withoutTag:(NSString * _Nonnull)key;

/**
 * Whether `cap` fits this cap read as a PATTERN over caps — what a search asks:
 * `cap`'s input is within this pattern's, its output is within the pattern's —
 * everything it gives is of the type the pattern names, its declared output read
 * complete — its effect is the pattern's (a pattern's `?effect` fits any), and
 * its cap-tags — complete: a cap has the tags it has — satisfy the pattern's.
 * `cap:out="media:ext=pdf"` fits caps giving `media:ext=pdf` or
 * `media:document;ext=pdf`, and not one giving `media:`, which gives a thing with
 * no tags.
 *
 * An output the pattern leaves open asks nothing. `cap:candle` fits every cap
 * tagged `candle`, whatever it gives.
 *
 * Decided by the proved model (CapDAG.Exec.accepts, which is CapDAG.fits). For a
 * question no cap URN can spell — "what gives this, whatever it takes" — ask a
 * CSCapQuery.
 *
 * @param cap The cap to test against this pattern
 * @return YES if the cap fits
 */
- (BOOL)accepts:(CSCapUrn * _Nonnull)cap;

/**
 * Whether this cap fits `pattern`: [pattern accepts:self].
 *
 * @param pattern The pattern cap to check against
 * @return YES if this cap fits the pattern
 */
- (BOOL)conformsTo:(CSCapUrn * _Nonnull)pattern;

/**
 * Whether this candidate SERVES `request` — the predicate routing and dispatch
 * act on.
 *
 * The request is a call: it sends what its input says and asks for its output.
 * The candidate takes at least what the call sends; what it gives for that is
 * inside what the call asks for; it has the effect asked for unless the call
 * says `?effect`; and it has the cap-tags asked for — its own tags being
 * complete, so a request for `!x` is served by a candidate that does not
 * mention `x`, and a candidate may carry tags the request does not ask about.
 *
 * What the candidate gives is what its effect says: a declared output, read
 * complete — what it does not mention, the candidate does not give — or, for
 * effect=none and effect=patch, what the call sends with the effect applied. A
 * call always says what it sends: one whose input is `media:` (or omitted)
 * sends anything, and only a candidate that takes anything serves it.
 *
 * This is a guarantee. What only could serve does not; see mayDispatch: and
 * -[CSCapQuery grade:]. Decided by the proved model (CapDAG.Exec.dispatch,
 * which is CapDAG.serves). Not symmetric.
 *
 * @param request The request cap
 * @return YES if this candidate serves the request
 */
- (BOOL)isDispatchable:(CSCapUrn * _Nonnull)request;

/**
 * The position in `candidates` of the cap the proved ranking chooses to serve
 * `request` (CapDAG.Exec.select): among the candidates that serve it, the one
 * whose ranking key is least, and of equal keys the first.
 *
 * @param candidates The candidates, in registration order
 * @param request The request cap
 * @return The chosen candidate's position, or NSNotFound when none serves it
 */
+ (NSUInteger)selectFromCandidates:(NSArray<CSCapUrn *> * _Nonnull)candidates
                        forRequest:(CSCapUrn * _Nonnull)request
    NS_SWIFT_NAME(selectFromCandidates(_:forRequest:));

/**
 * The position in `candidates`, in the order they were registered, of the cap
 * a router sends `request` to (CapDAG.Exec.selectRoute): the first that serves
 * the request and is equivalent to `preferred`, when it is not nil and one is
 * there; otherwise the one the proved ranking chooses
 * (selectFromCandidates:forRequest:).
 *
 * @param candidates The candidates, in registration order
 * @param request The request cap
 * @param preferred The cap the request prefers, or nil
 * @return The chosen candidate's position, or NSNotFound when none serves it
 */
+ (NSUInteger)selectRouteFromCandidates:(NSArray<CSCapUrn *> * _Nonnull)candidates
                             forRequest:(CSCapUrn * _Nonnull)request
                              preferred:(CSCapUrn * _Nullable)preferred
    NS_SWIFT_NAME(selectRouteFromCandidates(_:forRequest:preferred:));

/**
 * How this candidate ranks against `other` for `request` in the proved ranking
 * (their CapDAG.Exec.rankingKey, the smaller first): NSOrderedAscending when
 * this one ranks first, NSOrderedSame when the ranking cannot tell them apart.
 */
- (NSComparisonResult)compareRankWith:(CSCapUrn * _Nonnull)other
                           forRequest:(CSCapUrn * _Nonnull)request;

/**
 * Whether this candidate COULD serve `request`: not guaranteed, not excluded.
 * For exploring what the fabric might do — never for routing a call, which must
 * be served.
 */
- (BOOL)mayDispatch:(CSCapUrn * _Nonnull)request;

/** Whether what this cap gives, `next` takes: the edge of a route. */
- (BOOL)flowsInto:(CSCapUrn * _Nonnull)next;

/**
 * Whether what this cap gives COULD be something `next` takes: an edge a search
 * may explore and a run has to check.
 */
- (BOOL)mayFlowInto:(CSCapUrn * _Nonnull)next;

/**
 * This cap on the proved model's side (a CapDAG.Exec.WfCap on lungo's runtime),
 * owned by this cap and alive as long as it is.
 */
@property (nonatomic, readonly) const struct lungo_value *formalValue NS_RETURNS_INNER_POINTER;

/**
 * Whether the two caps are on one chain: one stands in for the other on every
 * side. Both are read as descriptions — nothing is unknown.
 *
 * @param other The other cap to compare with
 * @return YES if the two caps are comparable
 */
- (BOOL)isComparable:(CSCapUrn * _Nonnull)other;

/**
 * Whether the two are the SAME cap: equivalent on every side, the effects
 * agreeing. What resolving a name to its cap asks. Nothing is read as unknown:
 * a cap that promises no particular output is not the same cap as one that
 * promises pages, though as a pattern it fits it.
 *
 * @param other The other cap to compare with
 * @return YES if the two caps are equivalent
 */
- (BOOL)isEquivalent:(CSCapUrn * _Nonnull)other;

/**
 * Structural total order of two cap URNs: `in=` and then `out=` as media URNs
 * (CSMediaUrn -compareStructurally:), then the effect in CSCapEffect's order
 * (declared, none, patch, unspecified), then the cap-tags in the tagged
 * URN's order by parts (CSTaggedUrn -compare:). Never the order of the
 * canonical text.
 * Mirrors Rust: impl Ord for CapUrn
 */
- (NSComparisonResult)compareStructurally:(CSCapUrn * _Nonnull)other;

/**
 * Get the specificity score for cap matching: the weighted sum of the per-tag score
 * across the three axes (`out`, `in`, `y`), each tag scored by what it allows:
 *
 *   | What a tag allows                      | Forms                     | Score |
 *   |----------------------------------------|---------------------------|------:|
 *   | absence and every value                | `?x`                      |     0 |
 *   | absence and some values, not every one | `x?=v`, `x?=a|b`, `x=a|!` |     1 |
 *   | every value                            | `x` (`x=*`)               |     2 |
 *   | two or more values, not every value    | `x!=v`, `x=a|b`           |     3 |
 *   | exactly one value                      | `x=v`                     |     4 |
 *   | only absence                           | `!x`                      |     5 |
 *
 * Includes direction specs (in/out) in the score.
 *
 * @return The total specificity score
 */
- (NSUInteger)specificity;

/**
 * Check if this cap is more specific than another
 * @param other The other cap to compare specificity with
 * @return YES if this cap is more specific
 */
- (BOOL)isMoreSpecificThan:(CSCapUrn * _Nonnull)other;

/**
 * What of a route that ends a plan answers `target`: what it gives, `given`,
 * inside the target; or, when no file type is inside the target (`holdsFile` is
 * -[CSMediaUrn holdsFile:]'s answer), the value its last cap saves, inside the
 * target. `lastCap` is that cap and `taken` the value it takes, both nil when
 * the route's last step is no cap giving its main output; a save cap is read
 * from its declaration. nil when nothing of the route answers it.
 *
 * Decided by the proved model (CapDAG.Exec.routeAnswer).
 */
+ (nullable CSMediaUrn *)routeAnswerTo:(CSMediaUrn * _Nonnull)target
                             holdsFile:(BOOL)holdsFile
                                 given:(CSMediaUrn * _Nonnull)given
                               lastCap:(nullable CSCapUrn *)lastCap
                                 taken:(nullable CSMediaUrn *)taken;

/**
 * What the planner makes of `step` after a route's `path`, which began with one
 * value or a sequence, with `here` in hand.
 *
 * Decided by the proved model (CapDAG.Exec.routeStepUse).
 */
+ (CSStepUse)useOfStep:(CSRouteStep * _Nonnull)step
             afterPath:(NSArray<CSRouteStep *> * _Nonnull)path
      sourceIsSequence:(BOOL)sourceIsSequence
                  here:(CSMediaUrn * _Nonnull)here;

/**
 * Whether `step` reaches another node from `here`: it joins no value that is
 * `alone` (no sequence, no item of a map), and does not give back the type and
 * count in hand.
 *
 * Decided by the proved model (CapDAG.Exec.stepReaches).
 */
+ (BOOL)step:(CSRouteStep * _Nonnull)step
 reachesFrom:(CSMediaUrn * _Nonnull)here
  isSequence:(BOOL)isSequence
       alone:(BOOL)alone;

/**
 * The order of the routes to `target` from one value or a sequence, route i being
 * the steps `routes[i]` and `answers[i]` what of it answers the target: their
 * indices, the nearest to the target first, measured as dispatch ranks caps
 * (exactly as specific, then the nearest more specific, then the nearest less
 * specific); then fewer caps, the joins of a route that gives one result for the
 * whole not counted; then one result for the whole before one for each part; then
 * the more specific caps. Routes equal in all of these keep the order they are
 * given in.
 *
 * Decided by the proved model (CapDAG.Exec.routesInOrder).
 */
+ (NSArray<NSNumber *> * _Nonnull)routesInOrderTo:(CSMediaUrn * _Nonnull)target
                                 sourceIsSequence:(BOOL)sourceIsSequence
                                           routes:(NSArray<NSArray<CSRouteStep *> *> * _Nonnull)routes
                                          answers:(NSArray<CSMediaUrn *> * _Nonnull)answers;

/**
 * The same cap with `key` made unconstrained where it constrains it: `in` or
 * `out` becomes `media:`, `effect` the unconstrained `?`, and a cap-tag it
 * has a marker (present).
 *
 * @param key The tag key to set to wildcard
 * @return A new CSCapUrn instance with the tag set to wildcard
 */
- (CSCapUrn * _Nonnull)withWildcardTag:(NSString * _Nonnull)key;

/**
 * Create a new cap URN with a changed effect coordinate.
 * @param effect The new effect coordinate
 * @return A new CSCapUrn instance with the changed effect
 */
- (CSCapUrn * _Nonnull)withEffect:(CSCapEffect)effect;

/**
 * Create a new cap with only specified tags
 * @param keys Array of tag keys to include
 * @return A new CSCapUrn instance with only the specified tags
 */
- (CSCapUrn * _Nonnull)subset:(NSArray<NSString *> * _Nonnull)keys;

/**
 * Merge with another cap (other takes precedence for conflicts)
 * @param other The cap to merge with
 * @return A new CSCapUrn instance with merged tags
 */
- (CSCapUrn * _Nonnull)merge:(CSCapUrn * _Nonnull)other;

/**
 * Get the canonical string representation of this cap
 * @return The cap URN as a string
 */
- (NSString *)toString;


@end

/// Error domain for cap URN errors
FOUNDATION_EXPORT NSErrorDomain const CSCapUrnErrorDomain;

/// Error codes for cap URN operations
typedef NS_ERROR_ENUM(CSCapUrnErrorDomain, CSCapUrnError) {
    CSCapUrnErrorInvalidFormat = 1,
    CSCapUrnErrorEmptyTag = 2,
    CSCapUrnErrorInvalidCharacter = 3,
    CSCapUrnErrorInvalidTagFormat = 4,
    CSCapUrnErrorMissingCapPrefix = 5,
    CSCapUrnErrorDuplicateKey = 6,
    CSCapUrnErrorUnterminatedQuote = 8,
    CSCapUrnErrorInvalidEscapeSequence = 9,
    CSCapUrnErrorMissingInSpec = 10,
    CSCapUrnErrorMissingOutSpec = 11,
    CSCapUrnErrorInvalidInSpec = 12,
    CSCapUrnErrorInvalidOutSpec = 13,
    CSCapUrnErrorInvalidEffect = 14,
    CSCapUrnErrorInvalidEffectApplication = 15,
    CSCapUrnErrorIllegalDeclaration = 16,
    /// A value given twice in one set of values
    CSCapUrnErrorDuplicateValue = 17
};

/**
 * Builder for creating cap URNs fluently.
 * Both inSpec and outSpec MUST be set before build() succeeds.
 * Effect defaults to `declared`.
 */
@interface CSCapUrnBuilder : NSObject

/**
 * Create a new builder
 * @return A new CSCapUrnBuilder instance
 */
+ (instancetype)builder;

/**
 * Set the input media URN (required)
 * @param spec The input media URN (e.g., "media:void") or "*" for wildcard
 * @return This builder instance for chaining
 */
- (CSCapUrnBuilder * _Nonnull)inSpec:(NSString * _Nonnull)spec;

/**
 * Set the output media URN (required)
 * @param spec The output media URN (e.g., "media:object") or "*" for wildcard
 * @return This builder instance for chaining
 */
- (CSCapUrnBuilder * _Nonnull)outSpec:(NSString * _Nonnull)spec;

/**
 * Set the effect coordinate.
 * @param effect The effect coordinate
 * @return This builder instance for chaining
 */
- (CSCapUrnBuilder * _Nonnull)effect:(CSCapEffect)effect;

/**
 * Add a cap-tag of any form, its key normalized to lowercase. The key is
 * checked, with the constraint, when the cap is built. Reserved structural
 * keys (`in`, `out`, `effect`) raise `NSInvalidArgumentException`: use
 * inSpec:, outSpec:, or effect: instead.
 */
- (CSCapUrnBuilder * _Nonnull)tag:(NSString * _Nonnull)key constraint:(CSTagConstraint * _Nonnull)constraint;

/**
 * Add a cap-tag with the exact value `value`, taken literally.
 */
- (CSCapUrnBuilder * _Nonnull)tag:(NSString * _Nonnull)key value:(NSString * _Nonnull)value;

/**
 * Add a cap-tag as a marker (written as just the key).
 */
- (CSCapUrnBuilder * _Nonnull)marker:(NSString * _Nonnull)key;

/**
 * Build the final CapUrn
 * Fails if inSpec or outSpec not set.
 *
 * @param error Error if build fails
 * @return A new CSCapUrn instance or nil if error
 */
- (nullable CSCapUrn *)build:(NSError * _Nullable * _Nullable)error;

@end

NS_ASSUME_NONNULL_END
