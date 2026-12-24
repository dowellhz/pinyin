#import <Foundation/Foundation.h>

enum { MaxInput = 63, PageSize = 8, GridSize = 3*PageSize };

@interface Candidate : NSObject
@property(nonatomic, copy) NSString *text;
@property(nonatomic) NSUInteger consumed;
// UTF-16 length of the decoded prefix shared by exact full-pinyin tail alternatives.
@property(nonatomic) NSUInteger sentencePrefixLength;
// An assembled abbreviation is less reliable than a direct dictionary entry.
@property(nonatomic) BOOL composedInitials;
@end

@interface Engine : NSObject
@property(nonatomic) BOOL disableCorrections;
@property(nonatomic) BOOL disableEnglish;
- (instancetype)initWithPath:(NSString *)path;
- (NSArray<Candidate *> *)lookup:(NSString *)input;
- (NSArray<NSString *> *)sentenceAlternatives:(NSString *)input;
- (NSArray<NSString *> *)syllables:(NSString *)input;
- (NSArray<Candidate *> *)characters:(NSString *)syllable;
@end
