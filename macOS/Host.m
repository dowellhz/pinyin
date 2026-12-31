#import <Cocoa/Cocoa.h>
#import <Carbon/Carbon.h>
#import <pwd.h>
#import <sys/stat.h>
#import <unistd.h>

static NSString *inputMethodID(void) {
    NSString *host = NSBundle.mainBundle.bundleIdentifier;
#ifdef QP_HOST_TEST
    host = @"local.inputmethod.ZiZai";
#endif
    return [host stringByAppendingString:@".inputmethod.ZiZai"];
}
static NSString *const fileName = @"ZiZaiIME.app";

static NSURL *component(void) {
    return [NSBundle.mainBundle.bundleURL URLByAppendingPathComponent:@"Contents/Helpers/ZiZaiIME.app"];
}

static BOOL validComponent(NSURL *helper) {
    // Loading the resolved bundle through NSBundle before TIS scans its link
    // can leave both input sources absent even after a successful registration.
    NSURL *url = [helper URLByAppendingPathComponent:@"Contents/Info.plist"];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfURL:url error:nil];
    return [info[@"CFBundleIdentifier"] isEqual:inputMethodID()] &&
           [info[@"CFBundleExecutable"] isEqual:@"ZiZaiIME"];
}

static NSURL *inputDirectory(void) {
    // NSHomeDirectory points into the sandbox. The system input source folder is user-scoped.
    struct passwd *entry = getpwuid(getuid());
    if (!entry || !entry->pw_dir) return nil;
    NSString *home = [NSFileManager.defaultManager stringWithFileSystemRepresentation:entry->pw_dir
                                                                            length:strlen(entry->pw_dir)];
    return [NSURL fileURLWithPath:[home stringByAppendingPathComponent:@"Library/Input Methods"] isDirectory:YES];
}

typedef NS_OPTIONS(NSUInteger, SourceFlags) {
    Parent = 1, Pinyin = 2, Both = Parent | Pinyin
};

static SourceFlags sources(BOOL includeDisabled, id *parent, id *mode) {
    NSDictionary *filter = @{(__bridge NSString *)kTISPropertyBundleID: inputMethodID()};
    NSArray *list = CFBridgingRelease(TISCreateInputSourceList((__bridge CFDictionaryRef)filter, includeDisabled));
    SourceFlags flags = 0;
    for (id value in list) {
        TISInputSourceRef s = (__bridge TISInputSourceRef)value;
        NSString *name = (__bridge NSString *)TISGetInputSourceProperty(s, kTISPropertyInputSourceID);
        if (!includeDisabled &&
            TISGetInputSourceProperty(s, kTISPropertyInputSourceIsEnabled) != kCFBooleanTrue) continue;
        if ([name isEqual:inputMethodID()]) {
            if (parent) *parent = value;
            flags |= Parent;
        }
        if ([name isEqual:[inputMethodID() stringByAppendingString:@".pinyin"]] &&
            TISGetInputSourceProperty(s, kTISPropertyInputSourceIsSelectCapable) == kCFBooleanTrue) {
            if (mode) *mode = value;
            flags |= Pinyin;
        }
    }
    return flags;
}

// A default mode can appear enabled before its parent. Wait for the parent first.
static SourceFlags nextRequest(SourceFlags enabled, SourceFlags available, SourceFlags sent) {
    if (enabled == Both) return 0;
    SourceFlags next = (enabled & Parent) ? Pinyin : Parent;
    return next & available & ~sent;
}

static BOOL outdatedLink(NSURL *link, NSURL *helper) {
    struct stat source, installed;
    NSURL *info = [helper URLByAppendingPathComponent:@"Contents/Info.plist"];
    if (lstat(link.fileSystemRepresentation, &installed) || !S_ISLNK(installed.st_mode) ||
        stat(info.fileSystemRepresentation, &source)) return NO;
    if (installed.st_mtime != source.st_mtime) return installed.st_mtime < source.st_mtime;
    return installed.st_mtimespec.tv_nsec < source.st_mtimespec.tv_nsec;
}

// Replacing the host in Applications doesn't change the watched Input Methods directory.
// Exchange only our own link, keeping its public name available throughout the update.
static NSString *refreshLink(NSURL *link, NSURL *helper) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *temp = [link.URLByDeletingLastPathComponent URLByAppendingPathComponent:
                   [@".zizai-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    NSError *error = nil;
    if (![fm createSymbolicLinkAtURL:temp withDestinationURL:helper error:&error]) return error.localizedDescription;
    BOOL swapped = [[fm destinationOfSymbolicLinkAtPath:link.path error:nil] isEqual:helper.path] &&
        renamex_np(temp.fileSystemRepresentation, link.fileSystemRepresentation, RENAME_SWAP) == 0;
    if (![[fm destinationOfSymbolicLinkAtPath:temp.path error:nil] isEqual:helper.path]) {
        if (swapped) renamex_np(temp.fileSystemRepresentation, link.fileSystemRepresentation, RENAME_SWAP);
        return @"原链接发生变化，已停止刷新。";
    }
    if (unlink(temp.fileSystemRepresentation) != 0) return @"无法清理临时链接，请检查文件夹权限。";
    return swapped ? nil : @"未能刷新原链接，请检查文件夹权限。";
}

static NSString *changeLink(NSURL *folder, NSURL *helper, BOOL remove) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *link = [folder URLByAppendingPathComponent:fileName isDirectory:NO];
    NSString *target = [fm destinationOfSymbolicLinkAtPath:link.path error:nil];
    if (target && ![target isEqual:helper.path]) return @"同名链接指向其他位置，已保留原链接。";
    NSError *error = nil;
    if (remove) {
        if (!target) return @"没有找到指向当前应用的链接，未删除任何文件。";
        if (unlink(link.fileSystemRepresentation) != 0) return @"未能移除链接，请核对文件夹权限。";
    } else if (target && outdatedLink(link, helper)) {
        return refreshLink(link, helper);
    } else if (!target && ![fm createSymbolicLinkAtURL:link withDestinationURL:helper error:&error]) {
        return error.localizedDescription;
    }
    return nil;
}

@interface Host : NSObject <NSApplicationDelegate, NSWindowDelegate>
@property(nonatomic, strong) NSWindow *window;
@property(nonatomic, strong) NSTextField *status;
@property(nonatomic, strong) NSButton *enableButton;
@property(nonatomic, strong) NSTimer *timer;
@property(nonatomic) SourceFlags sent;
@property(nonatomic) NSTimeInterval deadline;
@property(nonatomic) BOOL timedOut;
@end

@implementation Host
- (void)stopWaiting {
    [self.timer invalidate];
    self.timer = nil;
    self.enableButton.enabled = YES;
}
- (void)windowWillClose:(NSNotification *)note {
    (void)note;
    [self stopWaiting];
}
- (void)refresh {
    SourceFlags enabled = sources(NO, NULL, NULL);
    if (enabled == Both) {
        self.timedOut = NO;
        [self stopWaiting];
        TISInputSourceRef current = TISCopyCurrentKeyboardInputSource();
        NSString *sid = current ? (__bridge NSString *)TISGetInputSourceProperty(current, kTISPropertyInputSourceID) : nil;
        BOOL selected = [sid isEqual:[inputMethodID() stringByAppendingString:@".pinyin"]];
        if (current) CFRelease(current);
        self.status.stringValue = selected ? @"已选中「字在拼音」。请在文本编辑中输入 nihao，按空格确认上屏。" :
            @"已启用。请从菜单栏切换到「字在拼音」或「ZiZai Pinyin」。";
        return;
    }
    id parent = nil, mode = nil;
    SourceFlags available = sources(YES, &parent, &mode);
    if (self.timer && NSProcessInfo.processInfo.systemUptime >= self.deadline) {
        [self stopWaiting];
        self.timedOut = YES;
    }
    if (self.timedOut) {
        self.status.stringValue = available != Both ? @"系统尚未列出完整输入源。请确认字在位于「应用程序」且链接有效。" :
            (enabled & Parent) ? @"输入法已启用，拼音模式尚未启用。请在键盘设置中核对。" :
            @"请先查看「系统设置」中是否有启用确认框。若添加列表中也没有新版，下次登录后再点「启用字在拼音」。";
        return;
    }
    if (!self.timer) {
        self.status.stringValue = available == Both ?
            @"已找到组件，尚未启用。请点「启用字在拼音」，可保留旧版。" :
            @"尚未找到完整输入源。请点「启用字在拼音」创建或刷新链接。";
        return;
    }
    SourceFlags request = nextRequest(enabled, available, self.sent);
    self.status.stringValue = !(available & Parent) ? @"正在等待系统列出输入源…" :
        (enabled & Parent) ? @"正在等待系统启用拼音模式…" : @"请查看「系统设置」。如有启用确认框，请核对名称是否为「字在拼音」。";
    if (!request) return;
    self.sent |= request;
    OSStatus result = TISEnableInputSource((__bridge TISInputSourceRef)(request == Parent ? parent : mode));
    if (result != noErr) {
        [self stopWaiting];
        self.status.stringValue = [NSString stringWithFormat:@"请求启用%@失败（%d），请在键盘设置中核对。",
                                   request == Parent ? @"输入法" : @"拼音模式", (int)result];
    }
}
- (void)enableLink:(NSURL *)link {
    self.timedOut = NO;
    OSStatus result = TISRegisterInputSource((__bridge CFURLRef)link);
    if (result != noErr) {
        self.status.stringValue = [NSString stringWithFormat:@"链接已存在，注册失败（%d）。请检查应用位置。", (int)result];
        return;
    }
    self.sent = 0;
    self.enableButton.enabled = NO;
    self.deadline = NSProcessInfo.processInfo.systemUptime + 30;
    __weak Host *owner = self;
    self.timer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(__unused NSTimer *timer) {
        [owner refresh];
    }];
    [self refresh];
}
- (void)applicationDidBecomeActive:(NSNotification *)notification {
    (void)notification;
    [self refresh];
}
- (void)settings {
    NSString *pane = @"x-apple.systempreferences:com.apple.Keyboard-Settings.extension";
    if (![NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:[pane stringByAppendingString:@"?InputSources"]]] &&
        ![NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:pane]])
        self.status.stringValue = @"请手动打开「系统设置 → 键盘 → 文字输入 → 编辑」。";
}
- (void)change:(NSButton *)sender {
    BOOL remove = sender.tag == 1;
    [self stopWaiting];
    NSURL *helper = component();
    NSURL *folder = inputDirectory();
    if (!folder || !validComponent(helper)) {
        self.status.stringValue = @"无法定位输入法组件或当前账户的资源库。";
        return;
    }
    if (!remove) {
        NSURL *existing = [folder URLByAppendingPathComponent:fileName isDirectory:NO];
        NSString *target = [NSFileManager.defaultManager destinationOfSymbolicLinkAtPath:existing.path error:nil];
        if ([target isEqual:helper.path] && (!outdatedLink(existing, helper) ||
            sources(NO, NULL, NULL) == Both || !changeLink(folder, helper, NO))) {
            [self enableLink:existing];
            return;
        }
    }
    NSOpenPanel *panel = NSOpenPanel.openPanel;
    panel.canChooseFiles = NO;
    panel.canChooseDirectories = YES;
    panel.allowsMultipleSelection = NO;
    panel.canCreateDirectories = YES;
    panel.directoryURL = folder;
    panel.prompt = remove ? @"移除链接" : @"创建链接并启用";
    panel.message = remove ? @"请选中当前用户的「资源库 → Input Methods」。只移除指向此 App 的链接。" :
        @"请选择个人「资源库 → Input Methods」。将创建链接并请求启用字在拼音，保留当前输入法。";
    if ([panel runModal] != NSModalResponseOK) return;
    NSURL *chosen = panel.URL;
    if (![chosen.path.stringByStandardizingPath isEqual:folder.path.stringByStandardizingPath]) {
        self.status.stringValue = @"文件夹不匹配，未作更改。请选中「资源库 → Input Methods」。";
        return;
    }
    NSString *failure = changeLink(chosen, helper, remove);
    if (failure) {
        self.status.stringValue = failure;
        return;
    }
    if (remove) {
        self.timedOut = NO;
        self.status.stringValue = @"链接已移除。请在键盘设置中确认已移除字在拼音。";
        return;
    }
    [self enableLink:[chosen URLByAppendingPathComponent:fileName isDirectory:YES]];
}
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    self.window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 510, 350)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable
        backing:NSBackingStoreBuffered defer:NO];
    self.window.title = @"字在输入法";
    self.window.delegate = self;
    self.window.releasedWhenClosed = NO;
    NSImageView *icon = [NSImageView imageViewWithImage:NSApp.applicationIconImage];
    icon.frame = NSMakeRect(25, 252, 74, 74);
    [self.window.contentView addSubview:icon];
    NSTextField *title = [NSTextField labelWithString:@"设置字在拼音"];
    title.font = [NSFont systemFontOfSize:23 weight:NSFontWeightSemibold];
    title.frame = NSMakeRect(109, 273, 365, 33);
    [self.window.contentView addSubview:title];
    NSTextField *guide = [NSTextField wrappingLabelWithString:
        @"1. 点「启用字在拼音」，按提示选择 Input Methods。\n"
         "2. 如未启用，打开键盘设置，在「文字输入」旁点「编辑」。\n"
         "3. 点 ＋，查找「字在拼音」或「ZiZai Pinyin」。"];
    guide.font = [NSFont systemFontOfSize:15];
    guide.frame = NSMakeRect(32, 166, 445, 78);
    [self.window.contentView addSubview:guide];
    self.status = [NSTextField wrappingLabelWithString:@""];
    self.status.textColor = NSColor.secondaryLabelColor;
    self.status.frame = NSMakeRect(32, 111, 445, 48);
    [self.window.contentView addSubview:self.status];
    NSButton *add = [NSButton buttonWithTitle:@"启用字在拼音" target:self action:@selector(change:)];
    self.enableButton = add;
    NSButton *settings = [NSButton buttonWithTitle:@"打开键盘设置" target:self action:@selector(settings)];
    NSButton *remove = [NSButton buttonWithTitle:@"移除链接…" target:self action:@selector(change:)];
    remove.tag = 1;
    add.frame = NSMakeRect(24, 70, 132, 34);
    settings.frame = NSMakeRect(160, 70, 145, 34);
    remove.frame = NSMakeRect(359, 70, 126, 34);
    for (NSButton *button in @[add, settings, remove]) [self.window.contentView addSubview:button];
    NSTextField *tip = [NSTextField wrappingLabelWithString:@"卸载前请先从键盘设置移除字在拼音，再在这里移除链接。"];
    tip.textColor = NSColor.secondaryLabelColor;
    tip.frame = NSMakeRect(32, 17, 445, 35);
    [self.window.contentView addSubview:tip];
    [self refresh];
    [self.window center];
    [self.window makeKeyAndOrderFront:nil];
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    (void)sender;
    return YES;
}
@end

#ifndef QP_HOST_TEST
int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        __attribute__((objc_precise_lifetime)) Host *delegate = [Host new];
        NSApp.delegate = delegate;
        [NSApp run];
    }
    return 0;
}
#endif
