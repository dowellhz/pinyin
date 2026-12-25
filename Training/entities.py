"""Generate contextual name/place examples using only shipped public components."""
from collections import Counter,defaultdict
from itertools import product
import random
import re

from scale_data import ROOT, OUT, exclusions, pools, number


def names(stem):
    for line in (ROOT/"Data"/(stem+".tsv")).read_text().splitlines():
        if line and not line.startswith("#"):
            word,reading,*_=line.split("\t")
            yield word,reading.replace(" ","")


def generate():
    dest=OUT/"named.tsv"
    banned,keys,_=exclusions()
    people=list(names("surnames"))
    given=list(names("given"))
    syllables=defaultdict(list)
    for (a,k),(b,q) in product(people,given):
        syllables[k+q].append(a+b)
    places=list(names("cities"))+list(names("places"))
    # Include a city with a natural destination suffix, so a place that is
    # unambiguous in isolation can still compete inside longer input.
    suffixes=[("站","zhan"),("机场","jichang"),("市区","shiqu"),("出差","chuchai"),
              ("旅游","lvyou"),("开会","kaihui"),("办事","banshi"),("工作","gongzuo"),
              ("上班","shangban"),("探亲","tanqin"),("度假","dujia"),("看朋友","kanpengyou")]
    places.extend((w+t,k+s) for w,k in names("cities") for t,s in suffixes)
    for w,k in places:
        syllables[k].append(w)
    allowed=[k for k in syllables if k not in keys and number("keys/"+k)%100>=10]
    choices=pools(allowed)
    named={k:next((w for w in choices[k] if w in syllables[k] and w not in banned),None)
           for k in allowed if len(choices[k])>1}
    locations={k:w for w,k in places if named.get(k)==w}
    personal={k:w for k,w in named.items() if w and k not in locations}
    print("Unique spellings",len(personal),len(locations),flush=True)
    before="今天 明天 下周 这次 这回 本次 刚才 现在 上次 下午 上午 晚上".split()
    field="联系人 收件人 负责人 申请人 参与人 主讲人 主持人 值班人员 记录人 领队 代表 队长 组长 经办人 联系人姓名 对接人 发言人".split()
    cues=["我叫","我的名字是","他叫","她叫","这位是","请联系","名字叫","请转告","名字是","要找的人是",
          "寄给","收件人是","我同事叫","可以联系","请通知","请帮我联系","负责人叫","负责人是","请把这个交给",
          "会议主持人是","我的新同事叫","可以找","我刚联系了","请帮我转告","下一个是","班长是","我认识的那个人叫"]
    extended=[a+"的"+b+"是" for a,b in product(before,field)]
    times="今天 明天 后天 下周 下个月 去年 上周 下星期 这周 周末 明年 昨天 这次 假期 春节 今晚".split()
    verbs="去 到 前往 抵达 途经 经过 到达 路过 从北京出发去 准备去 计划前往 预计到达 准备到 直接去 一起去 返回".split()
    travel=[s+t+v for s,t,v in product(["我","我们","大家","他们","她们","你们"],times,verbs)]
    out=[]
    rng=random.Random(20261225)
    for kind,items,limit in [("person",personal,450000),("place",locations,50000)]:
        if not items: raise ValueError("no matching entities")
        for key,value in items.items():
            if kind=="person":
                contexts=rng.sample(cues,9)+rng.sample(extended,12)
            else:
                contexts=rng.sample(travel,min(len(travel),limit//len(items)+25))
            group=number("entity/"+key)
            for i,context in enumerate(contexts):
                if context+value not in banned:
                    out.append((kind,group,i,context,key,value))
    rng.shuffle(out)
    count=Counter()
    with dest.open("x") as f:
        for kind,group,i,ctx,key,value in out:
            if count[kind]>=(450000 if kind=="person" else 50000): continue
            print(f"{kind}/{group}/{i}",ctx,key,value,*choices[key],sep="\t",file=f)
            count[kind]+=1
    print(dict(count))
    if sum(count.values())<500000:
        raise ValueError("Need more distinct contexts")


if __name__=="__main__":
    generate()
