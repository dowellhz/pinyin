#import <UIKit/UIKit.h>

@interface KeyboardViewController : UIInputViewController
#ifdef QINGPIN_TESTING
- (BOOL)handleHardwareKeyInput:(NSString * _Nullable)characters
                 modifierFlags:(UIKeyModifierFlags)flags
                       keyCode:(UIKeyboardHIDUsage)keyCode;
#endif
@end
