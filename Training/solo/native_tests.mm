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
- (NSArray<NSNumber *> *)scores:(NSArray<NSString *> *)texts context:(NSString *)context key:(NSString *)key includeEos:(BOOL)includeEos {
    (void)key; (void)includeEos;
    return [self scores:texts context:context];
}
@end

static void prefixTest() {
    std::array<CandidateTree::Id,65536> ids{};
    for (int i=0; i<128; ++i) ids[i]=i;
    CandidateTree tree, reference;
    NSArray *original=@[@"abcd",@"abce",@"axyz"];
    assert(tree.pack(original,@"123456",3,ids));
    size_t before=tree.nodes.size();
    const CandidateTree::Id same[]={'a','b','c','x'}, near[]={'a','b','o','v'};
    const CandidateTree::Id far[]={'y','x','y','z'};
    assert(!tree.addPrefix(same,55));
    assert(!tree.addPrefix(far,before+2));
    assert(tree.nodes.size()==before && tree.batch==3);
    assert(tree.addPrefix(near,before+1));
    assert(tree.addPrefix(far,before+4));
    assert(reference.pack([original arrayByAddingObjectsFromArray:@[@"abov",@"yxyz"]],@"123456",3,ids));
    assert(tree.nodes==reference.nodes && tree.parents==reference.parents && tree.positions==reference.positions);
    assert(tree.choices==reference.choices && tree.steps==reference.steps && tree.lengths==reference.lengths);
    assert(tree.width==reference.width && tree.batch==reference.batch);

    qp_native::Prefix saved;
    saved.remember(tree,qp_native::Floats(tree.nodes.size()),1);
    assert(saved.shared(reference)==tree.nodes.size());
    reference.positions[4]++;
    assert(saved.shared(reference)==4);
    reference.parents[3]=0;
    assert(saved.shared(reference)==3);
    reference.nodes[2]++;
    assert(saved.shared(reference)==2);
    CandidateTree single, pair, triple;
    assert(single.pack(@[@"a"],@"",0,ids) && pair.pack(@[@"ab"],@"",0,ids) &&
           triple.pack(@[@"abc"],@"",0,ids));
    saved.remember(single,{0.f},1);
    assert(saved.shared(single)==1 && !saved.shared(pair) && !saved.shared(triple));
    saved.remember(pair,{0.f,0.f},1);
    assert(!saved.shared(single) && saved.shared(pair)==2 && saved.shared(triple)==1);
}

#if TARGET_OS_OSX
static void rowCacheTest() {
    using namespace qp_native;
    RowCache cache;
    std::array<Halves,maxLayers> kv;
    Floats hidden;
    auto check=[&](const Tree &tree,size_t offset,size_t expected,bool cancel=false,bool prepared=false) {
        const size_t n=tree.nodes.size();
        hidden.resize(offset);
        hidden.resize(n);
        for (size_t l=0;l<2;++l) {
            kv[l].resize(offset);
            kv[l].resize(n);
        }
        size_t computed=0;
        auto run=[&](const Tree &batch,size_t start) {
            computed+=n-start;
            for (size_t i=start;i<n;++i) {
                const auto p=batch.parents[i];
                assert(p<Tree::Id(i));
                const float parent=p<0 ? 0.f : float(kv[0][p]);
                hidden[i]=parent*3+batch.nodes[i]+batch.positions[i];
                for (size_t l=0;l<2;++l) kv[l][i]=Half(hidden[i]+l);
                if (cancel) return false;
            }
            return true;
        };
        assert(cache.update(tree,offset,1,1,2,hidden,kv,run,prepared)==!cancel);
        assert(computed==expected);
        if (cancel) return;
        for (size_t i=0;i<n;++i) {
            const auto p=tree.parents[i];
            const float value=(p<0 ? 0.f : hidden[p])*3+tree.nodes[i]+tree.positions[i];
            assert(hidden[i]==value && kv[0][i]==value && kv[1][i]==value+1);
        }
    };
    Tree tree;
    tree.nodes={2,5,7,6,7};
    tree.parents={-1,0,1,0,3};
    tree.positions={0,1,2,1,2};
    check(tree,0,5);
    check(tree,0,0);
    kv[1][0]+=1;
    bool fallback=false;
    assert(cache.update(tree,1,1,1,2,hidden,kv,[&](const Tree &,size_t start) {
        fallback=true;
        return start==1;
    }));
    assert(fallback);
    kv[1][0]-=1;
    check(tree,1,4,false,true);
    check(tree,1,0,false,true);
    check(tree,4,1);
    tree.nodes[4]++;
    check(tree,0,2); // Leave two rows in a batch when only one is new.
    tree.nodes[4]--;
    tree.nodes[1]=8; // Same child token under a different parent, then a cached branch.
    check(tree,1,2,true);
    check(tree,1,2);
    std::swap(tree.nodes[1],tree.nodes[3]);
    check(tree,0,0);
    tree.positions[1]++;
    check(tree,0,2);
    cache.clear();
    check(tree,0,5);
}
#endif

static void reuseTest(NSString *folder) {
    using namespace qp_native;
    QPNativeRank *model=[[QPNativeRank alloc] initWithFolder:folder];
    assert(model);
    auto net=model.network;
    const bool bnnsFp32=Projection::bnnsHasDeterministicFp32Accum();
    NSMutableArray<NSArray<NSNumber *> *> *defaultOutputs=[NSMutableArray array];
    for (int backend=0;backend<2;++backend) {
        net->temp.forceFp32MatMul=(backend==1);
        Prefix a,b;
        unsigned group=0;
        auto check=[&](Prefix &saved,NSArray<NSString *> *words,NSString *ctx) {
            ++group;
            Tree tree;
            assert(tree.pack(words,ctx,context,net->ids));
            const size_t sharedBefore=saved.shared(tree);
            // Overwrite the model's scratch buffers with a different request
            // between computing the reference and using the saved prefix.
            NSArray<NSNumber *> *expected=net->scores(tree);
            assert(expected.count==words.count);
            net->scores(@[@"工作",@"下班",@"回家"],@"今天");
            net->prefix=&saved;
            NSArray<NSNumber *> *actual=net->scores(tree);
            net->prefix=nullptr;
            assert(actual.count==words.count && saved.count<=Prefix::limit);
            for (NSUInteger i=0;i<expected.count;i++) {
                double expVal=expected[i].doubleValue, actVal=actual[i].doubleValue;
                double diff=std::abs(expVal-actVal);
                if (!(diff<.002)) {
                    fprintf(stderr,
                            "reuseTest parity mismatch (backend=%d bnnsFp32=%d group=%u item=%lu/%lu "
                            "nodes=%zu shared=%zu word=%s): expected=%.8f actual=%.8f diff=%.8f "
                            "bestExp=%lu bestAct=%lu\n",
                            backend,int(bnnsFp32),group,(unsigned long)i,(unsigned long)words.count,
                            tree.nodes.size(),sharedBefore,words[i].UTF8String,expVal,actVal,diff,
                            (unsigned long)bestIndex(expected),(unsigned long)bestIndex(actual));
                    assert(diff<.002);
                }
            }
            if (bestIndex(expected)!=bestIndex(actual)) {
                fprintf(stderr,
                        "reuseTest bestIndex mismatch (backend=%d bnnsFp32=%d group=%u): bestExp=%lu bestAct=%lu\n",
                        backend,int(bnnsFp32),group,(unsigned long)bestIndex(expected),(unsigned long)bestIndex(actual));
                assert(bestIndex(expected)==bestIndex(actual));
            }
            if (backend==0) {
                [defaultOutputs addObject:expected];
            } else {
                NSArray<NSNumber *> *ref=defaultOutputs[group-1];
                for (NSUInteger i=0;i<expected.count;i++) {
                    double crossDiff=std::abs(ref[i].doubleValue-expected[i].doubleValue);
                    if (!(crossDiff<.002)) {
                        fprintf(stderr,
                                "reuseTest BNNS vs SGEMM mismatch (bnnsFp32=%d group=%u item=%lu word=%s): "
                                "default=%.8f fp32Gemm=%.8f diff=%.8f\n",
                                int(bnnsFp32),group,(unsigned long)i,words[i].UTF8String,
                                ref[i].doubleValue,expected[i].doubleValue,crossDiff);
                        assert(crossDiff<.002);
                    }
                }
            }
        };
        check(a,@[@"编译",@"变异"],@"病毒发生了");
        check(b,@[@"编译",@"变异"],@"这段代码还没有");
        check(a,@[@"编辑",@"变化"],@"病毒发生了"); // Only the final choices changed.
        check(a,@[@"编辑器",@"变化了",@"变异了"],@"病毒发生了");
        check(a,@[@"变化",@"编辑"],@"病毒发生了");
        check(b,@[@"变异",@"编译"],@"昨天");
        check(b,@[@"变",@"编"],@"");
        check(b,@[@"变异",@"编译"],@"");
        check(b,@[@"变异了",@"编译"],@"");
        check(b,@[@"今天没有时间开会",@"明天下午一起去吃饭",@"晚上回家再说",@"下周再安排一次",
                  @"这个方案还可以继续调整",@"先把最重要的问题记下来",@"大家讨论之后再做决定",@"如果来不及就改到后天",
                  @"收到通知以后马上回复他",@"请把最新的材料发给大家",@"下午三点准时在会议室见",@"有什么不清楚的地方随时问"],
              @"刚刚接到对方的消息说需要重新商量这次会议时间");
        assert(b.count==Prefix::limit);
        a.abandoned.store(true);
        net->prefix=&a;
        assert(!net->scores(@[@"打字",@"大字"],@"我在").count);
        net->prefix=nullptr;
        a.abandoned.store(false);
        check(a,@[@"打字",@"大字"],@"我在");
    }
    net->temp.forceFp32MatMul=false;
    printf("Prefix cache parity OK (%s)\n",
           bnnsFp32 ? "AMX-BNNS + forced FP32-SGEMM cross-checked" : "FP32-SGEMM fallback active");
}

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
    NSArray *out=rankTails(probe,@"",@"diandeng",words);
    assert(out.count==words.count && out[0]==words[1] && out[1]==words[0]);
    assert(!probe.left.length && [probe.seen isEqual:(@[ @"点等",@"电灯",@"点灯",@"点登" ])]);
    NSArray *single=@[words[0],words[3]];
    assert(rankTails(probe,@"",@"diandeng",single)==single);
    assert([probe.left isEqual:@"点"] && [probe.seen isEqual:(@[ @"等",@"登" ])]);
}

static void dualCombinationTest() {
    const unichar base[6] = {u'今', u'天', u'天', u'气', u'很', u'好'};
    std::vector<qp_readings::AnchoredCand> anchored;
    qp_readings::AnchoredCand a0{-2, 80, 0, u'明', {}};
    qp_readings::AnchoredCand a2{-1, 85, 2, u'空', {}};
    qp_readings::AnchoredCand a4{ 0, 90, 4, u'真', {}};
    std::memcpy(a0.text, base, sizeof(base)); a0.text[0] = u'明';
    std::memcpy(a2.text, base, sizeof(base)); a2.text[2] = u'空';
    std::memcpy(a4.text, base, sizeof(base)); a4.text[4] = u'真';
    anchored.push_back(a0);
    anchored.push_back(a2);
    anchored.push_back(a4);
    NSMutableArray<NSString *> *added = [NSMutableArray array];
    int count = qp_readings::emitAnchoredDualCombinations(anchored, base, 6, [&](const unichar *chars) {
        [added addObject:[NSString stringWithCharacters:chars length:6]];
    });
    assert(count == 3 && added.count == 3);
    assert([added[0] isEqual:@"明天空气很好"]);
    assert([added[1] isEqual:@"明天天气真好"]);
    assert([added[2] isEqual:@"今天空气真好"]);
}

int main(int argc,char **argv) {
    @autoreleasepool {
        decodeTest();
        prefixTest();
#if TARGET_OS_OSX
        rowCacheTest();
#endif
        if (argc>1) reuseTest(@(argv[1]));
        pairTest();
        dualCombinationTest();
        puts("Native worker stall, exceptional cleanup and whole-word candidates OK");
    }
}
