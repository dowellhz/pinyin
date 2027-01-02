基础表 base.tsv 与二层常用词表 common.tsv 由宽松开源词典与公开训练语料离线构建：
- 单字读音来自 pypinyin 0.55.0（底层字音表源于 mozillazg/pinyin-data，MIT 许可，见 pypinyin-LICENSE）。
- 多字词词条源于结巴中文分词 0.42.1 的 jieba/dict.txt（作者 Sun Junyi，MIT 许可，见 jieba-LICENSE）及 LCCC-base 训练区段高频分词，多音字词组读音使用 mozillazg/phrase-pinyin-data 0.20.1 与 pypinyin 0.55.0 标注（MIT 许可，见 phrase-pinyin-data-LICENSE 与 pypinyin-LICENSE）。
- 单字与多字词排序权重根据字在 8M 预训练分片（LCCC 对话 MIT + FineWeb-2 中文切片 ODC-By 1.0）和结巴分词频次联合标定。
本项目构建时添加简拼、混拼并按拼音与排序代价编制只读索引，整体按 MIT 许可提供。

使用 --local 本机扩充构建时还会读取 macOS 系统自带简体词表及用户显式指定的本地词表文件。这些本机数据不随源码或发布包提供，
其权利归各自权利人。请将含本机系统词典的构建产物仅留在本机使用。

扩展词表 domains.tsv 取自清华大学开放中文词库 THUOCL 的 IT、财经和成语词表（MIT 许可，见 THUOCL-LICENSE），
使用 phrase-pinyin-data 与 pypinyin 标注读音并按文档频次与预训练语料计数平滑标定排序权重。
https://github.com/thunlp/THUOCL/tree/a30ce79d895d01ab5132a5c74c29703ff7efb4cc/data
https://github.com/mozillazg/phrase-pinyin-data

phrases.tsv 是项目整理的日常、办公与开发高频词表，读音经 pypinyin 核对，权重由项目设定。

common.tsv 收录 base.tsv 之外的常见二至三字词，编译主词库时降权并保留原始分音，不加入主词库的简拼区。

short.qps 是字在输入法的二至四字词只读索引。基础词条与读音来自上述 base.tsv、common.tsv、phrases.tsv、places.tsv、spoken.tsv、domains.tsv，
词频统计使用字在 8M 预训练分片和 LCCC-base 的训练区段，补充词条来自该训练区段中高频的分词和短句（语料署名和许可见 Smart/NOTICE 和 Smart/LCCC-LICENSE）。
补充词条缺少读音时用 pypinyin 0.55.0 标音，两字词全拼排序结合 jieba 0.42.1 的 dict.txt 词频与离线语言模型同音校准。
https://pypi.org/project/pypinyin/0.55.0/
https://pypi.org/project/jieba/0.42.1/
索引不包含本机系统词库、第三方输入法的本机数据、个人记录或评测答案表。

spoken.tsv 是项目手工整理的日常口语短语，权重为启发式排序值，并非用户使用频率。
online.tsv 和 colloquial.tsv 是项目整理的网络、职场及口语词条。拼音用 pypinyin 0.55.0 辅助标注，权重由项目设定。
网络词语的用法参考了[中国青年报关于互联网行业的报道](https://www.news.cn/fortune/2023-11/10/c_1129967741.htm)和[国家语言资源监测与研究网络媒体中心的年度网络用语](https://nlp.ccnu.edu.cn/news/155)。
cities.tsv 是手工整理的常见地名，配合 places.tsv 用于地点语境下的候选排序。
misreadings.tsv 是项目依据国家语委《普通话异读词审音表》公开规范与 mozillazg/pinyin-data（MIT 许可）手工整理的常见多音字俗读、地名异读与形近易混读音表，编译时同步为复合词派生常见俗读全拼索引，整体按 MIT 许可提供。
initials.tsv 汇总项目口语词表与 LCCC-base 训练分片（MIT 许可）中的高频三至八字口语短语，读音经公开词表与 pypinyin 0.55.0 校验，编译时仅写入主词库的无元音纯简拼私有索引区。

Mac 查字所用的 strokes.txt 来自 [汉字笔画排序数据库](https://github.com/takushun-wu/han-ideographs-stroke-order)
的 order.tsv（Git 对象 `41c07f0d46e08d554ff389275f833c1b9db87645`），按 [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) 提供。
仅保留基本区 20,992 个汉字和第一组笔顺码。1 到 5 分别表示横、竖、撇、捺或点、折。
构建时按笔顺和本项目基础字频排序，生成独立的只读索引。部件拼音示例由项目整理。
