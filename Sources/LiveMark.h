#pragma once
#import <Foundation/Foundation.h>

// Only used for the uninterrupted writer. No IPC, retained text or timers.
static inline BOOL QPSelectionFitsLiveMark(NSRange selection, NSRange mark, NSRange relative) {
    if (selection.location >= NSNotFound || selection.length > NSNotFound - selection.location) return NO;
    if (!selection.length) return YES;
    return (selection.location >= mark.location &&
            selection.location - mark.location == relative.location &&
            selection.length == relative.length) ||
           NSEqualRanges(selection, mark) || NSMaxRange(selection) <= mark.location ||
           selection.location >= NSMaxRange(mark);
}

// During a shortening edit the host may still place its caret at the
// preceding end. A disjoint selection cannot verify an old span.
static inline BOOL QPSelectionAtOldMark(NSRange selection, NSRange mark) {
    return NSEqualRanges(selection, mark) ||
           (selection.location == NSMaxRange(mark) && !selection.length);
}

// A partial echo carries less evidence than a full match. When the host
// has moved the mark, require the caret to have moved with it. A newly
// reported range must also be consistent with the first observed caret.
static inline BOOL QPLiveMarkFitsAnchor(NSRange mark, NSRange selection, NSRange relative,
                                        NSRange expected, BOOL located, NSUInteger firstCursor) {
    if (mark.length > expected.length || !QPSelectionFitsLiveMark(selection, mark, relative)) return NO;
    if (located && mark.location == expected.location) {
        // A lagging range may trail the local caret by several letters.
        return mark.length == expected.length || selection.length ||
               (selection.location >= mark.location && selection.location <= NSMaxRange(expected));
    }
    BOOL follows = NSEqualRanges(selection, mark) ||
        (selection.location >= mark.location && selection.length == relative.length &&
         selection.location - mark.location == MIN(relative.location, mark.length));
    if (!follows) return NO;
    if (!located) {
        return firstCursor == NSNotFound || firstCursor == mark.location ||
               firstCursor == NSMaxRange(mark);
    }
    // A remote relocation requires a matching text echo, not just a caret.
    NSUInteger distance = MAX(mark.location, expected.location) - MIN(mark.location, expected.location);
    return distance <= 2;
}
