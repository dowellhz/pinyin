"""Make optional private, training-only name examples from a user-supplied TSV."""
import random
import re
from itertools import product
from scale_data import OUT, pools, exclusions


def entries():
    path=OUT/"local-names.tsv"
    if not path.exists(): return []
    result=[]
    for line in path.read_text().splitlines():
        if not line: continue
        name,key=line.split("\t")
        if not re.fullmatch("[一-鿿]{2,6}",name) or not re.fullmatch("[a-z]{2,36}",key):
            raise ValueError("Invalid name or spelling")
        result.append((name,key))
    return list(dict.fromkeys(result))


def generate():
    items=entries()
    banned,held,_=exclusions()
    pools_by_key=pools(dict.fromkeys(k for _,k in items))
    rng=random.Random(3030)
    prefixes=["我叫","请联系","麻烦通知","你好","负责人是","请转告","我找","请问是","收件人是","名字是"]
    more=[a+b for a,b in product("今天 昨天 明天 刚刚 上周 今晚 下午 周五".split(),
          "联系了 见到了 见了 遇到了 打电话给 发消息给 找了 通知了".split()) if not a in ("明天","今晚","周五")]
    rows=[]
    for j,(name,key) in enumerate(items):
        if key in held or name in banned: raise ValueError("Collision with an existing benchmark")
        original=pools_by_key[key]
        print("entry",j+1,"public rank",1+original.index(name) if name in original else "missing")
        for i,ctx in enumerate(prefixes+rng.sample(more,20)):
            choices=list(original)
            if name not in choices:
                choices.insert(rng.randrange(min(8,len(choices)+1)),name)
            if ctx+name in banned or len(choices)<2: raise ValueError("Unsuitable local example")
            rows.append((i%10,f"private/{j}/{i}",ctx,key,name,*choices[:8]))
    with (OUT/"private.tsv").open("x") as f:
        for _,*row in sorted(rows):
            print(*row,sep="\t",file=f)
    print(len(rows),"private training examples")


if __name__=="__main__": generate()
