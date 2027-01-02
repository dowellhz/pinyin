#import "Panel.h"
#import <Carbon/Carbon.h>
#import <mach/mach.h>
#import <objc/runtime.h>

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 2) return 1;
        [NSApplication sharedApplication];
        // A synthesized getter named "layout" previously returned a struct
        // when AppKit called -[NSView layout] with its void ABI.
        Method layout = class_getInstanceMethod(CandidateStrip.class, @selector(layout));
        assert(layout == class_getInstanceMethod(NSView.class, @selector(layout)));
        CandidateStrip *strip = [[CandidateStrip alloc] initWithFrame:NSMakeRect(0,0,220,40)];
        Engine *engine = [[Engine alloc] initWithPath:@(argv[1])];
        Session *s = [[Session alloc] initWithEngine:engine];
        CGFloat widths[PageSize] = {70,110,420,12,80,16,42,30};
        NSRect secondScreen = NSMakeRect(-1100,0,980,510);
        for (NSInteger i=5; i<=8; ++i) {
            if (i==6) continue;
            CandidateLayout layout = layoutVerticalCandidates(secondScreen,NSMakeRect(-130,20,1,22),widths,i,24,30,i,24);
            assert(layout.count==i && NSContainsRect(secondScreen,layout.frame));
            for (NSInteger j=0; j<i; ++j) {
                NSRect r = layout.choices[j];
                assert(choiceAtPoint(layout,NSMakePoint(NSMidX(r),NSMidY(r)))==j);
                if (j) assert(NSMaxY(r)<=NSMinY(layout.choices[j-1]));
            }
        }
        Panel *panel = NSScreen.mainScreen ? [Panel new] : nil;
        for (NSString *text in @[@"nihao", @"shi", @"moban", @"tiaozhengfazhi", @"zhongguoren", @"pinyinshurufa", @"jintiantianqihenhao"]) {
            [s clear];
            for (NSUInteger i = 0; i < text.length; ++i) @autoreleasepool {
                [s key:0 characters:[text substringWithRange:NSMakeRange(i,1)] flags:0];
                if (!s.items.count) continue;
                NSRect rect = [strip prepare:s inFrame:NSMakeRect(0,0,840,600) near:NSMakeRect(100,200,1,20)];
                strip.frame = rect;
                strip.needsLayout = YES;
                [strip layoutSubtreeIfNeeded];
                assert(NSWidth(strip.frame) > 40);
                if (!panel) continue;
                [panel show:s near:NSMakeRect(100,200,1,20) onClick:nil];
                [panel display];
                assert(!panel.canBecomeKeyWindow);
                assert(NSWidth(panel.frame) > 40);
                assert(NSContainsRect(NSScreen.mainScreen.visibleFrame, panel.frame));
            }
        }
        [s clear];
        s.pagingKeys = QPPageDefault;
        for (NSString *ch in @[@"s", @"h", @"i"]) assert([s key:0 characters:ch flags:0]);
        assert(s.items.count > GridSize);
        NSRect visible = panel ? NSScreen.mainScreen.visibleFrame : NSMakeRect(0,0,840,600);
        NSRect caret = NSMakeRect(NSMaxX(visible)-4, NSMinY(visible)+4, 1, 20);
        for (NSNumber *key in @[@(kVK_DownArrow), @(kVK_ANSI_Period), @(kVK_UpArrow), @(kVK_Escape)]) {
            NSUInteger code = key.unsignedIntegerValue;
            assert([s key:code characters:code == kVK_ANSI_Period ? @"." : @"" flags:0]);
            assert(!s.commit && s.selection >= s.pageStart && s.selection < (NSInteger)s.items.count);
            NSRect rect = [strip prepare:s inFrame:visible near:caret];
            assert(NSContainsRect(visible, rect));
            if (panel) {
                [panel show:s near:caret onClick:nil];
                [panel display];
                assert(NSContainsRect(visible, panel.frame));
            }
        }
        assert(!s.expanded && s.selection == 2 * PageSize);
        puts("NSView layout dispatch, paging and candidate resizing OK");
        if (!panel) { puts("SKIP visible NSPanel: no active display"); return 0; }
        [panel orderOut:nil];
        struct task_vm_info info;
        mach_msg_type_number_t size = TASK_VM_INFO_COUNT;
        if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &size) == KERN_SUCCESS)
            printf("Panel test phys_footprint %.2f MiB, resident %.2f MiB\n",
                   info.phys_footprint/1048576., info.resident_size/1048576.);
    }
}
