#import "InputModes.h"
#import <Carbon/Carbon.h>

@implementation ShiftTap {
    NSUInteger _key;
    BOOL _held, _eligible;
    NSTimeInterval _time;
}
- (void)cancel { _held=NO; _eligible=NO; }
- (BOOL)flags:(NSEventModifierFlags)flags key:(NSUInteger)code at:(NSTimeInterval)time {
    // Only flagsChanged events reach us. A zero key code here can mean
    // the sender preserved the modifier mask but omitted the physical key.
    BOOL clean=(code==0 || code==kVK_Shift || code==kVK_RightShift) &&
        !(flags & (NSEventModifierFlagCommand|NSEventModifierFlagControl|NSEventModifierFlagOption|
                   NSEventModifierFlagCapsLock|NSEventModifierFlagFunction));
    if (flags & NSEventModifierFlagShift) {
        if (!_held) {
            _held=YES;
            _eligible=clean;
            _key=code;
            _time=time;
        } else {
            // Repeated reports do not restart the timer or rearm a chord.
            if (!clean || (_key && code && _key!=code)) _eligible=NO;
            if (!_key) _key=code;
        }
        return NO;
    }
    BOOL tap=_eligible && clean && (!_key || !code || code==_key) &&
             time>=_time && time-_time<=0.50;
    [self cancel];
    return tap;
}
@end

static BOOL validKeys(NSArray *keys) {
    if (![keys isKindOfClass:NSArray.class] || keys.count != QPShortcutCount) return NO;
    NSMutableSet *used = [NSMutableSet set];
    for (NSString *key in keys) {
        if (![key isKindOfClass:NSString.class]) return NO;
        if (!key.length) continue;
        if (key.length != 1 || [key characterAtIndex:0] < 'a' || [key characterAtIndex:0] > 'z' ||
            [used containsObject:key]) return NO;
        [used addObject:key];
    }
    return YES;
}

@interface InputModes ()
@property(nonatomic) NSUInteger restoreGeneration;
@end

@implementation InputModes {
    NSUserDefaults *_settings;
    NSMutableDictionary *_saved;
    NSMutableDictionary *_languages, *_punctuation;
    NSStatusItem *_indicator;
    NSTimer *_securityTimer;
    BOOL _selected;
    BOOL _manual;
    QPSpelling _lastDouble;
}
- (instancetype)initWithDefaults:(NSUserDefaults *)settings {
    if ((self=[super init])) {
        _settings=settings;
        NSInteger layout = [settings integerForKey:@"SpellingLayout"];
        _spelling = layout >= QPFlypy && layout <= QPMSPinyin ? layout : QPFullPinyin;
        _fuzzySounds = [settings integerForKey:@"FuzzySounds"] & QPFuzzyMask;
        NSInteger last = [settings integerForKey:@"LastDouble"];
        _lastDouble = _spelling ?: (last >= QPFlypy && last <= QPMSPinyin ? last : QPFlypy);
        _typingOptions = [settings objectForKey:@"TypingOptions"] ?
            [settings integerForKey:@"TypingOptions"] & QPAllOptions : QPSmartASCII;
        NSArray *keys = [settings arrayForKey:@"TypingShortcuts"];
        _shortcuts = validKeys(keys) ? keys : @[@"p",@"",@""];
        _quickPick = [settings boolForKey:@"QuickPick"];
        NSInteger width = [settings integerForKey:@"CandidateCount"];
        _candidateCount = width == 5 || width == 7 ? width : 8;
        NSInteger size = [settings integerForKey:@"CandidateFontSize"];
        _candidateFontSize = size >= 13 && size <= 24 ? size : 16;
        _punctuationShortcut = ![settings boolForKey:@"DisablePunctuationShortcut"];
        _pairPunctuation = [settings boolForKey:@"PairPunctuation"];
        NSNumber *paging = [settings objectForKey:@"CandidatePagingKeys"];
        _pagingKeys = [paging isKindOfClass:NSNumber.class]
            ? paging.unsignedIntegerValue & (QPPageDefault | QPPageTab) : QPPageDefault;
        _tapEnabled=![settings boolForKey:@"DisableShiftTap"];
        _remember=[settings boolForKey:@"RememberApps"];
        // Before the two options were separated, remembering apps also restored ABC.
        _restoreFromABC = [settings objectForKey:@"RestoreFromABC"] ?
            [settings boolForKey:@"RestoreFromABC"] : _remember;
        _englishPunctuation = [settings boolForKey:@"EnglishPunctuation"];
        _showStatus = ![settings boolForKey:@"HideInputStatus"];
        _saved=[[settings dictionaryForKey:@"ApplicationModes"] mutableCopy] ?: [NSMutableDictionary dictionary];
        _languages = [[settings dictionaryForKey:@"ApplicationLanguages"] mutableCopy] ?: [NSMutableDictionary dictionary];
        _punctuation = [[settings dictionaryForKey:@"ApplicationPunctuation"] mutableCopy] ?: [NSMutableDictionary dictionary];
    }
    return self;
}
- (void)setSpelling:(QPSpelling)layout {
    if (layout < QPFullPinyin || layout > QPMSPinyin) return;
    if (layout) {
        _lastDouble = layout;
        [_settings setInteger:layout forKey:@"LastDouble"];
    }
    _spelling = layout;
    [_settings setInteger:layout forKey:@"SpellingLayout"];
}
- (void)toggleSpelling { self.spelling = _spelling ? QPFullPinyin : _lastDouble; }
- (void)setTypingOptions:(QPTypingOptions)value {
    _typingOptions = value & QPAllOptions;
    [_settings setInteger:_typingOptions forKey:@"TypingOptions"];
}
- (void)setShortcuts:(NSArray<NSString *> *)keys {
    if (!validKeys(keys)) return;
    _shortcuts = keys.copy;
    [_settings setObject:_shortcuts forKey:@"TypingShortcuts"];
}

- (NSDictionary *)backupSettings {
    return @{@"layout":@(_spelling), @"double":@(_lastDouble), @"sounds":@(_fuzzySounds),
             @"pick":@(_quickPick), @"size":@(_candidateFontSize), @"count":@(_candidateCount),
             @"options":@(_typingOptions), @"keys":_shortcuts, @"paging":@(_pagingKeys),
             @"tap":@(_tapEnabled), @"status":@(_showStatus), @"remember":@(_remember),
             @"restoreFromABC":@(_restoreFromABC),
             @"marks":@(_englishPunctuation), @"pair":@(_pairPunctuation), @"toggle":@(_punctuationShortcut),
             @"languages":_languages.copy, @"punctuation":_punctuation.copy,
             @"DisableSmartRanking":@([_settings boolForKey:@"DisableSmartRanking"]),
             @"DisableCorrections":@([_settings boolForKey:@"DisableCorrections"]),
             @"DisableEnglish":@([_settings boolForKey:@"DisableEnglish"]),
             @"PredictNext":@([_settings boolForKey:@"PredictNext"])};
}
- (BOOL)restoreSettings:(NSDictionary *)values apply:(BOOL)apply {
    NSDictionary *schema = self.backupSettings;
    if (![values isKindOfClass:NSDictionary.class] || !validKeys(values[@"keys"])) return NO;
    // Older backups have no source preference. Keep the local choice in that case.
    BOOL legacy = !values[@"restoreFromABC"];
    if (values.count + legacy != schema.count) return NO;
    NSDictionary *limits = @{@"layout":@(QPMSPinyin), @"double":@(QPMSPinyin), @"sounds":@(QPFuzzyMask),
        @"size":@24, @"count":@8, @"options":@(QPAllOptions), @"paging":@(QPPageDefault | QPPageTab)};
    for (NSString *key in schema) {
        id value = values[key];
        if ([key isEqual:@"keys"] || (legacy && [key isEqual:@"restoreFromABC"])) continue;
        if ([schema[key] isKindOfClass:NSDictionary.class]) {
            if (![value isKindOfClass:NSDictionary.class] || [value count] > 4096) return NO;
            NSInteger max = [key isEqual:@"languages"] ? QPLanguageEnglish : QPPunctuationEnglish;
            for (NSString *app in value) {
                NSNumber *mode = value[app];
                if (![app isKindOfClass:NSString.class] || !app.length || app.length > 255 ||
                    ![mode isKindOfClass:NSNumber.class] || mode.integerValue < 1 ||
                    mode.integerValue > max || ![mode isEqual:@(mode.integerValue)]) return NO;
            }
        } else if (![value isKindOfClass:NSNumber.class] || [value integerValue] < 0 ||
                   [value integerValue] > [limits[key] ?: @1 integerValue] ||
                   ![value isEqual:@([value integerValue])]) return NO;
    }
    if (![values[@"double"] integerValue] || [values[@"size"] integerValue] < 13 ||
        ![@[@5,@7,@8] containsObject:values[@"count"]]) return NO;
    if (!apply) return YES;
    self.spelling = [values[@"double"] integerValue];
    self.spelling = [values[@"layout"] integerValue];
    self.fuzzySounds = [values[@"sounds"] integerValue];
    self.quickPick = [values[@"pick"] boolValue];
    self.candidateFontSize = [values[@"size"] integerValue];
    self.candidateCount = [values[@"count"] integerValue];
    self.typingOptions = [values[@"options"] integerValue];
    self.shortcuts = values[@"keys"];
    self.pagingKeys = [values[@"paging"] integerValue];
    self.tapEnabled = [values[@"tap"] boolValue];
    self.showStatus = [values[@"status"] boolValue];
    self.remember = [values[@"remember"] boolValue];
    if (!legacy) self.restoreFromABC = [values[@"restoreFromABC"] boolValue];
    self.englishPunctuation = [values[@"marks"] boolValue];
    self.pairPunctuation = [values[@"pair"] boolValue];
    self.punctuationShortcut = [values[@"toggle"] boolValue];
    _languages = [values[@"languages"] mutableCopy];
    _punctuation = [values[@"punctuation"] mutableCopy];
    [_settings setObject:_languages forKey:@"ApplicationLanguages"];
    [_settings setObject:_punctuation forKey:@"ApplicationPunctuation"];
    for (NSString *key in @[@"DisableSmartRanking",@"DisableCorrections",@"DisableEnglish",@"PredictNext"])
        [_settings setBool:[values[key] boolValue] forKey:key];
    NSString *current = _application;
    _application = nil;
    [self enter:current];
    return YES;
}
- (void)setFuzzySounds:(NSUInteger)mask {
    _fuzzySounds = mask & QPFuzzyMask;
    [_settings setInteger:_fuzzySounds forKey:@"FuzzySounds"];
}
- (void)setQuickPick:(BOOL)enabled {
    _quickPick = enabled;
    [_settings setBool:enabled forKey:@"QuickPick"];
}
- (void)setCandidateCount:(NSInteger)value {
    if (value != 5 && value != 7 && value != 8) return;
    _candidateCount = value;
    [_settings setInteger:value forKey:@"CandidateCount"];
}
- (void)setCandidateFontSize:(NSInteger)value {
    if (value < 13 || value > 24) return;
    _candidateFontSize = value;
    [_settings setInteger:value forKey:@"CandidateFontSize"];
}
- (void)setPunctuationShortcut:(BOOL)value {
    _punctuationShortcut = value;
    [_settings setBool:!value forKey:@"DisablePunctuationShortcut"];
}
- (void)setPairPunctuation:(BOOL)value {
    _pairPunctuation = value;
    [_settings setBool:value forKey:@"PairPunctuation"];
}
- (void)setPagingKeys:(QPPagingKeys)value {
    _pagingKeys = value;
    [_settings setInteger:value forKey:@"CandidatePagingKeys"];
}
- (void)setTapEnabled:(BOOL)value {
    _tapEnabled=value;
    [_settings setBool:!value forKey:@"DisableShiftTap"];
}
- (void)dealloc {
    [_securityTimer invalidate];
}
- (void)setSecureInput:(BOOL)secure {
    if (_secureInput == secure) return;
    _secureInput = secure;
    [self refreshIndicator];
}
- (NSString *)statusText {
    if (_secureInput) return @"系统安全输入中 · 暂停拼音";
    return _useEnglish ? @"英文直输" : self.usesEnglishPunctuation ? @"中文输入 · 英文标点" : @"中文输入 · 中文标点";
}
- (void)refreshIndicator {
    if (!_selected || !_showStatus) {
        if (_indicator) [NSStatusBar.systemStatusBar removeStatusItem:_indicator];
        _indicator = nil;
        [_securityTimer invalidate];
        _securityTimer = nil;
        return;
    }
    if (!_indicator) {
        // Secure fields may stop delivering IMK events entirely. Observe only
        // the system flag while the user has a visible status item.
        _secureInput = IsSecureEventInputEnabled();
        __weak InputModes *weakSelf = self;
        _securityTimer = [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *timer) {
            InputModes *modes = weakSelf;
            if (!modes) { [timer invalidate]; return; }
            modes.secureInput = IsSecureEventInputEnabled();
        }];
        _securityTimer.tolerance = 0.2;
        _indicator = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
        NSMenu *menu = [[NSMenu alloc] initWithTitle:@"字在输入法"];
        if (_openSettings)
            [menu addItemWithTitle:@"字在设置…" action:@selector(showSettings:) keyEquivalent:@""].target = self;
        [menu addItemWithTitle:@"隐藏输入状态" action:@selector(hideIndicator:) keyEquivalent:@""].target = self;
        _indicator.menu = menu;
    }
    _indicator.button.title = _secureInput ? @"锁" : _useEnglish ? @"英" : self.usesEnglishPunctuation ? @"中." : @"中。";
    _indicator.button.toolTip = [@"字在 · " stringByAppendingString:self.statusText];
    [_indicator.button setAccessibilityLabel:_indicator.button.toolTip];
}
- (void)showSettings:(id)sender { (void)sender; if (_openSettings) _openSettings(); }
- (void)hideIndicator:(id)sender { (void)sender; self.showStatus = NO; }
- (void)setShowStatus:(BOOL)value {
    _showStatus = value;
    [_settings setBool:!value forKey:@"HideInputStatus"];
    [self refreshIndicator];
}
- (void)updateSelectedSource {
    TISInputSourceRef source = TISCopyCurrentKeyboardInputSource();
    NSString *identifier = source ? (__bridge NSString *)TISGetInputSourceProperty(source,kTISPropertyInputSourceID) : nil;
    _selected = [identifier isEqual:[NSBundle.mainBundle.bundleIdentifier stringByAppendingString:@".pinyin"]];
    if (source) CFRelease(source);
    [self refreshIndicator];
}
- (BOOL)usesEnglishPunctuation {
    return _appPunctuation == QPPunctuationEnglish || (_appPunctuation == QPPunctuationInherit && _englishPunctuation);
}
- (void)setEnglishPunctuation:(BOOL)value {
    _englishPunctuation = value;
    [_settings setBool:value forKey:@"EnglishPunctuation"];
    [self refreshIndicator];
}
- (void)setAppPunctuation:(QPAppPunctuation)value {
    if (!_application.length || value < QPPunctuationInherit || value > QPPunctuationEnglish) return;
    _appPunctuation = value;
    _punctuation[_application] = value ? @(value) : nil;
    [_settings setObject:_punctuation forKey:@"ApplicationPunctuation"];
    [self refreshIndicator];
}
- (BOOL)remembersLanguage {
    return _appLanguage == QPLanguageRemember || (_appLanguage == QPLanguageInherit && _remember);
}
- (BOOL)hasRememberedLanguages { return _saved.count > 0; }
- (void)applyLanguage {
    if (_appLanguage == QPLanguageChinese || _appLanguage == QPLanguageEnglish) {
        _useEnglish = _appLanguage == QPLanguageEnglish;
    } else if (_application.length && self.remembersLanguage) {
        NSNumber *saved = _saved[_application];
        _useEnglish = [saved isKindOfClass:NSNumber.class] ? saved.boolValue : QPIsTerminal(_application) ||
            [_application isEqual:@"com.microsoft.VSCode"] || [_application isEqual:@"com.apple.dt.Xcode"];
    } else {
        _useEnglish = _manual;
    }
    [self refreshIndicator];
}
- (void)setAppLanguage:(QPAppLanguage)value {
    if (!_application.length || value < QPLanguageInherit || value > QPLanguageEnglish) return;
    ++_restoreGeneration;
    _appLanguage = value;
    _languages[_application] = value ? @(value) : nil;
    [_settings setObject:_languages forKey:@"ApplicationLanguages"];
    if (value == QPLanguageRemember) self.useEnglish = _useEnglish;
    else [self applyLanguage];
}
- (void)setRemember:(BOOL)value {
    ++_restoreGeneration;
    // Persist the independent choice before changing the legacy key.
    [_settings setBool:_restoreFromABC forKey:@"RestoreFromABC"];
    _remember=value;
    [_settings setBool:value forKey:@"RememberApps"];
    if (_appLanguage == QPLanguageInherit) [self applyLanguage];
}
- (void)setRestoreFromABC:(BOOL)value {
    ++_restoreGeneration;
    _restoreFromABC = value;
    [_settings setBool:value forKey:@"RestoreFromABC"];
}
- (void)enter:(NSString *)identifier {
    if ([identifier isEqual:_application] ||
        [identifier isEqual:NSBundle.mainBundle.bundleIdentifier]) return;
    ++_restoreGeneration;
    _application = identifier.length ? identifier.copy : nil;
    NSNumber *language = _application ? _languages[_application] : nil;
    NSNumber *marks = _application ? _punctuation[_application] : nil;
    _appLanguage = [language isKindOfClass:NSNumber.class] && language.unsignedIntegerValue <= QPLanguageEnglish
        ? language.integerValue : QPLanguageInherit;
    _appPunctuation = [marks isKindOfClass:NSNumber.class] && marks.unsignedIntegerValue <= QPPunctuationEnglish
        ? marks.integerValue : QPPunctuationInherit;
    [self applyLanguage];
}
- (void)setUseEnglish:(BOOL)value {
    ++_restoreGeneration;
    _useEnglish=value;
    if (self.remembersLanguage && _application.length) {
        _saved[_application]=@(value);
        [_settings setObject:_saved forKey:@"ApplicationModes"];
    } else if (_appLanguage == QPLanguageInherit) _manual=value;
    [self refreshIndicator];
}
- (void)forget {
    ++_restoreGeneration;
    [_saved removeAllObjects];
    [_settings removeObjectForKey:@"ApplicationModes"];
}
- (BOOL)shouldRestore:(NSString *)identifier current:(NSString *)source secure:(BOOL)secure {
    return [self shouldRestore:identifier current:source secure:secure sourceChanged:NO];
}
- (BOOL)shouldRestore:(NSString *)identifier current:(NSString *)source secure:(BOOL)secure sourceChanged:(BOOL)changed {
    return _remember && _restoreFromABC && self.remembersLanguage && !_useEnglish &&
           !secure && !changed && [identifier isEqual:_application] &&
           [source isEqual:@"com.apple.keylayout.ABC"] && [_saved[identifier] isKindOfClass:NSNumber.class] &&
           ![_saved[identifier] boolValue];
}
@end

static BOOL canRestoreABC(InputModes *modes, NSString *identifier, NSUInteger ticket) {
    if (!modes.remember || !modes.restoreFromABC || modes.useEnglish ||
        ticket != modes.restoreGeneration || (NSEvent.modifierFlags & NSEventModifierFlagCapsLock)) return NO;
    TISInputSourceRef source = TISCopyCurrentKeyboardInputSource();
    if (!source) return NO;
    NSString *current = (__bridge NSString *)TISGetInputSourceProperty(source,kTISPropertyInputSourceID);
    BOOL restore = [modes shouldRestore:identifier current:current secure:IsSecureEventInputEnabled()
                         sourceChanged:ticket != modes.restoreGeneration];
    CFRelease(source);
    return restore;
}

// Input-source restoration uses notifications only, never synthetic keyboard events.
// Restore only a Chinese preference explicitly saved by Shift or the menu.
void ObserveInputApps(InputModes *modes) {
    NSWorkspace *workspace=NSWorkspace.sharedWorkspace;
    [modes enter:workspace.frontmostApplication.bundleIdentifier];
    [modes updateSelectedSource];
    [NSDistributedNotificationCenter.defaultCenter addObserverForName:(__bridge NSString *)kTISNotifySelectedKeyboardInputSourceChanged
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *notification) {
        (void)notification;
        // A manual change can arrive alongside the notification for our own selection.
        ++modes.restoreGeneration;
        dispatch_async(dispatch_get_main_queue(), ^{ [modes updateSelectedSource]; });
    }];
    [workspace.notificationCenter addObserverForName:NSWorkspaceDidActivateApplicationNotification
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *notification) {
        NSRunningApplication *app=notification.userInfo[NSWorkspaceApplicationKey];
        NSString *identifier=app.bundleIdentifier;
        [modes enter:identifier];
        NSUInteger ticket = ++modes.restoreGeneration;
        if (!identifier.length || !app.isActive || !canRestoreABC(modes,identifier,ticket)) return;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,300*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
            if (ticket != modes.restoreGeneration || !app.isActive) return;
            NSString *modeID=[NSBundle.mainBundle.bundleIdentifier stringByAppendingString:@".pinyin"];
            if (!modeID) return;
            NSDictionary *filter=@{(__bridge NSString *)kTISPropertyInputSourceID:modeID};
            NSArray *list=CFBridgingRelease(TISCreateInputSourceList((__bridge CFDictionaryRef)filter,false));
            if (list.count && app.isActive && canRestoreABC(modes,identifier,ticket)) {
                TISSelectInputSource((__bridge TISInputSourceRef)list.firstObject);
            }
        });
    }];
}
