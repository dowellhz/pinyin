#pragma once
#import <Foundation/Foundation.h>

static inline BOOL QPIsHanChar(unichar c) {
    return c >= 0x4e00 && c <= 0x9fff;
}

static inline BOOL QPStringIsHan(NSString *text, NSUInteger maxLen) {
    NSUInteger n = text.length;
    if (!n || (maxLen && n > maxLen)) return NO;
    for (NSUInteger i = 0; i < n; ++i) {
        if (!QPIsHanChar([text characterAtIndex:i])) return NO;
    }
    return YES;
}

static inline BOOL QPIsPinyinToneVowel(unichar c) {
    switch (c) {
        case 0x0101: case 0x00E1: case 0x01CE: case 0x00E0: // ā á ǎ à
        case 0x0113: case 0x00E9: case 0x011B: case 0x00E8: // ē é ě è
        case 0x012B: case 0x00ED: case 0x01D0: case 0x00EC: // ī í ǐ ì
        case 0x014D: case 0x00F3: case 0x01D2: case 0x00F2: // ō ó ǒ ò
        case 0x016B: case 0x00FA: case 0x01D4: case 0x00F9: // ū ú ǔ ù
        case 0x01D6: case 0x01D8: case 0x01DA: case 0x01DC: case 0x00FC: // ǖ ǘ ǚ ǜ ü
            return YES;
        default:
            return NO;
    }
}

static inline BOOL QPStringHasPinyinToneNote(NSString *text) {
    NSUInteger n = text.length;
    for (NSUInteger i = 0; i < n; ++i) {
        unichar c = [text characterAtIndex:i];
        if (c >= 0x00E0 && c <= 0x01DC && QPIsPinyinToneVowel(c)) return YES;
    }
    return NO;
}

static inline NSAttributedString *QPStyledCandidateLabel(NSString *text,
                                                         NSDictionary *wordAttrs,
                                                         NSDictionary *noteAttrs) {
    if (!QPStringHasPinyinToneNote(text)) return nil;
    NSMutableAttributedString *attr = [[NSMutableAttributedString alloc] initWithString:text attributes:wordAttrs];
    NSUInteger n = text.length, i = 0;
    while (i < n) {
        unichar c = [text characterAtIndex:i];
        if ((c >= 'a' && c <= 'z') || QPIsPinyinToneVowel(c)) {
            NSUInteger start = i;
            BOOL hasTone = NO;
            while (i < n) {
                unichar cur = [text characterAtIndex:i];
                if ((cur >= 'a' && cur <= 'z') || QPIsPinyinToneVowel(cur)) {
                    if (QPIsPinyinToneVowel(cur)) hasTone = YES;
                    ++i;
                } else {
                    break;
                }
            }
            if (hasTone) {
                [attr setAttributes:noteAttrs range:NSMakeRange(start, i - start)];
            }
        } else {
            ++i;
        }
    }
    return attr;
}
