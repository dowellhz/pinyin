#import "QPKeyboardTheme.h"

static UIColor *rgbHex(uint32_t hex, CGFloat alpha) {
    return [UIColor colorWithRed:((hex >> 16) & 0xFF) / 255.0
                           green:((hex >> 8) & 0xFF) / 255.0
                            blue:(hex & 0xFF) / 255.0
                           alpha:alpha];
}

@implementation QPKeyboardTheme

+ (instancetype)themeForDark:(BOOL)dark {
    QPKeyboardTheme *t = [QPKeyboardTheme new];
    t->_dark = dark;
    if (dark) {
        // Exact dark mode design tokens:
        // 背景 #121212, 输入区域 #1E1E1E, 字母键 #2C2C2C, 功能键 #242424, 文字 #E8E8E8, 确认键 #E4E4E4.
        t->_keyboardBackground = rgbHex(0x121212, 1.0);
        t->_candidateCardColor = rgbHex(0x1E1E1E, 1.0);
        t->_candidateCardBorderColor = [UIColor colorWithWhite:1.0 alpha:0.02];
        t->_candidatePrimaryBarColor = rgbHex(0xE8E8E8, 0.92);
        t->_letterKeyColor = rgbHex(0x2C2C2C, 1.0);
        t->_letterKeyHighlightedColor = rgbHex(0x3D3D3D, 1.0);
        t->_systemKeyColor = rgbHex(0x242424, 1.0);
        t->_systemKeyHighlightedColor = rgbHex(0x353535, 1.0);
        t->_keyBorderColor = [UIColor colorWithWhite:1.0 alpha:0.02];
        t->_shiftLatchedKeyColor = rgbHex(0xE4E4E4, 1.0);
        t->_shiftLatchedTextColor = rgbHex(0x121212, 1.0);
        t->_confirmKeyColor = rgbHex(0xE4E4E4, 1.0);
        t->_confirmKeyHighlightedColor = rgbHex(0xCCCCCC, 1.0);
        t->_confirmKeyTextColor = rgbHex(0x121212, 1.0);
        t->_keyTextColor = rgbHex(0xE8E8E8, 1.0);
        t->_secondaryTextColor = rgbHex(0x9A9A9A, 1.0);
        t->_dividerColor = [UIColor colorWithWhite:1.0 alpha:0.13];
        t->_calloutFillColor = rgbHex(0x363636, 1.0);
        t->_calloutBorderColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    } else {
        // Exact RGB values sampled from uploaded light reference:
        // Background #EEEDE9, Candidate Card #FEFEFE, Alpha/Space #FEFEFE, Modifiers #DEDDDB, Confirm #262626.
        t->_keyboardBackground = rgbHex(0xEEEDE9, 1.0);
        t->_candidateCardColor = rgbHex(0xFEFEFE, 1.0);
        t->_candidateCardBorderColor = [UIColor colorWithWhite:0.0 alpha:0.03];
        t->_candidatePrimaryBarColor = rgbHex(0x222222, 0.88);
        t->_letterKeyColor = rgbHex(0xFEFEFE, 1.0);
        t->_letterKeyHighlightedColor = rgbHex(0xE5E4E0, 1.0);
        t->_systemKeyColor = rgbHex(0xDEDDDB, 1.0);
        t->_systemKeyHighlightedColor = rgbHex(0xCECDCA, 1.0);
        t->_keyBorderColor = [UIColor colorWithWhite:0.0 alpha:0.025];
        t->_shiftLatchedKeyColor = rgbHex(0x262626, 1.0);
        t->_shiftLatchedTextColor = rgbHex(0xFFFFFF, 1.0);
        t->_confirmKeyColor = rgbHex(0x262626, 1.0);
        t->_confirmKeyHighlightedColor = rgbHex(0x3D3D3D, 1.0);
        t->_confirmKeyTextColor = rgbHex(0xFFFFFF, 1.0);
        t->_keyTextColor = rgbHex(0x181818, 1.0);
        t->_secondaryTextColor = rgbHex(0x6E6D6A, 1.0);
        t->_dividerColor = [UIColor colorWithWhite:0.0 alpha:0.12];
        t->_calloutFillColor = rgbHex(0xFFFFFF, 1.0);
        t->_calloutBorderColor = [UIColor colorWithWhite:0.0 alpha:0.12];
    }
    return t;
}

@end
