#import "Install.h"
#import <Cocoa/Cocoa.h>
#import <assert.h>
#import <sys/xattr.h>

static NSString *const stubID = @"local.QingPinInstallTests.stub";
static const char *const flag = "com.apple.quarantine";
static const char *const flagValue = "0081;00000000;QingPinTests;";

@interface Stub : NSObject <NSApplicationDelegate>
@end
@implementation Stub
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)app {
    (void)app;
    return [NSBundle.mainBundle objectForInfoDictionaryKey:@"RefuseQuit"] ? NSTerminateCancel : NSTerminateNow;
}
@end

static void setFlag(NSURL *url) {
    assert(!setxattr(url.fileSystemRepresentation, flag, flagValue, strlen(flagValue), 0, XATTR_NOFOLLOW));
}

static BOOL hasFlag(NSURL *url) {
    return getxattr(url.fileSystemRepresentation, flag, NULL, 0, 0, XATTR_NOFOLLOW) >= 0;
}

// Runs this test binary as a separate app, so no real QingPin process is touched.
static void checkStop(NSURL *root, BOOL refuse) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *app = [root URLByAppendingPathComponent:refuse ? @"Refuse.app" : @"Quit.app" isDirectory:YES];
    NSURL *bin = [app URLByAppendingPathComponent:@"Contents/MacOS" isDirectory:YES];
    assert([fm createDirectoryAtURL:bin withIntermediateDirectories:YES attributes:nil error:nil]);
    assert([fm copyItemAtURL:NSBundle.mainBundle.executableURL
                       toURL:[bin URLByAppendingPathComponent:@"Stub"] error:nil]);
    NSMutableDictionary *info = [@{@"CFBundleIdentifier": stubID, @"CFBundleExecutable": @"Stub",
        @"CFBundlePackageType": @"APPL", @"LSUIElement": @YES} mutableCopy];
    if (refuse) info[@"RefuseQuit"] = @YES;
    assert([info writeToURL:[app URLByAppendingPathComponent:@"Contents/Info.plist"] error:nil]);
    __block NSRunningApplication *running = nil;
    __block BOOL done = NO;
    NSWorkspaceOpenConfiguration *config = [NSWorkspaceOpenConfiguration configuration];
    config.activates = NO;
    config.createsNewApplicationInstance = YES;
    [NSWorkspace.sharedWorkspace openApplicationAtURL:app configuration:config
        completionHandler:^(NSRunningApplication *target, NSError *error) {
            if (error) NSLog(@"Stub launch failed %@", error);
            dispatch_async(dispatch_get_main_queue(), ^{ running = target; done = YES; });
        }];
    NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:15];
    while ((!done || (running && !running.finishedLaunching)) && limit.timeIntervalSinceNow > 0)
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    assert(running && running.finishedLaunching && !running.terminated);
    assert(StopRunningApps(stubID, 2));
    assert(running.terminated);
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if ([NSBundle.mainBundle.bundleIdentifier isEqual:stubID]) {
            Stub *stub = [Stub new];
            [NSApplication sharedApplication].delegate = stub;
            // Never outlive a failed test run.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ exit(0); });
            [NSApp run];
            return 0;
        }
        // An optional second app must be a published, Developer ID signed QingPin.app.
        assert(argc == 2 || argc == 3);
        NSFileManager *fm = NSFileManager.defaultManager;
        NSURL *app = [NSURL fileURLWithPath:@(argv[1]) isDirectory:YES];
        NSURL *root = [fm.temporaryDirectory URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
        NSURL *folder = [root URLByAppendingPathComponent:@"Library/Input Methods" isDirectory:YES];
        NSURL *dest = [folder URLByAppendingPathComponent:@"QingPin.app" isDirectory:YES];
        NSURL *backup = nil;
        NSError *error = nil;
        assert(!QingPinInInputMethods(app));
        assert(!QingPinInInputMethods(dest));
        assert(QingPinInInputMethods([NSURL fileURLWithPath:@"/Library/Input Methods/QingPin.app"]));
        NSURL *user = [fm.homeDirectoryForCurrentUser URLByAppendingPathComponent:@"Library/Input Methods/QingPin.app"];
        assert(QingPinInInputMethods(user));
        if (!CopyQingPin(app, folder, NO, &backup, &error)) {
            NSLog(@"Install failed %@", error);
            return 2;
        }
        assert(!backup);
        assert(!CopyQingPin(app, folder, NO, &backup, &error));
        NSURL *marker = [dest URLByAppendingPathComponent:@"old-marker"];
        assert([@"preserve" writeToURL:marker atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        assert(CopyQingPin(app, folder, YES, &backup, &error));
        assert([fm fileExistsAtPath:[backup URLByAppendingPathComponent:@"old-marker"].path]);
        assert(![fm fileExistsAtPath:marker.path]);
        assert(!CopyQingPin(backup, folder, YES, NULL, &error));
        assert([fm fileExistsAtPath:[dest URLByAppendingPathComponent:@"Contents/MacOS/QingPin"].path]);
        assert([fm removeItemAtURL:dest error:nil]);
        assert([fm createSymbolicLinkAtURL:dest withDestinationURL:app error:nil]);
        assert(!CopyQingPin(app, folder, YES, NULL, &error));
        assert([fm removeItemAtURL:dest error:nil]);
        assert([fm createDirectoryAtURL:dest withIntermediateDirectories:NO attributes:nil error:nil]);
        assert(!CopyQingPin(app, folder, YES, NULL, &error));
        assert([fm removeItemAtURL:dest error:nil]);

        // An unofficial build keeps its download flag for Gatekeeper to check.
        NSString *binary = @"Contents/MacOS/QingPin";
        NSURL *download = [root URLByAppendingPathComponent:@"Download.app" isDirectory:YES];
        assert([fm copyItemAtURL:app toURL:download error:nil]);
        setFlag(download);
        setFlag([download URLByAppendingPathComponent:binary]);
        assert(CopyQingPin(download, folder, NO, NULL, &error));
        assert(hasFlag(dest));
        assert(ClearQuarantine(dest));
        assert(!hasFlag(dest) && !hasFlag([dest URLByAppendingPathComponent:binary]));
        assert(ClearQuarantine(dest));
        assert([fm removeItemAtURL:dest error:nil]);
        if (argc == 3) {
            NSURL *release = [root URLByAppendingPathComponent:@"Release.app" isDirectory:YES];
            assert([fm copyItemAtURL:[NSURL fileURLWithPath:@(argv[2]) isDirectory:YES] toURL:release error:nil]);
            setFlag(release);
            setFlag([release URLByAppendingPathComponent:binary]);
            assert(CopyQingPin(release, folder, NO, NULL, &error));
            assert(!hasFlag(dest) && !hasFlag([dest URLByAppendingPathComponent:binary]));
            assert(hasFlag(release));
            // An installed app that still has the flag must not pass it on.
            setFlag(dest);
            assert(CopyQingPin(release, folder, YES, &backup, &error));
            assert(!hasFlag(dest) && !hasFlag([dest URLByAppendingPathComponent:binary]));
            puts("Release signature and download flag checks OK");
        }

        assert(StopRunningApps(stubID, 0));
        if (NSScreen.mainScreen) {
            checkStop(root, NO);
            checkStop(root, YES);
            puts("Old process exit checks OK");
        } else puts("SKIP old process exit checks: no active display");
        assert([fm removeItemAtURL:root error:nil]);
        puts("Installation paths, first install, upgrade, backup, signature, download flag and collision checks OK");
    }
}
