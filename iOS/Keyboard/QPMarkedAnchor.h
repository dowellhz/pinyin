#import <Foundation/Foundation.h>
#include <string.h>

enum { QPMarkedAnchorWindow = 16 };

// Irreversible FNV-1a rolling hash anchor around the marked insertion point.
// Stores ZERO host characters or NSStrings in memory and is completely skipped during secure input.
typedef struct {
    uint64_t beforeSuffixHashes[QPMarkedAnchorWindow + 1];
    uint64_t afterPrefixHash;
    uint64_t activeBeforeHash;
    uint64_t prevActiveBeforeHash;
    uint8_t beforeTailCap;
    uint8_t afterHeadLen;
    uint8_t activeBeforeLen;
    uint8_t prevActiveBeforeLen;
    BOOL valid;
    BOOL beforeNonEmpty;
    BOOL afterNonEmpty;
    BOOL hasPrevActive;
} QPMarkedAnchorState;

static inline uint64_t QPFnv1aStepRange(uint64_t h, NSString *s, NSRange range) {
    for (NSUInteger i = 0; i < range.length; ++i) {
        h ^= (uint64_t)[s characterAtIndex:range.location + i];
        h *= 1099511628211ULL;
    }
    return h;
}

static inline uint64_t QPFnv1aTailHash(NSString *s, NSUInteger *outWindowLen) {
    NSUInteger len = s.length;
    NSUInteger win = MIN(len, (NSUInteger)QPMarkedAnchorWindow);
    if (outWindowLen) *outWindowLen = win;
    return QPFnv1aStepRange(14695981039346656037ULL, s, NSMakeRange(len - win, win));
}

static inline uint64_t QPFnv1aHeadHash(NSString *s, NSUInteger *outWindowLen) {
    NSUInteger len = s.length;
    NSUInteger win = MIN(len, (NSUInteger)QPMarkedAnchorWindow);
    if (outWindowLen) *outWindowLen = win;
    return QPFnv1aStepRange(14695981039346656037ULL, s, NSMakeRange(0, win));
}

static inline void QPCaptureMarkedAnchorOrigin(QPMarkedAnchorState *st, NSString *before, NSString *after) {
    memset(st, 0, sizeof(*st));
    st->valid = YES;
    NSUInteger bLen = before.length;
    NSUInteger bWin = MIN(bLen, (NSUInteger)QPMarkedAnchorWindow);
    st->beforeNonEmpty = (bLen > 0);
    st->beforeTailCap = (uint8_t)bWin;
    for (NSUInteger k = 0; k <= bWin; ++k) {
        st->beforeSuffixHashes[k] = QPFnv1aStepRange(14695981039346656037ULL, before, NSMakeRange(bLen - k, k));
    }
    NSUInteger aWin = 0;
    st->afterNonEmpty = (after.length > 0);
    st->afterPrefixHash = QPFnv1aHeadHash(after, &aWin);
    st->afterHeadLen = (uint8_t)aWin;
}

static inline void QPUpdateMarkedAnchorPending(QPMarkedAnchorState *st, NSString *pending) {
    if (!st->valid) return;
    if (st->activeBeforeLen > 0 || st->activeBeforeHash != 0) {
        st->prevActiveBeforeLen = st->activeBeforeLen;
        st->prevActiveBeforeHash = st->activeBeforeHash;
        st->hasPrevActive = YES;
    }
    NSUInteger m = pending.length;
    NSUInteger mWin = MIN(m, (NSUInteger)QPMarkedAnchorWindow);
    NSUInteger takeOrig = MIN((NSUInteger)st->beforeTailCap, (NSUInteger)QPMarkedAnchorWindow - mWin);
    st->activeBeforeLen = (uint8_t)(takeOrig + mWin);
    st->activeBeforeHash = QPFnv1aStepRange(st->beforeSuffixHashes[takeOrig], pending, NSMakeRange(m - mWin, mWin));
}

static inline BOOL QPMarkedAnchorMatchesActiveBefore(const QPMarkedAnchorState *st, NSString *nowBefore) {
    NSUInteger bWin = 0;
    uint64_t bHash = QPFnv1aTailHash(nowBefore, &bWin);
    return bWin == st->activeBeforeLen && bHash == st->activeBeforeHash;
}

static inline BOOL QPMarkedAnchorMatchesSurroundingContext(const QPMarkedAnchorState *st,
                                                           NSString *nowBefore,
                                                           NSString *nowAfter,
                                                           BOOL proxyReportedMarkedPresence,
                                                           BOOL proxyHasTextOrSelection,
                                                           BOOL allowRecentPrevActive) {
    if (!st->valid) return NO;
    NSUInteger bWin = 0, aWin = 0;
    uint64_t bHash = QPFnv1aTailHash(nowBefore, &bWin);
    uint64_t aHash = QPFnv1aHeadHash(nowAfter, &aWin);
    BOOL sameBefore = (bWin == st->beforeTailCap && bHash == st->beforeSuffixHashes[st->beforeTailCap]) ||
                      (bWin == st->activeBeforeLen && bHash == st->activeBeforeHash) ||
                      (allowRecentPrevActive && st->hasPrevActive &&
                       bWin == st->prevActiveBeforeLen && bHash == st->prevActiveBeforeHash);
    BOOL sameAfter = (aWin == st->afterHeadLen && aHash == st->afterPrefixHash);
    BOOL nowHasAnyText = proxyHasTextOrSelection || nowBefore.length > 0 || nowAfter.length > 0;
    BOOL wiped = (proxyReportedMarkedPresence || st->beforeNonEmpty || st->afterNonEmpty) && !nowHasAnyText;
    return !wiped && sameBefore && sameAfter;
}
