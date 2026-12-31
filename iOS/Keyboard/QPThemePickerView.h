#import <UIKit/UIKit.h>
#import "QPKeyboardTheme.h"

NS_ASSUME_NONNULL_BEGIN

@interface QPThemePickerView : UIView

@property(nonatomic) CGRect verticalFold;
@property(nonatomic, copy, nullable) void (^onSelectTheme)(NSString *identifier);
@property(nonatomic, copy, nullable) dispatch_block_t onClose;

- (void)reloadWithTheme:(QPKeyboardTheme *)theme
       activeIdentifier:(NSString *)activeID
                 t9Mode:(BOOL)isT9Mode
             systemDark:(BOOL)sysDark;

@end

NS_ASSUME_NONNULL_END
