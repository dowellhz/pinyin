#import <UIKit/UIKit.h>
#import "Engine.h"
#import "QPKeyboardTheme.h"

NS_ASSUME_NONNULL_BEGIN

@class QPExpandedCandidatesView;

@protocol QPExpandedCandidatesDelegate <NSObject>
- (void)expandedView:(QPExpandedCandidatesView *)view
  didSelectCandidate:(nullable Candidate *)candidate
             atIndex:(NSUInteger)index;
- (void)expandedView:(QPExpandedCandidatesView *)view
   didSelectSyllable:(nullable NSString *)syllable;
- (void)expandedViewDidTapCollapse:(QPExpandedCandidatesView *)view;
- (void)expandedViewDidTapBackspace:(QPExpandedCandidatesView *)view;
- (void)expandedViewDidTapClear:(QPExpandedCandidatesView *)view;
@end

@interface QPExpandedCandidatesView : UIView
@property(nonatomic, weak, nullable) id<QPExpandedCandidatesDelegate> delegate;
@property(nonatomic, strong) QPKeyboardTheme *theme;
@property(nonatomic, readonly) BOOL hasActiveCandidateTouch;
- (void)reloadWithCandidates:(NSArray<Candidate *> *)candidates;
- (void)reloadWithCandidates:(NSArray<Candidate *> *)candidates
                   syllables:(nullable NSArray<NSString *> *)syllables
            selectedSyllable:(nullable NSString *)selectedSyllable;
- (void)purgeSensitiveTitles;
@property(nonatomic) CGRect verticalFold;
@end

NS_ASSUME_NONNULL_END
