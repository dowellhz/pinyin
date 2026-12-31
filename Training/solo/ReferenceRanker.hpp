// Offline comparisons only. Included by the training build of SmartRanker.mm.
#pragma once
#include <dlfcn.h>
#define ORT_API_MANUAL_INIT
#include <onnxruntime_cxx_api.h>
#include <algorithm>
#include <array>
#include <vector>
#include <cmath>

using Id = int64_t;
using Vec = std::vector<Id>;

namespace {
struct Network {
    Ort::Env env{ORT_LOGGING_LEVEL_ERROR, "QingPin"};
    Ort::Session session{nullptr};
    Ort::MemoryInfo cpu = Ort::MemoryInfo::CreateCpu(OrtArenaAllocator, OrtMemTypeDefault);
    std::array<Id,65536> ids;
    const bool independent;
    explicit Network(NSString *path, bool standalone=false) : independent(standalone) {
        env.DisableTelemetryEvents();
        ids.fill(1);
        Ort::SessionOptions options;
        options.SetIntraOpNumThreads(2);
        options.AddConfigEntry("session.intra_op.allow_spinning","0");
        options.DisableCpuMemArena();
        session = Ort::Session(env,path.fileSystemRepresentation,options);
    }

    template<class T>
    Ort::Value tensor(T *data, size_t count, std::initializer_list<Id> shape) {
        return Ort::Value::CreateTensor<T>(cpu,data,count,shape.begin(),shape.size());
    }

    // Both graphs score the context and candidate tree in one pass.
    // Each branch can see its ancestors but never a sibling's text.
    NSArray *predict(NSArray<NSString *> *words, NSString *ctx) {
        CandidateTree tree;
        if (!tree.pack(words,ctx,independent ? 20 : 64,ids)) return @[];
        Id n=tree.nodes.size();
        std::unique_ptr<bool[]> mask(new bool[n*n]());
        for (Id i=0; i<n; i++)
            for (Id j=i; j>=0; j=tree.parents[j]) mask[i*n+j]=true;

        float empty=0;
        const char *names[]={"cache_k","cache_v","cache_h","cache_z","nodes","positions",
                             "visible","candidates","steps","lengths"};
        Ort::Value feed[]={
            tensor(&empty,0,{6,4,0,64}),tensor(&empty,0,{6,4,0,64}),
            tensor(&empty,0,{0,256}),tensor(&empty,0,{0}),
            tensor(tree.nodes.data(),n,{n}),tensor(tree.positions.data(),n,{n}),tensor(mask.get(),n*n,{n,n}),
            tensor(tree.choices.data(),tree.batch*tree.width,{tree.batch,tree.width}),tensor(tree.steps.data(),tree.batch*tree.width,{tree.batch,tree.width}),
            tensor(tree.lengths.data(),tree.batch,{tree.batch})};
        const char *target="scores";
        // Only the older graph has cache inputs. The standalone model is stateless.
        size_t offset=independent ? 4 : 0;
        auto out=session.Run(Ort::RunOptions{nullptr},names+offset,feed+offset,10-offset,&target,1);
        if (out[0].GetTensorTypeAndShapeInfo().GetElementCount() != size_t(tree.batch)) return @[];
        const float *scores=out[0].GetTensorData<float>();
        NSMutableArray *result=[NSMutableArray array];
        for (Id i=0; i<tree.batch; i++) {
            if (!std::isfinite(scores[i])) return @[];
            [result addObject:@(scores[i])];
        }
        return result;
    }
};
#include "CompactRanker.hpp"
}

// Avoid a hard dependency at process startup. Keep the library loaded for
// the lifetime of the C++ API, but release the session and weights on disable.
static BOOL loadRuntime(NSString *path) {
    static const OrtApi *api;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *handle=dlopen(path.fileSystemRepresentation,RTLD_LOCAL | RTLD_NOW);
        if (!handle) return;
        auto base=reinterpret_cast<decltype(&OrtGetApiBase)>(dlsym(handle,"OrtGetApiBase"));
        if (!base) return;
        api=base()->GetApi(ORT_API_VERSION);
        if (api) Ort::InitApi(api);
    });
    return api!=nullptr;
}

@interface LocalRank : NSObject
- (instancetype)initWithFolder:(NSString *)folder compact:(NSString *)compact;
@property(nonatomic, readonly) BOOL hasCompact;
@end

@implementation LocalRank {
    std::unique_ptr<Network> _network;
    std::unique_ptr<CompactRanker> _compact;
}
- (instancetype)initWithFolder:(NSString *)folder {
    return [self initWithFolder:folder compact:[folder stringByAppendingPathComponent:@"Compact"]];
}
- (BOOL)hasCompact { return _compact!=nullptr; }
- (instancetype)initWithFolder:(NSString *)folder compact:(NSString *)compact {
    if (!(self=[super init])) return nil;
    NSData *data=[NSData dataWithContentsOfFile:[folder stringByAppendingPathComponent:@"vocab.json"]];
    if (!data) return nil;
    id json=[NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![json isKindOfClass:NSDictionary.class]) return nil;
    NSArray *vocab=json[@"tokens"];
    if (![vocab isKindOfClass:NSArray.class] || vocab.count!=12288) return nil;
    NSData *metadata=[NSData dataWithContentsOfFile:[folder stringByAppendingPathComponent:@"model.json"]];
    id config=metadata ? [NSJSONSerialization JSONObjectWithData:metadata options:0 error:nil] : nil;
    if (metadata && ![config isKindOfClass:NSDictionary.class]) return nil;
    BOOL standalone=[config[@"format"] isEqual:@"qingpin-causal-v1"];
    if (config[@"format"] && !standalone) return nil;
    if (standalone && (![config[@"context_chars"] isEqual:@20] ||
                       ![config[@"version"] isEqual:@1] || ![vocab[2] isEqual:@"<bos>"])) return nil;
    NSString *graph=standalone ? @"lm.onnx" : @"lm_step.ort";
    try {
        _network=std::make_unique<Network>([folder stringByAppendingPathComponent:graph],standalone);
        if (_network->session.GetInputCount()!=(standalone ? 6u : 10u) || !_network->session.GetOutputCount()) return nil;
        for (NSUInteger i=0; i<vocab.count; i++) {
            NSString *token=vocab[i];
            if (![token isKindOfClass:NSString.class]) return nil;
            if (token.length==1) _network->ids[[token characterAtIndex:0]]=i;
        }
    } catch (const std::exception &) { return nil; }
    if (!standalone && compact && [[NSFileManager defaultManager] fileExistsAtPath:[compact stringByAppendingPathComponent:@"small.json"]]) {
        try { _compact=std::make_unique<CompactRanker>(compact); }
        catch (const std::exception &) { _compact.reset(); }
    }
    return self;
}
- (NSArray<NSNumber *> *)scores:(NSArray<NSString *> *)words context:(NSString *)context {
    try { return _compact ? _compact->combined(_network.get(),words,context) : _network->predict(words,context); }
    catch (const std::exception &) { return @[]; }
}
@end
