基础表 rime-ice.tsv 来自本机 KICKPI/clocks/common/lua/pinyin.txt，原始来源为雾凇拼音
https://github.com/iDvel/rime-ice 的 cn_dicts/8105.dict.yaml 和 cn_dicts/base.dict.yaml。
原整理工具 bake_pinyin.py 去除音节间空格，保留单字及高频词。词表按 GPL-3.0 提供，见 COPYING。
本项目构建时恢复音节边界、添加简拼并按拼音和排序代价编制只读索引。

使用 --local 时还会读取本机 macOS 简体词表和搜狗标准 SCEL 文件。这些本机数据不随源码提供，
其权利归各自权利人。请将含本机数据的构建产物留在本机使用。
