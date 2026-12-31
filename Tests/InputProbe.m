#import <Cocoa/Cocoa.h>
#import <Carbon/Carbon.h>
#import "InputProbe.h"
#include <signal.h>

// Explicit diagnostic builds only. SIGINFO snapshots and resets a ten-minute
// window on the main queue. No event stream or host identifiers are retained.
static NSMutableDictionary<NSString *, NSNumber *> *counts;
static NSTimeInterval until;

void QPCountInputStage(NSString *stage) {
    if (!counts || !NSThread.isMainThread || IsSecureEventInputEnabled()) return;
    if (NSProcessInfo.processInfo.systemUptime >= until) {
        counts = nil;
        return;
    }
    counts[stage] = @(counts[stage].unsignedLongLongValue + 1);
}

void QPStartInputProbe(void) {
    static dispatch_source_t source;
    signal(SIGINFO, SIG_IGN);
    source = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGINFO, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(source, ^{
        NSURL *cache = [NSFileManager.defaultManager URLsForDirectory:NSCachesDirectory
                                                          inDomains:NSUserDomainMask].firstObject;
        NSURL *file = [cache URLByAppendingPathComponent:@"ZiZai-input-probe.json"];
        NSData *data = [NSJSONSerialization dataWithJSONObject:counts ?: @{} options:NSJSONWritingSortedKeys error:nil];
        [data writeToURL:file options:NSDataWritingAtomic error:nil];
        counts = [NSMutableDictionary new];
        until = NSProcessInfo.processInfo.systemUptime + 600;
    });
    dispatch_resume(source);
}
