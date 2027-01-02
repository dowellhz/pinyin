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
