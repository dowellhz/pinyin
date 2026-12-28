#import "Client.h"
#import <Carbon/Carbon.h>

@interface TestEditor : NSObject
@property(nonatomic) NSUInteger cursor;
@property(nonatomic,copy) NSString *marked;
@property(nonatomic,copy) NSAttributedString *markedAttr;
@property(nonatomic) NSRange selection;
@end
@implementation TestEditor
- (NSRange)markedRange { return NSMakeRange(self.cursor,self.marked.length); }
- (NSRange)selectedRange { return NSMakeRange(self.cursor,0); }
- (void)insertText:(NSString *)text replacementRange:(NSRange)range {
    assert(range.location==NSNotFound && text.length);
    self.marked=@"";
    self.markedAttr=nil;
    self.cursor+=text.length;
}
- (void)setMarkedText:(id)rawText selectionRange:(NSRange)selection replacementRange:(NSRange)range {
    NSString *text = [rawText isKindOfClass:NSAttributedString.class] ? [(NSAttributedString *)rawText string] : rawText;
    assert(range.location==NSNotFound && NSMaxRange(selection)<=text.length);
    self.marked=text;
    self.markedAttr=[rawText isKindOfClass:NSAttributedString.class] ? [(NSAttributedString *)rawText copy] : nil;
    self.selection=selection;
}
@end

static BOOL press(Session *s,TestEditor *doc,NSUInteger key,NSString *characters,NSEventModifierFlags flags) {
    id<IMKTextInput> client=(id)doc;
    [s prepareContextIn:client];
    if (![s key:key characters:characters flags:flags]) return NO;
    [s deliverTo:client];
    return YES;
}

static void type(Session *s,TestEditor *doc,NSString *keys) {
    for (NSUInteger i=0;i<keys.length;i++)
        assert(press(s,doc,0,[keys substringWithRange:NSMakeRange(i,1)],0));
}

static void personalization(Engine *engine,NSString *path) {
    LearnedWords *db=[[LearnedWords alloc] initWithPath:path];
    assert(db);
    for (int i=0;i<6;i++) {
        [db record:@{@"sdxx":@"深度学习"} code:@"sdxx" application:@"code" previous:@"研究"];
        if (i<3) [db record:@{@"sdxx":@"收到谢谢"} code:@"sdxx" application:@"chat" previous:@"已经"];
        if (i<2) [db record:@{@"sdxx":@"深度学习"} code:@"sdxx" application:@"chat" previous:@"研究"];
    }
    NSArray *items=[engine lookup:@"sdxx"];
    assert([[db rank:items input:@"sdxx" application:@"chat" previous:nil].firstObject.text isEqual:@"收到谢谢"]);
    assert([[db rank:items input:@"sdxx" application:@"chat" previous:@"研究"].firstObject.text isEqual:@"深度学习"]);
    assert([[db rank:items input:@"sdxx" application:@"code" previous:nil].firstObject.text isEqual:@"深度学习"]);
    // Repeated choices following the same word retain priority.
    assert([[db rank:items input:@"sdxx" application:@"chat" previous:@"研究" strongContext:YES].firstObject.text isEqual:@"深度学习"]);
    assert([[db predictionAfter:@"研究" application:@"chat"] isEqual:@"深度学习"]);
    assert(![db predictionAfter:@"已经" application:@"code"]);
    Session *s=[[Session alloc] initWithEngine:engine];
    s.application=@"chat";
    s.learning=db;
    TestEditor *doc=[TestEditor new];
    type(s,doc,@"yanjiu sdxx");
    assert([s.items.firstObject.text isEqual:@"深度学习"]);
    [s clear];
    type(s,doc,@"yanjiu ");
    doc.cursor++;
    type(s,doc,@"sdxx");
    assert([s.items.firstObject.text isEqual:@"收到谢谢"]);
    assert([s manage:1 action:WordPin]);
    assert([s.items.firstObject.text isEqual:@"深度学习"] && !s.commit);
    s.learning=[[LearnedWords alloc] initWithPath:path];
    assert([[s.learning rank:items input:@"sdxx" application:@"chat" previous:nil].firstObject.text isEqual:@"深度学习"]);
    assert([s manage:0 action:WordLower] && [s.items.firstObject.text isEqual:@"收到谢谢"]);
    assert(![s.learning predictionAfter:@"研究" application:@"chat"]);
    NSUInteger lower=[[s.items valueForKey:@"text"] indexOfObject:@"深度学习"];
    assert(lower!=NSNotFound && lower>0 && [s manage:lower action:WordDefault]);
    assert([[s.learning predictionAfter:@"研究" application:@"chat"] isEqual:@"深度学习"]);
    NSUInteger restored=[[s.items valueForKey:@"text"] indexOfObject:@"深度学习"];
    assert(restored!=NSNotFound && [s manage:restored action:WordForget]);
    assert(![s.learning predictionAfter:@"研究" application:@"chat"]);
    assert(![[[s.learning rank:@[] input:@"sdxx"] valueForKey:@"text"] containsObject:@"深度学习"]);
    assert([s manage:1 action:WordPin]);
    s.learning.paused=YES;
    assert(![s manage:0 action:WordForget] && ![s.learning predictionAfter:@"已经" application:@"chat"]);
    assert([s.learning rank:items input:@"sdxx"]==items);
    s.learning.paused=NO;
    assert([s.learning erase]);
    assert(![s.learning rank:@[] input:@"sdxx"].count && ![s.learning predictionAfter:@"已经" application:@"chat"]);
    [s.learning record:@{@"linshan":@"琳珊"}];
    assert([s.learning setPreference:WordLower code:@"linshan" word:@"琳珊"]);
    assert([[s.learning rank:@[] input:@"linshan"].firstObject.text isEqual:@"琳珊"]);
    assert([s.learning setPreference:WordForget code:@"linshan" word:@"琳珊"]);
    assert(![s.learning rank:@[] input:@"linshan"].count);
}

static void predictions(Engine *engine) {
    Session *s=[[Session alloc] initWithEngine:engine];
    s.application=@"test";
    s.learning=[[LearnedWords alloc] initWithPath:@":memory:"];
    TestEditor *doc=[TestEditor new];
    type(s,doc,@"mafanni ");
    assert(!s.predicting && !press(s,doc,kVK_Tab,@"\t",0));
    s.predictionsEnabled=YES;
    type(s,doc,@"mafanni ");
    assert(s.predicting && !s.raw.length && !doc.marked.length);
    assert(press(s,doc,kVK_Tab,@"\t",0) && [s.commit isEqual:@"帮我看一下"] && !s.predicting);
    type(s,doc,@"mafanni ");
    assert(!press(s,doc,18,@"1",0) && !s.predicting);
    type(s,doc,@"mafanni ");
    doc.cursor=0;
    assert(!press(s,doc,kVK_Tab,@"\t",0) && !s.predicting);
    type(s,doc,@"mafanni ");
    assert(press(s,doc,kVK_Escape,@"",0) && !s.predicting && !s.commit);
    for (int i=0;i<2;i++) { [s clear]; type(s,doc,@"mafanni nihao "); }
    [s clear];
    type(s,doc,@"mafanni ");
    assert(s.predicting && [s.items.firstObject.text isEqual:@"你好"]);
    s.application=@"other";
    assert(!s.predicting && !press(s,doc,kVK_Tab,@"\t",0));
    s.learning.paused=YES;
    type(s,doc,@"mafanni ");
    assert(!s.predicting);
}

static void revision(Engine *engine) {
    Session *s=[[Session alloc] initWithEngine:engine];
    TestEditor *doc=[TestEditor new];
    type(s,doc,@"nihaoshijie");
    assert(press(s,doc,kVK_Tab,@"\t",NSEventModifierFlagShift));
    assert([doc.marked isEqual:@"你好世界"] && NSEqualRanges(doc.selection,NSMakeRange(3,1)));
    assert([[doc.markedAttr attribute:NSUnderlineStyleAttributeName atIndex:3 effectiveRange:NULL] integerValue] == NSUnderlineStyleThick);
    assert([[doc.markedAttr attribute:NSUnderlineStyleAttributeName atIndex:0 effectiveRange:NULL] integerValue] == NSUnderlineStyleSingle);
    assert(press(s,doc,kVK_LeftArrow,@"",0) && doc.selection.location==2);
    type(s,doc,@"1");
    assert([doc.marked isEqual:@"你好是界"] && doc.cursor==0);
    assert(press(s,doc,kVK_Escape,@"",0) && [doc.marked isEqual:@"nihaoshijie"]);
    assert(press(s,doc,kVK_Tab,@"\t",NSEventModifierFlagShift));
    assert(press(s,doc,kVK_LeftArrow,@"",0));
    assert([s choose:[[s.items valueForKey:@"text"] indexOfObject:@"视"]]);
    type(s,doc,@" ");
    assert([s.commit isEqual:@"你好视界"] && doc.cursor==4 && !doc.marked.length);
}

static void vocabulary(Engine *engine,NSString *path) {
    NSURL *file=[NSURL fileURLWithPath:path];
    NSError *error=nil;
    NSString *contents=@"# terms\n轻拼助手\tqing pin zhu shou\t30\n轻拼驻守\tqing pin zhu shou\t1\n";
    assert([contents writeToURL:file atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    assert([engine loadVocabulary:file error:&error] && engine.vocabularyCount==2);
    assert([[engine lookup:@"qpzs"].firstObject.text isEqual:@"轻拼助手"]);
    assert([[engine lookup:@"qingpinzhushou"].firstObject.text isEqual:@"轻拼助手"]);
    assert([engine lookup:@"qingpinzhushou"].firstObject.customWord);
    assert(![engine lookup:@"nihao"].firstObject.customWord);
    assert([@"错误\tcuo\n" writeToURL:file atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    assert(![engine loadVocabulary:file error:&error] && error && engine.vocabularyCount==2);
    assert([[engine lookup:@"qpzs"].firstObject.text isEqual:@"轻拼助手"]);
    assert([@"" writeToURL:file atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    assert([engine loadVocabulary:file error:nil] && !engine.vocabularyCount);
    assert(![[engine lookup:@"qpzs"].firstObject.text isEqual:@"轻拼助手"]);
}

int main(int argc,char **argv) {
    @autoreleasepool {
        assert(argc==2);
        Engine *engine=[[Engine alloc] initWithPath:@(argv[1])];
        NSString *file=[NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        personalization(engine,file);
        assert([NSFileManager.defaultManager removeItemAtPath:file error:nil]);
        predictions(engine);
        revision(engine);
        vocabulary(engine,file);
        assert([NSFileManager.defaultManager removeItemAtPath:file error:nil]);
        puts("App and word context, preferences, prediction, revision and vocabulary reload OK");
    }
}
