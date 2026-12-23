#import "Session.h"
#import <Carbon/Carbon.h>

@implementation Session {
    Engine *_engine;
    BOOL _afterDigit;
    NSString *_chosenKey, *_chosenWord;
    NSMutableArray<NSArray<NSString *> *> *_recent;
    NSUInteger _nextLocation, _generation;
    NSTimeInterval _lastChoice;
    BOOL _continued;
    // In character mode the original input stays intact until the final pick.
    NSArray<NSString *> *_parts;
    NSArray<NSArray<Candidate *> *> *_lists;
    NSMutableArray<NSNumber *> *_picks;
}
- (instancetype)initWithEngine:(Engine *)engine {
    if ((self = [super init])) {
        _engine = engine;
        [self clear];
    }
    return self;
}
- (void)breakPhrase {
    _chosenKey = nil;
    _chosenWord = nil;
    _recent = nil;
    _continued = NO;
    _nextLocation = NSNotFound;
}

- (void)confirmChoice:(Candidate *)item {
    if (!_learning || _learning.paused || item.text.length > 6) {
        [self breakPhrase];
        return;
    }
    _chosenWord = item.text;
    _chosenKey = [_raw substringToIndex:item.consumed];
    if ([_chosenKey hasSuffix:@"'"]) _chosenKey = [_chosenKey substringToIndex:_chosenKey.length-1];
}

// Only record committed candidates. Never infer phrases by reading a document.
- (void)confirmedAt:(NSUInteger)location {
    if (!_chosenWord || !_chosenKey.length || _learning.paused) { [self breakPhrase]; return; }
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    BOOL adjacent = location != NSNotFound && location == _nextLocation;
    if ((!adjacent && !_continued) || now-_lastChoice > 8 || _generation != _learning.generation)
        _recent = nil;
    NSString *key = _chosenKey, *word = _chosenWord;
    NSMutableDictionary *records = [NSMutableDictionary dictionaryWithObject:word forKey:key];
    for (NSArray<NSString *> *piece in _recent.reverseObjectEnumerator) {
        if (piece[1].length + word.length > 6) break;
        key = [piece[0] stringByAppendingString:key];
        word = [piece[1] stringByAppendingString:word];
        records[key] = word;
    }
    [_learning record:records];
    if (![_commit isEqual:_chosenWord]) { [self breakPhrase]; return; }
    if (!_recent) _recent = [NSMutableArray array];
    [_recent addObject:@[_chosenKey,_chosenWord]];
    if (_recent.count > 2) [_recent removeObjectAtIndex:0];
    _nextLocation = location == NSNotFound ? NSNotFound : location+_chosenWord.length;
    _lastChoice = now;
    _generation = _learning.generation;
    _continued = _raw.length > 0;
    _chosenKey = nil;
    _chosenWord = nil;
}

- (void)endCharacterMode {
    _parts = nil;
    _lists = nil;
    _picks = nil;
}

- (void)clear {
    [self endCharacterMode];
    [self breakPhrase];
    _afterDigit = NO;
    _raw = @"";
    _items = @[];
    _commit = nil;
    _selection = 0;
}
- (NSInteger)pageStart { return _selection / PageSize * PageSize; }

- (void)update:(NSString *)raw {
    [self endCharacterMode];
    _raw = raw;
    _items = [_engine lookup:raw];
    if (_learning) _items = [_learning rank:_items input:raw];
    _selection = 0;
}

- (BOOL)startCharacterMode {
    NSArray *parts = [_engine syllables:_raw];
    if (parts.count < 2) return NO;
    NSMutableArray *lists = [NSMutableArray array];
    for (NSString *part in parts) {
        NSString *sound = [part stringByReplacingOccurrencesOfString:@"'" withString:@""];
        NSArray *characters = [_engine characters:sound];
        if (!characters.count) return NO;
        [lists addObject:characters];
    }
    _parts = parts;
    _lists = lists;
    _picks = [NSMutableArray array];
    _items = _lists[0];
    _selection = 0;
    return YES;
}

- (NSString *)syllableLabel {
    if (!_parts) return nil;
    NSString *sound = [_parts[_picks.count] stringByReplacingOccurrencesOfString:@"'" withString:@""];
    return [NSString stringWithFormat:@"%@  %lu/%lu", sound,
            (unsigned long)_picks.count+1, (unsigned long)_parts.count];
}

- (Candidate *)pickedPrefix {
    Candidate *prefix = [Candidate new];
    NSMutableString *text = [NSMutableString string];
    for (NSUInteger i = 0; i < _picks.count; ++i) {
        [text appendString:_lists[i][_picks[i].unsignedIntegerValue].text];
        prefix.consumed += _parts[i].length;
    }
    prefix.text = text;
    return prefix;
}

- (NSString *)preedit {
    if (!_picks.count) return _raw;
    Candidate *prefix = self.pickedPrefix;
    return [prefix.text stringByAppendingString:[_raw substringFromIndex:prefix.consumed]];
}

- (BOOL)choose:(NSInteger)index {
    _commit = nil;
    if (index < 0 || index >= (NSInteger)_items.count) return NO;
    Candidate *item = _items[index];
    if (_parts) {
        [_picks addObject:@(index)];
        if (_picks.count < _parts.count) {
            _items = _lists[_picks.count];
            _selection = 0;
            return YES;
        }
        item = self.pickedPrefix;
    }
    [self confirmChoice:item];
    _commit = item.text;
    [self update:[_raw substringFromIndex:item.consumed]];
    return YES;
}

- (BOOL)turnPage:(NSInteger)direction {
    _commit = nil;
    NSInteger next = self.pageStart + (direction > 0 ? PageSize : -PageSize);
    if (next >= 0 && next < (NSInteger)_items.count) _selection = next;
    return YES;
}

- (BOOL)key:(NSUInteger)key characters:(NSString *)characters flags:(NSEventModifierFlags)flags {
    _commit = nil;
    BOOL numeric = _afterDigit;
    _afterDigit = NO;
    if (flags & (NSEventModifierFlagCommand | NSEventModifierFlagOption |
                 NSEventModifierFlagControl | NSEventModifierFlagCapsLock)) { [self breakPhrase]; return NO; }
    unichar c = characters.length == 1 ? [characters characterAtIndex:0] : 0;
    if (!_raw.length) {
        if (c >= '0' && c <= '9') {
            [self breakPhrase];
            _afterDigit = YES;
            return NO;
        }
        if (numeric && (c == '.' || c == ':')) return NO;
    }
    if ((c >= 'a' && c <= 'z') || (c == '\'' && _raw.length)) {
        if (_picks.count) {
            // Continue typing after an explicit prefix without losing it.
            Candidate *prefix = self.pickedPrefix;
            [self confirmChoice:prefix];
            _commit = prefix.text;
            [self update:[_raw substringFromIndex:prefix.consumed]];
        }
        if (_raw.length == MaxInput) {
            // Do not silently discard keystrokes on long input.
            Candidate *item = _items.firstObject;
            _commit = item.consumed == _raw.length ? item.text : _raw;
            [self update:c == '\'' ? @"" : characters];
        } else if (!(c == '\'' && [_raw hasSuffix:@"'"])) {
            [self update:[_raw stringByAppendingString:characters]];
        }
        return YES;
    }
    if (_raw.length) {
        if (key == kVK_Tab && !(flags & NSEventModifierFlagShift)) {
            if (!_parts) return [self startCharacterMode];
            [self update:_raw];
            return YES;
        }
        if (key == kVK_Delete && _parts) {
            if (!_picks.count) {
                [self update:_raw];
            } else {
                _selection = _picks.lastObject.integerValue;
                [_picks removeLastObject];
                _items = _lists[_picks.count];
            }
            return YES;
        }
        if (key == kVK_Delete) {
            [self breakPhrase];
            [self update:[_raw substringToIndex:_raw.length-1]];
            return YES;
        }
        if (key == kVK_Escape) {
            [self clear];
            return YES;
        }
        if (key == kVK_Return || key == kVK_ANSI_KeypadEnter || (c == ' ' && !_items.count)) {
            _commit = _raw;
            [self update:@""];
            return YES;
        }
        if (c == ' ') return [self choose:_selection];
        if (c >= '1' && c <= '0'+PageSize) {
            [self choose:self.pageStart + c - '1'];
            return YES;
        }
        if (key == kVK_LeftArrow || key == kVK_UpArrow) {
            if (_selection > 0) --_selection;
            return YES;
        }
        if (key == kVK_RightArrow || key == kVK_DownArrow) {
            if (_selection+1 < (NSInteger)_items.count) ++_selection;
            return YES;
        }
        if (key == kVK_PageDown || c == '=') return [self turnPage:1];
        if (key == kVK_PageUp || c == '-') return [self turnPage:-1];
    }
    static NSDictionary *punctuation;
    if (!punctuation) punctuation = @{
        @",":@"，", @".":@"。", @"?":@"？", @"!":@"！", @":":@"：", @";":@"；",
        @"(": @"（", @")":@"）", @"[":@"【", @"]":@"】", @"<":@"《", @">":@"》",
        @"\\":@"、"
    };
    NSString *mark = c ? punctuation[characters] : nil;
    if (mark) {
        if (_parts) {
            if (_picks.count+1 == _parts.count) [self choose:_selection];
            else {
                _commit = self.preedit;
                [self update:@""];
            }
            _commit = [_commit stringByAppendingString:mark];
            return YES;
        }
        Candidate *selected = _items.count ? _items[_selection] : nil;
        NSString *text = selected && selected.consumed == _raw.length ? selected.text : _raw;
        if (selected && selected.consumed == _raw.length) [self confirmChoice:selected];
        _commit = [text stringByAppendingString:mark];
        [self update:@""];
        return YES;
    }
    [self breakPhrase];
    return NO;
}
@end
