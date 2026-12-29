#import <UIKit/UIKit.h>
#import "QPKeyboardTheme.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, QPKeyPage) {
    QPKeyPageLetters = 0,
    QPKeyPageNumbers = 1,
    QPKeyPageSymbols = 2
};

typedef NS_ENUM(NSInteger, QPShiftState) {
    QPShiftLower = 0,
    QPShiftOnce = 1,
    QPShiftCaps = 2
};

@class QPKeyGridView;

@protocol QPKeyGridDelegate <NSObject>
- (void)keyGrid:(QPKeyGridView *)grid didTapText:(NSString *)text;
- (void)keyGrid:(QPKeyGridView *)grid didTapSwipeUpText:(NSString *)text;
- (void)keyGridDidTapBackspace:(QPKeyGridView *)grid accelerated:(BOOL)accelerated;
- (void)keyGridDidSwipeClearBackspace:(QPKeyGridView *)grid;
- (void)keyGridDidTapSpace:(QPKeyGridView *)grid;
- (void)keyGridDidTapReturn:(QPKeyGridView *)grid;
- (void)keyGridDidLongPressReturn:(QPKeyGridView *)grid;
- (void)keyGridDidToggleLanguage:(QPKeyGridView *)grid;
- (void)keyGridDidTapApostrophe:(QPKeyGridView *)grid;
- (void)keyGrid:(QPKeyGridView *)grid didChangeShift:(QPShiftState)shift;
- (void)keyGrid:(QPKeyGridView *)grid didChangePage:(QPKeyPage)page;
- (void)keyGrid:(QPKeyGridView *)grid moveCursorBy:(NSInteger)offset;
- (void)keyGrid:(QPKeyGridView *)grid handleGlobeFromView:(UIView *)view withEvent:(nullable UIEvent *)event;
- (void)keyGridPlayFeedback:(QPKeyGridView *)grid isModifier:(BOOL)isModifier;
@end

@interface QPKeyGridView : UIView <UIInputViewAudioFeedback>
@property(nonatomic, weak, nullable) id<QPKeyGridDelegate> delegate;
@property(nonatomic, strong) QPKeyboardTheme *theme;
@property(nonatomic) BOOL t9Layout;
@property(nonatomic) BOOL englishMode;
@property(nonatomic) BOOL composing;
@property(nonatomic) BOOL showsGlobeKey;
@property(nonatomic, copy, nullable) NSString *pinyinTail;
@property(nonatomic) QPKeyPage page;
@property(nonatomic) QPShiftState shiftState;
@property(nonatomic, copy) NSString *returnTitle;
@property(nonatomic) BOOL returnProminent;
- (void)cancelActiveInteractions;
#ifdef QINGPIN_TESTING
@property(nonatomic) CGRect simulatedFoldRegion;
- (NSInteger)keyIndexAtPoint:(CGPoint)pt;
#endif
@end

NS_ASSUME_NONNULL_END
