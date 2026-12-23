#import <Carbon/Carbon.h>
#import <Foundation/Foundation.h>

static NSString *const bundleID = @"local.inputmethod.QingPin";
static NSString *const modeID = @"local.inputmethod.QingPin.pinyin";

static NSArray *sources(BOOL all) {
    NSDictionary *filter = @{(__bridge NSString *)kTISPropertyBundleID: bundleID};
    return CFBridgingRelease(TISCreateInputSourceList((__bridge CFDictionaryRef)filter, all));
}

static BOOL enable(NSString *identifier) {
    for (id entry in sources(YES)) {
        TISInputSourceRef item = (__bridge TISInputSourceRef)entry;
        NSString *sourceID = (__bridge NSString *)TISGetInputSourceProperty(item, kTISPropertyInputSourceID);
        if (![identifier isEqual:sourceID]) continue;
        if (TISGetInputSourceProperty(item, kTISPropertyInputSourceIsEnabled) == kCFBooleanTrue) return YES;
        OSStatus result = TISEnableInputSource(item);
        if (result != noErr) fprintf(stderr, "TISEnableInputSource(%s): %d\n", identifier.UTF8String, (int)result);
        return result == noErr;
    }
    return NO;
}

static BOOL visible(void) {
    // A mode can carry its default enabled flag even when its parent is off.
    // Query the enabled-only list before reporting that it is ready.
    for (id entry in sources(NO)) {
        TISInputSourceRef item = (__bridge TISInputSourceRef)entry;
        NSString *identifier = (__bridge NSString *)TISGetInputSourceProperty(item, kTISPropertyInputSourceID);
        if ([modeID isEqual:identifier] &&
            TISGetInputSourceProperty(item, kTISPropertyInputSourceIsSelectCapable) == kCFBooleanTrue)
            return YES;
    }
    return NO;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 2) return 1;
        if (!strcmp(argv[1], "--check")) return visible() ? 0 : 3;
        NSURL *url = [NSURL fileURLWithPath:@(argv[1]) isDirectory:YES];
        OSStatus result = TISRegisterInputSource((__bridge CFURLRef)url);
        if (result != noErr) {
            fprintf(stderr, "TISRegisterInputSource: %d\n", (int)result);
            return 2;
        }
        if (!enable(bundleID) || !enable(modeID)) return 3;
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.6]];
        return visible() ? 0 : 3;
    }
}
