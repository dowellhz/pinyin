#pragma once
#include "VariantChannel.hpp"

// Deterministic syllable/initial segmentation paired with the 8M LM's
// constrained beam search. No second neural network is used.
namespace qp_variant {
using Parts=std::vector<Key>;
using Path=std::pair<double,Parts>;
constexpr size_t beamWidth=12, maxParts=8;

inline std::vector<Path> segments(const Key &key,const Readings &index) {
    if (key.size()<3 || key.size()>35) return {};
    std::vector<std::vector<Path>> paths(key.size()+1);
    paths[0].emplace_back(0.,Parts{});
    for (size_t i=0;i<key.size();i++) {
        auto &heads=paths[i];
        if (heads.empty()) continue;
        std::sort(heads.rbegin(),heads.rend());
        if (heads.size()>10) heads.resize(10);
        uint32_t code=0;
        for (size_t j=i;j<std::min(i+6,key.size());j++) {
            code=(code<<5)|uint32_t(key[j]-'a'+1);
            const size_t len=j+1-i;
            auto append=[&](const Key &label,double reward) {
                for (const auto &[score,prev]:heads) {
                    if (prev.size()>=maxParts) continue;
                    auto &next=paths[j+1].emplace_back(score+reward,prev);
                    next.second.push_back(label);
                }
            };
            if (index.isLegalCode(code)) {
                // Full syllables are strongly preferred over splitting into initials.
                const double reward=(len==1) ? -1.6 : (-1.0+0.05*double(len));
                append(key.substr(i,len),reward);
            }
            if (len==1 && index.validInitial[key[i]-'a']) {
                append("*"+key.substr(i,1),-2.4);
            } else if (len==2 && key[j]=='h' && (key[i]=='z' || key[i]=='c' || key[i]=='s')) {
                append("*"+key.substr(i,2),-2.1);
            }
        }
    }
    std::vector<Path> result;
    for (const auto &[score,path]:paths.back()) {
        if (path.size()<3 || path.size()>maxParts) continue;
        const size_t abbrCount=std::count_if(path.begin(),path.end(),[](const Key &s){ return s[0]=='*'; });
        if (abbrCount) result.emplace_back(score,path);
    }
    if (result.empty()) return {};
    std::sort(result.rbegin(),result.rend());
    if (result.size()>2) result.resize(2);
    const double peak=result.front().first;
    for (auto &entry:result) entry.first-=peak;
    result.erase(std::remove_if(result.begin(),result.end(),[&](const Path &entry) {
        if (entry.first<-3.) return true;
        for (const auto &part:entry.second) if (!index.tokens.count(part)) return true;
        return false;
    }),result.end());
    return result;
}

inline bool acceptable(NSString *s) {
    static NSRegularExpression *noise;
    static dispatch_once_t once;
    dispatch_once(&once,^{
        noise=[NSRegularExpression regularExpressionWithPattern:
           @"(.)\\1\\1|(.{2,4})\\2\\2|转发|回复|抽奖|互粉|微博|链接|点击|扫码|加群|求粉|网页|加微|网盘|"
            "私信|地址|联系|学号|银行卡|密码|验证|车牌|账号|电话|手机号码|微信号|身份证|收货|关注我|"
            "广告|操你|傻逼|煞笔|你妈|去死|我操|我艹|卧槽|尼玛|妈的|滚蛋|妈逼|色情|裸聊|"
            "[一二三四五六七八九〇零]{4}" options:0 error:nil];
    });
    return noise && ![noise firstMatchInString:s options:0 range:NSMakeRange(0,s.length)];
}

// An active composition owns at most two searches. When the user types the
// next letter, unchanged syllable prefixes can be reused across keystrokes.
// Only fully computed layers are published into steps.
struct Search {
    struct Hypothesis {
        float total=0;
        uint16_t parent=0;
        std::array<uint16_t,maxParts> ids{};
    };
    struct Step {
        Key part;
        size_t nodes;
        std::vector<Hypothesis> kept;
    };
    std::array<Halves,layers> kv;
    std::vector<Step> steps;
    Tree tree;

    size_t shared(const Parts &parts) const {
        size_t n=0;
        while (n<steps.size() && n<parts.size() && steps[n].part==parts[n]) ++n;
        return n;
    }
    bool run(const Parts &parts,const Readings &index,Model &net) {
        const size_t take=shared(parts);
        if (take==parts.size()) return true;
        steps.resize(take);
        size_t old=take ? steps.back().nodes : 0;
        tree.nodes.resize(std::max(old,size_t(1)));
        tree.parents.resize(tree.nodes.size());
        tree.positions.resize(tree.nodes.size());
        const std::vector<Hypothesis> root(1);
        for (size_t pos=take;pos<parts.size();pos++) {
            const auto &prev=pos ? steps.back().kept : root;
            if (pos) for (const auto &entry:prev) {
                tree.nodes.push_back(entry.ids[pos-1]);
                tree.parents.push_back(entry.parent);
                tree.positions.push_back(pos);
            }
            const size_t n=tree.nodes.size();
            check(n<=1+(maxParts-1)*beamWidth && n-old==prev.size());
            if (!pos) kv=index.rootKV;
            else {
                net.temp.reserve(n,net.d,net.f);
                if (!net.update(tree,old,&kv)) return false;
            }
            struct Hit { float score; uint16_t parent,token; };
            const auto &allowed=index.tokens.at(parts[pos]);
            std::vector<Hit> hits;
            hits.reserve(prev.size()*allowed.size());
            for (size_t i=0;i<prev.size();i++) for (auto t:allowed) {
                const float value=prev[i].total+(pos ? net.tokenScore(old+i,t) : index.rootScores[t]);
                if (std::isfinite(value)) hits.push_back({value,uint16_t(i),t});
            }
            if (hits.empty()) return false;
            size_t width=std::min(hits.size(),beamWidth);
            std::partial_sort(hits.begin(),hits.begin()+width,hits.end(),[](const Hit &a,const Hit &b) {
                if (a.score!=b.score) return a.score>b.score;
                return a.parent!=b.parent ? a.parent<b.parent : a.token<b.token;
            });
            Step next{parts[pos],n,{}};
            next.kept.reserve(width);
            for (size_t i=0;i<width;i++) {
                const Hit &hit=hits[i];
                auto &h=next.kept.emplace_back(prev[hit.parent]);
                h.ids[pos]=hit.token;
                h.total=hit.score;
                h.parent=uint16_t(old+hit.parent);
            }
            steps.push_back(std::move(next));
            old=n;
        }
        return true;
    }
    template<class Offer>
    void emit(const Path &path,const Readings &index,Offer offer) const {
        const size_t n=path.second.size();
        for (const auto &item:steps[n-1].kept) {
            double average=double(item.total)/n;
            if (average<-6.75) break;
            unichar chars[maxParts];
            for (size_t i=0;i<n;i++) chars[i]=index.chars[item.ids[i]];
            NSString *word=[NSString stringWithCharacters:chars length:n];
            if (acceptable(word)) offer(word,average,path.first);
        }
    }
};

struct SearchState {
    Search primary,secondary;
    template<class Offer>
    void run(const std::vector<Path> &paths,const Readings &index,Model &net,Offer offer) {
        if (paths.empty()) return;
        if (primary.shared(paths[0].second)<secondary.shared(paths[0].second))
            std::swap(primary,secondary);
        for (size_t i=0;i<paths.size();i++) {
            auto &search=i ? secondary : primary;
            if (!search.run(paths[i].second,index,net)) return;
            search.emit(paths[i],index,offer);
        }
    }
};
} // namespace qp_variant
