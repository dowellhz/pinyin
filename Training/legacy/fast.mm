// Isolated replay. Use the exact same bundled decoder scorer for both arms.
#import "../../Sources/SmartRanker.mm"
#include <chrono>
#include <cmath>

int main(int argc,char **argv) {
    @autoreleasepool {
        if (argc!=5 || !loadRuntime(@(argv[1]))) return 1;
        LocalRank *ref=[[LocalRank alloc] initWithFolder:@(argv[2])];
        if (!ref) return 2;
        LocalRank *student=[[LocalRank alloc] initWithFolder:@(argv[2]) compact:@(argv[3])];
        if (!student.hasCompact) return 5;
        NSData *file=[NSData dataWithContentsOfFile:@(argv[4])];
        if (!file.length) return 3;
        NSString *text=[[NSString alloc] initWithData:file encoding:NSUTF8StringEncoding];
        NSUInteger i=0,warm=0;
        using Clock=std::chrono::steady_clock;
        for (NSString *line in [text componentsSeparatedByString:@"\n"]) @autoreleasepool {
            if (!line.length) continue;
            NSDictionary *row=[NSJSONSerialization JSONObjectWithData:[line dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
            NSArray *words=row[@"choices"];
            NSString *ctx=row[@"context"];
            if (!words || !ctx) return 4;
            if (words.count<2) { printf("%lu\t0\t0\t0\t0\n",(unsigned long)i++); continue; }
            auto call=[&](bool combined) {
                auto t=Clock::now();
                NSArray *values=combined?[student scores:words context:ctx]:[ref scores:words context:ctx];
                if (values.count!=words.count) throw std::runtime_error("Graph failed");
                auto idx=bestIndex(values);
                double ms=std::chrono::duration<double,std::milli>(Clock::now()-t).count();
                return std::make_pair(idx,ms);
            };
            if (!warm++) for (int j=0;j<50;++j) {call(false);call(true);}
            bool first=(i%2)==0;
            auto a=call(first);
            auto b=call(!first);
            if (first) std::swap(a,b);
            printf("%lu\t%lu\t%lu\t%.6f\t%.6f\n",(unsigned long)i++,(unsigned long)a.first,
                   (unsigned long)b.first,a.second,b.second);
        }
        return 0;
    }
}
