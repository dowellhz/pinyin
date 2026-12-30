#import "Settings.h"
#import "UserEntries.h"
#import <Carbon/Carbon.h>

static void writeFile(NSString *text, NSURL *url) {
    assert([text writeToURL:url atomically:YES encoding:NSUTF8StringEncoding error:nil]);
}
static void checkFiles(Engine *engine, NSURL *folder) {
    NSURL *file = [folder URLByAppendingPathComponent:@"vocabulary.tsv"];
    NSURL *input = [folder URLByAppendingPathComponent:@"import.tsv"];
    QPUserEntries *words = [[QPUserEntries alloc] initWithFile:file phrases:NO engine:engine];
    assert([words reload:nil] && !words.rows.count);
    for (NSString *code in @[@"ljy", @"linjiayi", @"lin jia yi"]) {
        NSString *line = [words editingRow:-1 code:code text:@"邻家椅" position:0 error:nil];
        assert([line hasPrefix:@"邻家椅\tlin jia yi\t"]);
    }
    for (NSString *code in @[@"", @"shurufa", @"SRF", @"shu  ru fa", @"shū rù fǎ"]) {
        NSString *line = [words editingRow:-1 code:code text:@"输入法" position:0 error:nil];
        assert([line hasPrefix:@"输入法\tshu ru fa\t"]);
    }
    assert([[QPUserEntries suggestedPinyinForWord:@"绿茶"] isEqual:@"lv cha"]);
    assert([[words editingRow:-1 code:@"lǜchá" text:@"绿茶" position:0 error:nil] hasPrefix:@"绿茶\tlv cha\t"]);
    assert([[words editingRow:-1 code:@"xian" text:@"西安" position:0 error:nil] hasPrefix:@"西安\txi an\t"]);
    assert([[words editingRow:-1 code:@"yin hang" text:@"银行" position:0 error:nil] hasPrefix:@"银行\tyin hang\t"]);
    assert([[words editingRow:-1 code:@"yinhang" text:@"银行" position:0 error:nil] hasPrefix:@"银行\tyin hang\t"]);
    NSError *bad = nil;
    assert(![words editingRow:-1 code:@"sr" text:@"输入法" position:0 error:&bad]);
    assert([bad.localizedDescription containsString:@"srf"]);
    assert(![words editingRow:-1 code:@"shu1" text:@"书" position:0 error:&bad]);
    assert(![words editingRow:-1 code:@"abc" text:@"A" position:0 error:&bad]);
    assert(![words editingRow:-1 code:@"zzzz" text:@"字" position:0 error:&bad]);
    NSString *v = [words editingRow:-1 code:@"zz" text:@"字在" position:0 error:nil];
    assert(v.length && [words save:v error:nil]);
    assert([engine loadVocabulary:file error:nil]);
    assert([[engine lookup:@"zizai"].firstObject.text isEqual:@"字在"]);
    assert([[engine lookup:@"zz"].firstObject.text isEqual:@"字在"]);
    assert(![words editingRow:-1 code:@"zi zai" text:@"字在" position:0 error:nil]);
    assert(![words editingRow:-1 code:@"zizai" text:@"字在" position:0 error:nil]);
    NSString *invalid = [words editingRow:0 code:@"zi" text:@"字在" position:0 error:nil];
    assert(![words save:invalid error:nil]);
    assert(![words editingRow:-1 code:@"a" text:@"#bad" position:0 error:nil]);
    writeFile(@"字在\tzi zai\n自在\tzi zai\n自在\tzi zai",input);
    NSUInteger added = 0, skipped = 0;
    NSString *content = [words mergingFile:input added:&added skipped:&skipped error:nil];
    assert(content && added == 1 && skipped == 2 && words.rows.count == 1);
    assert([words save:content error:nil]);
    assert([words save:[words editingRow:1 code:@"zi zai" text:@"自在" position:1 error:nil] error:nil]);
    assert([engine loadVocabulary:file error:nil]);
    assert([[engine lookup:@"zizai"].firstObject.text isEqual:@"自在"]);
    assert([words save:[words removingRow:0] error:nil] && words.rows.count == 1);
    writeFile(@"字在\tzi zai\n错误格式",input);
    NSError *error = nil;
    assert(![words mergingFile:input added:&added skipped:&skipped error:&error]);
    assert([error.localizedDescription containsString:@"第 2 行"]);
    writeFile(@"外部\twai bu",file);
    assert(![words save:v error:nil]);
    assert([words reload:nil] && [words.rows.firstObject[1] isEqual:@"外部"]);
    assert([words exportTo:input error:nil] && ![words exportTo:file error:nil]);
    assert([words save:[words removingRow:0] error:nil]);
    assert([engine loadVocabulary:file error:nil] && !engine.vocabularyCount);

    NSURL *txt = [folder URLByAppendingPathComponent:@"phrases.txt"];
    writeFile(@"# preserve\nhf first\\n\nok OK\nhf last\n",txt);
    QPUserEntries *phrases = [[QPUserEntries alloc] initWithFile:txt phrases:YES engine:nil];
    assert([phrases reload:nil]);
    NSString *message = @"您好，\n有空请回复。";
    NSString *next = [phrases editingRow:-1 code:@"hf" text:message position:2 error:nil];
    assert([next hasPrefix:@"# preserve"] && [phrases save:next error:nil]);
    QuickText *quick = [[QuickText alloc] initWithFile:txt];
    NSArray *expected = @[@"first\\n",message,@"last"];
    assert([[quick valuesFor:@"hf" learning:nil] isEqual:expected]);
    assert(![phrases editingRow:-1 code:@"hf" text:@"foo" position:5 error:nil]);
    assert(![phrases save:[phrases editingRow:-1 code:@"rq" text:@"bad" position:1 error:nil] error:nil]);
    assert([phrases save:[phrases editingRow:2 code:@"hf" text:message position:1 error:nil] error:nil]);
    [quick invalidatePhrases];
    assert([[quick valuesFor:@"hf" learning:nil].firstObject isEqual:message]);
    Session *s = [[Session alloc] initWithEngine:engine];
    s.quickText = quick;
    for (NSString *key in @[@";",@"h",@"f",@"1"]) assert([s key:0 characters:key flags:0]);
    assert([s.commit isEqual:message]);
    assert([phrases exportTo:input error:nil]);
    QPUserEntries *again = [[QPUserEntries alloc] initWithFile:input phrases:YES engine:nil];
    assert([again reload:nil] && [again.rows isEqual:phrases.rows]);
    writeFile(@"hf last\nhf 新内容\n",input);
    NSString *merged = [phrases mergingFile:input added:&added skipped:&skipped error:nil];
    assert(added == 1 && skipped == 1 && [phrases save:merged error:nil]);
    assert([[phrases.rows.lastObject objectAtIndex:1] isEqual:@"新内容"]);
    writeFile(@"#qp-json invalid",input);
    assert(![phrases mergingFile:input added:&added skipped:&skipped error:&error]);
    assert([phrases save:[phrases removingRow:phrases.rows.count-1] error:nil]);
}

static void checkGroups(Engine *engine, NSURL *folder) {
    NSURL *file = [folder URLByAppendingPathComponent:@"groups.tsv"];
    NSURL *source = [folder URLByAppendingPathComponent:@"add.csv"];
    writeFile(@"银行\tyin hang\n",file);
    writeFile(@"绿茶,lv cha\n银行,yin hang\n",source);
    QPUserEntries *words = [[QPUserEntries alloc] initWithFile:file phrases:NO engine:engine];
    assert([words reload:nil]);
    QPImportPreview *preview = [[words snapshotForPreview] previewFile:source error:nil];
    assert(preview.added == 1 && preview.duplicates == 1);
    assert(![words groupingPreview:preview name:@"a\nb"]);
    NSString *contents = [words groupingPreview:preview name:@"饮品"];
    assert(contents && [words save:contents error:nil] && [words reload:nil]);
    assert(words.groups.count == 1 && [words enabledGroup:@"饮品"] && ![words groupForRow:0]);
    assert(![words groupingPreview:preview name:@"饮品"]);
    assert([engine loadVocabulary:file error:nil] && engine.vocabularyCount == 2);
    NSString *extra = [words editingRow:-1 code:@"hong cha" text:@"红茶" position:0 error:nil];
    assert([words save:[words addingLastRow:extra toGroup:@"饮品"] error:nil]);
    assert([[words groupForRow:2] isEqual:@"饮品"]);
    assert([words save:[words editingRow:2 code:@"hong cha" text:@"红茶" position:1 error:nil] error:nil]);
    assert([words save:[words changingGroup:@"饮品" remove:NO] error:nil] && ![words enabledGroup:@"饮品"]);
    assert([engine loadVocabularyText:words.snapshot error:nil] && engine.vocabularyCount == 1);
    assert(![engine lookup:@"hongcha"].firstObject.customWord && [engine lookup:@"yinhang"].firstObject.customWord);
    assert(![engine loadVocabularyText:@"#qp-group+ 未完成\n" error:nil] && engine.vocabularyCount == 1);
    assert([words save:[words changingGroup:@"饮品" remove:NO] error:nil] && [words enabledGroup:@"饮品"]);
    assert([engine loadVocabulary:file error:nil] && engine.vocabularyCount == 3);
    assert([words save:[words changingGroup:@"饮品" remove:YES] error:nil] && !words.groups.count);
    assert(words.rows.count == 1 && [words.rows[0][1] isEqual:@"银行"]);
    assert([engine loadVocabularyText:@"" error:nil]);
    puts("PASS grouped imports, add, pin, disable, reload and scoped deletion");
}

static void checkDisplay(Engine *engine) {
    NSString *suite = NSUUID.UUID.UUIDString;
    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:suite];
    InputModes *modes = [[InputModes alloc] initWithDefaults:defaults];
    assert(modes.candidateCount == 8 && modes.candidateFontSize == 16);
    assert(modes.punctuationShortcut && !modes.pairPunctuation);
    Session *s = [[Session alloc] initWithEngine:engine];
    s.pagingKeys = QPPageDefault;
    CandidateStrip *strip = [[CandidateStrip alloc] initWithFrame:NSZeroRect];
    for (NSNumber *n in @[@5,@7,@8]) {
        NSInteger count = n.integerValue;
        modes.candidateCount = count;
        modes.candidateFontSize = 24;
        InputModes *again = [[InputModes alloc] initWithDefaults:defaults];
        assert(again.candidateCount == count && again.candidateFontSize == 24);
        s.candidateCount = count;
        [s restoreRaw:@"shi"];
        NSString *expected = s.items[count+1].text;
        assert([s key:kVK_DownArrow characters:@"" flags:0]);
        assert(s.selection == count && s.expanded);
        NSRect screen = NSMakeRect(0,0,800,500);
        s.candidateFontSize = 13;
        NSRect small = [strip prepare:s inFrame:screen near:NSZeroRect];
        s.candidateFontSize = 24;
        NSRect big = [strip prepare:s inFrame:screen near:NSZeroRect];
        assert(NSHeight(big) > NSHeight(small) && NSContainsRect(screen,big));
        CGFloat widths[GridSize] = {0};
        CandidateLayout layout = layoutCandidates(screen,NSZeroRect,widths,0,2*count+1,0,YES,count,24);
        assert(layout.count == count*2+1);
        for (NSInteger i=0;i<layout.count;++i) {
            NSRect r = layout.choices[i];
            assert(choiceAtPoint(layout,NSMakePoint(NSMidX(r),NSMidY(r))) == i);
        }
        assert([s key:0 characters:@"2" flags:0] && [s.commit isEqual:expected]);
        [s restoreRaw:@"shi"];
        assert([s turnPage:1] && s.pageStart == count);
        assert([s turnPage:-1] && s.pageStart == 0);
        [s clear];
    }
    [defaults removePersistentDomainForName:suite];
}

static NSButton *findButton(NSView *parent, NSString *title) {
    for (NSView *v in parent.subviews)
        if ([v isKindOfClass:NSButton.class] && [[(NSButton *)v title] isEqual:title]) return (NSButton *)v;
    NSLog(@"Missing button %@",title);
    abort();
}

static void checkGeneral(QPSettings *settings, QingInputController *ctl, SmartRanker *smart, Engine *engine,
                         InputModes *modes, LearnedWords *learned, QuickText *quick, NSString *suite, NSTextView *client) {
    NSArray *titles = @[@"轻点 Shift 切换中英文",@"在菜单栏显示输入状态",@"按应用记住中英文",@"智能选词",
        @"拼音纠错",@"中文模式下推荐英文单词",@"下一词联想（Tab 接受）",@"本机学习",@"剪贴板历史（内存中最近 12 条）"];
    NSArray *keys = @[@"DisableShiftTap",@"HideInputStatus",@"RememberApps",@"DisableSmartRanking",
        @"DisableCorrections",@"DisableEnglish",@"PredictNext",@"PauseLearning",@"ClipboardHistory"];
    [modes setValue:@YES forKey:@"selected"];
    for (NSUInteger i=0; i<titles.count; ++i) {
        BOOL defaultOn = i != 2 && i != 6 && i != 8;
        for (NSInteger n=0; n<2; ++n) {
            NSButton *b = findButton([settings valueForKey:@"page"],titles[i]);
            BOOL on = n ? defaultOn : !defaultOn;
            assert(b.enabled && (b.state == NSControlStateValueOn) != on);
            [b performClick:nil];
            assert((findButton([settings valueForKey:@"page"],titles[i]).state == NSControlStateValueOn) == on);
            NSUserDefaults *saved = [[NSUserDefaults alloc] initWithSuiteName:suite];
            assert([saved objectForKey:keys[i]] && [saved boolForKey:keys[i]] == (defaultOn ? !on : on));
            InputModes *reloaded = [[InputModes alloc] initWithDefaults:saved];
            switch (i) {
                case 0:
                    assert(reloaded.tapEnabled == on);
                    modes.useEnglish = NO;
                    for (int down=1; down>=0; --down) {
                        NSEvent *event = [NSEvent keyEventWithType:NSEventTypeFlagsChanged location:NSZeroPoint
                            modifierFlags:down ? NSEventModifierFlagShift : 0 timestamp:1.1-down*0.1 windowNumber:0
                            context:nil characters:@"" charactersIgnoringModifiers:@"" isARepeat:NO keyCode:kVK_Shift];
                        [ctl handleEvent:event client:client];
                    }
                    assert(modes.useEnglish == on);
                    modes.useEnglish = NO;
                    break;
                case 1: {
                    NSStatusItem *indicator = [modes valueForKey:@"indicator"];
                    assert(reloaded.showStatus == on && (indicator != nil) == on);
                    if (on) {
                        assert([indicator.button.title isEqual:@"中。"]);
                        NSMenuItem *item = [indicator.menu itemWithTitle:@"字在设置…"];
                        assert(item.target == modes && modes.openSettings);
                        if (getenv("QP_SETTINGS_PREVIEW")) {
                            assert([NSApp sendAction:item.action to:item.target from:item]);
                            BOOL found = NO;
                            for (NSWindow *win in NSApp.windows) {
                                if (win == settings.window || !win.visible || ![win.title isEqual:@"字在输入法设置"]) continue;
                                found = YES;
                                [win close];
                            }
                            assert(found);
                        }
                    }
                    break;
                }
                case 2: {
                    assert(reloaded.remember == on);
                    NSButton *restore = findButton([settings valueForKey:@"page"],@"从 ABC 自动切回字在");
                    assert(restore.enabled == on && restore.state == NSControlStateValueOff);
                    if (on) {
                        [restore performClick:nil];
                        assert(modes.restoreFromABC && [[InputModes alloc] initWithDefaults:saved].restoreFromABC);
                        [restore performClick:nil];
                        assert(!modes.restoreFromABC && ![[InputModes alloc] initWithDefaults:saved].restoreFromABC);
                    }
                    [modes enter:@"com.apple.Terminal"];
                    assert(modes.useEnglish == on);
                    [modes enter:@"example.editor"];
                    assert(!modes.useEnglish);
                    break;
                }
                case 3:
                    assert(smart.enabled == on);
                    [smart warmUp];
                    for (int k=0; on && !smart.ready && k<500; ++k) [NSThread sleepForTimeInterval:0.01];
                    assert(smart.ready == on);
                    break;
                case 4: assert([[[engine lookup:@"sijie"] valueForKey:@"text"] containsObject:@"世界"] == on); break;
                case 5: assert([[[engine lookup:@"github"] valueForKey:@"text"] containsObject:@"GitHub"] == on); break;
                case 6: assert(ctl.session.predictionsEnabled == on); break;
                case 7:
                    [learned record:@{@"shuru":@"输入"}];
                    assert(([learned managedWordsMatching:@"输入"].count != 0) == on);
                    break;
                case 8: {
                    assert(quick.historyEnabled == on);
                    if (on) {
                        NSPasteboard *board = [NSPasteboard pasteboardWithUniqueName];
                        [board setString:@"测试短语" forType:NSPasteboardTypeString];
                        [quick capture:board secure:NO];
                        if (!quick.history.count) {
                            [board clearContents];
                            [board setString:@"测试短语" forType:NSPasteboardTypeString];
                            [quick capture:board secure:NO];
                        }
                        assert([quick.history.firstObject isEqual:@"测试短语"]);
                        [board releaseGlobally];
                    } else assert(!quick.history.count);
                    break;
                }
            }
        }
        printf("PASS on/off + persistence: %s\n",[titles[i] UTF8String]);
    }
    modes.showStatus = NO;
    [modes setValue:@NO forKey:@"selected"];
    modes.showStatus = YES;
}

static void preview(NSWindow *window, NSString *file) {
    [window display];
    NSView *view = window.contentView;
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:.08]];
    NSBitmapImageRep *layer = [view bitmapImageRepForCachingDisplayInRect:view.bounds];
    [view cacheDisplayInRect:view.bounds toBitmapImageRep:layer];
    NSBitmapImageRep *image = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
        pixelsWide:NSWidth(view.bounds) pixelsHigh:NSHeight(view.bounds) bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO
        colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:image];
    [window.backgroundColor setFill];
    NSRectFill(view.bounds);
    [layer drawInRect:view.bounds fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:NO hints:nil];
    [NSGraphicsContext restoreGraphicsState];
    assert([[image representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:file atomically:YES]);
}

static void checkWordEditor(QPSettings *settings, Engine *engine) {
    [findButton([settings valueForKey:@"page"],@"新增") performClick:nil];
    NSWindow *sheet = [settings valueForKey:@"sheet"];
    NSTextField *word = [settings valueForKey:@"word"], *code = [settings valueForKey:@"code"];
    assert(sheet.initialFirstResponder == word);
    word.stringValue = @"输入法";
    [NSNotificationCenter.defaultCenter postNotificationName:NSControlTextDidChangeNotification object:word];
    assert([code.stringValue isEqual:@"shu ru fa"]);
    [sheet makeFirstResponder:code];
    if (getenv("QP_SETTINGS_PREVIEW")) preview(sheet, @"build/settings-word.png");
    code.stringValue = @"sr";
    [NSNotificationCenter.defaultCenter postNotificationName:NSControlTextDidChangeNotification object:code];
    NSButton *save = findButton(sheet.contentView,@"保存");
    [save sendAction:save.action to:save.target];
    assert([[settings valueForKey:@"error"] stringValue].length && [settings valueForKey:@"sheet"]);
    code.stringValue = @"srf";
    [NSNotificationCenter.defaultCenter postNotificationName:NSControlTextDidChangeNotification object:code];
    [NSNotificationCenter.defaultCenter postNotificationName:NSControlTextDidChangeNotification object:word];
    assert([code.stringValue isEqual:@"srf"]);
    [save sendAction:save.action to:save.target];
    assert(![settings valueForKey:@"sheet"]);
    NSSearchField *search = [settings valueForKey:@"search"];
    for (NSString *key in @[@"srf",@"shurufa"]) {
        search.stringValue = key;
        [NSNotificationCenter.defaultCenter postNotificationName:NSControlTextDidChangeNotification object:search];
        assert([(NSTableView *)[settings valueForKey:@"table"] numberOfRows] == 1);
        Candidate *first = [engine lookup:key].firstObject;
        assert(first.customWord && [first.text isEqual:@"输入法"]);
    }
}

static void openPage(QPSettings *settings, NSInteger index) {
    NSArray *nav = [settings valueForKey:@"navigation"];
    NSButton *button = nav[index];
    assert(nav.count == 7 && button.tag == index);
    assert([button sendAction:button.action to:button.target]);
    assert(button.state == NSControlStateValueOn);
    for (NSButton *item in nav) {
        assert(item.focusRingType == NSFocusRingTypeNone);
        assert(item.state == (item == button ? NSControlStateValueOn : NSControlStateValueOff));
    }
}

static void choose(NSPopUpButton *button, NSInteger index) {
    assert(button && button.enabled && index < button.numberOfItems);
    [button selectItemAtIndex:index];
    assert([button sendAction:button.action to:button.target]);
}

static NSPopUpButton *menuFor(QPSettings *settings, NSString *firstTitle) {
    for (NSView *v in [[settings valueForKey:@"page"] subviews]) {
        if ([v isKindOfClass:NSPopUpButton.class] && [[(NSPopUpButton *)v itemTitleAtIndex:0] isEqual:firstTitle])
            return (NSPopUpButton *)v;
    }
    abort();
}

static void checkPreviewAndPaging(QPSettings *settings, InputModes *modes, Engine *engine) {
    NSView *page = [settings valueForKey:@"page"];
    NSPopUpButton *cols = [settings valueForKey:@"columns"];
    NSSlider *slider = [settings valueForKey:@"fontSlider"];
    CandidateStrip *strip = [settings valueForKey:@"preview"];
    for (NSInteger i=0; i<3; ++i) {
        NSInteger width = [@[@5,@7,@8][i] integerValue];
        choose(cols,i);
        for (NSInteger size=13; size<=24; ++size) {
            slider.integerValue = size;
            assert([slider sendAction:slider.action to:slider.target]);
            InputModes *again = [[InputModes alloc] initWithDefaults:modes.settings];
            assert(again.candidateCount == width && again.candidateFontSize == size);
            assert((NSInteger)[(NSArray *)[strip valueForKey:@"labels"] count] == width);
            NSFont *font = [strip valueForKey:@"wordStyle"][NSFontAttributeName];
            assert(font.pointSize == size && NSContainsRect(page.bounds,strip.frame));
        }
    }
    choose(cols,0);
    [findButton(page,@"还原") performClick:nil];
    assert(modes.candidateCount == 8 && modes.candidateFontSize == 16);
    assert(cols.indexOfSelectedItem == 2 && slider.integerValue == 16);
    NSArray *titles = @[@"逗号和句号",@"中括号 [ 和 ]",@"上下方向键直接切行",@"Shift + Tab 和 Tab"];
    Session *s = [[Session alloc] initWithEngine:engine];
    for (NSUInteger i=0; i<titles.count; ++i) {
        NSButton *b = findButton(page,titles[i]);
        for (int step=0; step<2; ++step) {
            NSUInteger before = modes.pagingKeys;
            [b performClick:nil];
            InputModes *again = [[InputModes alloc] initWithDefaults:modes.settings];
            assert(again.pagingKeys == (before ^ (1u<<i)) && modes.pagingKeys == again.pagingKeys);
            BOOL enabled = (again.pagingKeys & (1u<<i)) != 0;
            assert((b.state == NSControlStateValueOn) == enabled);
            s.pagingKeys = again.pagingKeys;
            [s restoreRaw:@"shi"];
            if (i < 2) {
                assert([s key:0 characters:i ? @"]" : @"." flags:0]);
                if (enabled) {
                    assert(s.selection == 8 && [s key:0 characters:i ? @"[" : @"," flags:0] && !s.selection);
                } else assert([s.commit hasSuffix:i ? @"】" : @"。"]);
            } else if (i == 2) {
                assert([s key:kVK_DownArrow characters:@"" flags:0] && s.expanded);
                assert(s.selection == (enabled ? 8 : 0));
                assert([s key:kVK_UpArrow characters:@"" flags:0] && !s.selection);
            } else {
                assert([s key:kVK_Tab characters:@"\t" flags:0] == enabled);
                assert(s.selection == (enabled ? 8 : 0));
                if (enabled) assert([s key:kVK_Tab characters:@"\t" flags:NSEventModifierFlagShift] && !s.selection);
                else {
                    [s restoreRaw:@"nihao"];
                    assert([s key:kVK_Tab characters:@"\t" flags:0] && s.items.firstObject.text.length == 1);
                }
            }
            [s clear];
        }
    }
    assert(modes.pagingKeys == QPPageDefault);
    puts("PASS 36 preview combinations, reset, 4 paging toggles and key behavior");
}

static void checkLanguage(QPSettings *settings, InputModes *modes, QingInputController *ctl, NSTextView *client) {
    NSView *page = [settings valueForKey:@"page"];
    NSArray *titles = @[@"中文输入时默认用英文标点",@"用 Control + 句号切换中英文标点",@"自动配对中文引号和括号"];
    for (NSUInteger i=0; i<titles.count; ++i) {
        NSButton *b = findButton(page,titles[i]);
        for (int step=0; step<2; ++step) {
            BOOL on = b.state == NSControlStateValueOff;
            [b performClick:nil];
            InputModes *again = [[InputModes alloc] initWithDefaults:modes.settings];
            assert(again.englishPunctuation == modes.englishPunctuation && again.punctuationShortcut == modes.punctuationShortcut &&
                   again.pairPunctuation == modes.pairPunctuation);
            if (i == 0) assert(modes.usesEnglishPunctuation == on);
            if (i == 1) {
                NSEvent *key = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:NSEventModifierFlagControl
                    timestamp:1 windowNumber:0 context:nil characters:@"." charactersIgnoringModifiers:@"." isARepeat:NO keyCode:kVK_ANSI_Period];
                assert([ctl handleEvent:key client:client] == on && modes.englishPunctuation == on);
                if (on) assert([ctl handleEvent:key client:client] && !modes.englishPunctuation);
            }
            if (i == 2) {
                assert(modes.pairPunctuation == on);
                Session *s = ctl.session;
                s.pairPunctuation = again.pairPunctuation;
                assert([s key:0 characters:@"(" flags:0]);
                if (on) assert([s.preedit isEqual:@"（）"] && !s.commit.length);
                else assert([s.commit isEqual:@"（"]);
                [s clear];
            }
        }
    }
    NSPopUpButton *language = menuFor(settings,@"跟随全局语言设置");
    NSPopUpButton *marks = menuFor(settings,@"跟随全局标点设置");
    NSString *app = modes.application;
    for (NSInteger lang=3; lang>=0; --lang) {
        choose(language,lang);
        if (lang == QPLanguageRemember) modes.useEnglish = YES;
        for (NSInteger punct=2; punct>=0; --punct) {
            choose(marks,punct);
            InputModes *again = [[InputModes alloc] initWithDefaults:modes.settings];
            [again enter:@"example.other"];
            assert(!again.useEnglish && !again.usesEnglishPunctuation);
            [again enter:app];
            assert((NSInteger)again.appLanguage == lang && (NSInteger)again.appPunctuation == punct);
            assert(again.useEnglish == (lang == QPLanguageEnglish || lang == QPLanguageRemember));
            assert(again.usesEnglishPunctuation == (punct == QPPunctuationEnglish));
        }
    }
    [modes enter:@"example.other"];
    choose(language,QPLanguageEnglish);
    assert(!modes.useEnglish && modes.appLanguage == QPLanguageInherit);
    [modes enter:app];
    choose(menuFor(settings,@"跟随全局标点设置"),QPPunctuationEnglish);
    assert(!modes.usesEnglishPunctuation && modes.appPunctuation == QPPunctuationInherit);
    puts("PASS 3 punctuation toggles, 12 app overrides, persistence and stale focus");
}

static void clickPage(QPSettings *settings, NSString *title) {
    NSButton *button = findButton([settings valueForKey:@"page"],title);
    assert(button.enabled);
    [button performClick:nil];
}

static void selectEntry(QPSettings *settings, NSString *query) {
    NSSearchField *search = [settings valueForKey:@"search"];
    search.stringValue = query;
    [NSNotificationCenter.defaultCenter postNotificationName:NSControlTextDidChangeNotification object:search];
    NSTableView *table = [settings valueForKey:@"table"];
    assert(table.numberOfRows == 1);
    [table selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
}

static void dismissAlert(QPSettings *settings, NSModalResponse response) {
    NSWindow *parent = settings.window;
    assert(parent.attachedSheet);
    [parent endSheet:parent.attachedSheet returnCode:response];
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.35]];
    assert(!parent.attachedSheet);
}

static void checkLibraries(QPSettings *settings, Engine *engine, LearnedWords *learned) {
    selectEntry(settings,@"输入法");
    clickPage(settings,@"编辑");
    NSWindow *sheet = [settings valueForKey:@"sheet"];
    NSTextField *word = [settings valueForKey:@"word"], *code = [settings valueForKey:@"code"];
    word.stringValue = @"银行";
    [findButton(sheet.contentView,@"自动填写") performClick:nil];
    assert([code.stringValue isEqual:[QPUserEntries suggestedPinyinForWord:@"银行"]]);
    [sheet makeFirstResponder:code];
    code.stringValue = @"yin hang";
    [NSNotificationCenter.defaultCenter postNotificationName:NSControlTextDidChangeNotification object:code];
    [findButton(sheet.contentView,@"保存") performClick:nil];
    assert([engine lookup:@"yinhang"].firstObject.customWord && ![engine lookup:@"shurufa"].firstObject.customWord);
    selectEntry(settings,@"yh");
    clickPage(settings,@"置顶");
    QPUserEntries *entries = [settings valueForKey:@"entries"];
    assert([entries.rows.firstObject[2] isEqual:@"999999999"]);
    selectEntry(settings,@"银行");
    clickPage(settings,@"删除");
    dismissAlert(settings,NSAlertFirstButtonReturn);
    assert(entries.rows.count == 1);
    clickPage(settings,@"删除");
    dismissAlert(settings,NSAlertSecondButtonReturn);
    assert(!entries.rows.count && !engine.vocabularyCount);
    choose(menuFor(settings,@"扩展词库"),1);
    [learned record:@{@"shijie":@"世界"}];
    clickPage(settings,@"重新加载");
    selectEntry(settings,@"shijie");
    clickPage(settings,@"置顶");
    assert([learned managedWordsMatching:@"世界"].firstObject[2].intValue == WordPin);
    selectEntry(settings,@"世界");
    clickPage(settings,@"恢复默认");
    assert([learned managedWordsMatching:@"世界"].firstObject[2].intValue == WordDefault);
    learned.paused = YES;
    clickPage(settings,@"重新加载");
    assert(![[settings valueForKey:@"pin"] isEnabled] && ![[settings valueForKey:@"remove"] isEnabled]);
    learned.paused = NO;
    clickPage(settings,@"重新加载");
    selectEntry(settings,@"世界");
    clickPage(settings,@"删除");
    dismissAlert(settings,NSAlertSecondButtonReturn);
    assert(![learned managedWordsMatching:@"世界"].count);
    choose(menuFor(settings,@"扩展词库"),0);
    puts("PASS vocabulary edit, auto-fill, manual reading, pin, delete, cancellation and learning controls");
}

static void checkPhraseEditor(QPSettings *settings, QuickText *quick) {
    clickPage(settings,@"新增");
    NSWindow *sheet = [settings valueForKey:@"sheet"];
    NSTextField *code = [settings valueForKey:@"code"], *position = [settings valueForKey:@"position"];
    NSTextView *text = [settings valueForKey:@"text"];
    code.stringValue = @"hf";
    text.string = @"第一行\n第二行";
    position.integerValue = 9;
    NSButton *save = findButton(sheet.contentView,@"保存");
    [save performClick:nil];
    assert([[settings valueForKey:@"error"] stringValue].length && [settings valueForKey:@"sheet"]);
    position.integerValue = 2;
    [save performClick:nil];
    assert(![settings valueForKey:@"sheet"] && [[quick valuesFor:@"hf" learning:nil][1] isEqual:text.string]);
    selectEntry(settings,@"第二行");
    clickPage(settings,@"置顶");
    assert([[quick valuesFor:@"hf" learning:nil].firstObject isEqual:text.string]);
    selectEntry(settings,@"第二行");
    clickPage(settings,@"编辑");
    NSWindow *editor = [settings valueForKey:@"sheet"];
    [findButton(editor.contentView,@"取消") performClick:nil];
    assert([[quick valuesFor:@"hf" learning:nil].firstObject isEqual:text.string]);
    clickPage(settings,@"删除");
    dismissAlert(settings,NSAlertSecondButtonReturn);
    assert(![[quick valuesFor:@"hf" learning:nil] containsObject:text.string]);
    puts("PASS phrase add, invalid position, multiline, pin, cancel, remove");
}

static void checkReload(QPSettings *settings, Engine *engine, QuickText *quick) {
    NSArray *pages = @[@3,@4];
    for (NSNumber *n in pages) {
        openPage(settings,n.integerValue);
        QPUserEntries *entries = [settings valueForKey:@"entries"];
        NSDate *stamp = [NSDate dateWithTimeIntervalSince1970:1600000000];
        if (entries.phrases) {
            assert([NSFileManager.defaultManager setAttributes:@{NSFileModificationDate:stamp} ofItemAtPath:entries.file.path error:nil]);
            assert([quick valuesFor:@"hf" learning:nil].count);
        }
        writeFile(entries.phrases ? @"aa 重新加载" : @"字在\tzi zai",entries.file);
        assert([NSFileManager.defaultManager setAttributes:@{NSFileModificationDate:stamp} ofItemAtPath:entries.file.path error:nil]);
        clickPage(settings,@"重新加载");
        selectEntry(settings,entries.phrases ? @"重新加载" : @"字在");
        BOOL current = entries.phrases ? [[quick valuesFor:@"aa" learning:nil].firstObject isEqual:@"重新加载"] :
            [engine lookup:@"zizai"].firstObject.customWord;
        assert(current);
        if (!entries.phrases) {
            writeFile(@"错误格式",entries.file);
            clickPage(settings,@"重新加载");
            assert([[[settings valueForKey:@"message"] stringValue] containsString:@"第 1 行"]);
            assert([engine lookup:@"zizai"].firstObject.customWord);
        }
        writeFile(@"",entries.file);
        clickPage(settings,@"重新加载");
        assert(![(NSTableView *)[settings valueForKey:@"table"] numberOfRows]);
        if (entries.phrases) assert(![quick valuesFor:@"aa" learning:nil].count);
        else assert(!engine.vocabularyCount && ![engine lookup:@"zizai"].firstObject.customWord);
        puts(entries.phrases ? "PASS phrase reload with unchanged modification time" :
                               "PASS live vocabulary reload, invalid file recovery and empty file");
    }
}

@interface QPSettings (ImportTests)
- (void)confirmImport:(QPImportPreview *)preview;
@end

@interface NSWindow (TemplateTests)
- (NSData *)templateData;
@end

static void checkFormatGuide(QPSettings *settings, QPUserEntries *target, NSURL *folder) {
    clickPage(settings,@"格式与模板…");
    NSWindow *guide = settings.window.attachedSheet;
    assert(guide);
    NSSegmentedControl *formats = nil;
    for (NSView *v in guide.contentView.subviews)
        if ([v isKindOfClass:NSSegmentedControl.class]) formats = (NSSegmentedControl *)v;
    assert(formats && formats.segmentCount == 3 && formats.selectedSegment == 0);
    for (NSInteger i = 0; i < 3; ++i) {
        NSString *ext = @[@"csv",@"txt",@"tsv"][i];
        formats.selectedSegment = i;
        assert([formats sendAction:formats.action to:formats.target]);
        NSString *title = [NSString stringWithFormat:@"保存 %@ 模板…",ext.uppercaseString];
        assert(findButton(guide.contentView,title).enabled);
        if (getenv("QP_SETTINGS_PREVIEW"))
            preview(guide,[NSString stringWithFormat:@"build/settings-guide-%@.png",ext]);
        NSURL *file = [folder URLByAppendingPathComponent:[@"template" stringByAppendingPathExtension:ext]];
        assert([guide.templateData writeToURL:file atomically:YES]);
        QPImportPreview *p = [[target snapshotForPreview] previewFile:file error:nil];
        assert(p.added == 4 && !p.duplicates && !p.invalid && [p.contents containsString:@"绿茶\tlv cha"]);
        if (i == 0) assert([p.contents containsString:@"绿茶\tlv cha\t900000"] &&
                           [p.contents containsString:@"输入法\tshu ru fa\t1000000"]);
    }
    [findButton(guide.contentView,@"完成") performClick:nil];
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:.35]];
    assert(!settings.window.attachedSheet && !target.rows.count);
    for (NSString *ext in @[@"csv",@"tsv"]) {
        NSURL *file = [folder URLByAppendingPathComponent:[@"blank-weight" stringByAppendingPathExtension:ext]];
        NSString *rows = @"银行,yin hang\r\n西安,xi an,\r\n绿茶,lv cha,  \r\n输入法,shu ru fa,0\r\n";
        writeFile([ext isEqual:@"csv"] ? rows : [rows stringByReplacingOccurrencesOfString:@"," withString:@"\t"],file);
        QPImportPreview *p = [[target snapshotForPreview] previewFile:file error:nil];
        assert(p.added == 4 && !p.invalid);
        QPUserEntries *words = [[QPUserEntries alloc] initWithFile:[folder URLByAppendingPathComponent:
            [@"normalized" stringByAppendingPathExtension:ext]] phrases:NO engine:nil];
        assert([words reload:nil] && [words save:p.contents error:nil] && [words reload:nil]);
        for (NSUInteger i = 0; i < 4; i++) assert([words.rows[i][2] isEqual:i == 3 ? @"0" : @"1000000"]);
    }
    puts("PASS format guide and CSV/TXT/TSV template round trips");
}

static void checkCSV(QPSettings *settings, Engine *engine, QPUserEntries *target, NSURL *folder) {
    checkFormatGuide(settings,target,folder);
    NSURL *file = [folder URLByAppendingPathComponent:@"words.CSV"];
    writeFile(@"\uFEFF\"词语\",\"拼音\",\"权重\"\r\n"
              @"\"输入法\", \"shu ru fa\", 2000000\r\n绿茶,,\r\n输入法,srf,8\r\n"
              @"银行,yin hang,42\r\n西安,xi'an\r\n绿茶,lǜ chá\r\n"
              @"无效,wu xiao,-1\r\n\"词,语\",ci yu\r\n\"换行\n示例\n内容\",,\r\n"
              @"多列,duo lie,1,2\r\n错误,abc,9\r\n超限,,1000000000\r\n",file);
    NSError *error = nil;
    QPImportPreview *result = [[target snapshotForPreview] previewFile:file error:&error];
    assert(result && !error && [result.format containsString:@"CSV"]);
    assert(result.added == 4 && result.duplicates == 2 && result.invalid == 6);
    assert([result.details containsString:@"8、9、10、13、14、15"]);
    assert([result.details containsString:@"第 8 行"] && [result.details containsString:@"权重"]);
    assert([result.contents isEqual:@"输入法\tshu ru fa\t2000000\n绿茶\tlv cha\t1000000\n银行\tyin hang\t42\n西安\txi an\t1000000"]);
    assert(!target.rows.count && !engine.vocabularyCount);
    [settings confirmImport:result];
    dismissAlert(settings,NSAlertSecondButtonReturn);
    assert(!target.rows.count && !engine.vocabularyCount);
    [settings confirmImport:result];
    dismissAlert(settings,NSAlertFirstButtonReturn);
    assert(target.rows.count == 4 && [engine lookup:@"lvcha"].firstObject.customWord);
    NSTableView *table = [settings valueForKey:@"table"];
    assert([table.tableColumns[0].title isEqual:@"词语"] && [table.tableColumns[1].title isEqual:@"拼音"]);
    assert([[table.dataSource tableView:table objectValueForTableColumn:table.tableColumns[0] row:0] isEqual:@"输入法"]);
    assert([[table.dataSource tableView:table objectValueForTableColumn:table.tableColumns[1] row:0] isEqual:@"shu ru fa"]);
    if (getenv("QP_SETTINGS_PREVIEW")) preview(settings.window,@"build/settings-imported.png");
    assert([engine lookup:@"yinhang"].firstObject.customWord);
    result = [target previewFile:file error:&error];
    assert(result && !result.added && result.duplicates == 6);
    clickPage(settings,@"撤销导入");
    assert(!target.rows.count && !engine.vocabularyCount);

    writeFile(@"输入法,shurufa,1\n绿茶\n字在,,0\n",file);
    result = [target previewFile:file error:&error];
    assert(result.added == 3 && [result.contents containsString:@"字在\tzi zai\t0"]);
    writeFile(@"词语,拼音\n重,zhong\n重,chong\n重,ZHONG\n",file);
    QPUserEntries *source = [target snapshotForPreview];
    dispatch_sync(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
        QPImportPreview *readings = [source previewFile:file error:nil];
        assert(readings.added == 2 && readings.duplicates == 1 && !readings.invalid);
    });
    assert([@"Word,Weight\r\n绿茶,999999999" writeToURL:file atomically:YES encoding:NSUTF16StringEncoding error:nil]);
    result = [target previewFile:file error:&error];
    assert(result.added == 1 && [result.contents isEqual:@"绿茶\tlv cha\t999999999"]);
    writeFile(@"word,pinyin,weight\n\"绿茶\",\"lv cha\",\"10\"\n\"词\"\"条\",ci tiao,3",file);
    result = [target previewFile:file error:&error];
    assert(result.added == 1 && result.invalid == 1 && [result.contents isEqual:@"绿茶\tlv cha\t10"]);
    writeFile(@"绿茶\n\"未结束\n输入法",file);
    assert(![target previewFile:file error:&error] && [error.localizedDescription containsString:@"第 2 行"]);
    writeFile(@"绿茶，lv cha，900000",file);
    assert([[target previewFile:file error:nil].details containsString:@"英文逗号"]);
    writeFile(@"lv cha,绿茶,900000",file);
    assert([[target previewFile:file error:nil].details containsString:@"第一列"]);
    writeFile([@"" stringByPaddingToLength:10001 withString:@"\n" startingAtIndex:0],file);
    assert(![target previewFile:file error:&error] && [error.localizedDescription containsString:@"10,000"]);
    assert(!target.rows.count && !engine.vocabularyCount);
    puts("PASS CSV vocabulary headers, quotes, readings, weights, invalid rows, duplicate handling, merge and undo");
}

@interface TestDrop : NSObject
@property(nonatomic,strong) NSPasteboard *draggingPasteboard;
@end
@implementation TestDrop
@end

static NSTextField *findGroupField(NSView *parent) {
    for (NSView *v in parent.subviews) {
        if ([v isKindOfClass:NSTextField.class] &&
            [[(NSTextField *)v placeholderString] hasPrefix:@"新分组名称"]) return (NSTextField *)v;
        NSTextField *field = findGroupField(v);
        if (field) return field;
    }
    return nil;
}

static void checkGroupDrop(QPSettings *settings, Engine *engine, NSURL *file) {
    TestDrop *drop = [TestDrop new];
    drop.draggingPasteboard = [NSPasteboard pasteboardWithUniqueName];
    assert([drop.draggingPasteboard writeObjects:@[file]]);
    NSView *view = [settings valueForKey:@"page"];
    assert([view draggingEntered:(id<NSDraggingInfo>)drop] == NSDragOperationCopy);
    assert([view performDragOperation:(id<NSDraggingInfo>)drop]);
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5];
    while (!settings.window.attachedSheet && deadline.timeIntervalSinceNow>0)
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:.02]];
    NSTextField *field = findGroupField(settings.window.attachedSheet.contentView);
    assert(field && !engine.vocabularyCount);
    field.stringValue = @"日常";
    dismissAlert(settings,NSAlertFirstButtonReturn);
    assert(engine.vocabularyCount == 1 && [[settings valueForKey:@"group"] isEqual:@"日常"]);
    clickPage(settings,@"停用组");
    assert(!engine.vocabularyCount);
    clickPage(settings,@"启用组");
    assert(engine.vocabularyCount == 1);
    clickPage(settings,@"删除组");
    dismissAlert(settings,NSAlertSecondButtonReturn);
    assert(!engine.vocabularyCount && ![settings valueForKey:@"group"]);
    [drop.draggingPasteboard releaseGlobally];
    puts("PASS drop preview, group toggle and removal");
}

static void checkImport(QPSettings *settings, Engine *engine, NSURL *folder, QuickText *quick) {
    for (NSInteger page=3; page<=4; ++page) {
        openPage(settings,page);
        QPUserEntries *target = [settings valueForKey:@"entries"];
        assert(!target.rows.count);
        if (page == 3) checkCSV(settings,engine,target,folder);
        NSURL *file = [folder URLByAppendingPathComponent:@"new.txt"];
        if (page==3) writeFile(@"绿茶\r\n绿茶\r\n非汉字123\r\n",file);
        else assert([@"hf,3=第三条\nhf,1=第一条=a\nhf,2=第二条\nhf,2=第二条\nrq,1=保留缩写\nbad,1=$year"
            writeToURL:file atomically:YES encoding:NSUTF16StringEncoding error:nil]);
        NSError *error = nil;
        QPImportPreview *preview = [[target snapshotForPreview] previewFile:file error:&error];
        assert(preview && !error && preview.added == (page==3 ? 1u : 3u));
        assert(preview.duplicates == 1 && preview.invalid == (page==3 ? 1u : 2u));
        [settings confirmImport:preview];
        dismissAlert(settings,NSAlertSecondButtonReturn);
        assert(!target.rows.count && ![[settings valueForKey:@"undoImport"] isEnabled]);
        [settings confirmImport:preview];
        dismissAlert(settings,NSAlertFirstButtonReturn);
        assert(target.rows.count == preview.added);
        if (page==3) assert([engine lookup:@"lvcha"].firstObject.customWord);
        else assert(([[quick valuesFor:@"hf" learning:nil] isEqual:@[@"第一条=a",@"第二条",@"第三条"]]));
        assert(![target previewFile:file error:nil].added);
        clickPage(settings,@"撤销导入");
        assert(!target.rows.count && ![[settings valueForKey:@"undoImport"] isEnabled]);
        if (page==3) assert(![engine lookup:@"lvcha"].firstObject.customWord);
        if (page==3) checkGroupDrop(settings,engine,file);
        else assert(![quick valuesFor:@"hf" learning:nil].count);
        NSURL *binary = [folder URLByAppendingPathComponent:@"unsupported.bin"];
        writeFile(@"abc",binary);
        assert(![target previewFile:binary error:&error] && [error.localizedDescription containsString:@"专有"]);
    }
    QPUserEntries *target = [settings valueForKey:@"entries"];
    NSURL *file = [folder URLByAppendingPathComponent:@"text.plist"];
    NSArray *records = @[@{@"shortcut":@"HH",@"phrase":@" 前\n后 "},@{@"shortcut":@"hh",@"phrase":@" 前\n后 "},
                         @{@"shortcut":@"xm",@"phrase":@"姓名"},@{@"shortcut":@"123",@"phrase":@"无效"},@42];
    for (NSNumber *fmt in @[@(NSPropertyListXMLFormat_v1_0),@(NSPropertyListBinaryFormat_v1_0)]) {
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:records format:fmt.integerValue options:0 error:nil];
        assert([data writeToURL:file atomically:YES]);
        QPImportPreview *preview = [target previewFile:file error:nil];
        assert(preview.added==1 && preview.duplicates==1 && preview.invalid==3);
        [settings confirmImport:preview];
        dismissAlert(settings,NSAlertFirstButtonReturn);
        assert([[[quick valuesFor:@"hh" learning:nil] firstObject] isEqual:@" 前\n后 "]);
        clickPage(settings,@"撤销导入");
    }
    [settings confirmImport:[target previewFile:file error:nil]];
    dismissAlert(settings,NSAlertFirstButtonReturn);
    writeFile(@"aa 外部修改",target.file);
    clickPage(settings,@"撤销导入");
    assert([[NSString stringWithContentsOfURL:target.file encoding:NSUTF8StringEncoding error:nil] isEqual:@"aa 外部修改"]);
    puts("PASS text vocabulary, numbered shortcuts, XML/binary text replacements, preview, cancel, undo, conflicts");
}

static void checkSpelling(QPSettings *settings, InputModes *modes, Engine *engine) {
    openPage(settings,5);
    NSPopUpButton *popup = menuFor(settings,@"全拼（默认）");
    assert(popup && modes.spelling == QPFullPinyin && !modes.quickPick && !modes.fuzzySounds);
    clickPage(settings,@"快捷选择第二、三项");
    Session *s = [[Session alloc] initWithEngine:engine];
    s.quickPick = modes.quickPick;
    assert(s.quickPick);
    for (NSString *key in @[@";",@"/"]) {
        [s restoreRaw:@"shi"];
        assert([s key:kVK_DownArrow characters:@"" flags:0]);
        NSUInteger pos = (s.selection/s.candidateCount)*s.candidateCount + ([key isEqual:@";"] ? 1 : 2);
        NSString *expected = s.items[pos].text;
        assert([s key:0 characters:key flags:0] && [s.commit isEqual:expected]);
    }
    [s restoreRaw:@"shi"];
    s.commitPaused = YES;
    assert([s key:0 characters:@"/" flags:0] && !s.commit && [s.raw isEqual:@"shi"]);
    s.commitPaused = NO;
    [s restoreRaw:@"xi"];
    assert([s key:0 characters:@"'" flags:0] && [s.raw isEqual:@"xi'"]);
    [s clear];
    s.quickText = [[QuickText alloc] initWithFile:[NSURL fileURLWithPath:@"/dev/null"]];
    assert([s key:0 characters:@";" flags:0] && [s.raw isEqual:@";"]);
    [s clear];
    for (NSInteger scheme = QPFlypy; scheme <= QPNatural; ++scheme) {
        choose(popup,scheme);
        InputModes *again = [[InputModes alloc] initWithDefaults:modes.settings];
        assert(again.spelling == scheme && again.quickPick);
        s.spelling = again.spelling;
        NSString *hello = scheme == QPFlypy ? @"nihc" : @"nihk";
        for (NSUInteger i=0; i<hello.length; ++i)
            assert([s key:0 characters:[hello substringWithRange:NSMakeRange(i,1)] flags:0]);
        assert([s.syllableLabel isEqual:@"ni hao"] && s.items.firstObject.consumed == 4);
        assert([s key:0 characters:@" " flags:0] && [s.commit isEqual:@"你好"]);
        [s restoreRaw:hello];
        assert([s key:kVK_Delete characters:@"" flags:0] && [s.raw isEqual:@"nih"]);
        assert([s key:0 characters:@" " flags:0] && [s.raw isEqual:@"h"] && s.commit.length);
        [s restoreRaw:hello];
        assert([s key:kVK_Return characters:@"\r" flags:0] && [s.commit isEqual:hello]);
        [s restoreRaw:hello];
        assert([s key:kVK_Tab characters:@"\t" flags:0]);
        assert([s key:0 characters:@"1" flags:0] && [s key:0 characters:@"1" flags:0]);
        assert(!s.raw.length && s.commit.length==2);
        [s restoreRaw:@"xian"];
        assert([s.syllableLabel isEqual:@"xi an"]);
        [s restoreRaw:@"vsgo"];
        assert([s.syllableLabel isEqual:@"zhong guo"]);
        [s restoreRaw:@"lo"];
        assert([[s.items valueForKey:@"text"] containsObject:[engine literalWordForSounds:@[@"lo"]]]);
        [s restoreRaw:@"lv"];
        assert([s.syllableLabel isEqual:@"lv"]);
        [s restoreRaw:@"ltaa"];
        assert([s.syllableLabel isEqual:@"lve a"]);
        [s restoreRaw:scheme == QPFlypy ? @"pbyb" : @"pnyn"];
        assert([s.syllableLabel isEqual:@"pin yin"]);
        [s clear];
    }
    choose(popup,0);
    s.spelling = QPFullPinyin;
    BOOL old = engine.disableCorrections;
    engine.disableCorrections = YES;
    NSArray *groups = @[@"z / zh",@"c / ch",@"s / sh",@"an / ang",@"en / eng",@"in / ing",@"n / l",@"r / l",@"f / h"];
    NSArray *from = @[@"zao",@"cao",@"si",@"ban",@"ben",@"jin",@"na",@"ran",@"fei"];
    NSArray *to = @[@"zhao",@"chao",@"shi",@"bang",@"beng",@"jing",@"la",@"lan",@"hei"];
    for (NSUInteger i = 0; i < groups.count; ++i) {
        clickPage(settings,groups[i]);
        InputModes *again = [[InputModes alloc] initWithDefaults:modes.settings];
        assert(again.fuzzySounds == (1u<<i));
        s.fuzzySounds = again.fuzzySounds;
        for (int reverse=0; reverse<2; ++reverse) {
            NSString *raw = reverse ? to[i] : from[i];
            NSString *target = [engine literalWordForSounds:@[reverse ? from[i] : to[i]]];
            [s restoreRaw:raw];
            assert([s.items.firstObject.text isEqual:[engine lookup:raw].firstObject.text]);
            assert([s.items[1].text isEqual:target] && s.items[1].consumed == raw.length);
        }
        clickPage(settings,groups[i]);
        assert(!modes.fuzzySounds);
    }
    engine.disableCorrections = old;
    puts("PASS spelling preferences, quick picks, shuangpin offsets and 9 fuzzy pairs");
}

static void checkNewControls(QPSettings *settings, InputModes *modes) {
    NSArray *names = @[@"竖排候选",@"直接输入缩写显示快捷短语",@"自动识别邮箱和网址",
                       @"中英文连续上屏时加空格",@"直角引号「」和『』",@"左右键移动拼音光标"];
    NSInteger pages[] = {1,0,2,2,2,1};
    for (NSUInteger i=0; i<names.count; ++i) {
        openPage(settings,pages[i]);
        NSUInteger prior = modes.typingOptions;
        clickPage(settings,names[i]);
        InputModes *again = [[InputModes alloc] initWithDefaults:modes.settings];
        assert(again.typingOptions == (prior ^ (1u<<i)));
        if (i==0 && getenv("QP_SETTINGS_PREVIEW")) preview(settings.window,@"build/settings-vertical.png");
        clickPage(settings,names[i]);
        assert(modes.typingOptions == prior);
    }
    openPage(settings,5);
    NSPopUpButton *layout = menuFor(settings,@"全拼（默认）");
    choose(layout,QPMSPinyin);
    NSPopUpButton *pick = menuFor(settings,@"分号与斜杠");
    choose(pick,1);
    assert(modes.typingOptions & QPQuotePick);
    choose(pick,2);
    assert((modes.typingOptions & QPBracketPick) && !(modes.typingOptions & QPQuotePick));
    choose(pick,0);
    clickPage(settings,@"双拼时也显示全拼整词");
    InputModes *stored = [[InputModes alloc] initWithDefaults:modes.settings];
    assert(stored.spelling == QPMSPinyin && (stored.typingOptions & QPParallelPinyin));
    [stored toggleSpelling];
    [stored toggleSpelling];
    assert(stored.spelling == QPMSPinyin);
    clickPage(settings,@"双拼时也显示全拼整词");
    clickPage(settings,@"键位图…");
    assert(settings.window.attachedSheet);
    if (getenv("QP_SETTINGS_PREVIEW")) preview(settings.window.attachedSheet,@"build/settings-map.png");
    dismissAlert(settings,NSAlertFirstButtonReturn);
    choose(layout,0);
    openPage(settings,2);
    for (NSString *label in @[@"繁体候选与输出",@"全角字母、数字和符号"]) {
        QPTypingOptions old = modes.typingOptions;
        clickPage(settings,label);
        assert(modes.typingOptions != old);
        clickPage(settings,label);
        assert(modes.typingOptions == old);
    }
    openPage(settings,6);
    NSPopUpButton *picker = menuFor(settings,@"关闭");
    choose(picker,24);
    assert([modes.shortcuts[0] isEqual:@"x"]);
    choose(picker,0);
    assert(!modes.shortcuts[0].length);
    puts("PASS six typing options, key chart, shortcut assignment and disable");
}

static void checkBackup(Engine *engine, NSURL *folder, InputModes *modes) {
    NSURL *file = [folder URLByAppendingPathComponent:@"test.plist"];
    NSURL *words = [folder URLByAppendingPathComponent:@"manual.tsv"];
    NSURL *phrases = [folder URLByAppendingPathComponent:@"manual.txt"];
    writeFile(@"输入法\tshu ru fa\n",words);
    writeFile(@"hf 已收到\nhf 稍后回复\n",phrases);
    modes.spelling = QPNatural;
    modes.typingOptions = QPAllOptions;
    modes.shortcuts = @[@"x",@"d",@""];
    modes.shortcuts = @[@"x",@"x",@""];
    assert([modes.shortcuts[1] isEqual:@"d"]);
    modes.appLanguage = QPLanguageEnglish;
    modes.restoreFromABC = YES;
    NSDictionary *original = modes.backupSettings;
    QPUserBackup *backup = [[QPUserBackup alloc] initWithModes:modes vocabulary:words phrases:phrases];
    assert(![backup exportTo:words error:nil]);
    assert([backup exportTo:file error:nil]);
    modes.restoreFromABC = NO;
    modes.typingOptions = 0;
    modes.appLanguage = QPLanguageChinese;
    writeFile(@"",words);
    assert([backup preview:file error:nil]);
    writeFile(@"hf 改动",phrases);
    assert(![backup restore:nil] && modes.typingOptions == 0);
    assert([backup preview:file error:nil] && [backup restore:nil]);
    assert([original isEqual:modes.backupSettings] && modes.appLanguage == QPLanguageEnglish);
    assert(modes.restoreFromABC);
    NSMutableDictionary *legacy = original.mutableCopy;
    [legacy removeObjectForKey:@"restoreFromABC"];
    modes.restoreFromABC = NO;
    assert([modes restoreSettings:legacy apply:YES] && !modes.restoreFromABC);
    legacy[@"unexpected"] = @YES;
    assert(![modes restoreSettings:legacy apply:YES]);
    [legacy removeObjectForKey:@"unexpected"];
    legacy[@"restoreFromABC"] = @2;
    assert(![modes restoreSettings:legacy apply:YES] && !modes.restoreFromABC);
    assert([modes restoreSettings:original apply:YES] && modes.restoreFromABC);
    assert([[NSString stringWithContentsOfURL:words encoding:NSUTF8StringEncoding error:nil] hasPrefix:@"输入法"]);
    assert(![backup restore:nil]);
    writeFile(@"bad",file);
    assert(![backup preview:file error:nil]);
    NSMutableDictionary *bad = original.mutableCopy;
    bad[@"count"] = @(-2);
    assert(![modes restoreSettings:bad apply:YES] && [modes.backupSettings isEqual:original]);
    Session *session = [[Session alloc] initWithEngine:engine];
    session.quickText = [[QuickText alloc] initWithFile:phrases];
    [session restoreRaw:@"hf"];
    NSString *top = session.items.firstObject.text;
    [session.quickText preparePhrases];
    session.typingOptions = QPDirectPhrases;
    [session restoreRaw:@"hf"];
    assert([session.items.firstObject.text isEqual:top] && [session.items[1].text isEqual:@"已收到"]);
    assert(![session canSaveCandidate:1] && [session choose:1] && [session.commit isEqual:@"已收到"]);
    [session restoreRaw:@";hf"];
    assert([session.items.firstObject.text isEqual:@"已收到"]);
    assert(![session.quickText directPhrases:@"jt"]);
    [session restoreRaw:@"shi"];
    NSArray *ordinary = [session.items valueForKey:@"text"];
    NSInteger index = (NSInteger)ordinary.count - 1;
    while (index >= 8 && ![session canSaveCandidate:index]) --index;
    assert(index >= 8);
    NSString *later = ordinary[index];
    writeFile([NSString stringWithFormat:@"shi %@\nshi 短语用例\nshi %@\nshi 第四条\n",later,ordinary.firstObject],phrases);
    [session.quickText invalidatePhrases];
    [session restoreRaw:@"shi"];
    NSMutableArray *ordered = ordinary.mutableCopy;
    [ordered removeObject:later];
    [ordered insertObject:later atIndex:1];
    [ordered insertObject:@"短语用例" atIndex:2];
    assert([[session.items valueForKey:@"text"] isEqual:ordered]);
    assert([session canSaveCandidate:0] && ![session canSaveCandidate:1]);
    assert([session choose:1] && [session.commit isEqual:later] && !session.raw.length);
    [session restoreRaw:@";shi"];
    assert(session.items.count == 4 && [session.items.lastObject.text isEqual:@"第四条"]);
    session.typingOptions = 0;
    [session restoreRaw:@"shi"];
    assert([[session.items valueForKey:@"text"] isEqual:ordinary]);
    puts("PASS backup, changed files, invalid settings, direct phrases and reserved shortcuts");
}

static void checkWindow(Engine *engine, NSURL *folder, NSString *resources) {
    NSString *suite = NSUUID.UUID.UUIDString;
    InputModes *modes = [[InputModes alloc] initWithDefaults:[[NSUserDefaults alloc] initWithSuiteName:suite]];
    [modes enter:@"example.editor"];
    LearnedWords *learned = [[LearnedWords alloc] initWithPath:@":memory:"];
    [learned record:@{@"zizai":@"字在"}];
    assert([learned managedWordsMatching:@"字"].count == 1);
    assert([learned setPreference:WordPin code:@"zizai" word:@"字在"]);
    assert([[[learned managedWordsMatching:@"ziz"].firstObject lastObject] integerValue] == 1);
    assert([learned setPreference:WordForget code:@"zizai" word:@"字在"]);
    assert(![learned managedWordsMatching:@""].count);
    QuickText *shortcuts = [[QuickText alloc] initWithFile:[folder URLByAppendingPathComponent:@"phrases.txt"]];
    SmartRanker *smart = [[SmartRanker alloc] initWithContents:resources];
    assert(smart);
    smart.enabled = YES;
    [QingInputController configureSharedEngine:engine ranker:smart learning:learned modes:modes shortcuts:shortcuts predictions:NO];
    NSTextView *client = [[NSTextView alloc] initWithFrame:NSMakeRect(0,0,200,100)];
    QingInputController *ctl = [[QingInputController alloc] initForTestingWithEngine:engine ranker:smart
        learning:learned modes:modes client:(id<IMKTextInput>)client];
    [ctl activateServer:client];
    assert([[ctl menu] itemWithTitle:@"字在设置…"].action == @selector(showPreferences:));
    QPSettings *settings = [[QPSettings alloc] initWithModes:modes engine:engine learning:learned
        shortcuts:shortcuts vocabulary:[folder URLByAppendingPathComponent:@"vocabulary.tsv"]];
    [settings setValue:ctl forKey:@"controller"];
    [settings.window orderBack:nil];
    for (NSInteger i=0; i<5; ++i) {
        openPage(settings,i);
        NSView *view = settings.window.contentView;
        [view layoutSubtreeIfNeeded];
        assert([[settings valueForKey:@"page"] subviews].count >= 6);
        if (getenv("QP_SETTINGS_PREVIEW")) {
            preview(settings.window, [NSString stringWithFormat:@"build/settings-%ld.png",(long)i]);
        }
        if (i == 0) checkGeneral(settings,ctl,smart,engine,modes,learned,shortcuts,suite,client);
        if (i == 3) {
            assert([[settings valueForKey:@"page"] registeredDraggedTypes].count);
            if (getenv("QP_SETTINGS_PREVIEW")) {
                NSSearchField *field = [settings valueForKey:@"search"];
                field.stringValue = @"";
                settings.window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
                preview(settings.window,@"build/settings-dark.png");
                settings.window.appearance = nil;
            }
            checkWordEditor(settings,engine);
            checkLibraries(settings,engine,learned);
        }
        if (i == 1) checkPreviewAndPaging(settings,modes,engine);
        if (i == 2) checkLanguage(settings,modes,ctl,client);
        if (i == 4) {
            NSTableView *table = [settings valueForKey:@"table"];
            assert(table.numberOfRows == 4);
            [table selectRowIndexes:[NSIndexSet indexSetWithIndex:1] byExtendingSelection:NO];
            assert([[settings valueForKey:@"edit"] isEnabled]);
            assert([[settings valueForKey:@"pin"] isEnabled]);
            NSSearchField *search = [settings valueForKey:@"search"];
            search.stringValue = @"回复";
            [NSNotificationCenter.defaultCenter postNotificationName:NSControlTextDidChangeNotification object:search];
            assert(table.numberOfRows == 1);
            [table selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
            clickPage(settings,@"编辑");
            NSWindow *sheet = [settings valueForKey:@"sheet"];
            assert(sheet && [[settings valueForKey:@"code"] stringValue].length);
            NSTextView *text = [settings valueForKey:@"text"];
            text.string = @"收到。\n稍后联系。";
            [findButton(sheet.contentView,@"保存") performClick:nil];
            assert(![settings valueForKey:@"sheet"]);
            assert([[shortcuts valuesFor:@"hf" learning:nil].firstObject isEqual:@"收到。\n稍后联系。"]);
        }
    }
    checkPhraseEditor(settings,shortcuts);
    checkReload(settings,engine,shortcuts);
    checkSpelling(settings,modes,engine);
    if (getenv("QP_SETTINGS_PREVIEW")) preview(settings.window,@"build/settings-5.png");
    checkImport(settings,engine,folder,shortcuts);
    openPage(settings,6);
    assert(findButton([settings valueForKey:@"page"],@"导出备份…"));
    if (getenv("QP_SETTINGS_PREVIEW")) preview(settings.window,@"build/settings-6.png");
    [settings addText:@"输入法" abbreviation:@"srf" asPhrase:YES from:ctl];
    assert([[[settings valueForKey:@"text"] string] isEqual:@"输入法"]);
    assert([[[settings valueForKey:@"code"] stringValue] isEqual:@"srf"]);
    [findButton(settings.window.attachedSheet.contentView,@"取消") performClick:nil];
    [settings addText:@"输入法" abbreviation:@"srf" asPhrase:NO from:ctl];
    assert([[[settings valueForKey:@"word"] stringValue] isEqual:@"输入法"]);
    assert([[[settings valueForKey:@"code"] stringValue] isEqual:@"shu ru fa"]);
    [findButton(settings.window.attachedSheet.contentView,@"取消") performClick:nil];
    checkNewControls(settings,modes);
    checkBackup(engine,folder,modes);
    [settings close];
    [smart shutdown];
    [modes.settings removePersistentDomainForName:suite];
}

int main(int argc,char **argv) {
    @autoreleasepool {
        assert(argc==2);
        [NSApplication sharedApplication];
        Engine *engine = [[Engine alloc] initWithPath:@(argv[1])];
        assert(engine);
        NSURL *folder = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString]];
        assert([NSFileManager.defaultManager createDirectoryAtURL:folder withIntermediateDirectories:NO attributes:nil error:nil]);
        checkFiles(engine,folder);
        checkGroups(engine,folder);
        checkDisplay(engine);
        checkWindow(engine,folder,[@(argv[1]) stringByDeletingLastPathComponent]);
        assert([NSFileManager.defaultManager removeItemAtURL:folder error:nil]);
        puts("Settings, 5/7/8 candidates, dictionaries, conflict protection and multiline phrases OK");
    }
    return 0;
}
