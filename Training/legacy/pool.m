// Training uses only the frozen public dictionary. The isolated name check
// can pass a separate, explicit extension file. Never open the installed IME.
#import "Engine.h"

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc!=2 && argc!=3) return 2;
        Engine *engine=[[Engine alloc] initWithPath:@(argv[1])];
        if (!engine) return 3;
        if (argc==3 && ![engine loadVocabulary:[NSURL fileURLWithPath:@(argv[2])] error:nil]) return 6;
        engine.disableEnglish=YES; engine.disableCorrections=YES;
        char buf[MaxInput+3];
        while (fgets(buf,sizeof(buf),stdin)) @autoreleasepool {
            buf[strcspn(buf,"\r\n")]=0;
            NSString *key=@(buf);
            if (!key.length || key.length>MaxInput) return 4;
            NSMutableOrderedSet *words=[NSMutableOrderedSet orderedSet];
            for (Candidate *item in [engine lookup:key]) {
                if (item.consumed==key.length && !item.corrected) [words addObject:item.text];
                if (words.count==8) break;
            }
            if (words.count<8) for (NSString *word in [engine sentenceAlternatives:key]) {
                [words addObject:word];
                if (words.count==8) break;
            }
            printf("%s\t%s\n",buf,[[words array] componentsJoinedByString:@"\t"].UTF8String);
        }
    }
    return ferror(stdin) || ferror(stdout);
}
