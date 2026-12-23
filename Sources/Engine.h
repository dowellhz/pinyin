#import <Foundation/Foundation.h>

enum { MaxInput = 63, PageSize = 5 };

@interface Candidate : NSObject
@property(nonatomic, copy) NSString *text;
@property(nonatomic) NSUInteger consumed;
@end

@interface Engine : NSObject
@property(nonatomic) BOOL disableCorrections;
- (instancetype)initWithPath:(NSString *)path;
- (NSArray<Candidate *> *)lookup:(NSString *)input;
- (NSArray<NSString *> *)syllables:(NSString *)input;
- (NSArray<Candidate *> *)characters:(NSString *)syllable;
@end
