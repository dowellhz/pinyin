// stdin and stdout are JSON Lines. Only the scorer knows the target text.
#import "Session.h"
#import <Carbon/Carbon.h>

static double now(void) { return NSProcessInfo.processInfo.systemUptime; }

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 3) return 2;
        NSString *dir = @(argv[1]);
        Engine *engine = [[Engine alloc] initWithPath:[dir stringByAppendingPathComponent:@"Resources/words.bin"]];
        if (!engine) return 3;
        SmartRanker *ranker = nil;
        if ([@(argv[2]) isEqual:@"smart"]) {
            ranker = [[SmartRanker alloc] initWithContents:dir];
            ranker.enabled = YES;
            [ranker warmUp];
            double end = now() + 30;
            while (ranker && !ranker.ready && now()<end) [NSThread sleepForTimeInterval:0.005];
            if (!ranker.ready) return 4;
        } else if (![@(argv[2]) isEqual:@"base"]) return 2;
        char *line = NULL;
        size_t capacity = 0;
        ssize_t n;
        while ((n = getline(&line, &capacity, stdin)) > 0) @autoreleasepool {
            NSDictionary *task = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:line length:n]
                                                                options:0 error:nil];
            NSString *keys = task[@"keys"];
            if (!keys.length || keys.length>MaxInput) return 5;
            // Never use localStore, clipboard or IMK. No history crosses tasks.
            Session *session = [[Session alloc] initWithEngine:engine];
            session.ranker = ranker;
            if ([task[@"context"] length]) [session recordCommit:task[@"context"] at:0];
            double delay = [task[@"delay"] doubleValue]/1000;
            NSMutableArray *times = [NSMutableArray array], *top = [NSMutableArray array];
            for (NSUInteger k=0; k<keys.length; k++) @autoreleasepool {
                NSString *letter = [keys substringWithRange:NSMakeRange(k,1)];
                if (delay>0) [NSThread sleepForTimeInterval:delay];
                double start = now();
                if (![session key:0 characters:letter flags:0] || session.commit.length) return 6;
                [times addObject:@((now()-start)*1000)];
            }
            for (Candidate *c in session.items) {
                [top addObject:@{@"text":c.text, @"consumed":@(c.consumed)}];
                if (top.count==8) break;
            }
            BOOL handled = [session key:kVK_Space characters:@" " flags:0];
            NSDictionary *row = @{@"id":task[@"id"], @"candidates":top, @"times":times,
                                  @"commit":session.commit ?: @"", @"remaining":session.raw ?: @"",
                                  @"handled":@(handled)};
            NSData *json = [NSJSONSerialization dataWithJSONObject:row options:0 error:nil];
            if (!json || fwrite(json.bytes,1,json.length,stdout)!=json.length) return 7;
            putchar('\n');
        }
        free(line);
        ranker.enabled = NO;
        return ferror(stdin) || ferror(stdout) ? 8 : 0;
    }
}
