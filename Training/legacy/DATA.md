# 字在排序实验数据

来源为 [Tatoeba 普通话带署名句表](https://downloads.tatoeba.org/exports/per_language/cmn/cmn_sentences_detailed.tsv.bz2)，作者为 Tatoeba 贡献者，依照 [CC BY 2.0 FR](https://creativecommons.org/licenses/by/2.0/fr/) 提供。许可和字段见[官方下载页](https://tatoeba.org/en/downloads)。本次使用 2026-12-19 快照。

文件 credits.tsv 逐行保留句子 ID 和对应贡献者，缺失署名保留源值。单句出处为 https://tatoeba.org/en/sentences/show/ 加句子 ID。处理包括繁简转换、标点过滤、去重、拆分上文和候选、自动标注无调拼音及生成候选。自动标音和原文可能有误。

候选来自字在公开词库和引擎。相关来源和许可见随附 LICENSE、Data/NOTICE.md 及 Data/*-LICENSE。没有采集其他输入法的候选或个人输入。数据与模型均为内部实验，发布前需单独核对许可、署名及评测。
