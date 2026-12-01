//
//  CSCapValidator.h
//  Cap schema validation for cartridge interactions
//
//  This provides strict validation of inputs and outputs against
//  advertised cap schemas from cartridges.
//

#import <Foundation/Foundation.h>
#import "CSCap.h"

NS_ASSUME_NONNULL_BEGIN

/// Error domain for validation errors
FOUNDATION_EXPORT NSErrorDomain const CSValidationErrorDomain;

/// Validation error types
typedef NS_ENUM(NSInteger, CSValidationErrorType) {
    CSValidationErrorTypeUnknownCap,
    CSValidationErrorTypeMissingRequiredArgument,
    CSValidationErrorTypeUnknownArgument,
    /// The value given an argument is no value of its type: no definition of
    /// a shape of the argument's media URN takes it (`refusals`).
    CSValidationErrorTypeInvalidArgumentType,
    CSValidationErrorTypeMediaValidationFailed,
    /// The cap's output is no value of its type: no definition of a shape of
    /// the output's media URN takes it (`refusals`).
    CSValidationErrorTypeInvalidOutputType,
    CSValidationErrorTypeOutputValidationFailed,
    CSValidationErrorTypeInvalidCapSchema,
    CSValidationErrorTypeTooManyArguments,
    CSValidationErrorTypeJSONParseError,
    CSValidationErrorTypeSchemaValidationFailed,
};

/// Why one media definition refuses a value: the definition, and the schema
/// errors or the validation rule the value broke. Exactly one of
/// `schemaErrors` and `validationRule` is set. Its `description` is
/// "media def '<urn>' schema: <errors joined by ', '>" or
/// "media def '<urn>' rule '<rule>'". Mirrors Rust `MediaDefRefusal`.
@interface CSMediaDefRefusal : NSObject

/// The URN of the definition that refused the value.
@property (nonatomic, readonly, copy) NSString *mediaUrn;
/// What the value does not match: the definition's JSON schema, or the type
/// its profile and its encoding name. nil for a rule refusal.
@property (nonatomic, readonly, copy, nullable) NSArray<NSString *> *schemaErrors;
/// The validation rule of the definition the value breaks. nil for a schema
/// refusal.
@property (nonatomic, readonly, copy, nullable) NSString *validationRule;

/// The value does not match the definition's schema: `schemaErrors` is not
/// empty.
+ (instancetype)schemaRefusalOfMediaUrn:(NSString *)mediaUrn schemaErrors:(NSArray<NSString *> *)schemaErrors;
/// The value breaks one of the definition's validation rules.
+ (instancetype)ruleRefusalOfMediaUrn:(NSString *)mediaUrn validationRule:(NSString *)validationRule;

@end

/// Validation error information
@interface CSValidationError : NSError

@property (nonatomic, readonly) CSValidationErrorType validationType;
@property (nonatomic, readonly, copy) NSString *capUrn;
@property (nonatomic, readonly, copy, nullable) NSString *argumentName;
@property (nonatomic, readonly, copy, nullable) NSString *validationRule;
@property (nonatomic, readonly, strong, nullable) id actualValue;
/// The media URN an argument or output expects, for
/// `CSValidationErrorTypeInvalidArgumentType` and
/// `CSValidationErrorTypeInvalidOutputType`.
@property (nonatomic, readonly, copy, nullable) NSString *expectedMediaUrn;
/// Each definition's refusal of the value, one for every shape of the
/// expected media URN, for `CSValidationErrorTypeInvalidArgumentType` and
/// `CSValidationErrorTypeInvalidOutputType`.
@property (nonatomic, readonly, copy, nullable) NSArray<CSMediaDefRefusal *> *refusals;

+ (instancetype)unknownCapError:(NSString *)capUrn;
+ (instancetype)missingRequiredArgumentError:(NSString *)capUrn argumentName:(NSString *)argumentName;
+ (instancetype)unknownArgumentError:(NSString *)capUrn argumentName:(NSString *)argumentName;
/// The value given an argument is a value of none of the definitions its
/// media URN resolves to: "Cap '<cap>' argument '<argument>' expects media
/// '<media>', and the value <value> is a value of none of its definitions:
/// <refusals joined by '; '>".
+ (instancetype)invalidArgumentTypeError:(NSString *)capUrn
                            argumentName:(NSString *)argumentName
                        expectedMediaUrn:(NSString *)expectedMediaUrn
                             actualValue:(id)actualValue
                                refusals:(NSArray<CSMediaDefRefusal *> *)refusals;
+ (instancetype)mediaValidationFailedError:(NSString *)capUrn
                                 argumentName:(NSString *)argumentName
                               validationRule:(NSString *)validationRule
                                  actualValue:(id)actualValue;
/// The cap's output is a value of none of the definitions its media URN
/// resolves to: "Cap '<cap>' output expects media '<media>', and the value
/// <value> is a value of none of its definitions: <refusals joined by '; '>".
+ (instancetype)invalidOutputTypeError:(NSString *)capUrn
                      expectedMediaUrn:(NSString *)expectedMediaUrn
                           actualValue:(id)actualValue
                              refusals:(NSArray<CSMediaDefRefusal *> *)refusals;
+ (instancetype)outputValidationFailedError:(NSString *)capUrn
                             validationRule:(NSString *)validationRule
                                actualValue:(id)actualValue;
+ (instancetype)invalidCapSchemaError:(NSString *)capUrn issue:(NSString *)issue;
+ (instancetype)tooManyArgumentsError:(NSString *)capUrn 
                          maxExpected:(NSInteger)maxExpected 
                          actualCount:(NSInteger)actualCount;
+ (instancetype)jsonParseError:(NSString *)capUrn error:(NSString *)error;
+ (instancetype)schemaValidationFailedError:(NSString *)capUrn
                               argumentName:(nullable NSString *)argumentName
                           underlyingError:(NSError *)underlyingError;

@end

@class CSFabricRegistry;

/// Input argument validator
@interface CSInputValidator : NSObject

/// Validate positional arguments against cap input schema, resolving
/// referenced media URNs through the unified `CSFabricRegistry`. An
/// argument's media URN resolves to the definition of each shape of its base
/// (CSResolveMediaUrn), and a value is the argument's when some one of them
/// takes it: a definition takes a value that has the type its profile and
/// its encoding name, matches its JSON schema, and keeps its validation
/// rules. A value none takes is refused once
/// (`CSValidationErrorTypeInvalidArgumentType`, with each definition's
/// refusal). Every definition is judged, so a definition whose rules are
/// malformed refuses the call (`CSValidationErrorTypeInvalidCapSchema`,
/// naming it) whichever definition takes the value.
+ (BOOL)validateArguments:(NSArray * _Nonnull)arguments
                      cap:(CSCap * _Nonnull)cap
                 registry:(CSFabricRegistry * _Nonnull)registry
                    error:(NSError * _Nullable * _Nullable)error;

/// Validate named arguments against cap input schema, resolving through
/// the unified `CSFabricRegistry`.
+ (BOOL)validateNamedArguments:(NSArray * _Nonnull)namedArguments
                           cap:(CSCap * _Nonnull)cap
                      registry:(CSFabricRegistry * _Nonnull)registry
                         error:(NSError * _Nullable * _Nullable)error;

@end

/// Output validator
@interface CSOutputValidator : NSObject

/// Validate output against cap output schema, resolving through the
/// unified `CSFabricRegistry`: the output is held to the main output's media
/// URN as an argument's value is held to its URN
/// (`CSValidationErrorTypeInvalidOutputType` when no definition of a shape
/// takes it).
+ (BOOL)validateOutput:(id _Nonnull)output
                   cap:(CSCap * _Nonnull)cap
              registry:(CSFabricRegistry * _Nonnull)registry
                 error:(NSError * _Nullable * _Nullable)error;

@end

/// Cap schema validator
/**
 * Whether a text is a well-formed name for an argument or an output: it
 * starts with a letter or an underscore, continues with letters, digits,
 * underscores and hyphens, and is not one of the words notation reads as
 * constants (true, false, null).
 */
FOUNDATION_EXPORT BOOL CSIsValidDefinitionName(NSString * _Nullable name);

/**
 * The definition rules a cap is held to wherever it crosses from one program
 * to another, under the numbers every capdag implementation raises them
 * under: a number names one rule.
 */
@interface CSCapValidator : NSObject

/**
 * The rules on a cap's arguments: RULE1 no duplicate media URNs, RULE2
 * sources not empty, RULE3 at most one stdin source, RULE4 no source type
 * twice, RULE5 no position twice, RULE6 positions sequential, RULE7 not
 * both position and cli_flag, RULE9 no cli_flag twice, RULE10 no reserved
 * cli_flag, RULE14 only the main input streams, RULE15 the stdin argument's
 * URN is in=, RULE17 names well-formed and unique, RULE18 accepts never beside
 * a stdin source.
 */
+ (BOOL)validateCapArgs:(CSCap * _Nonnull)cap error:(NSError * _Nullable * _Nullable)error;

/**
 * The rules on a cap's outputs: RULE19 names well-formed and unique, RULE20
 * no duplicate media URNs, RULE21 exactly one main output, the cap's out=
 * (none when out= is media:void), RULE22 only a non-main output of a cap
 * that takes an input carries it.
 */
+ (BOOL)validateCapOutputs:(CSCap * _Nonnull)cap error:(NSError * _Nullable * _Nullable)error;

/** Every definition rule: the arguments', then the outputs'. */
+ (BOOL)validateCapDefinition:(CSCap * _Nonnull)cap error:(NSError * _Nullable * _Nullable)error;

@end

/// Main validation coordinator that orchestrates input and output validation
@interface CSSchemaValidator : NSObject

/// Register a cap schema for validation
- (void)registerCap:(CSCap * _Nonnull)cap;

/// Get a cap by ID
- (nullable CSCap *)getCap:(NSString * _Nonnull)capUrn;

/// Validate arguments against a cap's input schema, resolving
/// referenced media URNs through the unified `CSFabricRegistry`.
- (BOOL)validateInputs:(NSArray * _Nonnull)arguments
                capUrn:(NSString * _Nonnull)capUrn
              registry:(CSFabricRegistry * _Nonnull)registry
                 error:(NSError * _Nullable * _Nullable)error;

/// Validate output against a cap's output schema, resolving through
/// the unified `CSFabricRegistry`.
- (BOOL)validateOutput:(id _Nonnull)output
                capUrn:(NSString * _Nonnull)capUrn
              registry:(CSFabricRegistry * _Nonnull)registry
                 error:(NSError * _Nullable * _Nullable)error;

/// Validate binary output against a cap's output schema, resolving
/// through the unified `CSFabricRegistry`: the bytes are the output's when
/// the definition of some shape of the main output's media URN takes them —
/// one that declares no encoding, and whose `min` and `max` hold the byte
/// count (`CSValidationErrorTypeInvalidOutputType` when none does).
- (BOOL)validateBinaryOutput:(NSData * _Nonnull)outputData
                      capUrn:(NSString * _Nonnull)capUrn
                    registry:(CSFabricRegistry * _Nonnull)registry
                       error:(NSError * _Nullable * _Nullable)error;

/// Validate a cap definition itself
- (BOOL)validateCapSchema:(CSCap * _Nonnull)cap
                    error:(NSError * _Nullable * _Nullable)error;

@end

NS_ASSUME_NONNULL_END