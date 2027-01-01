#import "Settings.h"
#import "UserEntries.h"

typedef NS_ENUM(NSInteger, SettingsPage) {
    GeneralPage, DisplayPage, MarksPage, VocabularyPage, PhrasesPage, SpellingPage, ToolsPage
};

@interface QPSettingsBackground : NSView
@end
@implementation QPSettingsBackground
- (void)drawRect:(NSRect)rect {
    [NSColor.textBackgroundColor setFill];
    NSRectFill(NSIntersectionRect(rect,self.bounds));
}
@end

@interface QPSidebar : NSView
@end
@implementation QPSidebar
- (void)drawRect:(NSRect)rect {
    BOOL dark = [[self.effectiveAppearance bestMatchFromAppearancesWithNames:
        @[NSAppearanceNameAqua,NSAppearanceNameDarkAqua]] isEqual:NSAppearanceNameDarkAqua];
    [(dark ? [NSColor colorWithWhite:.16 alpha:1] :
             [NSColor colorWithSRGBRed:.993 green:.982 blue:.937 alpha:1]) setFill];
    NSRectFill(NSIntersectionRect(self.bounds,rect));
    NSRect circle = NSMakeRect(28,549,26,26);
    [NSColor.blackColor setFill];
    [[NSBezierPath bezierPathWithOvalInRect:circle] fill];
    NSBezierPath *bolt = [NSBezierPath bezierPath];
    [bolt moveToPoint:NSMakePoint(39,568)];
    [bolt lineToPoint:NSMakePoint(55,573)];
    [bolt lineToPoint:NSMakePoint(42,562)];
    [bolt lineToPoint:NSMakePoint(50,563)];
    [bolt lineToPoint:NSMakePoint(30,551)];
    [bolt lineToPoint:NSMakePoint(38,563)];
    [bolt lineToPoint:NSMakePoint(33,563)];
    [bolt closePath];
    [[NSColor colorWithSRGBRed:.87 green:.99 blue:.08 alpha:1] setFill];
    [bolt fill];
}
@end

@interface QPLibraryView : NSView
@property(nonatomic,copy) void (^receiveFile)(NSURL *);
@end
@implementation QPLibraryView
- (NSURL *)droppedFile:(id<NSDraggingInfo>)sender {
    NSArray *files = [sender.draggingPasteboard readObjectsForClasses:@[NSURL.class]
        options:@{NSPasteboardURLReadingFileURLsOnlyKey:@YES}];
    return files.count == 1 ? files.firstObject : nil;
}
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    return self.receiveFile && !self.window.attachedSheet && [self droppedFile:sender] ? NSDragOperationCopy : NSDragOperationNone;
}
- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    NSURL *url = [self droppedFile:sender];
    if (!self.receiveFile || !url || self.window.attachedSheet) return NO;
    self.receiveFile(url);
    return YES;
}
@end

// An input method has no regular Edit menu to route shortcuts to the field editor.
@interface QPSettingsWindow : NSWindow
@end
@implementation QPSettingsWindow
- (BOOL)performKeyEquivalent:(NSEvent *)event {
    if ((event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask) == NSEventModifierFlagCommand &&
        [self.firstResponder isKindOfClass:NSTextView.class]) {
        NSString *key = event.charactersIgnoringModifiers;
        NSTextView *text = (NSTextView *)self.firstResponder;
        if ([key isEqual:@"v"]) { [text pasteAsPlainText:nil]; return YES; }
        if ([key isEqual:@"c"]) { [text copy:nil]; return YES; }
        if ([key isEqual:@"x"]) { [text cut:nil]; return YES; }
        if ([key isEqual:@"a"]) { [text selectAll:nil]; return YES; }
        if ([key isEqual:@"z"] && text.undoManager.canUndo) { [text.undoManager undo]; return YES; }
    }
    return [super performKeyEquivalent:event];
}
@end

static NSTextField *label(NSView *page, NSString *title, NSRect frame, CGFloat size, BOOL bold) {
    NSTextField *field = [NSTextField wrappingLabelWithString:title];
    field.font = [NSFont systemFontOfSize:size weight:bold ? NSFontWeightSemibold : NSFontWeightRegular];
    field.textColor = bold ? NSColor.labelColor : NSColor.secondaryLabelColor;
    field.frame = frame;
    [page addSubview:field];
    return field;
}

static NSButton *button(NSView *page, NSString *title, NSRect frame, id target, SEL action) {
    NSButton *b = [NSButton buttonWithTitle:title target:target action:action];
    b.frame = frame;
    [page addSubview:b];
    return b;
}

@interface QPVocabularyGuide : QPSettingsWindow
@end

@implementation QPVocabularyGuide {
    NSTextField *_hint, *_sample, *_note;
    NSButton *_save;
    NSString *_extension;
}

- (instancetype)init {
    if (!(self = [super initWithContentRect:NSMakeRect(0,0,554,404) styleMask:NSWindowStyleMaskTitled
        backing:NSBackingStoreBuffered defer:NO])) return nil;
    self.releasedWhenClosed = NO;
    NSView *page = self.contentView;
    label(page,@"词库导入格式",NSMakeRect(26,348,500,30),19,YES);
    NSSegmentedControl *formats = [NSSegmentedControl segmentedControlWithLabels:
        @[@"CSV 表格",@"TXT 纯文本",@"TSV 制表符"] trackingMode:NSSegmentSwitchTrackingSelectOne
        target:self action:@selector(changeFormat:)];
    formats.frame = NSMakeRect(24,310,506,30);
    formats.selectedSegment = 0;
    [page addSubview:formats];
    _hint = label(page,@"",NSMakeRect(26,250,502,48),13,NO);
    NSBox *box = [[NSBox alloc] initWithFrame:NSMakeRect(26,133,502,118)];
    box.boxType = NSBoxCustom;
    box.cornerRadius = 8;
    box.fillColor = NSColor.textBackgroundColor;
    box.borderColor = NSColor.separatorColor;
    box.contentViewMargins = NSZeroSize;
    [page addSubview:box];
    _sample = label(box.contentView,@"",NSMakeRect(14,7,470,98),14,NO);
    _sample.font = [NSFont monospacedSystemFontOfSize:14 weight:NSFontWeightRegular];
    _sample.textColor = NSColor.labelColor;
    _sample.selectable = YES;
    _note = label(page,@"",NSMakeRect(26,66,502,54),12,NO);
    _save = button(page,@"",NSMakeRect(20,18,160,34),self,@selector(saveTemplate:));
    button(page,@"完成",NSMakeRect(433,18,101,34),self,@selector(cancelOperation:)).keyEquivalent = @"\r";
    [self changeFormat:formats];
    return self;
}

- (void)changeFormat:(NSSegmentedControl *)formats {
    switch (formats.selectedSegment) {
        case 1:
            _extension = @"txt";
            _hint.stringValue = @"每行写一个中文词，只填汉字，不加表头、编号或标点。\n导入时自动注音，请核对多音字。";
            _sample.stringValue = @"输入法\n绿茶\n银行\n西安";
            _note.stringValue = @"用纯文本保存为 UTF-8。需要指定读音或权重时，请选 CSV。";
            break;
        case 2: {
            _extension = @"tsv";
            _hint.stringValue = @"第一列填词语，第二列填逐字拼音，第三列权重选填。\n不加表头。列之间用 Tab 键分隔，每个字的读音用空格隔开。";
            _sample.stringValue = @"输入法\tshu ru fa\n绿茶\tlv cha\t900000\n银行\tyin hang\n西安\txi an";
            _note.stringValue = @"权重可留空，也可以直接省略整列。默认值为 1000000。\n字在导出的词库使用 TSV 格式。";
            NSMutableParagraphStyle *style = [NSMutableParagraphStyle new];
            style.tabStops = @[];
            style.defaultTabInterval = 136;
            _sample.attributedStringValue = [[NSAttributedString alloc] initWithString:_sample.stringValue
                attributes:@{NSFontAttributeName:_sample.font, NSForegroundColorAttributeName:NSColor.labelColor,
                             NSParagraphStyleAttributeName:style}];
            break;
        }
        default:
            _extension = @"csv";
            _hint.stringValue = @"只需填写第一列词语，拼音和权重都选填。表头可省略。\n拼音留空会自动注音。多音字可手填，例如「银行」填 yin hang。";
            _sample.stringValue = @"词语,拼音,权重\n输入法,,\n银行,yin hang,\n西安,xi an,\n绿茶,,900000";
            _note.stringValue = @"权重可留空或省略整列，默认值为 1000000。只填前两列可写 银行,yin hang。\n用英文逗号分隔。用 Excel 时，请另存为 CSV UTF-8。";
            break;
    }
    _save.title = [NSString stringWithFormat:@"保存 %@ 模板…",_extension.uppercaseString];
}

- (NSData *)templateData {
    NSString *text = [_sample.stringValue stringByAppendingString:@"\n"];
    if ([_extension isEqual:@"csv"]) {
        // Excel uses the BOM to distinguish UTF-8 from the system code page.
        text = [@"\uFEFF" stringByAppendingString:[text stringByReplacingOccurrencesOfString:@"\n" withString:@"\r\n"]];
    }
    return [text dataUsingEncoding:NSUTF8StringEncoding];
}

- (void)saveTemplate:(id)sender {
    (void)sender;
    NSSavePanel *panel = [NSSavePanel savePanel];
    panel.nameFieldStringValue = [@"字在词库模板" stringByAppendingPathExtension:_extension];
    panel.message = @"模板只包含示例词。请替换成自己的词语，再回到「扩展词库」点「导入…」。";
    NSData *data = self.templateData;
    [panel beginSheetModalForWindow:self completionHandler:^(NSModalResponse response) {
        if (response != NSModalResponseOK) return;
        NSError *error = nil;
        if (![data writeToURL:panel.URL options:NSDataWritingAtomic error:&error])
            [[NSAlert alertWithError:error] beginSheetModalForWindow:self completionHandler:nil];
    }];
}

- (void)cancelOperation:(id)sender {
    (void)sender;
    [self.sheetParent endSheet:self];
}
@end

static NSButton *check(NSView *page, NSString *title, CGFloat x, CGFloat y, BOOL on, id target, SEL action) {
    NSButton *b = [NSButton checkboxWithTitle:title target:target action:action];
    b.state = on ? NSControlStateValueOn : NSControlStateValueOff;
    b.frame = NSMakeRect(x,y,338,24);
    [page addSubview:b];
    return b;
}

static NSPopUpButton *popup(NSView *page, NSArray *titles, NSInteger index, NSRect frame, id target, SEL action) {
    NSPopUpButton *b = [[NSPopUpButton alloc] initWithFrame:frame pullsDown:NO];
    [b addItemsWithTitles:titles];
    [b selectItemAtIndex:index];
    b.target = target;
    b.action = action;
    [page addSubview:b];
    return b;
}

@interface QPSettings () <NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate>
@end

@implementation QPSettings {
    InputModes *_modes;
    Engine *_engine;
    LearnedWords *_learning;
    QuickText *_shortcuts;
    NSURL *_vocabulary;
    QingInputController *_controller;
    NSArray<NSButton *> *_navigation;
    SettingsPage _selectedPage;
    NSTextField *_emptyTitle, *_emptyHelp;
    NSButton *_importButton, *_toggleGroup, *_dropGroup;
    NSPopUpButton *_source;
    NSString *_group;
    NSView *_page;
    CandidateStrip *_preview;
    NSButton *_vertical;
    NSArray<NSButton *> *_displayButtons;
    NSTextField *_displayHint;
    Session *_sample;
    NSTextField *_sizeLabel;
    NSSlider *_fontSlider;
    NSPopUpButton *_columns;
    NSString *_application;
    QPUserEntries *_entries;
    BOOL _learned;
    NSTableView *_table;
    NSSearchField *_search;
    NSTextField *_message;
    NSArray<NSArray<NSString *> *> *_rows;
    NSButton *_edit, *_pin, *_remove, *_undoImport;
    NSString *_beforeImport;
    NSWindow *_sheet;
    NSTextField *_code, *_word, *_position, *_error;
    BOOL _manualPinyin;
    NSTextView *_text;
    NSInteger _index;
}

- (instancetype)initWithModes:(InputModes *)modes engine:(Engine *)engine learning:(LearnedWords *)learning
                    shortcuts:(QuickText *)shortcuts vocabulary:(NSURL *)vocabulary {
    NSWindow *window = [[QPSettingsWindow alloc] initWithContentRect:NSMakeRect(0,0,940,626)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskFullSizeContentView
        backing:NSBackingStoreBuffered defer:NO];
    if ((self = [super initWithWindow:window])) {
        _modes = modes;
        _engine = engine;
        _learning = learning;
        _shortcuts = shortcuts;
        _vocabulary = vocabulary;
        window.title = @"字在输入法设置";
        window.releasedWhenClosed = NO;
        window.delegate = self;
        [window center];
        window.titleVisibility = NSWindowTitleHidden;
        window.titlebarAppearsTransparent = YES;
        window.titlebarSeparatorStyle = NSTitlebarSeparatorStyleNone;
        window.backgroundColor = NSColor.textBackgroundColor;
        window.contentView = [[QPSettingsBackground alloc] initWithFrame:window.contentView.bounds];
        window.contentView.wantsLayer = YES;
        NSView *sidebar = [[QPSidebar alloc] initWithFrame:NSMakeRect(0,0,200,626)];
        [window.contentView addSubview:sidebar];
        label(sidebar,@"字在输入法",NSMakeRect(66,546,132,29),19,YES);
        NSString *version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
        NSString *build = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"];
        if (version.length) {
            NSString *text = build.length ? [NSString stringWithFormat:@"版本 %@（%@）",version,build]
                                          : [@"版本 " stringByAppendingString:version];
            label(sidebar,text,NSMakeRect(28,22,160,18),12,NO);
        }
        NSMutableArray *buttons = [NSMutableArray array];
        for (NSString *title in @[@"常规",@"候选与翻页",@"语言与标点",@"词库",@"快捷短语",@"拼音方案",@"更多"]) {
            NSButton *item = button(sidebar,title,NSMakeRect(14,482-48*(NSInteger)buttons.count,172,41),self,@selector(changePage:));
            item.tag = buttons.count;
            item.bordered = NO;
            item.focusRingType = NSFocusRingTypeNone;
            item.alignment = NSTextAlignmentLeft;
            item.wantsLayer = YES;
            item.layer.cornerRadius = 10;
            [buttons addObject:item];
        }
        _navigation = buttons;
    }
    return self;
}

- (void)presentFrom:(QingInputController *)controller {
    if (!self.window.attachedSheet) {
        _controller = controller;
        [self changePage:nil];
    }
    [NSApp activateIgnoringOtherApps:YES];
    [self showWindow:nil];
}

- (void)windowWillClose:(NSNotification *)notification {
    (void)notification;
    _controller = nil;
    [self clearPage];
}
- (void)clearPage {
    [_page removeFromSuperview];
    _page = nil;
    _emptyTitle = _emptyHelp = nil;
    _importButton = _toggleGroup = _dropGroup = nil;
    _source = nil;
    _preview = nil;
    _displayButtons = nil;
    _displayHint = nil;
    _vertical = nil;
    _sample = nil;
    _rows = nil;
    _pin = _edit = _remove = nil;
    _entries = nil;
    _beforeImport = nil;
    _undoImport = nil;
    _table = nil;
    _search = nil;
    _message = nil;
}

- (void)changePage:(id)sender {
    if (sender && [_navigation containsObject:sender]) {
        _selectedPage = [sender tag];
        _group = nil;
    }
    [self clearPage];
    for (NSButton *button in _navigation) {
        BOOL current = button.tag == _selectedPage;
        button.state = current ? NSControlStateValueOn : NSControlStateValueOff;
        button.layer.backgroundColor = [NSColor colorWithWhite:.5 alpha:current ? .13 : 0].CGColor;
        NSMutableParagraphStyle *style = [NSMutableParagraphStyle new];
        style.firstLineHeadIndent = 16;
        button.attributedTitle = [[NSAttributedString alloc] initWithString:button.title attributes:@{
            NSFontAttributeName:[NSFont systemFontOfSize:17 weight:current ? NSFontWeightSemibold : NSFontWeightRegular],
            NSParagraphStyleAttributeName:style, NSForegroundColorAttributeName:NSColor.labelColor}];
    }
    BOOL library = _selectedPage == VocabularyPage || _selectedPage == PhrasesPage;
    _page = library ? [[QPLibraryView alloc] initWithFrame:NSMakeRect(200,0,740,594)] :
        [[NSView alloc] initWithFrame:NSMakeRect(200,121,740,458)];
    [self.window.contentView addSubview:_page];
    if (_selectedPage == GeneralPage) {
        label(_page,@"离线工具",NSMakeRect(380,35,300,24),15,YES);
        label(_page,@";fh 搜索符号    ;u 部件或笔画查字\n;v 金额大写和算式",
              NSMakeRect(380,0,316,32),13,NO);
    }
    switch (_selectedPage) {
        case ToolsPage: [self tools]; break;
        case SpellingPage: [self spellingOptions]; break;
        case GeneralPage: [self general]; break;
        case DisplayPage: [self displayOptions]; break;
        case MarksPage: [self punctuationOptions]; break;
        case VocabularyPage:
        case PhrasesPage: [self library]; break;
    }
}

- (void)heading:(NSString *)title subtitle:(NSString *)info {
    label(_page,title,NSMakeRect(34,421,670,31),23,YES);
    label(_page,info,NSMakeRect(34,357,670,49),14,NO);
}

- (NSButton *)typingOption:(QPTypingOptions)option title:(NSString *)title x:(CGFloat)x y:(CGFloat)y {
    NSButton *b = check(_page,title,x,y,(_modes.typingOptions & option) != 0,self,@selector(changeTyping:));
    b.tag = option;
    [b setFrameSize:NSMakeSize(310,24)];
    return b;
}
- (void)changeTyping:(NSButton *)b {
    if (b.state == NSControlStateValueOn) _modes.typingOptions |= b.tag;
    else _modes.typingOptions &= ~b.tag;
    if (b.tag == QPDirectPhrases && b.state == NSControlStateValueOn) [_shortcuts preparePhrases];
    if (b == _vertical) [self changePreview:nil];
}
- (void)tools {
    [self heading:@"快捷键与备份" subtitle:@"中文模式下，未输入拼音时按 Control + Shift 和选定的字母。设置为「关闭」即可交还给当前应用。"];
    NSMutableArray *keys = [NSMutableArray arrayWithObject:@"关闭"];
    for (unichar c = 'A'; c <= 'Z'; ++c) [keys addObject:[NSString stringWithFormat:@"⌃ ⇧ %C",c]];
    NSArray *names = @[@"全拼与上次的双拼方案切换",@"横排与竖排切换",@"直接输入缩写开关"];
    for (NSInteger i = 0; i < QPShortcutCount; ++i) {
        CGFloat y = 302 - i*41;
        label(_page,names[i],NSMakeRect(34,y,285,23),14,YES);
        NSString *key = _modes.shortcuts[i];
        popup(_page,keys,key.length ? [key characterAtIndex:0]-'a'+1 : 0,
              NSMakeRect(334,y-2,155,29),self,@selector(changeShortcut:)).tag = i;
    }
    label(_page,@"本机备份",NSMakeRect(34,164,300,25),15,YES);
    label(_page,@"备份包含输入设置、应用规则、扩展词库和快捷短语，未加密，请妥善保管。不含学习记录、剪贴板和自动记忆的应用状态。",
          NSMakeRect(34,105,660,53),13,NO);
    button(_page,@"导出备份…",NSMakeRect(28,64,138,32),self,@selector(exportBackup:));
    button(_page,@"恢复备份…",NSMakeRect(170,64,138,32),self,@selector(restoreBackup:));
    _message = label(_page,@"",NSMakeRect(34,15,670,38),12,NO);
}
- (void)changeShortcut:(NSPopUpButton *)sender {
    NSInteger index = sender.indexOfSelectedItem;
    NSString *value = index ? [NSString stringWithFormat:@"%C",(unichar)('a'+index-1)] : @"";
    NSMutableArray *keys = _modes.shortcuts.mutableCopy;
    keys[sender.tag] = value;
    _modes.shortcuts = keys;
    if (![keys isEqual:_modes.shortcuts]) {
        NSString *old = _modes.shortcuts[sender.tag];
        [sender selectItemAtIndex:old.length ? [old characterAtIndex:0]-'a'+1 : 0];
        _message.stringValue = @"这个快捷键已被使用，请选择其他按键。";
    } else _message.stringValue = @"快捷键已保存。";
}
- (QPUserBackup *)backup {
    return [[QPUserBackup alloc] initWithModes:_modes vocabulary:_vocabulary phrases:_shortcuts.file];
}
- (void)exportBackup:(id)sender {
    (void)sender;
    NSSavePanel *panel = [NSSavePanel savePanel];
    panel.nameFieldStringValue = @"字在备份.plist";
    [panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse result) {
        if (result != NSModalResponseOK) return;
        NSError *error = nil;
        self->_message.stringValue = [self.backup exportTo:panel.URL error:&error] ?
            @"备份已保存。" : error.localizedDescription ?: @"无法保存备份。";
    }];
}
- (void)restoreBackup:(id)sender {
    (void)sender;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.message = @"选择字在导出的备份文件，核对后再恢复。";
    [panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse result) {
        if (result != NSModalResponseOK) return;
        QPUserBackup *backup = self.backup;
        NSError *error = nil;
        BOOL access = [panel.URL startAccessingSecurityScopedResource];
        BOOL ok = [backup preview:panel.URL error:&error];
        if (access) [panel.URL stopAccessingSecurityScopedResource];
        if (!ok) { self->_message.stringValue = error.localizedDescription ?: @"无法打开备份。"; return; }
        NSAlert *alert = [NSAlert new];
        alert.messageText = @"恢复备份并替换本机内容？";
        alert.informativeText = backup.summary;
        [alert addButtonWithTitle:@"取消"];
        [alert addButtonWithTitle:@"替换并恢复"];
        [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
            if (response != NSAlertSecondButtonReturn) return;
            NSError *failure = nil;
            if (![backup restore:&failure]) {
                self->_message.stringValue = failure.localizedDescription ?: @"恢复失败。";
                return;
            }
            [self->_controller applyRestoredSettings];
            [self->_shortcuts invalidatePhrases];
            if (self->_modes.typingOptions & QPDirectPhrases) [self->_shortcuts preparePhrases];
            [self changePage:nil];
            self->_message.stringValue = [self->_engine loadVocabulary:self->_vocabulary error:&failure] ?
                @"已恢复备份，下一次输入时生效。" : failure.localizedDescription ?: @"需重新加载词库。";
        }];
    }];
}

- (void)general {
    [self heading:@"输入习惯" subtitle:@"在这里调整常用功能。修改自动保存在本机，不会上传输入内容。"];
    label(_page,@"中英文",NSMakeRect(34,302,310,24),15,YES);
    check(_page,@"轻点 Shift 切换中英文",34,263,_modes.tapEnabled,self,@selector(tap:));
    check(_page,@"在菜单栏显示输入状态",34,226,_modes.showStatus,self,@selector(status:));
    check(_page,@"按应用记住中英文",34,189,_modes.remember,self,@selector(remember:));
    NSButton *restore = check(_page,@"从 ABC 自动切回字在",54,157,
        _modes.remember && _modes.restoreFromABC,self,@selector(restoreFromABC:));
    [restore setFrameSize:NSMakeSize(310,24)];
    restore.enabled = _modes.remember;
    restore.toolTip = @"回到已记住中文模式的应用时生效。关闭后只记忆字在内部的中英文状态。";
    label(_page,@"选词与学习",NSMakeRect(380,302,320,24),15,YES);
    NSMenu *menu = [_controller menu];
    NSInteger y = 263;
    for (NSString *name in @[@"toggleSmart:",@"toggleCorrections:",@"toggleEnglish:",@"togglePredictions:",
                              @"toggleLearning:",@"toggleHistory:"]) {
        NSInteger i = [menu indexOfItemWithTarget:_controller andAction:NSSelectorFromString(name)];
        if (i < 0) continue;
        NSMenuItem *item = [menu itemAtIndex:i];
        BOOL learning = [name isEqual:@"toggleLearning:"];
        NSButton *b = check(_page,learning ? @"本机学习" : item.title,380,y,
            learning ? !_learning.paused : item.state == NSControlStateValueOn,self,@selector(option:));
        b.identifier = name;
        b.enabled = !learning || _learning != nil;
        y -= 37;
    }
    [self typingOption:QPDirectPhrases title:@"直接输入缩写显示快捷短语" x:34 y:120];
    label(_page,@"快捷操作",NSMakeRect(34,83,310,24),15,YES);
    label(_page,@"回车保留原字母，Esc 取消拼音。\nTab 逐字选词，Shift + Tab 整句改字。\n启用 Tab 翻页后，多行候选优先翻页。",
        NSMakeRect(34,13,330,64),13,NO);
}

- (void)option:(NSButton *)sender {
    [NSApp sendAction:NSSelectorFromString(sender.identifier) to:_controller from:sender];
    [self changePage:nil];
}
- (void)tap:(NSButton *)b { _modes.tapEnabled = b.state == NSControlStateValueOn; }
- (void)status:(NSButton *)b { _modes.showStatus = b.state == NSControlStateValueOn; }
- (void)remember:(NSButton *)b {
    _modes.remember = b.state == NSControlStateValueOn;
    [self changePage:nil];
}
- (void)restoreFromABC:(NSButton *)b { _modes.restoreFromABC = b.state == NSControlStateValueOn; }

- (void)spellingOptions {
    [self heading:@"拼音方案" subtitle:@"下一串拼音生效。双拼每两个字母对应一个音节，回车保留按下的原字母。"];
    label(_page,@"输入方案",NSMakeRect(34,302,100,23),14,YES);
    popup(_page,@[@"全拼（默认）",@"小鹤双拼",@"自然码双拼",@"微软双拼"],_modes.spelling,
        NSMakeRect(132,301,174,28),self,@selector(layoutChanged:));
    label(_page,@"「你好」   全拼 nihao    小鹤 nihc    自然码 nihk",NSMakeRect(319,303,285,22),12,NO);
    button(_page,@"键位图…",NSMakeRect(604,298,104,32),self,@selector(showMap:));
    [check(_page,@"快捷选择第二、三项",34,262,_modes.quickPick,self,@selector(quickPick:)) setFrameSize:NSMakeSize(196,24)];
    popup(_page,@[@"分号与斜杠",@"分号与单引号",@"左右方括号"],
          _modes.typingOptions & QPBracketPick ? 2 : _modes.typingOptions & QPQuotePick ? 1 : 0,
          NSMakeRect(219,260,159,28),self,@selector(pickKeys:));
    [self typingOption:QPParallelPinyin title:@"双拼时也显示全拼整词" x:400 y:262];
    label(_page,@"快捷选词优先于分音和翻页。微软双拼中，能组成 ing 的分号优先用于拼写。",
        NSMakeRect(34,223,665,26),12,NO);
    label(_page,@"补充模糊音候选",NSMakeRect(34,199,300,24),15,YES);
    NSArray *pairs = @[@"z / zh",@"c / ch",@"s / sh",@"an / ang",@"en / eng",@"in / ing",@"n / l",@"r / l",@"f / h"];
    for (NSInteger i = 0; i < QPFuzzyCount; ++i) {
        NSButton *b = check(_page,pairs[i],34+220*(i%3),162-34*(i/3),
            (_modes.fuzzySounds & (1<<i)) != 0,self,@selector(fuzzyChanged:));
        [b setFrameSize:NSMakeSize(200,24)];
        b.tag = 1<<i;
    }
    label(_page,@"为完整读音补充相近词，保留原首选。常规页的「拼音纠错」独立生效，关闭纠错可单独使用所选音组。",
        NSMakeRect(34,20,665,48),13,NO);
}
- (void)showMap:(id)sender {
    (void)sender;
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"双拼键位图";
    alert.informativeText = @"每格上方为按键，下方为韵母。声母 zh、ch、sh 分别用 V、I、U。零声母示例：a → aa，an → an，ang → ah。";
    NSView *chart = [[NSView alloc] initWithFrame:NSMakeRect(0,0,646,350)];
    NSArray *rows = @[@"QWERTYUIOP",@"ASDFGHJKL",@"ZXCVBNM"];
    NSArray *maps = @[
        @"iu ei e uan ue/üe un u i o/uo ie a ong/iong ai en eng ang an ing/uai iang/uang ou ia/ua ao ui/ü in iao ian",
        @"iu ia/ua e uan ue/üe ing/uai u i o/uo un a ong/iong iang/uang en eng ang an ao ai ei ie iao ui/ü ou in ian"];
    BOOL ms = _modes.spelling == QPMSPinyin;
    if (ms) {
        alert.informativeText = @"微软双拼用 O 作为零声母，例如 an → oj，er → or。zh、ch、sh 用 V、I、U。";
        rows = @[@"QWERTYUIOP",@"ASDFGHJKL;",@"ZXCVBNM"];
        maps = @[@"iu ia/ua e uan/er ue/üe ü/uai u i o/uo un a ong/iong iang/uang en eng ang an ao ai ing ei ie iao ui/üe ou in ian"];
        chart.frame = NSMakeRect(0,0,646,172);
    }
    for (NSInteger scheme=0; scheme<(NSInteger)maps.count; ++scheme) {
        CGFloat y = NSHeight(chart.frame)-26-178*scheme;
        label(chart,ms ? @"微软双拼" : scheme ? @"自然码" : @"小鹤",NSMakeRect(4,y,180,23),14,YES);
        NSArray *sounds = [maps[scheme] componentsSeparatedByString:@" "];
        NSUInteger index = 0;
        for (NSInteger row=0; row<3; ++row) {
            NSString *keys = rows[row];
            for (NSUInteger i=0; i<keys.length; ++i) {
                CGFloat x = (646 - keys.length*64)/2.0 + i*64;
                NSBox *box = [[NSBox alloc] initWithFrame:NSMakeRect(x,y-46*(row+1),62,43)];
                box.boxType = NSBoxCustom;
                box.cornerRadius = 6;
                box.borderColor = NSColor.separatorColor;
                box.fillColor = NSColor.controlBackgroundColor;
                [chart addSubview:box];
                NSString *key = [keys substringWithRange:NSMakeRange(i,1)];
                label(chart,key,NSMakeRect(x,y-46*(row+1)+20,62,19),13,YES).alignment = NSTextAlignmentCenter;
                label(chart,sounds[index++],NSMakeRect(x,y-46*(row+1)+2,62,18),10.5,NO).alignment = NSTextAlignmentCenter;
            }
        }
    }
    alert.accessoryView = chart;
    [alert addButtonWithTitle:@"完成"];
    [alert beginSheetModalForWindow:self.window completionHandler:nil];
}
- (void)layoutChanged:(NSPopUpButton *)b { _modes.spelling = b.indexOfSelectedItem; }
- (void)pickKeys:(NSPopUpButton *)picker {
    NSUInteger mask = _modes.typingOptions & ~(QPQuotePick | QPBracketPick);
    _modes.typingOptions = mask | (picker.indexOfSelectedItem == 1 ? QPQuotePick :
        picker.indexOfSelectedItem == 2 ? QPBracketPick : 0);
}
- (void)quickPick:(NSButton *)b { _modes.quickPick = b.state == NSControlStateValueOn; }
- (void)fuzzyChanged:(NSButton *)b {
    if (b.state == NSControlStateValueOn) _modes.fuzzySounds |= b.tag;
    else _modes.fuzzySounds &= ~b.tag;
}

- (void)displayOptions {
    [self heading:@"候选显示" subtitle:@"预览会随设置变化。正在输入的拼音保留原来的布局，下一串拼音使用新设置。"];
    label(_page,@"候选数量",NSMakeRect(34,301,90,23),13,YES);
    _columns = popup(_page,@[@"5 个",@"7 个",@"8 个"],_modes.candidateCount == 5 ? 0 : _modes.candidateCount == 7 ? 1 : 2,
                     NSMakeRect(118,299,110,29),self,@selector(changePreview:));
    label(_page,@"字号",NSMakeRect(281,301,55,23),13,YES);
    _fontSlider = [NSSlider sliderWithValue:_modes.candidateFontSize minValue:13 maxValue:24
                                   target:self action:@selector(changePreview:)];
    _fontSlider.frame = NSMakeRect(328,300,220,26);
    _fontSlider.continuous = YES;
    [_fontSlider setAccessibilityLabel:@"候选字号"];
    [_page addSubview:_fontSlider];
    _sizeLabel = label(_page,@"",NSMakeRect(565,301,58,23),13,NO);
    button(_page,@"还原",NSMakeRect(625,296,80,32),self,@selector(resetPreview:));
    _preview = [[CandidateStrip alloc] initWithFrame:NSZeroRect];
    [_page addSubview:_preview];
    _vertical = [self typingOption:QPVertical title:@"竖排候选" x:34 y:155];
    NSButton *edit = [self typingOption:QPEditPinyin title:@"左右键移动拼音光标" x:376 y:155];
    NSMutableArray *controls = [NSMutableArray arrayWithObjects:_vertical,edit,nil];
    _sample = [[Session alloc] initWithEngine:_engine];
    [_sample restoreRaw:@"shi"];
    NSArray *titles = @[@"逗号和句号",@"中括号 [ 和 ]",@"上下方向键直接切行",@"Shift + Tab 和 Tab"];
    for (NSInteger i = 0; i < 4; ++i) {
        NSButton *b = check(_page,titles[i],34+342*(i%2),120-34*(i/2),(_modes.pagingKeys & (1<<i))!=0,self,@selector(paging:));
        b.tag = 1<<i;
        if (b.tag == QPPageCommaPeriod)
            b.toolTip = @"句号向后翻页。逗号在第一页确认候选并输入标点，在后续页向前翻页。";
        [controls addObject:b];
    }
    _displayButtons = controls;
    _displayHint = label(_page,@"开启拼音光标后，可用数字选词，减号和等号翻页。",NSZeroRect,13,NO);
    [self changePreview:nil];
}
- (void)paging:(NSButton *)sender {
    if (sender.state == NSControlStateValueOn) _modes.pagingKeys |= sender.tag;
    else _modes.pagingKeys &= ~sender.tag;
    [self changePreview:nil];
}
- (void)resetPreview:(id)sender {
    (void)sender;
    _vertical.state = NSControlStateValueOff;
    _modes.typingOptions &= ~QPVertical;
    _fontSlider.integerValue = 16;
    [_columns selectItemAtIndex:2];
    [self changePreview:_columns];
}
- (void)changePreview:(id)sender {
    if (sender) {
        _modes.candidateCount = [@[@5,@7,@8][_columns.indexOfSelectedItem] integerValue];
        _modes.candidateFontSize = lround(_fontSlider.doubleValue);
    }
    _sample.typingOptions = _modes.typingOptions;
    _sample.candidateCount = _modes.candidateCount;
    _sample.candidateFontSize = _modes.candidateFontSize;
    _sizeLabel.stringValue = [NSString stringWithFormat:@"%ld pt",(long)_sample.candidateFontSize];
    NSRect r = [_preview prepare:_sample inFrame:NSMakeRect(0,0,670,100) near:NSZeroRect];
    BOOL vertical = _sample.vertical;
    for (NSUInteger i=0; i<_displayButtons.count; ++i) {
        NSPoint origin = vertical ? NSMakePoint(34,246-34*i) : NSMakePoint(34+342*(i%2),155-34*(i/2));
        [_displayButtons[i] setFrameOrigin:origin];
    }
    _displayHint.frame = NSMakeRect(34,14,vertical ? 380 : 670,51);
    if (vertical)
        _displayHint.stringValue = @"竖排时开启上下键切行可按页翻，关闭则逐项移动。减号和等号始终可以翻页。";
    else if (_modes.pagingKeys & QPPageCommaPeriod)
        _displayHint.stringValue = @"有多页候选时，句号翻到下一页。逗号在第一页确认候选并输入标点，在其他页翻回上一页。";
    else
        _displayHint.stringValue = @"开启拼音光标后，可用数字选词，减号和等号翻页。";
    CGFloat scale = vertical ? MIN(1.0,270 / r.size.height) : 1;
    _preview.frame = NSMakeRect(vertical ? 495 : 34,vertical ? 284-r.size.height*scale : 222-r.size.height/2,
                                r.size.width*scale,r.size.height*scale);
    _preview.bounds = NSMakeRect(0,0,r.size.width,r.size.height);
    _preview.needsDisplay = YES;
}

- (void)punctuationOptions {
    [self heading:@"语言与标点" subtitle:@"中文输入和标点可以单独设置。英文直输保持原始按键。"];
    check(_page,@"中文输入时默认用英文标点",34,304,_modes.englishPunctuation,self,@selector(englishMarks:));
    check(_page,@"用 Control + 句号切换中英文标点",34,264,_modes.punctuationShortcut,self,@selector(shortcut:));
    label(_page,@"仅在中文空闲时生效。有应用例外时只修改该应用，否则修改全局设置。",NSMakeRect(54,228,644,32),12,NO);
    check(_page,@"自动配对中文引号和括号",34,197,_modes.pairPunctuation,self,@selector(pair:));
    label(_page,@"先打左符号，再输入拼音，选词后整对上屏。Esc 取消，终端中不启用。",NSMakeRect(54,160,644,32),12,NO);
    [self typingOption:QPSmartASCII title:@"自动识别邮箱和网址" x:376 y:304];
    [self typingOption:QPAutoSpace title:@"中英文连续上屏时加空格" x:376 y:264];
    [self typingOption:QPCornerQuotes title:@"直角引号「」和『』" x:376 y:197];
    label(_page,@"网址支持 www. 和 https:// 开头。其他英文串可先按反引号，回车或空格确认。",NSMakeRect(34,15,670,32),12,NO);
    [self typingOption:QPTraditional title:@"繁体候选与输出" x:34 y:334];
    [self typingOption:QPWideASCII title:@"全角字母、数字和符号" x:376 y:334];
    _application = _modes.application;
    if (!_application.length) {
        label(_page,@"要设置应用例外，请在目标应用中打开字在设置。",NSMakeRect(34,86,648,24),13,NO);
        return;
    }
    label(_page,[@"当前应用  ·  " stringByAppendingString:_application],NSMakeRect(34,118,670,26),14,YES);
    popup(_page,@[@"跟随全局语言设置",@"记住上次的中英文",@"进入时用中文",@"进入时用英文"],
          _modes.appLanguage,NSMakeRect(32,67,284,30),self,@selector(language:));
    popup(_page,@[@"跟随全局标点设置",@"中文标点 ，。！？",@"英文标点 ,.!?"],
          _modes.appPunctuation,NSMakeRect(364,67,284,30),self,@selector(marks:));
}
- (void)englishMarks:(NSButton *)b { _modes.englishPunctuation = b.state == NSControlStateValueOn; }
- (void)shortcut:(NSButton *)b { _modes.punctuationShortcut = b.state == NSControlStateValueOn; }
- (void)pair:(NSButton *)b { _modes.pairPunctuation = b.state == NSControlStateValueOn; }
- (void)language:(NSPopUpButton *)b {
    if ([_application isEqual:_modes.application]) _modes.appLanguage = b.indexOfSelectedItem;
    else [self changePage:nil];
}
- (void)marks:(NSPopUpButton *)b {
    if ([_application isEqual:_modes.application]) _modes.appPunctuation = b.indexOfSelectedItem;
    else [self changePage:nil];
}

- (void)showVocabularyGuide:(id)sender {
    (void)sender;
    [self.window beginSheet:[QPVocabularyGuide new] completionHandler:nil];
}

- (NSButton *)actionButton:(NSString *)title x:(CGFloat)x y:(CGFloat)y width:(CGFloat)width action:(SEL)action {
    NSButton *b = button(_page,title,NSMakeRect(x,y,width,34),self,action);
    b.bordered = NO;
    b.font = [NSFont systemFontOfSize:15];
    b.contentTintColor = NSColor.secondaryLabelColor;
    return b;
}

- (void)updateGroups {
    if (!_source) return;
    NSArray *groups = _entries.groups;
    if (_group && ![groups containsObject:_group]) _group = nil;
    [_source removeAllItems];
    [_source addItemsWithTitles:@[@"扩展词库",@"学习与置顶"]];
    for (NSString *name in groups) {
        NSString *prefix = [_entries enabledGroup:name] ? @"分组 · " : @"已停用 · ";
        [_source addItemWithTitle:[prefix stringByAppendingString:name]];
    }
    [_source selectItemAtIndex:_group ? [groups indexOfObject:_group]+2 : _learned ? 1 : 0];
    _toggleGroup.hidden = _dropGroup.hidden = !_group;
    _toggleGroup.title = _group && [_entries enabledGroup:_group] ? @"停用组" : @"启用组";
}

- (void)library {
    BOOL phrases = _selectedPage == PhrasesPage;
    BOOL manual = !_learned || phrases;
    label(_page,phrases ? @"快捷短语" : @"本机词库",NSMakeRect(26,545,360,36),23,YES);
    _message = label(_page,@"",NSMakeRect(26,65,690,24),12,NO);
    _message.lineBreakMode = NSLineBreakByTruncatingTail;
    if (manual && !phrases)
        [self actionButton:@"格式与模板…" x:591 y:545 width:129 action:@selector(showVocabularyGuide:)];
    if (phrases) label(_page,@"分号加缩写可选用短语",NSMakeRect(481,548,232,26),13,NO).alignment = NSTextAlignmentRight;
    if (!phrases) {
        _source = popup(_page,@[@"扩展词库",@"学习与置顶"],_learned,NSMakeRect(26,491,139,35),self,@selector(source:));
        _source.bordered = NO;
        _source.font = [NSFont systemFontOfSize:15];
        _source.wantsLayer = YES;
        _source.layer.cornerRadius = 11;
        _source.layer.backgroundColor = [NSColor colorWithWhite:.55 alpha:.10].CGColor;
        [_source setAccessibilityLabel:@"词库来源"];
    }
    CGFloat left = phrases ? 26 : 177;
    NSRect searchFrame = NSMakeRect(left,491,(manual ? 505 : 662)-left,35);
    NSBox *background = [[NSBox alloc] initWithFrame:searchFrame];
    background.boxType = NSBoxCustom;
    background.borderWidth = 0;
    background.cornerRadius = 12;
    background.fillColor = [NSColor colorWithWhite:.55 alpha:.10];
    [_page addSubview:background];
    _search = [[NSSearchField alloc] initWithFrame:NSInsetRect(searchFrame,4,6)];
    _search.placeholderString = phrases ? @"搜索缩写或短语" : @"搜索拼音或词语";
    _search.controlSize = NSControlSizeLarge;
    _search.font = [NSFont systemFontOfSize:15];
    _search.bordered = NO;
    _search.bezeled = NO;
    _search.drawsBackground = NO;
    _search.placeholderAttributedString = [[NSAttributedString alloc] initWithString:_search.placeholderString
        attributes:@{NSForegroundColorAttributeName:NSColor.secondaryLabelColor,
                     NSFontAttributeName:[NSFont systemFontOfSize:15]}];
    _search.delegate = self;
    [_page addSubview:_search];
    NSButton *reload = [self actionButton:@"重新加载" x:manual ? 514 : 670 y:491 width:40 action:@selector(changePage:)];
    reload.image = [NSImage imageWithSystemSymbolName:@"arrow.clockwise" accessibilityDescription:@"重新加载"];
    reload.imagePosition = NSImageOnly;
    reload.toolTip = @"重新加载";
    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(26,91,688,334)];
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;
    scroll.borderType = NSNoBorder;
    _table = [[NSTableView alloc] initWithFrame:scroll.bounds];
    NSArray *titles = phrases ? @[@"缩写",@"内容",@"位置"] : @[@"拼音",@"词语",manual ? @"权重" : @"偏好"];
    _table.headerView = nil;
    _table.allowsColumnReordering = NO;
    _table.allowsColumnResizing = NO;
    _table.style = NSTableViewStylePlain;
    _table.intercellSpacing = NSMakeSize(0,0);
    CGFloat x = 26;
    for (NSInteger i=0;i<3;++i) {
        NSInteger field = manual && !phrases && i < 2 ? 1-i : i;
        NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:@(field).stringValue];
        col.title = titles[field];
        col.width = i==0 ? (phrases ? 140 : 246) : i==1 ? (phrases ? 405 : 299) : 121;
        label(_page,col.title,NSMakeRect(x+6,430,col.width-8,27),15,NO);
        x += col.width;
        [_table addTableColumn:col];
    }
    _table.rowHeight = 34;
    _table.backgroundColor = NSColor.textBackgroundColor;
    _table.delegate = self;
    _table.dataSource = self;
    _table.target = self;
    if (manual) _table.doubleAction = @selector(edit:);
    scroll.documentView = _table;
    [_page addSubview:scroll];
    for (NSNumber *y in @[@428,@62]) {
        NSBox *rule = [[NSBox alloc] initWithFrame:NSMakeRect(26,y.integerValue,688,1)];
        rule.boxType = NSBoxSeparator;
        [_page addSubview:rule];
    }
    _emptyTitle = label(_page,@"",NSMakeRect(26,254,688,33),20,YES);
    _emptyTitle.textColor = NSColor.secondaryLabelColor;
    _emptyHelp = label(_page,@"",NSMakeRect(26,219,688,28),15,NO);
    _emptyTitle.alignment = _emptyHelp.alignment = NSTextAlignmentCenter;
    if (manual) {
        _entries = [[QPUserEntries alloc] initWithFile:phrases ? _shortcuts.file : _vocabulary phrases:phrases engine:_engine];
        NSError *error = nil;
        if (![_entries reload:&error] || (!phrases && ![_engine loadVocabularyText:_entries.snapshot error:&error])) {
            _entries = nil;
            _message.stringValue = error.localizedDescription ?: @"无法打开文件。";
            return;
        }
        if (phrases) [_shortcuts invalidatePhrases];
        NSButton *add = [self actionButton:@"新增" x:631 y:491 width:83 action:@selector(add:)];
        add.wantsLayer = YES;
        add.layer.backgroundColor = [NSColor colorWithSRGBRed:.89 green:.96 blue:.49 alpha:1].CGColor;
        add.layer.cornerRadius = 11;
        add.attributedTitle = [[NSAttributedString alloc] initWithString:@"新增" attributes:@{
            NSFontAttributeName:[NSFont systemFontOfSize:16 weight:NSFontWeightSemibold],
            NSForegroundColorAttributeName:NSColor.blackColor}];
        add.image = [NSImage imageWithSystemSymbolName:@"plus" accessibilityDescription:nil];
        add.imagePosition = NSImageLeft;
        add.contentTintColor = NSColor.blackColor;
        _edit = [self actionButton:@"编辑" x:22 y:21 width:50 action:@selector(edit:)];
        _undoImport = [self actionButton:@"撤销导入" x:581 y:21 width:80 action:@selector(undoImport:)];
        _undoImport.enabled = NO;
        _importButton = [self actionButton:@"导入" x:560 y:491 width:57 action:@selector(importFile:)];
        [self actionButton:@"导出" x:669 y:21 width:48 action:@selector(exportFile:)];
        if (!phrases) {
            _toggleGroup = [self actionButton:@"停用组" x:228 y:21 width:76 action:@selector(changeGroup:)];
            _dropGroup = [self actionButton:@"删除组" x:314 y:21 width:76 action:@selector(changeGroup:)];
        }
        __weak QPSettings *owner = self;
        [(QPLibraryView *)_page setReceiveFile:^(NSURL *url) { [owner previewURL:url]; }];
        [_page registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    }
    _pin = [self actionButton:@"置顶" x:manual ? 78 : 20 y:21 width:manual ? 50 : 82 action:@selector(pin:)];
    _remove = [self actionButton:@"删除" x:manual ? 134 : 110 y:21 width:50 action:@selector(remove:)];
    [self updateGroups];
    [self filter];
}

- (void)source:(NSPopUpButton *)button {
    NSInteger index = button.indexOfSelectedItem;
    _learned = index == 1;
    _group = index >= 2 ? _entries.groups[index-2] : nil;
    [self changePage:nil];
}

- (void)changeGroup:(NSButton *)sender {
    if (!_group) return;
    BOOL remove = sender == _dropGroup;
    NSString *contents = [_entries changingGroup:_group remove:remove];
    if (!remove) { [self saveGroup:contents]; return; }
    NSAlert *alert = [NSAlert new];
    alert.messageText = [NSString stringWithFormat:@"删除分组「%@」及其中的全部词语？",_group];
    alert.informativeText = @"其他分组和未分组的词语会保留。";
    [alert addButtonWithTitle:@"取消"];
    [alert addButtonWithTitle:@"删除"];
    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        if (response == NSAlertSecondButtonReturn) [self saveGroup:contents];
    }];
}

- (void)saveGroup:(NSString *)contents {
    NSError *error = nil;
    if (![self store:contents error:&error]) _message.stringValue = error.localizedDescription ?: @"分组操作未保存。";
}
- (void)controlTextDidChange:(NSNotification *)note {
    if (note.object == _search) { [self filter]; return; }
    if (!_word) return;
    _error.stringValue = @"";
    if (note.object == _code) _manualPinyin = _code.stringValue.length != 0;
    if (note.object == _word && !_manualPinyin && ![(NSTextView *)_word.currentEditor hasMarkedText])
        [self fillPinyin:nil];
}
- (void)controlTextDidEndEditing:(NSNotification *)note {
    if (note.object == _word && !_manualPinyin) [self fillPinyin:nil];
}
- (void)fillPinyin:(id)sender {
    (void)sender;
    _manualPinyin = NO;
    _error.stringValue = @"";
    NSString *word = [_word.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    _code.stringValue = [QPUserEntries suggestedPinyinForWord:word] ?: @"";
    if (sender && !_code.stringValue.length)
        _error.stringValue = word.length ? @"无法识别读音，请检查词语或手动填写拼音。" : @"请先填写词语。";
}
- (void)filter {
    NSString *query = _search.stringValue;
    if (_entries) {
        BOOL vocabulary = !_entries.phrases;
        NSString *letters = query.lowercaseString;
        NSIndexSet *visible = [_entries.rows indexesOfObjectsPassingTest:^BOOL(NSArray *row, NSUInteger index, BOOL *stop) {
            (void)stop;
            if (self->_group && ![[self->_entries groupForRow:index] isEqual:self->_group]) return NO;
            if (!query.length || [row[0] localizedCaseInsensitiveContainsString:query] ||
                   [row[1] localizedCaseInsensitiveContainsString:query] ||
                   [[row[0] stringByReplacingOccurrencesOfString:@" " withString:@""] localizedCaseInsensitiveContainsString:query]) return YES;
            if (!vocabulary || letters.length != [row[1] length]) return NO;
            NSUInteger i = 0;
            for (NSString *part in [row[0] componentsSeparatedByString:@" "])
                if ([part characterAtIndex:0] != [letters characterAtIndex:i++]) return NO;
            return YES;
        }];
        _rows = [_entries.rows objectsAtIndexes:visible];
    } else _rows = [_learning managedWordsMatching:query];
    [_table deselectAll:nil];
    [_table reloadData];
    [self updateButtons];
    _emptyTitle.hidden = _emptyHelp.hidden = _rows.count > 0;
    _emptyTitle.stringValue = query.length ? @"没有匹配的条目" :
        !_entries ? @"暂无学习记录" : _entries.phrases ? @"暂无短语" : @"暂无词条";
    _emptyHelp.stringValue = query.length ? @"试试其他关键词。" : !_entries ? @"仅在本机保留已确认的词语。" :
        _entries.phrases ? @"可拖入 TXT 或系统文本替换文件。" : @"可直接拖入 TXT、CSV 或 TSV 文件。";
    _message.stringValue = !_entries && _learning.paused ? @"已暂停学习。恢复本机学习后可管理偏好。" :
        _rows.count ? [NSString stringWithFormat:@"显示 %lu 条",(unsigned long)_rows.count] : @"";
}
- (NSInteger)numberOfRowsInTableView:(NSTableView *)tv { (void)tv; return _rows.count; }
- (NSInteger)positionOf:(NSArray *)row {
    NSInteger count = 0;
    for (NSArray *entry in _entries.rows) {
        if ([entry[0] isEqual:row[0]]) ++count;
        if (entry == row) break;
    }
    return count;
}
- (id)tableView:(NSTableView *)tv objectValueForTableColumn:(NSTableColumn *)col row:(NSInteger)i {
    (void)tv;
    NSArray *row = _rows[i];
    NSInteger field = col.identifier.integerValue;
    if (field == 2) {
        if (_entries.phrases) return @([self positionOf:row]);
        if (!_entries) return [row[2] integerValue] > 0 ? @"置顶" : [row[2] integerValue] < 0 ? @"降序" : @"自动";
    }
    return [row[field] stringByReplacingOccurrencesOfString:@"\n" withString:@" ↵ "];
}
- (NSArray *)selection {
    NSInteger row = _table.selectedRow;
    return row >= 0 && row < (NSInteger)_rows.count ? _rows[row] : nil;
}
- (void)tableViewSelectionDidChange:(NSNotification *)note {
    (void)note;
    [self updateButtons];
}
- (void)updateButtons {
    NSArray *row = self.selection;
    _edit.enabled = row != nil;
    _remove.enabled = _pin.enabled = row && (_entries || !_learning.paused);
    _pin.title = !_entries && [row[2] integerValue] ? @"恢复默认" : @"置顶";
}
- (void)addText:(NSString *)text abbreviation:(NSString *)code asPhrase:(BOOL)phrase
           from:(QingInputController *)controller {
    if (self.window.attachedSheet) { NSBeep(); return; }
    _learned = NO;
    _group = nil;
    _selectedPage = phrase ? PhrasesPage : VocabularyPage;
    [self presentFrom:controller];
    if (!_entries) return;
    [self showEditor:nil];
    if (phrase) {
        _text.string = text;
        if (code.length <= 24 && [code rangeOfCharacterFromSet:
            [NSCharacterSet characterSetWithRange:NSMakeRange('a',26)].invertedSet].location == NSNotFound)
            _code.stringValue = code;
    } else {
        _word.stringValue = text;
        [self fillPinyin:nil];
    }
}
- (void)add:(id)sender { (void)sender; [self showEditor:nil]; }
- (void)edit:(id)sender {
    (void)sender;
    if (self.selection) [self showEditor:self.selection];
}
- (void)showEditor:(NSArray *)row {
    _index = row ? (NSInteger)[_entries.rows indexOfObjectIdenticalTo:row] : -1;
    _sheet = [[QPSettingsWindow alloc] initWithContentRect:NSMakeRect(0,0,500,366)
        styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
    _sheet.releasedWhenClosed = NO;
    NSView *page = _sheet.contentView;
    BOOL phrase = _entries.phrases;
    label(page,phrase ? @"快捷短语" : @"扩展词条",NSMakeRect(24,315,450,30),19,YES);
    if (!phrase) {
        label(page,@"词语",NSMakeRect(24,275,452,23),13,YES);
        _word = [[NSTextField alloc] initWithFrame:NSMakeRect(24,243,452,28)];
        _word.placeholderString = @"输入汉字，例如「输入法」";
        _word.stringValue = row ? row[1] : @"";
        _word.delegate = self;
        [page addSubview:_word];
        label(page,@"拼音",NSMakeRect(24,196,326,23),13,YES);
        button(page,@"自动填写",NSMakeRect(378,193,102,30),self,@selector(fillPinyin:));
    } else label(page,@"缩写（不含分号）",NSMakeRect(24,278,320,23),13,YES);
    _code = [[NSTextField alloc] initWithFrame:NSMakeRect(24,phrase ? 247 : 162,phrase ? 320 : 452,28)];
    _code.placeholderString = phrase ? @"例如 hf" : @"自动生成，也可以输入 shurufa 或 srf";
    _code.stringValue = row ? row[0] : @"";
    [page addSubview:_code];
    if (!phrase) {
        _manualPinyin = row && ![row[0] isEqual:[QPUserEntries suggestedPinyinForWord:row[1]]];
        _code.delegate = self;
        _word.nextKeyView = _code;
        label(page,@"全拼和简拼都能选词。多音字可手动修改，如「银行」填 yin hang。",
              NSMakeRect(24,108,452,40),12,NO);
    } else {
        label(page,@"候选位置",NSMakeRect(366,278,110,23),13,YES);
        _position = [[NSTextField alloc] initWithFrame:NSMakeRect(366,247,110,28)];
        _position.integerValue = row ? [self positionOf:row] : 1;
        [page addSubview:_position];
        label(page,@"内容支持 {{日期}}、{{时间}}、{{星期}}、{{中文日期}}",NSMakeRect(24,207,450,23),13,YES);
        NSScrollView *scroll = [NSTextView scrollableTextView];
        scroll.frame = NSMakeRect(24,108,452,95);
        scroll.borderType = NSBezelBorder;
        _text = scroll.documentView;
        _text.richText = NO;
        _text.allowsUndo = YES;
        _text.automaticQuoteSubstitutionEnabled = NO;
        _text.automaticTextReplacementEnabled = NO;
        _text.font = [NSFont systemFontOfSize:14];
        _text.textContainerInset = NSMakeSize(4,5);
        _text.string = row ? row[1] : @"";
        [page addSubview:scroll];
    }
    _error = label(page,@"",NSMakeRect(24,59,452,44),12,NO);
    _error.textColor = NSColor.systemRedColor;
    button(page,@"取消",NSMakeRect(286,15,91,34),self,@selector(cancelEdit:)).keyEquivalent = @"\e";
    NSButton *save = button(page,@"保存",NSMakeRect(384,15,96,34),self,@selector(saveEdit:));
    save.bezelColor = NSColor.controlAccentColor;
    _sheet.initialFirstResponder = _word ?: _code;
    [_sheet makeFirstResponder:_sheet.initialFirstResponder];
    [self.window beginSheet:_sheet completionHandler:nil];
}
- (void)cancelEdit:(id)sender {
    (void)sender;
    [self.window endSheet:_sheet];
    _sheet = nil;
    _word = nil;
    _code = nil;
    _position = nil;
    _text = nil;
    _error = nil;
}
- (void)saveEdit:(id)sender {
    (void)sender;
    if (![_sheet makeFirstResponder:nil]) return;
    if (_position && ![_position.stringValue isEqual:[@(_position.integerValue) stringValue]]) {
        _error.stringValue = @"请输入从 1 开始的候选位置。";
        return;
    }
    NSError *error = nil;
    NSString *contents = [_entries editingRow:_index code:_code.stringValue text:_word ? _word.stringValue : _text.string
        position:_position.integerValue error:&error];
    if (contents && _group && _index < 0)
        contents = [_entries addingLastRow:contents toGroup:_group];
    if (!contents || ![self store:contents error:&error]) {
        _error.stringValue = error.localizedDescription ?: @"保存失败。";
        return;
    }
    [self cancelEdit:nil];
}
- (BOOL)store:(NSString *)contents error:(NSError **)error {
    if (![_entries save:contents error:error]) return NO;
    _beforeImport = nil;
    _undoImport.enabled = NO;
    if (_entries.phrases) [_shortcuts invalidatePhrases];
    else if (![_engine loadVocabularyText:_entries.snapshot error:error]) return NO;
    _search.stringValue = @"";
    [self updateGroups];
    [self filter];
    _message.stringValue = _group && ![_entries enabledGroup:_group] ?
        @"已保存到停用的分组。启用后可在候选中使用。" : @"已保存，下一次输入时生效。";
    return YES;
}
- (void)preference:(WordPreference)pref row:(NSArray *)row {
    if ([_learning setPreference:pref code:row[0] word:row[1]]) [self filter];
    else _message.stringValue = @"未更新偏好，请检查学习是否暂停。";
}
- (void)pin:(id)sender {
    (void)sender;
    NSArray *row = self.selection;
    if (!row) return;
    if (!_entries) {
        [self preference:[row[2] integerValue] ? WordDefault : WordPin row:row];
        return;
    }
    NSError *error = nil;
    NSString *contents = [_entries editingRow:[_entries.rows indexOfObjectIdenticalTo:row]
        code:row[0] text:row[1] position:1 error:&error];
    if (!contents || ![self store:contents error:&error]) _message.stringValue = error.localizedDescription ?: @"置顶失败。";
}
- (void)remove:(id)sender {
    (void)sender;
    NSArray *row = self.selection;
    if (!row) return;
    NSAlert *alert = [NSAlert new];
    alert.messageText = _entries ? @"删除选中的条目？" : @"删除这条学习记录和偏好？";
    alert.informativeText = @"此操作无法撤销，不会删除基础词库中的词。";
    [alert addButtonWithTitle:@"取消"];
    [alert addButtonWithTitle:@"删除"];
    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        if (response != NSAlertSecondButtonReturn) return;
        if (!self->_entries) { [self preference:WordForget row:row]; return; }
        NSError *error = nil;
        NSString *result = [self->_entries removingRow:[self->_entries.rows indexOfObjectIdenticalTo:row]];
        if (![self store:result error:&error]) self->_message.stringValue = error.localizedDescription ?: @"删除失败。";
    }];
}
- (void)undoImport:(id)sender {
    (void)sender;
    if (!_beforeImport) return;
    NSError *error = nil;
    if ([self store:_beforeImport error:&error]) _message.stringValue = @"已恢复导入前的内容。";
    else _message.stringValue = error.localizedDescription ?: @"撤销失败。";
}

- (void)confirmImport:(QPImportPreview *)preview {
    if (!preview.added) {
        _message.stringValue = [NSString stringWithFormat:@"没有新条目。重复 %lu 条，不支持 %lu 条。%@",
            (unsigned long)preview.duplicates,(unsigned long)preview.invalid,preview.details];
        return;
    }
    QPUserEntries *target = _entries;
    NSString *before = target.snapshot;
    NSAlert *alert = [NSAlert new];
    alert.messageText = [NSString stringWithFormat:@"%@ · 新增 %lu 条",preview.format,(unsigned long)preview.added];
    alert.informativeText = [NSString stringWithFormat:
        @"重复 %lu 条，不支持 %lu 条。保留原有顺序，仅追加新条目。%@\n\n%@\n\n本页下次修改、重新加载或离开前，可撤销本次导入。",
        (unsigned long)preview.duplicates,(unsigned long)preview.invalid,
        target.phrases ? @"使用分号加缩写触发。" : @"请核对多音字。",preview.details];
    NSTextField *group = nil;
    if (!target.phrases) {
        group = [[NSTextField alloc] initWithFrame:NSMakeRect(0,0,290,27)];
        group.placeholderString = @"新分组名称（选填，最多 32 字）";
        [group setAccessibilityLabel:@"新分组名称"];
        alert.accessoryView = group;
    }
    [alert addButtonWithTitle:@"合并"];
    [alert addButtonWithTitle:@"取消"];
    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        if (response != NSAlertFirstButtonReturn || target != self->_entries || target.snapshot != before) return;
        NSError *failure = nil;
        NSString *name = [group.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSString *merged = name.length ? [target groupingPreview:preview name:name] : preview.contents;
        if (!merged) { self->_message.stringValue = @"分组名称已存在或格式不正确，未导入。"; return; }
        if (![self store:merged error:&failure]) {
            self->_message.stringValue = failure.localizedDescription ?: @"合并失败。";
            return;
        }
        self->_group = name.length ? name : nil;
        [self updateGroups];
        [self filter];
        self->_beforeImport = before;
        self->_undoImport.enabled = YES;
        self->_message.stringValue = [NSString stringWithFormat:@"已导入 %lu 条。离开本页或修改前可撤销。",(unsigned long)preview.added];
    }];
}

- (void)importFile:(NSButton *)sender {
    QPUserEntries *target = _entries;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.message = target.phrases ? @"选择系统文本替换 .plist、带序号的单行短语（hf,1=内容）或字在短语文本。"
        : @"CSV 只需填词语，拼音和权重选填，例如 银行,yin hang。TXT 每行一个词。TSV 用 Tab 分隔词语和拼音，权重选填。";
    [panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse result) {
        if (result != NSModalResponseOK || self->_entries != target) return;
        [self previewURL:panel.URL];
    }];
    (void)sender;
}
- (void)previewURL:(NSURL *)file {
    QPUserEntries *target = _entries;
    NSButton *sender = _importButton;
    if (!target || !sender.enabled) return;
    QPUserEntries *source = [target snapshotForPreview];
    sender.enabled = NO;
    self->_message.stringValue = @"正在本机检查导入内容…";
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
        NSError *error = nil;
        BOOL access = [file startAccessingSecurityScopedResource];
        QPImportPreview *preview = [source previewFile:file error:&error];
        if (access) [file stopAccessingSecurityScopedResource];
        dispatch_async(dispatch_get_main_queue(), ^{
            sender.enabled = YES;
            if (target != self->_entries) return;
            if (self.window.attachedSheet || target.snapshot != source.snapshot) {
                self->_message.stringValue = @"已取消预览，请完成当前操作后重新导入。";
            } else if (!preview) self->_message.stringValue = error.localizedDescription ?: @"无法读取文件。";
            else [self confirmImport:preview];
        });
    });
}
- (void)exportFile:(id)sender {
    (void)sender;
    NSSavePanel *panel = [NSSavePanel savePanel];
    panel.nameFieldStringValue = _entries.phrases ? @"字在短语.txt" : @"字在词库.tsv";
    [panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        if (response != NSModalResponseOK) return;
        NSError *error = nil;
        self->_message.stringValue = [self->_entries exportTo:panel.URL error:&error] ?
            @"已导出，未包含学习记录。" : error.localizedDescription ?: @"导出失败。";
    }];
}
@end
