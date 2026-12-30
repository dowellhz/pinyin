#import "Layout.h"

static CandidateLayout arrangeCandidates(NSRect visible, NSRect caret, const CGFloat *widths,
                                   NSInteger start, NSInteger total, CGFloat leading,
                                   BOOL expanded, NSInteger columns, CGFloat fontSize, BOOL vertical) {
    CandidateLayout result = {0};
    if (start < 0 || start >= total) return result;
    if (columns != 5 && columns != 7) columns = PageSize;
    CGFloat pitch = 32 + MAX(0, fontSize - 16);
    NSInteger capacity = expanded ? columns * 3 : columns;
    if (vertical) columns = 1;
    result.count = MIN(capacity, total-start);
    NSInteger rows = (result.count + columns-1)/columns;
    result.canGoBack = start > 0;
    result.canGoForward = start + capacity < total;
    CGFloat controls = total > capacity ? 48 : 0;
    CGFloat height = 8 + pitch*rows;
    CGFloat width = 0;
    for (NSInteger row=0; row<rows; ++row) {
        NSInteger count = MIN(columns, result.count-row*columns);
        CGFloat available = NSWidth(visible)-10-leading-controls-2*(count-1);
        // Give short labels their natural width and share the remaining space
        // between long ones, so the last suggestion never gets just an ellipsis.
        CGFloat cap = floor(available/count);
        for (NSInteger pass=0; pass<count; ++pass) {
            CGFloat remaining=available;
            NSInteger flexible=count;
            for (NSInteger i=0; i<count; ++i) {
                CGFloat natural=ceil(widths[row*columns+i])+30;
                if (natural<=cap) { remaining-=natural; --flexible; }
            }
            if (!flexible || floor(remaining/flexible)<=cap) break;
            cap=floor(remaining/flexible);
        }
        CGFloat x = 5+leading;
        for (NSInteger i=0; i<count; ++i) {
            NSInteger k = row*columns+i;
            CGFloat w = MIN(ceil(widths[k])+30, cap);
            result.choices[k] = NSMakeRect(x,5+(rows-row-1)*pitch,w,pitch-2);
            x += w+2;
        }
        width = MAX(width,x+3+controls);
    }
    if (vertical) {
        for (NSInteger i = 0; i < result.count; ++i)
            result.choices[i].size.width = width - controls - leading - 10;
    }
    if (controls) {
        result.previous = NSMakeRect(width-51, 4+(rows-1)*pitch/2, 24, pitch);
        result.next = NSMakeRect(width-27, 4+(rows-1)*pitch/2, 24, pitch);
    }
    CGFloat left = MAX(NSMinX(visible), MIN(NSMinX(caret), NSMaxX(visible)-width));
    CGFloat bottom = NSMinY(caret)-height-4;
    if (bottom < NSMinY(visible)) bottom = NSMaxY(caret)+4;
    bottom = MAX(NSMinY(visible), MIN(bottom, NSMaxY(visible)-height));
    result.frame = NSMakeRect(round(left), round(bottom), width, height);
    return result;
}

CandidateLayout layoutVerticalCandidates(NSRect visible, NSRect caret, const CGFloat *widths,
                                          NSInteger start, NSInteger total, CGFloat leading,
                                          NSInteger count, CGFloat fontSize) {
    return arrangeCandidates(visible,caret,widths,start,total,leading,NO,count,fontSize,YES);
}

CandidateLayout layoutCandidates(NSRect visible, NSRect caret, const CGFloat *widths,
                                  NSInteger start, NSInteger total, CGFloat leading,
                                  BOOL expanded, NSInteger columns, CGFloat fontSize) {
    return arrangeCandidates(visible,caret,widths,start,total,leading,expanded,columns,fontSize,NO);
}

CandidateLayout positionCandidates(NSRect visible, NSRect caret, const CGFloat *widths,
                                   NSInteger start, NSInteger total, CGFloat leading, BOOL expanded) {
    return layoutCandidates(visible, caret, widths, start, total, leading, expanded, PageSize, 16);
}

NSInteger choiceAtPoint(CandidateLayout layout, NSPoint point) {
    for (NSInteger i = 0; i < layout.count; i++)
        if (NSPointInRect(point, layout.choices[i])) return i;
    if (layout.canGoBack && NSPointInRect(point, layout.previous)) return PreviousPage;
    if (layout.canGoForward && NSPointInRect(point, layout.next)) return NextPage;
    return NSNotFound;
}
