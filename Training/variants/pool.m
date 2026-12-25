// Offline, unpersonalized candidate collection. Input contains only spellings.
// No learning store, user vocabulary, UI, or other input method.
#import "Engine.h"
#include <stdio.h>
#include <string.h>

static BOOL isHan(NSString *s) {
    if (s.length == 0 || s.length > 12) return NO;
    for (NSUInteger i=0; i<s.length; ++i) {
        unichar c=[s characterAtIndex:i];
        if (c < 0x4e00 || c > 0x9fff) return NO;
    }
    return YES;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2 || argc > 3) return 2;
        BOOL literal = argc == 3 && !strcmp(argv[2], "--literal");
        if (argc == 3 && !literal) return 2;
        Engine *engine = [[Engine alloc] initWithPath:@(argv[1])];
        if (!engine) return 3;
        engine.disableCorrections = literal;
        engine.disableEnglish = YES;
        char line[MaxInput+3];
        while (fgets(line,sizeof(line),stdin)) @autoreleasepool {
            size_t length = strcspn(line,"\r\n");
            line[length]=0;
            if (!length || length > MaxInput || strspn(line,"abcdefghijklmnopqrstuvwxyz") != length) return 4;
            NSString *key = @(line);
            NSArray<Candidate *> *items = [engine lookup:key];
            NSMutableOrderedSet<NSString *> *choices = [NSMutableOrderedSet orderedSet];
            for (Candidate *item in items) {
                if (item.consumed == length && !item.personalName && isHan(item.text))
                    [choices addObject:item.text];
                if (choices.count >= 10) break;
            }
            Candidate *first = items.firstObject;
            if (first.consumed == length && first.sentencePrefixLength && choices.count < 10) {
                for (NSString *s in [engine sentenceAlternatives:key]) {
                    if (isHan(s)) [choices addObject:s];
                    if (choices.count >= 10) break;
                }
            }
            if (printf("%s\t%d", line, first.consumed == length ? (first.corrected ? 2 : 1) : 0)<0) return 5;
            for (NSString *s in choices) printf("\t%s",s.UTF8String);
            putchar('\n');
        }
        return ferror(stdin) || fflush(stdout) ? 6 : 0;
    }
}
