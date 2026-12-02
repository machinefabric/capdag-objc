//
//  CSStandardCaps.h
//  CapDAG
//
//  Standard capability URN constants
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// MARK: - Standard Cap URN Constants

/**
 * Identity capability — the categorical identity morphism.
 * MANDATORY in every capset.
 * Accepts any media type as input and outputs the same media type.
 * URN: cap:effect=none
 */
extern NSString * const CSCapIdentity;

/**
 * Discard capability — the terminal morphism.
 * Standard, but NOT mandatory.
 * Accepts any media type as input and produces void output.
 * The capdag lib MAY provide a default implementation; cartridges may override.
 * URN: cap:out=media:void
 */
extern NSString * const CSCapDiscard;

/**
 * Adapter selection capability — content inspection for file type detection.
 * Standard, NOT mandatory. Its output is optional: a cartridge with nothing to
 * claim gives no answer. Every cartridge gets a default implementation that
 * ends with an empty END (no claim). Cartridges that inspect file content
 * override it with a handler that answers {"media_urns": [...]}, naming at
 * least one claim, when it has one.
 * URN: cap:in="media:";out="media:adapter-selection;enc=utf8;fmt=json;record"
 */
extern NSString * const CSCapAdapterSelection;

NS_ASSUME_NONNULL_END
