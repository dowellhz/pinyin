#import <Foundation/Foundation.h>

enum { MaxInput = 63, PageSize = 8, GridSize = 3*PageSize };

@interface Candidate : NSObject
@property(nonatomic, copy) NSString *text;
@property(nonatomic) NSUInteger consumed;
@end

@interface Engine : NSObject
@property(nonatomic) BOOL disableCorrections;
@property(nonatomic) BOOL disableEnglish;
- (instancetype)initWithPath:(NSString *)path;
- (NSArray<Candidate *> *)lookup:(NSString *)input;
- (NSArray<Candidate *> *)englishCompletions:(NSString *)input;
- (NSArray<NSString *> *)syllables:(NSString *)input;
- (NSArray<Candidate *> *)characters:(NSString *)syllable;
@end
