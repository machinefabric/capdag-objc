//
//  CSResponseWrapper.m
//  Response wrapper for unified cartridge output handling with validation
//
//  NOTE: Validation now uses mediaDef -> spec ID resolution.
//

#import "CSResponseWrapper.h"
#import "CSMediaDef.h"
#import "CSFabricRegistry.h"

@interface CSResponseWrapper ()
@property (nonatomic, strong) NSData *rawBytes;
@property (nonatomic, assign) CSResponseContentType contentType;
@end

@implementation CSResponseWrapper

+ (instancetype)responseWithData:(NSData *)data {
    // Try to detect content type from data
    CSResponseContentType type = CSResponseContentTypeText;

    // Check if it's valid JSON
    NSError *jsonError = nil;
    [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonError];
    if (!jsonError) {
        type = CSResponseContentTypeJson;
    } else {
        // Check if it's valid UTF-8 text
        NSString *testString = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (!testString) {
            type = CSResponseContentTypeBinary;
        }
    }

    CSResponseWrapper *wrapper = [[CSResponseWrapper alloc] init];
    wrapper.rawBytes = [data copy];
    wrapper.contentType = type;
    return wrapper;
}

+ (instancetype)jsonResponseWithData:(NSData *)data {
    CSResponseWrapper *wrapper = [[CSResponseWrapper alloc] init];
    wrapper.rawBytes = [data copy];
    wrapper.contentType = CSResponseContentTypeJson;
    return wrapper;
}

+ (instancetype)textResponseWithData:(NSData *)data {
    CSResponseWrapper *wrapper = [[CSResponseWrapper alloc] init];
    wrapper.rawBytes = [data copy];
    wrapper.contentType = CSResponseContentTypeText;
    return wrapper;
}

+ (instancetype)binaryResponseWithData:(NSData *)data {
    CSResponseWrapper *wrapper = [[CSResponseWrapper alloc] init];
    wrapper.rawBytes = [data copy];
    wrapper.contentType = CSResponseContentTypeBinary;
    return wrapper;
}

- (NSString * _Nullable)asStringWithError:(NSError * _Nullable * _Nullable)error {
    NSString *result = [[NSString alloc] initWithData:self.rawBytes encoding:NSUTF8StringEncoding];
    if (!result && error) {
        *error = [NSError errorWithDomain:@"CSResponseWrapper"
                                     code:1001
                                 userInfo:@{NSLocalizedDescriptionKey: @"Failed to convert response data to UTF-8 string"}];
    }
    return result;
}

- (NSData *)asBytes {
    return self.rawBytes;
}

- (NSUInteger)size {
    return self.rawBytes.length;
}

- (BOOL)validateAgainstCap:(CSCap *)cap
                  registry:(CSFabricRegistry *)registry
                     error:(NSError * _Nullable * _Nullable)error {
    // A response is the cap's main output; a cap that declares none (out=
    // media:void) has nothing to hold it to.
    CSCapOutput *output = [cap mainOutput];
    if (!output || !output.mediaUrn) {
        // No main output, validation passes
        return YES;
    }

    // The output's media URN resolves to the definition of each shape of its
    // base; the response is the output's when it is a value of some one of
    // them.
    NSError *resolveError = nil;
    NSArray<CSMediaDef *> *definitions = CSResolveMediaUrn(output.mediaUrn, registry, &resolveError);
    if (!definitions) {
        // FAIL HARD on an unresolvable media URN
        if (error) {
            NSString *message = [NSString stringWithFormat:@"Cannot resolve the media URN '%@' of the output: %@",
                               output.mediaUrn, resolveError.localizedDescription];
            *error = [NSError errorWithDomain:@"CSResponseWrapper"
                                         code:1004
                                     userInfo:@{NSLocalizedDescriptionKey: message,
                                                NSUnderlyingErrorKey: resolveError}];
        }
        return NO;
    }

    // For binary outputs, check type compatibility: binary data is a value of
    // a definition that declares no encoding (a media is text-representable
    // iff it carries enc=; otherwise it is bytes).
    if (self.contentType == CSResponseContentTypeBinary) {
        for (CSMediaDef *definition in definitions) {
            if (!CSMediaUrnHasEncoding(definition.mediaUrn)) {
                return YES;
            }
        }
        if (error) {
            NSString *message = [NSString stringWithFormat:@"Cap %@ expects %@ output but received binary data",
                               [cap urnString], output.mediaUrn];
            *error = [NSError errorWithDomain:@"CSResponseWrapper"
                                         code:1002
                                     userInfo:@{NSLocalizedDescriptionKey: message}];
        }
        return NO;
    }

    // For text/JSON outputs, validate the content
    NSError *stringError = nil;
    NSString *text = [self asStringWithError:&stringError];
    if (stringError) {
        if (error) *error = stringError;
        return NO;
    }

    if (self.contentType == CSResponseContentTypeJson) {
        // Parse as JSON and validate structure
        NSError *jsonError = nil;
        id jsonObject = [NSJSONSerialization JSONObjectWithData:self.rawBytes options:0 error:&jsonError];
        if (jsonError) {
            if (error) {
                NSString *message = [NSString stringWithFormat:@"Output is not valid JSON for cap %@: %@",
                                   [cap urnString], jsonError.localizedDescription];
                *error = [NSError errorWithDomain:@"CSResponseWrapper"
                                             code:1003
                                         userInfo:@{NSLocalizedDescriptionKey: message}];
            }
            return NO;
        }
    }

    return YES;
}

- (NSString *)getContentTypeString {
    switch (self.contentType) {
        case CSResponseContentTypeJson:
            return @"application/json";
        case CSResponseContentTypeText:
            return @"text/plain";
        case CSResponseContentTypeBinary:
            return @"application/octet-stream";
    }
}

/// Checks if the response matches the expected output type based on the cap's output spec.
/// Returns error if the output spec cannot be resolved - no fallbacks.
- (BOOL)matchesOutputTypeForCap:(CSCap *)cap
                       registry:(CSFabricRegistry *)registry
                          error:(NSError **)error {
    CSCapOutput *outputDef = [cap mainOutput];
    if (!outputDef || !outputDef.mediaUrn) {
        if (error) {
            NSString *message = [NSString stringWithFormat:@"Cap '%@' has no main output", [cap urnString]];
            *error = [NSError errorWithDomain:@"CSResponseWrapper"
                                         code:1005
                                     userInfo:@{NSLocalizedDescriptionKey: message}];
        }
        return NO;
    }

    // The output's media URN resolves to the definition of each shape of its
    // base; the response matches when it matches some one of them. Fail hard
    // when the URN cannot be resolved.
    NSError *resolveError = nil;
    NSArray<CSMediaDef *> *definitions = CSResolveMediaUrn(outputDef.mediaUrn, registry, &resolveError);
    if (!definitions) {
        if (error) {
            NSString *message = [NSString stringWithFormat:@"Failed to resolve the media URN '%@' of the output of cap '%@': %@",
                               outputDef.mediaUrn, [cap urnString], resolveError.localizedDescription];
            *error = [NSError errorWithDomain:@"CSResponseWrapper"
                                         code:1006
                                     userInfo:@{NSLocalizedDescriptionKey: message,
                                                NSUnderlyingErrorKey: resolveError}];
        }
        return NO;
    }

    for (CSMediaDef *definition in definitions) {
        BOOL matches = NO;
        switch (self.contentType) {
            case CSResponseContentTypeJson:
                // JSON response matches outputs with record marker (internal key-value structure) or json tag
                matches = [definition isRecord] || [definition isJSON];
                break;

            case CSResponseContentTypeText:
                // Text response matches text-representable (enc=) outputs that are
                // opaque (no internal structure)
                matches = CSMediaUrnHasEncoding(definition.mediaUrn) && [definition isOpaque];
                break;

            case CSResponseContentTypeBinary:
                // Binary response matches non-text-representable (no enc=) outputs
                matches = !CSMediaUrnHasEncoding(definition.mediaUrn);
                break;
        }
        if (matches) return YES;
    }
    return NO;
}

@end
