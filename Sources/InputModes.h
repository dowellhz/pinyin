#import <Cocoa/Cocoa.h>

// State belongs to QingPin. An English selection passes keystrokes to the client.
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
