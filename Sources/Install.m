#import "Install.h"
#import "Registration.h"
#import <Cocoa/Cocoa.h>
#import <Security/Security.h>
#import <sys/stat.h>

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
    return [plist[@"CFBundleIdentifier"] isEqual:@"local.inputmethod.QingPin"] &&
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

// Stage on the destination volume. An incomplete or damaged copy must never
// replace the installed input method. Only the interactive caller trashes backups.
BOOL CopyQingPin(NSURL *source, NSURL *folder, BOOL replace, NSURL **backup, NSError **error) {
    if (backup) *backup = nil;
    NSFileManager *fm = NSFileManager.defaultManager;
    if (!isQingPin(source)) return fail(error, @"找不到完整的轻拼应用，请重新下载。");
    if (![fm createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:error]) return NO;
    NSURL *dest = [folder URLByAppendingPathComponent:@"QingPin.app" isDirectory:YES];
    NSURL *work = [fm URLForDirectory:NSItemReplacementDirectory inDomain:NSUserDomainMask
                    appropriateForURL:folder create:YES error:error];
    if (!work) return NO;
    NSURL *staged = [work URLByAppendingPathComponent:@"QingPin.app" isDirectory:YES];
    @try {
        if (![fm copyItemAtURL:source toURL:staged error:error]) return NO;
        if (!validCopy(staged)) return fail(error, @"应用签名验证失败，原安装未更改。请重新下载轻拼。");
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
    NSString *title = [NSString stringWithFormat:@"%@轻拼 %@？", update ? @"更新" : @"安装", version];
    NSString *message = update ?
        @"将替换已安装的轻拼及其内置词库。旧版会移至废纸篓，个人学习记录会保留。当前输入法不会切换。" :
        @"将轻拼安装到当前用户的「资源库 → Input Methods」，并请求添加到菜单栏的输入法列表。当前输入法不会切换。";
    if (prompt(title, message, update ? @"更新" : @"安装", YES) != NSAlertFirstButtonReturn) return 0;

    NSError *error = nil;
    NSURL *backup = nil;
    if (!CopyQingPin(source, folder, update, &backup, &error)) {
        prompt(@"未能安装轻拼", error.localizedDescription, @"好", NO);
        return 1;
    }
    BOOL keptBackup = backup && ![fm trashItemAtURL:backup resultingItemURL:nil error:nil];
    BOOL enabled = RegisterQingPin(dest);
    NSString *details = enabled ?
        @"从菜单栏的输入法列表选择「轻拼」，输入 nhsj 并按空格即可试用。" :
        @"请打开「系统设置 → 键盘 → 文字输入 → 编辑」，点 ＋，在简体中文中添加「轻拼」。若未显示，请注销后重新登录。";
    if (update && enabled)
        details = [details stringByAppendingString:@"\n\n如果仍在使用旧版，请注销后重新登录。"];
    if (keptBackup)
        details = [details stringByAppendingFormat:@"\n\n旧版备份保留在 %@。", backup.path];
    prompt(enabled ? @"轻拼已安装并启用" : @"轻拼已安装，还需添加输入法", details, @"完成", NO);
    return 0;
}
