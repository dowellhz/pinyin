"""Supplement professional text with contextual spelling examples for public terms."""
from collections import defaultdict
from itertools import product
import random
import re

from entities import names
from scale_data import TECH, OUT, exclusions, pools, number


def generate():
    banned,keys,_=exclusions()
    candidates=defaultdict(list)
    terms=re.compile(TECH.pattern+r"|函数|变量|对象|进程|线程|调试|服务器|客户端|预训练|显卡|数据库|检索|"
                     "云计算|编程|机器|信息|模块|脚本|系统|插件|运行|测试|命令|开源|端口|机器翻译|"
                     "协议|语言|性能|平台|下载|通信|开发|应用|存储|版本|用户|集成|优化|浏览器|"
                     "内核|主机|指令|控制器|磁盘|驱动|电路|邮件|文档|行情|资产|估值|期权|期货|"
                     "债务|股票|股市|财产|贸易|产权|管理|证券|货币|现金|价格|报告|资本|营运|利息")
    for stem in ("domains","phrases","common"):
        for w,k in names(stem):
            if (2<=len(w)<=7 and terms.search(w) and w not in banned
                    and k not in keys and number("keys/"+k)%100>=10):
                candidates[k].append(w)
    choices=pools(candidates)
    words=[]
    for k,ws in candidates.items():
        if len(choices[k])<2: continue
        w=next((w for w in ws if w in choices[k]),None)
        if w: words.append((w,k))
    print(len(words),"terms",flush=True)
    rng=random.Random(55106)
    heads="我 我们 他们 大家 团队 老师 同事 研究员 专家 学生 作者 负责人 项目组".split()
    when="今天 刚才 最近 昨天 上次 之前 前几天 这几天 去年 上周 这次".split()
    verbs="讨论了 提到了 提及了 研究了 分析了 关注了 介绍了 谈到了 讲到了 详细介绍了 又提到了 主要讨论了 重点分析了".split()
    prompts=[h+t+v for h,t,v in product(heads,when,verbs)]
    prompts+=["请解释一下","什么是","关于","主题是","请简单介绍一下","这里提到的","下面讨论","讲讲","再说说","我想了解一下"]
    rng.shuffle(words)
    with (OUT/"terms.tsv").open("x") as f:
        for w,k in words:
            for i,ctx in enumerate(rng.sample(prompts, min(120,240000//max(1,len(words))+1))):
                if ctx+w not in banned:
                    print(f"term/{number(k)}/{i}",ctx,k,w,*choices[k],sep="\t",file=f)


if __name__=="__main__":
    generate()
