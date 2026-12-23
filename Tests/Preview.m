#import "Panel.h"
#import "AssistantBar.h"
#import <Carbon/Carbon.h>

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 3 && argc != 4) return 1;
        BOOL dark = argc == 4 && !strcmp(argv[3], "dark");
        BOOL typing = argc == 4 && !strcmp(argv[3], "typing");
        BOOL english = argc == 4 && !strcmp(argv[3], "english");
        [NSApplication sharedApplication];
        Engine *engine = [[Engine alloc] initWithPath:@(argv[1])];
        Session *s = [[Session alloc] initWithEngine:engine];
        for (NSString *key in @[@"b",@"e",@"i",@"j",@"i",@"n",@"g"])
            [s key:0 characters:key flags:0];
        AssistantBar *bar = [[AssistantBar alloc] initWithClipboard:NO];
        NSBitmapImageRep *image = [[NSBitmapImageRep alloc]
            initWithBitmapDataPlanes:NULL pixelsWide:1740 pixelsHigh:640 bitsPerSample:8 samplesPerPixel:4
            hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
        image.size = NSMakeSize(870,320);
        NSGraphicsContext *context = [NSGraphicsContext graphicsContextWithBitmapImageRep:image];
        [NSGraphicsContext saveGraphicsState];
        NSGraphicsContext.currentContext = context;
        [[NSColor colorWithWhite:dark ? .11 : .965 alpha:1] setFill];
        NSRectFill(NSMakeRect(0,0,870,320));
        NSArray *titles = @[@"全拼   beijing", @"Control + ;     打开 AI 快捷栏", @"再按 =     常用提示词"];
        if (typing)
            titles = @[@"linshan   按 Tab 逐字选", @"选「琳」后，按 7 选「珊」", @"sijie   按空格选「世界」"];
        if (english)
            titles = @[@"hel   按 Tab 补全 hello，按 2 选 help", @"gith   按 1 选 GitHub", @"wo   按 Esc 再输入 123，得到 wo123"];
        for (int i = 0; i < 3; ++i) {
            if (english) {
                [s clear];
                NSString *input = @[@"hel", @"gith", @"wo"][i];
                for (NSUInteger j=0; j<input.length; ++j)
                    [s englishKey:0 characters:[input substringWithRange:NSMakeRange(j,1)] flags:0];
            }
            if (typing && (i == 0 || i == 2)) {
                [s clear];
                NSString *input = i == 0 ? @"linshan" : @"sijie";
                for (NSUInteger j = 0; j < input.length; ++j)
                    [s key:0 characters:[input substringWithRange:NSMakeRange(j,1)] flags:0];
                if (i == 0) [s key:kVK_Tab characters:@"\t" flags:0];
            }
            if (typing && i == 1) {
                [s key:0 characters:@"3" flags:0];

            }
            if (i == 2) [bar page:1];
            CandidateStrip *strip = [[CandidateStrip alloc] initWithFrame:NSZeroRect];
            strip.appearance = [NSAppearance appearanceNamed:dark ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
            id<CandidateSource> source = (i && !typing && !english) ? (id<CandidateSource>)bar : s;
            NSRect frame = [strip prepare:source inFrame:NSMakeRect(0,0,814,300) near:NSMakeRect(0,150,1,15)];
            strip.frame = NSMakeRect(0,0,NSWidth(frame),NSHeight(frame));
            [NSGraphicsContext saveGraphicsState];
            CGContextTranslateCTM(context.CGContext, 28, 226-i*98);
            [titles[i] drawAtPoint:NSMakePoint(1,51) withAttributes:@{
                NSFontAttributeName:[NSFont systemFontOfSize:14 weight:NSFontWeightMedium],
                NSForegroundColorAttributeName:[NSColor colorWithWhite:dark ? .78 : .33 alpha:1]}];
            [strip drawRect:strip.bounds];
            [NSGraphicsContext restoreGraphicsState];
        }
        [NSGraphicsContext restoreGraphicsState];
        NSData *png = [image representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        if (![png writeToFile:@(argv[2]) atomically:YES]) return 2;
    }
}
