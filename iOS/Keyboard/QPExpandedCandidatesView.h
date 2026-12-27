#import <UIKit/UIKit.h>
#import "Engine.h"
#import "QPKeyboardTheme.h"

NS_ASSUME_NONNULL_BEGIN

@class QPExpandedCandidatesView;

@protocol QPExpandedCandidatesDelegate <NSObject>
- (void)expandedView:(QPExpandedCandidatesView *)view didSelectCandidateAtIndex:(NSUInteger)index;
- (void)expandedViewDidTapCollapse:(QPExpandedCandidatesView *)view;
- (void)expandedViewDidTapBackspace:(QPExpandedCandidatesView *)view;
- (void)expandedViewDidTapClear:(QPExpandedCandidatesView *)view;
@end

@interface QPExpandedCandidatesView : UIView
@property(nonatomic, weak, nullable) id<QPExpandedCandidatesDelegate> delegate;
@property(nonatomic, strong) QPKeyboardTheme *theme;
- (void)reloadWithCandidates:(NSArray<Candidate *> *)candidates;
@end

NS_ASSUME_NONNULL_END
