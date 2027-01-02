#include <TargetConditionals.h>
#import <Foundation/Foundation.h>

enum { MaxInput = 63, PageSize = 8, GridSize = 3*PageSize };

@interface Candidate : NSObject
@property(nonatomic, copy) NSString *text;
// Optional UI-only pronunciation hint (e.g. "模mú板" when typed as "moban"); never committed or learned.
@property(nonatomic, copy) NSString *annotatedText;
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
// Only on the leading custom word. Zero unless the top weights tie.
@property(nonatomic) uint8_t customTieCount;
// Full-spelling name with a confident context-free score from the bundled model.
@property(nonatomic) BOOL modelName;
// Unrecognized raw letters, distinct from a dictionary English match.
@property(nonatomic) BOOL rawLetters;
@end
