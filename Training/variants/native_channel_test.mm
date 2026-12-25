// Development harness, never linked into the input method.
#import <Foundation/Foundation.h>
#include "VariantChannel.hpp"

static NSArray *proposals(const qp_variant::Options &options) {
    NSMutableArray *rows=[NSMutableArray array];
    for (const auto &[s,score]:options) [rows addObject:@[@(s.c_str()),@(score)]];
    return rows;
}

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
                line[strcspn(line,"\r\n")]=0;
                auto p=channel.classify(line);
                channel.repairs(line,p);
                channel.expansions(line,p);
                NSMutableArray *modes=[NSMutableArray array];
                for (auto x:p.modes) [modes addObject:@(x)];
                NSDictionary *record=@{@"modes":modes,@"edits":proposals(p.edits),
                                       @"expansions":proposals(p.expansions)};
                NSData *data=[NSJSONSerialization dataWithJSONObject:record options:0 error:nil];
                if (!data || fwrite(data.bytes,1,data.length,stdout)!=data.length) return 4;
                putchar('\n');
            }
        } catch (const std::exception &) { return 5; }
        return ferror(stdin) || fflush(stdout) ? 6 : 0;
    }
}
