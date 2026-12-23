#import <Cocoa/Cocoa.h>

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
@end

@interface ShiftTap : NSObject
- (BOOL)flags:(NSEventModifierFlags)flags key:(NSUInteger)code at:(NSTimeInterval)time;
- (void)cancel;
@end

void ObserveInputApps(InputModes *modes);
