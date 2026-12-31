#include <TargetConditionals.h>
#if TARGET_OS_OSX
#import <Cocoa/Cocoa.h>
#else
#import <Foundation/Foundation.h>
#endif
#import "Learning.h"

@interface QuickText : NSObject
@property(nonatomic) BOOL historyEnabled;
@property(nonatomic, readonly) NSArray<NSString *> *history;
@property(nonatomic, readonly) NSURL *file;
- (instancetype)initWithFile:(NSURL *)file;
- (void)clearHistory;
#if TARGET_OS_OSX
#ifdef QINGPIN_TESTING
- (void)capture:(NSPasteboard *)board secure:(BOOL)secure;
#endif
- (BOOL)edit;
+ (NSArray<NSString *> *)parsePhraseLine:(NSString *)line;
- (void)invalidatePhrases;
- (void)preparePhrases;
- (NSArray<NSString *> *)directPhrases:(NSString *)code;
#endif
- (NSArray<NSString *> *)valuesFor:(NSString *)code learning:(LearnedWords *)learning;
@end
