//
//  CSSchemaValidator.m
//  JSON Schema validation implementation
//
//  Provides comprehensive JSON Schema Draft-7 validation using native
//  Foundation classes with proper error reporting and caching.
//
//  NOTE: Schema resolution now uses the mediaDef -> spec ID -> MediaDef flow.
//  Schemas are stored in the resolved MediaDef's schema property.
//

#import "CSSchemaValidator.h"
#import "CSMediaDef.h"
#import "CSFabricRegistry.h"

// Error domain
NSErrorDomain const CSSchemaValidationErrorDomain = @"CSSchemaValidationErrorDomain";

// Error user info keys
NSString * const CSSchemaValidationErrorCapUrnKey = @"CSSchemaValidationErrorCapUrnKey";
NSString * const CSSchemaValidationErrorArgumentNameKey = @"CSSchemaValidationErrorArgumentNameKey";
NSString * const CSSchemaValidationErrorContextKey = @"CSSchemaValidationErrorContextKey";
NSString * const CSSchemaValidationErrorValueKey = @"CSSchemaValidationErrorValueKey";
NSString * const CSSchemaValidationErrorValidationErrorsKey = @"CSSchemaValidationErrorValidationErrorsKey";

@implementation CSSchemaValidationError

@synthesize schemaErrorType = _schemaErrorType;
@synthesize capUrn = _capUrn;
@synthesize argumentName = _argumentName;
@synthesize context = _context;
@synthesize value = _value;
@synthesize validationErrors = _validationErrors;

- (instancetype)initWithType:(CSSchemaValidationErrorType)type
                   userInfo:(NSDictionary *)userInfo {
    NSString *description = userInfo[NSLocalizedDescriptionKey] ?: @"Schema validation failed";
    self = [super initWithDomain:CSSchemaValidationErrorDomain code:type userInfo:userInfo];
    if (self) {
        _schemaErrorType = type;
        _capUrn = [userInfo[CSSchemaValidationErrorCapUrnKey] copy];
        _argumentName = [userInfo[CSSchemaValidationErrorArgumentNameKey] copy];
        _context = [userInfo[CSSchemaValidationErrorContextKey] copy];
        _value = userInfo[CSSchemaValidationErrorValueKey];
        _validationErrors = [userInfo[CSSchemaValidationErrorValidationErrorsKey] copy];
    }
    return self;
}

+ (instancetype)mediaValidationError:(NSString *)argumentName
                        validationErrors:(NSArray<NSString *> *)validationErrors
                                   value:(nullable id)value {
    NSString *description = [NSString stringWithFormat:@"Schema validation failed for argument '%@': %@",
                           argumentName, [validationErrors componentsJoinedByString:@"; "]];
    NSDictionary *userInfo = @{
        NSLocalizedDescriptionKey: description,
        CSSchemaValidationErrorArgumentNameKey: argumentName,
        CSSchemaValidationErrorValidationErrorsKey: validationErrors,
        CSSchemaValidationErrorValueKey: value ?: [NSNull null]
    };
    return [[self alloc] initWithType:CSSchemaValidationErrorTypeMediaValidation userInfo:userInfo];
}

+ (instancetype)outputValidationError:(NSArray<NSString *> *)validationErrors
                                value:(nullable id)value {
    NSString *description = [NSString stringWithFormat:@"Schema validation failed for output: %@",
                           [validationErrors componentsJoinedByString:@"; "]];
    NSDictionary *userInfo = @{
        NSLocalizedDescriptionKey: description,
        CSSchemaValidationErrorValidationErrorsKey: validationErrors,
        CSSchemaValidationErrorValueKey: value ?: [NSNull null]
    };
    return [[self alloc] initWithType:CSSchemaValidationErrorTypeOutputValidation userInfo:userInfo];
}

+ (instancetype)schemaCompilationError:(NSString *)details
                                schema:(nullable id)schema {
    NSString *description = [NSString stringWithFormat:@"Failed to compile schema: %@", details];
    NSMutableDictionary *userInfo = [NSMutableDictionary dictionaryWithObject:description
                                                                       forKey:NSLocalizedDescriptionKey];
    if (schema) {
        userInfo[@"schema"] = schema;
    }
    return [[self alloc] initWithType:CSSchemaValidationErrorTypeSchemaCompilation userInfo:userInfo];
}

+ (instancetype)schemaRefNotResolvedError:(NSString *)schemaRef
                                  context:(NSString *)context {
    NSString *description = [NSString stringWithFormat:@"Schema reference '%@' could not be resolved in context: %@",
                           schemaRef, context];
    NSDictionary *userInfo = @{
        NSLocalizedDescriptionKey: description,
        CSSchemaValidationErrorContextKey: context,
        @"schemaRef": schemaRef
    };
    return [[self alloc] initWithType:CSSchemaValidationErrorTypeSchemaRefNotResolved userInfo:userInfo];
}

+ (instancetype)invalidJsonError:(NSString *)details
                           value:(nullable id)value {
    NSString *description = [NSString stringWithFormat:@"Invalid JSON for validation: %@", details];
    NSDictionary *userInfo = @{
        NSLocalizedDescriptionKey: description,
        CSSchemaValidationErrorValueKey: value ?: [NSNull null]
    };
    return [[self alloc] initWithType:CSSchemaValidationErrorTypeInvalidJson userInfo:userInfo];
}

+ (instancetype)unsupportedSchemaVersionError:(NSString *)version {
    NSString *description = [NSString stringWithFormat:@"Unsupported JSON Schema version: %@. Only Draft-7 is supported.", version];
    NSDictionary *userInfo = @{
        NSLocalizedDescriptionKey: description,
        @"version": version
    };
    return [[self alloc] initWithType:CSSchemaValidationErrorTypeUnsupportedSchemaVersion userInfo:userInfo];
}

@end

#pragma mark - CSFileSchemaResolver Implementation

@implementation CSFileSchemaResolver

+ (instancetype)resolverWithBasePath:(NSString *)basePath {
    return [[self alloc] initWithBasePath:basePath];
}

- (instancetype)initWithBasePath:(NSString *)basePath {
    self = [super init];
    if (self) {
        _basePath = [basePath copy];
    }
    return self;
}

- (nullable NSDictionary *)resolveSchema:(NSString *)schemaRef error:(NSError **)error {
    NSString *fullPath;

    // Handle relative and absolute paths
    if ([schemaRef hasPrefix:@"/"]) {
        fullPath = schemaRef;
    } else {
        fullPath = [self.basePath stringByAppendingPathComponent:schemaRef];
    }

    // Add .json extension if not present
    if (![fullPath.pathExtension isEqualToString:@"json"]) {
        fullPath = [fullPath stringByAppendingPathExtension:@"json"];
    }

    NSFileManager *fileManager = [NSFileManager defaultManager];
    if (![fileManager fileExistsAtPath:fullPath]) {
        if (error) {
            *error = [CSSchemaValidationError schemaRefNotResolvedError:schemaRef
                                                               context:[NSString stringWithFormat:@"File not found at path: %@", fullPath]];
        }
        return nil;
    }

    NSData *data = [NSData dataWithContentsOfFile:fullPath];
    if (!data) {
        if (error) {
            *error = [CSSchemaValidationError schemaRefNotResolvedError:schemaRef
                                                               context:[NSString stringWithFormat:@"Could not read file at path: %@", fullPath]];
        }
        return nil;
    }

    NSError *jsonError;
    id jsonObject = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonError];
    if (!jsonObject) {
        if (error) {
            *error = [CSSchemaValidationError invalidJsonError:[NSString stringWithFormat:@"Invalid JSON in schema file %@: %@",
                                                              fullPath, jsonError.localizedDescription]
                                                        value:nil];
        }
        return nil;
    }

    if (![jsonObject isKindOfClass:[NSDictionary class]]) {
        if (error) {
            *error = [CSSchemaValidationError schemaCompilationError:@"Schema file must contain a JSON object at root level"
                                                             schema:jsonObject];
        }
        return nil;
    }

    return (NSDictionary *)jsonObject;
}

@end

#pragma mark - CSJSONSchemaValidator Implementation

@interface CSJSONSchemaValidator ()
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *schemaCache;
@end

@implementation CSJSONSchemaValidator

+ (instancetype)validator {
    return [[self alloc] init];
}

+ (instancetype)validatorWithResolver:(id<CSSchemaResolver>)resolver {
    CSJSONSchemaValidator *validator = [[self alloc] init];
    validator.resolver = resolver;
    return validator;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _schemaCache = [NSMutableDictionary dictionary];
    }
    return self;
}

- (BOOL)validateArgument:(CSCapArg *)argument
               withValue:(id)value
                registry:(CSFabricRegistry *)registry
                   error:(NSError **)error {
    BOOL taken = NO;
    NSArray<NSString *> *refusals = [self shapeRefusalsOfMediaUrn:argument.mediaUrn
                                                            value:value
                                                         registry:registry
                                                            taken:&taken
                                                            error:error];
    if (!refusals) return NO;
    if (taken) return YES;
    if (error) {
        *error = [CSSchemaValidationError mediaValidationError:argument.mediaUrn
                                              validationErrors:refusals
                                                         value:value];
    }
    return NO;
}

- (BOOL)validateOutput:(CSCapOutput *)output
             withValue:(id)value
              registry:(CSFabricRegistry *)registry
                 error:(NSError **)error {
    BOOL taken = NO;
    NSArray<NSString *> *refusals = [self shapeRefusalsOfMediaUrn:output.mediaUrn
                                                            value:value
                                                         registry:registry
                                                            taken:&taken
                                                            error:error];
    if (!refusals) return NO;
    if (taken) return YES;
    if (error) {
        *error = [CSSchemaValidationError outputValidationError:refusals value:value];
    }
    return NO;
}

- (BOOL)validateArguments:(CSCap *)cap
          positionalArgs:(nullable NSArray *)positionalArgs
               namedArgs:(nullable NSDictionary<NSString *, id> *)namedArgs
                 registry:(CSFabricRegistry *)registry
                   error:(NSError **)error {
    NSArray<CSCapArg *> *args = [cap getArgs];
    if (!args || args.count == 0) {
        return YES;
    }

    // Validate required arguments
    NSArray<CSCapArg *> *requiredArgs = [cap getRequiredArgs];
    for (NSUInteger i = 0; i < requiredArgs.count; i++) {
        CSCapArg *argDef = requiredArgs[i];
        id value = nil;
        BOOL found = NO;

        // Check positional arguments
        NSNumber *position = [argDef getPosition];
        if (position) {
            NSUInteger pos = position.unsignedIntegerValue;
            if (positionalArgs && pos < positionalArgs.count) {
                value = positionalArgs[pos];
                found = YES;
            }
        } else if (positionalArgs && i < positionalArgs.count) {
            value = positionalArgs[i];
            found = YES;
        }

        // Check named arguments by media_urn (takes precedence)
        if (namedArgs && namedArgs[argDef.mediaUrn]) {
            value = namedArgs[argDef.mediaUrn];
            found = YES;
        }

        if (found) {
            if (![self validateArgument:argDef withValue:value registry:registry error:error]) {
                return NO;
            }
        }
    }

    // Validate optional arguments if provided
    NSArray<CSCapArg *> *optionalArgs = [cap getOptionalArgs];
    for (CSCapArg *argDef in optionalArgs) {
        id value = nil;
        BOOL found = NO;

        // Check named arguments first for optional args (by media_urn)
        if (namedArgs && namedArgs[argDef.mediaUrn]) {
            value = namedArgs[argDef.mediaUrn];
            found = YES;
        }

        // Check positional if not found in named args
        NSNumber *position = [argDef getPosition];
        if (!found && position) {
            NSUInteger pos = position.unsignedIntegerValue;
            if (positionalArgs && pos < positionalArgs.count) {
                value = positionalArgs[pos];
                found = YES;
            }
        }

        if (found) {
            if (![self validateArgument:argDef withValue:value registry:registry error:error]) {
                return NO;
            }
        }
    }

    return YES;
}

#pragma mark - Private Methods

/// Why no definition `mediaUrn` resolves to (CSResolveMediaUrn: the
/// definition of each shape of its base) takes `value` by its schema, one
/// entry for each definition, naming it: "media def '<urn>': <errors joined
/// by '; '>". *taken is YES when one declares no schema, or its schema takes
/// the value; the entries are then of no account. nil with the resolution's
/// error when the URN cannot be resolved.
- (nullable NSArray<NSString *> *)shapeRefusalsOfMediaUrn:(NSString *)mediaUrn
                                                    value:(id)value
                                                 registry:(CSFabricRegistry *)registry
                                                    taken:(BOOL *)taken
                                                    error:(NSError **)error {
    *taken = NO;
    NSArray<CSMediaDef *> *definitions = CSResolveMediaUrn(mediaUrn, registry, error);
    if (!definitions) return nil;
    NSMutableArray<NSString *> *refusals = [NSMutableArray arrayWithCapacity:definitions.count];
    for (CSMediaDef *definition in definitions) {
        if (!definition.schema) {
            *taken = YES;
            return refusals;
        }
        NSArray<NSString *> *schemaErrors = [self schemaErrorsOfValue:value schema:definition.schema];
        if (schemaErrors.count == 0) {
            *taken = YES;
            return refusals;
        }
        [refusals addObject:[NSString stringWithFormat:@"media def '%@': %@",
                             definition.mediaUrn, [schemaErrors componentsJoinedByString:@"; "]]];
    }
    return refusals;
}

- (NSArray<NSString *> *)schemaErrorsOfValue:(id)value schema:(NSDictionary *)schema {
    // Basic JSON Schema Draft-7 validation implementation
    // This is a simplified implementation - for production use, consider a full JSON Schema library

    NSMutableArray<NSString *> *errors = [NSMutableArray array];

    // Validate type
    NSString *expectedType = schema[@"type"];
    if (expectedType) {
        [self validateValueType:value expectedType:expectedType errors:errors];
    }

    // Validate properties for objects
    if ([expectedType isEqualToString:@"object"] && [value isKindOfClass:[NSDictionary class]]) {
        [self validateObjectProperties:(NSDictionary *)value schema:schema errors:errors];
    }

    // Validate items for arrays
    if ([expectedType isEqualToString:@"array"] && [value isKindOfClass:[NSArray class]]) {
        [self validateArrayItems:(NSArray *)value schema:schema errors:errors];
    }

    // Validate string constraints
    if ([expectedType isEqualToString:@"string"] && [value isKindOfClass:[NSString class]]) {
        [self validateStringConstraints:(NSString *)value schema:schema errors:errors];
    }

    // Validate number constraints
    if (([expectedType isEqualToString:@"number"] || [expectedType isEqualToString:@"integer"]) &&
        [value isKindOfClass:[NSNumber class]]) {
        [self validateNumberConstraints:(NSNumber *)value schema:schema errors:errors];
    }

    return errors;
}

- (BOOL)validateValueType:(id)value expectedType:(NSString *)expectedType errors:(NSMutableArray<NSString *> *)errors {
    if ([expectedType isEqualToString:@"string"]) {
        if (![value isKindOfClass:[NSString class]]) {
            [errors addObject:[NSString stringWithFormat:@"Expected string but got %@", [value class]]];
            return NO;
        }
    } else if ([expectedType isEqualToString:@"integer"]) {
        if (![value isKindOfClass:[NSNumber class]] || ![self isInteger:(NSNumber *)value]) {
            [errors addObject:[NSString stringWithFormat:@"Expected integer but got %@", [value class]]];
            return NO;
        }
    } else if ([expectedType isEqualToString:@"number"]) {
        if (![value isKindOfClass:[NSNumber class]]) {
            [errors addObject:[NSString stringWithFormat:@"Expected number but got %@", [value class]]];
            return NO;
        }
    } else if ([expectedType isEqualToString:@"boolean"]) {
        if (![value isKindOfClass:[NSNumber class]] || ![self isBoolean:(NSNumber *)value]) {
            [errors addObject:[NSString stringWithFormat:@"Expected boolean but got %@", [value class]]];
            return NO;
        }
    } else if ([expectedType isEqualToString:@"array"]) {
        if (![value isKindOfClass:[NSArray class]]) {
            [errors addObject:[NSString stringWithFormat:@"Expected array but got %@", [value class]]];
            return NO;
        }
    } else if ([expectedType isEqualToString:@"object"]) {
        if (![value isKindOfClass:[NSDictionary class]]) {
            [errors addObject:[NSString stringWithFormat:@"Expected object but got %@", [value class]]];
            return NO;
        }
    }
    return YES;
}

- (void)validateObjectProperties:(NSDictionary *)object schema:(NSDictionary *)schema errors:(NSMutableArray<NSString *> *)errors {
    NSDictionary *properties = schema[@"properties"];
    NSArray *required = schema[@"required"];

    // Check required properties
    if (required) {
        for (NSString *requiredProp in required) {
            if (!object[requiredProp]) {
                [errors addObject:[NSString stringWithFormat:@"Missing required property '%@'", requiredProp]];
            }
        }
    }

    // Validate property types and constraints
    if (properties) {
        for (NSString *propName in object) {
            NSDictionary *propSchema = properties[propName];
            if (propSchema) {
                // Recursively validate property
                if ([self schemaErrorsOfValue:object[propName] schema:propSchema].count > 0) {
                    [errors addObject:[NSString stringWithFormat:@"Property '%@' validation failed", propName]];
                }
            }
        }
    }
}

- (void)validateArrayItems:(NSArray *)array schema:(NSDictionary *)schema errors:(NSMutableArray<NSString *> *)errors {
    NSDictionary *items = schema[@"items"];
    NSNumber *minItems = schema[@"minItems"];
    NSNumber *maxItems = schema[@"maxItems"];

    // Check array length constraints
    if (minItems && array.count < minItems.unsignedIntegerValue) {
        [errors addObject:[NSString stringWithFormat:@"Array must have at least %@ items but has %lu",
                         minItems, (unsigned long)array.count]];
    }

    if (maxItems && array.count > maxItems.unsignedIntegerValue) {
        [errors addObject:[NSString stringWithFormat:@"Array must have at most %@ items but has %lu",
                         maxItems, (unsigned long)array.count]];
    }

    // Validate each item
    if (items) {
        for (NSUInteger i = 0; i < array.count; i++) {
            if ([self schemaErrorsOfValue:array[i] schema:items].count > 0) {
                [errors addObject:[NSString stringWithFormat:@"Array item %lu validation failed", (unsigned long)i]];
            }
        }
    }
}

- (void)validateStringConstraints:(NSString *)string schema:(NSDictionary *)schema errors:(NSMutableArray<NSString *> *)errors {
    NSNumber *minLength = schema[@"minLength"];
    NSNumber *maxLength = schema[@"maxLength"];
    NSString *pattern = schema[@"pattern"];

    if (minLength && string.length < minLength.unsignedIntegerValue) {
        [errors addObject:[NSString stringWithFormat:@"String must be at least %@ characters but is %lu",
                         minLength, (unsigned long)string.length]];
    }

    if (maxLength && string.length > maxLength.unsignedIntegerValue) {
        [errors addObject:[NSString stringWithFormat:@"String must be at most %@ characters but is %lu",
                         maxLength, (unsigned long)string.length]];
    }

    if (pattern) {
        NSError *regexError;
        NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:pattern
                                                                               options:0
                                                                                 error:&regexError];
        if (regex) {
            NSUInteger matches = [regex numberOfMatchesInString:string
                                                        options:0
                                                          range:NSMakeRange(0, string.length)];
            if (matches == 0) {
                [errors addObject:[NSString stringWithFormat:@"String does not match pattern '%@'", pattern]];
            }
        } else {
            [errors addObject:[NSString stringWithFormat:@"Invalid regex pattern '%@': %@", pattern, regexError.localizedDescription]];
        }
    }
}

- (void)validateNumberConstraints:(NSNumber *)number schema:(NSDictionary *)schema errors:(NSMutableArray<NSString *> *)errors {
    NSNumber *minimum = schema[@"minimum"];
    NSNumber *maximum = schema[@"maximum"];
    NSNumber *multipleOf = schema[@"multipleOf"];

    if (minimum && [number compare:minimum] == NSOrderedAscending) {
        [errors addObject:[NSString stringWithFormat:@"Number must be >= %@ but is %@", minimum, number]];
    }

    if (maximum && [number compare:maximum] == NSOrderedDescending) {
        [errors addObject:[NSString stringWithFormat:@"Number must be <= %@ but is %@", maximum, number]];
    }

    if (multipleOf) {
        double quotient = number.doubleValue / multipleOf.doubleValue;
        if (fmod(quotient, 1.0) != 0.0) {
            [errors addObject:[NSString stringWithFormat:@"Number must be a multiple of %@", multipleOf]];
        }
    }
}

- (BOOL)isInteger:(NSNumber *)number {
    return strcmp([number objCType], @encode(int)) == 0 ||
           strcmp([number objCType], @encode(long)) == 0 ||
           strcmp([number objCType], @encode(long long)) == 0 ||
           strcmp([number objCType], @encode(unsigned int)) == 0 ||
           strcmp([number objCType], @encode(unsigned long)) == 0 ||
           strcmp([number objCType], @encode(unsigned long long)) == 0;
}

- (BOOL)isBoolean:(NSNumber *)number {
    return strcmp([number objCType], @encode(BOOL)) == 0 ||
           strcmp([number objCType], @encode(char)) == 0;
}

@end
