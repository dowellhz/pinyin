#include <TargetConditionals.h>
#import "Learning.h"
#import "QPCharUtils.h"
#import <sqlite3.h>

@implementation LearnedWords {
    sqlite3 *_db;
    sqlite3_stmt *_read, *_write, *_associate, *_predict, *_frequent, *_phrasesTop, *_phraseOne, *_prefStmts[5];
    NSMutableSet<NSString *> *_knownCodes;
    NSMutableSet<NSString *> *_batchCodes;
    NSMutableSet<NSString *> *_batchPhraseCodes;
    NSMutableDictionary<NSString *, NSArray *> *_phraseMap;
    NSDictionary<NSString *, NSArray *> *_cachedPhrases;
    BOOL _phrasesCacheValid;
    NSUInteger _transactions;
    NSUInteger _batchDepth;
    BOOL _batchFailed;
    BOOL _batchPruned;
}

+ (instancetype)localStore {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *base = [fm URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
    if (!base) return nil;
    NSURL *directory = [base URLByAppendingPathComponent:@"QingPin" isDirectory:YES];
    if (![fm createDirectoryAtURL:directory withIntermediateDirectories:YES
                       attributes:@{NSFilePosixPermissions:@0700} error:nil]) return nil;
    NSString *path = [directory URLByAppendingPathComponent:@"learned.sqlite3"].path;
    return [[self alloc] initWithPath:path];
}

- (instancetype)initWithPath:(NSString *)path {
    if (!(self = [super init])) return nil;
    if (sqlite3_open_v2(path.fileSystemRepresentation, &_db,
                        SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, NULL) != SQLITE_OK)
        return nil;
    if (sqlite3_exec(_db,
        "PRAGMA journal_mode=WAL; PRAGMA busy_timeout=4; PRAGMA wal_autocheckpoint=256;"
        "PRAGMA journal_size_limit=1048576;"
        "PRAGMA cache_size=-256; PRAGMA temp_store=MEMORY; PRAGMA secure_delete=ON; PRAGMA synchronous=NORMAL;"
        "CREATE TABLE IF NOT EXISTS words (code TEXT, word TEXT, uses INTEGER,"
        " UNIQUE(code,word));"
        "CREATE TABLE IF NOT EXISTS links(app TEXT,prev TEXT,code TEXT,word TEXT,uses INTEGER,"
        " UNIQUE(app,prev,code,word));"
        "CREATE INDEX IF NOT EXISTS links_code ON links(code,app,word);"
        "CREATE TABLE IF NOT EXISTS preferences(code TEXT,word TEXT,state INTEGER, UNIQUE(code,word));",
        NULL,NULL,NULL)!=SQLITE_OK) return nil;
    // Explicit preferences override the last word, then app frequency, then global frequency.
    if (sqlite3_prepare_v2(_db,
        "WITH local AS (SELECT word, SUM(uses) AS hits,"
        " MAX(CASE WHEN prev=?3 AND ?3<>'' THEN uses ELSE 0 END) AS pairs"
        " FROM links WHERE code=?1 AND app=?2 GROUP BY word),"
        " choices AS (SELECT word, uses, rowid AS stamp FROM words WHERE code=?1"
        " UNION ALL SELECT word, 0, rowid FROM preferences p WHERE code=?1 AND NOT EXISTS"
        " (SELECT 1 FROM words WHERE code=?1 AND word=p.word))"
        " SELECT word,uses,COALESCE(state,0) AS pref,COALESCE(pairs,0) FROM choices LEFT JOIN local USING(word)"
        " LEFT JOIN (SELECT word,state FROM preferences WHERE code=?1) USING(word)"
        " ORDER BY pref DESC, CASE WHEN pairs>=2 THEN pairs ELSE 0 END DESC,"
        " CASE WHEN hits>=2 THEN hits ELSE 0 END DESC,uses DESC,stamp DESC LIMIT 32",
        -1,&_read,NULL)!=SQLITE_OK) return nil;
    if (sqlite3_prepare_v2(_db,
        "INSERT OR REPLACE INTO links VALUES(?1,?2,?3,?4,"
        " MIN(64,1+COALESCE((SELECT uses FROM links WHERE app=?1 AND prev=?2 AND code=?3 AND word=?4),0)))",
        -1,&_associate,NULL)!=SQLITE_OK) return nil;
    if (sqlite3_prepare_v2(_db,
        "SELECT word FROM links WHERE app=?1 AND prev=?2 AND length(word)>=2 AND NOT EXISTS"
        " (SELECT 1 FROM preferences p WHERE p.code=links.code AND p.word=links.word AND state<0)"
        " GROUP BY word HAVING SUM(uses)>=2 ORDER BY SUM(uses) DESC, MAX(rowid) DESC LIMIT 1",
        -1,&_predict,NULL)!=SQLITE_OK) return nil;
    if (sqlite3_prepare_v2(_db,
        "INSERT OR REPLACE INTO words(code,word,uses) VALUES(?1,?2,"
        " MIN(64,1+COALESCE((SELECT uses FROM words WHERE code=?1 AND word=?2),0)))",
        -1, &_write, NULL) != SQLITE_OK) return nil;
    if (sqlite3_prepare_v2(_db,
        "SELECT word FROM words WHERE length(word)>1 GROUP BY word "
        "HAVING SUM(uses)>1 ORDER BY SUM(uses) DESC, MAX(rowid) DESC LIMIT 24",
        -1, &_frequent, NULL) != SQLITE_OK) return nil;
    if (sqlite3_prepare_v2(_db,
        "WITH cands AS ("
        " SELECT w.code AS code, w.word AS word, w.uses AS uses, COALESCE(p.state, 0) AS pref, w.rowid AS stamp"
        " FROM words w LEFT JOIN preferences p ON w.code = p.code AND w.word = p.word"
        " WHERE length(w.code) BETWEEN 2 AND 63 AND w.code NOT GLOB '*[^a-z]*'"
        "   AND length(w.word) BETWEEN 2 AND 6"
        "   AND ((w.uses >= 2 AND COALESCE(p.state, 0) >= 0) OR COALESCE(p.state, 0) = 1)"
        " UNION ALL"
        " SELECT p.code AS code, p.word AS word, 4 AS uses, p.state AS pref, p.rowid AS stamp"
        " FROM preferences p"
        " WHERE length(p.code) BETWEEN 2 AND 63 AND p.code NOT GLOB '*[^a-z]*'"
        "   AND length(p.word) BETWEEN 2 AND 6 AND p.state = 1"
        "   AND NOT EXISTS (SELECT 1 FROM words w WHERE w.code = p.code AND w.word = p.word)"
        "), best AS ("
        " SELECT code, word, uses, pref, stamp,"
        "        ROW_NUMBER() OVER (PARTITION BY code ORDER BY pref DESC, uses DESC, stamp DESC) AS rn"
        " FROM cands"
        ") SELECT code, word, uses, pref FROM best"
        " WHERE rn = 1 ORDER BY pref DESC, uses DESC, stamp DESC LIMIT 256",
        -1, &_phrasesTop, NULL) != SQLITE_OK) return nil;
    if (sqlite3_prepare_v2(_db,
        "WITH cands AS ("
        " SELECT w.word AS word, w.uses AS uses, COALESCE(p.state, 0) AS pref, w.rowid AS stamp"
        " FROM words w LEFT JOIN preferences p ON w.code = p.code AND w.word = p.word"
        " WHERE w.code = ?1 AND length(w.word) BETWEEN 2 AND 6"
        "   AND ((w.uses >= 2 AND COALESCE(p.state, 0) >= 0) OR COALESCE(p.state, 0) = 1)"
        " UNION ALL"
        " SELECT p.word AS word, 4 AS uses, p.state AS pref, p.rowid AS stamp"
        " FROM preferences p"
        " WHERE p.code = ?1 AND length(p.word) BETWEEN 2 AND 6 AND p.state = 1"
        "   AND NOT EXISTS (SELECT 1 FROM words w WHERE w.code = p.code AND w.word = p.word)"
        ") SELECT word, uses, pref FROM cands"
        " ORDER BY pref DESC, uses DESC, stamp DESC LIMIT 1",
        -1, &_phraseOne, NULL) != SQLITE_OK) return nil;
    const char *prefSQL[5] = {
        "DELETE FROM preferences WHERE code=?1 AND (word=?2 OR (?3=1 AND state=1))",
        "INSERT INTO preferences SELECT ?1,?2,?3 WHERE ?3 IN (-1,1)",
        "DELETE FROM words WHERE ?3=2 AND code=?1 AND word=?2",
        "DELETE FROM links WHERE ?3=2 AND code=?1 AND word=?2",
        "DELETE FROM links WHERE ?3=2 AND prev=?2"
    };
    for (int i = 0; i < 5; ++i) {
        if (sqlite3_prepare_v2(_db, prefSQL[i], -1, &_prefStmts[i], NULL) != SQLITE_OK) return nil;
    }
    _knownCodes = [NSMutableSet set];
    _batchCodes = [NSMutableSet set];
    _batchPhraseCodes = [NSMutableSet set];
    _phraseMap = [NSMutableDictionary dictionary];
    [self reloadKnownCodes];
    return self;
}

- (void)reloadKnownCodes {
    [_knownCodes removeAllObjects];
    sqlite3_stmt *q = NULL;
    if (sqlite3_prepare_v2(_db, "SELECT code FROM words UNION SELECT code FROM preferences", -1, &q, NULL) != SQLITE_OK)
        return;
    while (sqlite3_step(q) == SQLITE_ROW) {
        const unsigned char *s = sqlite3_column_text(q, 0);
        if (s && *s) [_knownCodes addObject:[NSString stringWithUTF8String:(const char *)s]];
    }
    sqlite3_finalize(q);
}

- (void)dealloc {
    sqlite3_finalize(_read);
    sqlite3_finalize(_write);
    sqlite3_finalize(_associate);
    sqlite3_finalize(_predict);
    sqlite3_finalize(_frequent);
    sqlite3_finalize(_phrasesTop);
    sqlite3_finalize(_phraseOne);
    for (int i = 0; i < 5; ++i) sqlite3_finalize(_prefStmts[i]);
    if (_db) sqlite3_close(_db);
}

- (void)setPaused:(BOOL)value {
    if (_paused != value) {
        ++_generation;
        ++_epoch;
        [_phraseMap removeAllObjects];
        _cachedPhrases = nil;
        _phrasesCacheValid = NO;
    }
    _paused = value;
}

static inline BOOL shortWord(NSString *word) {
    return QPStringIsHan(word, 6);
}

static BOOL valid(NSString *code, NSString *word) {
    if (!code.length || code.length > MaxInput) return NO;
    for (NSUInteger i=0; i < code.length; ++i) {
        unichar c = [code characterAtIndex:i];
#if TARGET_OS_IOS
        if (c != '\'' && (c < 'a' || c > 'z') && (c < '2' || c > '9')) return NO;
#else
        if (c != '\'' && (c < 'a' || c > 'z')) return NO;
#endif
    }
    return shortWord(word);
}

- (void)record:(NSDictionary<NSString *,NSString *> *)entries {
    [self record:entries code:nil application:nil previous:nil];
}

static void bindText(sqlite3_stmt *stmt,int index,NSString *text) {
    sqlite3_bind_text(stmt,index,text.UTF8String ?: "",-1,SQLITE_TRANSIENT);
}

static BOOL pureLowercasePinyinCode(NSString *code) {
    if (code.length < 2 || code.length > MaxInput) return NO;
    for (NSUInteger i = 0; i < code.length; ++i) {
        unichar c = [code characterAtIndex:i];
        if (c < 'a' || c > 'z') return NO;
    }
    return YES;
}

static inline int phraseEntryCost(int uses, int pref) {
    return (pref == WordPin) ? 140 : MAX(200, 440 - MIN(uses, 10) * 24);
}

- (void)applyIncrementalPhraseUpdates:(NSSet<NSString *> *)codes {
    if (!_phrasesCacheValid) return;
    if (!codes.count) return;
    BOOL mutated = NO;
    for (NSString *code in codes) {
        bindText(_phraseOne, 1, code);
        NSArray *updated = nil;
        if (sqlite3_step(_phraseOne) == SQLITE_ROW) {
            const unsigned char *wRaw = sqlite3_column_text(_phraseOne, 0);
            if (wRaw) {
                NSString *word = [NSString stringWithUTF8String:(const char *)wRaw];
                if (shortWord(word) && word.length >= 2) {
                    int uses = sqlite3_column_int(_phraseOne, 1);
                    int pref = sqlite3_column_int(_phraseOne, 2);
                    updated = @[word, @(phraseEntryCost(uses, pref))];
                }
            }
        }
        sqlite3_reset(_phraseOne);
        if (updated) {
            if (!_phraseMap[code] && _phraseMap.count >= 256) {
                // Evicting the 256th entry requires a full priority order check.
                _phrasesCacheValid = NO;
                return;
            }
            if (![_phraseMap[code] isEqualToArray:updated]) {
                _phraseMap[code] = updated;
                mutated = YES;
            }
        } else if (_phraseMap[code]) {
            [_phraseMap removeObjectForKey:code];
            mutated = YES;
        }
    }
    if (mutated) {
        _cachedPhrases = _phraseMap.count ? [_phraseMap copy] : nil;
    }
}

- (BOOL)performBatch:(void (^)(void))block {
    if (!block || _paused) return NO;
    if (_batchDepth > 0) {
        ++_batchDepth;
        block();
        --_batchDepth;
        return !_batchFailed;
    }
    if (sqlite3_exec(_db, "BEGIN IMMEDIATE", NULL, NULL, NULL) != SQLITE_OK) return NO;
    _batchDepth = 1;
    _batchFailed = NO;
    _batchPruned = NO;
    [_batchCodes removeAllObjects];
    [_batchPhraseCodes removeAllObjects];
    block();
    _batchDepth = 0;
    if (_batchFailed || sqlite3_exec(_db, "COMMIT", NULL, NULL, NULL) != SQLITE_OK) {
        sqlite3_exec(_db, "ROLLBACK", NULL, NULL, NULL);
        [_batchCodes removeAllObjects];
        [_batchPhraseCodes removeAllObjects];
        return NO;
    }
    if (_batchPruned) {
        [self reloadKnownCodes];
        _phrasesCacheValid = NO;
    } else {
        [_knownCodes unionSet:_batchCodes];
        [self applyIncrementalPhraseUpdates:_batchPhraseCodes];
    }
    [_batchCodes removeAllObjects];
    [_batchPhraseCodes removeAllObjects];
    return YES;
}

- (void)record:(NSDictionary<NSString *,NSString *> *)entries code:(NSString *)chosen
   application:(NSString *)app previous:(NSString *)previous {
    if (_paused || !entries.count) return;
    BOOL inBatch = _batchDepth > 0;
    if (inBatch) {
        if (_batchFailed) return;
    } else if (sqlite3_exec(_db,"BEGIN IMMEDIATE",NULL,NULL,NULL) != SQLITE_OK) {
        return;
    }
    BOOL ok = YES;
    for (NSString *code in entries) {
        NSString *word = entries[code];
        if (!valid(code,word)) continue;
        sqlite3_bind_text(_write,1,code.UTF8String,-1,SQLITE_TRANSIENT);
        sqlite3_bind_text(_write,2,word.UTF8String,-1,SQLITE_TRANSIENT);
        ok = sqlite3_step(_write) == SQLITE_DONE;
        sqlite3_reset(_write);
        if (!ok) break;
    }
    if (ok && app.length && app.length<=255 && chosen.length && valid(chosen,entries[chosen])) {
        bindText(_associate,1,app);
        bindText(_associate,2,shortWord(previous) ? previous : @"");
        bindText(_associate,3,chosen);
        bindText(_associate,4,entries[chosen]);
        ok=sqlite3_step(_associate)==SQLITE_DONE;
        sqlite3_reset(_associate);
    }
    BOOL prunedWords = NO;
    // Replacing a word gives it a new rowid. Drop oldest entries in small
    // batches, without storing timestamps or a per-keystroke event log.
    if ((++_transactions % 64) == 0) {
        int beforeWords = sqlite3_total_changes(_db);
        ok = ok && sqlite3_exec(_db,
           "DELETE FROM words WHERE rowid <= (SELECT rowid FROM words ORDER BY rowid DESC LIMIT 1 OFFSET 4000)",
           NULL,NULL,NULL) == SQLITE_OK;
        prunedWords = ok && (sqlite3_total_changes(_db) > beforeWords);
        ok = ok && sqlite3_exec(_db,
           "DELETE FROM links WHERE rowid <= (SELECT rowid FROM links ORDER BY rowid DESC LIMIT 1 OFFSET 4096)",
           NULL,NULL,NULL) == SQLITE_OK;
    }
    if (inBatch) {
        if (!ok) { _batchFailed = YES; return; }
        if (prunedWords) _batchPruned = YES;
        for (NSString *code in entries) {
            NSString *word = entries[code];
            if (valid(code, word)) {
                [_batchCodes addObject:code];
                if (word.length >= 2 && pureLowercasePinyinCode(code)) [_batchPhraseCodes addObject:code];
            }
        }
        return;
    }
    if (!ok || sqlite3_exec(_db,"COMMIT",NULL,NULL,NULL) != SQLITE_OK) {
        sqlite3_exec(_db,"ROLLBACK",NULL,NULL,NULL);
        return;
    }
    if (prunedWords) {
        [self reloadKnownCodes];
        _phrasesCacheValid = NO;
    } else {
        NSMutableSet<NSString *> *touchedPhrases = nil;
        for (NSString *code in entries) {
            NSString *word = entries[code];
            if (valid(code, word)) {
                [_knownCodes addObject:code];
                if (_phrasesCacheValid && word.length >= 2 && pureLowercasePinyinCode(code)) {
                    if (!touchedPhrases) touchedPhrases = [NSMutableSet setWithCapacity:entries.count];
                    [touchedPhrases addObject:code];
                }
            }
        }
        if (touchedPhrases) [self applyIncrementalPhraseUpdates:touchedPhrases];
    }
}

- (NSArray<Candidate *> *)rank:(NSArray<Candidate *> *)items input:(NSString *)input {
    return [self rank:items input:input application:nil previous:nil];
}

- (NSArray<Candidate *> *)rank:(NSArray<Candidate *> *)items input:(NSString *)input
                   application:(NSString *)app previous:(NSString *)previous {
    return [self rank:items input:input application:app previous:previous strongContext:NO];
}

- (NSArray<Candidate *> *)rank:(NSArray<Candidate *> *)items input:(NSString *)input
                   application:(NSString *)app previous:(NSString *)previous strongContext:(BOOL)strong {
    if (!input.length || _paused || ![_knownCodes containsObject:input]) return items;
    bindText(_read,2,app);
    bindText(_read,3,previous);
    sqlite3_bind_text(_read,1,input.UTF8String,-1,SQLITE_TRANSIENT);
    NSMutableArray<Candidate *> *ranked = nil;
    NSUInteger position = 0;
    while (sqlite3_step(_read) == SQLITE_ROW) {
        const unsigned char *s = sqlite3_column_text(_read,0);
        if (!s) continue;
        NSString *word = [NSString stringWithUTF8String:(const char *)s];
        if (!valid(input,word)) continue;
        if (!ranked) ranked = [items mutableCopy];
        NSUInteger existing = [ranked indexOfObjectPassingTest:^BOOL(Candidate *c, NSUInteger i, BOOL *stop) {
            (void)i; (void)stop;
            return [c.text isEqual:word];
        }];
        int pref=sqlite3_column_int(_read,2);
        if (pref==WordLower) {
            // Keep a learned-only word reachable so the user can undo a demotion.
            Candidate *prev = (existing != NSNotFound) ? ranked[existing] : nil;
            if (existing!=NSNotFound) [ranked removeObjectAtIndex:existing];
            Candidate *item=[Candidate new];
            item.text=word;
            item.consumed=input.length;
#if TARGET_OS_IOS
            if (prev && prev.consumed == input.length) {
                item.pinyin = prev.pinyin;
                item.lexicalCost = prev.lexicalCost;
            }
#else
            (void)prev;
#endif
            NSUInteger slot=0;
            while (slot<ranked.count && ranked[slot].consumed==input.length) ++slot;
            [ranked insertObject:item atIndex:slot];
            continue;
        }
        if (position>=PageSize) continue;
        // A previous word learned in the same app is stronger evidence than
        // generic frequency. Keep pins, demotions and user-only phrases intact.
        BOOL unrelated = strong && sqlite3_column_int(_read,3)<2 && existing!=NSNotFound &&
            !ranked[existing].corrected && ranked[existing].consumed==input.length &&
            word.length==items.firstObject.text.length;
        BOOL secondary = !pref && (sqlite3_column_int(_read,1)<2 || unrelated);
        if (secondary && existing == 0 && ranked.firstObject.consumed == input.length) {
            position = MAX(1,position);
            continue;
        }
        Candidate *prev = (existing != NSNotFound) ? ranked[existing] : nil;
        if (existing != NSNotFound) [ranked removeObjectAtIndex:existing];
        if (secondary && ranked.firstObject.consumed == input.length) position = MAX(1,position);
        Candidate *choice = [Candidate new];
        choice.text = word;
        choice.consumed = input.length;
#if TARGET_OS_IOS
        if (prev && prev.consumed == input.length) {
            choice.pinyin = prev.pinyin;
            choice.lexicalCost = prev.lexicalCost;
        }
#else
        (void)prev;
#endif
        position = MIN(position,ranked.count);
        [ranked insertObject:choice atIndex:position++];
    }
    sqlite3_reset(_read);
    return ranked ?: items;
}

- (NSArray<NSString *> *)frequentPhrases {
    if (_paused || !_frequent) return @[];
    NSMutableArray *list=[NSMutableArray array];
    while (sqlite3_step(_frequent)==SQLITE_ROW) {
        const unsigned char *value=sqlite3_column_text(_frequent,0);
        if (value) [list addObject:[NSString stringWithUTF8String:(const char *)value]];
    }
    sqlite3_reset(_frequent);
    return list;
}

- (NSDictionary<NSString *, NSArray *> *)activePhraseEntries {
    if (_paused || !_db || !_knownCodes.count || !_phrasesTop) return nil;
    if (_phrasesCacheValid) return _cachedPhrases;
    [_phraseMap removeAllObjects];
    while (sqlite3_step(_phrasesTop) == SQLITE_ROW) {
        const unsigned char *cRaw = sqlite3_column_text(_phrasesTop, 0);
        const unsigned char *wRaw = sqlite3_column_text(_phrasesTop, 1);
        if (!cRaw || !wRaw) continue;
        NSString *code = [NSString stringWithUTF8String:(const char *)cRaw];
        NSString *word = [NSString stringWithUTF8String:(const char *)wRaw];
        if (!pureLowercasePinyinCode(code) || !shortWord(word) || word.length < 2) continue;
        if (_phraseMap[code]) continue;
        int uses = sqlite3_column_int(_phrasesTop, 2);
        int pref = sqlite3_column_int(_phrasesTop, 3);
        _phraseMap[code] = @[word, @(phraseEntryCost(uses, pref))];
    }
    sqlite3_reset(_phrasesTop);
    _cachedPhrases = _phraseMap.count ? [_phraseMap copy] : nil;
    _phrasesCacheValid = YES;
    return _cachedPhrases;
}

- (NSString *)predictionAfter:(NSString *)word application:(NSString *)app {
    if (_paused || !app.length || !shortWord(word)) return nil;
    bindText(_predict,1,app);
    bindText(_predict,2,word);
    NSString *next=nil;
    if (sqlite3_step(_predict)==SQLITE_ROW) {
        const unsigned char *value=sqlite3_column_text(_predict,0);
        if (value) next=[NSString stringWithUTF8String:(const char *)value];
    }
    sqlite3_reset(_predict);
    return shortWord(next) ? next : nil;
}

- (BOOL)setPreference:(WordPreference)action code:(NSString *)code word:(NSString *)word {
    if (_paused || !valid(code,word) || action<WordLower || action>WordForget) return NO;
    if (sqlite3_exec(_db,"BEGIN IMMEDIATE",NULL,NULL,NULL)!=SQLITE_OK) return NO;
    BOOL ok=YES;
    for (int i=0; i<5 && ok; ++i) {
        sqlite3_stmt *q=_prefStmts[i];
        bindText(q,1,code);
        bindText(q,2,word);
        sqlite3_bind_int(q,3,(int)action);
        ok=sqlite3_step(q)==SQLITE_DONE;
        sqlite3_reset(q);
    }
    if (ok && sqlite3_exec(_db,"COMMIT",NULL,NULL,NULL)==SQLITE_OK) {
        if (action == WordPin || action == WordLower) [_knownCodes addObject:code];
        else [self reloadKnownCodes];
        if (_phrasesCacheValid && pureLowercasePinyinCode(code) && _phraseMap.count < 256) {
            [self applyIncrementalPhraseUpdates:[NSSet setWithObject:code]];
        } else {
            _phrasesCacheValid = NO;
        }
        ++_generation;
        return YES;
    }
    sqlite3_exec(_db,"ROLLBACK",NULL,NULL,NULL);
    return NO;
}

#if TARGET_OS_OSX
// Read only on explicit user request. Never expose app IDs or context links.
- (NSArray<NSArray<NSString *> *> *)managedWordsMatching:(NSString *)query {
    const char *sql =
        "WITH entries AS (SELECT code,word FROM words UNION SELECT code,word FROM preferences)"
        " SELECT code,word,COALESCE(state,0) FROM entries LEFT JOIN preferences USING(code,word)"
        " WHERE instr(code,?1) OR instr(word,?1) ORDER BY 3 DESC,1,2 LIMIT 500";
    sqlite3_stmt *q = NULL;
    if (sqlite3_prepare_v2(_db, sql, -1, &q, NULL) != SQLITE_OK) return @[];
    sqlite3_bind_text(q, 1, query.lowercaseString.UTF8String ?: "", -1, SQLITE_TRANSIENT);
    NSMutableArray *rows = [NSMutableArray array];
    while (sqlite3_step(q) == SQLITE_ROW) {
        const char *code = (const char *)sqlite3_column_text(q, 0);
        const char *word = (const char *)sqlite3_column_text(q, 1);
        if (code && word && valid(@(code), @(word)))
            [rows addObject:@[@(code), @(word), [@(sqlite3_column_int(q, 2)) stringValue]]];
    }
    sqlite3_finalize(q);
    return rows;
}
#endif

- (BOOL)erase {
    if (sqlite3_exec(_db,"BEGIN IMMEDIATE; DELETE FROM words; DELETE FROM links;"
                         "DELETE FROM preferences; COMMIT",NULL,NULL,NULL)!=SQLITE_OK) {
        sqlite3_exec(_db,"ROLLBACK",NULL,NULL,NULL);
        return NO;
    }
    [_knownCodes removeAllObjects];
    [_phraseMap removeAllObjects];
    _cachedPhrases = nil;
    _phrasesCacheValid = YES;
    sqlite3_wal_checkpoint_v2(_db, NULL, SQLITE_CHECKPOINT_TRUNCATE, NULL, NULL);
    ++_generation;
    ++_epoch;
    return YES;
}
@end
