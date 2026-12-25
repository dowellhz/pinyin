#import <Foundation/Foundation.h>

enum { MaxInput = 63, PageSize = 8, GridSize = 3*PageSize };

@interface Candidate : NSObject
@property(nonatomic, copy) NSString *text;
@property(nonatomic) NSUInteger consumed;
// UTF-16 length of the decoded prefix shared by exact full-pinyin tail alternatives.
@property(nonatomic) NSUInteger sentencePrefixLength;
// An assembled abbreviation is less reliable than a direct dictionary entry.
@property(nonatomic) BOOL composedInitials;
// Spelling repairs remain selectable but do not compete as homophones.
@property(nonatomic) BOOL corrected;
// Matched both the surname and given-name indexes.
@property(nonatomic) BOOL personalName;
@end

@interface Engine : NSObject
@property(nonatomic) BOOL disableCorrections;
@property(nonatomic) BOOL disableEnglish;
- (instancetype)initWithPath:(NSString *)path;
// Replace an optional, bounded vocabulary without changing the mapped dictionary.
- (BOOL)loadVocabulary:(NSURL *)file error:(NSError **)error;
@property(nonatomic,readonly) NSUInteger vocabularyCount;
- (NSArray<Candidate *> *)lookup:(NSString *)input;
- (NSArray<NSString *> *)sentenceAlternatives:(NSString *)input;
// Costs are the decoder's excess cost over its best path, in hundredths
// of a log unit. They are useful only within the same full spelling.
- (NSArray<NSString *> *)sentenceAlternatives:(NSString *)input
                                 excessCosts:(NSMutableDictionary<NSString *,NSNumber *> *)costs;
- (NSString *)placeForInput:(NSString *)input;
- (NSArray<NSString *> *)syllables:(NSString *)input;
- (NSArray<Candidate *> *)characters:(NSString *)syllable;
@end
