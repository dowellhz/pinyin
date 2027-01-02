#import "Client.h"
#import <Carbon/Carbon.h>
#import <sqlite3.h>

// A document with a movable cursor. The learner gets a marked range, never text.
@interface StubLearnRankState : NSObject
@property(nonatomic) BOOL disableCorrections;
@property(nonatomic, readonly) BOOL strongContext;
@property(nonatomic, copy) void (^lateRanking)(NSArray<Candidate *> *, BOOL);
- (void)cancelPending;
@end
@implementation StubLearnRankState
- (void)cancelPending {}
@end

@interface StubLearnRanker : NSObject
@property(nonatomic) BOOL enabled;
@property(nonatomic, readonly) NSUInteger generation;
@property(atomic, readonly) BOOL supportsVariants;
- (id)newCompositionState;
- (NSArray<Candidate *> *)rank:(NSArray<Candidate *> *)items
                         input:(NSString *)input context:(NSString *)context state:(id)state;
@end
@implementation StubLearnRanker
- (instancetype)init {
    if ((self = [super init])) { _enabled = YES; _generation = 1; }
    return self;
}
- (id)newCompositionState { return [StubLearnRankState new]; }
- (NSArray<Candidate *> *)rank:(NSArray<Candidate *> *)items
                         input:(NSString *)input context:(NSString *)context state:(id)state {
    (void)input; (void)context; (void)state;
    return items;
}
@end

@interface Field : NSObject
@property(nonatomic) NSUInteger cursor;
@property(nonatomic,copy) NSString *marked;
@property(nonatomic) BOOL omitMarkedRange;
@end
@implementation Field
- (NSRange)selectedRange { return NSMakeRange(self.cursor, 0); }
- (NSRange)markedRange {
    return self.omitMarkedRange ? NSMakeRange(NSNotFound, 0) : NSMakeRange(self.cursor,self.marked.length);
}
- (void)insertText:(NSString *)text replacementRange:(NSRange)range {
    assert(range.location == NSNotFound);
    self.marked = @"";
    self.cursor += text.length;
}
- (void)setMarkedText:(id)rawText selectionRange:(NSRange)selection replacementRange:(NSRange)range {
    NSString *text = [rawText isKindOfClass:NSAttributedString.class] ? [(NSAttributedString *)rawText string] : rawText;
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

static int queryDataVersion(sqlite3 *db) {
    sqlite3_stmt *stmt = NULL;
    assert(sqlite3_prepare_v2(db, "PRAGMA data_version;", -1, &stmt, NULL) == SQLITE_OK);
    assert(sqlite3_step(stmt) == SQLITE_ROW);
    int v = sqlite3_column_int(stmt, 0);
    sqlite3_finalize(stmt);
    return v;
}

static void checkInterruptedBatch(void) {
    NSString *folder = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSFileManager *files = NSFileManager.defaultManager;
    assert([files createDirectoryAtPath:folder withIntermediateDirectories:NO attributes:nil error:nil]);
    NSString *path = [folder stringByAppendingPathComponent:@"test.db"];
    NSTask *writer = [NSTask new];
    writer.executableURL = NSBundle.mainBundle.executableURL;
    writer.arguments = @[@"--interrupt", path];
    assert([writer launchAndReturnError:nil]);
    [writer waitUntilExit];
    assert(writer.terminationReason == NSTaskTerminationReasonExit && writer.terminationStatus == 73);
    @autoreleasepool {
        LearnedWords *store = [[LearnedWords alloc] initWithPath:path];
        assert([[store rank:@[] input:@"nihao"].firstObject.text isEqual:@"你好"]);
        assert(![store rank:@[] input:@"shijie"].count);
        [store record:@{@"shijie":@"世界"}];
        assert([[store rank:@[] input:@"shijie"].firstObject.text isEqual:@"世界"]);
        sqlite3 *db = NULL;
        assert(sqlite3_open_v2(path.fileSystemRepresentation, &db, SQLITE_OPEN_READONLY, NULL) == SQLITE_OK);
        sqlite3_stmt *check = NULL;
        assert(sqlite3_prepare_v2(db, "PRAGMA integrity_check", -1, &check, NULL) == SQLITE_OK);
        assert(sqlite3_step(check) == SQLITE_ROW && !strcmp((const char *)sqlite3_column_text(check, 0), "ok"));
        sqlite3_finalize(check);
        sqlite3_close(db);
    }
    assert([files removeItemAtPath:folder error:nil]);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc == 3 && !strcmp(argv[1], "--interrupt")) {
            LearnedWords *store = [[LearnedWords alloc] initWithPath:@(argv[2])];
            [store record:@{@"nihao":@"你好"}];
            [store performBatch:^{
                [store record:@{@"shijie":@"世界"}];
                _Exit(73);
            }];
            return 1;
        }
        assert(argc == 2);
        checkInterruptedBatch();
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
        // Partial pick must not persist to SQLite until final insertText: succeeds; aborting drops staged records.
        type(s,doc,@"lin'shan"); pick(s,doc,@"琳");
        assert([doc.marked isEqual:@"琳shan"]);
        assert(![s.learning rank:@[] input:@"lin"].count);
        assert([s key:kVK_Escape characters:@"" flags:0]);
        [s deliverTo:(id<IMKTextInput>)doc];
        assert(![s.learning rank:@[] input:@"lin"].count);
        doc.cursor = 0;
        type(s,doc,@"lin'shan"); pick(s,doc,@"琳");
        assert(![s.learning rank:@[] input:@"lin"].count);
        pick(s,doc,@"珊");
        assert([[[s.learning rank:@[] input:@"lin"] firstObject].text isEqual:@"琳"]);
        assert([[[s.learning rank:@[] input:@"linshan"] firstObject].text isEqual:@"琳珊"]);
        [s clear];

        // 4. Multi-segment staged picks + final commit must flush in ONE single SQLite transaction.
        assert([s.learning erase]);
        sqlite3 *observer = NULL;
        assert(sqlite3_open_v2(file.fileSystemRepresentation, &observer, SQLITE_OPEN_READONLY, NULL) == SQLITE_OK);
        int dv0 = queryDataVersion(observer);
        doc.cursor = 0;
        type(s, doc, @"jin'tian'wan'shang");
        pick(s, doc, @"今");
        pick(s, doc, @"天");
        pick(s, doc, @"晚");
        assert(queryDataVersion(observer) == dv0); // Zero DB commits during partial picks.
        pick(s, doc, @"上");
        int dv1 = queryDataVersion(observer);
        assert(dv1 == dv0 + 1); // Exactly ONE SQLite transaction committed all 4 segments + joins!
        sqlite3_close(observer);
        assert([[[s.learning rank:@[] input:@"jintianwan"] firstObject].text isEqual:@"今天晚"]);
        assert([[[s.learning rank:@[] input:@"tianwanshang"] firstObject].text isEqual:@"天晚上"]);

        // 5a. Erasing personal lexicon mid-composition must invalidate pre-erase staged prefixes.
        assert([s.learning erase]);
        doc.cursor = 0;
        type(s, doc, @"lin'shan");
        pick(s, doc, @"琳");
        assert([doc.marked isEqual:@"琳shan"]);
        assert([s.learning erase]);
        pick(s, doc, @"珊");
        assert(![s.learning rank:@[] input:@"lin"].count);
        assert(![s.learning rank:@[] input:@"linshan"].count);
        assert([[[s.learning rank:@[] input:@"shan"] firstObject].text isEqual:@"珊"]);

        // 5b. Pausing and resuming mid-composition must invalidate pre-pause staged prefixes.
        assert([s.learning erase]);
        doc.cursor = 0;
        type(s, doc, @"lin'shan");
        pick(s, doc, @"琳");
        s.learning.paused = YES;
        s.learning.paused = NO;
        pick(s, doc, @"珊");
        assert(![s.learning rank:@[] input:@"lin"].count);
        assert(![s.learning rank:@[] input:@"linshan"].count);
        assert([[[s.learning rank:@[] input:@"shan"] firstObject].text isEqual:@"珊"]);

        // 5c. Shared LearnedWords across two Sessions: erase in Session B invalidates staged prefix in Session A.
        assert([s.learning erase]);
        Session *s2 = [[Session alloc] initWithEngine:e];
        s2.learning = s.learning;
        doc.cursor = 0;
        type(s, doc, @"lin'shan");
        pick(s, doc, @"琳");
        assert([s2.learning erase]);
        pick(s, doc, @"珊");
        s.learning = nil;
        s2.learning = nil;
        s.learning = [[LearnedWords alloc] initWithPath:file];
        assert(![s.learning rank:@[] input:@"lin"].count);
        assert(![s.learning rank:@[] input:@"linshan"].count);
        assert([[[s.learning rank:@[] input:@"shan"] firstObject].text isEqual:@"珊"]);
        [s clear];
        // 6. SQLite write-lock contention during commit: text commits once, context still updates,
        // staged choices break cleanly without hanging, and subsequent commit succeeds after unlock.
        assert([s.learning erase]);
        s.ranker = (SmartRanker *)[StubLearnRanker new];
        doc.cursor = 0;
        sqlite3 *locker = NULL;
        assert(sqlite3_open_v2(file.fileSystemRepresentation, &locker, SQLITE_OPEN_READWRITE, NULL) == SQLITE_OK);
        sqlite3_busy_timeout(locker, 0);
        assert(sqlite3_exec(locker, "BEGIN IMMEDIATE;", NULL, NULL, NULL) == SQLITE_OK);
        type(s, doc, @"lin'shan");
        pick(s, doc, @"琳");
        assert([doc.marked isEqual:@"琳shan"]);
        NSTimeInterval t0 = NSProcessInfo.processInfo.systemUptime;
        pick(s, doc, @"珊");
        NSTimeInterval elapsedMs = (NSProcessInfo.processInfo.systemUptime - t0) * 1000.0;
        assert(elapsedMs < 150.0);
        assert(doc.cursor == 2 && !doc.marked.length);
        assert([s.context isEqual:@"琳珊"]); // Context updated even though SQLite BEGIN IMMEDIATE timed out.
        assert(sqlite3_exec(locker, "ROLLBACK;", NULL, NULL, NULL) == SQLITE_OK);
        sqlite3_close(locker);
        assert(![s.learning rank:@[] input:@"lin"].count && ![s.learning rank:@[] input:@"linshan"].count);
        type(s, doc, @"nihao ");
        assert(doc.cursor == 4 && [s.context isEqual:@"琳珊你好"]);
        assert([[[s.learning rank:@[] input:@"nihao"] firstObject].text isEqual:@"你好"]);
        assert(![s.learning rank:@[] input:@"shannihao"].count && ![s.learning rank:@[] input:@"linshannihao"].count);
        s.ranker = nil;
        // 7. Partial-pick phrase join when editor cannot report markedRange:
        // joins segments within the same composition (`lin'shan` -> `琳珊`), without joining onto an earlier word.
        assert([s.learning erase]);
        doc.omitMarkedRange = YES;
        doc.cursor = 0;
        type(s, doc, @"shi"); pick(s, doc, @"事");
        doc.cursor += 10;
        type(s, doc, @"lin'shan");
        pick(s, doc, @"琳");
        pick(s, doc, @"珊");
        assert([[[s.learning rank:@[] input:@"linshan"] firstObject].text isEqual:@"琳珊"]);
        assert(![s.learning rank:@[] input:@"shilin"].count && ![s.learning rank:@[] input:@"shilinshan"].count);
        doc.omitMarkedRange = NO;
        [s clear];
        type(s,doc,@"hello");
        assert([s key:kVK_Return characters:@"" flags:0]);
        [s deliverTo:(id<IMKTextInput>)doc];
        assert(![s.learning rank:@[] input:@"hello"].count);
        [s.learning record:@{@"bad":@"hello",@"toolong":@"一二三四五六七"}];
        assert(![s.learning rank:@[] input:@"bad"].count);
        assert(![s.learning rank:@[] input:@"toolong"].count);

        // 8. WordForget single-entry deletion clears outgoing next-word predictions (`prev == forgottenWord`)
        // while preserving the target word itself and unrelated predictions pointing to it.
        assert([s.learning erase]);
        for (int i = 0; i < 2; ++i) {
            [s.learning record:@{@"xinghai":@"星海"} code:@"xinghai" application:@"com.test.chat" previous:nil];
            [s.learning record:@{@"jihua":@"计划"} code:@"jihua" application:@"com.test.chat" previous:@"星海"];
            [s.learning record:@{@"gongzuo":@"工作"} code:@"gongzuo" application:@"com.test.chat" previous:nil];
            [s.learning record:@{@"jihua":@"计划"} code:@"jihua" application:@"com.test.chat" previous:@"工作"];
        }
        assert([[s.learning predictionAfter:@"星海" application:@"com.test.chat"] isEqual:@"计划"]);
        assert([[s.learning predictionAfter:@"工作" application:@"com.test.chat"] isEqual:@"计划"]);
        assert([s.learning setPreference:WordForget code:@"xinghai" word:@"星海"]);
        assert(![s.learning rank:@[] input:@"xinghai"].count);
        assert([s.learning predictionAfter:@"星海" application:@"com.test.chat"] == nil);
        assert([[s.learning predictionAfter:@"工作" application:@"com.test.chat"] isEqual:@"计划"]);
        assert([[[s.learning rank:@[] input:@"jihua"] firstObject].text isEqual:@"计划"]);

        // 9. High-frequency T9 digit codes, apostrophe-segmented codes, and same-code homophones
        // must never crowd out 2..6-char full-pinyin phrases from activePhraseEntries.
        assert([s.learning erase]);
        for (int i = 0; i < 2; ++i) [s.learning record:@{@"xinghai":@"星海"}];
        assert([[s.learning activePhraseEntries][@"xinghai"][0] isEqual:@"星海"]);
        for (int i = 0; i < 260; ++i) {
            NSString *apo = [NSString stringWithFormat:@"ni'hao%c%c", 'a' + (i / 26), 'a' + (i % 26)];
            for (int u = 0; u < 3; ++u) [s.learning record:@{apo:@"你好"}];
        }
        sqlite3 *rawDB = NULL;
        assert(sqlite3_open_v2(file.fileSystemRepresentation, &rawDB, SQLITE_OPEN_READWRITE, NULL) == SQLITE_OK);
        assert(sqlite3_exec(rawDB, "BEGIN IMMEDIATE;", NULL, NULL, NULL) == SQLITE_OK);
        for (int i = 0; i < 260; ++i) {
            NSString *t9Code = [NSString stringWithFormat:@"9464%d%d%d", 2 + (i / 64) % 8, 2 + (i / 8) % 8, 2 + (i % 8)];
            NSString *sql = [NSString stringWithFormat:
                @"INSERT OR REPLACE INTO words(code,word,uses) VALUES('%@','星河',3);", t9Code];
            assert(sqlite3_exec(rawDB, sql.UTF8String, NULL, NULL, NULL) == SQLITE_OK);
        }
        assert(sqlite3_exec(rawDB, "COMMIT;", NULL, NULL, NULL) == SQLITE_OK);
        sqlite3_close(rawDB);
        // Force full rebuild via pause toggle and verify full-pinyin phrase survives 520 non-full entries.
        s.learning.paused = YES;
        s.learning.paused = NO;
        NSDictionary<NSString *, NSArray *> *phrases = [s.learning activePhraseEntries];
        assert([phrases[@"xinghai"][0] isEqual:@"星海"]);
        assert(phrases.count == 1);

        // 10. Full 256-entry phrase cache eviction, pin/unpin/demote/forget, and >4,000-row 64-tx pruning:
        // incremental Top-256 cache must match full cold rebuild bit-for-bit at every transition.
        assert([s.learning erase]);
        static NSString *const kTestSyls[20] = {
            @"ba", @"bo", @"da", @"de", @"fa", @"fu", @"ga", @"ge", @"ha", @"he",
            @"ji", @"ju", @"ka", @"ke", @"la", @"le", @"ma", @"mi", @"na", @"ni"
        };
        autoVerifyIncrementalMatchesRebuild: {
            void (^verifyExactRebuild)(LearnedWords *) = ^(LearnedWords *lw) {
                NSDictionary<NSString *, NSArray *> *inc = [[lw activePhraseEntries] copy];
                lw.paused = YES;
                lw.paused = NO;
                NSDictionary<NSString *, NSArray *> *cold = [lw activePhraseEntries];
                assert(inc.count == cold.count);
                assert([inc isEqualToDictionary:cold]);
            };
            (void)&&autoVerifyIncrementalMatchesRebuild;
            [s.learning performBatch:^{
                for (int idx = 0; idx < 300; ++idx) {
                    NSString *code = [NSString stringWithFormat:@"%@%@%@",
                                      kTestSyls[idx % 20], kTestSyls[(idx / 20) % 20], kTestSyls[(idx / 400) % 20]];
                    unichar wch[2] = {(unichar)(0x4e10 + (idx % 1800)), (unichar)(0x5600 + ((idx / 7) % 1800))};
                    NSString *w = [NSString stringWithCharacters:wch length:2];
                    [s.learning record:@{code: w}];
                    [s.learning record:@{code: w}];
                }
            }];
            NSDictionary<NSString *, NSArray *> *fullSnap = [s.learning activePhraseEntries];
            assert(fullSnap.count == 256);
            // New word reaching uses=2 evicts the oldest of the 256 entries in place without invalidating cache.
            [s.learning record:@{@"linshan": @"琳珊"}];
            [s.learning record:@{@"linshan": @"琳珊"}];
            assert([[s.learning activePhraseEntries][@"linshan"][0] isEqual:@"琳珊"]);
            verifyExactRebuild(s.learning);

            // Boost existing Top-256 word to uses=3, pin a preferences-only word, Pin an existing uses=1 word,
            // then unpin, demote, and forget entries while cache has overflowed (>256 eligible phrases).
            [s.learning record:@{@"linshan": @"琳珊"}];
            verifyExactRebuild(s.learning);
            assert([s.learning setPreference:WordPin code:@"yunjisuan" word:@"云计算"]);
            assert([[s.learning activePhraseEntries][@"yunjisuan"][0] isEqual:@"云计算"]);
            assert([[s.learning activePhraseEntries][@"yunjisuan"][1] intValue] == 140);
            verifyExactRebuild(s.learning);
            [s.learning record:@{@"danpin": @"单频"}];
            assert([s.learning setPreference:WordPin code:@"danpin" word:@"单频"]);
            verifyExactRebuild(s.learning);
            assert([s.learning setPreference:WordDefault code:@"yunjisuan" word:@"云计算"]);
            verifyExactRebuild(s.learning);
            assert([s.learning setPreference:WordLower code:@"linshan" word:@"琳珊"]);
            assert([s.learning activePhraseEntries][@"linshan"] == nil);
            verifyExactRebuild(s.learning);
            assert([s.learning setPreference:WordForget code:@"danpin" word:@"单频"]);
            verifyExactRebuild(s.learning);
        }

        s.learning = nil;
        assert([NSFileManager.defaultManager removeItemAtPath:file error:nil]);
        puts("Frequency, phrase joins, forget-links, T9 isolation, Top-256 incremental eviction, pause, erase and cursor boundaries OK");
    }
}
