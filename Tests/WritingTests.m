#import "WritingTask.h"

// Exercise stdin, process termination and reply dispatch without a network request.
@interface ProbeTask : WritingTask
@property(nonatomic,copy) NSString *binary;
@end
@implementation ProbeTask
- (NSString *)pathForTool:(NSString *)name { (void)name; return self.binary; }
@end

int main(void) {
    @autoreleasepool {
        NSString *path=[NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        NSString *script=@"#!/bin/sh\ncase \"$*\" in *敏感*) exit 4 ;; esac\n/usr/bin/grep -q '敏感测试' || exit 5\nprintf '改写完成'\n";
        assert([script writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        assert([NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions:@0700} ofItemAtPath:path error:nil]);
        ProbeTask *probe=[ProbeTask new];
        probe.binary=path;
        for (NSString *provider in @[@"Codex",@"Claude"]) {
            __block BOOL done=NO;
            [probe start:provider instruction:@"润色" text:@"敏感测试" reply:^(NSString *text,NSString *error){
                assert(NSThread.isMainThread && !error && [text isEqual:@"改写完成"]);
                done=YES;
            }];
            NSDate *deadline=[NSDate dateWithTimeIntervalSinceNow:5];
            while (!done && deadline.timeIntervalSinceNow>0)
                [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
            assert(done);
        }
        [NSFileManager.defaultManager removeItemAtPath:path error:nil];
        puts("Asynchronous writing via stdin OK");
    }
}
