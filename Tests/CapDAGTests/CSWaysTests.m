//
//  CSWaysTests.m
//  CapDAGTests
//
//  Which ways are offered first. Mirrors Rust planner/ways.rs.
//

#import <XCTest/XCTest.h>
#import "CapDAG.h"

static NSString *const kPdf = @"media:document;ext=pdf";
static NSString *const kText = @"media:enc=utf8;ext=txt;text=prose";
static NSString *const kProse = @"media:enc=utf8;text=prose";
static NSString *const kPng = @"media:ext=png;image";
static NSString *const kCsv = @"media:enc=utf8;ext=csv;fmt=csv;list;record";
static NSString *const kRecords = @"media:enc=utf8;fmt=csv;list;record";
static NSString *const kPlain = @"media:enc=utf8";
static NSString *const kYaml = @"media:enc=utf8;ext=yaml;fmt=yaml";

@interface CSWaysTests : XCTestCase
@end

@implementation CSWaysTests

/// A step of the capability named `name`, given what is in hand (`here`).
static CSStrandStep *CSWaysTestStep(NSString *name, NSString *here) {
    NSDictionary<NSString *, NSArray *> *caps = @{
        @"extract": @[kPdf, kText, @NO, @YES],
        @"join": @[kProse, kText, @YES, @NO],
        @"summarize": @[kProse, kText, @NO, @NO],
        @"pictures": @[kPdf, kPng, @NO, @YES],
        @"read": @[kPng, kText, @NO, @NO],
        @"convert": @[kRecords, kYaml, @NO, @NO],
        @"wrap": @[kPlain, kYaml, @NO, @NO],
        @"merge": @[kRecords, kYaml, @YES, @NO],
    };
    NSArray *cap = caps[name];
    CSStrandStep *step = [[CSStrandStep alloc] init];
    step.stepType = CSStrandStepTypeCap;
    step.capUrn = [NSString stringWithFormat:@"cap:in=\"%@\";%@;out=\"%@\"", cap[0], name, cap[1]];
    step.fromSpec = here;
    step.toSpec = cap[1];
    step.inputIsSequence = [cap[2] boolValue];
    step.outputIsSequence = [cap[3] boolValue];
    return step;
}

/// The ways that take each of `chains` from `source`.
- (CSWays *)waysFrom:(NSString *)source many:(BOOL)many chains:(NSArray<NSArray<NSString *> *> *)chains {
    CSWays *ways = [[CSWays alloc] initWithCaps:@[] many:many];
    for (NSArray<NSString *> *chain in chains) {
        NSMutableArray<CSStrandStep *> *steps = [NSMutableArray array];
        NSString *here = source;
        for (NSString *name in chain) {
            [steps addObject:CSWaysTestStep(name, here)];
            here = steps.lastObject.toSpec;
        }
        CSStrand *route = [[CSStrand alloc] init];
        route.sourceMediaUrn = source;
        route.targetMediaUrn = here;
        route.steps = steps;
        [ways addRoute:route];
    }
    return ways;
}

// TEST2360: of the ways from a PDF to a text, the whole text comes first, then
// the text of each page, then the summary of the whole; the summary of each
// page and what takes more work are less direct, and nothing found is lost. One
// that cannot run here is offered nowhere.
- (void)test2360_the_whole_text_of_a_pdf_is_offered_first {
    CSWays *ways = [self waysFrom:kPdf many:NO chains:@[
        @[@"extract", @"join"],
        @[@"extract"],
        @[@"extract", @"join", @"summarize"],
        @[@"extract", @"summarize"],
        @[@"pictures", @"read", @"join"],
        @[@"pictures", @"read"],
    ]];
    CSArrangedWays *placed = [ways arrangeWithHosted:@[@YES, @YES, @YES, @YES, @YES, @YES]];
    XCTAssertEqualObjects(placed.first, (@[@0, @1, @2]));
    XCTAssertEqualObjects([placed offered], (@[@0, @1, @2, @3, @4, @5]));
    XCTAssertEqual(placed.leftOut.count, 0u);
    XCTAssertNil(placed.taken);

    placed = [ways arrangeWithHosted:@[@NO, @YES, @YES, @YES, @YES, @YES]];
    XCTAssertEqualObjects(placed.leftOut, @[@0]);
    XCTAssertFalse([[placed offered] containsObject:@0]);
}

// TEST2361: one CSV is read as a CSV before it is read as plain text, and
// converted before it is merged with nothing; several CSVs are merged and
// converted alike. A plain reading is offered first only where no closer one
// can run here.
- (void)test2361_one_file_is_read_closely_and_merged_with_nothing_last {
    NSArray *chains = @[@[@"merge"], @[@"wrap"], @[@"convert"]];
    CSWays *one = [self waysFrom:kCsv many:NO chains:chains];
    CSArrangedWays *placed = [one arrangeWithHosted:@[@YES, @YES, @YES]];
    XCTAssertEqualObjects(placed.first, @[@2]);
    XCTAssertEqualObjects(placed.more, (@[@0, @1]));
    placed = [[self waysFrom:kCsv many:YES chains:chains] arrangeWithHosted:@[@YES, @YES, @YES]];
    XCTAssertEqualObjects(placed.first, (@[@0, @2]));
    XCTAssertEqualObjects(placed.more, @[@1]);
    placed = [one arrangeWithHosted:@[@NO, @YES, @NO]];
    XCTAssertEqualObjects(placed.first, @[@1]);
    XCTAssertEqualObjects(placed.taken, @1);
}

// TEST2362: what a way gives of several files is said of its results: one for
// each file, several for each, or one of all of them.
- (void)test2362_what_a_way_gives_of_several_files {
    CSWays *documents = [self waysFrom:kPdf many:YES chains:@[
        @[@"extract", @"join"], @[@"extract"], @[@"extract", @"join", @"join"],
    ]];
    CSWayResult *(^at)(NSUInteger) = ^CSWayResult *(NSUInteger place) { return [documents resultOfWayAt:place]; };
    XCTAssertTrue(at(0).each && at(0).parts == 0 && at(0).joined);
    XCTAssertTrue(at(1).each && at(1).parts == 1 && !at(1).joined);
    XCTAssertTrue(!at(2).each && at(2).parts == 0 && at(2).joined);
    CSWayResult *merged = [[self waysFrom:kCsv many:YES chains:@[@[@"merge"]]] resultOfWayAt:0];
    XCTAssertTrue(!merged.each && merged.parts == 0 && !merged.joined);
}

@end
