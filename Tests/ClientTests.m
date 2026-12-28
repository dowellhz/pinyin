#import "Client.h"
#import "Layout.h"
#import <Carbon/Carbon.h>

// Simulate the two IMKTextInput operations used by the real controller.
@interface Document : NSObject
@property(nonatomic, copy) NSString *marked;
@property(nonatomic, copy) NSString *text;
@property(nonatomic) NSUInteger insertCalls;
@property(nonatomic) NSUInteger setMarkedCalls;
@property(nonatomic) NSUInteger markedRangeCalls;
@property(nonatomic) NSUInteger turnMutations;
@property(nonatomic, weak) Session *reentrantSession;
@end
@implementation Document
- (NSRange)markedRange {
    ++_markedRangeCalls;
    return self.marked.length ? NSMakeRange(self.text.length, self.marked.length) : NSMakeRange(NSNotFound, 0);
}
- (void)insertText:(NSString *)text replacementRange:(NSRange)range {
    assert(range.location == NSNotFound && text.length > 0);
    ++_insertCalls;
    ++_turnMutations;
    assert(_turnMutations == 1);
    self.marked = @"";
    self.text = [self.text stringByAppendingString:text];
    if (_reentrantSession) [_reentrantSession finishIn:(id<IMKTextInput>)self];
}
- (void)setMarkedText:(NSString *)text selectionRange:(NSRange)selection replacementRange:(NSRange)range {
    assert(range.location == NSNotFound);
    assert(selection.location + selection.length <= text.length);
    ++_setMarkedCalls;
    ++_turnMutations;
    assert(_turnMutations == 1);
    self.marked = text;
    if (_reentrantSession) [_reentrantSession finishIn:(id<IMKTextInput>)self];
}
@end

static void deliver(Session *session, Document *doc) {
    doc.turnMutations = 0;
    [session deliverTo:(id<IMKTextInput>)doc];
    assert(doc.turnMutations <= 1);
}

static void type(Session *session, Document *doc, NSString *keys) {
    for (NSUInteger i=0; i < keys.length; ++i) {
        NSString *text = [keys substringWithRange:NSMakeRange(i,1)];
        if ([session key:0 characters:text flags:0])
            deliver(session, doc);
        else
            doc.text = [doc.text stringByAppendingString:text];
    }
}

static void checkComposition(Engine *engine) {
    Document *doc = [Document new];
    doc.text = @"原文";
    id<IMKTextInput> client = (id<IMKTextInput>)doc;
    Session *s = [[Session alloc] initWithEngine:engine];
    type(s, doc, @"nhsj");
    assert([doc.text isEqual:@"原文"] && [doc.marked isEqual:@"nhsj"]);
    type(s, doc, @" ");
    assert([doc.text isEqual:@"原文你好世界"] && !doc.marked.length);
    type(s, doc, @"ni'hao");
    NSInteger index = 0;
    for (Candidate *item in s.items) {
        if ([item.text isEqual:@"你"]) break;
        index++;
    }
    assert([s choose:index]);
    deliver(s, doc);
    assert([doc.text isEqual:@"原文你好世界"] && [doc.marked isEqual:@"你hao"]);
    type(s, doc, @"!");
    assert([doc.text isEqual:@"原文你好世界你好！"] && !doc.marked.length);
    type(s, doc, @"12.5 14:00");
    assert([doc.text hasSuffix:@"12.5 14:00"]);
    type(s, doc, @"a");
    assert([s key:kVK_Delete characters:@"" flags:0]);
    deliver(s, doc);
    assert(!doc.marked.length && [doc.text hasSuffix:@"14:00"]);
    type(s, doc, @"shijie");
    NSUInteger navMarkedCalls = doc.setMarkedCalls;
    assert([s key:kVK_RightArrow characters:@"" flags:0]);
    deliver(s, doc);
    assert([s key:kVK_DownArrow characters:@"" flags:0]);
    deliver(s, doc);
    assert([s turnPage:1]);
    deliver(s, doc);
    assert([s key:kVK_Escape characters:@"" flags:0]);
    deliver(s, doc);
    assert(doc.setMarkedCalls == navMarkedCalls);
    assert([s key:kVK_Escape characters:@"" flags:0]);
    deliver(s, doc);
    assert(!doc.marked.length && [doc.text hasSuffix:@"14:00"]);
    type(s, doc, @"hello");
    doc.turnMutations = 0;
    [s finishIn:client];
    doc.turnMutations = 0;
    [s finishIn:client];
    assert([doc.text hasSuffix:@"14:00hello"] && !doc.marked.length);
    type(s, doc, @"shi");
    [s turnPage:1];
    NSString *secondPage = s.items[PageSize].text;
    type(s, doc, @"1");
    assert([doc.text hasSuffix:secondPage]);
    type(s, doc, [@"" stringByPaddingToLength:MaxInput withString:@"a" startingAtIndex:0]);
    NSString *before = doc.text;
    type(s, doc, @"b");
    assert([doc.text isEqual:before] && doc.marked.length > 1 && [doc.marked hasSuffix:@"b"]);
    assert([s key:kVK_Escape characters:@"" flags:0]);
    deliver(s, doc);
    assert(doc.text.length > before.length && !doc.marked.length && !s.clientMarked);
    // Re-entrant finishIn: from a synchronous IMK client callback must never double-commit.
    doc.reentrantSession = s;
    NSString *reentrantBefore = doc.text;
    type(s, doc, @"nihao ");
    assert([doc.text isEqual:[reentrantBefore stringByAppendingString:@"你好"]] && !doc.marked.length);
    doc.reentrantSession = nil;
    // Direct punctuation when idle (no active markedText) must NOT query markedRange or emit empty setMarkedText!
    s.learning = [[LearnedWords alloc] initWithPath:@":memory:"];
    NSUInteger prevSetMarked = doc.setMarkedCalls;
    NSUInteger prevMarkedRange = doc.markedRangeCalls;
    type(s, doc, @",");
    assert([doc.text hasSuffix:@"，"]);
    assert(doc.setMarkedCalls == prevSetMarked && doc.markedRangeCalls == prevMarkedRange);
}

static void checkLayout(void) {
    CGFloat widths[GridSize] = {1500,500,170,17,34,30,40,30};
    NSRect screen = NSMakeRect(-1000, 20, 980, 720);
    for (NSInteger i = 0; i < 3; ++i) {
        CandidateLayout layout = positionCandidates(screen, NSMakeRect(-28,22,1,20), widths, i*PageSize, 18, 80, NO);
        assert(NSContainsRect(screen, layout.frame));
        assert(NSMinY(layout.frame) > 42);
        assert(layout.count == (i == 2 ? 2 : PageSize));
        assert(layout.canGoBack == (i > 0) && layout.canGoForward == (i < 2));
        for (NSInteger j = 0; j < layout.count; ++j) {
            NSRect box = layout.choices[j];
            assert(NSWidth(box) >= 45 && NSMaxX(box) <= NSWidth(layout.frame));
            assert(choiceAtPoint(layout, NSMakePoint(NSMidX(box),20)) == j);
        }
        assert(choiceAtPoint(layout, NSMakePoint(NSMidX(layout.previous),20)) ==
               (layout.canGoBack ? PreviousPage : NSNotFound));
        assert(choiceAtPoint(layout, NSMakePoint(NSMidX(layout.next),20)) ==
               (layout.canGoForward ? NextPage : NSNotFound));
    }
    CandidateLayout grid = positionCandidates(screen,NSMakeRect(-35,37,1,19),widths,0,26,80,YES);
    assert(grid.count == 24 && grid.canGoForward && NSContainsRect(screen,grid.frame));
    for (int j = 0; j < GridSize; ++j)
        assert(choiceAtPoint(grid,NSMakePoint(NSMidX(grid.choices[j]),NSMidY(grid.choices[j]))) == j);
    CandidateLayout page = positionCandidates(screen,NSMakeRect(-600,700,1,20), widths, 0, 2, 0, NO);
    assert(NSMaxY(page.frame) < 700 && NSContainsRect(screen, page.frame));
    assert(!page.canGoBack && !page.canGoForward);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        assert(argc == 2);
        Engine *engine = [[Engine alloc] initWithPath:@(argv[1])];
        assert(engine);
        checkComposition(engine);
        checkLayout();
        puts("Client composition, paging and screen geometry OK");
    }
}
