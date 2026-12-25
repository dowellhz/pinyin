// Offline, unpersonalized candidate collection. Input contains only spellings.
// No learning store, user vocabulary, UI, or other input method.
#import "Engine.h"
#include <stdio.h>
#include <string.h>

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
            NSArray<NSString *> *choices = QPCompleteCandidates(engine, key, items, 10);
            Candidate *first = items.firstObject;
            if (printf("%s\t%d", line, first.consumed == length ? (first.corrected ? 2 : 1) : 0)<0) return 5;
            for (NSString *s in choices) printf("\t%s",s.UTF8String);
            putchar('\n');
        }
        return ferror(stdin) || fflush(stdout) ? 6 : 0;
    }
}
