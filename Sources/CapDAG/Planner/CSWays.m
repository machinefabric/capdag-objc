//
//  CSWays.m
//  Which of the routes a planner found are offered first (see CSWays.h).
//

#import "CSWays.h"
#import "CSCapUrn.h"
#import "CSMediaUrn.h"
#import "CSTaggedUrn.h"
#import "capdagFormal.h"

static void CSWaysDefect(NSString *reason) __attribute__((noreturn));
static void CSWaysDefect(NSString *reason) {
    @throw [NSException exceptionWithName:NSInternalInconsistencyException
                                   reason:[@"capdag: " stringByAppendingString:reason]
                                 userInfo:nil];
}

/// The model is total: a failure is a value it could not be handed.
static void CSWaysModelFailed(NSString *what, lungo_error *error) __attribute__((noreturn));
static void CSWaysModelFailed(NSString *what, lungo_error *error) {
    NSString *message = error ? @(lungo_error_message(error)) : @"no error was reported";
    if (error) lungo_error_free(error);
    CSWaysDefect([NSString stringWithFormat:@"the model could not %@: %@", what, message]);
}

/// A list of `count` values, each made by `item`; owned by the caller, and the
/// owner of its items.
static lungo_value *CSWaysList(NSUInteger count, lungo_value *(^item)(NSUInteger)) {
    lungo_value **items = calloc(MAX(count, (NSUInteger)1), sizeof(lungo_value *));
    for (NSUInteger i = 0; i < count; i++) items[i] = item(i);
    lungo_value *list = lungo_value_list(items, (size_t)count);
    free(items);
    return list;
}

static NSUInteger CSWaysNat(const lungo_value *value) {
    uint64_t n = 0;
    if (!lungo_value_get_nat(value, &n)) CSWaysDefect(@"a place the model gave back does not fit");
    return (NSUInteger)n;
}

static NSArray<NSNumber *> *CSWaysPlaces(const lungo_value *list) {
    size_t count = lungo_value_count(list);
    NSMutableArray<NSNumber *> *places = [NSMutableArray arrayWithCapacity:count];
    for (size_t i = 0; i < count; i++) [places addObject:@(CSWaysNat(lungo_value_item(list, i)))];
    return places;
}

static CSMediaUrn *CSWaysMedia(NSString *spec) {
    NSError *error = nil;
    CSMediaUrn *media = [CSMediaUrn fromString:spec error:&error];
    if (!media) CSWaysDefect([NSString stringWithFormat:@"a route holds %@, which is no media URN: %@", spec, error.localizedDescription]);
    return media;
}

#pragma mark - Results

@implementation CSWayResult
- (instancetype)initWithEach:(BOOL)each parts:(NSUInteger)parts joined:(BOOL)joined {
    if ((self = [super init])) {
        _each = each;
        _parts = parts;
        _joined = joined;
    }
    return self;
}
@end

@implementation CSArrangedWays
- (instancetype)initWithFirst:(NSArray<NSNumber *> *)first
                         more:(NSArray<NSNumber *> *)more
                      leftOut:(NSArray<NSNumber *> *)leftOut
                        taken:(nullable NSNumber *)taken {
    if ((self = [super init])) {
        _first = [first copy];
        _more = [more copy];
        _leftOut = [leftOut copy];
        _taken = taken;
    }
    return self;
}
- (NSArray<NSNumber *> *)offered {
    return [self.first arrayByAddingObjectsFromArray:self.more];
}
@end

#pragma mark - One way

/// A cap step of a route, as the model asks of it.
@interface CSWayStep : NSObject
@property (nonatomic, assign) NSUInteger cap;
@property (nonatomic, assign) NSUInteger kind;
@property (nonatomic, assign) BOOL passes;
@property (nonatomic, assign) BOOL sameType;
@property (nonatomic, assign) BOOL takesSeveral;
@property (nonatomic, assign) BOOL inside;
@property (nonatomic, assign) BOOL givesSeveral;
@end
@implementation CSWayStep
@end

/// What the model asks of one way: its steps, one after another, and what it
/// reads its input as, the file type left out.
@interface CSWayFacts : NSObject
@property (nonatomic, copy) NSArray<CSWayStep *> *steps;
@property (nonatomic, strong) CSMediaUrn *reads;
@end
@implementation CSWayFacts

/// The way's one strand, in a list, as the model reads a machine; owned by the
/// caller. A route's step takes what the step before it gave: point `i` of the
/// strand feeds step `i`, and point 0 is the input.
- (lungo_value *)formalStrands {
    NSArray<CSWayStep *> *steps = self.steps;
    lungo_value *formal = CSWaysList(steps.count, ^lungo_value *(NSUInteger i) {
        CSWayStep *step = steps[i];
        lungo_value *takes = CSWaysList(1, ^lungo_value *(NSUInteger one) {
            (void)one;
            return capdagFormal_taken_mk(lungo_value_nat(i), lungo_value_bool(step.takesSeveral), lungo_value_bool(step.inside));
        });
        lungo_value *gives = CSWaysList(1, ^lungo_value *(NSUInteger one) {
            (void)one;
            return capdagFormal_given_mk(lungo_value_nat(i + 1), lungo_value_bool(step.givesSeveral));
        });
        return capdagFormal_step_mk(lungo_value_nat(step.cap), lungo_value_nat(step.kind), lungo_value_bool(step.passes),
                                    lungo_value_bool(step.sameType), takes, gives);
    });
    NSUInteger end = steps.count;
    return CSWaysList(1, ^lungo_value *(NSUInteger one) {
        (void)one;
        return capdagFormal_strand_mk(formal, CSWaysList(1, ^lungo_value *(NSUInteger last) {
            (void)last;
            return lungo_value_nat(end);
        }));
    });
}
@end

/// Whether a way that reads its input as `a` reads it more closely than one
/// that reads it as `b`, as the model decides it (readsCloser).
static BOOL CSWaysCloser(CSMediaUrn *a, CSMediaUrn *b) {
    lungo_value *(^alone)(CSMediaUrn *) = ^lungo_value *(CSMediaUrn *media) {
        return CSWaysList(1, ^lungo_value *(NSUInteger one) {
            (void)one;
            return lungo_value_clone(media.inner.formalValue);
        });
    };
    lungo_value *first = alone(a), *second = alone(b), *result = NULL;
    lungo_error *error = NULL;
    int32_t status = capdagFormal_reads_closer(first, second, &result, &error);
    lungo_value_free(first);
    lungo_value_free(second);
    if (status != LUNGO_OK) CSWaysModelFailed(@"compare what two ways read", error);
    BOOL closer = lungo_value_get_bool(result);
    lungo_value_free(result);
    return closer;
}

#pragma mark - The ways

@implementation CSWays {
    BOOL _many;
    /// The abstract capabilities, the narrowest first: a capability is a case
    /// of the nearest one above it.
    NSArray<CSCapUrn *> *_abstracts;
    /// The capabilities of the ways, each once: the model knows a step by its
    /// capability's place here.
    NSMutableArray<CSCapUrn *> *_caps;
    NSMutableArray<CSWayFacts *> *_ways;
}

- (instancetype)initWithCaps:(NSArray<CSCap *> *)caps many:(BOOL)many {
    if ((self = [super init])) {
        _many = many;
        NSMutableArray<CSCapUrn *> *abstracts = [NSMutableArray array];
        for (CSCap *cap in caps) {
            if (cap.isAbstract) [abstracts addObject:cap.capUrn];
        }
        [abstracts sortUsingComparator:^NSComparisonResult(CSCapUrn *a, CSCapUrn *b) {
            if (a.specificity != b.specificity) return a.specificity > b.specificity ? NSOrderedAscending : NSOrderedDescending;
            return [a compareStructurally:b];
        }];
        _abstracts = [abstracts copy];
        _caps = [NSMutableArray array];
        _ways = [NSMutableArray array];
    }
    return self;
}

- (NSUInteger)numberOf:(CSCapUrn *)urn {
    for (NSUInteger i = 0; i < _caps.count; i++) {
        if ([_caps[i] isEquivalentTo:urn]) return i;
    }
    [_caps addObject:urn];
    return _caps.count - 1;
}

- (NSUInteger)addRoute:(CSStrand *)route {
    NSMutableArray<CSWayStep *> *steps = [NSMutableArray array];
    CSMediaUrn *reads = nil;
    for (CSStrandStep *step in route.steps) {
        // A ForEach says how the next step takes what is in hand, which the
        // model works out from how many values each step takes and gives.
        if (![step isCap]) continue;
        NSError *error = nil;
        CSCapUrn *urn = [CSCapUrn fromString:step.capUrn error:&error];
        if (!urn) CSWaysDefect([NSString stringWithFormat:@"a route's step is %@, which is no cap URN: %@", step.capUrn, error.localizedDescription]);
        CSMediaUrn *takes = CSWaysMedia([urn getInSpec]);
        CSMediaUrn *gives = CSWaysMedia(step.outputUrn ?: [urn getOutSpec]);
        CSWayStep *way = [[CSWayStep alloc] init];
        way.cap = [self numberOf:urn];
        way.kind = way.cap;
        for (CSCapUrn *above in _abstracts) {
            if ([urn conformsTo:above]) {
                way.kind = [self numberOf:above];
                break;
            }
        }
        way.passes = [urn effect] == CSCapEffectNone;
        way.sameType = [CSWaysMedia(step.fromSpec) isEquivalentTo:CSWaysMedia(step.toSpec)];
        way.takesSeveral = step.inputIsSequence;
        way.inside = [gives conformsTo:takes];
        way.givesSeveral = step.outputIsSequence;
        [steps addObject:way];
        // What the way reads its input as is what its first step takes. That it
        // is a file of some type is left out: a step that takes prose reads a
        // .txt as closely as one that takes the file.
        if (!reads) reads = [takes withoutTag:@"ext"];
    }
    if (!reads) CSWaysDefect(@"a way with no capability step makes nothing");
    CSWayFacts *facts = [[CSWayFacts alloc] init];
    facts.steps = steps;
    facts.reads = reads;
    [_ways addObject:facts];
    return _ways.count - 1;
}

- (CSWayResult *)resultOfWayAt:(NSUInteger)place {
    lungo_value *many = lungo_value_bool(_many), *strands = [_ways[place] formalStrands], *result = NULL;
    lungo_error *error = NULL;
    int32_t status = capdagFormal_results(many, strands, &result, &error);
    lungo_value_free(many);
    lungo_value_free(strands);
    if (status != LUNGO_OK) CSWaysModelFailed(@"say what a way gives", error);
    if (lungo_value_count(result) != 1) CSWaysDefect(@"a route has one end, and the model gave another number of results");
    const lungo_value *stands = lungo_value_item(result, 0);
    CSWayResult *given = [[CSWayResult alloc] initWithEach:lungo_value_get_bool(capdagFormal_stands_each(stands))
                                                     parts:CSWaysNat(capdagFormal_stands_parts(stands))
                                                    joined:lungo_value_get_bool(capdagFormal_stands_joined(stands))];
    lungo_value_free(result);
    return given;
}

/// The way at `place` as the model reads it; owned by the caller.
- (lungo_value *)formalWayAt:(NSUInteger)place hosted:(NSArray<NSNumber *> *)hosted {
    BOOL closest = YES;
    for (NSUInteger other = 0; other < _ways.count && closest; other++) {
        closest = !(hosted[other].boolValue && CSWaysCloser(_ways[other].reads, _ways[place].reads));
    }
    lungo_value *many = lungo_value_bool(_many), *here = lungo_value_bool(hosted[place].boolValue);
    lungo_value *close = lungo_value_bool(closest), *strands = [_ways[place] formalStrands], *way = NULL;
    lungo_error *error = NULL;
    int32_t status = capdagFormal_describe(many, here, close, strands, &way, &error);
    lungo_value_free(many);
    lungo_value_free(here);
    lungo_value_free(close);
    lungo_value_free(strands);
    if (status != LUNGO_OK) CSWaysModelFailed(@"describe a way", error);
    return way;
}

- (CSArrangedWays *)arrangeWithHosted:(NSArray<NSNumber *> *)hosted {
    if (hosted.count != _ways.count) {
        CSWaysDefect([NSString stringWithFormat:@"whether it can run here is said of %lu ways, and %lu were added",
                      (unsigned long)hosted.count, (unsigned long)_ways.count]);
    }
    lungo_value *ways = CSWaysList(_ways.count, ^lungo_value *(NSUInteger i) {
        return [self formalWayAt:i hosted:hosted];
    });
    lungo_value *one = lungo_value_bool(!_many), *result = NULL;
    lungo_error *error = NULL;
    int32_t status = capdagFormal_arrange(one, ways, &result, &error);
    lungo_value_free(one);
    lungo_value_free(ways);
    if (status != LUNGO_OK) CSWaysModelFailed(@"put the ways in order", error);
    const lungo_value *taken = lungo_value_get_option(capdagFormal_ways_taken(result));
    CSArrangedWays *arranged = [[CSArrangedWays alloc] initWithFirst:CSWaysPlaces(capdagFormal_ways_first(result))
                                                                more:CSWaysPlaces(capdagFormal_ways_more(result))
                                                             leftOut:CSWaysPlaces(capdagFormal_ways_left_out(result))
                                                               taken:taken ? @(CSWaysNat(taken)) : nil];
    lungo_value_free(result);
    return arranged;
}

@end
