#import "Engine.h"

enum { PreviousPage = -1, NextPage = -2 };
typedef struct {
    NSRect frame, choices[PageSize], previous, next;
    NSInteger count;
    BOOL canGoBack, canGoForward;
} CandidateLayout;

CandidateLayout positionCandidates(NSRect visible, NSRect caret, const CGFloat widths[PageSize],
                                   NSInteger start, NSInteger total, CGFloat leading);
NSInteger choiceAtPoint(CandidateLayout layout, NSPoint point);
