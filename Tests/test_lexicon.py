from pathlib import Path
import struct
import tempfile
import unittest

from Tools.lexicon import aliases, apple_words, continuations, read_misreadings_tsv, read_scel, read_tsv, spellings


def field(data):
    return struct.pack('<H', len(data)) + data


def tiny_scel():
    header = bytearray(0x1544)
    struct.pack_into('<I', header, 0, 0x1540)
    struct.pack_into('<II', header, 0x120, 1, 2)
    struct.pack_into('<I', header, 0x1540, 2)
    for i, syllable in enumerate(['ni', 'hao']):
        header += struct.pack('<H', i) + field(syllable.encode('utf-16le'))
    header += struct.pack('<H', 2) + field(struct.pack('<HH', 0, 1))
    for word in ['你好', '你号']:
        header += field(word.encode('utf-16le')) + field(bytes(10))
    return header


class LexiconTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / 'sample'

    def test_read_groups_and_ignore_trailer(self):
        self.path.write_bytes(tiny_scel() + b'trailer')
        self.assertEqual(list(read_scel(self.path)),
                         [('你好', ('ni', 'hao'), 1500), ('你号', ('ni', 'hao'), 1500)])

    def test_both_mixed_forms(self):
        keys = set(aliases(("shu", "ju", "ku")))
        self.assertTrue({"sjk", "shujk", "sjku"} <= keys)

    def test_umlaut_variants_preserve_syllables(self):
        self.assertEqual(spellings(('zhan', 'lve')), ('zhanlve', 'zhanlue'))
        self.assertEqual(spellings(('nve', 'dai')), ('nvedai', 'nuedai'))
        self.assertEqual(spellings(('nv', 'er')), ('nver',))
        self.assertEqual(spellings(('lv', 'e')), ('lve',))
        self.assertEqual(spellings(('lv', 'xing')), ('lvxing',))

    def test_continuations_are_bounded_and_use_complete_suffixes(self):
        from collections import Counter
        data = Path(__file__).parents[1] / 'Data'
        entries = list(read_tsv(data / 'online.tsv')) + list(read_tsv(data / 'colloquial.tsv'))
        rows = list(continuations(entries))
        self.assertIn(('^dachang', '互联网大厂', 3), rows)
        self.assertIn(('^dachang', '猪大肠', 1), rows)
        self.assertIn(('^na', '都拿', 1), rows)
        self.assertNotIn(('^chang', '大厂', 1), rows)
        self.assertNotIn(('^dc', '互联网大厂', 3), rows)
        self.assertLessEqual(max(Counter(key for key, _, _ in rows).values()), 16)

    def test_name_parts(self):
        for stem in ("given", "surnames"):
            rows = list(read_tsv(Path(__file__).parents[1] / "Data" / (stem + ".tsv")))
            self.assertEqual(len(rows), len(set(word for word, _, _ in rows)))
            for word, parts, priority in rows:
                self.assertLessEqual(len(word), 2)
                self.assertTrue(0 < priority < 65536)

    def test_spoken_and_city_readings(self):
        data = Path(__file__).parents[1] / "Data"
        syllables = {row.split("\t")[1] for row in (data / "base.tsv").read_text().splitlines()
                     if row and not row.startswith("#") and len(row.split("\t")[0]) == 1}
        for stem in ("spoken", "cities", "online", "colloquial"):
            rows = list(read_tsv(data / (stem + ".tsv")))
            self.assertEqual(len(rows), len({word for word, _, _ in rows}))
            for word, parts, weight in rows:
                self.assertFalse(set(parts) - syllables, word)
                self.assertGreater(weight, 0)
                self.assertLessEqual(sum(map(len, parts)), 63)
                if stem == "spoken":
                    self.assertTrue(0 < weight <= 10000 and len(word) <= 4)
        mis_rows = list(read_misreadings_tsv(data / "misreadings.tsv"))
        self.assertEqual(len(mis_rows), len({(word, parts) for word, parts, _, _ in mis_rows}))
        self.assertIn(("模板", ("mo", "ban"), "模mú板"), {(w, p, n) for w, p, _, n in mis_rows})
        for word, parts, weight, note in mis_rows:
            self.assertFalse(set(parts) - syllables, word)
            self.assertGreater(weight, 0)
            self.assertLessEqual(sum(map(len, parts)), 63)
            self.assertNotEqual(note, word)

    def test_bad_scel(self):
        for data in [b'bad', tiny_scel()[:-1]]:
            self.path.write_bytes(data)
            with self.assertRaises(ValueError):
                list(read_scel(self.path))

    def test_apple_words(self):
        self.path.write_bytes(b'i\0\0\0' + ('11,首词\0后词\0'*12).encode('utf-16le'))
        self.assertEqual(list(apple_words(self.path)), ['首词', '后词'] * 12)

    def test_custom(self):
        self.path.write_text('女儿\tnü er\t250\n', encoding='utf8')
        self.assertEqual(list(read_tsv(self.path)), [('女儿', ('nv', 'er'), 250)])
        self.path.write_text('你好\tni\n', encoding='utf8')
        with self.assertRaises(ValueError):
            list(read_tsv(self.path))


if __name__ == '__main__':
    unittest.main()
