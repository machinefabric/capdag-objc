//
//  CSSchemaValidator.h
//  JSON Schema validation for Cap arguments and outputs
//
//  Provides comprehensive JSON Schema Draft-7 validation for structured data
//  in cap arguments and outputs. Supports both embedded schemas and external
//  schema references with proper error reporting.
//

#import <Foundation/Foundation.h>
#import "CSCap.h"

@class CSFabricRegistry;

NS_ASSUME_NONNULL_BEGIN

/// Error domain for schema validation errors
FOUNDATION_EXPORT NSErrorDomain const CSSchemaValidationErrorDomain;

/// Schema validation error types
typedef NS_ENUM(NSInteger, CSSchemaValidationErrorType) {
    CSSchemaValidationErrorTypeMediaValidation,
    CSSchemaValidationErrorTypeOutputValidation,
    CSSchemaValidationErrorTypeSchemaCompilation,
    CSSchemaValidationErrorTypeSchemaRefNotResolved,
    CSSchemaValidationErrorTypeInvalidJson,
    CSSchemaValidationErrorTypeUnsupportedSchemaVersion
};

/**
 * Schema validation error with detailed error information
 */
@interface CSSchemaValidationError : NSError

@property (nonatomic, readonly) CSSchemaValidationErrorType schemaErrorType;
@property (nonatomic, readonly, nullable) NSString *capUrn;
@property (nonatomic, readonly, nullable) NSString *argumentName;
@property (nonatomic, readonly, nullable) NSString *context;
@property (nonatomic, readonly, nullable) id value;
@property (nonatomic, readonly, nullable) NSArray<NSString *> *validationErrors;

+ (instancetype)mediaValidationError:(NSString *)argumentName 
                              validationErrors:(NSArray<NSString *> *)validationErrors
                                         value:(nullable id)value;

+ (instancetype)outputValidationError:(NSArray<NSString *> *)validationErrors
                                value:(nullable id)value;

+ (instancetype)schemaCompilationError:(NSString *)details
                                schema:(nullable id)schema;

+ (instancetype)schemaRefNotResolvedError:(NSString *)schemaRef
                                  context:(NSString *)context;

+ (instancetype)invalidJsonError:(NSString *)details
                           value:(nullable id)value;

+ (instancetype)unsupportedSchemaVersionError:(NSString *)version;

@end

/**
 * Schema resolver protocol for resolving external schema references
 */
@protocol CSSchemaResolver <NSObject>

/**
 * Resolve a schema reference to a JSON schema
 * @param schemaRef The schema reference to resolve
 * @return The resolved schema dictionary, or nil if not found
 * @throws NSError if resolution fails
 */
- (nullable NSDictionary *)resolveSchema:(NSString *)schemaRef error:(NSError **)error;

@end

/**
 * File-based schema resolver implementation
 */
@interface CSFileSchemaResolver : NSObject <CSSchemaResolver>

@property (nonatomic, readonly) NSString *basePath;

+ (instancetype)resolverWithBasePath:(NSString *)basePath;
- (instancetype)initWithBasePath:(NSString *)basePath;

@end

/**
 * JSON Schema Draft-7 validator for cap arguments and outputs
 */
@interface CSJSONSchemaValidator : NSObject

@property (nonatomic, strong, nullable) id<CSSchemaResolver> resolver;

/**
 * Create a new schema validator
 * @return A new CSJSONSchemaValidator instance
 */
+ (instancetype)validator;

/**
 * Create a new schema validator with a schema resolver
 * @param resolver The schema resolver to use for external references
 * @return A new CSJSONSchemaValidator instance
 */
+ (instancetype)validatorWithResolver:(id<CSSchemaResolver>)resolver;

/**
 * Validate an argument value against the schemas its media URN resolves to
 * through the unified `CSFabricRegistry`: the definition of each shape of its
 * base (CSResolveMediaUrn). The value passes when one of them takes it; a
 * definition declaring no schema takes every value. A value none takes is a
 * `CSSchemaValidationErrorTypeMediaValidation` error whose `validationErrors`
 * hold one entry for each definition, naming it; a URN that cannot be
 * resolved is the resolution's error.
 */
- (BOOL)validateArgument:(CSCapArg *)argument
               withValue:(id)value
                registry:(CSFabricRegistry *)registry
                   error:(NSError **)error;

/**
 * Validate an output value against the schemas its media URN resolves to,
 * as an argument is validated (`CSSchemaValidationErrorTypeOutputValidation`
 * when none takes it).
 */
- (BOOL)validateOutput:(CSCapOutput *)output
             withValue:(id)value
              registry:(CSFabricRegistry *)registry
                 error:(NSError **)error;

/**
 * Why `schema` refuses `value`: one entry for each of its errors, empty when
 * it takes it.
 */
- (NSArray<NSString *> *)schemaErrorsOfValue:(id)value schema:(NSDictionary *)schema;

/**
 * Validate all arguments for a capability against schemas resolved
 * through the unified `CSFabricRegistry`.
 */
- (BOOL)validateArguments:(CSCap *)cap
          positionalArgs:(nullable NSArray *)positionalArgs
               namedArgs:(nullable NSDictionary<NSString *, id> *)namedArgs
                 registry:(CSFabricRegistry *)registry
                   error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END