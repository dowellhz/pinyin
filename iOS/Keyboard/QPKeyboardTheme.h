#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface QPKeyboardTheme : NSObject
@property(nonatomic, readonly) BOOL dark;
@property(nonatomic, readonly) UIColor *keyboardBackground;
@property(nonatomic, readonly) UIColor *candidateCardColor;
@property(nonatomic, readonly) UIColor *candidateCardBorderColor;
@property(nonatomic, readonly) UIColor *candidatePrimaryBarColor;
@property(nonatomic, readonly) UIColor *letterKeyColor;
@property(nonatomic, readonly) UIColor *letterKeyHighlightedColor;
@property(nonatomic, readonly) UIColor *systemKeyColor;
@property(nonatomic, readonly) UIColor *systemKeyHighlightedColor;
@property(nonatomic, readonly) UIColor *keyBorderColor;
@property(nonatomic, readonly) UIColor *shiftLatchedKeyColor;
@property(nonatomic, readonly) UIColor *shiftLatchedTextColor;
@property(nonatomic, readonly) UIColor *confirmKeyColor;
@property(nonatomic, readonly) UIColor *confirmKeyHighlightedColor;
@property(nonatomic, readonly) UIColor *confirmKeyTextColor;
@property(nonatomic, readonly) UIColor *keyTextColor;
@property(nonatomic, readonly) UIColor *secondaryTextColor;
@property(nonatomic, readonly) UIColor *dividerColor;
@property(nonatomic, readonly) UIColor *calloutFillColor;
@property(nonatomic, readonly) UIColor *calloutBorderColor;

+ (instancetype)themeForDark:(BOOL)dark;
@end

NS_ASSUME_NONNULL_END
