#import <XCTest/XCTest.h>

@interface QingPinUITests : XCTestCase
@end

@implementation QingPinUITests {
    XCUIApplication *_app;
    XCUIApplication *_springboard;
    XCUIApplication *_cursorUI;
}

- (void)setUp {
    [super setUp];
    self.continueAfterFailure = NO;
    _app = [[XCUIApplication alloc] init];
    _springboard = [[XCUIApplication alloc] initWithBundleIdentifier:@"com.apple.springboard"];
    _cursorUI = [[XCUIApplication alloc] initWithBundleIdentifier:@"com.apple.TextInputUI.xpc.CursorUIViewService"];
    [_app launch];
}

- (void)saveScreenshotNamed:(NSString *)name {
    XCUIScreenshot *shot = [XCUIScreen.mainScreen screenshot];
    NSString *path = [NSString stringWithFormat:@"/tmp/qp-sim-%@.png", name];
    [shot.PNGRepresentation writeToFile:path atomically:YES];
}

- (XCUIElement *)findKeyboardElement:(NSString *)ident {
    XCUIElement *el = [_app descendantsMatchingType:XCUIElementTypeAny][ident];
    if (el.exists) return el;
    el = [_cursorUI descendantsMatchingType:XCUIElementTypeAny][ident];
    if (el.exists) return el;
    return [_springboard descendantsMatchingType:XCUIElementTypeAny][ident];
}

- (void)tapKey:(NSString *)ident {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:3.5];
    XCUIElement *el = nil;
    while (deadline.timeIntervalSinceNow > 0) {
        el = [self findKeyboardElement:ident];
        if (el.exists) break;
        [NSThread sleepForTimeInterval:0.08];
    }
    XCTAssertTrue(el != nil && el.exists, @"Missing keyboard element %@", ident);
    [el tap];
}

- (void)typeKeys:(NSString *)letters {
    for (NSUInteger i = 0; i < letters.length; ++i) {
        NSString *ch = [letters substringWithRange:NSMakeRange(i, 1)];
        if ([ch isEqualToString:@" "]) {
            [self tapKey:@"key_space"];
        } else if ([ch isEqualToString:@"'"]) {
            [self tapKey:@"key_apostrophe"];
        } else {
            [self tapKey:[NSString stringWithFormat:@"key_%@", ch]];
        }
    }
}

- (void)clearField:(XCUIElement *)field {
    XCUIElement *clearBtn = field.buttons[@"Clear text"];
    if (!clearBtn.exists) clearBtn = field.buttons[@"清除文本"];
    if (clearBtn.exists) {
        [clearBtn tap];
        return;
    }
    NSString *val = [field.value isKindOfClass:NSString.class] ? field.value : @"";
    for (NSUInteger i = 0; i < val.length + 2; ++i) {
        [self tapKey:@"key_backspace"];
    }
}

- (void)testEndToEndLiveKeyboardScenarios {
    XCUIElement *field = _app.textFields[@"TrialInputField"];
    XCTAssertTrue([field waitForExistenceWithTimeout:5.0], @"TrialInputField not found");
    [field tap];
    [NSThread sleepForTimeInterval:1.0];

    // If system started on English US keyboard, tap Next Keyboard globe until QingPin appears.
    for (int attempt = 0; attempt < 4; ++attempt) {
        if ([self findKeyboardElement:@"key_lang"].exists) break;
        XCUIElement *nextKbd = [_springboard buttons][@"Next keyboard"];
        if (!nextKbd.exists) nextKbd = [_app buttons][@"Next keyboard"];
        if (!nextKbd.exists) nextKbd = [_springboard buttons][@"下一键盘"];
        if (!nextKbd.exists) nextKbd = [_app buttons][@"下一键盘"];
        if (nextKbd.exists) [nextKbd tap];
        [NSThread sleepForTimeInterval:0.8];
    }
    XCTAssertTrue([self findKeyboardElement:@"key_lang"].exists, @"QingPinKeyboard extension did not load");
    [self saveScreenshotNamed:@"01-live-idle"];

    // 1. Full Pinyin sentence + Space commit (verifies setMarkedText replacement without duplicating preedit!)
    [self typeKeys:@"nihaoshijie"];
    [self saveScreenshotNamed:@"02-live-composing"];
    [self tapKey:@"key_space"];
    [NSThread sleepForTimeInterval:0.15];
    XCTAssertEqualObjects(field.value, @"你好世界", @"Scenario 1 failed: full sentence commit");

    // 2. Partial segmented candidate selection: type nihaoshijie -> pick cand_1 ('你好') -> Space ('世界')
    [self clearField:field];
    [self typeKeys:@"nihaoshijie"];
    [self tapKey:@"cand_1"];
    [NSThread sleepForTimeInterval:0.15];
    XCTAssertEqualObjects(field.value, @"你好shi jie", @"Selecting a prefix must preserve it alongside the remaining pinyin");
    [self tapKey:@"key_space"];
    [NSThread sleepForTimeInterval:0.15];
    XCTAssertEqualObjects(field.value, @"你好世界", @"Scenario 2 failed: partial prefix pick + remainder commit");

    // 3. Pure initials sentence (8M variant search: qbwjcyx -> 请帮我检查一下)
    [self clearField:field];
    [self typeKeys:@"qbwjcyx"];
    [NSThread sleepForTimeInterval:0.12];
    [self tapKey:@"key_space"];
    [NSThread sleepForTimeInterval:0.15];
    XCTAssertEqualObjects(field.value, @"请帮我检查一下", @"Scenario 3 failed: 8M initials beam search");

    // 4. Keyboard typo correction (woxiangchifna -> 我想吃饭)
    [self clearField:field];
    [self typeKeys:@"woxiangchifna"];
    [NSThread sleepForTimeInterval:0.12];
    [self tapKey:@"key_space"];
    [NSThread sleepForTimeInterval:0.15];
    XCTAssertEqualObjects(field.value, @"我想吃饭", @"Scenario 4 failed: keyboard typo repair");

    // 5. Contextual 8M disambiguation across consecutive commits ('病毒发生了' + 'bianyi' -> '病毒发生了变异')
    [self clearField:field];
    [self typeKeys:@"bingdufashengle "];
    [NSThread sleepForTimeInterval:0.12];
    [self typeKeys:@"bianyi "];
    [NSThread sleepForTimeInterval:0.15];
    XCTAssertEqualObjects(field.value, @"病毒发生了变异", @"Scenario 5a failed: context '病毒发生了' + bianyi");

    [self clearField:field];
    [self typeKeys:@"zheduandaima "];
    [NSThread sleepForTimeInterval:0.12];
    [self typeKeys:@"bianyi "];
    [NSThread sleepForTimeInterval:0.15];
    XCTAssertEqualObjects(field.value, @"这段代码编译", @"Scenario 5b failed: context '这段代码' + bianyi");

    // 6. Dynamic '分词' (apostrophe) key while composing: xi'an -> 西安
    [self clearField:field];
    [self typeKeys:@"xi'an "];
    [NSThread sleepForTimeInterval:0.15];
    XCTAssertEqualObjects(field.value, @"西安", @"Scenario 6 failed: apostrophe syllable delimiter");

    // 7. Blue '确认' Return key while composing commits raw letters
    [self clearField:field];
    [self typeKeys:@"qingpin"];
    [self tapKey:@"key_return"];
    [NSThread sleepForTimeInterval:0.15];
    XCTAssertEqualObjects(field.value, @"qingpin", @"Scenario 7 failed: Return raw preedit commit");

    // 8. Expanded candidates sheet: expand -> select candidate -> auto-collapse
    [self clearField:field];
    [self typeKeys:@"shijie"];
    [self tapKey:@"cand_expand"];
    [NSThread sleepForTimeInterval:0.15];
    [self saveScreenshotNamed:@"03-live-expanded"];
    [self tapKey:@"exp_cand_0"];
    [NSThread sleepForTimeInterval:0.15];
    XCTAssertEqualObjects(field.value, @"世界", @"Scenario 8 failed: expanded candidate grid selection");

    // 9. Quick punctuation in idle bar + 123 & #+= symbol pages
    [self tapKey:@"quick_0"]; // ，
    [self tapKey:@"key_page_123"];
    [NSThread sleepForTimeInterval:0.10];
    [self saveScreenshotNamed:@"04-live-123"];
    [self tapKey:@"key_2"];
    [self tapKey:@"key_0"];
    [self tapKey:@"key_page_#+="];
    [NSThread sleepForTimeInterval:0.10];
    [self tapKey:@"key_+"];
    [self tapKey:@"key_page_拼音"];
    [NSThread sleepForTimeInterval:0.15];
    XCTAssertEqualObjects(field.value, @"世界，20+", @"Scenario 9 failed: quick punctuation + 123 + #+= pages");

    // 10. Language switch (中/英) + Shift uppercase + Backspace
    [self clearField:field];
    [self tapKey:@"key_lang"];
    [NSThread sleepForTimeInterval:0.10];
    [self saveScreenshotNamed:@"05-live-english"];
    [self tapKey:@"key_shift"];
    [self tapKey:@"key_H"];
    [self tapKey:@"key_i"];
    [self tapKey:@"key_x"];
    [self tapKey:@"key_backspace"];
    [NSThread sleepForTimeInterval:0.15];
    XCTAssertEqualObjects(field.value, @"Hi", @"Scenario 10 failed: English Shift + Backspace");

    // Switch back to Chinese
    [self tapKey:@"key_lang"];
    [NSThread sleepForTimeInterval:0.10];
}

@end
