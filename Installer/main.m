#import "Install.h"

int main(void) {
    @autoreleasepool {
        NSURL *payload = [NSBundle.mainBundle.bundleURL
            URLByAppendingPathComponent:@"Contents/Helpers/QingPin.app" isDirectory:YES];
        return RunQingPinInstaller(payload);
    }
}
