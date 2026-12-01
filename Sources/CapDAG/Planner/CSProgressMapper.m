//
//  CSProgressMapper.m
//  CapDAG
//
//  Progress mapping for DAG execution.
//  Mirrors Rust: src/orchestrator/executor.rs
//

#import "CSProgressMapper.h"

// MARK: - Canonical Progress Mapping

float CSMapProgress(float childProgress, float base, float weight) {
    float clamped = fminf(1.0f, fmaxf(0.0f, childProgress));
    return base + clamped * weight;
}

// MARK: - ProgressMapper

@implementation CSProgressMapper

- (instancetype)initWithParent:(CSCapProgressFn)parent
                          base:(float)base
                        weight:(float)weight {
    self = [super init];
    if (self) {
        _parent = [parent copy];
        _base = base;
        _weight = weight;
    }
    return self;
}

- (void)report:(float)childProgress capUrn:(NSString *)capUrn message:(NSString *)message {
    float mapped = CSMapProgress(childProgress, self.base, self.weight);
    self.parent(mapped, capUrn, message);
}

- (CSCapProgressFn)asCapProgressFn {
    CSProgressMapper *mapper = self;
    return ^(float progress, NSString *capUrn, NSString *message) {
        [mapper report:progress capUrn:capUrn message:message];
    };
}

- (nullable CSProgressMapper *)subMapperWithBase:(float)subBase
                                          weight:(float)subWeight
                                           error:(NSError **)error {
    NSString *names[] = {@"sub_base", @"sub_weight"};
    float values[] = {subBase, subWeight};
    for (int i = 0; i < 2; i++) {
        if (isnan(values[i])) {
            if (error) {
                NSString *description = [NSString stringWithFormat:
                    @"a progress sub-range's %@ is NaN, which is not a number", names[i]];
                *error = [NSError errorWithDomain:CSProgressRangeErrorDomain
                                             code:CSProgressRangeErrorNotANumber
                                         userInfo:@{NSLocalizedDescriptionKey: description,
                                                    CSProgressRangeArgumentKey: names[i]}];
            }
            return nil;
        }
    }
    float base = fminf(1.0f, fmaxf(0.0f, subBase));
    float weight = fminf(fminf(1.0f, fmaxf(0.0f, subWeight)), 1.0f - base);
    return [[CSProgressMapper alloc] initWithParent:self.parent
                                               base:CSMapProgress(base, self.base, self.weight)
                                             weight:weight * self.weight];
}

@end

// MARK: - ProgressRangeError

NSErrorDomain const CSProgressRangeErrorDomain = @"CSProgressRangeErrorDomain";
NSString * const CSProgressRangeArgumentKey = @"CSProgressRangeArgument";
