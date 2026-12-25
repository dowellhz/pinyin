#pragma once
#import "Engine.h"
#include "NativeRanker.hpp"
#include <map>
#include <numeric>
#include <set>

// Optional QPVAR001. This network sees only the letters of the current
// composition. All model and dictionary access runs on the ranker's worker.
namespace qp_variant {
using namespace qp_native;
using Key=std::string;
using Proposal=std::pair<Key,double>;
using Options=std::vector<Proposal>;
constexpr size_t dim=48, actions=54, classes=405, maxLetters=40, cutoff=6000;
constexpr unsigned hanStart=0x4e00, hanEnd=0xa000;

inline bool digraph(const Key &s) {
    return s.size()>=2 && s[1]=='h' && (s[0]=='z' || s[0]=='c' || s[0]=='s');
}

inline void check(bool ok) {
    if (!ok) throw std::runtime_error("Invalid QingPin spelling model");
}

struct Readings {
    std::vector<Key> syllables{""};
    std::set<Key> legal;
    std::map<Key,std::vector<uint16_t>> tokens;
    std::array<unichar,cutoff> chars{};
    // The start symbol is independent of input. Compute its logits and
    // attention state once, never from a user's text.
    std::array<Halves,layers> rootKV;
    Floats rootScores;
    std::vector<uint32_t> start;
    std::vector<uint16_t> ids;

    void prepare(Model &net) {
        Tree root;
        net.temp.reserve(1,net.d,net.f);
        check(net.update(root,0,&rootKV));
        rootScores.resize(cutoff);
        for (size_t i=4;i<cutoff;i++) rootScores[i]=net.tokenScore(0,i);
    }

    void read(Reader &src,const Model &net) {
        auto number=[&]() { uint16_t v; src.get(&v,2); return v; };
        const auto count=number(), total=number();
        check(classes-1<=count && count<=total && total<=512);
        for (unsigned i=1;i<=total;i++) {
            char value[7]; src.get(value,7);
            check(!value[6] && value[0] && std::strspn(value,"abcdefghijklmnopqrstuvwxyz")==std::strlen(value));
            syllables.emplace_back(value);
            if (i<=count) check(legal.insert(value).second);
        }
        start.reserve(hanEnd-hanStart+1);
        ids.reserve(32768);
        for (unsigned ch=hanStart;ch<hanEnd;ch++) {
            start.push_back(uint32_t(ids.size()));
            auto first=number();
            uint8_t n; src.get(&n,1);
            check(first<=count && n<=32);
            bool valid=!first;
            for (int i=0;i<n;i++) {
                auto id=number();
                check(id && id<=total);
                ids.push_back(id);
                if (id==first) valid=true;
            }
            check(valid);
            const int64_t token=net.ids[ch];
            if (!first || token<4 || token>=int64_t(cutoff)) continue;
            chars[token]=ch;
            const auto &s=syllables[first];
            tokens[s].push_back(token);
            tokens["*"+s.substr(0,1)].push_back(token);
            if (digraph(s)) tokens["*"+s.substr(0,2)].push_back(token);
        }
        start.push_back(uint32_t(ids.size()));
        for (auto &kv:tokens) std::sort(kv.second.begin(),kv.second.end());
    }

    // Dynamic programming over heteronyms. Shortened and exact paths have
    // separate masks, so an exact full spelling cannot trigger the short guard.
    bool matches(NSString *text,const Key &key,bool shortened) const {
        if (key.size()>MaxInput) return false;
        uint64_t full=1, partial=0;
        for (NSUInteger i=0;i<text.length;i++) {
            unsigned ch=[text characterAtIndex:i];
            if (ch<hanStart || ch>=hanEnd) return false;
            uint64_t nextFull=0,nextPartial=0;
            for (uint64_t bits=full|partial;bits;bits&=bits-1) {
                size_t pos=__builtin_ctzll(bits);
                if (pos>=key.size()) continue;
                for (uint32_t j=start[ch-hanStart];j<start[ch-hanStart+1];j++) {
                    const auto &s=syllables[ids[j]];
                    if (s[0]!=key[pos]) continue;
                    if (!key.compare(pos,s.size(),s)) {
                        uint64_t bit=1ULL<<(pos+s.size());
                        if ((full>>pos)&1) nextFull|=bit;
                        if ((partial>>pos)&1) nextPartial|=bit;
                    }
                    if (!shortened || s.size()<=1) continue;
                    nextPartial|=1ULL<<(pos+1);
                    if (s.size()>2 && digraph(s) && pos+1<key.size() && key[pos+1]=='h')
                        nextPartial|=1ULL<<(pos+2);
                }
            }
            if (!(nextFull|nextPartial)) return false;
            full=nextFull;
            partial=nextPartial;
        }
        return ((shortened ? partial : full)>>key.size())&1;
    }
};

struct Linear {
    Floats w,b;
    void read(Reader &src,size_t in,size_t out) {
        w=src.numbers(in*out);
        b=src.numbers(out);
    }
    void run(const float *x,size_t n,float *y) const {
        int out=int(b.size()),in=int(w.size()/out);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        cblas_sgemm(CblasRowMajor,CblasNoTrans,CblasNoTrans,int(n),out,in,1.f,x,in,w.data(),out,0.f,y,out);
#pragma clang diagnostic pop
        for (size_t i=0;i<n;i++,y+=out)
            for (int j=0;j<out;j++) y[j]+=b[j];
    }
};

struct Block {
    Norm norm;
    Linear conv;
    void run(Floats &x,size_t n,size_t dilation,Floats &tmp,Floats &taps) const {
        norm.apply(n,x.data(),tmp.data());
        for (size_t i=0;i<n;i++) {
            float *dest=taps.data()+3*i*dim;
            if (i>=dilation) std::copy_n(tmp.data()+(i-dilation)*dim,dim,dest);
            else std::fill_n(dest,dim,0.f);
            std::copy_n(tmp.data()+i*dim,dim,dest+dim);
            if (i+dilation<n) std::copy_n(tmp.data()+(i+dilation)*dim,dim,dest+2*dim);
            else std::fill_n(dest+2*dim,dim,0.f);
        }
        conv.run(taps.data(),n,tmp.data());
        for (size_t i=0;i<n*dim;i++) {
            const float z=tmp[i];
            x[i]+=.5f*z*(1.f+std::erf(z*.7071067812f));
        }
    }
};

inline void softmax(float *v,size_t n) {
    const float peak=*std::max_element(v,v+n);
    float sum=0;
    for (size_t i=0;i<n;i++) sum+=(v[i]=std::exp(v[i]-peak));
    check(sum>0 && std::isfinite(sum));
    for (size_t i=0;i<n;i++) v[i]/=sum;
}

inline std::vector<size_t> top(const float *values,size_t n,size_t keep) {
    std::vector<size_t> ids(n);
    std::iota(ids.begin(),ids.end(),0);
    std::partial_sort(ids.begin(),ids.begin()+keep,ids.end(),[&](size_t a,size_t b) {
        return values[a]>values[b] || (values[a]==values[b] && a<b);
    });
    ids.resize(keep);
    return ids;
}

inline Options best(const std::map<Key,double> &pool,size_t limit) {
    Options items(pool.begin(),pool.end());
    limit=std::min(limit,items.size());
    std::partial_sort(items.begin(),items.begin()+limit,items.end(),[](const Proposal &a,const Proposal &b) {
        return a.second>b.second || (a.second==b.second && a.first<b.first);
    });
    items.resize(limit);
    return items;
}

struct Prediction {
    float modes[5]{};
    Floats state,copy;
    Options edits,expansions;
    double abbr() const { return double(modes[1])+modes[2]; }
    double error() const { return double(modes[3])+modes[4]; }
};

struct Channel {
    Floats embedding;
    std::array<Block,6> blocks;
    Norm norm;
    Linear kind,repair,expand;
    Readings index;

    Channel(NSData *data,NSDictionary *meta,const Model &model) {
        check(data.length<1024*1024 && model.d==256 && !model.four &&
              [meta[@"variants"] isEqual:checksum(data)] && [meta[@"variants_parameters"] isEqual:@66752]);
        Reader src(data);
        char magic[8]; src.get(magic,8);
        check(!std::memcmp(magic,"QPVAR001",8));
        for (NSString *key in @[@"graph",@"vocabulary"]) {
            uint8_t bytes[32]; src.get(bytes,sizeof(bytes));
            NSMutableString *hash=[NSMutableString stringWithCapacity:64];
            for (auto b:bytes) [hash appendFormat:@"%02x",b];
            check([meta[key] isEqual:hash]);
        }
        embedding=src.numbers(28*dim);
        for (auto &block:blocks) {
            block.norm.read(src,dim);
            block.conv.read(src,3*dim,dim);
        }
        norm.read(src,dim);
        kind.read(src,dim*2,5);
        repair.read(src,dim,actions);
        expand.read(src,dim,classes);
        index.read(src,model);
        check(!src.left);
    }

    Prediction classify(const Key &key) const {
        check(key.size()>=3 && key.size()<=maxLetters && key.find_first_not_of("abcdefghijklmnopqrstuvwxyz")==Key::npos);
        const size_t n=key.size()+1;
        Floats x(n*dim),tmp(n*dim),taps(n*dim*3);
        for (size_t i=0;i<n;i++) {
            size_t id=i==key.size() ? 27 : size_t(key[i]-'a'+1);
            std::copy_n(embedding.data()+id*dim,dim,x.data()+i*dim);
        }
        static constexpr size_t dilations[]={1,1,2,4,2,1};
        for (size_t i=0;i<blocks.size();i++) blocks[i].run(x,n,dilations[i],tmp,taps);
        norm.apply(n,x.data(),tmp.data());
        float pooled[dim*2]{};
        std::copy_n(tmp.data(),dim,pooled+dim);
        for (size_t i=0;i<n;i++) for (size_t j=0;j<dim;j++) {
            pooled[j]+=tmp[i*dim+j];
            pooled[j+dim]=std::max(pooled[j+dim],tmp[i*dim+j]);
        }
        for (size_t j=0;j<dim;j++) pooled[j]/=n;
        Prediction p;
        kind.run(pooled,1,p.modes);
        softmax(p.modes,5);
        p.state=std::move(tmp);
        return p;
    }

    void repairs(const Key &key,Prediction &p) const {
        size_t n=key.size()+1;
        Floats values(n*actions);
        repair.run(p.state.data(),n,values.data());
        softmax(values.data(),values.size());
        std::map<Key,double> pool;
        for (size_t label:top(values.data(),values.size(),20)) {
            size_t at=label/actions,op=label%actions;
            Key s=key;
            if (op==0 && at<key.size()) s.erase(at,1);
            else if (op==1 && at+1<key.size()) std::swap(s[at],s[at+1]);
            else if (op>=2 && op<28) s.insert(at,1,char('a'+op-2));
            else if (op>=28 && at<key.size()) s[at]=char('a'+op-28);
            if (s!=key && s.size()>=2 && s.size()<=MaxInput) pool[s]+=values[label];
        }
        p.edits=best(pool,3);
    }

    void expansions(const Key &key,Prediction &p) const {
        Floats values(key.size()*classes);
        expand.run(p.state.data(),key.size(),values.data());
        Options beam{{"",0.}};
        for (size_t i=0;i<key.size();i++) {
            auto row=values.data()+i*classes;
            softmax(row,classes);
            p.copy.push_back(row[0]);
            if (beam.empty()) continue;
            std::map<Key,double> pool;
            for (size_t label:top(row,classes,10)) {
                const Key &part=label ? index.syllables[label] : key.substr(i,1);
                const bool joined=i && digraph(part) && !key.compare(i-1,2,part,0,2);
                if (!row[label] || (!joined && part[0]!=key[i])) continue;
                for (const auto &[prefix,total]:beam) {
                    if (joined && (prefix.empty() || prefix.back()!=part[0])) continue;
                    auto s=prefix+part.substr(joined ? 1 : 0);
                    if (s.size()>MaxInput) continue;
                    double score=total+std::log(double(row[label]));
                    auto found=pool.emplace(s,score);
                    if (!found.second) found.first->second=std::max(found.first->second,score);
                }
            }
            beam=best(pool,6);
        }
        for (const auto &[s,score]:beam) {
            if (s!=key) p.expansions.emplace_back(s,std::exp(score));
            if (p.expansions.size()==3) break;
        }
    }
};
} // namespace qp_variant
