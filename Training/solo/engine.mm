// Direct replay including public dictionary lookup and app reranking.
// No GUI, no user defaults, no personal vocabulary and no client state.
#import "../../Sources/SmartRanker.mm"
#include <chrono>
#include <cstring>

@interface ReplayModel : LocalRank
@property(nonatomic,copy) NSArray<NSString *> *group;
@property(nonatomic,copy) NSString *left;
@property(nonatomic,copy) NSArray<NSNumber *> *values;
@property(nonatomic) BOOL collectOnly;
@end

@implementation ReplayModel
#ifdef QP_NATIVE_ONLY
- (NSArray *)scores:(NSArray<NSString *> *)words context:(NSString *)ctx tree:(const CandidateTree *)tree {
#else
- (NSArray *)scores:(NSArray<NSString *> *)words context:(NSString *)ctx {
#endif
    self.left=ctx;
    self.group=words;
    if (self.collectOnly) return @[];
#ifdef QP_NATIVE_ONLY
    self.values=[super scores:words context:ctx tree:tree];
#else
    self.values=[super scores:words context:ctx];
#endif
    return self.values;
}
@end

// Training gets the same cross-boundary paths as rankSentences, with no
// language-model scores, reference predictions or expected answer in the input.
// Find an alternative final character outside the decoder's direct tail
// choices. No scores, candidate correctness or expected text enter selection.
static bool boundaryCase(NSArray<Candidate *> *list,NSArray<NSString *> *group) {
    Candidate *first=list.firstObject;
    if (first.text.length<3 || first.sentencePrefixLength+1>=first.text.length ||
        ![first.text isEqual:group.firstObject]) return false;
    NSString *head=[first.text substringToIndex:first.text.length-1];
    for (NSString *s in group) {
        if (s.length!=first.text.length || ![s hasPrefix:head]) continue;
        bool literal=false;
        for (Candidate *item in list)
            if (item.consumed==first.consumed && item.sentencePrefixLength==first.sentencePrefixLength &&
                [item.text isEqual:s]) { literal=true; break; }
        if (!literal) return true;
    }
    return false;
}

static int collect(Engine *engine,bool boundaries) {
    ReplayModel *model=[ReplayModel new];
    model.collectOnly=YES;
    char *line=nullptr;
    size_t cap=0;
    while (getline(&line,&cap,stdin)>0) @autoreleasepool {
        line[strcspn(line,"\r\n")]=0;
        NSString *key=@(line);
        if (!key.length || key.length>MaxInput) { free(line); return 10; }
        NSArray<Candidate *> *list=[engine lookup:key];
        Candidate *first=list.firstObject;
        model.group=nil;
        model.left=nil;
        BOOL strongContext=NO;
        if (list.count>1 && first.consumed==key.length && first.sentencePrefixLength &&
            first.text.length>=3 && han(first.text))
            rerank(engine,model,@"",key,list,&strongContext);
        if (!model.left.length && model.group.count>1) {
            if (boundaries) {
                if (boundaryCase(list,model.group)) putchar('1');
            } else fputs([model.group componentsJoinedByString:@"\t"].UTF8String,stdout);
        }
        fputc('\n',stdout);
    }
    free(line);
    return 0;
}

static NSArray *full(NSArray<Candidate *> *items, NSUInteger bytes) {
    NSMutableArray *words=[NSMutableArray array];
    for (Candidate *item in items) {
        if (item.consumed==bytes && !item.corrected) [words addObject:item.text];
        if (words.count==8) break;
    }
    return words;
}

int main(int argc,char **argv) {
    @autoreleasepool {
        bool boundaries=argc==3 && !strcmp(argv[2],"--boundaries");
        if (argc!=4 && argc!=2 && !boundaries) return 2;
        Engine *engine=[[Engine alloc] initWithPath:@(argv[1])];
        if (!engine) return 3;
        engine.disableCorrections=YES;
        engine.disableEnglish=YES;
        if (argc==2 || boundaries) return collect(engine,boundaries);
#ifndef QP_NATIVE_ONLY
        if (!loadRuntime(@(argv[3]))) return 4;
#endif
        ReplayModel *model=[[ReplayModel alloc] initWithFolder:@(argv[2])];
        if (!model) return 5;
        using Clock=std::chrono::steady_clock;
        char *buf=nullptr;
        size_t cap=0;
        while (getline(&buf,&cap,stdin)>0) @autoreleasepool {
            buf[strcspn(buf,"\r\n")]=0;
            NSArray<NSString *> *fields=[@(buf) componentsSeparatedByString:@"\t"];
            if (fields.count!=2 || fields[1].length==0 || fields[1].length>MaxInput) return 6;
            NSString *context=fields[0],*key=fields[1];
            model.group=nil;
            model.values=nil;
            model.left=nil;
            auto start=Clock::now();
            NSArray<Candidate *> *items=[engine lookup:key];
            Candidate *first=items.firstObject;
            bool use=(first.sentencePrefixLength || (key.length<=24 && (context.length || (key.length>=4 && key.length<=8))))
                && items.count>1 && first.consumed==key.length && han(first.text);
            BOOL strongContext=NO;
            NSArray<Candidate *> *result=use ? rerank(engine,model,context,key,items,&strongContext) : items;
            double latency=std::chrono::duration<double,std::milli>(Clock::now()-start).count();
            NSMutableDictionary *costs=[NSMutableDictionary dictionary];
            if (first.sentencePrefixLength) [engine sentenceAlternatives:key excessCosts:costs];
            NSDictionary *row=@{@"base":full(items,key.length),@"out":full(result,key.length),
                                  @"cut":@(first.sentencePrefixLength),@"abbr":@(first.composedInitials),
                                  @"left":model.left?:@"",@"pool":model.group?:@[],@"scores":model.values?:@[],
                                  @"costs":costs,@"ms":@(latency)};
            if (model.group.count!=model.values.count) return 7;
            NSData *data=[NSJSONSerialization dataWithJSONObject:row options:0 error:nil];
            if (!data) return 8;
            fwrite(data.bytes,1,data.length,stdout);
            fputc('\n',stdout);
        }
        free(buf);
    }
}
