#import "Learning.h"
#import <sqlite3.h>

@implementation LearnedWords {
    sqlite3 *_db;
    sqlite3_stmt *_read, *_write;
    NSUInteger _transactions;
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
        "PRAGMA cache_size=-256; PRAGMA secure_delete=ON; PRAGMA synchronous=NORMAL;"
        "CREATE TABLE IF NOT EXISTS words (code TEXT, word TEXT, uses INTEGER,"
        " UNIQUE(code,word));", NULL, NULL, NULL) != SQLITE_OK) return nil;
    if (sqlite3_prepare_v2(_db,
        "SELECT word,uses FROM words WHERE code=?1 ORDER BY uses DESC,rowid DESC LIMIT 8",
        -1, &_read, NULL) != SQLITE_OK) return nil;
    if (sqlite3_prepare_v2(_db,
        "INSERT OR REPLACE INTO words(code,word,uses) VALUES(?1,?2,"
        " MIN(64,1+COALESCE((SELECT uses FROM words WHERE code=?1 AND word=?2),0)))",
        -1, &_write, NULL) != SQLITE_OK) return nil;
    return self;
}

- (void)dealloc {
    sqlite3_finalize(_read);
    sqlite3_finalize(_write);
    if (_db) sqlite3_close(_db);
}

- (void)setPaused:(BOOL)value {
    if (_paused != value) ++_generation;
    _paused = value;
}

static BOOL valid(NSString *code, NSString *word) {
    if (!code.length || code.length > MaxInput || !word.length || word.length > 6) return NO;
    for (NSUInteger i=0; i < code.length; ++i) {
        unichar c = [code characterAtIndex:i];
        if (c != '\'' && (c < 'a' || c > 'z')) return NO;
    }
    for (NSUInteger i=0; i < word.length; ++i) {
        unichar c = [word characterAtIndex:i];
        if (c < 0x4e00 || c > 0x9fff) return NO;
    }
    return YES;
}

- (void)record:(NSDictionary<NSString *,NSString *> *)entries {
    if (_paused || !entries.count || sqlite3_exec(_db,"BEGIN IMMEDIATE",NULL,NULL,NULL) != SQLITE_OK) return;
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
    // Replacing a word gives it a new rowid. Drop oldest entries in small
    // batches, without storing timestamps or a per-keystroke event log.
    if ((_transactions++ % 32) == 0) {
        ok = ok && sqlite3_exec(_db,
           "DELETE FROM words WHERE rowid <= (SELECT rowid FROM words ORDER BY rowid DESC LIMIT 1 OFFSET 4000)",
           NULL,NULL,NULL) == SQLITE_OK;
    }
    if (!ok || sqlite3_exec(_db,"COMMIT",NULL,NULL,NULL) != SQLITE_OK)
        sqlite3_exec(_db,"ROLLBACK",NULL,NULL,NULL);
}

- (NSArray<Candidate *> *)rank:(NSArray<Candidate *> *)items input:(NSString *)input {
    if (!input.length || _paused) return items;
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
        BOOL once = sqlite3_column_int(_read,1) < 2;
        if (once && existing == 0 && ranked.firstObject.consumed == input.length) {
            position = MAX(1,position);
            continue;
        }
        if (existing != NSNotFound) [ranked removeObjectAtIndex:existing];
        if (once && ranked.firstObject.consumed == input.length) position = MAX(1,position);
        Candidate *choice = [Candidate new];
        choice.text = word;
        choice.consumed = input.length;
        position = MIN(position,ranked.count);
        [ranked insertObject:choice atIndex:position++];
    }
    sqlite3_reset(_read);
    return ranked ?: items;
}

- (NSArray<NSString *> *)frequentPhrases {
    if (_paused) return @[];
    sqlite3_stmt *query=NULL;
    const char *sql="SELECT word FROM words WHERE length(word)>1 GROUP BY word "
                    "HAVING SUM(uses)>1 ORDER BY SUM(uses) DESC, MAX(rowid) DESC LIMIT 24";
    if (sqlite3_prepare_v2(_db,sql,-1,&query,NULL)!=SQLITE_OK) return @[];
    NSMutableArray *list=[NSMutableArray array];
    while (sqlite3_step(query)==SQLITE_ROW) {
        const unsigned char *value=sqlite3_column_text(query,0);
        if (value) [list addObject:[NSString stringWithUTF8String:(const char *)value]];
    }
    sqlite3_finalize(query);
    return list;
}

- (BOOL)erase {
    ++_generation;
    return sqlite3_exec(_db,"DELETE FROM words",NULL,NULL,NULL) == SQLITE_OK;
}
@end
