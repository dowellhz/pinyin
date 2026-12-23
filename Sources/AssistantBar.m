#import "AssistantBar.h"
#import <Carbon/Carbon.h>

@implementation AssistantBar {
    BOOL _clipboard;
    NSString *_instruction, *_writing, *_original;
    NSRange _range;
    BOOL _waiting;
}

- (instancetype)initWithClipboard:(BOOL)clipboard {
    if ((self = [super init])) {
        _clipboard = clipboard;
        [self reload];
    }
    return self;
}

- (NSInteger)pageStart { return _selection / PageSize * PageSize; }

- (void)setLabels:(NSArray<NSString *> *)labels {
    NSMutableArray *items = [NSMutableArray array];
    for (NSString *label in labels) {
        Candidate *item = [Candidate new];
        item.text = label;
        [items addObject:item];
    }
    _selection = 0;
    _items = items;
}

- (void)reload {
    NSString *prefix = _clipboard ? @"剪贴板 → " : @"";
    NSMutableArray *labels = [NSMutableArray arrayWithObjects:
        [prefix stringByAppendingString:@"Codex"],
        [prefix stringByAppendingString:@"Claude"],
        [prefix stringByAppendingString:@"Claude Code"], nil];
    if (!_clipboard && !_instruction) {
        [labels addObjectsFromArray:@[@"续 Codex", @"续 Claude", @"润色", @"翻译", @"摘要",
                                      @"定位报错", @"评审改动", @"补测试", @"先规划", @"解释代码", @"拟回复"]];
    }
    if (_clipboard && !_instruction)
        [labels addObjectsFromArray:@[@"润色", @"翻译", @"摘要", @"拟回复"]];
    [self setLabels:labels];
}
- (void)page:(NSInteger)direction {
    NSInteger start = self.pageStart + (direction > 0 ? PageSize : -PageSize);
    if (start >= 0 && start < (NSInteger)_items.count) _selection = start;
}

- (BOOL)navigate:(NSUInteger)key characters:(NSString *)characters {
    if (key == kVK_LeftArrow || key == kVK_UpArrow) {
        if (_selection > 0) _selection--;
    } else if (key == kVK_RightArrow || key == kVK_DownArrow) {
        if (_selection+1 < (NSInteger)_items.count) _selection++;
    } else if (key == kVK_PageDown || [characters isEqual:@"="]) {
        [self page:1];
    } else if (key == kVK_PageUp || [characters isEqual:@"-"]) {
        [self page:-1];
    } else if ([characters isEqual:@"c"] && !_instruction && !_writing) {
        _clipboard = !_clipboard;
        [self reload];
    } else {
        return NO;
    }
    return YES;
}

- (void)error:(NSString *)message {
    [self setLabels:@[message]];
    _closed = YES;
}

- (void)cancel {
    [_writer cancel];
    _refresh=nil;
    _original=nil;
    _previewText=nil;
    _closed=YES;
}
- (void)finishWriting:(NSInteger)index client:(id<IMKTextInput>)client {
    if (_waiting || index==2) { [self cancel]; _items=@[]; return; }
    if (index==1) {
        NSPasteboard *board=NSPasteboard.generalPasteboard;
        [board clearContents];
        [board setString:_previewText forType:NSPasteboardTypeString];
    } else {
        @try {
            NSRange range=client.selectedRange;
            if (!NSEqualRanges(range,_range) ||
                (_original.length && ![[client attributedSubstringFromRange:range].string isEqual:_original])) {
                [self error:@"选区已变化，未写入"]; return;
            }
            if (_clipboard && range.length) { [self error:@"请先取消选区"]; return; }
            [client insertText:_previewText replacementRange:NSMakeRange(NSNotFound,0)];
        } @catch (NSException *exception) {
            [self error:@"无法写入当前编辑器"]; return;
        }
    }
    _items=@[];
    [self cancel];
}
- (void)startWriting:(NSInteger)index client:(id<IMKTextInput>)client clipboard:(ReadClipboard)readClipboard {
    if (index==2) { [self cancel]; _items=@[]; return; }
    NSString *text=nil;
    @try {
        _range=client.selectedRange;
        if (_clipboard) text=readClipboard();
        else if (_range.location!=NSNotFound && _range.length && _range.length<=4000)
            text=[client attributedSubstringFromRange:_range].string;
    } @catch (NSException *exception) { text=nil; }
    if (text.length>4000 || (!_clipboard && _range.length>4000 && _range.location!=NSNotFound)) {
        [self error:@"文字超过 4000，请缩短后再试"]; return;
    }
    if (!text.length || (!_clipboard && _range.length!=text.length)) {
        [self error:_clipboard ? @"剪贴板没有文字" : @"请先选中文字，或用 Ctrl ⇧ ; 处理剪贴板"]; return;
    }
    if (!_clipboard) _original=text.copy;
    _waiting=YES;
    [self setLabels:@[@"处理中 · Esc 取消"]];
    if (!_writer) _writer=[WritingTask new];
    __weak AssistantBar *weakSelf=self;
    [_writer start:index==0 ? @"Codex" : @"Claude" instruction:_writing text:text
            reply:^(NSString *value,NSString *error) {
        AssistantBar *bar=weakSelf;
        if (!bar || bar.closed) return;
        bar->_waiting=NO;
        if (error) [bar error:error];
        else {
            bar->_previewText=value;
            [bar setLabels:@[bar->_clipboard ? @"插入" : @"替换选区",@"复制",@"取消"]];
        }
        if (bar.refresh) bar.refresh();
    }];
}
- (void)activate:(NSInteger)index client:(id<IMKTextInput>)client
       clipboard:(ReadClipboard)readClipboard open:(OpenDraft)open {
    if (_closed || index < 0 || index >= (NSInteger)_items.count) return;
    if (IsSecureEventInputEnabled()) { [self cancel]; _items=@[]; return; }
    if (_waiting || _previewText) { [self finishWriting:index client:client]; return; }
    if (_writing) { [self startWriting:index client:client clipboard:readClipboard]; return; }
    NSInteger operation=_clipboard ? index-3 : index==13 ? 3 : index>=5 && index<=7 ? index-5 : -1;
    if (operation>=0 && operation<4) {
        _writing=@[@"润色文字，保持原语言、语气与事实，不增添信息",
                   @"将中文翻译成自然的英文，其他语言翻译成简体中文，保留代码和专名",
                   @"用简体中文提炼要点和待办事项，不臆测",
                   @"根据对方的消息拟一条自然、简短的回复，不擅自作出承诺"][operation];
        NSString *prefix=_clipboard ? @"发送剪贴板至 " : @"发送选区至 ";
        [self setLabels:@[[prefix stringByAppendingString:@"Codex"],[prefix stringByAppendingString:@"Claude"],@"取消"]];
        return;
    }
    NSRange range = NSMakeRange(NSNotFound, 0);
    if (!_clipboard) {
        @try {
            range = [client selectedRange];
        } @catch (NSException *exception) {
            range = NSMakeRange(NSNotFound, 0);
        }
    }
    BOOL selected = range.location != NSNotFound && range.length > 0;
    if (index >= 3) {
        NSArray *templates = @[
            @"请根据报错和相关代码定位根因，给出最小修复并说明如何验证。报错如下：",
            @"请审查当前未提交的改动，按严重程度列出可能的回归、对应文件和行号，以及缺少的测试。先不要改代码。",
            @"请为当前改动补充针对性的测试，覆盖正常、边界和失败情况，运行后说明结果。",
            @"请先阅读相关代码，列出实现步骤、影响范围和验证方法，等我确认后再修改。需求是：",
            @"请解释下面代码的用途、调用顺序和容易出错的边界条件："
        ];
        if (selected) {
            if (index < 5) {
                [self error:@"请先取消选区，再插入命令"];
                return;
            }
            _instruction = templates[index-8];
            [self reload];
            return;
        }
        NSString *text = index < 5 ? (index == 3 ? @"codex resume --last" : @"claude -c")
                                    : templates[index-8];
        _closed = YES;
        _items = @[];
        [client insertText:text replacementRange:NSMakeRange(NSNotFound, 0)];
        return;
    }

    NSString *text = @"";
    if (_clipboard) {
        text = readClipboard();
        if (!text.length) { [self error:@"剪贴板没有文字"]; return; }
    } else if (selected) {
        if (range.length > 4000) { [self error:@"选中文字过长，请缩短后再试"]; return; }
        @try {
            text = [client attributedSubstringFromRange:range].string;
        } @catch (NSException *exception) {
            text = nil;
        }
        if (text.length != range.length) {
            [self error:@"读不到选区，请复制后用 Ctrl ⇧ ;"];
            return;
        }
    }
    if (_instruction && !selected) { [self error:@"选区已变更，请重新选择"]; return; }
    if (text.length > 4000) { [self error:@"内容过长，请缩短后再试"]; return; }
    if (_instruction) text = [NSString stringWithFormat:@"%@\n%@", _instruction, text];

    // Encode the text as exactly one query value. Do not allow pasted '+' or
    // '&folder=...' to become application parameters.
    NSArray *endpoints = @[@"codex://threads/new", @"claude://claude.ai/new", @"claude://code/new"];
    NSString *url = endpoints[index];
    if (text.length) {
        NSCharacterSet *safe = [NSCharacterSet characterSetWithCharactersInString:
            @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~"];
        NSString *value = [text stringByAddingPercentEncodingWithAllowedCharacters:safe];
        if (!value) { [self error:@"文字编码无效"]; return; }
        url = [url stringByAppendingFormat:@"?%@=%@", index == 0 ? @"prompt" : @"q", value];
    }
    _closed = YES;
    _items = @[];
    open(index == 0 ? @"com.openai.codex" : @"com.anthropic.claudefordesktop",
         [NSURL URLWithString:url]);
}
@end
