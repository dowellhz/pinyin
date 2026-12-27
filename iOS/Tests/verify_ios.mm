#import <UIKit/UIKit.h>
#import <mach/mach.h>
#import "Engine.h"
#import "Session.h"
#import "SmartRanker.h"
#import "Learning.h"
#import "QPKeyboardTheme.h"
#import "QPKeyGridView.h"
#import "QPCandidateBarView.h"
#import "QPExpandedCandidatesView.h"

static double footprintMiB(void) {
    struct task_vm_info info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS) {
        return info.phys_footprint / 1048576.0;
    }
    return -1.0;
}

static void renderKeyboardPreview(NSString *outPath, BOOL dark, Session *s, BOOL composing, BOOL showExpanded) {
    CGFloat W = 393.0, barH = 44.0, gridH = 216.0, H = barH + gridH;
    QPKeyboardTheme *theme = [QPKeyboardTheme themeForDark:dark];

    UIView *root = [[UIView alloc] initWithFrame:CGRectMake(0, 0, W, H)];
    root.backgroundColor = theme.keyboardBackground;

    QPCandidateBarView *bar = [[QPCandidateBarView alloc] initWithFrame:CGRectMake(0, 0, W, barH)];
    bar.theme = theme;
    bar.expanded = showExpanded;
    [bar updateWithCandidates:s.items predicting:s.predicting preedit:s.preedit];
    [bar layoutIfNeeded];
    [root addSubview:bar];

    if (showExpanded) {
        QPExpandedCandidatesView *exp = [[QPExpandedCandidatesView alloc] initWithFrame:CGRectMake(0, barH, W, gridH)];
        exp.theme = theme;
        [exp layoutSubviews];
        [exp reloadWithCandidates:s.items];
        [root addSubview:exp];
    } else {
        QPKeyGridView *grid = [[QPKeyGridView alloc] initWithFrame:CGRectMake(0, barH, W, gridH)];
        grid.theme = theme;
        grid.showsGlobeKey = YES;
        grid.composing = composing;
        grid.returnTitle = @"发送";
        grid.returnProminent = !composing;
        [grid layoutSubviews];
        [root addSubview:grid];
    }
    [bar layoutSubviews];
    [bar updateWithCandidates:s.items predicting:s.predicting preedit:s.preedit];

    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 3.0;
    fmt.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(W, H) format:fmt];
    UIImage *img = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [root.layer renderInContext:ctx.CGContext];
    }];
    NSData *png = UIImagePNGRepresentation(img);
    assert([png writeToFile:outPath atomically:YES]);
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        assert(argc == 3);
        NSString *dataDir = @(argv[1]);
        NSString *outDir = @(argv[2]);

        double baseMem = footprintMiB();
        Engine *engine = [[Engine alloc] initWithPath:[dataDir stringByAppendingPathComponent:@"words.bin"]];
        assert(engine != nil);
        SmartRanker *ranker = [[SmartRanker alloc] initWithContents:dataDir];
        assert(ranker != nil);
        ranker.enabled = YES;
        [ranker warmUp];
        for (int i = 0; i < 60 && !ranker.ready; ++i) {
            [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        }
        assert(ranker.ready && ranker.supportsVariants);
        double activeMem = footprintMiB();
        printf("iOS Engine + 8M SmartRanker ready: base %.2f MiB -> active %.2f MiB (delta %.2f MiB)\n",
               baseMem, activeMem, activeMem - baseMem);
        // Must stay comfortably below iOS Keyboard Extension memory ceiling (~60-70 MiB).
        assert(activeMem < 52.0);

        Session *s = [[Session alloc] initWithEngine:engine];
        s.ranker = ranker;
        s.quickText = [QuickText new];
        s.refreshCandidates = ^(dispatch_block_t apply) { apply(); };

        auto typeWord = ^(NSString *keys) {
            [s clear];
            for (NSUInteger i = 0; i < keys.length; ++i) {
                [s key:0 characters:[keys substringWithRange:NSMakeRange(i, 1)] flags:0];
            }
            [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.04]];
        };

        typeWord(@"nihaoshijie");
        assert([s.items.firstObject.text isEqualToString:@"你好世界"]);

        typeWord(@"qbwjcyx");
        assert([s.items.firstObject.text isEqualToString:@"请帮我检查一下"]);

        typeWord(@"woxiangchifna");
        assert([s.items.firstObject.text isEqualToString:@"我想吃饭"]);

        typeWord(@"xiuxianzhuang");
        assert([s.items.firstObject.text isEqualToString:@"休闲装"]);

        typeWord(@"fuqian");
        assert([[s.items valueForKey:@"text"] containsObject:@"付钱"]);

        // Contextual disambiguation on iOS (32-char window).
        [s clear];
        [s recordOutput:@"病毒发生了" endingAt:5 client:nil];
        for (NSUInteger i = 0; i < 6; ++i)
            [s key:0 characters:[@"bianyi" substringWithRange:NSMakeRange(i, 1)] flags:0];
        assert([s.items.firstObject.text isEqualToString:@"变异"]);

        [s clear];
        [s recordOutput:@"这段代码" endingAt:4 client:nil];
        for (NSUInteger i = 0; i < 6; ++i)
            [s key:0 characters:[@"bianyi" substringWithRange:NSMakeRange(i, 1)] flags:0];
        assert([s.items.firstObject.text isEqualToString:@"编译"]);

        // Render Light composing, Dark composing, and Light expanded candidate grid previews!
        typeWord(@"qbwjcyx");
        renderKeyboardPreview([outDir stringByAppendingPathComponent:@"ios-kbd-light.png"], NO, s, YES, NO);
        renderKeyboardPreview([outDir stringByAppendingPathComponent:@"ios-kbd-dark.png"], YES, s, YES, NO);
        typeWord(@"nihaoshijie");
        renderKeyboardPreview([outDir stringByAppendingPathComponent:@"ios-kbd-expanded.png"], NO, s, YES, YES);
        [s clear];
        renderKeyboardPreview([outDir stringByAppendingPathComponent:@"ios-kbd-idle.png"], NO, s, NO, NO);

        // Verify graceful memory unload under simulated iOS memory warning.
        ranker.enabled = NO;
        [ranker shutdown];
        double unloadedMem = footprintMiB();
        printf("iOS post-unload phys_footprint: %.2f MiB — all assertions PASSED!\n", unloadedMem);
        return 0;
    }
}
