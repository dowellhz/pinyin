"""Small deterministic tests for the offline short-word compiler."""
import importlib.util
import json
from pathlib import Path
import struct
from tempfile import TemporaryDirectory
import unittest

from . import short_words as sw


class ShortWordTests(unittest.TestCase):
    def test_readings_keep_boundaries(self):
        with TemporaryDirectory() as tmp:
            source = Path(tmp) / "words.tsv"
            source.write_text("# header\n西安\txi an\t2\n西安\txi an\t9\n西安\txian\t99\n"
                              "西安\txi 1\t99\n很长的句子\then chang de ju zi\t100\n")
            self.assertEqual(sw.readings([source]), {("西安", ("xi", "an")): 9})

    @unittest.skipIf(importlib.util.find_spec("ahocorasick") is None, "requires ahocorasick")
    def test_all_occurrences_no_match_across_breaks(self):
        tokens = ["<pad>", "<unk>", "<bos>", "<eos>", "天", "气", "好"]
        trie = sw.matcher(["天天", "天气", "天天气", "天气好", "好天", "气温"], tokens)
        stream = "".join(map(chr, [2, 4, 4, 5, 6, 3, 2, 4, 5, 1, 6, 3]))
        self.assertCountEqual(list(trie.iter(stream)), [(2, 0), (3, 1), (3, 2), (4, 3), (8, 1)])

    def test_count_independent_conversations(self):
        source = [json.dumps(["天气 好 ！ 天气 好", "天气 好 ！", "今天", "下雨"]),
                  json.dumps(["天气 好。12345", "天气 变化 很快"])]
        counts = [0, 0]
        words, parts = sw.dialogue_counts(source, {"天气": 0, "变化": 1}, counts)
        self.assertEqual(counts, [5, 1])
        self.assertEqual(words["天气"], 2)
        self.assertEqual(parts, {"天气好": 2, "今天": 1, "下雨": 1})
        self.assertNotIn("好", words)

    @unittest.skipIf(importlib.util.find_spec("pypinyin") is None, "requires pypinyin")
    def test_supplements_only_fill_gaps(self):
        lexicon = {
            ("天气", ("tian", "qi")): 20, ("天气好", ("tian", "qi", "hao")): 2,
            ("天气好", ("tian", "qi", "kao")): 1, ("好天气", ("hao", "tian", "qi")): 15,
            ("今天", ("jin", "tian")): 2, ("天气预报", ("tian", "qi", "yu", "bao")): 10,
        }
        rows = [("天气", ("tian", "qi"), 168, 178)]
        words = {"天气": 5000, "天气好": 59, "今天": 179, "好天气": 60, "天气预报": 40}
        parts = {"今天": 41, "天气好": 14, "天气预报": 13, "天气真好": 200, "哈哈哈": 500}
        extra = list(sw.supplemented(rows, lexicon, words, parts))
        self.assertEqual(extra[:1], rows)
        self.assertCountEqual([r[:2] for r in extra[1:]],
                              [("好天气", ("hao", "tian", "qi")), ("天气好", ("tian", "qi", "hao"))])
        self.assertTrue(all(not r[3] for r in extra[1:]))
        parts = {"今天": 42, "好天": 48, "天天": 100}
        extra = list(sw.supplemented([], lexicon, {}, parts))
        self.assertCountEqual([r[0] for r in extra], ["今天", "好天"])
        self.assertTrue(all(r[2] == r[3] > 0 for r in extra))

    def test_two_readings_share_one_count(self):
        variants = {("便宜", ("pian", "yi")): 400000, ("便宜", ("bian", "yi")): 50000}
        counts = {"便宜": (70000, 1300)}
        rows = sorted(sw.select(variants, counts, {"便宜": 2000}))
        self.assertEqual(len(rows), 2)
        self.assertLess(rows[0][2], rows[1][2])
        self.assertLess(rows[0][3], rows[1][3])
        self.assertEqual(rows[0][1][0], "bian")

    def test_one_record_per_reading(self):
        rows = [("数据", ("shu", "ju"), 190, 171),
                ("时间", ("shi", "jian"), 200, 150),
                ("数据库", ("shu", "ju", "ku"), 180, 0),
                ("信息安全", ("xin", "xi", "an", "quan"), 176, 0)]
        data = sw.pack(rows)
        self.assertEqual(data, sw.pack(reversed(rows)))
        magic, syllables, groups, records = struct.unpack_from("<4sIII", data)
        self.assertEqual((magic, syllables, groups, records), (b"QPS1", 9, 3, 4))
        table = 16 + 8*syllables
        self.assertEqual(struct.unpack_from("<II", data, table), (sw.letters("sj"), 0))
        start = table + 8*groups
        self.assertEqual(len(data), start + 12*records)
        code, raw = struct.unpack_from("<I8s", data, start)
        self.assertEqual(raw.decode("utf-16-le").strip("\0"), "时间")
        self.assertEqual((code >> 24, (code >> 16) & 255), (200, 150))
        self.assertNotEqual(code & 4095, struct.unpack_from("<I", data, start+12)[0] & 4095)

    def test_bad_records(self):
        with self.assertRaises(ValueError):
            sw.pack([])
        with self.assertRaises(ValueError):
            sw.pack([("时间", ("shi", "jian"), 100, 100)] * 4097)
        for row in [("时间", ("shi", "jian"), 256, 200), ("时间", ("shi",), 1, 1),
                    ("时间", ("shi", ""), 50, 50),
                    ("时间", ("shi", "7"), 1, 1), ("数据库", ("shu", "ju", "ku"), 1, 1)]:
            with self.assertRaises(ValueError):
                sw.pack([row])

    def test_open_data_entries_and_homophone_calibration(self):
        paths = list(sw.entries())
        self.assertEqual([p.stem for p in paths], list(sw.DATA_TABLES))
        rows = [("实验", ("shi", "yan"), 180, 175), ("试验", ("shi", "yan"), 176, 172)]
        calibrated = dict((r[0], r[3]) for r in sw.calibrate_homophones(rows, {"实验": -3.1, "试验": -4.8}))
        self.assertEqual(max(calibrated.values()), 175)
        self.assertGreater(calibrated["实验"], calibrated["试验"])


if __name__ == "__main__":
    unittest.main()
