// Private optional companion to Network. Only load bundled model resources.
#pragma once
struct CompactRanker {
    Ort::Env env{ORT_LOGGING_LEVEL_ERROR,"QingPinSmall"};
    Ort::Session session{nullptr};
    Ort::MemoryInfo memory=Ort::MemoryInfo::CreateCpu(OrtArenaAllocator,OrtMemTypeDefault);
    std::array<Id,65536> vocab;
    double power,weight,cost;
    Id contextLimit=23;

    explicit CompactRanker(NSString *folder) {
        auto obj=[&](NSString *file) -> NSDictionary * {
            NSData *bytes=[NSData dataWithContentsOfFile:[folder stringByAppendingPathComponent:file]];
            if (!bytes) throw std::runtime_error("Missing student file");
            NSDictionary *dict=[NSJSONSerialization JSONObjectWithData:bytes options:0 error:nil];
            if (![dict isKindOfClass:NSDictionary.class]) throw std::runtime_error("Invalid metadata");
            return dict;
        };
        NSDictionary *cfg=obj(@"small.json");
        for (NSString *key in @[@"power",@"weight",@"cost"])
            if (![cfg[key] isKindOfClass:NSNumber.class]) throw std::runtime_error("Invalid score configuration");
        if (cfg[@"context_limit"]) {
            if (![cfg[@"context_limit"] isKindOfClass:NSNumber.class])
                throw std::runtime_error("Invalid context limit");
            contextLimit=[cfg[@"context_limit"] longLongValue];
            if (contextLimit<1 || contextLimit>23) throw std::runtime_error("Invalid context limit");
        }
        power=[cfg[@"power"] doubleValue];
        weight=[cfg[@"weight"] doubleValue];
        cost=[cfg[@"cost"] doubleValue];
        if (!std::isfinite(weight) || weight<=0 || weight>1 || !std::isfinite(power) ||
            power<0 || power>1 || !std::isfinite(cost) || std::abs(cost)>1)
            throw std::runtime_error("Invalid compact calibration");
        NSDictionary *tokens=obj(@"small-vocab.json");
        if (tokens.count!=8192) throw std::runtime_error("Invalid vocabulary");
        vocab.fill(1);
        for (NSString *k in tokens) {
            if (![tokens[k] isKindOfClass:NSNumber.class]) throw std::runtime_error("Invalid vocabulary entry");
            Id token=[tokens[k] longLongValue];
            if (token<0 || token>=8192) throw std::runtime_error("Invalid token");
            if (k.length==1) vocab[[k characterAtIndex:0]]=token;
        }
        env.DisableTelemetryEvents();
        Ort::SessionOptions opts;
        opts.SetIntraOpNumThreads(1);
        opts.AddConfigEntry("session.intra_op.allow_spinning","0");
        session=Ort::Session(env,[folder stringByAppendingPathComponent:@"small.onnx"].fileSystemRepresentation,opts);
    }

    NSArray *score(NSArray<NSString *> *words,NSString *ctx) {
        Id n=words.count, width=0;
        if (n<2 || n>32) return nil;
        for (NSString *w in words) width=std::max(width,Id(w.length));
        if (width>24 || !width) return nil;
        Id prefix=std::min(Id(ctx.length),contextLimit);
        width+=prefix+1;
        Vec ids(n*width);
        for (Id i=0;i<n;++i) {
            Id *row=ids.data()+i*width;
            for (Id j=0;j<prefix;++j) row[j]=vocab[[ctx characterAtIndex:ctx.length-prefix+j]];
            row[prefix]=2;
            NSString *word=words[i];
            for (NSUInteger j=0;j<word.length;++j) row[prefix+1+j]=vocab[[word characterAtIndex:j]];
        }
        std::array<Id,2> shape{n,width};
        auto feed=Ort::Value::CreateTensor<Id>(memory,ids.data(),ids.size(),shape.data(),2);
        const char *input="ids",*output="scores";
        auto out=session.Run(Ort::RunOptions{nullptr},&input,&feed,1,&output,1);
        if (out[0].GetTensorTypeAndShapeInfo().GetElementCount()!=size_t(n)) return nil;
        const float *s=out[0].GetTensorData<float>();
        NSMutableArray *res=[NSMutableArray array];
        for (Id i=0;i<n;++i) {
            if (!std::isfinite(s[i])) return nil;
            [res addObject:@(s[i])];
        }
        return res;
    }

    NSArray *combined(Network *base,NSArray<NSString *> *words,NSString *ctx) {
        // The student only saw pools of two to eight full candidates.
        if (words.count<2 || words.count>8) return base->predict(words,ctx);
        __block NSArray *aux=nil;
        __block NSArray *ref=nil;
        dispatch_apply(2,dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^(size_t index) {
            @autoreleasepool {
                if (index==0) {
                    try { ref=base->predict(words,ctx); }
                    catch (const std::exception &) { ref=nil; }
                }
                else try { aux=this->score(words,ctx); }
                catch (const std::exception &) { aux=nil; }
            }
        });
        if (aux.count!=words.count || ref.count!=words.count) return ref ?: @[];
        double scale=weight/std::pow(double(words.firstObject.length),power);
        NSMutableArray *out=[NSMutableArray array];
        for (NSUInteger i=0;i<words.count;++i)
            [out addObject:@([ref[i] doubleValue]+scale*[aux[i] doubleValue]-cost*std::log(1.+i))];
        return out;
    }
};
