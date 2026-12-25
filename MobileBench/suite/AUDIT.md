# 跨版本泛化检查

开发集已经用于调优。若根据错题添过别名、短语或专门规则，开发分数会乐观。比较同一版本在不同数据集上的**增量**，不要把不同分布下的绝对正确率直接相减。

1. 在查看留出集成绩前固定程序、模型、词库、测试集和主要指标。对版本分别保存二进制、索引、探针及文件摘要。首选命中要求目标全文一致，并消费全部按键。报告前八命中以帮助区别召回和排序。
2. 每个版本使用自己的程序和词库，智能排序保持开启，预热后按同一键序运行。测试时不加载个人记录。开发集和留出集的学习题也只按初次输入比较。留出集和开发集来自相同的出题过程，无法排除风格接近或此前接触。首次查看成绩后，将这批留出题转为历史验证集。任何后续基于结果的修改都需要新的独立验证。
3. 外部数据采用 [Universal Dependencies Chinese GSDSimp](https://universaldependencies.org/treebanks/zh_gsdsimp/index.html) 的 [测试文件](https://github.com/UniversalDependencies/UD_Chinese-GSDSimp/blob/master/zh_gsdsimp-ud-test.conllu)，许可为 [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/)，来源及贡献者见上游。脚本校验 Git blob，拒绝不同的文件。仅在本地派生测试片段，不将外部句子写入产品或汇总报告。分发派生语料时保留归属、修改说明和相同许可。
4. 外部句子按原分词取连续完整词，排除专名、符号、未登录词及在旧读音表上有多个无调拼音的词。每句只取一个 6–14 字、最多 63 键的最长片段，等长取最早的。排除和项目固定题目重复的目标或键序、已有整词及重复样例。采用固定读音表自动注音，可能有读音错误。样本偏向已有词汇的书面语，无法证明对真实聊天、简拼、姓名或所有领域都有效，也无法保证上游模型从未见过相关语料。
5. 正常回放按 5 毫秒额外间隔逐键查询，模型的正常等待预算为 6 毫秒。遇到负载变化，首选可能因超时回退而波动。诊断模式另用同一探针的 settled 参数，只查最终完整拼音，将等待上限放宽到两秒。它帮助判断排序本身，不能据此推算用户输入时的响应时间。

## 复现

在项目根目录运行。首次准备后为所有版本复用同一个 external.tsv 文件。固定题库和排除表，避免不同版本抽到不同的片段。探针编译方式见 [run.sh](run.sh)，不同版本使用各自的引擎和模型对象文件，与当前的 probe.m 一同链接。

```sh
python3 MobileBench/suite/external.py zh_gsdsimp-ud-test.conllu build/external.tsv
# 给每个版本分别设置 probe、app、out。各版本各模式使用独立目录。
mkdir -p "$out"
cp "$app/Contents/Resources/words.bin" "$out/"
if test -f "$app/Contents/Resources/short.qps"; then
    cp "$app/Contents/Resources/short.qps" "$out/"
fi
for file in MobileBench/suite/dev.tsv MobileBench/suite/holdout.tsv build/external.tsv; do
    "$probe" "$app/Contents" "$file" smart 5 > "$out/$(basename "$file" .tsv).jsonl"
done
python3 MobileBench/suite/audit.py build/external.tsv 旧目录 新目录 > build/audit.json
```

诊断模式将上述 smart 5 改为 settled 0，汇总命令末尾加 `--settled`。不同模式的结果不能混合。汇总支持按从旧到新顺序指定多个目录，输出各场景首选数、总体前八数、每两个相邻版本的升降题数和净变化。仅对实际配对的候选记录做统计，不验证测试机配置或文件来源。

`new_exact_index` 统计新增首选命中里，当前词库覆盖「按键、目标」而前一版本没有覆盖的数量。除了主词库，它还会展开同目录 `short.qps` 中目标词的全拼、简拼和混拼。索引覆盖是理论匹配，实际候选受分音、候选数量和排序限制。这项计数不能单独证明过拟合或提升的因果。区间按场景分层、同音对成组、其余逐题配对重采样 4000 次，取百分位 95% 区间。该区间只反映当前样本上的变化，未覆盖调参偏差、时延波动或人与人之间的差异。
