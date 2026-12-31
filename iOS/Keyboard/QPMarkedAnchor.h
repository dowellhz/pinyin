#pragma once
#import <Foundation/Foundation.h>
#include <CommonCrypto/CommonHMAC.h>
#include <stdlib.h>
#include <string.h>

enum { QPMarkedAnchorWindow = 16 };

typedef struct {
    uint8_t length;
    uint8_t bytes[CC_SHA256_DIGEST_LENGTH];
} QPAnchorTag;

// Keep a single tag for each side of the insertion point. Pending text
// changes independently, including one late echo during a proxy transaction.
typedef struct {
    uint8_t key[32];
    QPAnchorTag before, after, pending, previous;
    BOOL valid;
} QPMarkedAnchorState;

static inline void QPScrubAnchorBytes(void *buffer, size_t count) {
    volatile uint8_t *bytes = (volatile uint8_t *)buffer;
    while (count--) *bytes++ = 0;
}

static inline void QPClearMarkedAnchor(QPMarkedAnchorState *state) {
    QPScrubAnchorBytes(state, sizeof(*state));
}

static inline QPAnchorTag QPAnchorTagForRange(const QPMarkedAnchorState *state,
                                              NSString *text, NSRange range) {
    QPAnchorTag result = {0, {0}};
    if (!range.length) return result;
    NSCAssert(range.length <= QPMarkedAnchorWindow, @"Anchor window exceeded");
    unichar window[QPMarkedAnchorWindow];
    [text getCharacters:window range:range];
    result.length = (uint8_t)range.length;
    CCHmac(kCCHmacAlgSHA256, state->key, sizeof(state->key), window,
           range.length * sizeof(unichar), result.bytes);
    QPScrubAnchorBytes(window, sizeof(window));
    return result;
}

static inline QPAnchorTag QPAnchorTail(const QPMarkedAnchorState *state, NSString *text, NSUInteger end) {
    NSUInteger length = MIN(end, (NSUInteger)QPMarkedAnchorWindow);
    return QPAnchorTagForRange(state, text, NSMakeRange(end - length, length));
}

static inline BOOL QPAnchorTagEqual(QPAnchorTag a, QPAnchorTag b) {
    return a.length == b.length && memcmp(a.bytes, b.bytes, sizeof(a.bytes)) == 0;
}

static inline void QPCaptureMarkedAnchorOrigin(QPMarkedAnchorState *st, NSString *before, NSString *after) {
    QPClearMarkedAnchor(st);
    arc4random_buf(st->key, sizeof(st->key));
    st->before = QPAnchorTail(st, before, before.length);
    st->after = QPAnchorTagForRange(st, after, NSMakeRange(0, MIN(after.length, (NSUInteger)QPMarkedAnchorWindow)));
    st->valid = YES;
}

static inline void QPUpdateMarkedAnchorPending(QPMarkedAnchorState *st, NSString *pending) {
    if (!st->valid) return;
    st->previous = st->pending;
    st->pending = QPAnchorTail(st, pending, pending.length);
}

static inline BOOL QPAnchorMatchesPending(const QPMarkedAnchorState *st, NSString *before, QPAnchorTag pending) {
    if (!st->valid || !pending.length || before.length < pending.length) return NO;
    NSUInteger start = before.length - pending.length;
    if (!QPAnchorTagEqual(pending, QPAnchorTagForRange(st, before, NSMakeRange(start, pending.length)))) return NO;
    // A full window of preedit leaves no reliable host prefix in a truncated proxy response.
    return pending.length == QPMarkedAnchorWindow || QPAnchorTagEqual(st->before, QPAnchorTail(st, before, start));
}

static inline BOOL QPMarkedAnchorMatchesActiveBefore(const QPMarkedAnchorState *st, NSString *nowBefore) {
    return QPAnchorMatchesPending(st, nowBefore, st->pending);
}

static inline BOOL QPMarkedAnchorMatchesSurroundingContext(const QPMarkedAnchorState *st,
                                                           NSString *nowBefore,
                                                           NSString *nowAfter,
                                                           BOOL proxyReportedMarkedPresence,
                                                           BOOL proxyHasTextOrSelection,
                                                           BOOL allowRecentPrevActive) {
    if (!st->valid) return NO;
    if (!proxyHasTextOrSelection && !nowBefore.length && !nowAfter.length &&
        (proxyReportedMarkedPresence || st->before.length || st->after.length)) return NO;
    NSRange head = NSMakeRange(0, MIN(nowAfter.length, (NSUInteger)QPMarkedAnchorWindow));
    if (!QPAnchorTagEqual(st->after, QPAnchorTagForRange(st, nowAfter, head))) return NO;
    return QPAnchorTagEqual(st->before, QPAnchorTail(st, nowBefore, nowBefore.length)) ||
           QPMarkedAnchorMatchesActiveBefore(st, nowBefore) ||
           (allowRecentPrevActive && QPAnchorMatchesPending(st, nowBefore, st->previous));
}
