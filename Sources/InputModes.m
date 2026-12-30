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

@implementation InputModes {
    NSUserDefaults *_settings;
    NSMutableDictionary *_saved;
    NSMutableDictionary *_languages, *_punctuation;
    NSStatusItem *_indicator;
    BOOL _selected;
    BOOL _manual;
}
- (instancetype)initWithDefaults:(NSUserDefaults *)settings {
    if ((self=[super init])) {
        _settings=settings;
        NSInteger layout = [settings integerForKey:@"SpellingLayout"];
        _spelling = layout == QPFlypy || layout == QPNatural ? layout : QPFullPinyin;
        _fuzzySounds = [settings integerForKey:@"FuzzySounds"] & QPFuzzyMask;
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
        _englishPunctuation = [settings boolForKey:@"EnglishPunctuation"];
        _showStatus = ![settings boolForKey:@"HideInputStatus"];
        _saved=[[settings dictionaryForKey:@"ApplicationModes"] mutableCopy] ?: [NSMutableDictionary dictionary];
        _languages = [[settings dictionaryForKey:@"ApplicationLanguages"] mutableCopy] ?: [NSMutableDictionary dictionary];
        _punctuation = [[settings dictionaryForKey:@"ApplicationPunctuation"] mutableCopy] ?: [NSMutableDictionary dictionary];
    }
    return self;
}
- (void)setSpelling:(QPSpelling)layout {
    if (layout < QPFullPinyin || layout > QPNatural) return;
    _spelling = layout;
    [_settings setInteger:layout forKey:@"SpellingLayout"];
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
- (NSString *)statusText {
    return _useEnglish ? @"英文直输" : self.usesEnglishPunctuation ? @"中文输入 · 英文标点" : @"中文输入 · 中文标点";
}
- (void)refreshIndicator {
    if (!_selected || !_showStatus) {
        if (_indicator) [NSStatusBar.systemStatusBar removeStatusItem:_indicator];
        _indicator = nil;
        return;
    }
    if (!_indicator) {
        _indicator = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
        NSMenu *menu = [[NSMenu alloc] initWithTitle:@"字在输入法"];
        if (_openSettings)
            [menu addItemWithTitle:@"字在设置…" action:@selector(showSettings:) keyEquivalent:@""].target = self;
        [menu addItemWithTitle:@"隐藏输入状态" action:@selector(hideIndicator:) keyEquivalent:@""].target = self;
        _indicator.menu = menu;
    }
    _indicator.button.title = _useEnglish ? @"英" : self.usesEnglishPunctuation ? @"中." : @"中。";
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
    _appLanguage = value;
    _languages[_application] = value ? @(value) : nil;
    [_settings setObject:_languages forKey:@"ApplicationLanguages"];
    if (value == QPLanguageRemember) self.useEnglish = _useEnglish;
    else [self applyLanguage];
}
- (void)setRemember:(BOOL)value {
    _remember=value;
    [_settings setBool:value forKey:@"RememberApps"];
    if (_appLanguage == QPLanguageInherit) [self applyLanguage];
}
- (void)enter:(NSString *)identifier {
    if ([identifier isEqual:_application] ||
        [identifier isEqual:NSBundle.mainBundle.bundleIdentifier]) return;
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
    _useEnglish=value;
    if (self.remembersLanguage && _application.length) {
        _saved[_application]=@(value);
        [_settings setObject:_saved forKey:@"ApplicationModes"];
    } else if (_appLanguage == QPLanguageInherit) _manual=value;
    [self refreshIndicator];
}
- (void)forget {
    [_saved removeAllObjects];
    [_settings removeObjectForKey:@"ApplicationModes"];
}
- (BOOL)shouldRestore:(NSString *)identifier current:(NSString *)source secure:(BOOL)secure {
    return [self shouldRestore:identifier current:source secure:secure sourceChanged:NO];
}
- (BOOL)shouldRestore:(NSString *)identifier current:(NSString *)source secure:(BOOL)secure sourceChanged:(BOOL)changed {
    return self.remembersLanguage && !_useEnglish && !secure && !changed && [identifier isEqual:_application] &&
           [source isEqual:@"com.apple.keylayout.ABC"] && [_saved[identifier] isKindOfClass:NSNumber.class] &&
           ![_saved[identifier] boolValue];
}
@end

// No polling, focus changes, synthetic key events or global keyboard hooks.
// Restore only a Chinese preference explicitly saved by Shift or the menu.
void ObserveInputApps(InputModes *modes) {
    NSWorkspace *workspace=NSWorkspace.sharedWorkspace;
    [modes enter:workspace.frontmostApplication.bundleIdentifier];
    [modes updateSelectedSource];
    __block NSUInteger generation=0;
    __block NSUInteger sourceGeneration=0;
    __block BOOL selectingSource=NO;
    [NSDistributedNotificationCenter.defaultCenter addObserverForName:(__bridge NSString *)kTISNotifySelectedKeyboardInputSourceChanged
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *notification) {
        (void)notification;
        if (!selectingSource) ++sourceGeneration;
        dispatch_async(dispatch_get_main_queue(), ^{ [modes updateSelectedSource]; });
    }];
    [workspace.notificationCenter addObserverForName:NSWorkspaceDidActivateApplicationNotification
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *notification) {
        NSRunningApplication *app=notification.userInfo[NSWorkspaceApplicationKey];
        NSString *identifier=app.bundleIdentifier;
        NSUInteger ticket=++generation;
        NSUInteger sourceTicket=sourceGeneration;
        [modes enter:identifier];
        if (!modes.remember || !identifier.length || IsSecureEventInputEnabled()) return;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,300*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
            if (ticket!=generation || !app.isActive || !modes.remember ||
                (NSEvent.modifierFlags & NSEventModifierFlagCapsLock)) return;
            TISInputSourceRef source=TISCopyCurrentKeyboardInputSource();
            if (!source) return;
            NSString *current=(__bridge NSString *)TISGetInputSourceProperty(source,kTISPropertyInputSourceID);
            BOOL restore=[modes shouldRestore:identifier current:current secure:IsSecureEventInputEnabled()
                                sourceChanged:(sourceTicket!=sourceGeneration)];
            CFRelease(source);
            if (!restore) return;
            NSString *modeID=[NSBundle.mainBundle.bundleIdentifier stringByAppendingString:@".pinyin"];
            if (!modeID) return;
            NSDictionary *filter=@{(__bridge NSString *)kTISPropertyInputSourceID:modeID};
            NSArray *list=CFBridgingRelease(TISCreateInputSourceList((__bridge CFDictionaryRef)filter,false));
            if (list.count && app.isActive) {
                selectingSource=YES;
                TISSelectInputSource((__bridge TISInputSourceRef)list.firstObject);
                dispatch_async(dispatch_get_main_queue(), ^{ selectingSource=NO; });
            }
        });
    }];
}
