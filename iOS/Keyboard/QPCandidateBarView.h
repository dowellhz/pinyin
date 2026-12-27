#import <UIKit/UIKit.h>
#import "Engine.h"
#import "QPKeyboardTheme.h"

NS_ASSUME_NONNULL_BEGIN

@class QPCandidateBarView;

@protocol QPCandidateBarDelegate <NSObject>
- (void)candidateBar:(QPCandidateBarView *)bar didSelectCandidateAtIndex:(NSUInteger)index;
- (void)candidateBar:(QPCandidateBarView *)bar didLongPressCandidateAtIndex:(NSUInteger)index sourceView:(UIView *)view;
- (void)candidateBar:(QPCandidateBarView *)bar didTapQuickPunctuation:(NSString *)symbol;
- (void)candidateBarDidToggleExpand:(QPCandidateBarView *)bar;
@end

@interface QPCandidateBarView : UIView
@property(nonatomic, weak, nullable) id<QPCandidateBarDelegate> delegate;
@property(nonatomic, strong) QPKeyboardTheme *theme;
@property(nonatomic) BOOL expanded;
@property(nonatomic) BOOL englishMode;

- (void)updateWithCandidates:(NSArray<Candidate *> *)candidates
                  predicting:(BOOL)predicting
                     preedit:(nullable NSString *)preedit;
@end

NS_ASSUME_NONNULL_END
