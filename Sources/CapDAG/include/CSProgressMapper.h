//
//  CSProgressMapper.h
//  CapDAG
//
//  Progress mapping for DAG execution — maps child [0.0, 1.0] into parent range.
//  Mirrors Rust: src/orchestrator/executor.rs (ProgressMapper, map_progress)
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Progress callback: progress (0.0-1.0), cap URN string, human message
typedef void (^CSCapProgressFn)(float progress, NSString *capUrn, NSString *message);

// MARK: - Canonical Progress Mapping

/// Map child progress [0.0, 1.0] into parent range [base, base + weight].
/// Canonical formula used everywhere: DAG execution, ForEach items, peer calls.
/// Child progress is clamped to [0.0, 1.0] before mapping.
float CSMapProgress(float childProgress, float base, float weight);

// MARK: - ProgressMapper

/// Wraps a CSCapProgressFn with progress range subdivision.
/// Maps child [0.0, 1.0] into parent range [base, base + weight].
@interface CSProgressMapper : NSObject

/// The base offset in parent coordinate space
@property (nonatomic, readonly) float base;
/// The weight (range size) in parent coordinate space
@property (nonatomic, readonly) float weight;
/// The parent progress callback
@property (nonatomic, readonly, copy) CSCapProgressFn parent;

/// Create mapper that maps child [0.0, 1.0] into [base, base + weight]
- (instancetype)initWithParent:(CSCapProgressFn)parent
                          base:(float)base
                        weight:(float)weight;

/// Report child progress; clamped to [0.0, 1.0] and mapped to parent range
- (void)report:(float)childProgress capUrn:(NSString *)capUrn message:(NSString *)message;

/// Convert to a CSCapProgressFn for passing to APIs expecting one
- (CSCapProgressFn)asCapProgressFn;

/// Create a sub-mapper over a part of this mapper's range: the part from
/// subBase of it, subWeight long, each a fraction of this range.
///
/// subBase is clamped to [0, 1], and subWeight to [0, 1] and then to what
/// remains after subBase, so the part always lies within this mapper's range
/// and never reports into a sibling's share. For example, of a mapper over
/// [0.2, 0.8] (base=0.2, weight=0.6), subMapper(0.5, 0.5) maps to [0.5, 0.8]
/// and subMapper(0.8, 0.5) to [0.68, 0.8]. A NaN subBase or subWeight is
/// refused with a CSProgressRangeErrorNotANumber error naming it. Mirrors
/// Rust's ProgressMapper::sub_mapper.
- (nullable CSProgressMapper *)subMapperWithBase:(float)subBase
                                          weight:(float)subWeight
                                           error:(NSError **)error;

@end

// MARK: - ProgressRangeError

FOUNDATION_EXPORT NSErrorDomain const CSProgressRangeErrorDomain;

/// A part of a progress range that names no part of it. Mirrors Rust's
/// ProgressRangeError.
typedef NS_ERROR_ENUM(CSProgressRangeErrorDomain, CSProgressRangeError) {
    /// The argument of subMapperWithBase:weight:error: named by
    /// CSProgressRangeArgumentKey is not a number.
    CSProgressRangeErrorNotANumber = 1,
};

/// userInfo key of a CSProgressRangeErrorDomain error: the argument that is
/// not a number, "sub_base" or "sub_weight" (NSString).
FOUNDATION_EXPORT NSString * const CSProgressRangeArgumentKey;

NS_ASSUME_NONNULL_END
