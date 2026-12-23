#import "Client.h"

typedef void (^OpenDraft)(NSString *bundleID, NSURL *url);
typedef NSString *(^ReadClipboard)(void);

// The bar never needs the surrounding document or the normal typing history.
@interface AssistantBar : NSObject <CandidateSource>
@property(nonatomic, readonly) NSArray<Candidate *> *items;
@property(nonatomic, readonly) NSInteger selection;
@property(nonatomic, readonly) NSInteger pageStart;
@property(nonatomic, readonly) BOOL closed;
- (instancetype)initWithClipboard:(BOOL)clipboard;
- (BOOL)navigate:(NSUInteger)key characters:(NSString *)characters;
- (void)page:(NSInteger)direction;
- (void)activate:(NSInteger)index client:(id<IMKTextInput>)client
       clipboard:(ReadClipboard)readClipboard open:(OpenDraft)open;
@end
