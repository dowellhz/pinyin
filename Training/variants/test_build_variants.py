from collections import Counter
import gzip
import json
from pathlib import Path
import random
import tempfile
import unittest

import build_variants as b
import prepare_external as ext


class VariantTests(unittest.TestCase):
    def test_plan(self):
        for bad in [-60, 0, 12, 30, 61]:
            with self.assertRaises(ValueError):
                b.plan(bad)
        p = b.plan(30000)
        for band, n in [("3-4", 12000), ("5-8", 18000)]:
            for category in b.WEIGHTS:
                self.assertEqual(sum(v for (cat, _, _), v in p[band].items() if cat == category), n)
            for op in b.PAIRS:
                for sign in "+-":
                    self.assertEqual(p[band]["phonetic", op, sign], n // 12)

    def test_abbreviation(self):
        seq = ("ni", "hao", "shi", "jie")
        self.assertEqual(b.abbreviate(seq, "first", None), ("nhsj", ""))
        self.assertEqual(b.abbreviate(seq, "digraph", None), ("nhshj", ""))
        self.assertIsNone(b.abbreviate(("ni", "hao"), "digraph", None))
        for keys in ("nhsj", "nhshj", "nihsjie", "nhaoshj", "nihaoshijie"):
            self.assertTrue(b.may_be_abbreviated(seq, keys))
        for keys in ("nh", "nhsjx", "nhiashijie"):
            self.assertFalse(b.may_be_abbreviated(seq, keys))
        rng = random.Random(100)
        for tag in b.WEIGHTS["mixed"]:
            keys, mask = b.abbreviate(seq, tag, rng)
            self.assertTrue(b.may_be_abbreviated(seq, keys))
            self.assertEqual(b.mixed_shape(mask), tag)
            sample = dict(category="mixed", edit=tag, keys=keys, target="你好世界",
                          clean="nihaoshijie", syllables=seq, mask=mask)
            self.assertTrue(b.valid_row(sample))
            self.assertFalse(b.valid_row(dict(sample, mask="0")))
            self.assertFalse(b.valid_row(dict(sample, mask="1111")))
        self.assertIsNone(b.abbreviate(("a", "ni", "bu"), "interleave", rng))
        self.assertIsNone(b.abbreviate(("a", "ni", "bu", "hao"), "partial", rng))

    def test_phonetic(self):
        for tag, a, z in [("z-zh", "zai", "zhai"), ("c-ch", "ci", "chi"), ("s-sh", "si", "shi"),
                          ("an-ang", "fan", "fang"), ("en-eng", "hen", "heng"), ("in-ing", "jin", "jing")]:
            self.assertEqual(b.sounds(a)[tag], z)
            self.assertEqual(b.sounds(z)[tag], a)
        self.assertNotIn("s-sh", b.sounds("xiao"))
        self.assertNotIn("in-ing", b.sounds("yinzi"))
        self.assertNotIn("an-ang", b.sounds("yuan"))
        self.assertIn(("s-sh", "jintiansi", 2), set(b.phonetic(("jin", "tian", "shi"))))

    def test_keyboard(self):
        self.assertEqual(b.key_edit("yue", "repeat", 1), "yuue")
        self.assertEqual(b.key_edit("yue", "omit", 1), "ye")
        self.assertEqual(b.key_edit("yue", "insert", 0, "t"), "tyue")
        self.assertEqual(b.key_edit("yue", "adjacent", 1, "i"), "yie")
        self.assertEqual(b.key_edit("yue", "diagonal", 1, "j"), "yje")
        self.assertEqual(b.key_edit("yue", "swap", 1), "yeu")
        self.assertIsNone(b.key_edit("yue", "adjacent", 1, "z"))
        self.assertIsNone(b.key_edit("yue", "swap", 2))
        self.assertIsNone(b.key_edit("yy", "swap", 0))
        for letter in b.KEYS:
            for diagonal in (True, False):
                for other in b.neighbors(letter, diagonal):
                    self.assertIn(letter, b.neighbors(other, diagonal))

    def test_no_confusion_alias(self):
        r = dict(target="今天是", clean="jintianshi", syllables=["jin", "tian", "shi"],
                 category="keyboard", edit="omit", letter=8, keys="jintiansi")
        self.assertFalse(b.valid_row(r))  # s/sh
        self.assertFalse(b.valid_row(dict(r, letter=9, keys="jintiansh")))  # digraph
        self.assertTrue(b.valid_row(dict(r, letter=0, keys="intianshi")))
        self.assertFalse(b.valid_row(dict(r, letter=-1)))
        self.assertFalse(b.valid_row(dict(r, keys="jintianshi")))
        self.assertFalse(b.valid_row(dict(r, category="broken")))

    def test_exclusions(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "set.labels"
            path.write_text(json.dumps(dict(unit="chat/27/2", keys="gogogo", target="今天",
                                            context="等到", clean="jintian")) + "\n")
            table = Path(folder) / "table.tsv"
            table.write_text("group\tkeys\ttarget\n短词\thaochi\t好吃\n", encoding="utf-8-sig")
            guard = b.Exclusions([path, table])
            self.assertEqual(guard.docs, {27})
            for text in ("好吃", "今天", "等到今天"):
                self.assertFalse(guard.safe_target(text))
            for code in ("gogogo", "jintian", "haochi"):
                self.assertFalse(guard.safe_code(code))
            self.assertTrue(guard.safe_target("今天吃什么"))
            self.assertEqual(guard.identity, b.Exclusions([table, path]).identity)
            self.assertEqual(guard.count, 2)
            chat = Path(folder) / "chat.gz"
            with gzip.open(chat, "wt", encoding="utf-8") as stream:
                stream.write('["今天吃什么","周末去哪里"]\n' * 6)
            with self.assertRaises(ValueError):
                list(b.generate(chat, guard, 60, 16, 6))

    def test_sanitize(self):
        self.assertEqual(list(b.targets(["你好，今天吃什么？", "点击这里", "订单号1234", "哈哈哈哈"])),
                         ["今天吃什么"])
        self.assertFalse(b.spell("a?!"))
        self.assertEqual(b.spell("你好世界"), ("ni", "hao", "shi", "jie"))


class ExternalTests(unittest.TestCase):
    def test_single_edit(self):
        self.assertTrue(ext.one_letter("tian", "tin", "missing"))
        self.assertTrue(ext.one_letter("tian", "tiaan", "extra"))
        self.assertTrue(ext.one_letter("tian", "tuan", "typo"))
        self.assertFalse(ext.one_letter("tian", "tain", "typo"))
        self.assertFalse(ext.one_letter("tian", "tian", "typo"))
        self.assertFalse(ext.one_letter("tian", "ta", "missing"))

    def test_external_alignment_and_duplicate(self):
        row = dict(org_sentences="今天吃什么", org_sentences_pinyin="jin tian chi shen me",
                   pesedo_pinyin="jin tuan chi shen me", pseudo_type="invalid",
                   noise_num="1.0", pesedo_details=str([dict(origin_token="tian", noise_token="tuan",
                                                               noise_type="typo")]))
        data, meta = ext.keyboard_data([row, row], b.Exclusions([]))
        self.assertEqual(len(data), 2)
        self.assertEqual(meta["selected"], Counter(typo=1))
        self.assertEqual(data[0][2], data[1][2])
        self.assertEqual(data[0][1], "jintuanchishenme")
        self.assertEqual(data[1][1], "jintianchishenme")
        bad = dict(row, org_sentences="今天")
        self.assertFalse(ext.keyboard_data([bad], b.Exclusions([]))[0])

    def test_bad_sources(self):
        with tempfile.TemporaryDirectory() as folder:
            f = Path(folder) / "file"
            f.write_text("unknown\n")
            with self.assertRaises(ValueError):
                ext.load_source(f)
            with self.assertRaises(ValueError):
                ext.word_data(f, b.Exclusions([]))
            with self.assertRaises(ValueError):
                ext.save_tsv(Path(folder) / "bad.tsv", [("x", "3", "测试")])


if __name__ == "__main__":
    unittest.main()
