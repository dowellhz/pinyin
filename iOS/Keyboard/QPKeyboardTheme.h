#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface QPKeyboardTheme : NSObject
@property(nonatomic, copy, readonly) NSString *identifier;
@property(nonatomic, copy, readonly) NSString *displayName;
@property(nonatomic, readonly) BOOL dark;
@property(nonatomic, readonly) BOOL isTextured;
@property(nonatomic, readonly) BOOL letterUsesAspectFit;
@property(nonatomic, readonly) BOOL t9UsesSelectSurface;
@property(nonatomic, readonly) BOOL usesSerifFont;
@property(nonatomic, readonly) CGFloat keyLegendYOffset;

@property(nonatomic, readonly) UIColor *keyboardBackground;
@property(nonatomic, readonly) UIColor *candidateCardColor;
@property(nonatomic, readonly) UIColor *candidateCardBorderColor;
@property(nonatomic, readonly) UIColor *candidatePrimaryTextColor;
@property(nonatomic, readonly) UIColor *candidateSecondaryTextColor;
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
@property(nonatomic, readonly) UIColor *systemKeyTextColor;
@property(nonatomic, readonly) UIColor *spaceKeyTextColor;
@property(nonatomic, readonly) UIColor *secondaryTextColor;
@property(nonatomic, readonly) UIColor *dividerColor;
@property(nonatomic, readonly) UIColor *calloutFillColor;
@property(nonatomic, readonly) UIColor *calloutBorderColor;

@property(nonatomic, readonly, nullable) UIImage *backgroundImage;
@property(nonatomic, readonly, nullable) UIImage *candidateImage;
@property(nonatomic, readonly, nullable) UIImage *letterKeyImage;
@property(nonatomic, readonly, nullable) UIImage *functionKeyImage;
@property(nonatomic, readonly, nullable) UIImage *selectKeyImage;
@property(nonatomic, readonly, nullable) UIImage *confirmKeyImage;
@property(nonatomic, readonly, nullable) UIImage *t9KeyImage;

+ (NSArray<NSString *> *)availableThemeIdentifiers;
+ (NSString *)displayNameForIdentifier:(NSString *)identifier;

+ (instancetype)themeForDark:(BOOL)dark;
+ (instancetype)themeWithIdentifier:(nullable NSString *)identifier dark:(BOOL)dark;
+ (instancetype)currentThemeForDark:(BOOL)dark;
+ (void)purgeMemoryCache;

- (UIFont *)fontOfSize:(CGFloat)size weight:(UIFontWeight)weight;

+ (void)drawSliceImage:(UIImage *)image
                inRect:(CGRect)rect
             aspectFit:(BOOL)aspectFit
           highlighted:(BOOL)highlighted
             lightTint:(BOOL)lightTint;
@end

NS_ASSUME_NONNULL_END
