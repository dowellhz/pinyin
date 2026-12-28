#import "Client.h"
#import <Carbon/Carbon.h>

// A document with a movable cursor. The learner gets a marked range, never text.
@interface Field : NSObject
@property(nonatomic) NSUInteger cursor;
@property(nonatomic,copy) NSString *marked;
@end
@implementation Field
- (NSRange)markedRange { return NSMakeRange(self.cursor,self.marked.length); }
- (void)insertText:(NSString *)text replacementRange:(NSRange)range {
    assert(range.location == NSNotFound);
    self.marked = @"";
    self.cursor += text.length;
}
- (void)setMarkedText:(NSString *)text selectionRange:(NSRange)selection replacementRange:(NSRange)range {
    assert(range.location == NSNotFound && selection.location == text.length);
    self.marked = text;
}
@end

static void type(Session *s, Field *doc, NSString *text) {
    for (NSUInteger i=0; i<text.length; ++i) {
        assert([s key:0 characters:[text substringWithRange:NSMakeRange(i,1)] flags:0]);
        [s deliverTo:(id<IMKTextInput>)doc];
    }
}

static void pick(Session *s, Field *doc, NSString *word) {
    NSUInteger index = [[s.items valueForKey:@"text"] indexOfObject:word];
    assert(index != NSNotFound && [s choose:index]);
    [s deliverTo:(id<IMKTextInput>)doc];
}

static NSArray *words(Session *s, Engine *e, NSString *key) {
    return [[s.learning rank:[e lookup:key] input:key] valueForKey:@"text"];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        assert(argc == 2);
        NSString *file = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        Engine *e = [[Engine alloc] initWithPath:@(argv[1])];
        Session *s = [[Session alloc] initWithEngine:e];
        s.learning = [[LearnedWords alloc] initWithPath:file];
        assert(s.learning);
        Field *doc = [Field new];
        type(s,doc,@"linshan");
        assert([s key:kVK_Tab characters:@"\t" flags:0]);
        pick(s,doc,@"琳");
        assert([doc.marked isEqual:@"琳shan"] && doc.cursor == 0);
        assert(![s.learning rank:@[] input:@"linshan"].count);
        assert(![s.learning rank:@[] input:@"lin"].count);
        assert([s key:kVK_Escape characters:@"" flags:0]);
        [s deliverTo:(id<IMKTextInput>)doc];
        assert(!doc.marked.length && doc.cursor == 0);
        type(s,doc,@"linshan");
        assert([s key:kVK_Tab characters:@"\t" flags:0]);
        NSUInteger linSlot = [[s.items valueForKey:@"text"] indexOfObject:@"琳"];
        assert(linSlot != NSNotFound && linSlot < PageSize);
        type(s,doc,[NSString stringWithFormat:@"%lu", (unsigned long)(linSlot + 1)]);
        NSUInteger shanSlot = [[s.items valueForKey:@"text"] indexOfObject:@"珊"];
        assert(shanSlot != NSNotFound && shanSlot < PageSize);
        type(s,doc,[NSString stringWithFormat:@"%lu", (unsigned long)(shanSlot + 1)]);
        assert([s.commit isEqual:@"琳珊"] && !doc.marked.length && doc.cursor == 2);
        assert([words(s,e,@"linshan")[1] isEqual:@"琳珊"]);
        assert(![s.learning rank:@[] input:@"shan"].count);
        [s clear];
        type(s,doc,@"shenming2");
        assert([s.commit isEqual:@"生命"]);
        type(s,doc,@"shenming2");
        assert([words(s,e,@"shenming")[0] isEqual:@"生命"]);
        [s clear];
        assert([s.learning erase]);
        type(s, doc, @"shi"); pick(s, doc, @"事");
        assert([words(s,e,@"shi")[1] isEqual:@"事"]);
        type(s, doc, @"shi"); pick(s, doc, @"事");
        assert([words(s,e,@"shi")[0] isEqual:@"事"]);
        [s clear];
        for (int i = 0; i < 2; ++i) {
            type(s,doc,@"lin"); pick(s,doc,@"琳");
            type(s,doc,@"shan"); pick(s,doc,@"珊");
            NSArray *list = words(s,e,@"linshan");
            assert([list[i==0 ? 1 : 0] isEqual:@"琳珊"]);
            [s clear];
        }
        s.learning = nil;
        s.learning = [[LearnedWords alloc] initWithPath:file];
        type(s,doc,@"linshan ");
        assert([s.commit isEqual:@"琳珊"]);
        s.learning.paused = YES;
        assert([words(s,e,@"shi")[0] isEqual:@"是"]);
        type(s,doc,@"shi"); pick(s,doc,@"时");
        s.learning.paused = NO;
        assert([words(s,e,@"shi")[0] isEqual:@"事"]);
        assert([s.learning erase]);
        assert([words(s,e,@"shi")[0] isEqual:@"是"]);
        for (int i=0; i < 2; ++i) {
            type(s,doc,@"lin"); pick(s,doc,@"琳");
            doc.cursor += 4;
            type(s,doc,@"shan"); pick(s,doc,@"珊");
            [s clear];
        }
        assert([[s.learning rank:@[] input:@"linshan"] count] == 0);
        assert([s.learning erase]);
        type(s,doc,@"lin'shan"); pick(s,doc,@"琳"); pick(s,doc,@"珊");
        assert([[[s.learning rank:@[] input:@"linshan"] firstObject].text isEqual:@"琳珊"]);
        [s clear];
        type(s,doc,@"hello");
        assert([s key:kVK_Return characters:@"" flags:0]);
        [s deliverTo:(id<IMKTextInput>)doc];
        assert(![s.learning rank:@[] input:@"hello"].count);
        [s.learning record:@{@"bad":@"hello",@"toolong":@"一二三四五六七"}];
        assert(![s.learning rank:@[] input:@"bad"].count);
        assert(![s.learning rank:@[] input:@"toolong"].count);
        s.learning = nil;
        assert([NSFileManager.defaultManager removeItemAtPath:file error:nil]);
        puts("Frequency, phrase joins, persistence, pause, erase and cursor boundaries OK");
    }
}
