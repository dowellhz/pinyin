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

智能选词使用水杉 pinyin-ime-keystroke-reranker-8M（Apache-2.0）。
安装包在 Resources/Smart 中保留原始图、model.json 中的语料署名、LICENSE 和 NOTICE。
https://huggingface.co/msime/pinyin-ime-keystroke-reranker-8M/tree/ea91fcbc94ab8d801faab250ee02d78ed0de5b77

推理使用 Microsoft ONNX Runtime 1.23.2（MIT）。许可、隐私声明和第三方声明分别见同目录的
ORT-LICENSE、ORT-Privacy.md 和 ORT-ThirdPartyNotices.txt。
https://github.com/microsoft/onnxruntime/releases/tag/v1.23.2

common.tsv 来自雾凇拼音 cn_dicts/base.dict.yaml，采用 GPL-3.0，许可见 COPYING。
https://github.com/iDvel/rime-ice/blob/1b6b7d8f02889df9a7fb17e6597bcb4b3835c8f9/cn_dicts/base.dict.yaml
用 Tools/extract_common.py 筛选频次至少一万的二到三字词，排除已有的词和读音组合。
编译时降权，保留原始分音，不加入简拼索引。
