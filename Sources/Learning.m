#include <TargetConditionals.h>
#include <stdlib.h>
#include <string.h>
#import "Learning.h"
#import "QPCharUtils.h"
#import <sqlite3.h>

typedef struct {
    sqlite3_int64 stamp;
    int pref;
    int uses;
    int src;
} QPPhraseRank;

@interface QPPhraseMeta : NSObject {
@public
    QPPhraseRank rank;
}
@end

@implementation QPPhraseMeta
@end

static inline BOOL phraseRankOutranks(QPPhraseRank a, const char *codeA, QPPhraseRank b, const char *codeB) {
    if (a.pref != b.pref) return a.pref > b.pref;
    if (a.uses != b.uses) return a.uses > b.uses;
    if (a.stamp != b.stamp) return a.stamp > b.stamp;
    if (a.src != b.src) return a.src > b.src;
    return strcmp(codeA, codeB) < 0;
}

static inline BOOL phraseRankDecreased(QPPhraseRank now, QPPhraseRank prev) {
    if (now.pref != prev.pref) return now.pref < prev.pref;
    if (now.uses != prev.uses) return now.uses < prev.uses;
    if (now.stamp != prev.stamp) return now.stamp < prev.stamp;
    return now.src < prev.src;
}

static inline BOOL pureLowercaseUTF8(const unsigned char *s, int len) {
    if (len < 2 || len > MaxInput) return NO;
    for (int i = 0; i < len; ++i) {
        if ((unsigned)(s[i] - 'a') > 25u) return NO;
    }
    return YES;
}

// QPIsHanChar covers U+4E00..U+9FFF (always 3 UTF-8 bytes per character).
static inline BOOL validPhraseWordUTF8(const unsigned char *s, int len) {
    if (len < 6 || len > 18 || (len % 3) != 0) return NO;
    for (int i = 0; i < len; i += 3) {
        unsigned char b0 = s[i], b1 = s[i + 1], b2 = s[i + 2];
        if ((b0 & 0xF0) != 0xE0 || (b1 & 0xC0) != 0x80 || (b2 & 0xC0) != 0x80) return NO;
        uint32_t cp = ((uint32_t)(b0 & 0x0F) << 12) | ((uint32_t)(b1 & 0x3F) << 6) | (uint32_t)(b2 & 0x3F);
        if (cp < 0x4e00 || cp > 0x9fff) return NO;
    }
    return YES;
}

static inline uint32_t fnv1aStep(uint32_t h, const unsigned char *s, int len) {
    for (int i = 0; i < len; ++i) {
        h ^= (uint32_t)s[i];
        h *= 16777619u;
    }
    return h;
}

typedef struct {
    QPPhraseRank rank;
    uint32_t hash;
    uint8_t cLen;
    uint8_t wLen;
    char code[MaxInput + 1];
    char word[19];
} QPPhraseBuildItem;

typedef struct {
    sqlite3_int64 stamp;
    uint32_t hash;
    int state;
    uint8_t matched;
    uint8_t cLen;
    uint8_t wLen;
    char code[MaxInput + 1];
    char word[19];
} QPPrefBuildRow;

static int comparePhraseBuildItems(const void *lhs, const void *rhs) {
    const QPPhraseBuildItem *a = (const QPPhraseBuildItem *)lhs;
    const QPPhraseBuildItem *b = (const QPPhraseBuildItem *)rhs;
    if (phraseRankOutranks(a->rank, a->code, b->rank, b->code)) return -1;
    if (phraseRankOutranks(b->rank, b->code, a->rank, a->code)) return 1;
    return 0;
}

@implementation LearnedWords {
    sqlite3 *_db;
    sqlite3_stmt *_read, *_write, *_associate, *_predict, *_frequent;
    sqlite3_stmt *_phrasesPrefs, *_phrasesWords, *_phrasesPinnedWords, *_phraseOne;
    sqlite3_stmt *_pruneCutoffStmt, *_pruneWordsStmt, *_prefStmts[5];
    NSMutableSet<NSString *> *_knownCodes;
    NSMutableSet<NSString *> *_batchCodes;
    NSMutableSet<NSString *> *_batchPhraseCodes;
    NSMutableDictionary<NSString *, NSArray *> *_phraseMap;
    NSMutableDictionary<NSString *, QPPhraseMeta *> *_phraseMeta;
    NSDictionary<NSString *, NSArray *> *_cachedPhrases;
    BOOL _phrasesCacheValid;
    BOOL _phraseOverflow;
    NSUInteger _transactions;
    NSUInteger _batchDepth;
    BOOL _batchFailed;
    BOOL _batchPruned;
    sqlite3_int64 _batchMaxPruneCutoff;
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
        "SELECT code, word, state, rowid FROM preferences",
        -1, &_phrasesPrefs, NULL) != SQLITE_OK) return nil;
    if (sqlite3_prepare_v2(_db,
        "SELECT code, word, uses, rowid FROM words WHERE uses >= 2",
        -1, &_phrasesWords, NULL) != SQLITE_OK) return nil;
    if (sqlite3_prepare_v2(_db,
        "SELECT p.code, p.word, w.uses, w.rowid FROM preferences p"
        " INNER JOIN words w ON w.code = p.code AND w.word = p.word"
        " WHERE p.state = 1 AND COALESCE(w.uses, 0) < 2",
        -1, &_phrasesPinnedWords, NULL) != SQLITE_OK) return nil;
    if (sqlite3_prepare_v2(_db,
        "WITH cands AS ("
        " SELECT w.word AS word, w.uses AS uses, COALESCE(p.state, 0) AS pref, w.rowid AS stamp, 1 AS src"
        " FROM words w LEFT JOIN preferences p ON w.code = p.code AND w.word = p.word"
        " WHERE w.code = ?1 AND length(w.word) BETWEEN 2 AND 6"
        "   AND ((w.uses >= 2 AND COALESCE(p.state, 0) >= 0) OR COALESCE(p.state, 0) = 1)"
        " UNION ALL"
        " SELECT p.word AS word, 4 AS uses, p.state AS pref, p.rowid AS stamp, 0 AS src"
        " FROM preferences p"
        " WHERE p.code = ?1 AND length(p.word) BETWEEN 2 AND 6 AND p.state = 1"
        "   AND NOT EXISTS (SELECT 1 FROM words w WHERE w.code = p.code AND w.word = p.word)"
        ") SELECT word, uses, pref, stamp, src FROM cands"
        " ORDER BY pref DESC, uses DESC, stamp DESC, src DESC LIMIT 1",
        -1, &_phraseOne, NULL) != SQLITE_OK) return nil;
    if (sqlite3_prepare_v2(_db,
        "SELECT rowid FROM words ORDER BY rowid DESC LIMIT 1 OFFSET 4000",
        -1, &_pruneCutoffStmt, NULL) != SQLITE_OK) return nil;
    if (sqlite3_prepare_v2(_db,
        "DELETE FROM words WHERE rowid <= ?1",
        -1, &_pruneWordsStmt, NULL) != SQLITE_OK) return nil;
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
    _phraseMeta = [NSMutableDictionary dictionary];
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
    sqlite3_finalize(_phrasesPrefs);
    sqlite3_finalize(_phrasesWords);
    sqlite3_finalize(_phrasesPinnedWords);
    sqlite3_finalize(_phraseOne);
    sqlite3_finalize(_pruneCutoffStmt);
    sqlite3_finalize(_pruneWordsStmt);
    for (int i = 0; i < 5; ++i) sqlite3_finalize(_prefStmts[i]);
    if (_db) sqlite3_close(_db);
}

- (void)setPaused:(BOOL)value {
    if (_paused != value) {
        ++_generation;
        ++_epoch;
        [_phraseMap removeAllObjects];
        [_phraseMeta removeAllObjects];
        _cachedPhrases = nil;
        _phrasesCacheValid = NO;
        _phraseOverflow = NO;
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

- (BOOL)pruneInvalidatesPhraseCache:(sqlite3_int64)cutoffRowid {
    if (!_phrasesCacheValid || cutoffRowid <= 0) return NO;
    for (NSString *k in _phraseMeta) {
        QPPhraseMeta *m = _phraseMeta[k];
        if (m->rank.src == 1 && m->rank.stamp <= cutoffRowid) return YES;
    }
    return NO;
}

- (void)applyIncrementalPhraseUpdates:(NSSet<NSString *> *)codes {
    if (!_phrasesCacheValid || !codes.count) return;
    BOOL mutated = NO;
    for (NSString *code in codes) {
        bindText(_phraseOne, 1, code);
        NSArray *updated = nil;
        QPPhraseRank newRank = {0, 0, 0, 0};
        if (sqlite3_step(_phraseOne) == SQLITE_ROW) {
            const unsigned char *wRaw = sqlite3_column_text(_phraseOne, 0);
            int wLen = sqlite3_column_bytes(_phraseOne, 0);
            if (wRaw && validPhraseWordUTF8(wRaw, wLen)) {
                NSString *word = [NSString stringWithUTF8String:(const char *)wRaw];
                if (word) {
                    newRank.uses = sqlite3_column_int(_phraseOne, 1);
                    newRank.pref = sqlite3_column_int(_phraseOne, 2);
                    newRank.stamp = sqlite3_column_int64(_phraseOne, 3);
                    newRank.src = sqlite3_column_int(_phraseOne, 4);
                    updated = @[word, @(phraseEntryCost(newRank.uses, newRank.pref))];
                }
            }
        }
        sqlite3_reset(_phraseOne);
        QPPhraseMeta *oldMeta = _phraseMeta[code];
        if (updated) {
            if (oldMeta) {
                if (_phraseOverflow && phraseRankDecreased(newRank, oldMeta->rank)) {
                    _phrasesCacheValid = NO;
                    return;
                }
                oldMeta->rank = newRank;
                if (![_phraseMap[code] isEqualToArray:updated]) {
                    _phraseMap[code] = updated;
                    mutated = YES;
                }
            } else if (_phraseMap.count < 256) {
                QPPhraseMeta *meta = [QPPhraseMeta new];
                meta->rank = newRank;
                _phraseMeta[code] = meta;
                _phraseMap[code] = updated;
                mutated = YES;
            } else {
                // Evict the lowest-ranked of the 256 active entries in place without scanning SQLite.
                _phraseOverflow = YES;
                NSString *worstCode = nil;
                QPPhraseMeta *worstMeta = nil;
                for (NSString *k in _phraseMeta) {
                    QPPhraseMeta *m = _phraseMeta[k];
                    if (!worstMeta ||
                        phraseRankOutranks(worstMeta->rank, worstCode.UTF8String, m->rank, k.UTF8String)) {
                        worstCode = k;
                        worstMeta = m;
                    }
                }
                if (worstMeta && phraseRankOutranks(newRank, code.UTF8String, worstMeta->rank, worstCode.UTF8String)) {
                    [_phraseMap removeObjectForKey:worstCode];
                    [_phraseMeta removeObjectForKey:worstCode];
                    QPPhraseMeta *meta = [QPPhraseMeta new];
                    meta->rank = newRank;
                    _phraseMeta[code] = meta;
                    _phraseMap[code] = updated;
                    mutated = YES;
                }
            }
        } else if (oldMeta) {
            if (_phraseOverflow) {
                _phrasesCacheValid = NO;
                return;
            }
            [_phraseMap removeObjectForKey:code];
            [_phraseMeta removeObjectForKey:code];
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
    _batchMaxPruneCutoff = 0;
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
        if ([self pruneInvalidatesPhraseCache:_batchMaxPruneCutoff]) {
            _phrasesCacheValid = NO;
        } else {
            [self applyIncrementalPhraseUpdates:_batchPhraseCodes];
        }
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
    sqlite3_int64 pruneCutoff = 0;
    // Replacing a word gives it a new rowid. Drop oldest entries in small
    // batches, without storing timestamps or a per-keystroke event log.
    if ((++_transactions % 64) == 0) {
        if (ok && sqlite3_step(_pruneCutoffStmt) == SQLITE_ROW) {
            pruneCutoff = sqlite3_column_int64(_pruneCutoffStmt, 0);
        }
        sqlite3_reset(_pruneCutoffStmt);
        if (ok && pruneCutoff > 0) {
            sqlite3_bind_int64(_pruneWordsStmt, 1, pruneCutoff);
            ok = sqlite3_step(_pruneWordsStmt) == SQLITE_DONE;
            sqlite3_reset(_pruneWordsStmt);
            prunedWords = ok;
        }
        ok = ok && sqlite3_exec(_db,
           "DELETE FROM links WHERE rowid <= (SELECT rowid FROM links ORDER BY rowid DESC LIMIT 1 OFFSET 4096)",
           NULL,NULL,NULL) == SQLITE_OK;
    }
    if (inBatch) {
        if (!ok) { _batchFailed = YES; return; }
        if (prunedWords) {
            _batchPruned = YES;
            if (pruneCutoff > _batchMaxPruneCutoff) _batchMaxPruneCutoff = pruneCutoff;
        }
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
        if ([self pruneInvalidatesPhraseCache:pruneCutoff]) {
            _phrasesCacheValid = NO;
        }
    }
    NSMutableSet<NSString *> *touchedPhrases = nil;
    for (NSString *code in entries) {
        NSString *word = entries[code];
        if (valid(code, word)) {
            if (!prunedWords) [_knownCodes addObject:code];
            if (_phrasesCacheValid && word.length >= 2 && pureLowercasePinyinCode(code)) {
                if (!touchedPhrases) touchedPhrases = [NSMutableSet setWithCapacity:entries.count];
                [touchedPhrases addObject:code];
            }
        }
    }
    if (touchedPhrases) [self applyIncrementalPhraseUpdates:touchedPhrases];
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

static void upsertPhraseBuildItem(QPPhraseBuildItem **itemsPtr, uint32_t *countPtr, uint32_t *capPtr,
                                  int32_t **bucketsPtr, uint32_t *tabCapPtr,
                                  const unsigned char *cRaw, int cLen,
                                  const unsigned char *wRaw, int wLen, QPPhraseRank rank) {
    uint32_t h = fnv1aStep(2166136261u, cRaw, cLen);
    int32_t *buckets = *bucketsPtr;
    uint32_t tabCap = *tabCapPtr;
    QPPhraseBuildItem *items = *itemsPtr;
    uint32_t mask = tabCap - 1;
    uint32_t slot = h & mask;
    while (buckets[slot] >= 0) {
        QPPhraseBuildItem *it = &items[buckets[slot]];
        if (it->hash == h && it->cLen == (uint8_t)cLen && memcmp(it->code, cRaw, (size_t)cLen) == 0) {
            if (phraseRankOutranks(rank, it->code, it->rank, it->code)) {
                it->rank = rank;
                it->wLen = (uint8_t)wLen;
                memcpy(it->word, wRaw, (size_t)wLen);
                it->word[wLen] = '\0';
            }
            return;
        }
        slot = (slot + 1) & mask;
    }
    uint32_t idx = *countPtr;
    if (idx == *capPtr) {
        uint32_t nextCap = (*capPtr) * 2;
        QPPhraseBuildItem *grown = (QPPhraseBuildItem *)realloc(items, (size_t)nextCap * sizeof(QPPhraseBuildItem));
        if (!grown) return;
        items = *itemsPtr = grown;
        *capPtr = nextCap;
    }
    if ((idx + 1) * 2 >= tabCap) {
        uint32_t nextTab = tabCap * 2;
        int32_t *newBuckets = (int32_t *)malloc((size_t)nextTab * sizeof(int32_t));
        if (!newBuckets) return;
        memset(newBuckets, 0xFF, (size_t)nextTab * sizeof(int32_t));
        uint32_t nextMask = nextTab - 1;
        for (uint32_t i = 0; i < idx; ++i) {
            uint32_t s = items[i].hash & nextMask;
            while (newBuckets[s] >= 0) s = (s + 1) & nextMask;
            newBuckets[s] = (int32_t)i;
        }
        free(buckets);
        buckets = *bucketsPtr = newBuckets;
        tabCap = *tabCapPtr = nextTab;
        mask = nextMask;
        slot = h & mask;
        while (buckets[slot] >= 0) slot = (slot + 1) & mask;
    }
    QPPhraseBuildItem *dst = &items[idx];
    dst->rank = rank;
    dst->hash = h;
    dst->cLen = (uint8_t)cLen;
    dst->wLen = (uint8_t)wLen;
    memcpy(dst->code, cRaw, (size_t)cLen);
    dst->code[cLen] = '\0';
    memcpy(dst->word, wRaw, (size_t)wLen);
    dst->word[wLen] = '\0';
    buckets[slot] = (int32_t)idx;
    *countPtr = idx + 1;
}

- (NSDictionary<NSString *, NSArray *> *)activePhraseEntries {
    if (_paused || !_db || !_knownCodes.count || !_phrasesWords || !_phrasesPrefs) return nil;
    if (_phrasesCacheValid) return _cachedPhrases;
    [_phraseMap removeAllObjects];
    [_phraseMeta removeAllObjects];
    _phraseOverflow = NO;

    QPPrefBuildRow *prefs = NULL;
    int32_t *prefBuckets = NULL;
    uint32_t prefCount = 0, prefCap = 0, prefTabCap = 0;
    BOOL hasPinPref = NO;
    while (sqlite3_step(_phrasesPrefs) == SQLITE_ROW) {
        const unsigned char *cRaw = sqlite3_column_text(_phrasesPrefs, 0);
        int cLen = sqlite3_column_bytes(_phrasesPrefs, 0);
        const unsigned char *wRaw = sqlite3_column_text(_phrasesPrefs, 1);
        int wLen = sqlite3_column_bytes(_phrasesPrefs, 1);
        int state = sqlite3_column_int(_phrasesPrefs, 2);
        if (!cRaw || !wRaw || (state != WordPin && state >= 0)) continue;
        if (!pureLowercaseUTF8(cRaw, cLen) || !validPhraseWordUTF8(wRaw, wLen)) continue;
        if (prefCount == prefCap) {
            uint32_t nextCap = prefCap ? prefCap * 2 : 16;
            QPPrefBuildRow *grown = (QPPrefBuildRow *)realloc(prefs, (size_t)nextCap * sizeof(QPPrefBuildRow));
            if (!grown) break;
            prefs = grown;
            prefCap = nextCap;
        }
        uint32_t h = fnv1aStep(fnv1aStep(2166136261u, cRaw, cLen) ^ 0xFFu, wRaw, wLen);
        QPPrefBuildRow *pr = &prefs[prefCount++];
        pr->stamp = sqlite3_column_int64(_phrasesPrefs, 3);
        pr->hash = h;
        pr->state = state;
        pr->matched = 0;
        pr->cLen = (uint8_t)cLen;
        pr->wLen = (uint8_t)wLen;
        memcpy(pr->code, cRaw, (size_t)cLen);
        pr->code[cLen] = '\0';
        memcpy(pr->word, wRaw, (size_t)wLen);
        pr->word[wLen] = '\0';
        if (state == WordPin) hasPinPref = YES;
    }
    sqlite3_reset(_phrasesPrefs);

    if (prefCount > 0) {
        prefTabCap = 16;
        while (prefTabCap < prefCount * 2) prefTabCap *= 2;
        prefBuckets = (int32_t *)malloc((size_t)prefTabCap * sizeof(int32_t));
        if (prefBuckets) {
            memset(prefBuckets, 0xFF, (size_t)prefTabCap * sizeof(int32_t));
            uint32_t pMask = prefTabCap - 1;
            for (uint32_t i = 0; i < prefCount; ++i) {
                uint32_t s = prefs[i].hash & pMask;
                while (prefBuckets[s] >= 0) s = (s + 1) & pMask;
                prefBuckets[s] = (int32_t)i;
            }
        }
    }

    uint32_t itemCap = 512, itemCount = 0, tabCap = 1024;
    QPPhraseBuildItem *items = (QPPhraseBuildItem *)malloc((size_t)itemCap * sizeof(QPPhraseBuildItem));
    int32_t *buckets = (int32_t *)malloc((size_t)tabCap * sizeof(int32_t));
    if (!items || !buckets) {
        free(items);
        free(buckets);
        free(prefs);
        free(prefBuckets);
        return nil;
    }
    memset(buckets, 0xFF, (size_t)tabCap * sizeof(int32_t));

    while (sqlite3_step(_phrasesWords) == SQLITE_ROW) {
        const unsigned char *cRaw = sqlite3_column_text(_phrasesWords, 0);
        int cLen = sqlite3_column_bytes(_phrasesWords, 0);
        if (!cRaw || !pureLowercaseUTF8(cRaw, cLen)) continue;
        const unsigned char *wRaw = sqlite3_column_text(_phrasesWords, 1);
        int wLen = sqlite3_column_bytes(_phrasesWords, 1);
        if (!wRaw || !validPhraseWordUTF8(wRaw, wLen)) continue;
        int pref = 0;
        if (prefBuckets) {
            uint32_t h = fnv1aStep(fnv1aStep(2166136261u, cRaw, cLen) ^ 0xFFu, wRaw, wLen);
            uint32_t pMask = prefTabCap - 1;
            uint32_t s = h & pMask;
            while (prefBuckets[s] >= 0) {
                QPPrefBuildRow *pr = &prefs[prefBuckets[s]];
                if (pr->hash == h && pr->cLen == (uint8_t)cLen && pr->wLen == (uint8_t)wLen &&
                    memcmp(pr->code, cRaw, (size_t)cLen) == 0 && memcmp(pr->word, wRaw, (size_t)wLen) == 0) {
                    pr->matched = 1;
                    pref = pr->state;
                    break;
                }
                s = (s + 1) & pMask;
            }
            if (pref < 0) continue;
        }
        QPPhraseRank rank = {
            sqlite3_column_int64(_phrasesWords, 3),
            pref,
            sqlite3_column_int(_phrasesWords, 2),
            1
        };
        upsertPhraseBuildItem(&items, &itemCount, &itemCap, &buckets, &tabCap, cRaw, cLen, wRaw, wLen, rank);
    }
    sqlite3_reset(_phrasesWords);

    if (hasPinPref && _phrasesPinnedWords) {
        while (sqlite3_step(_phrasesPinnedWords) == SQLITE_ROW) {
            const unsigned char *cRaw = sqlite3_column_text(_phrasesPinnedWords, 0);
            int cLen = sqlite3_column_bytes(_phrasesPinnedWords, 0);
            const unsigned char *wRaw = sqlite3_column_text(_phrasesPinnedWords, 1);
            int wLen = sqlite3_column_bytes(_phrasesPinnedWords, 1);
            if (!cRaw || !wRaw || !pureLowercaseUTF8(cRaw, cLen) || !validPhraseWordUTF8(wRaw, wLen)) continue;
            if (prefBuckets) {
                uint32_t h = fnv1aStep(fnv1aStep(2166136261u, cRaw, cLen) ^ 0xFFu, wRaw, wLen);
                uint32_t pMask = prefTabCap - 1;
                uint32_t s = h & pMask;
                while (prefBuckets[s] >= 0) {
                    QPPrefBuildRow *pr = &prefs[prefBuckets[s]];
                    if (pr->hash == h && pr->cLen == (uint8_t)cLen && pr->wLen == (uint8_t)wLen &&
                        memcmp(pr->code, cRaw, (size_t)cLen) == 0 && memcmp(pr->word, wRaw, (size_t)wLen) == 0) {
                        pr->matched = 1;
                        break;
                    }
                    s = (s + 1) & pMask;
                }
            }
            QPPhraseRank rank = {
                sqlite3_column_int64(_phrasesPinnedWords, 3),
                WordPin,
                sqlite3_column_int(_phrasesPinnedWords, 2),
                1
            };
            upsertPhraseBuildItem(&items, &itemCount, &itemCap, &buckets, &tabCap, cRaw, cLen, wRaw, wLen, rank);
        }
        sqlite3_reset(_phrasesPinnedWords);

        for (uint32_t i = 0; i < prefCount; ++i) {
            QPPrefBuildRow *pr = &prefs[i];
            if (pr->state == WordPin && !pr->matched) {
                QPPhraseRank rank = {pr->stamp, WordPin, 4, 0};
                upsertPhraseBuildItem(&items, &itemCount, &itemCap, &buckets, &tabCap,
                                      (const unsigned char *)pr->code, pr->cLen,
                                      (const unsigned char *)pr->word, pr->wLen, rank);
            }
        }
    }

    if (itemCount > 256) {
        _phraseOverflow = YES;
        qsort(items, itemCount, sizeof(QPPhraseBuildItem), comparePhraseBuildItems);
    }
    uint32_t take = itemCount > 256 ? 256 : itemCount;
    for (uint32_t i = 0; i < take; ++i) {
        QPPhraseBuildItem *it = &items[i];
        NSString *code = [NSString stringWithUTF8String:it->code];
        NSString *word = [NSString stringWithUTF8String:it->word];
        if (!code || !word) continue;
        QPPhraseMeta *meta = [QPPhraseMeta new];
        meta->rank = it->rank;
        _phraseMeta[code] = meta;
        _phraseMap[code] = @[word, @(phraseEntryCost(it->rank.uses, it->rank.pref))];
    }

    free(items);
    free(buckets);
    free(prefs);
    free(prefBuckets);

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
        if (_phrasesCacheValid && pureLowercasePinyinCode(code)) {
            [self applyIncrementalPhraseUpdates:[NSSet setWithObject:code]];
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
    [_phraseMeta removeAllObjects];
    _cachedPhrases = nil;
    _phrasesCacheValid = YES;
    _phraseOverflow = NO;
    sqlite3_wal_checkpoint_v2(_db, NULL, SQLITE_CHECKPOINT_TRUNCATE, NULL, NULL);
    ++_generation;
    ++_epoch;
    return YES;
}
@end
