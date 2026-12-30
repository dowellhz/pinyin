#pragma once

// Included by the macOS branch of Session. A pair always consumes two
// physical keys, even when its expanded syllable has one or six letters.
static NSString *doubleSound(NSString *pair, QPSpelling layout) {
    static NSDictionary *zero, *common, *fly, *natural, *initials;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        zero = @{@"aa":@"a", @"ai":@"ai", @"an":@"an", @"ao":@"ao",
                 @"ee":@"e", @"ei":@"ei", @"en":@"en", @"er":@"er", @"oo":@"o", @"ou":@"ou",
                 @"ah":@"ang", @"eg":@"eng", @"og":@"ong", @"aj":@"an", @"ef":@"en"};
        initials = @{@"v":@"zh", @"i":@"ch", @"u":@"sh"};
        common = @{@"a":@"a",@"e":@"e",@"i":@"i",@"u":@"u",@"q":@"iu",@"r":@"uan",
                   @"f":@"en",@"g":@"eng",@"h":@"ang",@"j":@"an",@"m":@"ian"};
        fly = @{@"w":@"ei",@"y":@"un",@"p":@"ie",@"d":@"ai",@"z":@"ou",@"c":@"ao",
                @"b":@"in",@"n":@"iao"};
        natural = @{@"p":@"un",@"l":@"ai",@"z":@"ei",@"x":@"ie",@"c":@"iao",
                    @"k":@"ao",@"b":@"ou",@"n":@"in"};
    });
    NSString *a = [pair substringToIndex:1], *b = [pair substringFromIndex:1];
    BOOL crane = layout == QPFlypy;
    if (layout == QPMSPinyin) {
        if ([a isEqual:@"o"]) {
            if ([b isEqual:@"r"]) return @"er";
            if ([b isEqual:@"h"]) return @"ang";
            if ([b isEqual:@"g"]) return @"eng";
            if ([b isEqual:@"f"]) return @"en";
            if ([b isEqual:@"j"]) return @"an";
            if ([b isEqual:@"a"] || [b isEqual:@"e"] || [b isEqual:@"o"]) return b;
            return natural[b];
        }
        if ([b isEqual:@";"]) return [(initials[a] ?: a) stringByAppendingString:@"ing"];
        if ([b isEqual:@"y"]) {
            NSString *tail = [@"nl" containsString:a] ? @"v" : @"uai";
            return [(initials[a] ?: a) stringByAppendingString:tail];
        }
        if ([b isEqual:@"v"] && [@"nl" containsString:a]) return [a stringByAppendingString:@"ve"];
    }
    if ([@"aeo" containsString:a]) {
        if (zero[pair]) return zero[pair];
        if ([pair isEqual:crane ? @"ad" : @"al"]) return @"ai";
        if ([pair isEqual:crane ? @"ac" : @"ak"]) return @"ao";
        if ([pair isEqual:crane ? @"ew" : @"ez"]) return @"ei";
        if ([pair isEqual:crane ? @"oz" : @"ob"]) return @"ou";
        return nil;
    }
    BOOL palatal = [@"jqx" containsString:a];
    BOOL umlaut = [@"nl" containsString:a];
    NSString *tail = common[b] ?: (crane ? fly : natural)[b];
    if ([b isEqual:@"o"]) tail = [@"bpmfyw" containsString:a] ? @"o" : @"uo";
    if ([b isEqual:@"t"]) tail = umlaut ? @"ve" : @"ue";
    if ([b isEqual:@"s"]) tail = palatal ? @"iong" : @"ong";
    if ([b isEqual:@"v"]) tail = umlaut ? @"v" : (palatal || [a isEqual:@"y"]) ? @"u" : @"ui";
    if ([b isEqual:crane ? @"k" : @"y"]) tail = [@"gkhviu" containsString:a] ? @"uai" : @"ing";
    if ([b isEqual:crane ? @"l" : @"d"]) tail = palatal || umlaut ? @"iang" : @"uang";
    if ([b isEqual:crane ? @"x" : @"w"]) tail = palatal || umlaut || [a isEqual:@"d"] ? @"ia" : @"ua";
    return tail ? [(initials[a] ?: a) stringByAppendingString:tail] : nil;
}

static NSArray<NSString *> *doubleParts(Engine *engine, NSString *raw, QPSpelling layout) {
    if (!layout || raw.length < 2 || raw.length > MaxInput) return nil;
    for (NSUInteger i=0; i<raw.length; ++i) {
        unichar c = [raw characterAtIndex:i];
        if (layout == QPMSPinyin && (i & 1) && c == ';') continue;
        if (c < 'a' || c > 'z') return nil;
    }
    NSMutableArray *parts = [NSMutableArray array];
    for (NSUInteger i = 0; i+1 < raw.length; i+=2) {
        NSString *sound = doubleSound([raw substringWithRange:NSMakeRange(i,2)],layout);
        if (!sound || ![engine literalWordForSounds:@[sound]]) return nil;
        [parts addObject:sound];
    }
    NSString *joined = [parts componentsJoinedByString:@""];
    if (joined.length > MaxInput) return nil;
    // Preserve explicit boundaries such as xi + an even when xian is more frequent.
    if (![[engine syllables:joined] isEqual:parts]) {
        if (joined.length+parts.count-1 > MaxInput) return nil;
        for (NSUInteger i=0; i+1<parts.count; ++i) parts[i] = [parts[i] stringByAppendingString:@"'"];
    }
    return parts;
}

static NSArray<Candidate *> *mapDoubleOffsets(Engine *engine, NSArray<Candidate *> *items, NSArray<NSString *> *parts) {
    if (!parts.count) return items;
    NSUInteger ends[MaxInput+1] = {0}, offset = 0;
    for (NSUInteger i = 0; i < parts.count; ++i) {
        offset += parts[i].length;
        ends[offset] = (i+1)*2;
    }
    NSMutableArray *result = [NSMutableArray array];
    for (Candidate *c in items) {
        if (c.consumed > offset || !ends[c.consumed] || !isPureChineseString(c.text)) continue;
        // The worker can still own the lexical list while it ranks variants.
        Candidate *copy = [Candidate new];
        copy.text = c.text;
        copy.consumed = ends[c.consumed];
        copy.corrected = c.corrected;
        copy.customWord = c.customWord;
        copy.shortFullWord = c.shortFullWord;
        copy.composedInitials = c.composedInitials;
        copy.personalName = c.personalName;
        copy.modelName = c.modelName;
        copy.sentencePrefixLength = c.sentencePrefixLength;
        [result addObject:copy];
    }
    // The o key represents both o and uo. Keep the less common reading
    // available for a standalone pair without changing the primary spelling.
    if (parts.count == 1 && [parts[0] hasSuffix:@"uo"]) {
        NSString *shorter = [[parts[0] substringToIndex:parts[0].length-2] stringByAppendingString:@"o"];
        NSString *word = [engine literalWordForSounds:@[shorter]];
        if (word && ![[result valueForKey:@"text"] containsObject:word]) {
            Candidate *alternate = [Candidate new];
            alternate.text = word;
            alternate.consumed = 2;
            [result insertObject:alternate atIndex:MIN(result.count,(NSUInteger)PageSize-1)];
        }
    }
    return result;
}

// Add at most three exact dictionary matches. Never look up the result of
// another fuzzy substitution, or move the user's top candidate.
static NSArray<Candidate *> *addFuzzySounds(Engine *engine, NSArray<Candidate *> *items,
                                            NSString *key, NSUInteger mask) {
    if (!mask || !key.length || key.length > 32 || !items.count || [key containsString:@"'"]) return items;
    NSArray<NSString *> *sounds = [engine syllables:key];
    if (!sounds.count || sounds.count > 6) return items;
    static NSArray *pairs;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        pairs = @[@[@"z",@"zh"],@[@"c",@"ch"],@[@"s",@"sh"],@[@"an",@"ang"],@[@"en",@"eng"],
                  @[@"in",@"ing"],@[@"n",@"l"],@[@"r",@"l"],@[@"f",@"h"]];
    });
    NSMutableArray *result = nil;
    NSUInteger slot = 1;
    for (NSUInteger i=0; i<sounds.count && slot<=3; ++i) {
        NSString *sound = sounds[i];
        for (NSUInteger j=0; j<QPFuzzyCount && slot<=3; ++j) {
            if (!(mask & (1u<<j))) continue;
            BOOL initial = j<3 || j>=6;
            NSString *a = pairs[j][0], *b = pairs[j][1];
            if (initial ? [sound hasPrefix:b] : [sound hasSuffix:b]) {
                NSString *tmp = a; a = b; b = tmp;
            } else if (!(initial ? [sound hasPrefix:a] : [sound hasSuffix:a])) continue;
            NSString *replacement = [sound stringByReplacingCharactersInRange:
                NSMakeRange(initial ? 0 : sound.length-a.length,a.length) withString:b];
            NSMutableArray *variant = [sounds mutableCopy];
            variant[i] = replacement;
            NSString *word = [engine literalWordForSounds:variant];
            if (!word) continue;
            if (!result) result = [items mutableCopy];
            NSUInteger old = [result indexOfObjectPassingTest:^BOOL(Candidate *c, NSUInteger idx, BOOL *stop) {
                (void)idx; (void)stop;
                return [c.text isEqual:word];
            }];
            if (old < slot) continue;
            Candidate *item;
            if (old != NSNotFound && [result[old] consumed] == key.length) {
                item = result[old];
                [result removeObjectAtIndex:old];
            } else {
                // The same text may already be offered for a shorter prefix
                // (ban inside bang). Accepting the nasal variant consumes g.
                if (old != NSNotFound) [result removeObjectAtIndex:old];
                item = [Candidate new];
                item.text = word;
                item.consumed = key.length;
                item.corrected = YES;
            }
            [result insertObject:item atIndex:slot++];
        }
    }
    return result ?: items;
}
