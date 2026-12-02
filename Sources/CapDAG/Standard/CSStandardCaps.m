//
//  CSStandardCaps.m
//  CapDAG
//
//  Standard capability URN constants
//

#import "CSStandardCaps.h"

// MARK: - Standard Cap URN Constants

/**
 * Identity capability — the categorical identity morphism.
 * MANDATORY in every capset.
 * Accepts any media type as input and outputs the same media type.
 * Canonical URN: cap:effect=none
 */
NSString * const CSCapIdentity = @"cap:effect=none";

/**
 * Discard capability — the terminal morphism.
 * Standard, but NOT mandatory.
 * Accepts any media type as input and produces void output.
 * Canonical URN: cap:out=media:void (default in=media: and default
 * effect=declared are omitted in canonical form).
 */
NSString * const CSCapDiscard = @"cap:out=media:void";

/**
 * Adapter selection capability — content inspection for file type detection.
 * Standard, NOT mandatory. Its output is optional: a cartridge with nothing to
 * claim gives no answer. Every cartridge gets a default implementation that
 * ends with an empty END (no claim). Cartridges that inspect file content
 * override it with a handler that answers {"media_urns": [...]}, naming at
 * least one claim, when it has one.
 */
NSString * const CSCapAdapterSelection = @"cap:in=\"media:\";out=\"media:adapter-selection;enc=utf8;fmt=json;record\"";
