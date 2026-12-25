#pragma once
#import <Accelerate/Accelerate.h>
#import <CommonCrypto/CommonDigest.h>
#include "CandidateTree.hpp"
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstring>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>

// Standalone Apple Silicon runtime. Called serially on the SmartRanker worker.
// The shared character table and projection weights stay quantized. All
// six layers reuse one layer's worth of half-precision projection buffers.
namespace qp_native {
using Half=_Float16;
using Floats=std::vector<float>;
using Halves=std::vector<Half>;
using Tree=CandidateTree;
constexpr size_t vocab=12288, positions=32, context=20, layers=6, head=64, group=64;

// QPCAUS04 stores a positive binary16 scale followed (after all the scales)
// by 32 packed bytes per group. The first channel is the low nibble.
struct Packed4 {
    std::vector<uint8_t> values;
    Floats scales;
    float value(size_t i) const {
        int code=(values[i/2] >> (4*(i&1)))&15;
        return (code-8)*scales[i/group];
    }
};

inline NSString *checksum(NSData *data) {
    if (!data || data.length>UINT32_MAX) return nil;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes,static_cast<CC_LONG>(data.length),digest);
    char hex[2*CC_SHA256_DIGEST_LENGTH+1]{};
    for (size_t i=0;i<CC_SHA256_DIGEST_LENGTH;i++) {
        hex[2*i]="0123456789abcdef"[digest[i]>>4];
        hex[2*i+1]="0123456789abcdef"[digest[i]&15];
    }
    return [NSString stringWithUTF8String:hex];
}

struct Reader {
    const unsigned char *data;
    size_t left;
    bool four=false;
    explicit Reader(NSData *file):data(static_cast<const unsigned char *>(file.bytes)),left(file.length) {}
    void get(void *dest,size_t bytes) {
        if (bytes>left) throw std::runtime_error("Truncated QingPin model");
        std::memcpy(dest,data,bytes);
        data+=bytes;
        left-=bytes;
    }
    Floats numbers(size_t count) {
        Floats v(count);
        get(v.data(),count*sizeof(float));
        for (float x:v)
            if (!std::isfinite(x) || std::abs(x)>1024.f) throw std::runtime_error("Invalid model data");
        return v;
    }
    Packed4 read4(size_t count) {
        if (count%group) throw std::runtime_error("Incomplete quantization group");
        Halves input(count/group);
        get(input.data(),input.size()*sizeof(Half));
        Packed4 result;
        result.scales.assign(input.begin(),input.end());
        for (float scale:result.scales)
            if (!(scale>0.f && scale<=1024.f)) throw std::runtime_error("Invalid group scale");
        result.values.resize(count/2);
        get(result.values.data(),result.values.size());
        return result;
    }
};

struct Buffer {
    Floats state,attention;
    Halves a,b,qkv,out,up,down;
    std::vector<uint8_t> work;
    void reserve(size_t count,size_t d,size_t h) {
        state.resize(count*d);
        attention.resize(count*d);
        a.resize(count*std::max(h,3*d));
        b.resize(count*std::max(h,3*d));
    }
    void *scratch(ssize_t bytes) {
        if (bytes<0 || bytes>32*1024*1024) throw std::runtime_error("Unsupported matrix layout");
        if (work.size()<size_t(bytes)+64) work.resize(bytes+64);
        return reinterpret_cast<void *>((reinterpret_cast<uintptr_t>(work.data())+63)&~uintptr_t(63));
    }
};

struct Projection4 {
    std::vector<uint8_t> packed;
    Halves scales;

    // Convert once from files grouped along the input axis to blocks of
    // 32 outputs. Keep both nibbles occupied while writing consecutive rows.
    void read(Reader &src,size_t in,size_t out) {
        if (in%group || out%32) throw std::runtime_error("Invalid projection shape");
        const auto weight=src.read4(in*out);
        packed.resize(in*out/2);
        scales.resize(in*out/group);
        for (size_t first=0;first<in;first+=group) {
            for (size_t j=0;j<out;j++)
                scales[(first/group)*out+j]=weight.scales[(j*in+first)/group];
            for (size_t tile=0;tile<out;tile+=32) {
                for (size_t k=0;k<16;k++) {
                    const auto *lo=weight.values.data()+((tile+k)*in+first)/2;
                    const auto *hi=lo+8*in;
                    for (size_t i=0;i<group;i++) {
                        unsigned shift=4*(i&1);
                        packed[((first+i)*out+tile)/2+k]=uint8_t(
                            ((lo[i/2]>>shift)&15) | ((hi[i/2]>>shift)<<4));
                    }
                }
            }
        }
    }

    void expand(Half *dest,size_t in,size_t out) const {
        using Bytes=uint8_t __attribute__((ext_vector_type(16)));
        using Signed=int8_t __attribute__((ext_vector_type(16)));
        using Values=Half __attribute__((ext_vector_type(16)));
        const auto *codes=packed.data();
        const Half *scale=scales.data();
        for (size_t first=0;first<in;first+=group,scale+=out) {
            for (size_t i=0;i<group;i++) {
                for (size_t j=0;j<out;j+=32,codes+=16,dest+=32) {
                    Bytes x;
                    Values a,b;
                    std::memcpy(&x,codes,sizeof(x));
                    std::memcpy(&a,scale+j,sizeof(a));
                    std::memcpy(&b,scale+j+16,sizeof(b));
                    Values lo=__builtin_convertvector(Signed((x&15)-8),Values)*a;
                    Values hi=__builtin_convertvector(Signed((x>>4)-8),Values)*b;
                    std::memcpy(dest,&lo,sizeof(lo));
                    std::memcpy(dest+16,&hi,sizeof(hi));
                }
            }
        }
    }
};

struct Projection {
    size_t input=0,output=0;
    std::vector<int8_t> codes;
    Halves scales;
    Projection4 compact;
    Floats bias;
    void read(Reader &src,size_t in,size_t out) {
        input=in;
        output=out;
        if (src.four) {
            compact.read(src,in,out);
        } else {
            auto scale=src.numbers(out);
            for (float s:scale)
                if (!(s>0.f && s<512.f)) throw std::runtime_error("Invalid projection scale");
            scales.assign(scale.begin(),scale.end());
            codes.resize(in*out);
            src.get(codes.data(),codes.size());
        }
        bias=src.numbers(out);
    }
    void expand8(Half *dest) const {
        using Signed=int8_t __attribute__((ext_vector_type(16)));
        using Values=Half __attribute__((ext_vector_type(16)));
        const auto *p=codes.data();
        for (size_t i=0;i<input;i++) {
            for (size_t j=0;j<output;j+=16,p+=16,dest+=16) {
                Signed q;
                Values scale;
                std::memcpy(&q,p,sizeof(q));
                std::memcpy(&scale,scales.data()+j,sizeof(scale));
                Values v=__builtin_convertvector(q,Values)*scale;
                std::memcpy(dest,&v,sizeof(v));
            }
        }
    }
    static BNNSNDArrayDescriptor matrix(Half *x,size_t rows,size_t cols) {
        BNNSNDArrayDescriptor m{};
        m.layout=BNNSDataLayoutRowMajorMatrix;
        m.size[0]=cols;
        m.size[1]=rows;
        m.data_type=BNNSDataTypeFloat16;
        m.data=x;
        return m;
    }
    void unpack(Half *coefficients) const noexcept {
        if (codes.empty()) compact.expand(coefficients,input,output);
        else expand8(coefficients);
    }
    void multiply(size_t n,Half *x,Half *coefficients,Half *y,Buffer &buf) const {
        auto a=matrix(x,n,input);
        auto b=matrix(coefficients,input,output);
        auto c=matrix(y,n,output);
        BNNSFilterParameters params{};
        params.n_threads=1;
        // This direct interface also runs on the supported macOS 13 and 14.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        ssize_t need=BNNSMatMulWorkspaceSize(false,false,1.f,&a,&b,&c,&params);
        if (BNNSMatMul(false,false,1.f,&a,&b,&c,buf.scratch(need),&params))
            throw std::runtime_error("QingPin matrix multiplication failed");
#pragma clang diagnostic pop
    }
    void residual(size_t n,Half *x,Half *coefficients,Buffer &buf) const {
        multiply(n,x,coefficients,buf.b.data(),buf);
        for (size_t i=0;i<n;i++) {
            float *dst=buf.state.data()+i*output;
            const Half *row=buf.b.data()+i*output;
            for (size_t j=0;j<output;j++) dst[j]+=float(row[j])+bias[j];
        }
    }
};

// At most one decode job runs alongside the serial scorer. The helper reads
// immutable weights and writes only buffers the scorer is not currently using.
// Join on exceptional exits as well, before the scratch space can be reused.
struct Decode {
    using Clock=std::chrono::steady_clock;
    Clock::time_point &resume;
    dispatch_group_t pending=nullptr;
    bool active=false;
    explicit Decode(Clock::time_point &time): resume(time) {
        if (Clock::now()>=resume) pending=dispatch_group_create();
    }
    void begin(const Projection *a,Half *dst,const Projection *b,Half *next) {
        if (!pending) {
            a->unpack(dst);
            if (b) b->unpack(next);
            return;
        }
        active=true;
        dispatch_group_async(pending,dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
            a->unpack(dst);
            if (b) b->unpack(next);
        });
    }
    void join() {
        if (!active) return;
        const auto start=Clock::now();
        dispatch_group_wait(pending,DISPATCH_TIME_FOREVER);
        active=false;
        const auto stop=Clock::now();
        // On a busy machine, repeated queue delays can consume the 6 ms
        // budget. Finish this score synchronously and retry overlap later.
        if (stop-start>std::chrono::microseconds(200)) {
            pending=nullptr;
            resume=stop+std::chrono::milliseconds(100);
        }
    }
    ~Decode() { join(); }
};

struct Norm {
    Floats gain,offset;
    void read(Reader &src,size_t d) {
        gain=src.numbers(d);
        offset=src.numbers(d);
    }
    template<typename Value> void apply(size_t n,const float *x,Value *y) const {
#pragma clang fp reassociate(on)
        const size_t d=gain.size();
        for (size_t i=0;i<n;i++,x+=d,y+=d) {
            float sum=0.f,squares=0.f;
            for (size_t j=0;j<d;j++) {
                sum+=x[j];
                squares+=x[j]*x[j];
            }
            const float mu=sum/d;
            const float inv=1.f/std::sqrt(std::max(0.f,squares/d-mu*mu)+1e-5f);
            for (size_t j=0;j<d;j++) y[j]=(x[j]-mu)*inv*gain[j]+offset[j];
        }
    }
};

// A causal node only sees its ancestors. The composition owns the last
// prefix and its saved projections, never the shared model. The 32-node cap
// bounds extra FP16 keys/values and FP32 states to 224 KiB for the 8M model.
struct Prefix {
    static constexpr size_t limit=32;
    std::array<int64_t,limit> ids{},parents{},positions{};
    size_t count=0;
    std::array<Halves,layers> kv;
    Floats hidden;
    std::atomic_bool abandoned{false};

    size_t shared(const Tree &tree) const {
        // BNNS uses a different reduction for one-row projections. Never
        // reuse a scalar-row result in a batch (or vice versa). If only one
        // new row remains, recompute its predecessor in the same batch.
        const size_t size=tree.nodes.size();
        if ((count==1)!=(size==1)) return 0;
        size_t n=std::min(count,size),i=0;
        while (i<n && ids[i]==tree.nodes[i] && parents[i]==tree.parents[i] &&
               positions[i]==tree.positions[i]) ++i;
        return i && i+1==size ? i-1 : i;
    }
    void remember(const Tree &tree,const Floats &states,size_t d) {
        const auto kept=std::min(limit,tree.nodes.size());
        std::copy_n(tree.nodes.begin(),kept,ids.begin());
        std::copy_n(tree.parents.begin(),kept,parents.begin());
        std::copy_n(tree.positions.begin(),kept,positions.begin());
        hidden.reserve(limit*d);
        hidden.assign(states.begin(),states.begin()+kept*d);
        count=kept;
    }
};

struct Layer {
    Norm attnNorm,ffNorm;
    Projection qkv,out,up,down;
    void read(Reader &src,size_t d,size_t f) {
        attnNorm.read(src,d);
        qkv.read(src,d,3*d);
        out.read(src,d,d);
        ffNorm.read(src,d);
        up.read(src,d,f);
        down.read(src,f,d);
    }
    void attend(const Tree &tree,Buffer &buf,size_t offset,Halves *savedKV,size_t keep) {
#pragma clang fp reassociate(on)
        size_t n=tree.nodes.size(), d=out.input;
        // Reuse the previous keys and values for shared ancestors. Dense
        // projections only evaluate new rows. The attention loop still sees
        // the complete ancestor path at its original node indices.
        attnNorm.apply(n-offset,buf.state.data(),buf.a.data());
        qkv.multiply(n-offset,buf.a.data(),buf.qkv.data(),buf.b.data()+3*d*offset,buf);
        if (savedKV) {
            size_t kept=std::min(keep,n);
            savedKV->reserve(2*d*Prefix::limit);
            if (savedKV->size()<2*d*kept) savedKV->resize(2*d*kept);
            for (size_t i=0;i<kept;i++) {
                Half *kv=buf.b.data()+(3*i+1)*d;
                Half *saved=savedKV->data()+2*i*d;
                if (i<offset) std::copy_n(saved,2*d,kv);
                else std::copy_n(kv,2*d,saved);
            }
        }
        // Precompute only valid ancestor indices. Each head has exactly 64 features.
        for (size_t i=offset;i<n;i++) {
            size_t ancestor[context+25],k=0;
            for (int64_t j=i;j>=0;j=tree.parents[j]) ancestor[k++]=size_t(j);
            for (size_t h=0;h<d;h+=head) {
                float q[head];
                float logits[context+25];
                float maximum=-INFINITY;
                const Half *query=buf.b.data()+i*3*d+h;
                for (size_t r=0;r<head;r++) q[r]=float(query[r])+qkv.bias[h+r];
                for (size_t p=0;p<k;p++) {
                    const Half *key=buf.b.data()+ancestor[p]*3*d+d+h;
                    float dot=0.f;
                    // The key bias is constant across all ancestors and cancels in softmax.
                    for (size_t r=0;r<head;r++) dot+=q[r]*float(key[r]);
                    logits[p]=dot*.125f;
                    maximum=std::max(maximum,logits[p]);
                }
                float total=0.f;
                for (size_t p=0;p<k;p++) {
                    logits[p]=std::exp(logits[p]-maximum);
                    total+=logits[p];
                }
                float weighted[head]{};
                for (size_t p=0;p<k;p++) {
                    const Half *v=buf.b.data()+ancestor[p]*3*d+2*d+h;
                    const float prob=logits[p]/total;
                    for (size_t r=0;r<head;r++) weighted[r]+=prob*float(v[r]);
                }
                for (size_t r=0;r<head;r++) buf.a[(i-offset)*d+h+r]=weighted[r]+qkv.bias[2*d+h+r];
            }
        }
    }
    void apply(const Tree &tree,Buffer &buf,const Halves &gelu,Decode &job,const Layer *next,
               size_t offset,Halves *savedKV,size_t keep) {
        size_t n=tree.nodes.size()-offset;
        job.begin(&out,buf.out.data(),&up,buf.up.data());
        attend(tree,buf,offset,savedKV,keep);
        job.join();
        // Attention has consumed qkv, so that slot can hold the next layer.
        job.begin(&down,buf.down.data(),next ? &next->qkv : nullptr,buf.qkv.data());
        out.residual(n,buf.a.data(),buf.out.data(),buf);
        ffNorm.apply(n,buf.state.data(),buf.a.data());
        up.multiply(n,buf.a.data(),buf.up.data(),buf.b.data(),buf);
        for (size_t i=0;i<n;i++) {
            const Half *src=buf.b.data()+i*up.output;
            Half *dst=buf.a.data()+i*up.output;
            for (size_t j=0;j<up.output;j++) {
                Half x=float(src[j])+up.bias[j];
                uint16_t index;
                std::memcpy(&index,&x,sizeof(index));
                dst[j]=gelu[index];
            }
        }
        job.join();
        down.residual(n,buf.a.data(),buf.down.data(),buf);
    }
};

struct Model {
    std::array<int64_t,65536> ids;
    size_t d,f;
    std::vector<int8_t> tokens;
    Packed4 packed;
    bool four;
    Floats scales,pos,bias;
    Norm finalNorm;
    std::array<Layer,layers> blocks;
    Halves gelu;
    Buffer temp;
    // Borrowed only while scoring on the serial worker.
    Prefix *prefix=nullptr;
    Decode::Clock::time_point resume{};

    explicit Model(NSData *bytes) {
        ids.fill(1);
        Reader src(bytes);
        char name[8];
        uint32_t config[6];
        src.get(name,sizeof(name));
        src.get(config,sizeof(config));
        d=config[0];
        f=config[1];
        src.four=four=!std::memcmp(name,"QPCAUS04",8);
        if ((!four && std::memcmp(name,"QPCAUS01",8)) || !((d==256 && f==1024) || (d==384 && f==1664)) ||
            config[2]!=layers || config[3]!=positions || config[4]!=vocab || config[5]!=context)
            throw std::runtime_error("Unknown QingPin weight format");
        if (four) {
            packed=src.read4(vocab*d);
        } else {
            scales=src.numbers(vocab);
            tokens.resize(vocab*d);
            src.get(tokens.data(),tokens.size());
        }
        pos=src.numbers(positions*d);
        bias=src.numbers(vocab);
        for (auto &block:blocks) block.read(src,d,f);
        finalNorm.read(src,d);
        if (src.left) throw std::runtime_error("Unexpected trailing bytes");
        temp.qkv.resize(3*d*d);
        temp.out.resize(d*d);
        temp.up.resize(d*f);
        temp.down.resize(f*d);
        // Exact GELU for each representable finite half input, rounded to half.
        gelu.resize(65536);
        for (size_t i=0;i<gelu.size();i++) {
            uint16_t bits=i;
            Half x;
            std::memcpy(&x,&bits,sizeof(bits));
            float v=x;
            gelu[i]=std::isfinite(v) ? .5f*v*(1.f+std::erf(v*.7071067812f)) : v;
        }
    }

    float tokenScore(size_t node,size_t token) const {
#pragma clang fp reassociate(on)
        const float *h=temp.attention.data()+node*d;
        float logit=0.f;
        if (four) {
            for (size_t k=0;k<d;k++) logit+=h[k]*packed.value(token*d+k);
        } else {
            const int8_t *emb=tokens.data()+token*d;
            for (size_t k=0;k<d;k++) logit+=h[k]*emb[k];
            logit*=scales[token];
        }
        return logit+bias[token]-12.f;
    }

    NSArray *scores(NSArray<NSString *> *words,NSString *ctx) {
        Tree tree;
        if (!tree.pack(words,ctx,context,ids)) return @[];
        return scores(tree);
    }

    NSArray *scores(const Tree &tree) {
#pragma clang fp reassociate(on)
        const size_t n=tree.nodes.size();
        if (prefix && prefix->abandoned.load(std::memory_order_relaxed)) return @[];
        const size_t offset=prefix ? prefix->shared(tree) : 0;
        temp.reserve(n,d,f);
        if (offset) std::copy_n(prefix->hidden.begin(),offset*d,temp.attention.begin());
        if (offset<n) {
            // Invalidate before changing any entry. Cancellation and errors
            // must never publish an incomplete prefix for a later keystroke.
            if (prefix) prefix->count=0;
            if (!update(tree,offset)) return @[];
            if (prefix) prefix->remember(tree,temp.attention,d);
        }
        return scoreTokens(tree);
    }

    // A constrained search appends up to 12 nodes per step. Its cache is
    // local to that search and must never overwrite the normal prefix state.
    bool update(const Tree &tree,size_t offset,std::array<Halves,layers> *search=nullptr) {
#pragma clang fp reassociate(on)
        const size_t n=tree.nodes.size();
        for (size_t i=offset;i<n;i++) {
            auto tok=tree.nodes[i];
            auto position=std::min(size_t(tree.positions[i]),positions-1);
            if (four) {
                for (size_t j=0;j<d;j++)
                    temp.state[(i-offset)*d+j]=packed.value(tok*d+j)+pos[position*d+j];
            } else {
                const float scale=scales[tok];
                for (size_t j=0;j<d;j++)
                    temp.state[(i-offset)*d+j]=tokens[tok*d+j]*scale+pos[position*d+j];
            }
        }
        Decode job(resume);
        blocks.front().qkv.unpack(temp.qkv.data());
        for (size_t i=0;i<layers;i++) {
            if (prefix && prefix->abandoned.load(std::memory_order_relaxed)) return false;
            auto *cache=search ? search : (prefix ? &prefix->kv : nullptr);
            blocks[i].apply(tree,temp,gelu,job,i+1<layers ? &blocks[i+1] : nullptr,
                            offset,cache ? &(*cache)[i] : nullptr,search ? n : Prefix::limit);
        }
        finalNorm.apply(n-offset,temp.state.data(),temp.attention.data()+offset*d);
        return true;
    }

    NSArray *scoreTokens(const Tree &tree) const {
#pragma clang fp reassociate(on)
        NSMutableArray *result=[NSMutableArray arrayWithCapacity:tree.batch];
        for (int64_t i=0;i<tree.batch;i++) {
            float sum=0.f;
            for (int64_t j=0;j<tree.lengths[i];j++) {
                auto cell=i*tree.width+j;
                sum+=tokenScore(tree.steps[cell],tree.choices[cell]);
            }
            if (!std::isfinite(sum)) return @[];
            [result addObject:@(sum/tree.lengths[i])];
        }
        return result;
    }
};
}

@interface QPNativeRank : NSObject
- (instancetype)initWithFolder:(NSString *)folder;
- (NSArray<NSNumber *> *)scores:(NSArray<NSString *> *)words context:(NSString *)ctx;
- (NSArray<NSNumber *> *)scores:(NSArray<NSString *> *)words context:(NSString *)ctx tree:(const CandidateTree *)tree;
@property(nonatomic,readonly) qp_native::Model *network;
@property(nonatomic,readonly) NSData *pairs;
@property(nonatomic,readonly) NSMutableDictionary<NSString *,NSData *> *syllableCache;
@end

@implementation QPNativeRank {
    std::unique_ptr<qp_native::Model> _runner;
}
- (instancetype)initWithFolder:(NSString *)folder {
    if (!(self=[super init])) return nil;
    auto data=[&](NSString *name) {
        return [NSData dataWithContentsOfFile:[folder stringByAppendingPathComponent:name]
                                     options:NSDataReadingMappedIfSafe error:nil];
    };
    auto json=[](NSData *file) -> NSDictionary * {
        id obj=file ? [NSJSONSerialization JSONObjectWithData:file options:0 error:nil] : nil;
        return [obj isKindOfClass:NSDictionary.class] ? obj : nil;
    };
    NSDictionary *meta=json(data(@"model.json"));
    NSData *vocab=data(@"vocab.json"), *weights=data(@"lm.qpc");
    if (![meta[@"format"] isEqual:@"qingpin-native-v1"] || ![meta[@"version"] isEqual:@1] ||
        ![meta[@"context_chars"] isEqual:@20] || weights.length>20*1024*1024 || vocab.length>512*1024 ||
        ![meta[@"graph"] isEqual:qp_native::checksum(weights)] ||
        ![meta[@"vocabulary"] isEqual:qp_native::checksum(vocab)]) return nil;
    NSArray *tokens=json(vocab)[@"tokens"];
    if (![tokens isKindOfClass:NSArray.class] || tokens.count!=qp_native::vocab ||
        ![tokens[2] isEqual:@"<bos>"]) return nil;
    try {
        _runner=std::make_unique<qp_native::Model>(weights);
        if (![meta[@"size"] isEqual:(_runner->d==256 ? @"8m" : @"16m")]) return nil;
        if (![meta[@"quantization"] isEqual:(_runner->four ? @"int4-block64-fp16-matmul" :
                                                             @"int8-weights-fp16-matmul")]) return nil;
        for (size_t i=4;i<tokens.count;i++) {
            NSString *c=tokens[i];
            if (![c isKindOfClass:NSString.class] || c.length!=1) return nil;
            unichar code=[c characterAtIndex:0];
            if (code<0x4e00 || code>0x9fff || _runner->ids[code]!=1) return nil;
            _runner->ids[code]=i;
        }
    } catch (const std::exception &) { return nil; }
    if (!_runner->four && _runner->d==256) {
        NSString *path=[folder.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"pairs.qpl"];
        NSData *pairs=[NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
        // Only the validated QPL1 table may be indexed. Older/partial installs
        // continue to use their original candidate pool.
        if (pairs.length==992940 && [qp_native::checksum(pairs) isEqual:
            @"51319f77bd3dba6455c4972f62bb66bb904aec23a37e0dff45ed2fd4c5d4ee5d"]) {
            _pairs=pairs;
            _syllableCache=[NSMutableDictionary dictionary];
        }
    }
    return self;
}
- (qp_native::Model *)network { return _runner.get(); }
- (NSArray<NSNumber *> *)scores:(NSArray<NSString *> *)words context:(NSString *)ctx {
    return [self scores:words context:ctx tree:nullptr];
}
- (NSArray<NSNumber *> *)scores:(NSArray<NSString *> *)words context:(NSString *)ctx tree:(const CandidateTree *)tree {
    try { return tree ? _runner->scores(*tree) : _runner->scores(words,ctx); }
    catch (const std::exception &) { return @[]; }
}
@end
