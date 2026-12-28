#import <Carbon/Carbon.h>
#import "Registration.h"

static NSString *const bundleID = @"local.inputmethod.QingPin";
static NSString *const modeID = @"local.inputmethod.QingPin.pinyin";

static NSArray *sources(BOOL all) {
    NSDictionary *filter = @{(__bridge NSString *)kTISPropertyBundleID: bundleID};
    CFArrayRef list = TISCreateInputSourceList((__bridge CFDictionaryRef)filter, all);
    return list ? CFBridgingRelease(list) : @[];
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

BOOL QingPinIsEnabled(void) {
    // A mode can carry its default enabled flag even when its parent is off.
    // Query the enabled-only list before reporting that it is ready.
    BOOL parent = NO, mode = NO;
    for (id entry in sources(NO)) {
        TISInputSourceRef item = (__bridge TISInputSourceRef)entry;
        NSString *identifier = (__bridge NSString *)TISGetInputSourceProperty(item, kTISPropertyInputSourceID);
        if ([bundleID isEqual:identifier]) parent = YES;
        if ([modeID isEqual:identifier] &&
            TISGetInputSourceProperty(item, kTISPropertyInputSourceIsSelectCapable) == kCFBooleanTrue) mode = YES;
    }
    return parent && mode;
}

BOOL RegisterQingPin(NSURL *url) {
    OSStatus result = TISRegisterInputSource((__bridge CFURLRef)url);
    if (result != noErr) {
        fprintf(stderr, "TISRegisterInputSource: %d\n", (int)result);
        return NO;
    }
    // The input mode can appear later than the parent after first registration.
    for (int i = 0; i < 6; ++i) {
        if (enable(bundleID) && enable(modeID) && QingPinIsEnabled()) return YES;
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.25]];
    }
    return QingPinIsEnabled();
}
