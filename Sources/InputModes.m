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
    BOOL _manual;
}
- (instancetype)initWithDefaults:(NSUserDefaults *)settings {
    if ((self=[super init])) {
        _settings=settings;
        NSNumber *paging = [settings objectForKey:@"CandidatePagingKeys"];
        _pagingKeys = [paging isKindOfClass:NSNumber.class]
            ? paging.unsignedIntegerValue & (QPPageSogou | QPPageTab) : QPPageSogou;
        _tapEnabled=![settings boolForKey:@"DisableShiftTap"];
        _remember=[settings boolForKey:@"RememberApps"];
        _saved=[[settings dictionaryForKey:@"ApplicationModes"] mutableCopy] ?: [NSMutableDictionary dictionary];
    }
    return self;
}
- (void)setPagingKeys:(QPPagingKeys)value {
    _pagingKeys = value;
    [_settings setInteger:value forKey:@"CandidatePagingKeys"];
}
- (void)setTapEnabled:(BOOL)value {
    _tapEnabled=value;
    [_settings setBool:!value forKey:@"DisableShiftTap"];
}
- (void)setRemember:(BOOL)value {
    _remember=value;
    [_settings setBool:value forKey:@"RememberApps"];
    if (_remember && _application.length) {
        NSString *current=_application;
        _application=nil;
        [self enter:current];
    }
    if (!_remember) _useEnglish=_manual;
}
- (void)enter:(NSString *)identifier {
    if (!identifier.length || [identifier isEqual:_application] ||
        [identifier isEqual:NSBundle.mainBundle.bundleIdentifier]) return;
    _application=identifier.copy;
    if (!_remember) return;
    NSNumber *saved=_saved[identifier];
    _useEnglish=saved ? saved.boolValue : QPIsTerminal(identifier) ||
        [identifier isEqual:@"com.microsoft.VSCode"] || [identifier isEqual:@"com.apple.dt.Xcode"];
}
- (void)setUseEnglish:(BOOL)value {
    _useEnglish=value;
    if (_remember && _application.length) {
        _saved[_application]=@(value);
        [_settings setObject:_saved forKey:@"ApplicationModes"];
    } else _manual=value;
}
- (void)forget {
    [_saved removeAllObjects];
    [_settings removeObjectForKey:@"ApplicationModes"];
}
- (BOOL)shouldRestore:(NSString *)identifier current:(NSString *)source secure:(BOOL)secure {
    return [self shouldRestore:identifier current:source secure:secure sourceChanged:NO];
}
- (BOOL)shouldRestore:(NSString *)identifier current:(NSString *)source secure:(BOOL)secure sourceChanged:(BOOL)changed {
    return _remember && !secure && !changed && [identifier isEqual:_application] &&
           [source isEqual:@"com.apple.keylayout.ABC"] && _saved[identifier] &&
           ![_saved[identifier] boolValue];
}
@end

// No polling, focus changes, synthetic key events or global keyboard hooks.
// Restore only a Chinese preference explicitly saved by Shift or the menu.
void ObserveInputApps(InputModes *modes) {
    NSWorkspace *workspace=NSWorkspace.sharedWorkspace;
    __block NSUInteger generation=0;
    __block NSUInteger sourceGeneration=0;
    __block BOOL selectingSource=NO;
    [NSDistributedNotificationCenter.defaultCenter addObserverForName:(__bridge NSString *)kTISNotifySelectedKeyboardInputSourceChanged
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *notification) {
        (void)notification;
        if (!selectingSource) ++sourceGeneration;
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
