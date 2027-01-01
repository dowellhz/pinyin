#import <Cocoa/Cocoa.h>

typedef NS_OPTIONS(NSUInteger, QPPagingKeys) {
    QPPageOriginal = 0,
    QPPageCommaPeriod = 1 << 0,
    QPPageBrackets = 1 << 1,
    QPPageArrows = 1 << 2,
    QPPageTab = 1 << 3,
    QPPageDefault = QPPageBrackets | QPPageArrows,
    QPPageAll = QPPageDefault | QPPageCommaPeriod | QPPageTab
};

typedef NS_ENUM(NSInteger, QPAppLanguage) {
    QPLanguageInherit, QPLanguageRemember, QPLanguageChinese, QPLanguageEnglish
};
typedef NS_ENUM(NSInteger, QPAppPunctuation) {
    QPPunctuationInherit, QPPunctuationChinese, QPPunctuationEnglish
};

static inline BOOL QPIsTerminal(NSString *identifier) {
    return [identifier isEqual:@"com.apple.Terminal"] || [identifier isEqual:@"com.googlecode.iterm2"] ||
           [identifier isEqual:@"dev.warp.Warp-Stable"] || [identifier isEqual:@"com.mitchellh.ghostty"];
}

typedef NS_ENUM(NSInteger, QPSpelling) {
    QPFullPinyin, QPFlypy, QPNatural, QPMSPinyin
};
enum { QPFuzzyCount = 9, QPFuzzyMask = (1 << QPFuzzyCount) - 1 };

typedef NS_OPTIONS(NSUInteger, QPTypingOptions) {
    QPVertical = 1 << 0,
    QPDirectPhrases = 1 << 1,
    QPSmartASCII = 1 << 2,
    QPAutoSpace = 1 << 3,
    QPCornerQuotes = 1 << 4,
    QPEditPinyin = 1 << 5,
    QPParallelPinyin = 1 << 6,
    QPTraditional = 1 << 7,
    QPWideASCII = 1 << 8,
    QPQuotePick = 1 << 9,
    QPBracketPick = 1 << 10,
    QPAllOptions = (1 << 11) - 1
};

typedef NS_ENUM(NSInteger, QPShortcut) {
    QPToggleSpelling, QPToggleOrientation, QPTogglePhrases, QPShortcutCount
};

// Preferences are shared across input sessions.
@interface InputModes : NSObject
@property(nonatomic, readonly) NSUserDefaults *settings;
@property(nonatomic, copy) dispatch_block_t openSettings;
@property(nonatomic) QPPagingKeys pagingKeys;
@property(nonatomic) QPSpelling spelling;
@property(nonatomic) NSUInteger fuzzySounds;
@property(nonatomic) BOOL quickPick;
@property(nonatomic) QPTypingOptions typingOptions;
@property(nonatomic,copy) NSArray<NSString *> *shortcuts;
- (void)toggleSpelling;
- (NSDictionary *)backupSettings;
- (BOOL)restoreSettings:(NSDictionary *)values apply:(BOOL)apply;
@property(nonatomic) NSInteger candidateCount;
@property(nonatomic) NSInteger candidateFontSize;
@property(nonatomic) BOOL punctuationShortcut;
@property(nonatomic) BOOL pairPunctuation;
@property(nonatomic) BOOL remember;
@property(nonatomic) BOOL restoreFromABC;
@property(nonatomic, readonly) BOOL hasRememberedLanguages;
@property(nonatomic) BOOL tapEnabled;
@property(nonatomic) BOOL useEnglish;
@property(nonatomic) BOOL englishPunctuation;
@property(nonatomic) BOOL showStatus;
@property(nonatomic) BOOL secureInput;
@property(nonatomic) QPAppLanguage appLanguage;
@property(nonatomic) QPAppPunctuation appPunctuation;
@property(nonatomic, readonly) BOOL usesEnglishPunctuation;
@property(nonatomic, readonly) NSString *statusText;
@property(nonatomic, readonly) NSString *application;
- (instancetype)initWithDefaults:(NSUserDefaults *)settings;
- (void)enter:(NSString *)identifier;
- (void)forget;
- (BOOL)shouldRestore:(NSString *)identifier current:(NSString *)source secure:(BOOL)secure;
- (BOOL)shouldRestore:(NSString *)identifier current:(NSString *)source secure:(BOOL)secure sourceChanged:(BOOL)changed;
@end

@interface ShiftTap : NSObject
- (BOOL)flags:(NSEventModifierFlags)flags key:(NSUInteger)code at:(NSTimeInterval)time;
- (void)cancel;
@end

void ObserveInputApps(InputModes *modes);
