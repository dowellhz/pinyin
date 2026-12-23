#import "Engine.h"

enum { PreviousPage = -1, NextPage = -2 };
typedef struct {
    NSRect frame, choices[GridSize], previous, next;
    NSInteger count;
    BOOL canGoBack, canGoForward;
} CandidateLayout;

CandidateLayout positionCandidates(NSRect visible, NSRect caret, const CGFloat *widths,
                                   NSInteger start, NSInteger total, CGFloat leading,
                                   BOOL expanded, CGFloat previewHeight);
NSInteger choiceAtPoint(CandidateLayout layout, NSPoint point);
