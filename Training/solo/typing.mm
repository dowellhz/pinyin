// CLI replay of real Session key events. No client, clipboard, personal history or window.
#import "Session.h"
#include <chrono>
#include <mach/mach.h>
#include <cstring>
#include <cstdio>

// Keep the production deadline and queue. Record the two actual return values of
// the gate and deadline waits, only in this test translation unit.
static unsigned attempts=0, busy=0, expired=0;
static long timedWait(dispatch_semaphore_t semaphore,dispatch_time_t until) {
    long result=dispatch_semaphore_wait(semaphore,until);
    if (until==DISPATCH_TIME_NOW) {
        attempts++;
        if (result) busy++;
    } else if (result) expired++;
    return result;
}
#define dispatch_semaphore_wait timedWait
#import "SmartRanker.mm"
#undef dispatch_semaphore_wait

using Clock=std::chrono::steady_clock;
static double elapsed(Clock::time_point t) {
    return std::chrono::duration<double,std::milli>(Clock::now()-t).count();
}

static double memoryMiB() {
    task_vm_info_data_t info{};
    mach_msg_type_number_t n=TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(),TASK_VM_INFO,reinterpret_cast<task_info_t>(&info),&n)!=KERN_SUCCESS)
        return -1;
    return double(info.phys_footprint)/(1024.*1024.);
}

// Drain the worker on every exit, including incomplete warm-up and error paths.
struct RankerShutdown {
    SmartRanker *ranker;
    ~RankerShutdown() { [ranker shutdown]; }
};

int main(int argc,char **argv) {
    @autoreleasepool {
        // Keep the original six fields for the frozen model benchmarks.
        bool lastWait=argc==3 && !strcmp(argv[2],"--last-wait");
        if (argc!=2 && !lastWait) return 2;
        NSString *contents=@(argv[1]);
        NSString *words=[contents stringByAppendingPathComponent:@"Resources/words.bin"];
        Engine *engine=[[Engine alloc] initWithPath:words];
        if (!engine) return 3;
        double before=memoryMiB();
        auto start=Clock::now();
        SmartRanker *ranker=[[SmartRanker alloc] initWithContents:contents];
        if (!ranker) return 4;
        RankerShutdown cleanup{ranker};
        ranker.enabled=YES;
        [ranker warmUp];
        while (!ranker.ready && elapsed(start)<10000.) [NSThread sleepForTimeInterval:.0005];
        if (!ranker.ready) return 5;
        double startup=elapsed(start),warm=memoryMiB();
#ifndef QP_NATIVE_ONLY
        // An invalid optional compact scorer silently falls back in the app.
        // Fail the benchmark if the requested combination was not loaded.
        BOOL requested=[NSFileManager.defaultManager fileExistsAtPath:
            [contents stringByAppendingPathComponent:@"Resources/Smart/Compact/small.json"]];
        LocalRank *model=[ranker valueForKey:@"model"];
        if (!model || model.hasCompact!=requested) return 11;
#endif
        size_t count=0,cap=0;
        char *buf=nullptr;
        while (getline(&buf,&cap,stdin)>0) @autoreleasepool {
            buf[strcspn(buf,"\r\n")]=0;
            NSArray<NSString *> *fields=[@(buf) componentsSeparatedByString:@"\t"];
            if (fields.count!=2) return 6;
            NSString *ctx=fields[0], *key=fields[1];
            if (!key.length || key.length>MaxInput) return 7;
            Session *s=[[Session alloc] initWithEngine:engine];
            s.ranker=ranker;
            if (ctx.length) [s recordCommit:ctx at:0];
            attempts=busy=expired=0;
            double times[MaxInput];
            unsigned prevAttempts=0,prevBusy=0,prevExpired=0;
            for (NSUInteger i=0;i<key.length;++i) @autoreleasepool {
                NSString *letter=[key substringWithRange:NSMakeRange(i,1)];
                prevAttempts=attempts;
                prevBusy=busy;
                prevExpired=expired;
                auto t=Clock::now();
                BOOL used=[s key:0 characters:letter flags:0];
                times[i]=elapsed(t);
                if (!used) return 8;
            }
            if (![s.raw isEqual:key]) return 9;
            // Do not shift partial choices out of the first page for this metric.
            NSMutableArray *choices=[NSMutableArray array];
            for (Candidate *item in s.items) {
                [choices addObject:item.consumed==key.length ? item.text : @""];
                if (choices.count==PageSize) break;
            }
            NSData *result=[NSJSONSerialization dataWithJSONObject:choices options:0 error:nil];
            if (!result) return 10;
            printf("%zu",count);
            if (lastWait) printf(",%u,%u,%u",attempts-prevAttempts,busy-prevBusy,expired-prevExpired);
            printf("\t%u\t%u\t%u\t",attempts,busy,expired);
            for (NSUInteger i=0;i<key.length;i++) printf(i ? " %.6f" : "%.6f",times[i]);
            fputc('\t',stdout);
            fwrite(result.bytes,1,result.length,stdout);
            fputc('\n',stdout);
            ++count;
        }
        free(buf);
        fprintf(stderr,"{\"rows\":%zu,\"startup_ms\":%.3f,\"before\":%.3f,\"warm\":%.3f,\"end\":%.3f}\n",
                count,startup,before,warm,memoryMiB());
        return 0;
    }
}
