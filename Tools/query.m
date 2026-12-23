#import "Engine.h"
#import <mach/mach.h>

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc < 3) return 2;
        Engine *engine = [[Engine alloc] initWithPath:@(argv[1])];
        if (!engine) return 1;
        int rounds = getenv("BENCH") ? 200 : 1;
        double start = NSProcessInfo.processInfo.systemUptime;
        int keys = 0;
        for (int j = 0; j < rounds; j++) {
            for (int i = 2; i < argc; i++) {
                NSString *s = @(argv[i]);
                for (NSUInteger k = rounds == 1 ? s.length : 1; k <= s.length; k++) @autoreleasepool {
                    NSArray<Candidate *> *list = [engine lookup:[s substringToIndex:k]];
                    ++keys;
                    if (rounds == 1) {
                        printf("%s", argv[i]);
                        for (NSUInteger m = 0; m < MIN(10, list.count); m++)
                            printf(" %s", list[m].text.UTF8String);
                        puts("");
                    }
                }
            }
        }
        if (rounds > 1) {
            double elapsed = NSProcessInfo.processInfo.systemUptime - start;
            struct task_vm_info vm;
            mach_msg_type_number_t size = TASK_VM_INFO_COUNT;
            if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &size) != KERN_SUCCESS) return 3;
            printf("%d keys, %.3f ms/key, phys_footprint %.2f MiB, resident %.2f MiB\n", keys,
                   elapsed*1000/keys, vm.phys_footprint/1048576., vm.resident_size/1048576.);
        }
    }
}
