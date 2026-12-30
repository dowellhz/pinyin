#import "QuickText.h"

@interface QPImportPreview : NSObject
@property(nonatomic, readonly) NSString *format, *contents, *details;
@property(nonatomic, readonly) NSUInteger added, duplicates, invalid;
@end

// Editable, bounded text files only. Learned words never enter these snapshots.
@interface QPUserEntries : NSObject
@property(nonatomic, readonly) NSURL *file;
@property(nonatomic, readonly) BOOL phrases;
@property(nonatomic, readonly) NSString *snapshot;
// Each row is [code, text, optional vocabulary weight].
@property(nonatomic, readonly) NSArray<NSArray<NSString *> *> *rows;
+ (NSString *)suggestedPinyinForWord:(NSString *)word;
- (instancetype)initWithFile:(NSURL *)file phrases:(BOOL)phrases engine:(Engine *)engine;
- (BOOL)reload:(NSError **)error;
- (NSString *)editingRow:(NSInteger)index code:(NSString *)code text:(NSString *)text
                position:(NSInteger)position error:(NSError **)error;
- (NSString *)removingRow:(NSUInteger)index;
- (QPUserEntries *)snapshotForPreview;
- (QPImportPreview *)previewFile:(NSURL *)file error:(NSError **)error;
- (NSString *)mergingFile:(NSURL *)file added:(NSUInteger *)added skipped:(NSUInteger *)skipped error:(NSError **)error;
- (BOOL)save:(NSString *)contents error:(NSError **)error;
- (BOOL)exportTo:(NSURL *)url error:(NSError **)error;
@end

@class InputModes;
@interface QPUserBackup : NSObject
@property(nonatomic,readonly) NSString *summary;
- (instancetype)initWithModes:(InputModes *)modes vocabulary:(NSURL *)words phrases:(NSURL *)phrases;
- (BOOL)exportTo:(NSURL *)url error:(NSError **)error;
- (BOOL)preview:(NSURL *)url error:(NSError **)error;
- (BOOL)restore:(NSError **)error;
@end
