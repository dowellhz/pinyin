// Development harness verifying the native reading index (no second neural model).
#import <Foundation/Foundation.h>
#include "VariantChannel.hpp"
#include "VariantSearch.hpp"

int main(int argc,char **argv) {
    @autoreleasepool {
        if (argc!=2) return 2;
        NSString *folder=@(argv[1]);
        auto read=[&](NSString *s) {
            return [NSData dataWithContentsOfFile:[folder stringByAppendingPathComponent:s]];
        };
        QPNativeRank *rank=[[QPNativeRank alloc] initWithFolder:folder];
        if (!rank) return 3;
        NSDictionary *meta=[NSJSONSerialization JSONObjectWithData:read(@"model.json") options:0 error:nil];
        try {
            qp_variant::Channel channel(read(@"variants.qpv"),meta,*rank.network);
            char line[128];
            while (fgets(line,sizeof(line),stdin)) @autoreleasepool {
                size_t len=strcspn(line,"\r\n");
                line[len]=0;
                bool full=channel.index.canParse(line,len);
                auto paths=qp_variant::segments(line,channel.index);
                NSMutableArray *segs=[NSMutableArray array];
                for (const auto &[cost,parts]:paths) {
                    NSMutableArray *arr=[NSMutableArray array];
                    for (const auto &p:parts) [arr addObject:@(p.c_str())];
                    [segs addObject:@{@"cost":@(cost),@"parts":arr}];
                }
                NSDictionary *record=@{@"parseable":@(full),@"segments":segs};
                NSData *data=[NSJSONSerialization dataWithJSONObject:record options:0 error:nil];
                if (!data || fwrite(data.bytes,1,data.length,stdout)!=data.length) return 4;
                putchar('\n');
            }
        } catch (const std::exception &) { return 5; }
        return ferror(stdin) || fflush(stdout) ? 6 : 0;
    }
}
