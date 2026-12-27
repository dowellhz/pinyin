#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface QPKeyboardTheme : NSObject
@property(nonatomic, readonly) BOOL dark;
@property(nonatomic, readonly) UIColor *keyboardBackground;
@property(nonatomic, readonly) UIColor *letterKeyColor;
@property(nonatomic, readonly) UIColor *letterKeyHighlightedColor;
@property(nonatomic, readonly) UIColor *systemKeyColor;
@property(nonatomic, readonly) UIColor *systemKeyHighlightedColor;
@property(nonatomic, readonly) UIColor *shiftLatchedKeyColor;
@property(nonatomic, readonly) UIColor *shiftLatchedSymbolColor;
@property(nonatomic, readonly) UIColor *primaryActionKeyColor;
@property(nonatomic, readonly) UIColor *primaryActionHighlightedColor;
@property(nonatomic, readonly) UIColor *keyTextColor;
@property(nonatomic, readonly) UIColor *secondaryTextColor;
@property(nonatomic, readonly) UIColor *accentTextColor;
@property(nonatomic, readonly) UIColor *keyShadowColor;
@property(nonatomic, readonly) UIColor *dividerColor;
@property(nonatomic, readonly) UIColor *calloutFillColor;
@property(nonatomic, readonly) UIColor *calloutBorderColor;
@property(nonatomic, readonly) UIColor *candidatePillColor;

+ (instancetype)themeForDark:(BOOL)dark;
@end

NS_ASSUME_NONNULL_END
