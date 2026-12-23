#import "Registration.h"

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 2) return 1;
        if (!strcmp(argv[1], "--check")) return QingPinIsEnabled() ? 0 : 3;
        NSURL *url = [NSURL fileURLWithPath:@(argv[1]) isDirectory:YES];
        return RegisterQingPin(url) ? 0 : 3;
    }
}
