#import <Cocoa/Cocoa.h>

static inline BOOL QPIsTerminal(NSString *identifier) {
    return [identifier isEqual:@"com.apple.Terminal"] || [identifier isEqual:@"com.googlecode.iterm2"] ||
           [identifier isEqual:@"dev.warp.Warp-Stable"] || [identifier isEqual:@"com.mitchellh.ghostty"];
}

// Language preferences belong to QingPin and are shared across input sessions.
@interface InputModes : NSObject
@property(nonatomic) BOOL remember;
@property(nonatomic) BOOL tapEnabled;
@property(nonatomic) BOOL useEnglish;
@property(nonatomic, readonly) NSString *application;
- (instancetype)initWithDefaults:(NSUserDefaults *)settings;
- (void)enter:(NSString *)identifier;
- (void)forget;
- (BOOL)shouldRestore:(NSString *)identifier current:(NSString *)source secure:(BOOL)secure;
- (BOOL)shouldRestore:(NSString *)identifier current:(NSString *)source secure:(BOOL)secure sourceChanged:(BOOL)changed;
@end

@interface ShiftTap : NSObject
- (BOOL)flags:(NSEventModifierFlags)flags key:(NSUInteger)code at:(NSTimeInterval)time;
- (void)cancel;
@end

void ObserveInputApps(InputModes *modes);
