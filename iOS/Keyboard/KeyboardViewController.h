#import <UIKit/UIKit.h>

@interface KeyboardViewController : UIInputViewController
#ifdef QINGPIN_TESTING
@property(nonatomic, strong, nullable) NSNumber *testingInterfaceIdiom;
- (void)setSimulatedFoldRegionInKeyboard:(CGRect)foldInContent;
- (BOOL)handleHardwareKeyInput:(NSString * _Nullable)characters
                 modifierFlags:(UIKeyModifierFlags)flags
                       keyCode:(UIKeyboardHIDUsage)keyCode;
#endif
@end
