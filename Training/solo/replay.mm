// Feed recorded candidate sets to the production native scorers without starting any IME.
// Replay rotates model order, reports inference only, and preserves the complete scores.
#import "../../Sources/SmartRanker.mm"
#import "../../Sources/NativeRanker.hpp"
#include <chrono>
#import <mach/mach.h>

static double footprint() {
    task_vm_info_data_t info{};
    mach_msg_type_number_t count=TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(),TASK_VM_INFO,reinterpret_cast<task_info_t>(&info),&count)!=KERN_SUCCESS)
        return -1;
    return info.phys_footprint/1048576.;
}

@interface QPBenchScorer : NSObject
- (instancetype)initWithPath:(NSString *)path;
- (NSArray *)scores:(NSArray<NSString *> *)words ctx:(NSString *)ctx;
@end

@implementation QPBenchScorer {
    LocalRank *_native;
    QPNativeRank *_apple;
    std::unique_ptr<Network> _previous;
}
- (instancetype)initWithPath:(NSString *)path {
    if (!(self=[super init])) return nil;
    NSString *old=[path stringByAppendingPathComponent:@"ranker-int8.onnx"];
    if ([[NSFileManager defaultManager] fileExistsAtPath:[path stringByAppendingPathComponent:@"lm.qpc"]]) {
        _apple=[[QPNativeRank alloc] initWithFolder:path];
        if (!_apple) return nil;
    } else if ([[NSFileManager defaultManager] fileExistsAtPath:old]) {
        NSData *data=[NSData dataWithContentsOfFile:[path stringByAppendingPathComponent:@"vocab.json"]];
        NSDictionary *ids=[NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![ids isKindOfClass:NSDictionary.class]) return nil;
        _previous=std::make_unique<Network>(old);
        for (NSString *k in ids)
            if (k.length==1) _previous->ids[[k characterAtIndex:0]]=[ids[k] intValue];
    } else {
        NSArray *parts=[path componentsSeparatedByString:@"::"];
        _native=[[LocalRank alloc] initWithFolder:parts[0] compact:parts.count>1 ? parts[1] : nil];
        if (!_native || (parts.count>1 && !_native.hasCompact)) return nil;
    }
    return self;
}
- (NSArray *)scores:(NSArray<NSString *> *)words ctx:(NSString *)ctx {
    if (_native) return [_native scores:words context:ctx];
    if (_apple) return [_apple scores:words context:ctx];
    Id n=words.count, w=0;
    for (NSString *word in words) w=std::max(w,Id(word.length));
    Id context=std::min<Id>(ctx.length,23);
    Id t=context+1+w;
    if (!w || w>24 || !n || t>48) return @[];
    Vec tokens(n*t,0);
    for (Id j=0;j<n;j++) {
        Id offset=j*t;
        for (Id i=0;i<context;i++) tokens[offset+i]=_previous->ids[[ctx characterAtIndex:ctx.length-context+i]];
        tokens[offset+context]=2;
        NSString *word=words[j];
        for (NSUInteger i=0;i<word.length;i++) tokens[offset+context+1+i]=_previous->ids[[word characterAtIndex:i]];
    }
    Ort::Value values=_previous->tensor(tokens.data(),n*t,{n,t});
    const char *name="ids",*target="scores";
    auto result=_previous->session.Run(Ort::RunOptions{nullptr},&name,&values,1,&target,1);
    if (result[0].GetTensorTypeAndShapeInfo().GetElementCount()!=size_t(n)) return @[];
    NSMutableArray *items=[NSMutableArray array];
    const float *out=result[0].GetTensorData<float>();
    for (Id i=0;i<n;i++) [items addObject:@(out[i])];
    return items;
}
@end

int main(int argc,char **argv) {
  @autoreleasepool {
    if (argc<3) return 1;
    try {
        using Clock=std::chrono::steady_clock;
        double before=footprint();
        for (int i=2;i<argc;i++) {
            if (![[NSFileManager defaultManager] fileExistsAtPath:[@(argv[i]) stringByAppendingPathComponent:@"lm.qpc"]]
                && !loadRuntime(@(argv[1]))) return 2;
        }
        NSUInteger n=argc-2;
        NSMutableArray<QPBenchScorer *> *scorers=[NSMutableArray array];
        for (int i=2;i<argc;i++) {
            QPBenchScorer *m=[[QPBenchScorer alloc] initWithPath:@(argv[i])];
            if (!m) return 3;
            [scorers addObject:m];
        }
        double loaded=footprint();
        NSUInteger count=0;
        std::vector<double> timings(n);
        char *line=nullptr;
        size_t cap=0;
        bool warm=false;
        while (getline(&line,&cap,stdin)>0) @autoreleasepool {
            NSData *data=[NSData dataWithBytesNoCopy:line length:strlen(line) freeWhenDone:NO];
            NSDictionary *row=[NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            NSArray *words=row[@"choices"];
            NSString *ctx=row[@"context"];
            if (!words || !ctx || words.count>32) return 4;
            NSMutableArray *results=[NSMutableArray array];
            for (NSUInteger j=0;j<n;j++) [results addObject:@[]];
            if (words.count>1) {
                if (!warm) {
                    for (int j=0;j<32;j++) @autoreleasepool {
                        for (QPBenchScorer *s in scorers) [s scores:words ctx:ctx];
                    }
                    warm=true;
                }
                for (NSUInteger j=0;j<n;j++) {
                    NSUInteger k=(count+j)%n;
                    auto start=Clock::now();
                    NSArray *scores=[scorers[k] scores:words ctx:ctx];
                    timings[k]=std::chrono::duration<double,std::milli>(Clock::now()-start).count();
                    if (scores.count!=words.count) return 5;
                    results[k]=scores;
                }
            }
            printf("%lu",(unsigned long)count++);
            for (NSUInteger j=0;j<n;j++) {
                printf("\t%.6f",words.count>1 ? timings[j] : 0.);
                if (words.count==1) printf(" 0");
                for (NSNumber *v in results[j]) {
                    if (!std::isfinite(v.floatValue)) return 6;
                    printf(" %.9g",v.floatValue);
                }
            }
            printf("\n");
        }
        free(line);
        fprintf(stderr,"{\"rows\":%lu,\"before\":%.4f,\"loaded\":%.4f,\"warm\":%.4f}\n",
                (unsigned long)count,before,loaded,footprint());
        return 0;
    } catch (const std::exception &e) {
        fprintf(stderr,"%s\n",e.what());
        return 7;
    }
  }
}
