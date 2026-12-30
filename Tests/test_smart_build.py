"""Exercise offline resource selection without importing Torch or running an IME."""

import hashlib
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from Tools.smart import DEFAULT, default_files, native_notice, native_size, prepare, standalone_files, verify_bundle


class IndependentBuildTests(unittest.TestCase):
    def test_mac_stroke_table(self):
        from macOS.resources import stroke_index
        from Tools.smart import STROKES
        data = stroke_index()
        self.assertEqual(len(data), 20992 * 26)
        self.assertEqual(hashlib.sha256(data).hexdigest(), STROKES)
        rows = [(data[i:i+24], int.from_bytes(data[i+24:i+26], "little"))
                for i in range(0, len(data), 26)]
        keys = [key for key, _ in rows]
        self.assertEqual(keys, sorted(keys))
        self.assertEqual(sorted(code for _, code in rows), list(range(0x4e00, 0xa000)))

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.model = self.root / "model"
        self.model.mkdir()
        self.contents = self.root / "app/Contents"
        self.tokens = ["<pad>", "<unk>", "<bos>", "<eos>"] + [chr(0x4e00 + n) for n in range(12284)]
        header, self.size = native_size("8m", "int8-weights-fp16-matmul")
        with (self.model / "lm.qpc").open("wb") as f:
            f.write(header)
            f.truncate(self.size)
        (self.model / "NOTICE").write_text("credits")
        (self.model / "LCCC-LICENSE").write_text("license")
        self.write_meta()

    def write_meta(self, **fields):
        (self.model / "vocab.json").write_text(json.dumps({"tokens": self.tokens}))
        meta = dict(format="qingpin-native-v1", version=1, size="8m", context_chars=20,
                    quantization="int8-weights-fp16-matmul", graph_bytes=self.size,
                    graph=hashlib.sha256((self.model / "lm.qpc").read_bytes()).hexdigest(),
                    vocabulary=hashlib.sha256((self.model / "vocab.json").read_bytes()).hexdigest())
        (self.model / "model.json").write_text(json.dumps(dict(meta, **fields)))

    def test_offline_native_build(self):
        with patch("Tools.smart.fetch", side_effect=AssertionError("unexpected fetch")), \
                patch("Tools.smart.subprocess.run") as run:
            prepare(self.contents, self.root / "out.o", offline=True, standalone=self.model)
        self.assertEqual(run.call_count, 1)
        self.assertIn("-DQP_NATIVE_ONLY", run.call_args[0][0])
        copied = self.contents / "Resources/Smart"
        self.assertEqual(set(p.name for p in copied.iterdir()),
                         {"lm.qpc", "vocab.json", "model.json", "NOTICE", "LCCC-LICENSE"})
        self.assertFalse((copied.parent / "pairs.qpl").exists())
        self.assertFalse((copied.parent / "name-scores.json").exists())
        self.assertFalse((copied.parent / "short.qps").exists())
        self.assertFalse((self.contents / "Frameworks/libonnxruntime.dylib").exists())

    def test_default_is_one_offline_8m_export(self):
        with patch("Tools.smart.fetch", side_effect=AssertionError("unexpected download")), \
                patch("Tools.smart.subprocess.run") as run:
            prepare(self.contents, self.root / "ranker.o")
        self.assertIn("-DQP_NATIVE_ONLY", run.call_args[0][0])
        verify_bundle(self.contents.parent)
        short = self.contents / "Resources/short.qps"
        index = short.read_bytes()
        self.assertEqual(index[:4], b"QPS1")
        self.assertEqual(index, (DEFAULT.parent / short.name).read_bytes())
        short.write_bytes(index[:-1] + bytes([index[-1] ^ 1]))
        with self.assertRaisesRegex(ValueError, "short-word index"):
            verify_bundle(self.contents.parent)
        short.unlink()
        with self.assertRaisesRegex(ValueError, "short-word index"):
            verify_bundle(self.contents.parent)
        short.write_bytes(index)
        pairs = self.contents / "Resources/pairs.qpl"
        data = pairs.read_bytes()
        self.assertEqual(data[:4], b"QPL1")
        self.assertEqual(data, (DEFAULT.parent / pairs.name).read_bytes())
        for changed in (data[:-1], data[:-1] + bytes([data[-1] ^ 1])):
            pairs.write_bytes(changed)
            with self.assertRaisesRegex(ValueError, "character transitions"):
                verify_bundle(self.contents.parent)
        pairs.unlink()
        with self.assertRaisesRegex(ValueError, "character transitions"):
            verify_bundle(self.contents.parent)
        pairs.write_bytes(data)
        names = self.contents / "Resources/name-scores.json"
        original = names.read_bytes()
        self.assertEqual(json.loads(original)["graph"], json.loads((DEFAULT / "model.json").read_text())["graph"])
        names.write_bytes(b"{}")
        with self.assertRaisesRegex(ValueError, "name scores"):
            verify_bundle(self.contents.parent)
        names.write_bytes(original)
        meta = json.loads((DEFAULT / "model.json").read_text())
        self.assertEqual(meta["size"], "8m")
        self.assertEqual(meta["parameters"], 7914574)
        self.assertEqual(meta["context_chars"], 32)
        self.assertEqual(meta["graph_bytes"], 8080736)
        self.assertEqual(meta["quantization"], "int8-v2-weights-fp16-matmul")
        self.assertEqual(meta["parameters"] + meta["variants_parameters"], 7914574)
        channel = self.contents / "Resources/Smart/variants.qpv"
        blob = channel.read_bytes()
        self.assertEqual(blob[:8], b"QPRDG001")
        self.assertEqual(blob[8:72].hex(), meta["graph"] + meta["vocabulary"])
        self.assertEqual(hashlib.sha256(blob).hexdigest(), meta["variants"])
        channel.write_bytes(blob[:-1] + bytes([blob[-1] ^ 1]))
        with self.assertRaisesRegex(ValueError, "spelling resource"):
            verify_bundle(self.contents.parent)
        channel.unlink()
        with self.assertRaisesRegex(ValueError, "spelling resource"):
            verify_bundle(self.contents.parent)
        channel.write_bytes(blob)
        with self.assertRaises(ValueError):
            default_files(self.model)
        smart = self.contents / "Resources/Smart"
        (smart / "Compact").mkdir()
        with self.assertRaises(ValueError):
            verify_bundle(self.contents.parent)
        (smart / "Compact").rmdir()
        (self.contents / "Frameworks").mkdir()
        (self.contents / "Frameworks/libonnxruntime.dylib").touch()
        with self.assertRaises(ValueError):
            verify_bundle(self.contents.parent)

    def test_mixing_graphs_is_rejected(self):
        smart = self.contents / "Resources/Smart"
        smart.mkdir(parents=True)
        (smart / "lm_step.ort").touch()
        with self.assertRaises(ValueError):
            prepare(self.contents, self.root / "out.o", standalone=self.model)
        self.assertFalse((smart / "lm.qpc").exists())

    def test_bad_resource(self):
        self.write_meta(format="other")
        with self.assertRaises(ValueError):
            standalone_files(self.model)
        self.write_meta(context_chars=44)
        with self.assertRaises(ValueError):
            standalone_files(self.model)
        self.write_meta()
        (self.model / "lm.qpc").write_bytes(b"changed")
        with self.assertRaises(ValueError):
            standalone_files(self.model)
        self.tokens[-1] = self.tokens[-2]
        self.write_meta()
        with self.assertRaises(ValueError):
            standalone_files(self.model)

    def test_mismatched_native_layout(self):
        self.assertEqual(self.size, 8132640)
        self.assertEqual(native_size("8m", "int4-block64-fp16-matmul")[1], 4341792)
        for config in [dict(size="16m"), dict(quantization="int4-block64-fp16-matmul"),
                       dict(quantization="other"), dict(graph_bytes=self.size-1)]:
            self.write_meta(**config)
            with self.assertRaises(ValueError):
                standalone_files(self.model)

    def test_native_notice_keeps_dictionary_credits(self):
        original = (Path(__file__).resolve().parents[1] / "Data/NOTICE.md").read_text()
        text = native_notice(original)
        self.assertIn("Smart/NOTICE", text)
        self.assertIn("phrase-pinyin-data", text)
        self.assertIn("pypinyin", text)
        self.assertNotIn("rime-ice", text)
        self.assertIn("THUOCL", text)
        self.assertNotIn("msime", text)
        self.assertNotIn("ONNX Runtime", text)


if __name__ == "__main__":
    unittest.main()
