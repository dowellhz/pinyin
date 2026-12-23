#import "AssistantBar.h"
#import <Carbon/Carbon.h>

@implementation AssistantBar {
    BOOL _clipboard;
    NSString *_instruction;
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
        [labels addObjectsFromArray:@[@"续 Codex", @"续 Claude",
                                      @"定位报错", @"评审改动", @"补测试", @"先规划", @"解释代码"]];
    }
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
    } else if ([characters isEqual:@"c"] && !_instruction) {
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

- (void)activate:(NSInteger)index client:(id<IMKTextInput>)client
       clipboard:(ReadClipboard)readClipboard open:(OpenDraft)open {
    if (_closed || index < 0 || index >= (NSInteger)_items.count) return;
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
            _instruction = templates[index-5];
            [self reload];
            return;
        }
        NSString *text = index < 5 ? (index == 3 ? @"codex resume --last" : @"claude -c")
                                    : templates[index-5];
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
