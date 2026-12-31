#define QP_HOST_TEST 1
#import "../macOS/Host.m"
#import <assert.h>

int main(void) {
    @autoreleasepool {
        assert(nextRequest(0, 0, 0) == 0);
        assert(nextRequest(0, Pinyin, 0) == 0);
        assert(nextRequest(0, Both, 0) == Parent);
        assert(nextRequest(Pinyin, Both, 0) == Parent);
        assert(nextRequest(Pinyin, Both, Parent) == 0);
        assert(nextRequest(Parent, Both, Parent) == Pinyin);
        assert(nextRequest(Parent, Both, Both) == 0);
        assert(nextRequest(Both, Both, 0) == 0);
        puts("Parent-first enablement, default mode and duplicate request checks OK");
        NSFileManager *fm = NSFileManager.defaultManager;
        NSURL *dir = [fm.temporaryDirectory URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
        NSURL *helper = [dir URLByAppendingPathComponent:@"Host.app/Contents/Helpers/ZiZaiIME.app" isDirectory:YES];
        NSURL *link = [dir URLByAppendingPathComponent:fileName];
        assert([fm createDirectoryAtURL:helper withIntermediateDirectories:YES attributes:nil error:nil]);
        assert(!validComponent(helper));
        NSURL *contents = [helper URLByAppendingPathComponent:@"Contents" isDirectory:YES];
        assert([fm createDirectoryAtURL:contents withIntermediateDirectories:NO attributes:nil error:nil]);
        NSURL *plist = [contents URLByAppendingPathComponent:@"Info.plist"];
        NSMutableDictionary *info = [@{@"CFBundleIdentifier":inputMethodID(), @"CFBundleExecutable":@"Other"} mutableCopy];
        assert([info writeToURL:plist error:nil] && !validComponent(helper));
        info[@"CFBundleExecutable"] = @"ZiZaiIME";
        assert([info writeToURL:plist error:nil] && validComponent(helper));
        info[@"CFBundleIdentifier"] = @"local.inputmethod.QingPin";
        assert([info writeToURL:plist error:nil] && !validComponent(helper));
        assert(!changeLink(dir, helper, NO));
        assert(!outdatedLink(link, helper));
        struct stat before, after;
        assert(lstat(link.fileSystemRepresentation, &before) == 0);
        assert(!changeLink(dir, helper, NO));
        assert(lstat(link.fileSystemRepresentation, &after) == 0 && before.st_ino == after.st_ino);
        info[@"CFBundleIdentifier"] = inputMethodID();
        assert([info writeToURL:plist error:nil]);
        assert(outdatedLink(link, helper));
        assert(!changeLink(dir, helper, NO));
        assert(lstat(link.fileSystemRepresentation, &after) == 0 && before.st_ino != after.st_ino);
        assert(!outdatedLink(link, helper));
        assert([fm contentsOfDirectoryAtPath:dir.path error:nil].count == 2);
        assert([[fm destinationOfSymbolicLinkAtPath:link.path error:nil] isEqual:helper.path]);
        assert(!changeLink(dir, helper, YES));
        assert([fm fileExistsAtPath:helper.path]);
        assert(changeLink(dir, helper, YES));
        assert([fm createSymbolicLinkAtPath:link.path withDestinationPath:@"different.app" error:nil]);
        assert(changeLink(dir, helper, NO) && changeLink(dir, helper, YES));
        assert([[fm destinationOfSymbolicLinkAtPath:link.path error:nil] isEqual:@"different.app"]);
        assert([fm removeItemAtURL:link error:nil]);
        assert([@"keep" writeToURL:link atomically:NO encoding:NSUTF8StringEncoding error:nil]);
        assert(changeLink(dir, helper, NO) && changeLink(dir, helper, YES));
        assert([[NSString stringWithContentsOfURL:link encoding:NSUTF8StringEncoding error:nil] isEqual:@"keep"]);
        assert([fm removeItemAtURL:dir error:nil]);
        puts("Store link creation, idempotence, removal and collision protection OK");
    }
}
