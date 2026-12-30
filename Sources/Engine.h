#include <TargetConditionals.h>
#import <Foundation/Foundation.h>

enum { MaxInput = 63, PageSize = 8, GridSize = 3*PageSize };

@interface Candidate : NSObject
@property(nonatomic, copy) NSString *text;
@property(nonatomic) NSUInteger consumed;
#if TARGET_OS_IOS || defined(QP_ENABLE_T9)
@property(nonatomic, copy) NSString *pinyin;
@property(nonatomic) int lexicalCost;
#endif
// UTF-16 length of the decoded prefix shared by exact full-pinyin tail alternatives.
@property(nonatomic) NSUInteger sentencePrefixLength;
// A speculative abbreviation must not displace a literal full reading.
@property(nonatomic) BOOL composedInitials;
// Spelling repairs remain selectable but do not compete as homophones.
@property(nonatomic) BOOL corrected;
// Matched both the surname and given-name indexes.
@property(nonatomic) BOOL personalName;
// Whole word from the supplemental index matching every spelled syllable.
@property(nonatomic) BOOL shortFullWord;
// A literal entry from the user's optional vocabulary.
@property(nonatomic) BOOL customWord;
// Full-spelling name with a confident context-free score from the bundled model.
@property(nonatomic) BOOL modelName;
// Unrecognized raw letters, distinct from a dictionary English match.
@property(nonatomic) BOOL rawLetters;
@end

// Apply only after model and personal ranking. Keep the full candidate pool
// intact for paging, with the same Candidate objects and input offsets.
FOUNDATION_EXPORT NSArray<Candidate *> *QPCandidatesForDisplay(NSArray<Candidate *> *ranked,
                                                              NSUInteger inputLength);

@class Engine;
// Extract unique complete Hanzi candidates shared by runtime and offline tools.
FOUNDATION_EXPORT NSArray<NSString *> *QPCompleteCandidates(Engine *engine, NSString *input,
                                                            NSArray<Candidate *> *items,
                                                            NSUInteger limit);

typedef struct {
    uint8_t startSyl;
    uint8_t sylLen;
    uint16_t cost;
    unichar chars[6];
} QPWordSpan;

@interface Engine : NSObject
@property(nonatomic) BOOL disableCorrections;
@property(nonatomic) BOOL disableEnglish;
- (instancetype)initWithPath:(NSString *)path;
// Replace an optional, bounded vocabulary without changing the mapped dictionary.
#if TARGET_OS_OSX
- (NSArray<NSString *> *)charactersForStrokes:(NSString *)query;
- (NSString *)literalWordForSounds:(NSArray<NSString *> *)sounds;
+ (BOOL)validateVocabularyText:(NSString *)data error:(NSError **)error;
- (BOOL)loadVocabularyText:(NSString *)data error:(NSError **)error;
#endif
- (BOOL)loadVocabulary:(NSURL *)file error:(NSError **)error;
@property(nonatomic,readonly) NSUInteger vocabularyCount;
- (NSArray<Candidate *> *)lookup:(NSString *)input;
#if TARGET_OS_IOS || defined(QP_ENABLE_T9)
- (NSArray<Candidate *> *)lookupT9:(NSString *)input;
- (NSArray<NSString *> *)t9Syllables:(NSString *)input;
- (NSString *)t9PinyinForWord:(NSString *)word raw:(NSString *)input;
#endif
// Fast full-pinyin Viterbi path cost without allocating candidates. Returns INT_MAX if unparseable.
- (int)fullPathCost:(const char *)key length:(int)length;
// Populate exact 2-char whole-word lexical costs (combining words.bin & short.qps on the 100*ln scale) and return best fullPathCost.
- (int)twoCharDirectCosts:(NSString *)input into:(NSMutableDictionary<NSString *, NSNumber *> *)outCosts;
- (void)twoCharShortExactScores:(NSString *)input into:(NSMutableDictionary<NSString *, NSNumber *> *)outScores;
- (int)wordSpansForInput:(NSString *)input
                longMask:(uint64_t *)outLongMask
                compMask:(uint64_t *)outCompMask
               syllables:(NSArray<NSString *> * __autoreleasing *)outSyllables
                   spans:(QPWordSpan *)outSpans
                maxSpans:(int)maxSpans;
- (NSArray<NSString *> *)sentenceAlternatives:(NSString *)input;
// Costs are the decoder's excess cost over its best path, in hundredths
// of a log unit. They are useful only within the same full spelling.
- (NSArray<NSString *> *)sentenceAlternatives:(NSString *)input
                                 excessCosts:(NSMutableDictionary<NSString *,NSNumber *> *)costs;
- (NSArray<NSString *> *)sentenceAlternatives:(NSString *)input
                                 excessCosts:(NSMutableDictionary<NSString *,NSNumber *> *)costs
                                       pairs:(NSData *)pairsData;
- (NSArray<NSString *> *)mixedPhraseCandidatesForParts:(NSArray<NSString *> *)parts
                                           contextLast:(unichar)ctxLast
                                                 pairs:(NSData *)pairsData;
- (NSString *)placeForInput:(NSString *)input;
- (NSString *)continuationForInput:(NSString *)input context:(NSString *)context;
- (NSArray<NSString *> *)pureInitialPhrasesForInput:(NSString *)input limit:(NSUInteger)limit;
#if TARGET_OS_OSX
- (NSArray<NSString *> *)twoCharacterWordsForInitials:(NSString *)input;
#endif
- (NSArray<NSString *> *)syllables:(NSString *)input;
// Each set bit marks a syllable belonging to a dictionary word of at least three characters.
- (NSArray<NSString *> *)syllables:(NSString *)input longWords:(uint64_t *)mask;
// Each set bit marks a syllable belonging to a 3+ char word or a confident 2-char dictionary compound.
- (NSArray<NSString *> *)syllables:(NSString *)input compoundWords:(uint64_t *)mask;
- (NSArray<NSString *> *)syllables:(NSString *)input longWords:(uint64_t *)longMask compoundWords:(uint64_t *)compMask;
- (NSArray<Candidate *> *)characters:(NSString *)syllable;
@end
