#import "Layout.h"

CandidateLayout positionCandidates(NSRect visible, NSRect caret, const CGFloat widths[PageSize],
                                   NSInteger start, NSInteger total, CGFloat leading) {
    CandidateLayout result = {0};
    if (start < 0 || start >= total) return result;
    result.count = MIN(PageSize, total-start);
    result.canGoBack = start > 0;
    result.canGoForward = start + PageSize < total;
    CGFloat controls = total > PageSize ? 48 : 0;
    CGFloat available = NSWidth(visible)-10-leading-controls-2*(result.count-1);
    CGFloat minimum = MIN(54, floor(available/result.count));
    CGFloat x = 5+leading;
    for (NSInteger i = 0; i < result.count; i++) {
        CGFloat width = MIN(ceil(widths[i])+30, available-minimum*(result.count-1-i));
        result.choices[i] = NSMakeRect(x,5,width,30);
        x += width+2;
        available -= width;
    }
    if (controls) {
        result.previous = NSMakeRect(x, 4, 24, 32);
        result.next = NSMakeRect(x+24, 4, 24, 32);
    }
    CGFloat width = x+3+controls;
    CGFloat left = MAX(NSMinX(visible), MIN(NSMinX(caret), NSMaxX(visible)-width));
    CGFloat bottom = NSMinY(caret)-44;
    if (bottom < NSMinY(visible)) bottom = NSMaxY(caret)+4;
    bottom = MIN(bottom, NSMaxY(visible)-40);
    result.frame = NSMakeRect(round(left), round(bottom), width, 40);
    return result;
}

NSInteger choiceAtPoint(CandidateLayout layout, NSPoint point) {
    for (NSInteger i = 0; i < layout.count; i++)
        if (NSPointInRect(point, layout.choices[i])) return i;
    if (layout.canGoBack && NSPointInRect(point, layout.previous)) return PreviousPage;
    if (layout.canGoForward && NSPointInRect(point, layout.next)) return NextPage;
    return NSNotFound;
}
