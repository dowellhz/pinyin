#import "UserEntries.h"
#import "Engine.h"
#import "InputModes.h"

static id invalidEntry(NSError **error, NSString *message) {
    if (error) *error = [NSError errorWithDomain:@"ZiZai.Entries" code:1
        userInfo:@{NSLocalizedDescriptionKey:message}];
    return nil;
}

static BOOL isHanWord(NSString *word) {
    if (!word.length || word.length > MaxInput) return NO;
    for (NSUInteger i = 0; i < word.length; ++i) {
        unichar c = [word characterAtIndex:i];
        if (c < 0x4e00 || c > 0x9fff) return NO;
    }
    return YES;
}

static NSString *plainPinyin(NSString *input) {
    // Strip tone marks without collapsing ü into u.
    NSString *s = input.lowercaseString.decomposedStringWithCanonicalMapping;
    NSString *v = [s stringByReplacingOccurrencesOfString:@"u\u0308" withString:@"v"
        options:NSLiteralSearch range:NSMakeRange(0,s.length)];
    return [v stringByApplyingTransform:NSStringTransformStripCombiningMarks reverse:NO];
}

@interface QPImportPreview ()
@property(nonatomic, copy) NSString *format, *contents, *details;
@property(nonatomic) NSUInteger added, duplicates, invalid;
@end
@implementation QPImportPreview
@end

static NSString *phraseLine(NSString *code, NSString *text, NSError **error) {
    if ([text rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location == NSNotFound &&
        [text isEqual:[text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]])
        return [NSString stringWithFormat:@"%@ %@", code, text];
    NSData *json = [NSJSONSerialization dataWithJSONObject:@[code,text] options:0 error:error];
    if (!json) return nil;
    NSString *line = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
    // enumerateLines also splits Unicode line separators.
    line = [line stringByReplacingOccurrencesOfString:@"\u2028" withString:@"\\u2028"];
    line = [line stringByReplacingOccurrencesOfString:@"\u2029" withString:@"\\u2029"];
    return [@"#qp-json " stringByAppendingString:line];
}

static BOOL validShortcut(NSString *code) {
    return code.length && code.length <= 24 && ![code hasPrefix:@"xm"] &&
        ![@[@"dy",@"jt",@"rq",@"sj"] containsObject:code] &&
        [code rangeOfCharacterFromSet:[NSCharacterSet characterSetWithRange:NSMakeRange('a',26)].invertedSet].location == NSNotFound;
}

@implementation QPUserEntries {
    Engine *_engine;
    NSString *_snapshot;
    NSArray<NSString *> *_lines;
    NSArray<NSNumber *> *_indices;
    NSDictionary<NSString *, NSValue *> *_ranges;
}
- (instancetype)initWithFile:(NSURL *)file phrases:(BOOL)phrases engine:(Engine *)engine {
    if ((self = [super init])) {
        _engine = engine;
        _file = file;
        _phrases = phrases;
    }
    return self;
}

+ (NSString *)suggestedPinyinForWord:(NSString *)word {
    if (!isHanWord(word)) return nil;
    NSString *reading = plainPinyin([word stringByApplyingTransform:NSStringTransformMandarinToLatin reverse:NO]);
    NSArray<NSString *> *parts = [reading componentsSeparatedByString:@" "];
    if (parts.count != word.length) return nil;
    NSCharacterSet *other = [NSCharacterSet characterSetWithRange:NSMakeRange('a',26)].invertedSet;
    for (NSString *part in parts)
        if (!part.length || part.length > 6 || [part rangeOfCharacterFromSet:other].location != NSNotFound) return nil;
    return reading;
}

- (NSString *)readingForWord:(NSString *)word input:(NSString *)input error:(NSError **)error {
    if (!word.length) return invalidEntry(error, @"请先填写词语。");
    if (word.length > MaxInput) return invalidEntry(error, @"词语太长，最多可填写 63 个汉字。");
    if (!isHanWord(word)) return invalidEntry(error, @"词语里只能填写汉字，请去掉空格、数字或标点。");
    if (input.length > 512) return invalidEntry(error, @"拼音过长，请缩短后再试。");
    NSString *suggested = [QPUserEntries suggestedPinyinForWord:word];
    NSString *code = input.length ? plainPinyin(input) : suggested;
    if (!code.length) return invalidEntry(error, @"无法自动识别读音，请手动填写逐字拼音。");
    NSCharacterSet *separators = [NSCharacterSet characterSetWithCharactersInString:@" '’　"];
    NSCharacterSet *other = [NSCharacterSet characterSetWithRange:NSMakeRange('a',26)].invertedSet;
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSString *part in [code componentsSeparatedByCharactersInSet:separators]) {
        if (!part.length) continue;
        if ([part rangeOfCharacterFromSet:other].location != NSNotFound)
            return invalidEntry(error, @"拼音请用字母填写，ü 也可以写成 v。");
        [parts addObject:part];
    }
    NSString *full = [parts componentsJoinedByString:@""];
    if (!full.length) return invalidEntry(error, @"请填写拼音，或点「自动填写」。");
    if (full.length > MaxInput) return invalidEntry(error, @"完整拼音不能超过 63 个字母。");
    NSArray<NSString *> *expected = [suggested componentsSeparatedByString:@" "];
    NSMutableString *initials = [NSMutableString string];
    for (NSString *part in expected) [initials appendString:[part substringToIndex:1]];
    if ([full isEqual:initials]) {
        if ([expected componentsJoinedByString:@""].length > MaxInput)
            return invalidEntry(error, @"简拼对应的完整拼音超过 63 个字母，请缩短词语。");
        return suggested;
    }
    if (parts.count == 1 && [full isEqual:[expected componentsJoinedByString:@""]]) return suggested;
    if (word.length > 1 && full.length == word.length && suggested.length && parts.count == 1)
        return invalidEntry(error, [NSString stringWithFormat:@"自动读音的简拼是「%@」。如果读音不同，请填写逐字全拼。",initials]);
    // Preserve explicit boundaries and manual readings, including uncommon names.
    NSArray<NSString *> *sounds = parts;
    if (parts.count == 1 && word.length > 1) sounds = [_engine syllables:full];
    if (sounds.count != word.length || ![[sounds componentsJoinedByString:@""] isEqual:full]) {
        NSString *hint = suggested ? [NSString stringWithFormat:@"建议填写「%@」或「%@」。", suggested, initials]
                                   : @"请用空格逐字分隔拼音。";
        return invalidEntry(error, [NSString stringWithFormat:@"词语有 %lu 个字，拼音未能逐字对应。%@",(unsigned long)word.length,hint]);
    }
    for (NSUInteger i=0; i<sounds.count; ++i) {
        NSString *sound = sounds[i];
        if (sound.length > 6 || (![sound isEqual:expected[i]] && ![_engine characters:sound].count))
            return invalidEntry(error, [NSString stringWithFormat:@"第 %lu 个字的拼音「%@」无法识别，请填写完整读音。",(unsigned long)i+1,sound]);
    }
    return [sounds componentsJoinedByString:@" "];
}
- (NSUInteger)limit { return _phrases ? 262144 : 524288; }

- (NSString *)read:(NSURL *)url error:(NSError **)error {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSError *failure = nil;
    NSDictionary *attr = [fm attributesOfItemAtPath:url.path error:&failure];
    if (!attr) {
        if ([url isEqual:_file] && failure.code == NSFileReadNoSuchFileError) return @"";
        if (error) *error = failure;
        return nil;
    }
    if (![attr.fileType isEqual:NSFileTypeRegular] || attr.fileSize > self.limit)
        return invalidEntry(error, _phrases ? @"请选择不超过 256 KiB 的短语文件。" : @"请选择不超过 512 KiB 的词表。");
    return [NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:error];
}

- (BOOL)decode:(NSString *)contents error:(NSError **)error {
    if ([contents lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > self.limit) {
        invalidEntry(error, _phrases ? @"短语文件超过 256 KiB。" : @"扩展词表超过 512 KiB。");
        return NO;
    }
    if (!_phrases && ![Engine validateVocabularyText:contents error:error]) return NO;
    NSMutableArray *rows = [NSMutableArray array], *lines = [NSMutableArray array], *indices = [NSMutableArray array];
    NSMutableDictionary *ranges = [NSMutableDictionary dictionary];
    NSString *group = nil;
    NSUInteger start = 0;
    for (NSString *line in [contents componentsSeparatedByString:@"\n"]) {
        NSString *value = [line stringByTrimmingCharactersInSet:NSCharacterSet.newlineCharacterSet];
        if (!_phrases && ([value hasPrefix:@"#qp-group+ "] || [value hasPrefix:@"#qp-group- "])) {
            group = [value substringFromIndex:11];
            start = lines.count;
        } else if (group && [value isEqual:@"#qp-end"]) {
            ranges[group] = [NSValue valueWithRange:NSMakeRange(start,lines.count-start+1)];
            group = nil;
        }
        if (!value.length || ([value hasPrefix:@"#"] && !(_phrases && [value hasPrefix:@"#qp-json "]))) {
            [lines addObject:line];
            continue;
        }
        NSArray *fields;
        if (_phrases) {
            fields = [QuickText parsePhraseLine:value];
            NSString *code = fields.firstObject;
            if (!validShortcut(code)) {
                invalidEntry(error, [NSString stringWithFormat:@"第 %lu 行短语有误。缩写限 1–24 个字母，避开 xm 开头及 dy、jt、rq、sj。", (unsigned long)lines.count+1]);
                return NO;
            }
        } else {
            NSArray<NSString *> *parts = [value componentsSeparatedByString:@"\t"];
            NSString *code = [parts[1].lowercaseString stringByReplacingOccurrencesOfString:@"ü" withString:@"v"];
            fields = @[code,parts[0],parts.count == 3 ? parts[2] : @"1000000"];
        }
        [indices addObject:@(lines.count)];
        [lines addObject:line];
        [rows addObject:fields];
    }
    _snapshot = contents;
    _lines = lines;
    _ranges = ranges;
    _indices = indices;
    _rows = rows;
    return YES;
}

- (BOOL)reload:(NSError **)error {
    NSString *content = [self read:_file error:error];
    return content && [self decode:content error:error];
}

- (NSString *)editingRow:(NSInteger)index code:(NSString *)code text:(NSString *)text
                position:(NSInteger)position error:(NSError **)error {
    if (!_snapshot || index < -1 || index >= (NSInteger)_rows.count) return nil;
    code = [[code stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] lowercaseString];
    code = [code stringByReplacingOccurrencesOfString:@"ü" withString:@"v"];
    if (!_phrases) {
        text = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (index < 0 || ![_rows[index][0] isEqual:code] || ![_rows[index][1] isEqual:text]) {
            code = [self readingForWord:text input:code error:error];
            if (!code) return nil;
        }
    }
    if (!code.length || ![text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length)
        return invalidEntry(error, @"请填写两个字段。");
    if (_phrases && (code.length > 24 || [code rangeOfCharacterFromSet:
        [NSCharacterSet characterSetWithRange:NSMakeRange('a',26)].invertedSet].location != NSNotFound))
        return invalidEntry(error, @"缩写只能使用 1–24 个英文字母。");
    if ([_rows indexOfObjectPassingTest:^BOOL(NSArray *row, NSUInteger i, BOOL *stop) {
        (void)stop;
        return (NSInteger)i != index && [row[0] isEqual:code] && [row[1] isEqual:text];
    }] != NSNotFound) return invalidEntry(error, @"相同的条目已经存在。");
    NSMutableArray *lines = [_lines mutableCopy];
    NSInteger oldLine = index >= 0 ? _indices[index].integerValue : -1;
    if (oldLine >= 0) [lines removeObjectAtIndex:oldLine];
    NSString *line;
    NSUInteger slot = lines.count;
    if (slot && ![lines.lastObject length]) --slot;
    if (_phrases) {
        if (text.length > 2000) return invalidEntry(error, @"短语最多 2,000 个字符。");
        line = phraseLine(code,text,error);
        if (!line) return nil;
        NSInteger rank = 0;
        for (NSInteger i = 0; i < (NSInteger)_rows.count; ++i) {
            if (i == index || ![_rows[i][0] isEqual:code]) continue;
            NSInteger other = _indices[i].integerValue;
            slot = other - (oldLine >= 0 && other > oldLine);
            if (++rank >= position) break;
            ++slot;
        }
        if (position < 1 || position > rank+1) return invalidEntry(error, @"候选位置应从 1 开始，不能跳过空位。");
    } else {
        NSString *weight = index >= 0 ? _rows[index][2] : @"1000000";
        if (position == 1) {
            weight = @"999999999";
            NSString *name = index < 0 ? nil : [self groupForRow:index];
            slot = name ? [_ranges[name] rangeValue].location + 1 : 0;
        } else if (oldLine >= 0) slot = oldLine;
        line = [NSString stringWithFormat:@"%@\t%@\t%@",text,code,weight];
    }
    [lines insertObject:line atIndex:slot];
    return [lines componentsJoinedByString:@"\n"];
}

- (NSString *)removingRow:(NSUInteger)index {
    if (index >= _rows.count) return nil;
    NSMutableArray *lines = [_lines mutableCopy];
    [lines removeObjectAtIndex:_indices[index].unsignedIntegerValue];
    return [lines componentsJoinedByString:@"\n"];
}

// Commas and literal quotes are not valid in any of the three vocabulary fields.
static NSArray<NSString *> *csvFields(NSString *row) {
    if (row.length > 1024) return nil;
    NSArray *columns = [row componentsSeparatedByString:@","];
    if (columns.count > 3) return nil;
    NSMutableArray *fields = [NSMutableArray array];
    NSCharacterSet *spaces = NSCharacterSet.whitespaceCharacterSet;
    for (NSString *column in columns) {
        NSString *value = [column stringByTrimmingCharactersInSet:spaces];
        if (value.length >= 2 && [value hasPrefix:@"\""] && [value hasSuffix:@"\""])
            value = [[value substringWithRange:NSMakeRange(1,value.length-2)] stringByTrimmingCharactersInSet:spaces];
        if ([value containsString:@"\""]) return nil;
        [fields addObject:value];
    }
    return fields;
}

- (NSString *)convertedCSV:(NSString *)text preview:(QPImportPreview *)preview error:(NSError **)error {
    preview.format = @"CSV 词表";
    NSMutableArray *lines = [NSMutableArray array], *issues = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    NSCharacterSet *nonDigit = [NSCharacterSet characterSetWithRange:NSMakeRange('0',10)].invertedSet;
    BOOL quoted = NO, first = YES, weightOnly = NO;
    NSString *firstIssue = nil;
    NSUInteger start = 0, line = 0, rowStart = 1;
    for (NSUInteger i = 0; i <= text.length; ++i) {
        unichar c = i == text.length ? '\n' : [text characterAtIndex:i];
        if (c == '"') quoted = !quoted;
        if (c != '\n') continue;
        if (start == text.length) break;
        if (++line > 10000)
            return invalidEntry(error,@"一次最多预览 10,000 行，请拆分文件。");
        // Skip a multiline field as one invalid record, never import its interior lines.
        if (quoted) continue;
        @autoreleasepool {
            NSUInteger number = rowStart;
            rowStart = line+1;
            NSString *record = [text substringWithRange:NSMakeRange(start,i-start)];
            start = i+1;
            if (![record stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].length ||
                [record hasPrefix:@"#"] || [record hasPrefix:@";"]) continue;
            NSArray<NSString *> *fields = line == number ? csvFields(record) : nil;
            NSString *word = fields.firstObject;
            BOOL header = first && word && [@[@"词语",@"汉字",@"词条",@"word"] containsObject:word.lowercaseString];
            first = NO;
            if (header) {
                NSArray *weights = @[@"权重",@"词频",@"weight",@"frequency"];
                if (fields.count == 1) continue;
                weightOnly = fields.count == 2 && [weights containsObject:fields[1].lowercaseString];
                if (weightOnly || ([@[@"拼音",@"pinyin"] containsObject:fields[1].lowercaseString] &&
                    (fields.count == 2 || [weights containsObject:fields[2].lowercaseString]))) continue;
            }
            NSString *input = !weightOnly && fields.count >= 2 ? fields[1] : @"";
            NSString *weight = fields.count == (weightOnly ? 2u : 3u) ? fields.lastObject : @"";
            if (!weight.length) weight = @"1000000";
            BOOL valid = fields.count && (!weightOnly || fields.count <= 2) && weight.length <= 9 &&
                [weight rangeOfCharacterFromSet:nonDigit].location == NSNotFound;
            NSError *reason = nil;
            NSString *py = valid ? [self readingForWord:word input:input error:firstIssue ? nil : &reason] : nil;
            if (!py) {
                ++preview.invalid;
                if (issues.count < 8) [issues addObject:@(number).stringValue];
                if (!firstIssue) {
                    NSString *hint = reason.localizedDescription;
                    if (line != number) hint = @"一个词条只能写在一行。";
                    else if ([record containsString:@"，"]) hint = @"请用英文逗号分列，例如 绿茶,lv cha,900000。";
                    else if (!fields.count || (weightOnly && fields.count > 2))
                        hint = @"请检查列数和双引号，按词语、拼音、权重排列。";
                    else if (!isHanWord(word)) hint = @"第一列只填汉字词语，拼音放在第二列。";
                    else if (!valid) hint = @"权重请填 1 到 9 位数字，或留空。";
                    firstIssue = [NSString stringWithFormat:@"第 %lu 行有误。%@",(unsigned long)number,hint];
                }
                continue;
            }
            NSArray *key = @[py,word];
            if ([seen containsObject:key]) { ++preview.duplicates; continue; }
            [seen addObject:key];
            [lines addObject:[NSString stringWithFormat:@"%@\t%@\t%@",word,py,weight]];
        }
    }
    if (quoted) return invalidEntry(error,[NSString stringWithFormat:@"CSV 第 %lu 行的双引号未闭合。",(unsigned long)rowStart]);
    if (firstIssue) preview.details = issues.count == 1 ? firstIssue :
        [NSString stringWithFormat:@"%@\n需检查的行号（最多 8 行） %@",firstIssue,[issues componentsJoinedByString:@"、"]];
    return [lines componentsJoinedByString:@"\n"];
}

// Convert only user-selected interchange files, never another app's live database.
- (NSString *)convertedFile:(NSURL *)file preview:(QPImportPreview *)preview error:(NSError **)error {
    NSString *ext = file.pathExtension.lowercaseString;
    if ([@[@"bin",@"scel",@"bdict",@"db",@"sqlite",@"bak",@"zip"] containsObject:ext])
        return invalidEntry(error,@"暂不支持专有词库或备份包。请先导出为文本文件。");
    NSDictionary *attr = [NSFileManager.defaultManager attributesOfItemAtPath:file.path error:error];
    if (!attr) return nil;
    if (![attr.fileType isEqual:NSFileTypeRegular] || attr.fileSize > 1024*1024)
        return invalidEntry(error,@"请选择不超过 1 MiB 的本地文件。");
    NSData *data = [NSData dataWithContentsOfURL:file options:0 error:error];
    if (!data) return nil;
    if (data.length > 1024*1024) return invalidEntry(error,@"文件过大。");
    BOOL plist = [ext isEqual:@"plist"];
    BOOL numberedPhrases = NO;
    NSArray *records;
    if (plist) {
        if (!_phrases) return invalidEntry(error,@"请在「快捷短语」页导入系统文本替换。");
        id obj = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:error];
        if (![obj isKindOfClass:NSArray.class]) return invalidEntry(error,@"请选择系统导出的文本替换列表。");
        records = obj;
        preview.format = @"macOS 文本替换";
    } else {
        const uint8_t *bytes = data.bytes;
        BOOL utf16 = data.length >= 2 && ((bytes[0]==255 && bytes[1]==254) || (bytes[0]==254 && bytes[1]==255));
        NSString *text = [[NSString alloc] initWithData:data encoding:utf16 ? NSUTF16StringEncoding : NSUTF8StringEncoding];
        if (!text || [text containsString:@"\0"])
            return invalidEntry(error,@"仅支持 UTF-8 或带字节顺序标记的 UTF-16 文本。");
        if ([text hasPrefix:@"\uFEFF"]) text = [text substringFromIndex:1];
        text = [[text stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"]
                      stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
        if (!_phrases && [ext isEqual:@"csv"]) return [self convertedCSV:text preview:preview error:error];
        numberedPhrases = _phrases && [text rangeOfString:@"(?m)^[A-Za-z]{1,24},[0-9]+=" options:NSRegularExpressionSearch].location != NSNotFound;
        BOOL plain = !_phrases && [ext isEqual:@"txt"] && ![text containsString:@"\t"];
        if (!numberedPhrases && !plain) {
            preview.format = _phrases ? @"字在短语" : @"逐字拼音词表";
            // A spreadsheet may keep the final tab when the weight cell is blank.
            if (!_phrases) text = [text stringByReplacingOccurrencesOfString:@"(?m)^([^\t\n]+\t[^\t\n]+)\t[ 　]*$"
                withString:@"$1" options:NSRegularExpressionSearch range:NSMakeRange(0,text.length)];
            return text;
        }
        preview.format = numberedPhrases ? @"带序号的单行短语" : @"纯汉字词表（自动注音）";
        records = [text componentsSeparatedByString:@"\n"];
    }
    if (records.count > 10000) return invalidEntry(error,@"一次最多预览 10,000 行，请拆分文件。");
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSMutableArray<NSArray *> *phrases = [NSMutableArray array];
    NSMutableArray *issues = [NSMutableArray array];
    for (NSUInteger i=0; i<records.count; ++i) @autoreleasepool {
        id row = records[i];
        NSString *code = nil, *value = nil;
        NSInteger position = 0;
        if (plist) {
            if ([row isKindOfClass:NSDictionary.class]) {
                code = row[@"shortcut"];
                value = row[@"phrase"];
            }
        } else {
            NSString *line = row;
            if (!line.length || [line hasPrefix:@"#"] || [line hasPrefix:@";"]) continue;
            if (!numberedPhrases) {
                NSString *word = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
                if (!word.length) continue;
                NSString *py = [QPUserEntries suggestedPinyinForWord:word];
                if (py.length && [py stringByReplacingOccurrencesOfString:@" " withString:@""].length <= MaxInput) {
                    [lines addObject:[NSString stringWithFormat:@"%@\t%@",word,py]];
                    continue;
                }
            } else {
                NSRange sep = [line rangeOfString:@"="];
                if (sep.location != NSNotFound && sep.location < 32) {
                    NSArray<NSString *> *fields = [[line substringToIndex:sep.location] componentsSeparatedByString:@","];
                    if (fields.count == 2 && fields[1].integerValue > 0 && [fields[1] isEqual:@(fields[1].integerValue).stringValue]) {
                        code = fields[0];
                        position = fields[1].integerValue;
                        value = [line substringFromIndex:NSMaxRange(sep)];
                        if ([value hasPrefix:@"#"] || [value containsString:@"$"]) value = nil;
                    }
                }
            }
        }
        if ([code isKindOfClass:NSString.class] && [value isKindOfClass:NSString.class] &&
            validShortcut(code.lowercaseString) && value.length <= 2000 &&
            [value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length &&
            ![value containsString:@"\0"]) {
            NSString *line = phraseLine(code.lowercaseString,value,error);
            if (!line) return nil;
            [phrases addObject:@[@(position),line]];
        } else {
            ++preview.invalid;
            if (issues.count < 8) [issues addObject:@(i+1).stringValue];
        }
    }
    if (numberedPhrases) [phrases sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(NSArray *a, NSArray *b) {
        return [a[0] compare:b[0]];
    }];
    for (NSArray *phrase in phrases) [lines addObject:phrase[1]];
    if (issues.count) preview.details = [NSString stringWithFormat:@"不支持的%@（最多列出 8 项） %@",
        plist ? @"记录序号" : @"行号",[issues componentsJoinedByString:@"、"]];
    return [lines componentsJoinedByString:@"\n"];
}

- (NSArray<NSString *> *)groups {
    return [_ranges.allKeys sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
}
- (NSString *)groupForRow:(NSUInteger)index {
    if (index >= _indices.count) return nil;
    for (NSString *key in _ranges)
        if (NSLocationInRange(_indices[index].unsignedIntegerValue, _ranges[key].rangeValue)) return key;
    return nil;
}
- (NSString *)addingLastRow:(NSString *)contents toGroup:(NSString *)name {
    if (!_ranges[name]) return nil;
    NSMutableArray<NSString *> *lines = [[contents componentsSeparatedByString:@"\n"] mutableCopy];
    if (lines.count != _lines.count+1) return nil;
    NSUInteger i = lines.count - (lines.lastObject.length ? 1 : 2);
    NSString *line = lines[i];
    [lines removeObjectAtIndex:i];
    [lines insertObject:line atIndex:NSMaxRange(_ranges[name].rangeValue)-1];
    return [lines componentsJoinedByString:@"\n"];
}
- (BOOL)enabledGroup:(NSString *)name {
    return _ranges[name] && [_lines[_ranges[name].rangeValue.location] hasPrefix:@"#qp-group+ "];
}
- (NSString *)changingGroup:(NSString *)name remove:(BOOL)remove {
    if (!_ranges[name]) return nil;
    NSRange range = _ranges[name].rangeValue;
    NSMutableArray *lines = _lines.mutableCopy;
    if (remove) [lines removeObjectsInRange:range];
    else lines[range.location] = [([self enabledGroup:name] ? @"#qp-group- " : @"#qp-group+ ") stringByAppendingString:name];
    return [lines componentsJoinedByString:@"\n"];
}
- (NSString *)groupingPreview:(QPImportPreview *)preview name:(NSString *)name {
    if (_phrases || !preview.added || !name.length || name.length>32 || _ranges[name] ||
        [name rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound ||
        [name rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location != NSNotFound) return nil;
    NSMutableArray *lines = [[preview.contents componentsSeparatedByString:@"\n"] mutableCopy];
    if (lines.count < preview.added) return nil;
    [lines insertObject:[@"#qp-group+ " stringByAppendingString:name] atIndex:lines.count-preview.added];
    [lines addObject:@"#qp-end"];
    return [lines componentsJoinedByString:@"\n"];
}

- (QPUserEntries *)snapshotForPreview {
    // The preview only uses the engine's immutable syllable and character indexes.
    QPUserEntries *copy = [[QPUserEntries alloc] initWithFile:_file phrases:_phrases engine:_engine];
    copy->_snapshot = _snapshot;
    copy->_lines = _lines;
    copy->_ranges = _ranges;
    copy->_rows = _rows;
    copy->_indices = _indices;
    return copy;
}

- (QPImportPreview *)previewFile:(NSURL *)file error:(NSError **)error {
    QPImportPreview *preview = [QPImportPreview new];
    QPUserEntries *other = [[QPUserEntries alloc] initWithFile:file phrases:_phrases engine:nil];
    NSString *text = [self convertedFile:file preview:preview error:error];
    if (!text || !_snapshot || ![other decode:text error:error]) return nil;
    NSMutableSet *seen = [NSMutableSet set];
    for (NSArray *row in _rows) [seen addObject:@[row[0],row[1]]];
    NSMutableArray *lines = [_lines mutableCopy];
    NSMutableArray *samples = [NSMutableArray array];
    if (lines.count && ![lines.lastObject length]) [lines removeLastObject];
    for (NSUInteger i=0; i<other.rows.count; ++i) {
        NSArray<NSString *> *row = other.rows[i], *key = @[row[0],row[1]];
        if ([seen containsObject:key]) { ++preview.duplicates; continue; }
        [seen addObject:key];
        [lines addObject:other->_lines[other->_indices[i].unsignedIntegerValue]];
        if (samples.count < 5) {
            NSString *value = [row[1] stringByReplacingOccurrencesOfString:@"\n" withString:@" ↵ "];
            if (value.length > 32) value = [[value substringWithRange:[value rangeOfComposedCharacterSequencesForRange:NSMakeRange(0,32)]] stringByAppendingString:@"…"];
            [samples addObject:[NSString stringWithFormat:@"%@  →  %@",row[0],value]];
        }
        ++preview.added;
    }
    preview.contents = preview.added ? [lines componentsJoinedByString:@"\n"] : _snapshot;
    if (![other decode:preview.contents error:error]) return nil;
    if (preview.details.length) [samples addObject:preview.details];
    preview.details = [samples componentsJoinedByString:@"\n"];
    return preview;
}

- (NSString *)mergingFile:(NSURL *)file added:(NSUInteger *)added skipped:(NSUInteger *)skipped error:(NSError **)error {
    QPImportPreview *preview = [self previewFile:file error:error];
    if (!preview) return nil;
    if (added) *added = preview.added;
    if (skipped) *skipped = preview.duplicates + preview.invalid;
    return preview.contents;
}

- (BOOL)save:(NSString *)contents error:(NSError **)error {
    if (!_snapshot || !contents) return NO;
    QPUserEntries *next = [[QPUserEntries alloc] initWithFile:_file phrases:_phrases engine:_engine];
    if (![next decode:contents error:error]) return NO;
    if (![[self read:_file error:error] isEqual:_snapshot]) {
        invalidEntry(error, @"文件已在其他地方修改，请重新加载后再试。");
        return NO;
    }
    if (![NSFileManager.defaultManager createDirectoryAtURL:_file.URLByDeletingLastPathComponent
        withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions:@0700} error:error] ||
        ![contents writeToURL:_file atomically:YES encoding:NSUTF8StringEncoding error:error]) return NO;
    _snapshot = contents;
    _lines = next->_lines;
    _ranges = next->_ranges;
    _indices = next->_indices;
    _rows = next.rows;
    return YES;
}

- (BOOL)exportTo:(NSURL *)url error:(NSError **)error {
    if ([url.URLByResolvingSymlinksInPath isEqual:_file.URLByResolvingSymlinksInPath]) {
        invalidEntry(error, @"请选择另一个备份位置。");
        return NO;
    }
    return [_snapshot writeToURL:url atomically:YES encoding:NSUTF8StringEncoding error:error];
}
@end

@implementation QPUserBackup {
    InputModes *_modes;
    QPUserEntries *_words, *_phrases;
    NSDictionary *_incoming, *_previous;
}

- (instancetype)initWithModes:(InputModes *)modes vocabulary:(NSURL *)words phrases:(NSURL *)phrases {
    if ((self = [super init])) {
        _modes = modes;
        _words = [[QPUserEntries alloc] initWithFile:words phrases:NO engine:nil];
        _phrases = [[QPUserEntries alloc] initWithFile:phrases phrases:YES engine:nil];
    }
    return self;
}

- (NSDictionary *)snapshot:(NSError **)error {
    if (![_words reload:error] || ![_phrases reload:error]) return nil;
    return @{@"format":@"ZiZai-1", @"settings":_modes.backupSettings,
             @"words":_words.snapshot, @"phrases":_phrases.snapshot};
}

- (BOOL)exportTo:(NSURL *)url error:(NSError **)error {
    if ([url.URLByResolvingSymlinksInPath isEqual:_words.file.URLByResolvingSymlinksInPath] ||
        [url.URLByResolvingSymlinksInPath isEqual:_phrases.file.URLByResolvingSymlinksInPath]) {
        invalidEntry(error,@"请另选位置，不能覆盖正在使用的词库和短语。");
        return NO;
    }
    NSDictionary *snapshot = [self snapshot:error];
    if (!snapshot) return NO;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:snapshot
        format:NSPropertyListBinaryFormat_v1_0 options:0 error:error];
    if (data.length > 4*1024*1024) {
        invalidEntry(error,@"备份超过 4 MiB，请先缩小词库。");
        return NO;
    }
    return [data writeToURL:url options:NSDataWritingAtomic error:error];
}

- (BOOL)preview:(NSURL *)url error:(NSError **)error {
    _incoming = nil;
    _summary = nil;
    NSDictionary *attr = [NSFileManager.defaultManager attributesOfItemAtPath:url.path error:error];
    if (!attr) return NO;
    if (![attr.fileType isEqual:NSFileTypeRegular] || attr.fileSize > 4*1024*1024) {
        invalidEntry(error,@"请选择不超过 4 MiB 的字在备份文件。");
        return NO;
    }
    NSData *data = [NSData dataWithContentsOfURL:url options:0 error:error];
    if (!data) return NO;
    NSDictionary *backup = [NSPropertyListSerialization propertyListWithData:data options:0 format:nil error:error];
    if (![backup isKindOfClass:NSDictionary.class] || ![backup[@"format"] isEqual:@"ZiZai-1"] ||
        ![backup[@"words"] isKindOfClass:NSString.class] || ![backup[@"phrases"] isKindOfClass:NSString.class] ||
        ![_modes restoreSettings:backup[@"settings"] apply:NO]) {
        invalidEntry(error,@"备份格式或设置无效，未更改本机内容。");
        return NO;
    }
    _previous = [self snapshot:error];
    if (!_previous) return NO;
    QPUserEntries *words = [_words snapshotForPreview], *phrases = [_phrases snapshotForPreview];
    if (![words decode:backup[@"words"] error:error] || ![phrases decode:backup[@"phrases"] error:error]) return NO;
    _summary = [NSString stringWithFormat:@"手工词条 %lu → %lu 条，快捷短语 %lu → %lu 条。将覆盖本机设置和这两份文件。学习记录、学习开关及剪贴板设置保持不变。",
        (unsigned long)_words.rows.count,(unsigned long)words.rows.count,
        (unsigned long)_phrases.rows.count,(unsigned long)phrases.rows.count];
    _incoming = backup;
    return YES;
}

- (BOOL)restore:(NSError **)error {
    NSDictionary *backup = _incoming;
    _incoming = nil;
    if (!backup || ![_previous isEqual:[self snapshot:error]]) {
        invalidEntry(error,@"内容已变化，请重新选择备份并核对。");
        return NO;
    }
    if (![_words save:backup[@"words"] error:error]) return NO;
    if (![_phrases save:backup[@"phrases"] error:error]) {
        if (![_words save:_previous[@"words"] error:nil])
            invalidEntry(error,@"短语写入失败，词库回滚失败，请检查文件权限和磁盘空间。");
        return NO;
    }
    return [_modes restoreSettings:backup[@"settings"] apply:YES];
}
@end
