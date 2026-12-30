#import <InputMethodKit/InputMethodKit.h>
#import "Client.h"
#import "InputModes.h"
#import "Panel.h"

NSURL *QPVocabularyFileURL(void);

@interface QingInputController : IMKInputController
- (void)applyRestoredSettings;
- (void)showPreferences:(id)sender;
+ (void)configureSharedEngine:(Engine *)engine
                       ranker:(SmartRanker *)ranker
                     learning:(LearnedWords *)learning
                        modes:(InputModes *)modes
                    shortcuts:(QuickText *)shortcuts
                  predictions:(BOOL)predictions;
#ifdef QINGPIN_TESTING
@property(nonatomic, readonly) Session *session;
@property(nonatomic, readonly) BOOL candidatesVisible;
@property(nonatomic, readonly, copy) void (^candidateClickHandler)(NSInteger index);
@property(nonatomic) uint32_t simulatedMouseDownCount;
- (void)setSimulatedFocusedClient:(id<IMKTextInput>)client;
- (void)setSimulatesServerClientTracking:(BOOL)enabled;
- (void)recoverBlockedInput:(id)sender;
- (instancetype)initForTestingWithEngine:(Engine *)testEngine
                                  ranker:(SmartRanker *)testRanker
                                learning:(LearnedWords *)testLearning
                                   modes:(InputModes *)testModes
                                  client:(id<IMKTextInput>)testClient;
#endif
@end
