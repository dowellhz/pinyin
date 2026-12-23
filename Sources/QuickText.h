#import <Cocoa/Cocoa.h>
#import "Learning.h"

@interface QuickText : NSObject
@property(nonatomic) BOOL historyEnabled;
@property(nonatomic, readonly) NSArray<NSString *> *history;
@property(nonatomic, readonly) NSURL *file;
- (instancetype)initWithFile:(NSURL *)file;
- (void)clearHistory;
- (void)capture:(NSPasteboard *)board secure:(BOOL)secure;
- (BOOL)edit;
- (NSArray<NSString *> *)valuesFor:(NSString *)code learning:(LearnedWords *)learning;
@end
