#import "AssistantBar.h"
#import <Carbon/Carbon.h>

@interface FakeWriter : WritingTask
@property(nonatomic,copy) NSString *provider;
@property(nonatomic,copy) NSString *input;
@property(nonatomic,copy) NSString *action;
@property(nonatomic,copy) WritingResult reply;
@property(nonatomic) BOOL cancelled;
@end
@implementation FakeWriter
- (void)start:(NSString *)provider instruction:(NSString *)action text:(NSString *)text reply:(WritingResult)reply {
    self.provider=provider; self.input=text; self.action=action; self.reply=reply;
}
- (void)cancel { self.cancelled=YES; }
@end

@interface MockClient : NSObject
@property(nonatomic, copy) NSString *selected;
@property(nonatomic, copy) NSString *inserted;
@property(nonatomic) NSInteger reads;
@end
@implementation MockClient
- (NSRange)selectedRange { return NSMakeRange(7, self.selected.length); }
- (NSAttributedString *)attributedSubstringFromRange:(NSRange)range {
    assert(NSEqualRanges(range, self.selectedRange));
    self.reads++;
    return [[NSAttributedString alloc] initWithString:self.selected];
}
- (void)insertText:(NSString *)text replacementRange:(NSRange)range {
    assert(range.location == NSNotFound);
    self.inserted = text;
}
@end

int main(void) {
    @autoreleasepool {
        MockClient *doc = [MockClient new];
        id<IMKTextInput> client = (id<IMKTextInput>)doc;
        NSString *sample = @"编译失败：C++ &folder=/tmp/foo?\n #test 100% 😃";
        __block NSString *bundle = nil;
        __block NSURL *draft = nil;
        __block NSInteger opens = 0, copies = 0;
        OpenDraft receive = ^(NSString *app, NSURL *url) {
            bundle = app;
            draft = url;
            opens++;
        };
        ReadClipboard clipboard = ^NSString *{ copies++; return @"剪贴板文本"; };
        doc.selected = sample;
        NSArray *urls = @[@"codex://threads/new", @"claude://claude.ai/new", @"claude://code/new"];
        for (int i = 0; i < 3; i++) {
            AssistantBar *bar = [[AssistantBar alloc] initWithClipboard:NO];
            assert(!bar.closed && bar.items.count == 14);
            assert([bar navigate:kVK_RightArrow characters:@""] && bar.selection == 1);
            assert([bar navigate:0 characters:@"="] && bar.pageStart == PageSize);
            assert([bar navigate:0 characters:@"-"] && bar.pageStart == 0);
            assert(doc.reads == i && opens == i && !copies);
            [bar activate:i client:client clipboard:clipboard open:receive];
            assert(bar.closed && opens == i+1 && doc.reads == i+1 && !copies);
            assert([bundle isEqual:(i ? @"com.anthropic.claudefordesktop" : @"com.openai.codex")]);
            NSURLComponents *parts = [NSURLComponents componentsWithURL:draft resolvingAgainstBaseURL:NO];
            assert(parts.queryItems.count == 1);
            assert([parts.queryItems[0].name isEqual:(i ? @"q" : @"prompt")]);
            assert([parts.queryItems[0].value isEqual:sample]);
            assert(![draft.absoluteString containsString:@"+"]);
            parts.query = nil;
            assert([parts.string isEqual:urls[i]]);
            [bar activate:0 client:client clipboard:clipboard open:receive];
            assert(opens == i+1);
        }
        AssistantBar *bar = [[AssistantBar alloc] initWithClipboard:YES];
        assert(!copies && bar.items.count == 7);
        [bar activate:1 client:client clipboard:clipboard open:receive];
        assert(opens == 4 && copies == 1 && doc.reads == 3);
        assert([draft.absoluteString.stringByRemovingPercentEncoding hasSuffix:@"?q=剪贴板文本"]);
        bar = [[AssistantBar alloc] initWithClipboard:NO];
        [bar activate:8 client:client clipboard:clipboard open:receive];
        assert(!bar.closed && bar.items.count == 3 && !doc.inserted && doc.reads == 3);
        [bar activate:2 client:client clipboard:clipboard open:receive];
        assert(opens == 5 && [draft.absoluteString.stringByRemovingPercentEncoding containsString:@"根因"]);
        doc.selected = [@"" stringByPaddingToLength:4001 withString:@"a" startingAtIndex:0];
        bar = [[AssistantBar alloc] initWithClipboard:NO];
        [bar activate:0 client:client clipboard:clipboard open:receive];
        assert(bar.closed && bar.items.count == 1 && opens == 5 && doc.reads == 4);
        bar = [[AssistantBar alloc] initWithClipboard:NO];
        [bar activate:3 client:client clipboard:clipboard open:receive];
        assert(!doc.inserted);
        doc.selected = @"";
        for (int i = 3; i < 13; ++i) {
            if (i>=5 && i<8) continue;
            bar = [[AssistantBar alloc] initWithClipboard:NO];
            [bar activate:i client:client clipboard:clipboard open:receive];
            assert(doc.inserted.length && ![doc.inserted containsString:@"\n"]);
            if (i == 3) assert([doc.inserted isEqual:@"codex resume --last"]);
            if (i == 4) assert([doc.inserted isEqual:@"claude -c"]);
            doc.inserted = nil;
        }
        assert(opens == 5 && copies == 1);
        doc.selected=@"请修改";
        for (NSInteger i=5; i<=8; ++i) {
            bar=[[AssistantBar alloc] initWithClipboard:NO];
            FakeWriter *writer=[FakeWriter new];
            bar.writer=writer;
            NSInteger reads=doc.reads;
            [bar activate:i==8 ? 13 : i client:client clipboard:clipboard open:receive];
            assert(!writer.input && doc.reads==reads && bar.items.count==3);
            [bar activate:i%2 client:client clipboard:clipboard open:receive];
            assert([writer.input isEqual:doc.selected] && writer.action.length && !doc.inserted);
            assert([writer.provider isEqual:i%2 ? @"Claude" : @"Codex"]);
            writer.reply(@"新内容",nil);
            assert([bar.previewText isEqual:@"新内容"] && !doc.inserted && bar.items.count==3);
            if (i==6) doc.selected=@"已改变";
            [bar activate:0 client:client clipboard:clipboard open:receive];
            if (i==6) assert(!doc.inserted && bar.closed);
            else assert([doc.inserted isEqual:@"新内容"]);
            doc.inserted=nil;
        }
        bar=[[AssistantBar alloc] initWithClipboard:YES];
        FakeWriter *writer=[FakeWriter new];
        bar.writer=writer;
        [bar activate:4 client:client clipboard:clipboard open:receive];
        assert(!writer.input && copies==1);
        [bar activate:0 client:client clipboard:clipboard open:receive];
        assert(copies==2 && [writer.input isEqual:@"剪贴板文本"]);
        [bar cancel];
        writer.reply(@"过期结果",nil);
        assert(writer.cancelled && !bar.previewText && !doc.inserted);
        puts("Offline drafts, writing actions, consent, preview, changed selections and cancellation OK");
    }
}
