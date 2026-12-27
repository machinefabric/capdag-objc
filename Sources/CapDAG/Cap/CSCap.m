//
//  CSCap.m
//  Formal cap implementation
//
//  NOTE: All type information is conveyed via mediaDef fields containing spec IDs.
//

#import "CSCap.h"
#import "CSDim.h"
#import "CSMediaDef.h"
#import "CSMediaUrn.h"

#pragma mark - Byte signatures

NSData *_Nullable CSByteSignatureBytes(id signature, NSString *_Nullable *_Nullable failure) {
    NSString *problem = nil;
    NSMutableData *bytes = nil;
    if (![signature isKindOfClass:[NSDictionary class]]) {
        problem = @"a signature is a table of hex, offset and an optional stride";
    } else {
        NSDictionary *fields = signature;
        for (NSString *key in fields) {
            if (![@[@"hex", @"offset", @"stride"] containsObject:key]) {
                problem = [NSString stringWithFormat:@"a signature has no field '%@'", key];
            }
        }
        id hex = fields[@"hex"];
        id offset = fields[@"offset"];
        id stride = fields[@"stride"];
        BOOL lowerHex = [hex isKindOfClass:[NSString class]] && [hex length] > 0 && [hex length] % 2 == 0 &&
            [hex rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"].invertedSet]
                .location == NSNotFound;
        BOOL wholeOffset = [offset isKindOfClass:[NSNumber class]] && [offset doubleValue] == floor([offset doubleValue]) &&
            [offset doubleValue] >= 0;
        BOOL goodStride = stride == nil || stride == [NSNull null] ||
            ([stride isKindOfClass:[NSNumber class]] && [stride doubleValue] == floor([stride doubleValue]) &&
             [stride doubleValue] >= 1);
        if (problem) {
        } else if (!lowerHex) {
            problem = [NSString stringWithFormat:@"signature.hex '%@' is no bytes: an even number of hex digits, lower case", hex];
        } else if (!wholeOffset) {
            problem = [NSString stringWithFormat:@"signature.offset '%@' is no offset: a whole number, 0 or more", offset];
        } else if (!goodStride) {
            problem = [NSString stringWithFormat:@"signature.stride '%@' is no stride: a positive whole number", stride];
        } else {
            bytes = [NSMutableData dataWithCapacity:[hex length] / 2];
            for (NSUInteger i = 0; i < [hex length]; i += 2) {
                unsigned int value = 0;
                [[NSScanner scannerWithString:[hex substringWithRange:NSMakeRange(i, 2)]] scanHexInt:&value];
                uint8_t byte = (uint8_t)value;
                [bytes appendBytes:&byte length:1];
            }
        }
    }
    if (problem && failure) *failure = problem;
    return problem ? nil : bytes;
}

BOOL CSByteSignatureHeldBy(NSDictionary *signature, NSData *expected, NSData *content) {
    NSUInteger offset = [signature[@"offset"] unsignedIntegerValue];
    id strideValue = signature[@"stride"];
    if (content.length < offset + expected.length) return NO;
    const uint8_t *bytes = content.bytes;
    if (strideValue == nil || strideValue == [NSNull null]) {
        return memcmp(bytes + offset, expected.bytes, expected.length) == 0;
    }
    NSUInteger stride = [strideValue unsignedIntegerValue];
    for (NSUInteger start = offset; start + expected.length <= content.length; start += stride) {
        if (memcmp(bytes + start, expected.bytes, expected.length) != 0) return NO;
    }
    return YES;
}

NSString *CSByteSignatureDescription(NSDictionary *signature) {
    id stride = signature[@"stride"];
    if (stride == nil || stride == [NSNull null]) {
        return [NSString stringWithFormat:@"signature '%@' at %@", signature[@"hex"], signature[@"offset"]];
    }
    return [NSString stringWithFormat:@"signature '%@' at %@ every %@", signature[@"hex"], signature[@"offset"], stride];
}

#pragma mark - CSMediaValidation Implementation

@interface CSMediaValidation ()
@property (nonatomic, readwrite, nullable) NSDictionary *signature;
@end

@implementation CSMediaValidation

+ (instancetype)validationWithMin:(nullable NSNumber *)min
                              max:(nullable NSNumber *)max
                        minLength:(nullable NSNumber *)minLength
                        maxLength:(nullable NSNumber *)maxLength
                          pattern:(nullable NSString *)pattern
                    allowedValues:(nullable NSArray<NSString *> *)allowedValues {
    CSMediaValidation *validation = [[CSMediaValidation alloc] init];
    validation->_min = min;
    validation->_max = max;
    validation->_minLength = minLength;
    validation->_maxLength = maxLength;
    validation->_pattern = [pattern copy];
    validation->_allowedValues = [allowedValues copy];
    return validation;
}

+ (nullable instancetype)validationWithDictionary:(NSDictionary *)dictionary error:(NSError **)error {
    NSNumber *min = dictionary[@"min"];
    NSNumber *max = dictionary[@"max"];
    NSNumber *minLength = dictionary[@"min_length"];
    NSNumber *maxLength = dictionary[@"max_length"];
    NSString *pattern = dictionary[@"pattern"];
    NSArray<NSString *> *allowedValues = dictionary[@"allowed_values"];

    CSMediaValidation *validation = [self validationWithMin:min
                                                        max:max
                                                  minLength:minLength
                                                  maxLength:maxLength
                                                    pattern:pattern
                                              allowedValues:allowedValues];
    id signature = dictionary[@"signature"];
    if (signature && signature != [NSNull null]) {
        NSString *failure = nil;
        if (!CSByteSignatureBytes(signature, &failure)) {
            if (error) {
                *error = [NSError errorWithDomain:@"CSMediaValidation"
                                             code:1
                                         userInfo:@{NSLocalizedDescriptionKey: failure}];
            }
            return nil;
        }
        validation.signature = [signature copy];
    }
    return validation;
}

- (id)copyWithZone:(NSZone *)zone {
    CSMediaValidation *copy = [CSMediaValidation validationWithMin:self.min
                                                               max:self.max
                                                         minLength:self.minLength
                                                         maxLength:self.maxLength
                                                           pattern:self.pattern
                                                     allowedValues:self.allowedValues];
    copy.signature = self.signature;
    return copy;
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:self.min forKey:@"min"];
    [coder encodeObject:self.max forKey:@"max"];
    [coder encodeObject:self.minLength forKey:@"minLength"];
    [coder encodeObject:self.maxLength forKey:@"maxLength"];
    [coder encodeObject:self.pattern forKey:@"pattern"];
    [coder encodeObject:self.allowedValues forKey:@"allowedValues"];
    [coder encodeObject:self.signature forKey:@"signature"];
}

- (nullable instancetype)initWithCoder:(NSCoder *)coder {
    self = [super init];
    if (self) {
        _min = [coder decodeObjectOfClass:[NSNumber class] forKey:@"min"];
        _max = [coder decodeObjectOfClass:[NSNumber class] forKey:@"max"];
        _minLength = [coder decodeObjectOfClass:[NSNumber class] forKey:@"minLength"];
        _maxLength = [coder decodeObjectOfClass:[NSNumber class] forKey:@"maxLength"];
        _pattern = [coder decodeObjectOfClass:[NSString class] forKey:@"pattern"];
        _allowedValues = [coder decodeObjectOfClass:[NSArray class] forKey:@"allowedValues"];
        _signature = [coder decodeObjectOfClasses:[NSSet setWithObjects:[NSDictionary class], [NSString class],
                                                   [NSNumber class], nil]
                                           forKey:@"signature"];
    }
    return self;
}

- (NSDictionary *)toDictionary {
    NSMutableDictionary *dict = [NSMutableDictionary dictionary];

    if (self.min) dict[@"min"] = self.min;
    if (self.max) dict[@"max"] = self.max;
    if (self.minLength) dict[@"min_length"] = self.minLength;
    if (self.maxLength) dict[@"max_length"] = self.maxLength;
    if (self.pattern) dict[@"pattern"] = self.pattern;
    if (self.allowedValues && self.allowedValues.count > 0) {
        dict[@"allowed_values"] = self.allowedValues;
    }
    if (self.signature) dict[@"signature"] = self.signature;

    return [dict copy];
}

+ (BOOL)supportsSecureCoding {
    return YES;
}

- (BOOL)isEqual:(id)object {
    if (self == object) return YES;
    if (![object isKindOfClass:[CSMediaValidation class]]) return NO;

    CSMediaValidation *other = (CSMediaValidation *)object;

    if ((self.min == nil) != (other.min == nil)) return NO;
    if (self.min && ![self.min isEqualToNumber:other.min]) return NO;

    if ((self.max == nil) != (other.max == nil)) return NO;
    if (self.max && ![self.max isEqualToNumber:other.max]) return NO;

    if ((self.minLength == nil) != (other.minLength == nil)) return NO;
    if (self.minLength && ![self.minLength isEqualToNumber:other.minLength]) return NO;

    if ((self.maxLength == nil) != (other.maxLength == nil)) return NO;
    if (self.maxLength && ![self.maxLength isEqualToNumber:other.maxLength]) return NO;

    if ((self.pattern == nil) != (other.pattern == nil)) return NO;
    if (self.pattern && ![self.pattern isEqualToString:other.pattern]) return NO;

    if ((self.allowedValues == nil) != (other.allowedValues == nil)) return NO;
    if (self.allowedValues && ![self.allowedValues isEqualToArray:other.allowedValues]) return NO;

    if ((self.signature == nil) != (other.signature == nil)) return NO;
    if (self.signature && ![self.signature isEqualToDictionary:other.signature]) return NO;

    return YES;
}

- (NSUInteger)hash {
    return [self.min hash] ^ [self.max hash] ^ [self.minLength hash] ^
           [self.maxLength hash] ^ [self.pattern hash] ^ [self.allowedValues hash];
}

@end

#pragma mark - CSArgSource Implementation

@implementation CSArgSource

+ (instancetype)stdinSourceWithMediaUrn:(NSString *)mediaUrn {
    CSArgSource *source = [[CSArgSource alloc] init];
    source->_type = CSArgSourceTypeStdin;
    source->_stdinMediaUrn = [mediaUrn copy];
    source->_position = -1;
    source->_cliFlag = nil;
    return source;
}

+ (instancetype)positionSource:(NSInteger)position {
    CSArgSource *source = [[CSArgSource alloc] init];
    source->_type = CSArgSourceTypePosition;
    source->_stdinMediaUrn = nil;
    source->_position = position;
    source->_cliFlag = nil;
    return source;
}

+ (instancetype)cliFlagSource:(NSString *)cliFlag {
    CSArgSource *source = [[CSArgSource alloc] init];
    source->_type = CSArgSourceTypeCliFlag;
    source->_stdinMediaUrn = nil;
    source->_position = -1;
    source->_cliFlag = [cliFlag copy];
    return source;
}

+ (nullable instancetype)sourceWithDictionary:(NSDictionary *)dictionary error:(NSError **)error {
    // Check for stdin source
    NSString *stdinValue = dictionary[@"stdin"];
    if (stdinValue) {
        return [self stdinSourceWithMediaUrn:stdinValue];
    }

    // Check for position source
    NSNumber *positionValue = dictionary[@"position"];
    if (positionValue) {
        return [self positionSource:[positionValue integerValue]];
    }

    // Check for cli_flag source
    NSString *cliFlagValue = dictionary[@"cli_flag"];
    if (cliFlagValue) {
        return [self cliFlagSource:cliFlagValue];
    }

    // No valid source type found
    if (error) {
        *error = [NSError errorWithDomain:@"CSArgSourceError"
                                     code:1001
                                 userInfo:@{NSLocalizedDescriptionKey: @"Source must have one of: stdin, position, or cli_flag"}];
    }
    return nil;
}

- (NSDictionary *)toDictionary {
    NSMutableDictionary *dict = [NSMutableDictionary dictionary];

    switch (self.type) {
        case CSArgSourceTypeStdin:
            if (self.stdinMediaUrn) {
                dict[@"stdin"] = self.stdinMediaUrn;
            }
            break;
        case CSArgSourceTypePosition:
            dict[@"position"] = @(self.position);
            break;
        case CSArgSourceTypeCliFlag:
            if (self.cliFlag) {
                dict[@"cli_flag"] = self.cliFlag;
            }
            break;
    }

    return [dict copy];
}

- (BOOL)isStdin {
    return self.type == CSArgSourceTypeStdin;
}

- (BOOL)isPosition {
    return self.type == CSArgSourceTypePosition;
}

- (BOOL)isCliFlag {
    return self.type == CSArgSourceTypeCliFlag;
}

- (id)copyWithZone:(NSZone *)zone {
    CSArgSource *copy = [[CSArgSource alloc] init];
    copy->_type = self.type;
    copy->_stdinMediaUrn = [self.stdinMediaUrn copy];
    copy->_position = self.position;
    copy->_cliFlag = [self.cliFlag copy];
    return copy;
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeInteger:self.type forKey:@"type"];
    [coder encodeObject:self.stdinMediaUrn forKey:@"stdinMediaUrn"];
    [coder encodeInteger:self.position forKey:@"position"];
    [coder encodeObject:self.cliFlag forKey:@"cliFlag"];
}

- (nullable instancetype)initWithCoder:(NSCoder *)coder {
    self = [super init];
    if (self) {
        _type = [coder decodeIntegerForKey:@"type"];
        _stdinMediaUrn = [coder decodeObjectOfClass:[NSString class] forKey:@"stdinMediaUrn"];
        _position = [coder decodeIntegerForKey:@"position"];
        _cliFlag = [coder decodeObjectOfClass:[NSString class] forKey:@"cliFlag"];
    }
    return self;
}

+ (BOOL)supportsSecureCoding {
    return YES;
}

- (BOOL)isEqual:(id)object {
    if (self == object) return YES;
    if (![object isKindOfClass:[CSArgSource class]]) return NO;

    CSArgSource *other = (CSArgSource *)object;

    if (self.type != other.type) return NO;

    switch (self.type) {
        case CSArgSourceTypeStdin:
            if ((self.stdinMediaUrn == nil) != (other.stdinMediaUrn == nil)) return NO;
            if (self.stdinMediaUrn && ![self.stdinMediaUrn isEqualToString:other.stdinMediaUrn]) return NO;
            break;
        case CSArgSourceTypePosition:
            if (self.position != other.position) return NO;
            break;
        case CSArgSourceTypeCliFlag:
            if ((self.cliFlag == nil) != (other.cliFlag == nil)) return NO;
            if (self.cliFlag && ![self.cliFlag isEqualToString:other.cliFlag]) return NO;
            break;
    }

    return YES;
}

- (NSUInteger)hash {
    NSUInteger hash = (NSUInteger)self.type;
    switch (self.type) {
        case CSArgSourceTypeStdin:
            hash ^= [self.stdinMediaUrn hash];
            break;
        case CSArgSourceTypePosition:
            hash ^= self.position;
            break;
        case CSArgSourceTypeCliFlag:
            hash ^= [self.cliFlag hash];
            break;
    }
    return hash;
}

@end

#pragma mark - CSCapArg Implementation

@implementation CSCapArg

+ (instancetype)argWithMediaUrn:(NSString *)mediaUrn
                           name:(NSString *)name
                       required:(BOOL)required
                        sources:(NSArray<CSArgSource *> *)sources {
    return [self argWithMediaUrn:mediaUrn
                            name:name
                        required:required
                         sources:sources
                  argDescription:nil
                    defaultValue:nil];
}

+ (instancetype)argWithMediaUrn:(NSString *)mediaUrn
                           name:(NSString *)name
                       required:(BOOL)required
                        sources:(NSArray<CSArgSource *> *)sources
                 argDescription:(nullable NSString *)argDescription
                   defaultValue:(nullable id)defaultValue {
    NSParameterAssert(name != nil);
    CSCapArg *arg = [[CSCapArg alloc] init];
    arg->_mediaUrn = [mediaUrn copy];
    arg->_name = [name copy];
    arg->_accepts = nil;
    arg->_required = required;
    arg->_isSequence = NO;
    arg->_streaming = NO;
    arg->_sources = [sources copy];
    arg->_argDescription = [argDescription copy];
    arg->_defaultValue = defaultValue;
    arg->_metadata = nil;
    return arg;
}

/// The definition's keys — what every capdag mirror's CapArg / CapOutput
/// carries. A key a dictionary carries that is not here is a fabric NEWER than
/// this capdag — a contract this build cannot honour. Dropping it would let a
/// cartridge advertise a contract the fabric never made (this is how a
/// `streaming` argument once went out as bounded); it is refused, named.
/// (matches Rust `deny_unknown_fields`)
static BOOL CSRefuseUnknownKeys(NSDictionary *dictionary, NSSet<NSString *> *known, NSString *what,
                                NSString *domain, NSError **error) {
    NSMutableArray<NSString *> *unknown = [NSMutableArray array];
    for (NSString *key in dictionary) {
        if (![known containsObject:key]) [unknown addObject:key];
    }
    if (unknown.count == 0) return YES;
    [unknown sortUsingSelector:@selector(compare:)];
    if (error) {
        NSString *message = [NSString stringWithFormat:
            @"%@ carries field(s) this capdag does not know: %@ — the definition comes from a fabric newer than this capdag; the contract is %@",
            what, [unknown componentsJoinedByString:@", "],
            [[known.allObjects sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@", "]];
        *error = [NSError errorWithDomain:domain code:1099 userInfo:@{NSLocalizedDescriptionKey: message}];
    }
    return NO;
}

/// The `name` a definition's dictionary carries: a string, present. Whether
/// it is a well-formed name is a definition rule (RULE17, RULE19); that one
/// is there at all is the shape of a definition.
static NSString *_Nullable CSRequireDefinitionName(NSDictionary *dictionary, NSString *what, NSString *domain, NSError **error) {
    id name = dictionary[@"name"];
    if (![name isKindOfClass:[NSString class]]) {
        if (error) {
            NSString *message = [NSString stringWithFormat:@"%@ '%@' has no name: every %@ is named", what,
                                 dictionary[@"media_urn"] ?: @"?", what];
            *error = [NSError errorWithDomain:domain code:1004 userInfo:@{NSLocalizedDescriptionKey: message}];
        }
        return nil;
    }
    return name;
}

+ (nullable instancetype)argWithDictionary:(NSDictionary *)dictionary error:(NSError **)error {
    static NSSet<NSString *> *known;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        known = [NSSet setWithArray:@[@"media_urn", @"name", @"accepts", @"required", @"sources", @"arg_description",
                                      @"default_value", @"metadata", @"is_sequence", @"streaming"]];
    });
    if (!CSRefuseUnknownKeys(dictionary, known, @"cap argument", @"CSCapArgError", error)) return nil;
    // Required: media_urn
    NSString *mediaUrn = dictionary[@"media_urn"];
    if (!mediaUrn) {
        if (error) {
            *error = [NSError errorWithDomain:@"CSCapArgError"
                                         code:1001
                                     userInfo:@{NSLocalizedDescriptionKey: @"Missing required field: media_urn"}];
        }
        return nil;
    }
    NSString *name = CSRequireDefinitionName(dictionary, @"cap argument", @"CSCapArgError", error);
    if (!name) return nil;
    id accepts = dictionary[@"accepts"];
    if (accepts != nil && ![accepts isKindOfClass:[NSString class]]) {
        if (error) {
            *error = [NSError errorWithDomain:@"CSCapArgError" code:1005
                                     userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"cap argument '%@': 'accepts' is a media URN", name]}];
        }
        return nil;
    }

    // Required: required (boolean)
    NSNumber *requiredValue = dictionary[@"required"];
    if (requiredValue == nil) {
        if (error) {
            *error = [NSError errorWithDomain:@"CSCapArgError"
                                         code:1002
                                     userInfo:@{NSLocalizedDescriptionKey: @"Missing required field: required"}];
        }
        return nil;
    }
    BOOL required = [requiredValue boolValue];

    // Required: sources (array)
    NSArray *sourcesArray = dictionary[@"sources"];
    if (!sourcesArray || ![sourcesArray isKindOfClass:[NSArray class]]) {
        if (error) {
            *error = [NSError errorWithDomain:@"CSCapArgError"
                                         code:1003
                                     userInfo:@{NSLocalizedDescriptionKey: @"Missing required field: sources"}];
        }
        return nil;
    }

    NSMutableArray<CSArgSource *> *sources = [NSMutableArray array];
    for (NSDictionary *sourceDict in sourcesArray) {
        CSArgSource *source = [CSArgSource sourceWithDictionary:sourceDict error:error];
        if (!source) {
            return nil;
        }
        [sources addObject:source];
    }

    // Optional fields
    NSString *argDescription = dictionary[@"arg_description"];
    id defaultValue = dictionary[@"default_value"];
    id metadata = dictionary[@"metadata"];

    // Optional: is_sequence (defaults to NO)
    NSNumber *isSequenceValue = dictionary[@"is_sequence"];
    BOOL isSequence = isSequenceValue ? [isSequenceValue boolValue] : NO;
    // Optional: streaming (defaults to NO) — consumed without a length promise
    NSNumber *streamingValue = dictionary[@"streaming"];
    BOOL streaming = streamingValue ? [streamingValue boolValue] : NO;

    CSCapArg *arg = [[CSCapArg alloc] init];
    arg->_mediaUrn = [mediaUrn copy];
    arg->_name = [name copy];
    arg->_accepts = [accepts copy];
    arg->_required = required;
    arg->_isSequence = isSequence;
    arg->_streaming = streaming;
    arg->_sources = [sources copy];
    arg->_argDescription = [argDescription copy];
    arg->_defaultValue = defaultValue;
    arg->_metadata = [metadata copy];

    return arg;
}

- (NSDictionary *)toDictionary {
    NSMutableDictionary *dict = [NSMutableDictionary dictionary];

    dict[@"media_urn"] = self.mediaUrn;
    dict[@"name"] = self.name;
    if (self.accepts) dict[@"accepts"] = self.accepts;
    dict[@"required"] = @(self.required);
    // Emitted even when NO, as the reference does. Both are plain `bool` there
    // with `#[serde(default)]`, so they always serialize; omitting them here
    // made this mirror's manifest bytes differ from Rust's and Python's for
    // the identical cap, and the stub suite compares them across languages.
    dict[@"is_sequence"] = @(self.isSequence);
    dict[@"streaming"] = @(self.streaming);

    NSMutableArray *sourceDicts = [NSMutableArray array];
    for (CSArgSource *source in self.sources) {
        [sourceDicts addObject:[source toDictionary]];
    }
    dict[@"sources"] = sourceDicts;

    if (self.argDescription) dict[@"arg_description"] = self.argDescription;
    if (self.defaultValue) dict[@"default_value"] = self.defaultValue;
    if (self.metadata) dict[@"metadata"] = self.metadata;

    return [dict copy];
}

- (instancetype)argAccepting:(nullable NSString *)accepts {
    CSCapArg *copy = [self copy];
    copy->_accepts = [accepts copy];
    return copy;
}

- (instancetype)argAsSequence:(BOOL)isSequence {
    CSCapArg *copy = [self copy];
    copy->_isSequence = isSequence;
    return copy;
}

- (NSString *)acceptedUrn {
    NSString *stdinUrn = [self getStdinMediaUrn];
    if (stdinUrn) return stdinUrn;
    if (self.accepts) return self.accepts;
    return self.mediaUrn;
}

- (BOOL)hasStdinSource {
    for (CSArgSource *source in self.sources) {
        if ([source isStdin]) {
            return YES;
        }
    }
    return NO;
}

- (nullable NSString *)getStdinMediaUrn {
    for (CSArgSource *source in self.sources) {
        if ([source isStdin]) {
            return source.stdinMediaUrn;
        }
    }
    return nil;
}

- (NSString *)streamUrn {
    for (CSArgSource *source in self.sources) {
        if ([source isStdin]) {
            return source.stdinMediaUrn;
        }
    }
    return self.mediaUrn;
}

- (BOOL)isMainInputForInSpec:(CSMediaUrn *)inSpec {
    if (inSpec == nil) {
        return NO;
    }
    for (CSArgSource *source in self.sources) {
        if (![source isStdin]) {
            continue;
        }
        NSError *error = nil;
        CSMediaUrn *stdinUrn = [CSMediaUrn fromString:source.stdinMediaUrn error:&error];
        if (stdinUrn == nil) {
            // Mirrors the Rust reference's unwrap_or(false): a malformed
            // stdin URN never matches; keep scanning the other sources.
            continue;
        }
        if ([stdinUrn isEquivalentTo:inSpec]) {
            return YES;
        }
    }
    return NO;
}

- (BOOL)hasPositionSource {
    for (CSArgSource *source in self.sources) {
        if ([source isPosition]) {
            return YES;
        }
    }
    return NO;
}

- (nullable NSNumber *)getPosition {
    for (CSArgSource *source in self.sources) {
        if ([source isPosition]) {
            return @(source.position);
        }
    }
    return nil;
}

- (BOOL)hasCliFlagSource {
    for (CSArgSource *source in self.sources) {
        if ([source isCliFlag]) {
            return YES;
        }
    }
    return NO;
}

- (nullable NSString *)getCliFlag {
    for (CSArgSource *source in self.sources) {
        if ([source isCliFlag]) {
            return source.cliFlag;
        }
    }
    return nil;
}

- (nullable id)getMetadata {
    return self.metadata;
}

- (void)setMetadata:(nullable id)metadata {
    _metadata = [metadata copy];
}

- (void)clearMetadata {
    _metadata = nil;
}

- (id)copyWithZone:(NSZone *)zone {
    CSCapArg *copy = [[CSCapArg alloc] init];
    copy->_mediaUrn = [self.mediaUrn copy];
    copy->_name = [self.name copy];
    copy->_accepts = [self.accepts copy];
    copy->_required = self.required;
    copy->_isSequence = self.isSequence;
    copy->_streaming = self.streaming;
    copy->_sources = [[NSArray alloc] initWithArray:self.sources copyItems:YES];
    copy->_argDescription = [self.argDescription copy];
    copy->_defaultValue = self.defaultValue;
    copy->_metadata = [self.metadata copy];
    return copy;
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:self.mediaUrn forKey:@"mediaUrn"];
    [coder encodeObject:self.name forKey:@"name"];
    [coder encodeObject:self.accepts forKey:@"accepts"];
    [coder encodeBool:self.required forKey:@"required"];
    [coder encodeBool:self.isSequence forKey:@"isSequence"];
    [coder encodeBool:self.streaming forKey:@"streaming"];
    [coder encodeObject:self.sources forKey:@"sources"];
    [coder encodeObject:self.argDescription forKey:@"argDescription"];
    [coder encodeObject:self.defaultValue forKey:@"defaultValue"];
    [coder encodeObject:self.metadata forKey:@"metadata"];
}

- (nullable instancetype)initWithCoder:(NSCoder *)coder {
    NSString *mediaUrn = [coder decodeObjectOfClass:[NSString class] forKey:@"mediaUrn"];
    NSString *name = [coder decodeObjectOfClass:[NSString class] forKey:@"name"];

    // FAIL HARD on missing required fields
    if (!mediaUrn || !name) {
        return nil;
    }

    self = [super init];
    if (self) {
        _mediaUrn = mediaUrn;
        _name = name;
        _accepts = [coder decodeObjectOfClass:[NSString class] forKey:@"accepts"];
        _required = [coder decodeBoolForKey:@"required"];
        _isSequence = [coder decodeBoolForKey:@"isSequence"];
        _streaming = [coder decodeBoolForKey:@"streaming"];
        _sources = [coder decodeObjectOfClasses:[NSSet setWithObjects:[NSArray class], [CSArgSource class], nil] forKey:@"sources"];
        _argDescription = [coder decodeObjectOfClass:[NSString class] forKey:@"argDescription"];
        _defaultValue = [coder decodeObjectForKey:@"defaultValue"];
        _metadata = [coder decodeObjectForKey:@"metadata"];
    }
    return self;
}

+ (BOOL)supportsSecureCoding {
    return YES;
}

- (BOOL)isEqual:(id)object {
    if (self == object) return YES;
    if (![object isKindOfClass:[CSCapArg class]]) return NO;

    CSCapArg *other = (CSCapArg *)object;

    if (![self.mediaUrn isEqualToString:other.mediaUrn]) return NO;
    if (![self.name isEqualToString:other.name]) return NO;
    if ((self.accepts == nil) != (other.accepts == nil)) return NO;
    if (self.accepts && ![self.accepts isEqualToString:other.accepts]) return NO;
    if (self.required != other.required) return NO;
    if (self.isSequence != other.isSequence || self.streaming != other.streaming) return NO;
    if (![self.sources isEqualToArray:other.sources]) return NO;

    if ((self.argDescription == nil) != (other.argDescription == nil)) return NO;
    if (self.argDescription && ![self.argDescription isEqualToString:other.argDescription]) return NO;

    if ((self.defaultValue == nil) != (other.defaultValue == nil)) return NO;
    if (self.defaultValue && ![self.defaultValue isEqual:other.defaultValue]) return NO;

    if ((self.metadata == nil) != (other.metadata == nil)) return NO;
    if (self.metadata && ![self.metadata isEqual:other.metadata]) return NO;

    return YES;
}

- (NSUInteger)hash {
    return [self.mediaUrn hash] ^ [self.name hash] ^ (self.required ? 1 : 0) ^ [self.sources hash] ^
           [self.argDescription hash] ^ [self.defaultValue hash] ^ [self.metadata hash];
}

@end

#pragma mark - CSCapOutput Implementation

NSString * const CSOutputCarriesInput = @"input";

@implementation CSCapOutput

+ (instancetype)outputWithMediaUrn:(NSString *)mediaUrn
                              name:(NSString *)name
                 outputDescription:(NSString *)outputDescription {
    NSParameterAssert(name != nil);
    CSCapOutput *output = [[CSCapOutput alloc] init];
    output->_mediaUrn = [mediaUrn copy];
    output->_name = [name copy];
    output->_outputDescription = [outputDescription copy];
    output->_optional = NO;
    output->_carries = nil;
    output->_isSequence = NO;
    output->_streaming = NO;
    output->_metadata = nil;
    return output;
}

+ (instancetype)outputWithDictionary:(NSDictionary *)dictionary error:(NSError **)error {
    static NSSet<NSString *> *known;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        known = [NSSet setWithArray:@[@"media_urn", @"name", @"output_description", @"optional", @"carries",
                                      @"metadata", @"is_sequence", @"streaming"]];
    });
    if (!CSRefuseUnknownKeys(dictionary, known, @"cap output", @"CSCapOutputError", error)) return nil;
    NSString *mediaUrn = dictionary[@"media_urn"];
    NSString *outputDescription = dictionary[@"output_description"];
    NSNumber *optionalValue = dictionary[@"optional"];
    id carries = dictionary[@"carries"];
    NSNumber *isSequenceValue = dictionary[@"is_sequence"];
    NSNumber *streamingValue = dictionary[@"streaming"];
    id metadata = dictionary[@"metadata"];

    // FAIL HARD on missing required fields
    if (!mediaUrn) {
        if (error) {
            *error = [NSError errorWithDomain:@"CSCapOutputError"
                                         code:1001
                                     userInfo:@{NSLocalizedDescriptionKey: @"Missing required field 'media_urn' for output"}];
        }
        return nil;
    }
    NSString *name = CSRequireDefinitionName(dictionary, @"cap output", @"CSCapOutputError", error);
    if (!name) return nil;

    if (!outputDescription) {
        if (error) {
            *error = [NSError errorWithDomain:@"CSCapOutputError"
                                         code:1002
                                     userInfo:@{NSLocalizedDescriptionKey: @"Missing required field 'output_description' for output"}];
        }
        return nil;
    }
    if (carries != nil && ![carries isEqual:CSOutputCarriesInput]) {
        if (error) {
            *error = [NSError errorWithDomain:@"CSCapOutputError"
                                         code:1003
                                     userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:
                                         @"cap output '%@' carries %@: an output carries its own type, or '%@'", name, carries, CSOutputCarriesInput]}];
        }
        return nil;
    }

    CSCapOutput *output = [[CSCapOutput alloc] init];
    output->_mediaUrn = [mediaUrn copy];
    output->_name = [name copy];
    output->_outputDescription = [outputDescription copy];
    output->_optional = optionalValue ? [optionalValue boolValue] : NO;
    output->_carries = [carries copy];
    output->_isSequence = isSequenceValue ? [isSequenceValue boolValue] : NO;
    output->_streaming = streamingValue ? [streamingValue boolValue] : NO;
    output->_metadata = [metadata copy];

    return output;
}

- (instancetype)outputAsOptional:(BOOL)optional {
    CSCapOutput *copy = [self copy];
    copy->_optional = optional;
    return copy;
}

- (instancetype)outputCarryingInput {
    CSCapOutput *copy = [self copy];
    copy->_carries = CSOutputCarriesInput;
    return copy;
}

- (instancetype)outputAsSequence:(BOOL)isSequence {
    CSCapOutput *copy = [self copy];
    copy->_isSequence = isSequence;
    return copy;
}

- (id)copyWithZone:(NSZone *)zone {
    CSCapOutput *copy = [[CSCapOutput alloc] init];
    copy->_mediaUrn = [self.mediaUrn copy];
    copy->_name = [self.name copy];
    copy->_outputDescription = [self.outputDescription copy];
    copy->_optional = self.optional;
    copy->_carries = [self.carries copy];
    copy->_isSequence = self.isSequence;
    copy->_streaming = self.streaming;
    copy->_metadata = [self.metadata copy];
    return copy;
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:self.mediaUrn forKey:@"mediaUrn"];
    [coder encodeObject:self.name forKey:@"name"];
    [coder encodeObject:self.outputDescription forKey:@"outputDescription"];
    [coder encodeBool:self.optional forKey:@"optional"];
    [coder encodeObject:self.carries forKey:@"carries"];
    [coder encodeBool:self.isSequence forKey:@"isSequence"];
    [coder encodeBool:self.streaming forKey:@"streaming"];
    [coder encodeObject:self.metadata forKey:@"metadata"];
}

- (nullable instancetype)initWithCoder:(NSCoder *)coder {
    NSString *mediaUrn = [coder decodeObjectOfClass:[NSString class] forKey:@"mediaUrn"];
    NSString *name = [coder decodeObjectOfClass:[NSString class] forKey:@"name"];
    NSString *outputDescription = [coder decodeObjectOfClass:[NSString class] forKey:@"outputDescription"];

    // FAIL HARD on missing required fields
    if (!mediaUrn || !name || !outputDescription) {
        return nil;
    }

    self = [super init];
    if (self) {
        _mediaUrn = mediaUrn;
        _name = name;
        _outputDescription = outputDescription;
        _optional = [coder decodeBoolForKey:@"optional"];
        _carries = [coder decodeObjectOfClass:[NSString class] forKey:@"carries"];
        _isSequence = [coder decodeBoolForKey:@"isSequence"];
        _streaming = [coder decodeBoolForKey:@"streaming"];
        _metadata = [coder decodeObjectForKey:@"metadata"];
    }
    return self;
}

- (NSDictionary *)toDictionary {
    NSMutableDictionary *dict = [NSMutableDictionary dictionary];

    dict[@"media_urn"] = self.mediaUrn;
    dict[@"name"] = self.name;
    dict[@"output_description"] = self.outputDescription;
    // Emitted even when NO, as the reference serializes them unconditionally,
    // and the stub suite compares one cap's manifest across every mirror byte
    // for byte.
    dict[@"optional"] = @(self.optional);
    if (self.carries) dict[@"carries"] = self.carries;
    dict[@"is_sequence"] = @(self.isSequence);
    dict[@"streaming"] = @(self.streaming);

    if (self.metadata) dict[@"metadata"] = self.metadata;

    return [dict copy];
}

- (nullable id)getMetadata {
    return self.metadata;
}

- (void)setMetadata:(nullable id)metadata {
    _metadata = [metadata copy];
}

- (void)clearMetadata {
    _metadata = nil;
}

+ (BOOL)supportsSecureCoding {
    return YES;
}

- (BOOL)isEqual:(id)object {
    if (self == object) return YES;
    if (![object isKindOfClass:[CSCapOutput class]]) return NO;

    CSCapOutput *other = (CSCapOutput *)object;

    if (![self.mediaUrn isEqualToString:other.mediaUrn]) return NO;
    if (![self.name isEqualToString:other.name]) return NO;
    if (![self.outputDescription isEqualToString:other.outputDescription]) return NO;
    if (self.optional != other.optional || self.isSequence != other.isSequence || self.streaming != other.streaming) return NO;
    if ((self.carries == nil) != (other.carries == nil)) return NO;
    if (self.carries && ![self.carries isEqualToString:other.carries]) return NO;

    if ((self.metadata == nil) != (other.metadata == nil)) return NO;
    if (self.metadata && ![self.metadata isEqual:other.metadata]) return NO;

    return YES;
}

- (NSUInteger)hash {
    return [self.mediaUrn hash] ^ [self.name hash] ^ [self.outputDescription hash] ^ [self.metadata hash];
}

@end

#pragma mark - CSRegisteredBy Implementation

@implementation CSRegisteredBy

+ (instancetype)registeredByWithUsername:(NSString *)username
                            registeredAt:(NSString *)registeredAt {
    CSRegisteredBy *registeredBy = [[CSRegisteredBy alloc] init];
    registeredBy->_username = [username copy];
    registeredBy->_registeredAt = [registeredAt copy];
    return registeredBy;
}

+ (nullable instancetype)registeredByWithDictionary:(NSDictionary *)dictionary
                                              error:(NSError * _Nullable * _Nullable)error {
    NSString *username = dictionary[@"username"];
    NSString *registeredAt = dictionary[@"registered_at"];

    if (!username || ![username isKindOfClass:[NSString class]]) {
        if (error) {
            *error = [NSError errorWithDomain:@"CSRegisteredByError"
                                         code:1001
                                     userInfo:@{NSLocalizedDescriptionKey: @"username is required and must be a string"}];
        }
        return nil;
    }

    if (!registeredAt || ![registeredAt isKindOfClass:[NSString class]]) {
        if (error) {
            *error = [NSError errorWithDomain:@"CSRegisteredByError"
                                         code:1002
                                     userInfo:@{NSLocalizedDescriptionKey: @"registered_at is required and must be a string"}];
        }
        return nil;
    }

    return [self registeredByWithUsername:username registeredAt:registeredAt];
}

- (NSDictionary *)toDictionary {
    return @{
        @"username": self.username,
        @"registered_at": self.registeredAt
    };
}

- (id)copyWithZone:(NSZone *)zone {
    return [CSRegisteredBy registeredByWithUsername:self.username registeredAt:self.registeredAt];
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:self.username forKey:@"username"];
    [coder encodeObject:self.registeredAt forKey:@"registeredAt"];
}

- (nullable instancetype)initWithCoder:(NSCoder *)coder {
    self = [super init];
    if (self) {
        _username = [coder decodeObjectOfClass:[NSString class] forKey:@"username"];
        _registeredAt = [coder decodeObjectOfClass:[NSString class] forKey:@"registeredAt"];
    }
    return self;
}

+ (BOOL)supportsSecureCoding {
    return YES;
}

- (BOOL)isEqual:(id)object {
    if (self == object) return YES;
    if (![object isKindOfClass:[CSRegisteredBy class]]) return NO;

    CSRegisteredBy *other = (CSRegisteredBy *)object;
    return [self.username isEqualToString:other.username] &&
           [self.registeredAt isEqualToString:other.registeredAt];
}

- (NSUInteger)hash {
    return [self.username hash] ^ [self.registeredAt hash];
}

@end

#pragma mark - CSCap Implementation

@implementation CSCap

- (BOOL)takesInstruction {
    return [self.metadata[@"main_input"] isEqualToString:@"instruction"];
}

+ (instancetype)capWithDictionary:(NSDictionary *)dictionary error:(NSError **)error {
    // Required fields
    id urnField = dictionary[@"urn"];
    NSArray<NSString *> *aliases = dictionary[@"aliases"];
    NSString *title = dictionary[@"title"];

    // FAIL HARD on missing required fields
    if (!urnField) {
        if (error) {
            *error = [NSError errorWithDomain:@"CSCapError"
                                         code:1001
                                     userInfo:@{NSLocalizedDescriptionKey: @"Missing required field: urn"}];
        }
        return nil;
    }

    // A cap must declare at least one alias — it is how the cap is selected in
    // both CLIs. Absent or empty is a hard error, never silently defaulted.
    if (![aliases isKindOfClass:[NSArray class]] || aliases.count == 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"CSCapError"
                                         code:1002
                                     userInfo:@{NSLocalizedDescriptionKey: @"cap must declare at least one alias (the 'aliases' field is required and non-empty)"}];
        }
        return nil;
    }

    // RULE13: each alias is a name as written, never lowered: non-empty, holding
    // only a-z, 0-9, '.', '_' and '-'.
    NSCharacterSet *aliasCharacters =
        [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz0123456789._-"];
    for (id alias in aliases) {
        BOOL valid = [alias isKindOfClass:[NSString class]] && [(NSString *)alias length] > 0
            && [(NSString *)alias rangeOfCharacterFromSet:aliasCharacters.invertedSet].location == NSNotFound;
        if (!valid) {
            if (error) {
                NSString *message = [NSString stringWithFormat:
                    @"RULE13: Capability '%@' has alias '%@', which is not lowercase [a-z0-9._-]+",
                    urnField, alias];
                *error = [NSError errorWithDomain:@"CSCapError"
                                             code:1002
                                         userInfo:@{NSLocalizedDescriptionKey: message}];
            }
            return nil;
        }
    }

    BOOL isAbstract = [dictionary[@"abstract"] boolValue];

    if (!title) {
        if (error) {
            *error = [NSError errorWithDomain:@"CSCapError"
                                         code:1003
                                     userInfo:@{NSLocalizedDescriptionKey: @"Missing required field: title"}];
        }
        return nil;
    }

    // Parse cap URN - must be string in canonical format
    if (![urnField isKindOfClass:[NSString class]]) {
        if (error) {
            *error = [NSError errorWithDomain:@"CSCapError"
                                         code:1004
                                     userInfo:@{NSLocalizedDescriptionKey: @"URN must be a string in canonical format (e.g., 'cap:in=\"media:...\";op=...;out=\"media:...\"')"}];
        }
        return nil;
    }

    NSError *keyError;
    CSCapUrn *capUrn = [CSCapUrn fromString:(NSString *)urnField error:&keyError];
    if (!capUrn) {
        if (error) *error = keyError;
        return nil;
    }

    uint32_t version = 0;
    NSNumber *versionNum = dictionary[@"version"];
    if (versionNum && [versionNum isKindOfClass:[NSNumber class]]) {
        version = [versionNum unsignedIntValue];
    }

    // Optional fields
    NSString *capDescription = dictionary[@"cap_description"];
    // Long-form markdown documentation. Snake_case in JSON to match the
    // capfab schema; we accept it only as a non-empty NSString and
    // discard empty strings so the absent/empty cases collapse to nil.
    NSString *documentation = nil;
    id documentationField = dictionary[@"documentation"];
    if ([documentationField isKindOfClass:[NSString class]] && [(NSString *)documentationField length] > 0) {
        documentation = (NSString *)documentationField;
    }
    // The dims the cap was built from. Each entry refuses a key this capdag
    // does not know, and a dim is named at most once: a definition cannot
    // have been built with two values of one dim.
    NSArray<CSDimRef *> *dims = [CSDimRef refsFromField:dictionary[@"dims"]
                                                  owner:[NSString stringWithFormat:@"cap '%@'", [capUrn toString]]
                                                  error:error];
    if (!dims) return nil;
    NSDictionary *metadata = dictionary[@"metadata"] ?: @{};
    NSDictionary *metadataJSON = dictionary[@"metadata_json"];

    // Parse args (new unified array format)
    NSMutableArray<CSCapArg *> *args = [NSMutableArray array];
    NSArray *argsArray = dictionary[@"args"];
    if (argsArray && [argsArray isKindOfClass:[NSArray class]]) {
        for (NSDictionary *argDict in argsArray) {
            CSCapArg *arg = [CSCapArg argWithDictionary:argDict error:error];
            if (!arg) {
                return nil;
            }
            [args addObject:arg];
        }
    }

    // Parse outputs: a list; absent is a cap that declares none.
    NSMutableArray<CSCapOutput *> *outputs = [NSMutableArray array];
    id outputsField = dictionary[@"outputs"];
    if (outputsField != nil) {
        if (![outputsField isKindOfClass:[NSArray class]]) {
            if (error) {
                *error = [NSError errorWithDomain:@"CSCapError"
                                             code:1005
                                         userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"cap '%@': 'outputs' is a list of outputs", urnField]}];
            }
            return nil;
        }
        for (id outputDict in (NSArray *)outputsField) {
            if (![outputDict isKindOfClass:[NSDictionary class]]) {
                if (error) {
                    *error = [NSError errorWithDomain:@"CSCapError"
                                                 code:1006
                                             userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"cap '%@': an output is an object", urnField]}];
                }
                return nil;
            }
            CSCapOutput *output = [CSCapOutput outputWithDictionary:outputDict error:error];
            if (!output) return nil;
            [outputs addObject:output];
        }
    }

    // Parse registered_by
    CSRegisteredBy *registeredBy = nil;
    NSDictionary *registeredByDict = dictionary[@"registered_by"];
    if (registeredByDict) {
        registeredBy = [CSRegisteredBy registeredByWithDictionary:registeredByDict error:error];
        if (!registeredBy && error && *error) {
            return nil;
        }
    }

    // Parse supported_model_types (optional; omitted when empty)
    NSArray<NSString *> *supportedModelTypes = @[];
    NSArray *supportedModelTypesRaw = dictionary[@"supported_model_types"];
    if (supportedModelTypesRaw && [supportedModelTypesRaw isKindOfClass:[NSArray class]]) {
        supportedModelTypes = (NSArray<NSString *> *)supportedModelTypesRaw;
    }

    CSCap *cap = [self capWithUrn:capUrn
                            title:title
                          aliases:aliases
                      description:capDescription
                    documentation:documentation
                         metadata:metadata
                             args:args
                          outputs:outputs
                     metadataJSON:metadataJSON];
    cap->_isAbstract = isAbstract;
    cap->_registeredBy = registeredBy;
    cap->_supportedModelTypes = [supportedModelTypes copy];
    cap->_version = version;
    cap->_dims = dims;
    return cap;
}

- (NSDictionary *)toDictionary {
    NSMutableDictionary *dict = [NSMutableDictionary dictionary];

    dict[@"urn"] = [self.capUrn toString];
    if (self.version != 0) {
        dict[@"version"] = @(self.version);
    }
    dict[@"title"] = self.title;
    dict[@"aliases"] = self.aliases;
    // Omit `abstract` when NO (absent ⇒ false in the wire form).
    if (self.isAbstract) {
        dict[@"abstract"] = @YES;
    }

    if (self.capDescription) {
        dict[@"cap_description"] = self.capDescription;
    }

    // Long-form markdown documentation. Omitted entirely when nil to
    // match the Rust serializer (which uses skip_serializing_if).
    if (self.documentation) {
        dict[@"documentation"] = self.documentation;
    }

    // Emit `dims` only when the cap was built from some; absent ⇒ none,
    // exactly as the registry publishes it.
    if (self.dims.count > 0) {
        dict[@"dims"] = [CSDimRef dictionariesFromRefs:self.dims];
    }

    dict[@"metadata"] = self.metadata ?: @{};

    if (self.args && self.args.count > 0) {
        NSMutableArray *argsDicts = [NSMutableArray array];
        for (CSCapArg *arg in self.args) {
            [argsDicts addObject:[arg toDictionary]];
        }
        dict[@"args"] = argsDicts;
    }

    NSMutableArray *outputDicts = [NSMutableArray array];
    for (CSCapOutput *output in self.outputs) {
        [outputDicts addObject:[output toDictionary]];
    }
    dict[@"outputs"] = outputDicts;

    if (self.metadataJSON) {
        dict[@"metadata_json"] = self.metadataJSON;
    }

    if (self.registeredBy) {
        dict[@"registered_by"] = [self.registeredBy toDictionary];
    }

    if (self.supportedModelTypes && self.supportedModelTypes.count > 0) {
        dict[@"supported_model_types"] = self.supportedModelTypes;
    }

    return [dict copy];
}

- (BOOL)acceptsRequest:(NSString *)request {
    NSError *error;
    CSCapUrn *requestId = [CSCapUrn fromString:request error:&error];
    if (!requestId) return NO;
    // This cap, as a candidate, serves the request.
    return [self.capUrn isDispatchable:requestId];
}

- (BOOL)conformsToRequest:(CSCapUrn *)request {
    return [self.capUrn conformsTo:request];
}

- (BOOL)isMoreSpecificThan:(CSCap *)other {
    if (!other) return YES;
    return [self.capUrn isMoreSpecificThan:other.capUrn];
}

- (nullable NSString *)metadataForKey:(NSString *)key {
    return self.metadata[key];
}

- (BOOL)hasMetadataForKey:(NSString *)key {
    return self.metadata[key] != nil;
}

- (NSString *)urnString {
    return [self.capUrn toString];
}

- (NSString *)description {
    NSMutableString *desc = [NSMutableString stringWithFormat:@"CSCap(urn: %@, title: %@, aliases: %@",
                            [self.capUrn toString], self.title, self.aliases];

    if (self.capDescription) {
        [desc appendFormat:@", description: %@", self.capDescription];
    }

    if (self.documentation) {
        [desc appendFormat:@", documentation: %lu chars", (unsigned long)self.documentation.length];
    }

    if (self.metadata.count > 0) {
        [desc appendFormat:@", metadata: %@", self.metadata];
    }

    if (self.args.count > 0) {
        [desc appendFormat:@", args: %lu", (unsigned long)self.args.count];
    }

    [desc appendString:@")"];
    return desc;
}

- (BOOL)isEqual:(id)object {
    if (self == object) return YES;
    if (![object isKindOfClass:[CSCap class]]) return NO;

    CSCap *other = (CSCap *)object;

    // Required fields
    if (![self.capUrn isEqual:other.capUrn]) return NO;
    if (![self.title isEqualToString:other.title]) return NO;
    if (![[self.aliases sortedArrayUsingSelector:@selector(compare:)] isEqualToArray:[other.aliases sortedArrayUsingSelector:@selector(compare:)]]) return NO;
    if (self.isAbstract != other.isAbstract) return NO;

    // Optional string field
    if ((self.capDescription == nil) != (other.capDescription == nil)) return NO;
    if (self.capDescription && ![self.capDescription isEqualToString:other.capDescription]) return NO;

    // Long-form markdown documentation
    if ((self.documentation == nil) != (other.documentation == nil)) return NO;
    if (self.documentation && ![self.documentation isEqualToString:other.documentation]) return NO;

    // Dims, in order
    if (![self.dims isEqualToArray:other.dims]) return NO;

    // Metadata dictionary
    if (![self.metadata isEqualToDictionary:other.metadata]) return NO;

    // Args
    if ((self.args == nil) != (other.args == nil)) return NO;
    if (self.args && ![self.args isEqualToArray:other.args]) return NO;

    // Outputs
    if (![self.outputs isEqualToArray:other.outputs]) return NO;

    // MetadataJSON
    if ((self.metadataJSON == nil) != (other.metadataJSON == nil)) return NO;
    if (self.metadataJSON && ![self.metadataJSON isEqualToDictionary:other.metadataJSON]) return NO;

    // RegisteredBy
    if ((self.registeredBy == nil) != (other.registeredBy == nil)) return NO;
    if (self.registeredBy && ![self.registeredBy isEqual:other.registeredBy]) return NO;

    // SupportedModelTypes
    if ((self.supportedModelTypes == nil) != (other.supportedModelTypes == nil)) return NO;
    if (self.supportedModelTypes && ![self.supportedModelTypes isEqualToArray:other.supportedModelTypes]) return NO;

    return YES;
}

- (NSUInteger)hash {
    NSUInteger hash = [self.capUrn hash];
    hash ^= [self.title hash];
    hash ^= [self.aliases hash];
    hash ^= (NSUInteger)self.isAbstract;
    hash ^= [self.documentation hash];
    hash ^= [self.dims hash];
    hash ^= [self.metadata hash];
    hash ^= [self.args hash];
    hash ^= [self.outputs hash];
    hash ^= [self.metadataJSON hash];
    hash ^= [self.registeredBy hash];
    hash ^= [self.supportedModelTypes hash];
    return hash;
}

- (id)copyWithZone:(NSZone *)zone {
    // FAIL HARD if required fields are nil
    if (self.aliases.count == 0 || !self.title) {
        return nil;
    }
    CSCap *copy = [CSCap capWithUrn:self.capUrn
                             title:self.title
                           aliases:self.aliases
                       description:self.capDescription
                     documentation:self.documentation
                          metadata:self.metadata
                              args:self.args
                           outputs:self.outputs
                      metadataJSON:self.metadataJSON];
    copy->_isAbstract = self.isAbstract;
    copy->_registeredBy = [self.registeredBy copy];
    copy->_supportedModelTypes = [self.supportedModelTypes copy];
    copy->_version = self.version;
    copy->_dims = [self.dims copy];
    return copy;
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:self.capUrn forKey:@"capUrn"];
    [coder encodeObject:self.title forKey:@"title"];
    [coder encodeObject:self.aliases forKey:@"aliases"];
    [coder encodeBool:self.isAbstract forKey:@"abstract"];
    [coder encodeObject:self.capDescription forKey:@"capDescription"];
    [coder encodeObject:self.documentation forKey:@"documentation"];
    [coder encodeObject:self.dims forKey:@"dims"];
    [coder encodeObject:self.metadata forKey:@"metadata"];
    [coder encodeObject:self.args forKey:@"args"];
    [coder encodeObject:self.outputs forKey:@"outputs"];
    [coder encodeObject:self.metadataJSON forKey:@"metadataJSON"];
    [coder encodeObject:self.registeredBy forKey:@"registeredBy"];
    [coder encodeObject:self.supportedModelTypes forKey:@"supportedModelTypes"];
    [coder encodeObject:@(self.version) forKey:@"version"];
}

- (nullable instancetype)initWithCoder:(NSCoder *)coder {
    CSCapUrn *capUrn = [coder decodeObjectOfClass:[CSCapUrn class] forKey:@"capUrn"];
    NSString *title = [coder decodeObjectOfClass:[NSString class] forKey:@"title"];
    NSArray<NSString *> *aliases = [coder decodeObjectOfClasses:[NSSet setWithObjects:[NSArray class], [NSString class], nil] forKey:@"aliases"];
    BOOL isAbstract = [coder decodeBoolForKey:@"abstract"];
    NSString *description = [coder decodeObjectOfClass:[NSString class] forKey:@"capDescription"];
    NSString *documentation = [coder decodeObjectOfClass:[NSString class] forKey:@"documentation"];
    NSDictionary *metadata = [coder decodeObjectOfClass:[NSDictionary class] forKey:@"metadata"];
    NSArray *args = [coder decodeObjectOfClasses:[NSSet setWithObjects:[NSArray class], [CSCapArg class], nil] forKey:@"args"];
    NSArray *outputs = [coder decodeObjectOfClasses:[NSSet setWithObjects:[NSArray class], [CSCapOutput class], nil] forKey:@"outputs"];
    NSDictionary *metadataJSON = [coder decodeObjectOfClass:[NSDictionary class] forKey:@"metadataJSON"];
    CSRegisteredBy *registeredBy = [coder decodeObjectOfClass:[CSRegisteredBy class] forKey:@"registeredBy"];

    // FAIL HARD if required fields are missing
    if (!capUrn || !title || aliases.count == 0 || !metadata) {
        return nil;
    }

    NSArray<NSString *> *supportedModelTypes = [coder decodeObjectOfClasses:[NSSet setWithObjects:[NSArray class], [NSString class], nil] forKey:@"supportedModelTypes"];

    CSCap *cap = [CSCap capWithUrn:capUrn
                            title:title
                          aliases:aliases
                      description:description
                    documentation:documentation
                         metadata:metadata
                             args:args ?: @[]
                          outputs:outputs ?: @[]
                     metadataJSON:metadataJSON];
    cap->_isAbstract = isAbstract;
    cap->_registeredBy = registeredBy;
    cap->_supportedModelTypes = supportedModelTypes ?: @[];
    cap->_version = [[coder decodeObjectOfClass:[NSNumber class] forKey:@"version"] unsignedIntValue];
    NSArray<CSDimRef *> *dims = [coder decodeObjectOfClasses:[NSSet setWithObjects:[NSArray class], [CSDimRef class], nil] forKey:@"dims"];
    if (!dims) return nil;
    cap->_dims = dims;
    return cap;
}

+ (instancetype)capWithUrn:(CSCapUrn *)capUrn
                     title:(NSString *)title
                   aliases:(NSArray<NSString *> *)aliases {
    return [self capWithUrn:capUrn
                      title:title
                    aliases:aliases
                description:nil
              documentation:nil
                   metadata:@{}
                       args:@[]
                    outputs:@[]
               metadataJSON:nil];
}

+ (instancetype)capWithUrn:(CSCapUrn *)capUrn
                     title:(NSString *)title
                   aliases:(NSArray<NSString *> *)aliases
               description:(nullable NSString *)description
             documentation:(nullable NSString *)documentation
                  metadata:(NSDictionary<NSString *, NSString *> *)metadata
                      args:(NSArray<CSCapArg *> *)args
                   outputs:(NSArray<CSCapOutput *> *)outputs
              metadataJSON:(nullable NSDictionary *)metadataJSON {
    // FAIL HARD if required fields are nil
    if (!capUrn || !title || aliases.count == 0 || !metadata || !args || !outputs) {
        return nil;
    }

    CSCap *cap = [[CSCap alloc] init];
    cap->_capUrn = [capUrn copy];
    cap->_title = [title copy];
    cap->_aliases = [aliases copy];
    cap->_isAbstract = NO;
    cap->_capDescription = [description copy];
    cap->_documentation = [documentation copy];
    cap->_dims = @[];
    cap->_metadata = [metadata copy];
    cap->_args = [args copy];
    cap->_outputs = [outputs copy];
    cap->_metadataJSON = [metadataJSON copy];
    cap->_supportedModelTypes = @[];
    cap->_version = 0;
    return cap;
}

+ (instancetype)identityCap {
    NSError *error = nil;
    CSCapUrn *urn = [CSCapUrn fromString:CSCapIdentity error:&error];
    if (urn == nil) {
        [NSException raise:NSInternalInconsistencyException format:@"CAP_IDENTITY is a valid cap URN: %@", error.localizedDescription];
    }
    CSCapArg *input = [CSCapArg argWithMediaUrn:@"media:" name:@"input" required:YES
                                        sources:@[[CSArgSource stdinSourceWithMediaUrn:@"media:"]]];
    CSCapOutput *output = [CSCapOutput outputWithMediaUrn:@"media:" name:@"output" outputDescription:@"The input data, unchanged"];
    return [self capWithUrn:urn
                      title:@"Identity"
                    aliases:@[@"identity"]
                description:@"The categorical identity morphism. Echoes input as output unchanged. Mandatory in every capability set."
              documentation:nil
                   metadata:@{}
                       args:@[input]
                    outputs:@[output]
               metadataJSON:nil];
}

- (NSArray<NSString *> *)getAliases {
    return self.aliases;
}

- (NSString *)primaryAlias {
    return self.aliases.count > 0 ? self.aliases[0] : @"";
}

- (BOOL)hasAlias:(NSString *)name {
    return [self.aliases containsObject:name];
}

- (NSArray<CSCapOutput *> *)getOutputs {
    return self.outputs;
}

- (nullable CSCapOutput *)outputByUrn:(NSString *)mediaUrn {
    CSMediaUrn *wanted = [CSMediaUrn fromString:mediaUrn error:nil];
    if (wanted == nil) return nil;
    for (CSCapOutput *output in self.outputs) {
        CSMediaUrn *held = [CSMediaUrn fromString:output.mediaUrn error:nil];
        if (held != nil && [held isEquivalentTo:wanted]) return output;
    }
    return nil;
}

- (nullable CSCapOutput *)mainOutput {
    return [self outputByUrn:[self.capUrn getOutSpec]];
}

- (nullable CSCapOutput *)outputNamed:(NSString *)name {
    for (CSCapOutput *output in self.outputs) {
        if ([output.name isEqualToString:name]) return output;
    }
    return nil;
}

- (nullable CSCapArg *)argNamed:(NSString *)name {
    for (CSCapArg *arg in self.args) {
        if ([arg.name isEqualToString:name]) return arg;
    }
    return nil;
}

- (void)setOutputs:(NSArray<CSCapOutput *> *)outputs {
    _outputs = [outputs copy];
}

- (void)addOutput:(CSCapOutput *)output {
    _outputs = [_outputs arrayByAddingObject:output];
}

- (NSArray<CSCapArg *> *)getArgs {
    return self.args ?: @[];
}

- (BOOL)modelSpecArg:(CSCapArg *_Nullable *_Nonnull)outArg error:(NSError *_Nullable *_Nullable)error {
    NSError *(^refusal)(NSString *) = ^NSError *(NSString *message) {
        return [NSError errorWithDomain:@"CSCapError" code:1 userInfo:@{NSLocalizedDescriptionKey: message}];
    };
    NSError *parseError = nil;
    CSMediaUrn *modelSpec = [CSMediaUrn fromString:CSMediaModelSpec error:&parseError];
    NSAssert(modelSpec != nil, @"CSMediaModelSpec is a media URN: %@", parseError);
    CSCapArg *found = nil;
    for (CSCapArg *arg in [self getArgs]) {
        CSMediaUrn *argUrn = [CSMediaUrn fromString:arg.mediaUrn error:&parseError];
        if (!argUrn) {
            if (error) *error = refusal([NSString stringWithFormat:@"cap '%@' argument '%@' has a media URN that does not parse: %@",
                                         [self urnString], arg.mediaUrn, parseError.localizedDescription]);
            return NO;
        }
        if (![argUrn conformsTo:modelSpec]) continue;
        if (found) {
            if (error) *error = refusal([NSString stringWithFormat:@"cap '%@' declares two model-spec arguments, '%@' and '%@'",
                                         [self urnString], found.mediaUrn, arg.mediaUrn]);
            return NO;
        }
        found = arg;
    }
    *outArg = found;
    return YES;
}

- (BOOL)defaultModelSpec:(NSString *_Nullable *_Nonnull)outSpec error:(NSError *_Nullable *_Nullable)error {
    CSCapArg *arg = nil;
    if (![self modelSpecArg:&arg error:error]) return NO;
    *outSpec = nil;
    if (!arg || arg.defaultValue == nil || arg.defaultValue == [NSNull null]) return YES;
    if (![arg.defaultValue isKindOfClass:[NSString class]]) {
        if (error) *error = [NSError errorWithDomain:@"CSCapError" code:1 userInfo:@{NSLocalizedDescriptionKey:
            [NSString stringWithFormat:@"cap '%@' model-spec argument '%@' declares a default that is not a string", [self urnString], arg.mediaUrn]}];
        return NO;
    }
    *outSpec = arg.defaultValue;
    return YES;
}

- (NSArray<CSCapArg *> *)getRequiredArgs {
    NSMutableArray<CSCapArg *> *required = [NSMutableArray array];
    for (CSCapArg *arg in self.args) {
        if (arg.required) {
            [required addObject:arg];
        }
    }
    return [required copy];
}

- (NSArray<CSCapArg *> *)getOptionalArgs {
    NSMutableArray<CSCapArg *> *optional = [NSMutableArray array];
    for (CSCapArg *arg in self.args) {
        if (!arg.required) {
            [optional addObject:arg];
        }
    }
    return [optional copy];
}

- (void)addArg:(CSCapArg *)arg {
    NSMutableArray *mutableArgs = [_args mutableCopy];
    [mutableArgs addObject:arg];
    _args = [mutableArgs copy];
}

- (nullable CSCapArg *)mainInputArg {
    NSError *error = nil;
    CSMediaUrn *inSpec = [CSMediaUrn fromString:[self.capUrn getInSpec] error:&error];
    if (inSpec == nil) {
        [NSException raise:NSInternalInconsistencyException
                    format:@"cap registry invariant: cap in= is a valid MediaUrn: %@",
                           error.localizedDescription];
    }

    CSMediaUrn *voidMedia = [CSMediaUrn fromString:CSMediaVoid error:&error];
    if (voidMedia == nil) {
        [NSException raise:NSInternalInconsistencyException
                    format:@"CSMediaVoid is a valid MediaUrn: %@", error.localizedDescription];
    }
    if ([inSpec isEquivalentTo:voidMedia]) {
        return nil;
    }

    for (CSCapArg *arg in self.args) {
        if ([arg isMainInputForInSpec:inSpec]) {
            return arg;
        }
    }
    [NSException raise:NSInternalInconsistencyException
                format:@"cap registry invariant: every non-void cap declares its main input"];
    return nil;
}

- (BOOL)primaryInputIsSequence {
    return [self mainInputArg].isSequence;
}

- (BOOL)primaryInputStreams {
    return [self mainInputArg].streaming;
}

- (BOOL)outputStreams {
    CSCapOutput *main = [self mainOutput];
    return main ? main.streaming : NO;
}

- (nullable CSCapArg *)findArgByMediaUrn:(NSString *)mediaUrn {
    for (CSCapArg *arg in self.args) {
        if ([arg.mediaUrn isEqualToString:mediaUrn]) {
            return arg;
        }
    }
    return nil;
}

- (NSArray<CSCapArg *> *)getPositionalArgs {
    NSMutableArray<CSCapArg *> *positional = [NSMutableArray array];
    for (CSCapArg *arg in self.args) {
        if ([arg hasPositionSource]) {
            [positional addObject:arg];
        }
    }

    // Sort by position
    [positional sortUsingComparator:^NSComparisonResult(CSCapArg *a, CSCapArg *b) {
        NSNumber *posA = [a getPosition];
        NSNumber *posB = [b getPosition];
        if (posA && posB) {
            return [posA compare:posB];
        }
        return NSOrderedSame;
    }];

    return [positional copy];
}

- (NSArray<CSCapArg *> *)getFlagArgs {
    NSMutableArray<CSCapArg *> *flagArgs = [NSMutableArray array];
    for (CSCapArg *arg in self.args) {
        if ([arg hasCliFlagSource]) {
            [flagArgs addObject:arg];
        }
    }
    return [flagArgs copy];
}

- (nullable NSString *)getStdinMediaUrn {
    for (CSCapArg *arg in self.args) {
        NSString *stdinUrn = [arg getStdinMediaUrn];
        if (stdinUrn) {
            return stdinUrn;
        }
    }
    return nil;
}

- (BOOL)acceptsStdin {
    return [self getStdinMediaUrn] != nil;
}

- (nullable NSDictionary *)getMetadataJSON {
    return self.metadataJSON;
}

- (void)setMetadataJSON:(nullable NSDictionary *)metadata {
    _metadataJSON = [metadata copy];
}

- (void)clearMetadataJSON {
    _metadataJSON = nil;
}

+ (BOOL)supportsSecureCoding {
    return YES;
}

@end
