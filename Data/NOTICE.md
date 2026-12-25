基础表 rime-ice.tsv 来自本机 KICKPI/clocks/common/lua/pinyin.txt，原始来源为雾凇拼音
https://github.com/iDvel/rime-ice 的 cn_dicts/8105.dict.yaml 和 cn_dicts/base.dict.yaml。
原整理工具 bake_pinyin.py 去除音节间空格，保留单字及高频词。词表按 GPL-3.0 提供，见 COPYING。
本项目构建时恢复音节边界、添加简拼并按拼音和排序代价编制只读索引。

使用 --local 时还会读取本机 macOS 简体词表和搜狗标准 SCEL 文件。这些本机数据不随源码提供，
其权利归各自权利人。请将含本机数据的构建产物留在本机使用。

扩展词表 domains.tsv 取自清华大学开放中文词库 THUOCL 的 IT、财经和成语词表，
文档频次截断至 490，少数同音词按常用顺序调整权重，去重后匹配雾凇拼音 base、ext 中读音唯一的词组。组合词表按
GPL-3.0 提供，见 COPYING。THUOCL 的 MIT 许可及版权声明见 THUOCL-LICENSE。
https://github.com/thunlp/THUOCL/tree/a30ce79d895d01ab5132a5c74c29703ff7efb4cc/data
https://github.com/iDvel/rime-ice/tree/1b6b7d8f02889df9a7fb17e6597bcb4b3835c8f9/cn_dicts

phrases.tsv 中部分办公、投资和开发词组的读音也参考了上述雾凇拼音词表，权重另行设置。

common.tsv 来自雾凇拼音 cn_dicts/base.dict.yaml，采用 GPL-3.0，许可见 COPYING。
https://github.com/iDvel/rime-ice/blob/1b6b7d8f02889df9a7fb17e6597bcb4b3835c8f9/cn_dicts/base.dict.yaml
用 Tools/extract_common.py 筛选频次至少一万的二到三字词，排除已有的词和读音组合。
编译主词库时降权，保留原始分音，不加入主词库的简拼区。

short.qps 是轻拼的二至四字词索引。基础词条和读音来自上述雾凇拼音同一版本的
cn_dicts/base.dict.yaml、cn_dicts/ext.dict.yaml 和本项目的 phrases、places、spoken、domains 词表。
按 GPL-3.0 提供，见 COPYING。制作过程见 Training/solo/short_words.py。
词频统计使用轻拼 8M 训练分片和 LCCC-base 的训练区段，补充词条来自该训练区段中高频的分词和短句。
语料署名和许可见 Smart/NOTICE 和 Smart/LCCC-LICENSE。
补充词条缺少读音时用 pypinyin 0.55.0 标音，并与上述词表核对单字读音。MIT 许可见 pypinyin-LICENSE。
https://pypi.org/project/pypinyin/0.55.0/
两字词全拼排序另参考结巴中文分词 0.42.1 的 jieba/dict.txt 词频，作者 Sun Junyi，MIT 许可见 jieba-LICENSE。
https://pypi.org/project/jieba/0.42.1/
索引不包含本机系统词库、第三方输入法的本机数据、个人记录或评测答案表。

spoken.tsv 是项目手工整理的日常口语短语，权重为启发式排序值，并非用户使用频率。
online.tsv 和 colloquial.tsv 是项目整理的网络、职场及口语词条。拼音用 pypinyin 0.55.0 辅助标注，权重由项目设定。
网络词语的用法参考了[中国青年报关于互联网行业的报道](https://www.news.cn/fortune/2023-11/10/c_1129967741.htm)和[国家语言资源监测与研究网络媒体中心的年度网络用语](https://nlp.ccnu.edu.cn/news/155)。
cities.tsv 是手工整理的常见地名，配合 places.tsv 用于地点语境下的候选排序。
