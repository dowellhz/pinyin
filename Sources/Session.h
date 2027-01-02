#include <TargetConditionals.h>
#if TARGET_OS_OSX
#import "InputModes.h"
#else
#import <Foundation/Foundation.h>
typedef NS_OPTIONS(NSUInteger, NSEventModifierFlags) {
    NSEventModifierFlagCapsLock = 1 << 16,
    NSEventModifierFlagShift    = 1 << 17,
    NSEventModifierFlagControl  = 1 << 18,
    NSEventModifierFlagOption   = 1 << 19,
    NSEventModifierFlagCommand  = 1 << 20,
    NSEventModifierFlagDeviceIndependentFlagsMask = 0xffff0000UL
};
enum {
    kVK_Return = 0x24,
    kVK_Tab = 0x30,
    kVK_Delete = 0x33,
    kVK_Escape = 0x35,
    kVK_ANSI_KeypadEnter = 0x4C,
    kVK_PageUp = 0x74,
    kVK_PageDown = 0x79,
    kVK_LeftArrow = 0x7B,
    kVK_RightArrow = 0x7C,
    kVK_DownArrow = 0x7D,
    kVK_UpArrow = 0x7E
};
#endif
#import "QuickText.h"
#import "SmartRanker.h"

@protocol CandidateSource <NSObject>
@property(nonatomic, readonly) NSArray<Candidate *> *items;
@property(nonatomic, readonly) NSInteger selection;
@property(nonatomic, readonly) NSInteger pageStart;
@optional
#if TARGET_OS_OSX
- (NSString *)displayTextForCandidate:(Candidate *)item;
@property(nonatomic, readonly) BOOL vertical;
@property(nonatomic, readonly) NSInteger candidateCount;
@property(nonatomic, readonly) NSInteger candidateFontSize;
#endif
@property(nonatomic, readonly) BOOL predicting;
@property(nonatomic, readonly) BOOL expanded;
@property(nonatomic, readonly) NSString *syllableLabel;
@end

enum { MaxInlinePrefix = 128 };

// One composition per client, one shared read-only engine per process.
@interface Session : NSObject <CandidateSource>
@property(nonatomic, readonly) NSString *raw;
@property(nonatomic, readonly) BOOL expanded;
@property(nonatomic, readonly) NSString *preedit;
@property(nonatomic, readonly) NSString *syllableLabel;
@property(nonatomic, readonly) NSArray<Candidate *> *items;
@property(nonatomic, readonly) NSInteger selection;
@property(nonatomic, readonly) NSInteger pageStart;
@property(nonatomic, readonly) NSString *commit;
@property(nonatomic,strong) LearnedWords *learning;
@property(nonatomic,strong) QuickText *quickText;
@property(nonatomic,strong) SmartRanker *ranker;
// The visible, focused panel decides whether it is safe to apply a late result.
@property(nonatomic,copy) void (^refreshCandidates)(dispatch_block_t apply);
@property(nonatomic,copy) void (^onLimitReached)(void);
- (void)cancelRanking;
@property(nonatomic,readonly) NSString *context;
@property(nonatomic) NSTimeInterval contextIdleTimeout;
@property(nonatomic,copy) NSString *application;
@property(nonatomic,readonly) BOOL terminal;
@property(nonatomic) BOOL predictionsEnabled;
#if TARGET_OS_OSX
@property(nonatomic) QPPagingKeys pagingKeys;
@property(nonatomic) QPSpelling spelling;
@property(nonatomic) NSUInteger fuzzySounds;
@property(nonatomic) BOOL quickPick;
@property(nonatomic) QPTypingOptions typingOptions;
@property(nonatomic, readonly) BOOL vertical;
- (BOOL)canSaveCandidate:(NSInteger)index;
@property(nonatomic, readonly) NSInteger spacingClass;
- (NSInteger)spacingForText:(NSString *)text;
- (void)recordSpacing:(NSInteger)kind endingAt:(NSUInteger)end;
@property(nonatomic) NSInteger candidateCount;
@property(nonatomic) NSInteger candidateFontSize;
@property(nonatomic) BOOL pairPunctuation;
@property(nonatomic) BOOL englishPunctuation;
#endif
#if TARGET_OS_IOS
@property(nonatomic) BOOL t9Mode;
@property(nonatomic, readonly) NSArray<NSString *> *t9Syllables;
@property(nonatomic, copy, readonly) NSString *t9FilterSyllable;
- (BOOL)selectT9Syllable:(NSString *)syllable;
- (void)stageInlineCommitAt:(NSUInteger)location;
#endif
@property(nonatomic,copy) NSString *inlinePrefix;
@property(nonatomic, readonly) BOOL hasActiveComposition;
@property(nonatomic) BOOL commitPaused;
#if TARGET_OS_OSX
@property(nonatomic) BOOL clientMarked;
@property(nonatomic) BOOL deliveringClient;
@property(nonatomic, readonly) BOOL clientActive;
@property(nonatomic, readonly) NSUInteger clientGeneration;
@property(nonatomic,copy) NSString *markedClientText;
@property(nonatomic) NSRange markedClientSelection;
@property(nonatomic) NSUInteger markedClientLocation;
@property(nonatomic) NSUInteger markedClientFallbackCursor;
@property(nonatomic) NSUInteger markedClientFallbackLen;
@property(nonatomic) BOOL markedClientRangeSupported;
- (void)activateForClient:(id)client;
- (BOOL)isBoundToClient:(id)client;
- (BOOL)isBoundToClientPtr:(const void *)ptr;
- (BOOL)matchesBoundClient:(id)client;
- (BOOL)isRetiredClient:(id)client;
- (void)recordMarkOwner:(id)client;
- (BOOL)ownsMarkInClient:(id)client;
@property(nonatomic, copy, readonly) NSString *unresolvedMarkText;
@property(nonatomic, readonly) NSUInteger unresolvedMarkLocation;
@property(nonatomic, readonly) NSUInteger unresolvedMarkFallbackCursor;
@property(nonatomic, readonly) NSUInteger unresolvedMarkFallbackLen;
@property(nonatomic, readonly) BOOL unresolvedMarkRangeSupported;
- (void)recordUnresolvedMarkForClient:(id)client
                                 text:(NSString *)text
                             location:(NSUInteger)location
                       fallbackCursor:(NSUInteger)fallbackCursor
                          fallbackLen:(NSUInteger)fallbackLen
                       rangeSupported:(BOOL)rangeSupported;
- (BOOL)hasUnresolvedMarkForClient:(id)client;
- (void)clearUnresolvedMark;
- (void)invalidateClientSession;
- (void)resetClientState;
#endif
@property(nonatomic,readonly) BOOL predicting;
@property(nonatomic,readonly) NSRange preeditSelection;
- (void)dismissPrediction;
- (BOOL)canManage:(NSInteger)index;
- (BOOL)manage:(NSInteger)index action:(WordPreference)action;
- (void)resetContext;
- (void)purgeIdleState;
- (void)scheduleIdleCleanupIfNeeded;
- (BOOL)needsCursorCheckIn:(id)client;
- (void)checkCursor:(NSUInteger)cursor;
- (void)recordCommit:(NSString *)text at:(NSUInteger)location;
- (void)recordOutput:(NSString *)text endingAt:(NSUInteger)cursor client:(id)client;
- (void)breakPhrase;
- (void)confirmedAt:(NSUInteger)location;
- (void)stageConfirmedAt:(NSUInteger)location;
- (BOOL)hasPendingLearningForCommit:(BOOL)includeCurrent;
- (void)flushPendingChoices;
- (void)discardPendingChoices;
- (instancetype)initWithEngine:(Engine *)engine;
- (BOOL)key:(NSUInteger)key characters:(NSString *)characters flags:(NSEventModifierFlags)flags;
- (BOOL)turnPage:(NSInteger)direction;
- (BOOL)choose:(NSInteger)index;
- (void)restoreRaw:(NSString *)raw;
#if TARGET_OS_IOS
- (void)restoreRaw:(NSString *)raw t9Filter:(NSString *)filter;
- (void)restoreItems:(NSArray<Candidate *> *)items;
#endif
- (void)clear;
@end
