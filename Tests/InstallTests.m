#import "Install.h"
#import <assert.h>

int main(int argc, const char **argv) {
    @autoreleasepool {
        assert(argc == 2);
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
        assert([fm removeItemAtURL:root error:nil]);
        puts("Installation paths, first install, upgrade, backup, signature and collision checks OK");
    }
}
