// Standalone correctness tests. The simulated stall is confined to this binary.
#import <Foundation/Foundation.h>
#include <cassert>

static void deferred(dispatch_group_t group,dispatch_queue_t queue,dispatch_block_t block) {
    dispatch_group_enter(group);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_MSEC),queue,^{
        block();
        dispatch_group_leave(group);
    });
}
#define dispatch_group_async deferred
#import "../../Sources/SmartRanker.mm"
#undef dispatch_group_async

static void decodeTest() {
    using namespace qp_native;
    Projection p;
    p.input=16;
    p.output=32;
    p.codes.assign(512,4);
    p.scales.assign(32,.25f);
    Halves a(512),b(512);
    Decode::Clock::time_point resume{};
    Decode stage(resume);
    stage.begin(&p,a.data(),nullptr,nullptr);
    assert(stage.active);
    stage.join();
    assert(!stage.active && !stage.pending);
    stage.begin(&p,a.data(),&p,b.data());
    assert(!stage.active);
    for (size_t i=0;i<512;++i) assert(a[i]==1 && b[i]==1);

    // A new call in the cooldown interval also avoids the helper.
    resume=Decode::Clock::now()+std::chrono::seconds(1);
    Decode quiet(resume);
    assert(!quiet.pending);
    // Exceptional exit when a job is scheduled must still join the group.
    resume={};
    a.assign(512,0);
    try {
        Decode scheduled(resume);
        scheduled.begin(&p,a.data(),nullptr,nullptr);
        throw std::runtime_error("simulated error");
    } catch (const std::runtime_error &) {}
    for (Half v:a) assert(v==1);
}

@interface WordProbe : QPNativeRank
@property(nonatomic,copy) NSArray *seen;
@property(nonatomic,copy) NSString *left;
@end
@implementation WordProbe
- (NSArray *)scores:(NSArray<NSString *> *)texts context:(NSString *)context {
    self.left=context;
    self.seen=texts;
    NSMutableArray *scores=[NSMutableArray array];
    for (NSString *s in texts) [scores addObject:[s isEqual:@"电灯"] ? @2 : @0];
    return scores;
}
@end

static void pairTest() {
    WordProbe *probe=[WordProbe new];
    NSMutableArray *words=[NSMutableArray array];
    for (NSString *s in @[@"点等",@"电灯",@"点灯",@"点登",@"电影",@"点",@"典当",@"店等"]) {
        Candidate *c=[Candidate new];
        c.text=s;
        c.consumed=8;
        [words addObject:c];
    }
    [(Candidate *)words[0] setSentencePrefixLength:1];
    [(Candidate *)words[3] setSentencePrefixLength:1];
    [(Candidate *)words[4] setCorrected:YES];
    [(Candidate *)words[5] setConsumed:4];
    [(Candidate *)words[6] setComposedInitials:YES];
    [(Candidate *)words[7] setPersonalName:YES];
    NSArray *out=rankTails(probe,@"",words);
    assert(out.count==words.count && out[0]==words[1] && out[1]==words[0]);
    assert(!probe.left.length && [probe.seen isEqual:(@[ @"点等",@"电灯",@"点灯",@"点登" ])]);
    NSArray *single=@[words[0],words[3]];
    assert(rankTails(probe,@"",single)==single);
    assert([probe.left isEqual:@"点"] && [probe.seen isEqual:(@[ @"等",@"登" ])]);
}

int main() {
    @autoreleasepool {
        decodeTest();
        pairTest();
        puts("Native worker stall, exceptional cleanup and whole-word candidates OK");
    }
}
