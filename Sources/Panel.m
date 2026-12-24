#import "Panel.h"

// The accent is local to the strip, independent of the macOS accent color.
static NSColor *inkColor(unsigned rgb) {
    return [NSColor colorWithSRGBRed:((rgb >> 16) & 255)/255.0 green:((rgb >> 8) & 255)/255.0
                               blue:(rgb & 255)/255.0 alpha:1];
}

static NSFont *wordFont(void) { return [NSFont systemFontOfSize:16]; }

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
    NSScrollView *_preview;
}
- (NSRect)prepare:(id<CandidateSource>)session inFrame:(NSRect)visible near:(NSRect)caret {
    self.candidateMenu=nil;
    _predicting=[session respondsToSelector:@selector(predicting)] && session.predicting;
    NSInteger start = session.pageStart;
    BOOL expanded = [session respondsToSelector:@selector(expanded)] && session.expanded;
    NSInteger count = MIN(expanded ? GridSize : PageSize, (NSInteger)session.items.count - start);
    NSMutableArray *labels = [NSMutableArray array];
    CGFloat widths[GridSize] = {0};
    NSDictionary *style = @{NSFontAttributeName:wordFont()};
    for (NSInteger i = 0; i < count; ++i) {
        NSString *label = [session.items[start+i].text stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
        [labels addObject:label];
        widths[i] = [label sizeWithAttributes:style].width;
    }
    self.syllableLabel = [session respondsToSelector:@selector(syllableLabel)] ? session.syllableLabel : nil;
    CGFloat leading = 0;
    if (_syllableLabel.length) {
        NSFont *font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
        leading = ceil([_syllableLabel sizeWithAttributes:@{NSFontAttributeName:font}].width)+23;
    }
    NSString *body = [session respondsToSelector:@selector(previewText)] ? session.previewText : nil;
    CGFloat extra = body.length ? MIN(175, NSHeight(visible)/3) : 0;
    _geometry = positionCandidates(visible, caret, widths, start, session.items.count, leading, expanded, extra);
    if (body.length) {
        if (!_preview) {
            _preview = [[NSScrollView alloc] initWithFrame:NSMakeRect(0,0,450,150)];
            _preview.drawsBackground = NO;
            _preview.hasVerticalScroller = YES;
            _preview.autohidesScrollers = YES;
            NSTextView *view = [[NSTextView alloc] initWithFrame:_preview.contentView.bounds];
            view.editable = NO;
            view.selectable = NO;
            view.drawsBackground = NO;
            view.font = [NSFont systemFontOfSize:15];
            view.textColor = NSColor.labelColor;
            view.autoresizingMask = NSViewWidthSizable;
            view.textContainer.widthTracksTextView = YES;
            view.verticallyResizable = YES;
            _preview.documentView = view;
            [self addSubview:_preview];
        }
        _preview.frame = NSMakeRect(10,44,NSWidth(_geometry.frame)-20,extra-15);
        NSTextView *view = (NSTextView *)_preview.documentView;
        if (![view.string isEqual:body]) {
            view.string = body;
            [view scrollPoint:NSZeroPoint];
        }
    } else if (_preview) {
        [_preview removeFromSuperview];
        _preview = nil;
    }
    self.labels = labels;
    self.selected = session.selection-start;
    return _geometry.frame;
}
- (void)resetContents {
    self.labels=nil;
    self.click=nil;
    self.candidateMenu=nil;
    self.syllableLabel=nil;
    [_preview removeFromSuperview];
    _preview=nil;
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
            NSFontAttributeName:[NSFont systemFontOfSize:12 weight:NSFontWeightMedium],
            NSForegroundColorAttributeName:accent}];
        [edge setFill];
        [NSBezierPath fillRect:NSMakeRect(NSMinX(_geometry.choices[0])-6,11,1,18)];
    }
    NSFont *digitFont = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
    NSMutableParagraphStyle *style = [NSMutableParagraphStyle new];
    style.lineBreakMode = NSLineBreakByTruncatingTail;
    for (NSInteger i = 0; i < _geometry.count; ++i) {
        BOOL active = i == _selected;
        NSRect box = _geometry.choices[i];
        if (active) {
            NSBezierPath *shape = [NSBezierPath bezierPathWithRoundedRect:box xRadius:7 yRadius:7];
            [highlight setFill];
            [shape fill];
            if (contrast) { [accent setStroke]; [shape stroke]; }
        }
        NSString *number = _predicting ? @"⇥" : i/PageSize == _selected/PageSize ? [NSString stringWithFormat:@"%ld", (long)i%PageSize+1] : @"";
        [number drawAtPoint:NSMakePoint(NSMinX(box)+8, NSMidY(box)-7) withAttributes:@{
            NSFontAttributeName:digitFont, NSForegroundColorAttributeName:active ? accent : secondary}];
        NSRect line = NSMakeRect(NSMinX(box)+20, NSMidY(box)-11, MAX(0,NSWidth(box)-28), 22);
        [_labels[i] drawInRect:line withAttributes:@{NSFontAttributeName:wordFont(),
            NSForegroundColorAttributeName:active ? accent : text, NSParagraphStyleAttributeName:style}];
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
    NSRect frame = [strip prepare:session inFrame:visible near:caret];
    strip.click = onClick;
    [self setFrame:frame display:NO];
    strip.needsDisplay = YES;
    [self orderFrontRegardless];
}
@end
