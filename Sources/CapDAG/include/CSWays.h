//
//  CSWays.h
//  Which of the routes a planner found are offered first.
//
//  The planner finds many ways to make what is asked. Whoever offers them to a
//  person puts them in the one order the proved model decides
//  (formal/CapDAG/Offer: arrange): the plain ways first, the first of them the
//  one recommended; the less direct ones after them; and apart, those that
//  cannot run on this machine. This reads what the model asks of each route
//  from its steps, and decides nothing itself.
//
//  Mirrors Rust: planner::ways. This library plans routes and no machines, so
//  a way is a CSStrand here.
//

#import <Foundation/Foundation.h>
#import "CSCap.h"
#import "CSPlanBuilder.h"

NS_ASSUME_NONNULL_BEGIN

/// What a way gives: what stands at its end.
@interface CSWayResult : NSObject
/// One for each input, not one made of all of them.
@property (nonatomic, assign, readonly) BOOL each;
/// How many sequences steps gave, one inside another, it holds.
@property (nonatomic, assign, readonly) NSUInteger parts;
/// Whether a join of parts led to it.
@property (nonatomic, assign, readonly) BOOL joined;
@end

/// Where each way is put, by its place among those added.
@interface CSArrangedWays : NSObject
/// Listed at once, the recommended one first.
@property (nonatomic, copy, readonly) NSArray<NSNumber *> *first;
/// Less direct.
@property (nonatomic, copy, readonly) NSArray<NSNumber *> *more;
/// Not to be run on this machine.
@property (nonatomic, copy, readonly) NSArray<NSNumber *> *leftOut;
/// The only way there is, when it makes something of what it is given: it may
/// be taken without asking. Nil when there is none.
@property (nonatomic, strong, readonly, nullable) NSNumber *taken;
/// The ways offered, in the order they are offered.
- (NSArray<NSNumber *> *)offered;
@end

/// The routes that make one thing, as they are put in order: added in the
/// planner's order, then arranged.
@interface CSWays : NSObject

/// No ways yet. `caps`: the fabric's capabilities, whose abstract ones say
/// which steps are cases of one action. `many`: the ways are given several
/// inputs.
- (instancetype)initWithCaps:(NSArray<CSCap *> *)caps many:(BOOL)many NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// Add a route, after those the planner gave before it. Its place is how many
/// were added before it.
- (NSUInteger)addRoute:(CSStrand *)route;

/// What the way at `place` gives.
- (CSWayResult *)resultOfWayAt:(NSUInteger)place;

/// Put the ways in order. `hosted` says of each, in the order they were added,
/// whether every cartridge it needs is on this machine or has a build for it.
- (CSArrangedWays *)arrangeWithHosted:(NSArray<NSNumber *> *)hosted;

@end

NS_ASSUME_NONNULL_END
