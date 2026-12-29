#import "Install.h"
#import "Registration.h"
#import <Cocoa/Cocoa.h>
#import <Security/Security.h>
#import <sys/stat.h>
#import <sys/xattr.h>

static NSString *const bundleID = @"local.inputmethod.QingPin";
static const char *const quarantine = "com.apple.quarantine";

static NSURL *inputFolder(NSSearchPathDomainMask domain) {
    NSURL *library = [NSFileManager.defaultManager URLsForDirectory:NSLibraryDirectory
                                                        inDomains:domain].firstObject;
    return [library URLByAppendingPathComponent:@"Input Methods" isDirectory:YES];
}

BOOL QingPinInInputMethods(NSURL *app) {
    NSURL *parent = app.URLByResolvingSymlinksInPath.URLByDeletingLastPathComponent;
    return [parent.path isEqual:inputFolder(NSUserDomainMask).URLByResolvingSymlinksInPath.path] ||
           [parent.path isEqual:inputFolder(NSLocalDomainMask).URLByResolvingSymlinksInPath.path];
}

static BOOL fail(NSError **error, NSString *text) {
    if (error) *error = [NSError errorWithDomain:@"local.QingPinInstaller" code:1
                                      userInfo:@{NSLocalizedDescriptionKey:text}];
    return NO;
}

static BOOL isQingPin(NSURL *app) {
    struct stat st;
    if (lstat(app.fileSystemRepresentation, &st) != 0 || !S_ISDIR(st.st_mode)) return NO;
    NSURL *info = [app URLByAppendingPathComponent:@"Contents/Info.plist"];
    NSDictionary *plist = [NSDictionary dictionaryWithContentsOfURL:info error:nil];
    return [plist[@"CFBundleIdentifier"] isEqual:bundleID] &&
           [plist[@"CFBundleExecutable"] isEqual:@"QingPin"];
}

static BOOL validCopy(NSURL *app) {
    if (!isQingPin(app)) return NO;
    SecStaticCodeRef code = NULL;
    if (SecStaticCodeCreateWithPath((__bridge CFURLRef)app, kSecCSDefaultFlags, &code) != errSecSuccess)
        return NO;
    OSStatus result = SecStaticCodeCheckValidity(code, kSecCSStrictValidate, NULL);
    CFRelease(code);
    return result == errSecSuccess;
}

// Only a release signed with our Developer ID may lose its download flag. Any
// other build keeps it, so Gatekeeper still decides whether that build can run.
static BOOL isRelease(NSURL *app) {
    NSString *text = @"anchor apple generic and identifier \"local.inputmethod.QingPin\" and "
        "certificate 1[field.1.2.840.113635.100.6.2.6] exists and "
        "certificate leaf[field.1.2.840.113635.100.6.1.13] exists and "
        "certificate leaf[subject.OU] = \"T84BKD53ZD\"";
    SecRequirementRef requirement = NULL;
    SecStaticCodeRef code = NULL;
    BOOL valid = SecRequirementCreateWithString((__bridge CFStringRef)text, kSecCSDefaultFlags,
                                                &requirement) == errSecSuccess &&
        SecStaticCodeCreateWithPath((__bridge CFURLRef)app, kSecCSDefaultFlags, &code) == errSecSuccess &&
        SecStaticCodeCheckValidity(code, kSecCSStrictValidate | kSecCSCheckNestedCode, requirement) == errSecSuccess;
    if (code) CFRelease(code);
    if (requirement) CFRelease(requirement);
    return valid;
}

BOOL ClearQuarantine(NSURL *app) {
    __block BOOL ok = YES;
    BOOL (^clear)(NSURL *) = ^BOOL(NSURL *item) {
        return removexattr(item.fileSystemRepresentation, quarantine, XATTR_NOFOLLOW) == 0 || errno == ENOATTR;
    };
    if (!clear(app)) ok = NO;
    NSDirectoryEnumerator *items = [NSFileManager.defaultManager enumeratorAtURL:app
        includingPropertiesForKeys:nil options:0 errorHandler:^BOOL(NSURL *url, NSError *error) {
            (void)url; (void)error;
            ok = NO;
            return YES;
        }];
    for (NSURL *item in items) if (!clear(item)) ok = NO;
    return items && ok;
}

static BOOL waitForExit(NSArray<NSRunningApplication *> *apps, NSTimeInterval timeout) {
    NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:timeout];
    for (;;) {
        BOOL running = NO;
        for (NSRunningApplication *app in apps) if (!app.terminated) running = YES;
        if (!running) return YES;
        if (limit.timeIntervalSinceNow <= 0) return NO;
        // NSRunningApplication updates its state from the run loop.
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    }
}

BOOL StopRunningApps(NSString *identifier, NSTimeInterval timeout) {
    NSMutableArray<NSRunningApplication *> *apps = [NSMutableArray array];
    // QingPin.app can run this installer itself and has the same bundle ID.
    for (NSRunningApplication *app in [NSRunningApplication runningApplicationsWithBundleIdentifier:identifier])
        if (app.processIdentifier != getpid()) [apps addObject:app];
    for (NSRunningApplication *app in apps) [app terminate];
    if (waitForExit(apps, timeout)) return YES;
    for (NSRunningApplication *app in apps) if (!app.terminated) [app forceTerminate];
    return waitForExit(apps, timeout);
}

// Stage on the destination volume. An incomplete or damaged copy must never
// replace the installed input method. Only the interactive caller trashes backups.
BOOL CopyQingPin(NSURL *source, NSURL *folder, BOOL replace, NSURL **backup, NSError **error) {
    if (backup) *backup = nil;
    NSFileManager *fm = NSFileManager.defaultManager;
    if (!isQingPin(source)) return fail(error, @"找不到完整的字在输入法应用，请重新下载。");
    if (![fm createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:error]) return NO;
    NSURL *dest = [folder URLByAppendingPathComponent:@"QingPin.app" isDirectory:YES];
    NSURL *work = [fm URLForDirectory:NSItemReplacementDirectory inDomain:NSUserDomainMask
                    appropriateForURL:folder create:YES error:error];
    if (!work) return NO;
    NSURL *staged = [work URLByAppendingPathComponent:@"QingPin.app" isDirectory:YES];
    @try {
        if (![fm copyItemAtURL:source toURL:staged error:error]) return NO;
        if (!validCopy(staged)) return fail(error, @"应用签名验证失败，原安装未更改。请重新下载字在输入法。");
        // macOS runs a quarantined app from a temporary path. There QingPin starts
        // its installer instead of the input method, so typing stops working.
        if (getxattr(staged.fileSystemRepresentation, quarantine, NULL, 0, 0, XATTR_NOFOLLOW) >= 0 &&
            isRelease(staged) && !ClearQuarantine(staged))
            return fail(error, @"无法清除下载隔离标记，原安装未更改。请重试。");
        struct stat st;
        if (lstat(dest.fileSystemRepresentation, &st) != 0)
            return [fm moveItemAtURL:staged toURL:dest error:error];
        if (!replace || !isQingPin(dest))
            return fail(error, @"目标位置已有同名文件，未覆盖。请检查 ~/Library/Input Methods/。");
        NSString *name = [@"QingPin-backup-" stringByAppendingString:NSUUID.UUID.UUIDString];
        if (![fm replaceItemAtURL:dest withItemAtURL:staged backupItemName:name
            options:NSFileManagerItemReplacementUsingNewMetadataOnly |
                    NSFileManagerItemReplacementWithoutDeletingBackupItem
            resultingItemURL:nil error:error]) return NO;
        if (backup) *backup = [folder URLByAppendingPathComponent:name isDirectory:YES];
        return YES;
    } @finally {
        [fm removeItemAtURL:work error:nil];
    }
}

static NSModalResponse prompt(NSString *title, NSString *message, NSString *button, BOOL cancel) {
    NSAlert *alert = [NSAlert new];
    alert.messageText = title;
    alert.informativeText = message;
    [alert addButtonWithTitle:button];
    if (cancel) [alert addButtonWithTitle:@"取消"].keyEquivalent = @"\033";
    return [alert runModal];
}

int RunQingPinInstaller(NSURL *source) {
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    [NSApp finishLaunching];
    [NSApp activateIgnoringOtherApps:YES];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *folder = inputFolder(NSUserDomainMask);
    NSURL *dest = [folder URLByAppendingPathComponent:@"QingPin.app" isDirectory:YES];
    BOOL update = [fm fileExistsAtPath:dest.path];
    NSString *version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    NSString *title = [NSString stringWithFormat:@"%@字在输入法 %@？", update ? @"更新" : @"安装", version];
    NSString *message = update ?
        @"将替换已安装的字在输入法及其内置词库。旧版会移至废纸篓，个人学习记录会保留。当前输入法不会切换。" :
        @"将字在输入法安装到当前用户的「资源库 → Input Methods」，并请求添加到菜单栏的输入法列表。当前输入法不会切换。";
    if (prompt(title, message, update ? @"更新" : @"安装", YES) != NSAlertFirstButtonReturn) return 0;

    NSError *error = nil;
    NSURL *backup = nil;
    if (!CopyQingPin(source, folder, update, &backup, &error)) {
        prompt(@"未能安装字在输入法", error.localizedDescription, @"好", NO);
        return 1;
    }
    BOOL keptBackup = backup && ![fm trashItemAtURL:backup resultingItemURL:nil error:nil];
    // macOS keeps the old process across an update. It starts the new version
    // when QingPin is next used.
    BOOL stopped = StopRunningApps(bundleID, 3);
    BOOL enabled = RegisterQingPin(dest);
    if (update && stopped && enabled) RefreshActiveQingPinInputSource();
    NSDictionary *plist = [NSDictionary dictionaryWithContentsOfURL:
        [dest URLByAppendingPathComponent:@"Contents/Info.plist"] error:nil];
    NSString *installed = plist[@"CFBundleShortVersionString"] ?: version;
    NSString *details = enabled ?
        @"从菜单栏的输入法列表选择「字在输入法」，输入 nhsj 并按空格即可试用。" :
        @"请打开「系统设置 → 键盘 → 文字输入 → 编辑」，点 ＋，在简体中文中添加「字在输入法」。若未显示，请注销后重新登录。";
    if (!stopped)
        details = [details stringByAppendingString:@"\n\n旧版仍在运行，请注销后重新登录以使用新版。"];
    if (keptBackup)
        details = [details stringByAppendingFormat:@"\n\n旧版备份保留在 %@。", backup.path];
    prompt([NSString stringWithFormat:enabled ? @"字在输入法 %@ 已安装并启用" : @"字在输入法 %@ 已安装，还需添加输入法", installed], details, @"完成", NO);
    return 0;
}
