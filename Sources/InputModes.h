#import <Cocoa/Cocoa.h>

typedef NS_OPTIONS(NSUInteger, QPPagingKeys) {
    QPPageOriginal = 0,
    QPPageCommaPeriod = 1 << 0,
    QPPageBrackets = 1 << 1,
    QPPageArrows = 1 << 2,
    QPPageTab = 1 << 3,
    QPPageSogou = QPPageCommaPeriod | QPPageBrackets | QPPageArrows
};

static inline BOOL QPIsTerminal(NSString *identifier) {
    return [identifier isEqual:@"com.apple.Terminal"] || [identifier isEqual:@"com.googlecode.iterm2"] ||
           [identifier isEqual:@"dev.warp.Warp-Stable"] || [identifier isEqual:@"com.mitchellh.ghostty"];
}

// Preferences are shared across input sessions.
@interface InputModes : NSObject
@property(nonatomic) QPPagingKeys pagingKeys;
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
