#import <Cocoa/Cocoa.h>
#import "QuickText.h"
#import "SmartRanker.h"

@protocol CandidateSource <NSObject>
@property(nonatomic, readonly) NSArray<Candidate *> *items;
@property(nonatomic, readonly) NSInteger selection;
@property(nonatomic, readonly) NSInteger pageStart;
@optional
@property(nonatomic, readonly) BOOL predicting;
@property(nonatomic, readonly) BOOL expanded;
@property(nonatomic, readonly) NSString *previewText;
@property(nonatomic, readonly) NSString *syllableLabel;
@end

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
@property(nonatomic,readonly) NSString *context;
@property(nonatomic,copy) NSString *application;
@property(nonatomic) BOOL predictionsEnabled;
@property(nonatomic,readonly) BOOL predicting;
@property(nonatomic,readonly) NSRange preeditSelection;
- (void)dismissPrediction;
- (BOOL)canManage:(NSInteger)index;
- (BOOL)manage:(NSInteger)index action:(WordPreference)action;
- (void)resetContext;
- (BOOL)needsCursorCheck;
- (void)checkCursor:(NSUInteger)cursor;
- (void)recordCommit:(NSString *)text at:(NSUInteger)location;
- (void)breakPhrase;
- (void)confirmedAt:(NSUInteger)location;
- (instancetype)initWithEngine:(Engine *)engine;
- (BOOL)key:(NSUInteger)key characters:(NSString *)characters flags:(NSEventModifierFlags)flags;
- (BOOL)turnPage:(NSInteger)direction;
- (BOOL)choose:(NSInteger)index;
- (void)clear;
@end
