#import "Panel.h"
#import "QPCharUtils.h"

// The accent is local to the strip, independent of the macOS accent color.
static NSColor *inkColor(unsigned rgb) {
    return [NSColor colorWithSRGBRed:((rgb >> 16) & 255)/255.0 green:((rgb >> 8) & 255)/255.0
                               blue:(rgb & 255)/255.0 alpha:1];
}

static NSFont *syllableFont(void) {
    static NSFont *f;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ f = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium]; });
    return f;
}

static NSFont *digitFont(void) {
    static NSFont *f;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ f = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular]; });
    return f;
}

static NSParagraphStyle *truncatingParagraphStyle(void) {
    static NSParagraphStyle *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableParagraphStyle *m = [NSMutableParagraphStyle new];
        m.lineBreakMode = NSLineBreakByTruncatingTail;
        s = [m copy];
    });
    return s;
}

@interface CandidateStrip ()
@property(nonatomic, copy) NSArray<NSString *> *labels;
@property(nonatomic) NSInteger selected;
@property(nonatomic, copy) NSString *syllableLabel;
@property(nonatomic, copy) void (^click)(NSInteger);
@end

@implementation CandidateStrip {
    // NSView owns -layout. Do not synthesize a structure-returning getter for it.
    CandidateLayout _geometry;
    BOOL _predicting;
    NSInteger _columns;
    NSDictionary *_wordStyle;
    NSFont *_noteFont;
    NSDictionary *_noteMeasureStyle;
    NSMutableDictionary<NSString *, NSNumber *> *_widthCache;
    NSRect _lastVisible;
    NSRect _lastCaret;
    NSInteger _lastTotal;
    NSInteger _lastStart;
    BOOL _lastExpanded, _vertical;
}
- (NSRect)prepare:(id<CandidateSource>)session inFrame:(NSRect)visible near:(NSRect)caret changed:(BOOL *)outChanged {
    self.candidateMenu=nil;
    BOOL predicting = [session respondsToSelector:@selector(predicting)] && session.predicting;
    NSInteger start = session.pageStart;
    BOOL expanded = [session respondsToSelector:@selector(expanded)] && session.expanded;
    BOOL vertical = [session respondsToSelector:@selector(vertical)] && session.vertical;
    if (vertical) expanded = NO;
    NSInteger total = (NSInteger)session.items.count;
    NSInteger columns = [session respondsToSelector:@selector(candidateCount)] ? session.candidateCount : PageSize;
    if (columns != 5 && columns != 7) columns = PageSize;
    NSInteger size = [session respondsToSelector:@selector(candidateFontSize)] ? session.candidateFontSize : 16;
    if (size < 13 || size > 24) size = 16;
    NSInteger count = MIN(expanded ? 3 * columns : columns, total - start);
    NSString *syl = [session respondsToSelector:@selector(syllableLabel)] ? session.syllableLabel : nil;
    NSInteger sel = session.selection - start;

    NSMutableArray<NSString *> *labels = [NSMutableArray arrayWithCapacity:(NSUInteger)MAX(0, count)];
    for (NSInteger i = 0; i < count; ++i) {
        Candidate *candidate = session.items[start+i];
        NSString *rawText = [session respondsToSelector:@selector(displayTextForCandidate:)] ?
            [session displayTextForCandidate:candidate] : candidate.text ?: @"";
        NSString *label = [rawText rangeOfString:@"\n"].location != NSNotFound
                        ? [rawText stringByReplacingOccurrencesOfString:@"\n" withString:@" "]
                        : rawText;
        [labels addObject:label];
    }

    NSFont *font = _wordStyle[NSFontAttributeName];
    if (_labels && _vertical == vertical && _columns == columns && font.pointSize == size && _predicting == predicting && _selected == sel &&
        _lastStart == start && _lastTotal == total && _lastExpanded == expanded &&
        NSEqualRects(_lastVisible, visible) && NSEqualRects(_lastCaret, caret) &&
        ((_syllableLabel == syl) || (_syllableLabel && syl && [_syllableLabel isEqualToString:syl])) &&
        [_labels isEqualToArray:labels]) {
        if (outChanged) *outChanged = NO;
        return _geometry.frame;
    }

    _predicting = predicting;
    _lastVisible = visible;
    _lastCaret = caret;
    _lastStart = start;
    _lastTotal = total;
    _lastExpanded = expanded;
    _vertical = vertical;

    _columns = columns;
    if (font.pointSize != size) {
        _wordStyle = @{NSFontAttributeName:[NSFont systemFontOfSize:size]};
        _noteFont = [NSFont systemFontOfSize:MAX(11.0, round(size * 0.78)) weight:NSFontWeightRegular];
        _noteMeasureStyle = @{NSFontAttributeName: _noteFont, NSBaselineOffsetAttributeName: @(0.5)};
        _widthCache = [NSMutableDictionary dictionaryWithCapacity:128];
    } else if (!_widthCache) {
        _widthCache = [NSMutableDictionary dictionaryWithCapacity:128];
    } else if (_widthCache.count > 256) {
        [_widthCache removeAllObjects];
    }
    static NSDictionary *sylMeasureStyle;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sylMeasureStyle = @{NSFontAttributeName: syllableFont()};
    });

    CGFloat widths[GridSize] = {0};
    for (NSInteger i = 0; i < count; ++i) {
        NSString *lbl = labels[(NSUInteger)i];
        NSNumber *cachedW = _widthCache[lbl];
        if (cachedW) {
            widths[i] = cachedW.doubleValue;
        } else {
            NSAttributedString *styled = QPStyledCandidateLabel(lbl, _wordStyle, _noteMeasureStyle);
            CGFloat w = styled ? (ceil(styled.size.width) + 2.0) : [lbl sizeWithAttributes:_wordStyle].width;
            _widthCache[lbl] = @(w);
            widths[i] = w;
        }
    }
    self.syllableLabel = syl;
    CGFloat leading = 0;
    if (_syllableLabel.length) {
        leading = ceil([_syllableLabel sizeWithAttributes:sylMeasureStyle].width)+23;
    }
    _geometry = vertical ? layoutVerticalCandidates(visible, caret, widths, start, total, leading, columns, size)
                         : layoutCandidates(visible, caret, widths, start, total, leading, expanded, columns, size);
    self.labels = labels;
    self.selected = sel;
    if (outChanged) *outChanged = YES;
    return _geometry.frame;
}
- (NSRect)prepare:(id<CandidateSource>)session inFrame:(NSRect)visible near:(NSRect)caret {
    return [self prepare:session inFrame:visible near:caret changed:NULL];
}
- (void)resetContents {
    self.labels=nil;
    self.click=nil;
    self.candidateMenu=nil;
    self.syllableLabel=nil;
}
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (NSMenu *)menuForEvent:(NSEvent *)event {
    if (!_candidateMenu) return nil;
    NSInteger hit=choiceAtPoint(_geometry,[self convertPoint:event.locationInWindow fromView:nil]);
    return hit>=0 && hit<_geometry.count ? _candidateMenu(hit) : nil;
}
- (void)mouseDown:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    NSInteger hit = choiceAtPoint(_geometry, p);
    if (hit != NSNotFound && _click) _click(hit);
}
- (void)drawChevron:(NSRect)rect direction:(int)direction color:(NSColor *)color {
    CGFloat x = NSMidX(rect), y = NSMidY(rect);
    NSBezierPath *path = [NSBezierPath bezierPath];
    [path moveToPoint:NSMakePoint(x-2*direction, y+4)];
    [path lineToPoint:NSMakePoint(x+2*direction, y)];
    [path lineToPoint:NSMakePoint(x-2*direction, y-4)];
    path.lineWidth = 1.25;
    path.lineCapStyle = NSLineCapStyleRound;
    path.lineJoinStyle = NSLineJoinStyleRound;
    [color setStroke];
    [path stroke];
}
- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    self.needsDisplay = YES;
}
- (void)drawRect:(NSRect)dirtyRect {
    NSAppearanceName appearance = [self.effectiveAppearance bestMatchFromAppearancesWithNames:
        @[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]];
    BOOL dark = [appearance isEqual:NSAppearanceNameDarkAqua];
    BOOL contrast = NSWorkspace.sharedWorkspace.accessibilityDisplayShouldIncreaseContrast;
    NSColor *paper = inkColor(dark ? 0x282b29 : 0xfefefd);
    NSColor *text = inkColor(dark ? 0xebece9 : 0x303531);
    NSColor *secondary = contrast ? text : inkColor(dark ? 0xa1aaa5 : 0x777f7b);
    NSColor *accent = inkColor(dark ? 0x9ce1c0 : 0x146743);
    NSColor *highlight = inkColor(dark ? 0x334d40 : 0xe3f4ea);
    NSColor *edge = [text colorWithAlphaComponent:contrast ? .5 : .16];
    NSBezierPath *border = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds,.5,.5)
                                                          xRadius:11 yRadius:11];
    [paper setFill];
    [border fill];
    [edge setStroke];
    border.lineWidth = contrast ? 1 : .65;
    [border stroke];
    if (_geometry.canGoBack || _geometry.canGoForward) {
        NSColor *disabled = [secondary colorWithAlphaComponent:.35];
        [self drawChevron:_geometry.previous direction:-1 color:_geometry.canGoBack ? secondary : disabled];
        [self drawChevron:_geometry.next direction:1 color:_geometry.canGoForward ? secondary : disabled];
    }
    if (_syllableLabel.length) {
        [_syllableLabel drawAtPoint:NSMakePoint(12,13) withAttributes:@{
            NSFontAttributeName:syllableFont(),
            NSForegroundColorAttributeName:accent}];
        [edge setFill];
        [NSBezierPath fillRect:NSMakeRect(NSMinX(_geometry.choices[0])-6,11,1,18)];
    }
    static NSString *const kDigits[9] = {@"1",@"2",@"3",@"4",@"5",@"6",@"7",@"8",@"9"};
    NSFont *dFont = digitFont();
    NSFont *wFont = _wordStyle[NSFontAttributeName];
    NSParagraphStyle *style = truncatingParagraphStyle();
    NSDictionary *activeDigitAttrs = @{NSFontAttributeName: dFont, NSForegroundColorAttributeName: accent};
    NSDictionary *idleDigitAttrs = @{NSFontAttributeName: dFont, NSForegroundColorAttributeName: secondary};
    NSDictionary *activeWordAttrs = @{NSFontAttributeName: wFont, NSForegroundColorAttributeName: accent, NSParagraphStyleAttributeName: style};
    NSDictionary *idleWordAttrs = @{NSFontAttributeName: wFont, NSForegroundColorAttributeName: text, NSParagraphStyleAttributeName: style};
    NSFont *nFont = _noteFont ?: [NSFont systemFontOfSize:12.5 weight:NSFontWeightRegular];
    NSDictionary *activeNoteAttrs = @{NSFontAttributeName: nFont, NSForegroundColorAttributeName: [accent colorWithAlphaComponent:0.82],
                                      NSBaselineOffsetAttributeName: @(0.5), NSParagraphStyleAttributeName: style};
    NSDictionary *idleNoteAttrs = @{NSFontAttributeName: nFont, NSForegroundColorAttributeName: secondary,
                                    NSBaselineOffsetAttributeName: @(0.5), NSParagraphStyleAttributeName: style};
    for (NSInteger i = 0; i < _geometry.count; ++i) {
        BOOL active = i == _selected;
        NSRect box = _geometry.choices[i];
        if (active) {
            NSBezierPath *shape = [NSBezierPath bezierPathWithRoundedRect:box xRadius:7 yRadius:7];
            [highlight setFill];
            [shape fill];
            if (contrast) { [accent setStroke]; [shape stroke]; }
        }
        NSString *number = _predicting ? @"⇥" : (i/_columns == _selected/_columns ? kDigits[i % _columns] : @"");
        if (number.length) {
            [number drawAtPoint:NSMakePoint(NSMinX(box)+8, NSMidY(box)-7)
                 withAttributes:(active ? activeDigitAttrs : idleDigitAttrs)];
        }
        NSRect line = NSMakeRect(NSMinX(box)+20, NSMidY(box)-ceil(wFont.pointSize/2)-3, MAX(0,NSWidth(box)-28), wFont.pointSize+7);
        NSAttributedString *styled = QPStyledCandidateLabel(_labels[i], active ? activeWordAttrs : idleWordAttrs,
                                                            active ? activeNoteAttrs : idleNoteAttrs);
        if (styled) [styled drawInRect:line];
        else [_labels[i] drawInRect:line withAttributes:(active ? activeWordAttrs : idleWordAttrs)];
    }
}
@end

@implementation Panel
- (instancetype)init {
    self = [super initWithContentRect:NSMakeRect(0,0,200,40)
                           styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                             backing:NSBackingStoreBuffered defer:NO];
    if (self) {
        self.opaque = NO;
        self.backgroundColor = NSColor.clearColor;
        self.hasShadow = YES;
        self.hidesOnDeactivate = NO;
        self.level = CGWindowLevelForKey(kCGPopUpMenuWindowLevelKey);
        self.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                  NSWindowCollectionBehaviorFullScreenAuxiliary |
                                  NSWindowCollectionBehaviorIgnoresCycle;
        self.contentView = [CandidateStrip new];
        self.releasedWhenClosed = NO;
    }
    return self;
}
- (void)orderOut:(id)sender {
    [super orderOut:sender];
    if ([self.contentView isKindOfClass:CandidateStrip.class])
        [(CandidateStrip *)self.contentView resetContents];
}
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
- (void)show:(id<CandidateSource>)session near:(NSRect)caret onClick:(void (^)(NSInteger))onClick {
    NSScreen *screen = nil;
    for (NSScreen *s in NSScreen.screens) {
        if (NSPointInRect(caret.origin, s.frame) && NSHeight(caret) > 0) {
            screen = s;
            break;
        }
    }
    if (!screen) {
        screen = NSScreen.mainScreen;
        caret.origin = NSEvent.mouseLocation;
        caret.size = NSMakeSize(1,18);
    }
    if (!screen || !session.items.count) {
        [self orderOut:nil];
        return;
    }
    NSRect visible = NSInsetRect(screen.visibleFrame, 4, 4);
    CandidateStrip *strip = (CandidateStrip *)self.contentView;
    BOOL changed = YES;
    NSRect frame = [strip prepare:session inFrame:visible near:caret changed:&changed];
    strip.click = onClick;
    if (!NSEqualRects(self.frame, frame)) {
        [self setFrame:frame display:NO];
    }
    if (changed || !self.isVisible) {
        strip.needsDisplay = YES;
    }
    if (!self.isVisible) {
        [self orderFrontRegardless];
    }
}
@end
