//
//  CSSchemaValidationTests.m
//  Comprehensive tests for JSON Schema validation
//
//  Tests schema validation for both arguments and outputs with schemas stored
//  in the mediaDefs array, and integration with existing validation system.
//
//  Schemas are stored in the mediaDefs array and resolved via URN field.
//

#import <XCTest/XCTest.h>
#import "CSFabricRegistry.h"
#import "CapDAG.h"

@interface CSSchemaValidationTests : XCTestCase
@property (nonatomic, strong) CSJSONSchemaValidator *validator;
@property (nonatomic, strong) CSFileSchemaResolver *resolver;
@property (nonatomic, strong) NSString *tempDir;
@end

static CSFabricRegistry *registryWithSpecs(NSArray<NSDictionary *> *specs) {
    CSFabricRegistry *registry = [[CSFabricRegistry alloc] initForTest];
    for (NSDictionary *spec in specs) {
        NSError *seedError = nil;
        if (![registry addMediaDef:spec error:&seedError]) {
            [NSException raise:NSInternalInconsistencyException
                        format:@"a test media def is cached: %@", seedError.localizedDescription];
        }
    }
    return registry;
}

static NSString * const CSSizeUrn = @"media:enc=utf8;size=large|small";
static NSString * const CSSmallUrn = @"media:enc=utf8;size=small";
static NSString * const CSLargeUrn = @"media:enc=utf8;size=large";

/// A registry holding the definitions of the two shapes of CSSizeUrn: a small
/// size of at most 3 characters and a large one of at least 10, each stating
/// it in its JSON schema and its validation rules.
static CSFabricRegistry *sizeRegistry(void) {
    return registryWithSpecs(@[
        @{@"urn": CSSmallUrn, @"media_type": @"text/plain", @"title": CSSmallUrn,
          @"schema": @{@"type": @"string", @"maxLength": @3},
          @"validation": @{@"max_length": @3}},
        @{@"urn": CSLargeUrn, @"media_type": @"text/plain", @"title": CSLargeUrn,
          @"schema": @{@"type": @"string", @"minLength": @10},
          @"validation": @{@"min_length": @10}},
    ]);
}

@implementation CSSchemaValidationTests

- (void)setUp {
    [super setUp];
    self.validator = [CSJSONSchemaValidator validator];

    // Create temporary directory for schema files
    self.tempDir = [NSTemporaryDirectory() stringByAppendingPathComponent:[[NSUUID UUID] UUIDString]];
    [[NSFileManager defaultManager] createDirectoryAtPath:self.tempDir
                               withIntermediateDirectories:YES
                                                attributes:nil
                                                     error:nil];

    self.resolver = [CSFileSchemaResolver resolverWithBasePath:self.tempDir];
    self.validator.resolver = self.resolver;
}

- (void)tearDown {
    // Clean up temporary directory
    [[NSFileManager defaultManager] removeItemAtPath:self.tempDir error:nil];
    [super tearDown];
}

#pragma mark - Argument Schema Validation Tests

// TEST163: Test argument schema validation succeeds with valid JSON matching schema
- (void)test163_argumentSchemaValidationSuccess {
    // Create argument with spec ID that has embedded schema in mediaDefs
    NSDictionary *schema = @{
        @"type": @"object",
        @"properties": @{
            @"name": @{@"type": @"string"},
            @"age": @{@"type": @"integer", @"minimum": @0}
        },
        @"required": @[@"name"]
    };

    // MediaDefs array with schema
    NSArray<NSDictionary *> *mediaDefs = @[
        @{
            @"urn": @"media:enc=utf8;record;user-data",
            @"media_type": @"application/json",
            @"profile_uri": @"https://example.com/schema/user-data",
            @"schema": schema
        }
    ];

    CSCapArg *argument = [CSCapArg argWithMediaUrn:@"media:enc=utf8;record;user-data"
                                             name:@"argument"
                                             required:YES
                                              sources:@[[CSArgSource cliFlagSource:@"--user"]]
                                       argDescription:@"User data object"
                                         defaultValue:nil];

    // Valid data that matches schema
    NSDictionary *validData = @{
        @"name": @"John Doe",
        @"age": @25
    };

    NSError *error = nil;
    BOOL result = [self.validator validateArgument:argument withValue:validData registry:registryWithSpecs(mediaDefs) error:&error];

    XCTAssertTrue(result, @"Validation should succeed for valid data");
    XCTAssertNil(error, @"Error should be nil for valid data");
}

// TEST164: Test argument schema validation fails with JSON missing required fields
- (void)test164_argumentSchemaValidationFailure {
    // Create argument with spec ID that has embedded schema in mediaDefs
    NSDictionary *schema = @{
        @"type": @"object",
        @"properties": @{
            @"name": @{@"type": @"string"},
            @"age": @{@"type": @"integer", @"minimum": @0}
        },
        @"required": @[@"name"]
    };

    NSArray<NSDictionary *> *mediaDefs = @[
        @{
            @"urn": @"media:enc=utf8;record;user-data",
            @"media_type": @"application/json",
            @"profile_uri": @"https://example.com/schema/user-data",
            @"schema": schema
        }
    ];

    CSCapArg *argument = [CSCapArg argWithMediaUrn:@"media:enc=utf8;record;user-data"
                                             name:@"argument"
                                             required:YES
                                              sources:@[[CSArgSource cliFlagSource:@"--user"]]
                                       argDescription:@"User data object"
                                         defaultValue:nil];

    // Invalid data - missing required field
    NSDictionary *invalidData = @{
        @"age": @25
    };

    NSError *error = nil;
    BOOL result = [self.validator validateArgument:argument withValue:invalidData registry:registryWithSpecs(mediaDefs) error:&error];

    XCTAssertFalse(result, @"Validation should fail for invalid data");
    XCTAssertNotNil(error, @"Error should be present for invalid data");
    XCTAssertTrue([error isKindOfClass:[CSSchemaValidationError class]], @"Should be schema validation error");

    CSSchemaValidationError *schemaError = (CSSchemaValidationError *)error;
    XCTAssertEqual(schemaError.schemaErrorType, CSSchemaValidationErrorTypeMediaValidation);
    XCTAssertEqualObjects(schemaError.argumentName, @"media:enc=utf8;record;user-data");
}

// Obj-C specific: unresolved spec ID fails hard during schema validation
- (void)test6358_ArgumentValidationWithUnknownSpecFails {
    // Create argument with non-existent spec ID
    CSCapArg *argument = [CSCapArg argWithMediaUrn:@"unknown:spec.v1"
                                             name:@"argument"
                                             required:YES
                                              sources:@[[CSArgSource cliFlagSource:@"--data"]]
                                       argDescription:@"Some data"
                                         defaultValue:nil];

    NSDictionary *data = @{@"test": @"value"};

    NSError *error = nil;
    BOOL result = [self.validator validateArgument:argument withValue:data registry:registryWithSpecs(@[]) error:&error];

    XCTAssertFalse(result, @"Validation should fail for unresolvable spec ID");
    XCTAssertNotNil(error, @"Error should be present");
    // The validator should fail hard when spec ID cannot be resolved
}

// Obj-C specific: Non-structured argument skips schema validation
- (void)test6362_NonStructuredArgumentSkipsSchemaValidation {
    // Create string argument (no schema validation expected for non-structured types)
    // Media URNs must be defined in mediaDefs (no built-in resolution)
    NSArray<NSDictionary *> *mediaDefs = @[
        @{
            @"urn": CSMediaString,
            @"media_type": @"text/plain",
            @"profile_uri": @"https://capdag.com/schema/string"
        }
    ];

    CSCapArg *argument = [CSCapArg argWithMediaUrn:CSMediaString
                                             name:@"argument"
                                             required:YES
                                              sources:@[[CSArgSource cliFlagSource:@"--name"]]
                                       argDescription:@"User name"
                                         defaultValue:nil];

    NSString *value = @"test";

    NSError *error = nil;
    BOOL result = [self.validator validateArgument:argument withValue:value registry:registryWithSpecs(mediaDefs) error:&error];

    XCTAssertTrue(result, @"Non-structured types should skip schema validation");
    XCTAssertNil(error, @"Error should be nil");
}

#pragma mark - Output Schema Validation Tests

// TEST165: Test output schema validation succeeds with valid JSON matching schema
- (void)test165_outputSchemaValidationSuccess {
    NSDictionary *schema = @{
        @"type": @"object",
        @"properties": @{
            @"result": @{@"type": @"string"},
            @"count": @{@"type": @"integer", @"minimum": @0},
            @"items": @{
                @"type": @"array",
                @"items": @{@"type": @"object"}
            }
        },
        @"required": @[@"result", @"count"]
    };

    NSArray<NSDictionary *> *mediaDefs = @[
        @{
            @"urn": @"media:enc=utf8;list;query-results",
            @"media_type": @"application/json",
            @"profile_uri": @"https://example.com/schema/query-results",
            @"schema": schema
        }
    ];

    CSCapOutput *output = [CSCapOutput outputWithMediaUrn:@"media:enc=utf8;list;query-results"
                                         name:@"output"
                                         outputDescription:@"Query results"];

    // Valid output data
    NSDictionary *validData = @{
        @"result": @"success",
        @"count": @5,
        @"items": @[
            @{@"id": @1, @"name": @"item1"},
            @{@"id": @2, @"name": @"item2"}
        ]
    };

    NSError *error = nil;
    BOOL result = [self.validator validateOutput:output withValue:validData registry:registryWithSpecs(mediaDefs) error:&error];

    XCTAssertTrue(result, @"Output validation should succeed for valid data");
    XCTAssertNil(error, @"Error should be nil for valid data");
}

// TEST6366: Output with embedded schema validation failure
- (void)test6366_OutputWithEmbeddedSchemaValidationFailure {
    NSDictionary *schema = @{
        @"type": @"object",
        @"properties": @{
            @"result": @{@"type": @"string"},
            @"count": @{@"type": @"integer", @"minimum": @0}
        },
        @"required": @[@"result", @"count"]
    };

    NSArray<NSDictionary *> *mediaDefs = @[
        @{
            @"urn": @"media:enc=utf8;list;query-results",
            @"media_type": @"application/json",
            @"profile_uri": @"https://example.com/schema/query-results",
            @"schema": schema
        }
    ];

    CSCapOutput *output = [CSCapOutput outputWithMediaUrn:@"media:enc=utf8;list;query-results"
                                         name:@"output"
                                         outputDescription:@"Query results"];

    // Invalid data - negative count
    NSDictionary *invalidData = @{
        @"result": @"success",
        @"count": @(-1)
    };

    NSError *error = nil;
    BOOL result = [self.validator validateOutput:output withValue:invalidData registry:registryWithSpecs(mediaDefs) error:&error];

    XCTAssertFalse(result, @"Output validation should fail for invalid data");
    XCTAssertNotNil(error, @"Error should be present for invalid data");
    XCTAssertTrue([error isKindOfClass:[CSSchemaValidationError class]]);

    CSSchemaValidationError *schemaError = (CSSchemaValidationError *)error;
    XCTAssertEqual(schemaError.schemaErrorType, CSSchemaValidationErrorTypeOutputValidation);
}

#pragma mark - Integration with CSCapValidator Tests

// TEST6370: Integration with input validation
- (void)test6370_IntegrationWithInputValidation {
    // Create cap with schema-enabled arguments
    // Use media:enc=utf8;record instead of media:object to indicate textable object data
    CSCapUrn *urn = [[[[[[CSCapUrnBuilder builder] inSpec:@"media:void"] outSpec:@"media:enc=utf8;record"] tag:@"op" value:@"process"] tag:@"target" value:@"user"] build:nil];

    NSDictionary *userSchema = @{
        @"type": @"object",
        @"properties": @{
            @"id": @{@"type": @"integer"},
            @"name": @{@"type": @"string"},
            @"email": @{@"type": @"string", @"pattern": @"^[^@]+@[^@]+\\.[^@]+$"}
        },
        @"required": @[@"id", @"name", @"email"]
    };

    NSArray<NSDictionary *> *mediaDefs = @[
        @{
            @"urn": @"media:enc=utf8;record;user",
            @"media_type": @"application/json",
            @"profile_uri": @"https://example.com/schema/user",
            @"schema": userSchema
        }
    ];

    CSCapArg *userArg = [CSCapArg argWithMediaUrn:@"media:enc=utf8;record;user"
                                            name:@"user"
                                            required:YES
                                             sources:@[[CSArgSource cliFlagSource:@"--user"]]
                                      argDescription:@"User object"
                                        defaultValue:nil];

    CSCap *cap = [CSCap capWithUrn:urn
                             title:@"Process User"
                           aliases:@[@"process-user"]
                       description:@"Process user data"
                     documentation:nil
                          metadata:@{}
                              args:@[userArg]
                            outputs:@[]
                      metadataJSON:nil];

    // Valid user data
    NSDictionary *validUser = @{
        @"id": @123,
        @"name": @"John Doe",
        @"email": @"john@example.com"
    };

    NSError *error = nil;
    BOOL result = [CSInputValidator validateArguments:@[validUser] cap:cap registry:registryWithSpecs(mediaDefs) error:&error];

    XCTAssertTrue(result, @"Input validation should succeed with valid schema data");
    XCTAssertNil(error, @"Error should be nil");

    // Invalid user data - bad email
    NSDictionary *invalidUser = @{
        @"id": @123,
        @"name": @"John Doe",
        @"email": @"invalid-email"
    };

    result = [CSInputValidator validateArguments:@[invalidUser] cap:cap registry:registryWithSpecs(mediaDefs) error:&error];

    XCTAssertFalse(result, @"Input validation should fail with invalid schema data");
    XCTAssertNotNil(error, @"Error should be present");
    XCTAssertTrue([error isKindOfClass:[CSValidationError class]]);

    CSValidationError *validationError = (CSValidationError *)error;
    XCTAssertEqual(validationError.validationType, CSValidationErrorTypeInvalidArgumentType);
    XCTAssertEqual(validationError.refusals.count, 1u, @"one refusal for the one definition: %@", error);
    XCTAssertEqualObjects(validationError.refusals.firstObject.mediaUrn, @"media:enc=utf8;record;user");
    XCTAssertNotNil(validationError.refusals.firstObject.schemaErrors, @"the schema refuses the value: %@", error);
}

// TEST6373: Integration with output validation
- (void)test6373_IntegrationWithOutputValidation {
    // Create cap with schema-enabled output
    // Use media:enc=utf8;record instead of media:object to indicate textable object data
    // The cap's out= is the output it is checked against: its main output (RULE21).
    CSCapUrn *urn = [[[[[[CSCapUrnBuilder builder] inSpec:@"media:void"] outSpec:@"media:enc=utf8;list;results-array"] tag:@"op" value:@"query"] tag:@"target" value:@"data"] build:nil];

    NSDictionary *resultSchema = @{
        @"type": @"array",
        @"items": @{
            @"type": @"object",
            @"properties": @{
                @"id": @{@"type": @"string"},
                @"value": @{@"type": @"number"}
            },
            @"required": @[@"id", @"value"]
        },
        @"minItems": @0
    };

    NSArray<NSDictionary *> *mediaDefs = @[
        @{
            @"urn": @"media:enc=utf8;list;results-array",
            @"media_type": @"application/json",
            @"profile_uri": @"https://example.com/schema/results-array",
            @"schema": resultSchema
        }
    ];

    CSCapOutput *output = [CSCapOutput outputWithMediaUrn:@"media:enc=utf8;list;results-array"
                                         name:@"output"
                                         outputDescription:@"Query results array"];

    CSCap *cap = [CSCap capWithUrn:urn
                             title:@"Query Data"
                           aliases:@[@"query-data"]
                       description:@"Query data"
                     documentation:nil
                          metadata:@{}
                              args:@[]
                            outputs:@[output]
                      metadataJSON:nil];

    // Valid output
    NSArray *validOutput = @[
        @{@"id": @"item1", @"value": @42.5},
        @{@"id": @"item2", @"value": @100.0}
    ];

    NSError *error = nil;
    BOOL result = [CSOutputValidator validateOutput:validOutput cap:cap registry:registryWithSpecs(mediaDefs) error:&error];

    XCTAssertTrue(result, @"Output validation should succeed with valid schema data");
    XCTAssertNil(error, @"Error should be nil");

    // Invalid output - missing required field
    NSArray *invalidOutput = @[
        @{@"id": @"item1"} // Missing 'value' field
    ];

    result = [CSOutputValidator validateOutput:invalidOutput cap:cap registry:registryWithSpecs(mediaDefs) error:&error];

    XCTAssertFalse(result, @"Output validation should fail with invalid schema data");
    XCTAssertNotNil(error, @"Error should be present");
    XCTAssertTrue([error isKindOfClass:[CSValidationError class]]);

    CSValidationError *validationError = (CSValidationError *)error;
    XCTAssertEqual(validationError.validationType, CSValidationErrorTypeInvalidOutputType);
    XCTAssertEqual(validationError.refusals.count, 1u, @"one refusal for the one definition: %@", error);
    XCTAssertNotNil(validationError.refusals.firstObject.schemaErrors, @"the schema refuses the value: %@", error);
}

#pragma mark - Complex Schema Validation Tests

// TEST6314: Complex nested schema validation
- (void)test6314_ComplexNestedSchema {
    NSDictionary *complexSchema = @{
        @"type": @"object",
        @"properties": @{
            @"metadata": @{
                @"type": @"object",
                @"properties": @{
                    @"version": @{@"type": @"string"},
                    @"timestamp": @{@"type": @"string"}
                },
                @"required": @[@"version"]
            },
            @"data": @{
                @"type": @"array",
                @"items": @{
                    @"type": @"object",
                    @"properties": @{
                        @"id": @{@"type": @"integer"},
                        @"tags": @{
                            @"type": @"array",
                            @"items": @{@"type": @"string"},
                            @"maxItems": @5
                        }
                    },
                    @"required": @[@"id"]
                }
            }
        },
        @"required": @[@"metadata", @"data"]
    };

    NSArray<NSDictionary *> *mediaDefs = @[
        @{
            @"urn": @"media:enc=utf8;record;payload",
            @"media_type": @"application/json",
            @"profile_uri": @"https://example.com/schema/payload",
            @"schema": complexSchema
        }
    ];

    CSCapArg *argument = [CSCapArg argWithMediaUrn:@"media:enc=utf8;record;payload"
                                             name:@"argument"
                                             required:YES
                                              sources:@[[CSArgSource cliFlagSource:@"--payload"]]
                                       argDescription:@"Complex payload"
                                         defaultValue:nil];

    // Valid complex data
    NSDictionary *validData = @{
        @"metadata": @{
            @"version": @"1.0",
            @"timestamp": @"2023-01-01T00:00:00Z"
        },
        @"data": @[
            @{
                @"id": @1,
                @"tags": @[@"important", @"processed"]
            },
            @{
                @"id": @2,
                @"tags": @[@"test"]
            }
        ]
    };

    NSError *error = nil;
    BOOL result = [self.validator validateArgument:argument withValue:validData registry:registryWithSpecs(mediaDefs) error:&error];

    XCTAssertTrue(result, @"Complex nested schema validation should succeed");
    XCTAssertNil(error, @"Error should be nil for valid complex data");

    // Invalid data - too many tags
    NSDictionary *invalidData = @{
        @"metadata": @{
            @"version": @"1.0"
        },
        @"data": @[
            @{
                @"id": @1,
                @"tags": @[@"tag1", @"tag2", @"tag3", @"tag4", @"tag5", @"tag6"] // Too many tags
            }
        ]
    };

    result = [self.validator validateArgument:argument withValue:invalidData registry:registryWithSpecs(mediaDefs) error:&error];

    XCTAssertFalse(result, @"Complex nested schema validation should fail for invalid data");
    XCTAssertNotNil(error, @"Error should be present for invalid complex data");
}

#pragma mark - Error Handling Tests

// TEST6378: Schema validation error details
- (void)test6378_SchemaValidationErrorDetails {
    NSDictionary *schema = @{
        @"type": @"object",
        @"properties": @{
            @"requiredString": @{@"type": @"string"},
            @"optionalNumber": @{@"type": @"number", @"minimum": @0}
        },
        @"required": @[@"requiredString"]
    };

    NSArray<NSDictionary *> *mediaDefs = @[
        @{
            @"urn": @"media:enc=utf8;record;test-arg",
            @"media_type": @"application/json",
            @"profile_uri": @"https://example.com/schema/test-arg",
            @"schema": schema
        }
    ];

    CSCapArg *argument = [CSCapArg argWithMediaUrn:@"media:enc=utf8;record;test-arg"
                                             name:@"argument"
                                             required:YES
                                              sources:@[[CSArgSource cliFlagSource:@"--test"]]
                                       argDescription:@"Test argument"
                                         defaultValue:nil];

    // Invalid data with multiple errors
    NSDictionary *invalidData = @{
        @"optionalNumber": @(-5) // Missing required string, negative number
    };

    NSError *error = nil;
    BOOL result = [self.validator validateArgument:argument withValue:invalidData registry:registryWithSpecs(mediaDefs) error:&error];

    XCTAssertFalse(result, @"Validation should fail");
    XCTAssertNotNil(error, @"Error should be present");
    XCTAssertTrue([error isKindOfClass:[CSSchemaValidationError class]]);

    CSSchemaValidationError *schemaError = (CSSchemaValidationError *)error;
    XCTAssertEqual(schemaError.schemaErrorType, CSSchemaValidationErrorTypeMediaValidation);
    XCTAssertEqualObjects(schemaError.argumentName, @"media:enc=utf8;record;test-arg");
    XCTAssertNotNil(schemaError.validationErrors);
    XCTAssertTrue(schemaError.validationErrors.count > 0, @"Should have validation error details");
}

#pragma mark - Built-in Spec ID Tests

// TEST6381: Builtin spec ids resolve
- (void)test6381_BuiltinSpecIdsResolve {
    // Media URNs must be defined in mediaDefs array (no built-in resolution)
    NSArray<NSDictionary *> *mediaDefs = @[
        @{
            @"urn": CSMediaString,
            @"media_type": @"text/plain",
            @"profile_uri": @"https://capdag.com/schema/string"
        },
        @{
            @"urn": CSMediaInteger,
            @"media_type": @"text/plain",
            @"profile_uri": @"https://capdag.com/schema/integer"
        },
        @{
            @"urn": CSMediaObject,
            @"media_type": @"application/json",
            @"profile_uri": @"https://capdag.com/schema/object"
        }
    ];

    CSCapArg *strArg = [CSCapArg argWithMediaUrn:CSMediaString
                                           name:@"str"
                                           required:YES
                                            sources:@[[CSArgSource cliFlagSource:@"--text"]]
                                     argDescription:@"Text input"
                                       defaultValue:nil];

    NSError *error = nil;
    BOOL result = [self.validator validateArgument:strArg withValue:@"hello" registry:registryWithSpecs(mediaDefs) error:&error];
    XCTAssertTrue(result, @"String spec should validate string");
    XCTAssertNil(error);

    CSCapArg *intArg = [CSCapArg argWithMediaUrn:CSMediaInteger
                                         name:@"int"
                                         required:YES
                                          sources:@[[CSArgSource cliFlagSource:@"--count"]]
                                   argDescription:@"Count value"
                                     defaultValue:nil];

    result = [self.validator validateArgument:intArg withValue:@42 registry:registryWithSpecs(mediaDefs) error:&error];
    XCTAssertTrue(result, @"Integer spec should validate integer");
    XCTAssertNil(error);

    CSCapArg *objArg = [CSCapArg argWithMediaUrn:CSMediaObject
                                        name:@"obj"
                                        required:YES
                                         sources:@[[CSArgSource cliFlagSource:@"--data"]]
                                  argDescription:@"JSON data"
                                    defaultValue:nil];

    result = [self.validator validateArgument:objArg withValue:@{@"key": @"value"} registry:registryWithSpecs(mediaDefs) error:&error];
    XCTAssertTrue(result, @"Object spec should validate object");
    XCTAssertNil(error);
}

#pragma mark - MediaDefs Without Schema Tests

// TEST6384: Media defs without schema skips validation
- (void)test6384_MediaDefsWithoutSchemaSkipsValidation {
    // Test that media definitions without schema skip schema validation
    NSArray<NSDictionary *> *mediaDefs = @[
        @{
            @"urn": @"media:enc=utf8;text-input",
            @"media_type": @"text/plain",
            @"profile_uri": @"https://example.com/schema/text-input"
        }
    ];

    CSCapArg *argument = [CSCapArg argWithMediaUrn:@"media:enc=utf8;text-input"
                                             name:@"argument"
                                             required:YES
                                              sources:@[[CSArgSource cliFlagSource:@"--input"]]
                                       argDescription:@"Text input"
                                         defaultValue:nil];

    // Spec without schema skips schema validation
    // (schema validation is skipped when no schema is present)
    NSError *error = nil;
    BOOL result = [self.validator validateArgument:argument withValue:@"hello world" registry:registryWithSpecs(mediaDefs) error:&error];
    XCTAssertTrue(result, @"Spec without schema should pass");
    XCTAssertNil(error);
}

#pragma mark - Performance Tests

// TEST6387: Schema validation performance
- (void)test6387_SchemaValidationPerformance {
    // Create a large schema
    NSDictionary *schema = @{
        @"type": @"array",
        @"items": @{
            @"type": @"object",
            @"properties": @{
                @"id": @{@"type": @"string"},
                @"value": @{@"type": @"number"},
                @"metadata": @{
                    @"type": @"object",
                    @"properties": @{
                        @"created": @{@"type": @"string"},
                        @"updated": @{@"type": @"string"}
                    }
                }
            },
            @"required": @[@"id", @"value"]
        }
    };

    NSArray<NSDictionary *> *mediaDefs = @[
        @{
            @"urn": @"media:enc=utf8;record;large-data",
            @"media_type": @"application/json",
            @"profile_uri": @"https://example.com/schema/large-data",
            @"schema": schema
        }
    ];

    CSCapArg *argument = [CSCapArg argWithMediaUrn:@"media:enc=utf8;record;large-data"
                                             name:@"argument"
                                             required:YES
                                              sources:@[[CSArgSource cliFlagSource:@"--data"]]
                                       argDescription:@"Large data set"
                                         defaultValue:nil];

    // Create large valid data set
    NSMutableArray *largeDataSet = [NSMutableArray array];
    for (NSInteger i = 0; i < 1000; i++) {
        [largeDataSet addObject:@{
            @"id": [NSString stringWithFormat:@"item_%ld", (long)i],
            @"value": @(i * 1.5),
            @"metadata": @{
                @"created": @"2023-01-01",
                @"updated": @"2023-01-01"
            }
        }];
    }

    [self measureBlock:^{
        NSError *error = nil;
        BOOL result = [self.validator validateArgument:argument withValue:largeDataSet registry:registryWithSpecs(mediaDefs) error:&error];
        XCTAssertTrue(result, @"Large data set validation should succeed");
    }];
}

#pragma mark - Cap Full Validation Tests

// TEST6390: Full cap validation with media defs
- (void)test6390_FullCapValidationWithMediaDefs {
    // Test complete cap validation flow with mediaDefs resolution
    // Use media:enc=utf8;record instead of media:object to indicate textable object data
    NSError *error = nil;
    // The cap's out= is its one output: the main output (RULE21).
    CSCapUrn *urn = [[[[[[CSCapUrnBuilder builder] inSpec:@"media:void"] outSpec:@"media:enc=utf8;record;transform-output"] tag:@"format" value:@"json"] tag:@"op" value:@"transform"] build:&error];
    XCTAssertNotNil(urn);

    NSDictionary *inputSchema = @{
        @"type": @"object",
        @"properties": @{
            @"source": @{@"type": @"string"},
            @"options": @{
                @"type": @"object",
                @"properties": @{
                    @"pretty": @{@"type": @"boolean"},
                    @"indent": @{@"type": @"integer", @"minimum": @0, @"maximum": @8}
                }
            }
        },
        @"required": @[@"source"]
    };

    NSDictionary *outputSchema = @{
        @"type": @"object",
        @"properties": @{
            @"result": @{@"type": @"string"},
            @"byteCount": @{@"type": @"integer", @"minimum": @0}
        },
        @"required": @[@"result"]
    };

    NSArray<NSDictionary *> *mediaDefs = @[
        @{
            @"urn": @"media:enc=utf8;record;transform-input",
            @"media_type": @"application/json",
            @"profile_uri": @"https://example.com/schema/transform-input",
            @"schema": inputSchema
        },
        @{
            @"urn": @"media:enc=utf8;record;transform-output",
            @"media_type": @"application/json",
            @"profile_uri": @"https://example.com/schema/transform-output",
            @"schema": outputSchema
        }
    ];

    CSCapArg *inputArg = [CSCapArg argWithMediaUrn:@"media:enc=utf8;record;transform-input"
                                             name:@"input"
                                             required:YES
                                              sources:@[[CSArgSource positionSource:0]]
                                       argDescription:@"Transformation input"
                                         defaultValue:nil];

    CSCapOutput *output = [CSCapOutput outputWithMediaUrn:@"media:enc=utf8;record;transform-output"
                                         name:@"output"
                                         outputDescription:@"Transformation result"];

    CSCap *cap = [CSCap capWithUrn:urn
                             title:@"Transform JSON"
                           aliases:@[@"transform-json"]
                       description:@"Transform JSON data"
                     documentation:nil
                          metadata:@{}
                              args:@[inputArg]
                            outputs:@[output]
                      metadataJSON:nil];

    // Validate cap itself
    BOOL capValid = [CSCapValidator validateCapDefinition:cap error:&error];
    XCTAssertTrue(capValid, @"Cap should be valid: %@", error);

    // Test valid input
    NSDictionary *validInput = @{
        @"source": @"{\"key\": \"value\"}",
        @"options": @{
            @"pretty": @YES,
            @"indent": @2
        }
    };

    BOOL inputValid = [CSInputValidator validateArguments:@[validInput] cap:cap registry:registryWithSpecs(mediaDefs) error:&error];
    XCTAssertTrue(inputValid, @"Valid input should pass: %@", error);

    // Test valid output
    NSDictionary *validOutputData = @{
        @"result": @"{\n  \"key\": \"value\"\n}",
        @"byteCount": @24
    };

    BOOL outputValid = [CSOutputValidator validateOutput:validOutputData cap:cap registry:registryWithSpecs(mediaDefs) error:&error];
    XCTAssertTrue(outputValid, @"Valid output should pass: %@", error);
}

// XV5 (no-inline-media-def-redefinition) tests removed: caps no
// longer carry inline `mediaDefs` arrays, so the situation the rule
// guarded against is structurally impossible.

#pragma mark - A media URN naming a set of values

// TEST7352: an argument whose type names a set of values is held to the
// definition of each shape: a value one of them takes passes, and one none
// takes is refused naming each definition. The schema validator holds it the
// same way.
- (void)test7352_anArgumentOfASetOfValuesIsHeldToAShapesDefinition {
    CSFabricRegistry *registry = sizeRegistry();
    NSError *error = nil;
    CSCapUrn *urn = [CSCapUrn fromString:@"cap:in=\"media:void\";measure;out=\"media:void\"" error:&error];
    XCTAssertNotNil(urn, @"%@", error);
    CSCap *cap = [CSCap capWithUrn:urn title:@"Measure" aliases:@[@"measure"]];
    CSCapArg *arg = [CSCapArg argWithMediaUrn:CSSizeUrn name:@"size" required:YES
                                      sources:@[[CSArgSource positionSource:0]]];
    [cap addArg:arg];

    for (NSString *taken in @[@"ab", @"abcdefghijk"]) {
        error = nil;
        XCTAssertTrue([CSInputValidator validateArguments:@[taken] cap:cap registry:registry error:&error],
                      @"'%@' is a value of one shape: %@", taken, error);
    }
    error = nil;
    XCTAssertFalse([CSInputValidator validateArguments:@[@"abcdef"] cap:cap registry:registry error:&error],
                   @"a value of neither shape is refused");
    XCTAssertTrue([error isKindOfClass:[CSValidationError class]], @"%@", error);
    XCTAssertEqual(((CSValidationError *)error).validationType, CSValidationErrorTypeInvalidArgumentType, @"%@", error);
    XCTAssertEqual(((CSValidationError *)error).refusals.count, 2u, @"one refusal for each definition: %@", error);
    XCTAssertTrue([error.localizedDescription containsString:CSSmallUrn] &&
                  [error.localizedDescription containsString:CSLargeUrn],
                  @"each definition is named: %@", error.localizedDescription);

    CSJSONSchemaValidator *schemas = [CSJSONSchemaValidator validator];
    for (NSString *taken in @[@"ab", @"abcdefghijk"]) {
        error = nil;
        XCTAssertTrue([schemas validateArgument:arg withValue:taken registry:registry error:&error],
                      @"'%@' matches one shape's schema: %@", taken, error);
    }
    error = nil;
    XCTAssertFalse([schemas validateArgument:arg withValue:@"abcdef" registry:registry error:&error],
                   @"a value no shape's schema takes is refused");
    XCTAssertTrue([error.localizedDescription containsString:CSSmallUrn] &&
                  [error.localizedDescription containsString:CSLargeUrn],
                  @"each definition is named: %@", error.localizedDescription);
}

// TEST7353: an output whose type names a set of values is held to the
// definition of each shape, as an argument is.
- (void)test7353_anOutputOfASetOfValuesIsHeldToAShapesDefinition {
    CSFabricRegistry *registry = sizeRegistry();
    NSError *error = nil;
    CSCapUrn *urn = [CSCapUrn fromString:[NSString stringWithFormat:@"cap:in=\"media:void\";measure;out=\"%@\"", CSSizeUrn]
                                   error:&error];
    XCTAssertNotNil(urn, @"%@", error);
    CSCap *cap = [CSCap capWithUrn:urn title:@"Measure" aliases:@[@"measure"]];
    CSCapOutput *output = [CSCapOutput outputWithMediaUrn:CSSizeUrn name:@"size" outputDescription:@"The size"];
    [cap addOutput:output];
    XCTAssertNotNil([cap mainOutput], @"the output is the cap's out=");

    for (NSString *taken in @[@"ab", @"abcdefghijk"]) {
        error = nil;
        XCTAssertTrue([CSOutputValidator validateOutput:taken cap:cap registry:registry error:&error],
                      @"'%@' is a value of one shape: %@", taken, error);
    }
    error = nil;
    XCTAssertFalse([CSOutputValidator validateOutput:@"abcdef" cap:cap registry:registry error:&error],
                   @"a value of neither shape is refused");
    XCTAssertTrue([error isKindOfClass:[CSValidationError class]], @"%@", error);
    XCTAssertEqual(((CSValidationError *)error).validationType, CSValidationErrorTypeInvalidOutputType, @"%@", error);
    XCTAssertTrue([error.localizedDescription containsString:CSSmallUrn] &&
                  [error.localizedDescription containsString:CSLargeUrn],
                  @"each definition is named: %@", error.localizedDescription);

    CSJSONSchemaValidator *schemas = [CSJSONSchemaValidator validator];
    for (NSString *taken in @[@"ab", @"abcdefghijk"]) {
        error = nil;
        XCTAssertTrue([schemas validateOutput:output withValue:taken registry:registry error:&error],
                      @"'%@' matches one shape's schema: %@", taken, error);
    }
    error = nil;
    XCTAssertFalse([schemas validateOutput:output withValue:@"abcdef" registry:registry error:&error],
                   @"a value no shape's schema takes is refused");
    XCTAssertTrue([error.localizedDescription containsString:CSSmallUrn] &&
                  [error.localizedDescription containsString:CSLargeUrn],
                  @"each definition is named: %@", error.localizedDescription);
}

// TEST7356: a media definition's profile URL is no rule: a definition naming
// a profile and declaring neither a schema nor validation keys takes every
// value, a string under a URL ending /schema/integer among them, as an
// argument's value and as an output. capdag-objc fetches nothing from it.
- (void)test7356_aProfileUrlIsNoRuleAndNothingIsFetched {
    NSString *count = @"media:count;numeric";
    CSFabricRegistry *registry = registryWithSpecs(@[
        @{@"urn": count, @"media_type": @"application/json", @"title": @"Count",
          @"profile_uri": @"https://capdag.com/schema/integer"},
    ]);
    NSError *error = nil;
    CSCapUrn *urn = [CSCapUrn fromString:[NSString stringWithFormat:@"cap:in=\"media:void\";count;out=\"%@\"", count]
                                   error:&error];
    XCTAssertNotNil(urn, @"%@", error);
    CSCap *cap = [CSCap capWithUrn:urn title:@"Count" aliases:@[@"count"]];
    [cap addArg:[CSCapArg argWithMediaUrn:count name:@"count" required:YES
                                  sources:@[[CSArgSource positionSource:0]]]];
    [cap addOutput:[CSCapOutput outputWithMediaUrn:count name:@"count" outputDescription:@"The count"]];

    for (id value in @[@"twelve", @2.5, @{@"n": @1}, @12]) {
        error = nil;
        XCTAssertTrue([CSInputValidator validateArguments:@[value] cap:cap registry:registry error:&error],
                      @"%@ is an argument value: %@", value, error);
        error = nil;
        XCTAssertTrue([CSOutputValidator validateOutput:value cap:cap registry:registry error:&error],
                      @"%@ is an output: %@", value, error);
    }
}

// TEST8517: every definition a media URN resolves to is judged: a definition
// whose validation pattern does not compile fails the call as a malformed cap
// schema naming it, even when another definition takes the value.
- (void)test8517_aMalformedRuleOfAnyShapeIsTheCapsError {
    CSFabricRegistry *registry = registryWithSpecs(@[
        @{@"urn": CSSmallUrn, @"media_type": @"text/plain", @"title": @"Small",
          @"validation": @{@"max_length": @3}},
        @{@"urn": CSLargeUrn, @"media_type": @"text/plain", @"title": @"Large",
          @"validation": @{@"pattern": @"(unclosed"}},
    ]);
    NSError *error = nil;
    CSCapUrn *urn = [CSCapUrn fromString:@"cap:in=\"media:void\";measure;out=\"media:void\"" error:&error];
    XCTAssertNotNil(urn, @"%@", error);
    CSCap *cap = [CSCap capWithUrn:urn title:@"Measure" aliases:@[@"measure"]];
    [cap addArg:[CSCapArg argWithMediaUrn:CSSizeUrn name:@"size" required:YES
                                  sources:@[[CSArgSource positionSource:0]]]];

    XCTAssertFalse([CSInputValidator validateArguments:@[@"ab"] cap:cap registry:registry error:&error],
                   @"the small definition takes 'ab', and the large one's pattern is still judged");
    XCTAssertTrue([error isKindOfClass:[CSValidationError class]], @"%@", error);
    XCTAssertEqual(((CSValidationError *)error).validationType, CSValidationErrorTypeInvalidCapSchema, @"%@", error);
    XCTAssertTrue([error.localizedDescription containsString:@"(unclosed"] &&
                  [error.localizedDescription containsString:CSLargeUrn],
                  @"the pattern and its definition are named: %@", error.localizedDescription);
}

@end
