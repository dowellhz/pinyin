#import "QPKeyboardTheme.h"

@implementation QPKeyboardTheme

+ (instancetype)themeForDark:(BOOL)dark {
    QPKeyboardTheme *t = [QPKeyboardTheme new];
    t->_dark = dark;
    if (dark) {
        // Matches iOS native Dark keyboard palette (#2B2B2D platter, #6B6B6D alpha keys, #464649 modifier keys).
        t->_keyboardBackground = [UIColor colorWithRed:0.165 green:0.169 blue:0.180 alpha:0.96];
        t->_letterKeyColor = [UIColor colorWithRed:0.420 green:0.424 blue:0.435 alpha:1.0];
        t->_letterKeyHighlightedColor = [UIColor colorWithRed:0.560 green:0.565 blue:0.580 alpha:1.0];
        t->_systemKeyColor = [UIColor colorWithRed:0.275 green:0.278 blue:0.294 alpha:1.0];
        t->_systemKeyHighlightedColor = [UIColor colorWithRed:0.420 green:0.424 blue:0.435 alpha:1.0];
        t->_shiftLatchedKeyColor = [UIColor colorWithWhite:0.93 alpha:1.0];
        t->_shiftLatchedSymbolColor = [UIColor colorWithWhite:0.10 alpha:1.0];
        t->_primaryActionKeyColor = [UIColor colorWithRed:0.039 green:0.518 blue:1.000 alpha:1.0];
        t->_primaryActionHighlightedColor = [UIColor colorWithRed:0.020 green:0.420 blue:0.860 alpha:1.0];
        t->_keyTextColor = UIColor.whiteColor;
        t->_secondaryTextColor = [UIColor colorWithWhite:0.70 alpha:1.0];
        t->_accentTextColor = UIColor.whiteColor;
        t->_keyShadowColor = [UIColor colorWithWhite:0.0 alpha:0.46];
        t->_dividerColor = [UIColor colorWithWhite:1.0 alpha:0.13];
        t->_calloutFillColor = [UIColor colorWithRed:0.470 green:0.475 blue:0.490 alpha:1.0];
        t->_calloutBorderColor = [UIColor colorWithWhite:0.0 alpha:0.35];
        t->_candidatePillColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    } else {
        // Matches iOS native Light keyboard palette (#D1D4D9 platter, #FFFFFF alpha keys, #ADB2BC modifier keys).
        t->_keyboardBackground = [UIColor colorWithRed:0.820 green:0.831 blue:0.855 alpha:0.94];
        t->_letterKeyColor = UIColor.whiteColor;
        t->_letterKeyHighlightedColor = [UIColor colorWithRed:0.898 green:0.906 blue:0.922 alpha:1.0];
        t->_systemKeyColor = [UIColor colorWithRed:0.678 green:0.702 blue:0.741 alpha:1.0];
        t->_systemKeyHighlightedColor = UIColor.whiteColor;
        t->_shiftLatchedKeyColor = UIColor.whiteColor;
        t->_shiftLatchedSymbolColor = [UIColor colorWithWhite:0.06 alpha:1.0];
        t->_primaryActionKeyColor = [UIColor colorWithRed:0.000 green:0.478 blue:1.000 alpha:1.0];
        t->_primaryActionHighlightedColor = [UIColor colorWithRed:0.000 green:0.390 blue:0.850 alpha:1.0];
        t->_keyTextColor = [UIColor colorWithWhite:0.04 alpha:1.0];
        t->_secondaryTextColor = [UIColor colorWithWhite:0.38 alpha:1.0];
        t->_accentTextColor = [UIColor colorWithWhite:0.04 alpha:1.0];
        t->_keyShadowColor = [UIColor colorWithRed:0.32 green:0.34 blue:0.38 alpha:0.48];
        t->_dividerColor = [UIColor colorWithWhite:0.0 alpha:0.12];
        t->_calloutFillColor = UIColor.whiteColor;
        t->_calloutBorderColor = [UIColor colorWithWhite:0.0 alpha:0.16];
        t->_candidatePillColor = [UIColor colorWithWhite:1.0 alpha:0.72];
    }
    return t;
}

@end
