"""Prepare the offline native 8M build. Other exports are for isolated experiments."""
import hashlib
import json
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile

MODEL = {
    "id": "msime/pinyin-ime-keystroke-reranker-8M",
    "revision": "ea91fcbc94ab8d801faab250ee02d78ed0de5b77",
    "files": {
        "LICENSE": "cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30",
        "NOTICE": "e120d424d4d7d8cc006c7adcd02a748e83a07cdae8f35f31fefd431e56168d1e",
        "lm_step.ort": "e036febfb8f7bdf941f1637be127ff539ea95b937a4c2a27f4c6ab897138fc6c",
        "model.json": "33e2b903a0d576730488864a007e67d518d8c7123572e6f4f77a80487fb5eda5",
        "vocab.json": "d7fb2e70de9f0c2c65b822a8fbf604655bfef6d0dcd8f1975d73f1cd5ea7f038"
    }
}
ORT = "onnxruntime-osx-arm64-1.23.2"
ARCHIVE_SHA = "b4d513ab2b26f088c66891dbbc1408166708773d7cc4163de7bdca0e9bbb7856"
CACHE = Path("build/smart")
DEFAULT = Path(__file__).resolve().parents[1] / "Resources/Smart"
INT8 = "int8-weights-fp16-matmul"
INT8_V2 = "int8-v2-weights-fp16-matmul"
MIX4 = "int8-emb-int4-block64-fp16-matmul"
GRAPH_8M = "dedab22c6469ad631819a8143fd6a2f3c20f7b78d0b61cf43af135b2e595b83d"
NAMES_8M = "7580321296601c5ac11eefa63fafef1d4b52a6aa08165f2a23ac25b1dba5f5b6"
VOCAB_8M = "88af375c73616693524e5c7144dda493c1aff157c1e1feeef5ccc49830085289"
PAIRS_8M = "51319f77bd3dba6455c4972f62bb66bb904aec23a37e0dff45ed2fd4c5d4ee5d"
STROKES = "5566aec52777f75a269f97d6a4b050a9c0055f1cd6eec6d587d75381894463d3"
SHORT_WORDS = "796f797bb09e0853712727ad0d4946c9ebd11b5cd97a895ada761c57f7ff0c2f"
VARIANTS = "2fd040c01e35301a9f6bdefe716a7a2fe23697bc35d0d985aab0a1f21d1001fe"


def fetch(relative, url, digest, offline=False):
    dest = CACHE / relative
    dest.parent.mkdir(parents=True, exist_ok=True)
    if dest.exists() and hashlib.sha256(dest.read_bytes()).hexdigest() == digest:
        return dest
    if offline:
        raise SystemExit(f"缺少对照实验缓存 {dest}，请先运行 python3 Tools/smart.py --reference")
    with tempfile.TemporaryDirectory(dir=CACHE) as temp:
        partial = Path(temp) / "download"
        subprocess.run(["curl", "-fLsS", "--proto", "=https", "--retry", "2",
                        "-o", partial, url], check=True)
        if hashlib.sha256(partial.read_bytes()).hexdigest() != digest:
            raise ValueError(f"SHA-256 mismatch for {relative}")
        partial.replace(dest)
    return dest


def native_size(width, quantization, context_chars=20, ff_dim=560, layers=8):
    if context_chars == 32:
        if width == "8m" and quantization == INT8:
            d, ff, layers, pos = 256, 560, 8, 64
            matrices = 12288 * d + layers * (d * (d + 128) + d * d + 2 * ff * d + d * ff)
            scales = 12288 + layers * ((d + 128) + d + 2 * ff + d)
            norms_and_bias = 12288 + layers * (d + 64 + d) + d
            header = struct.pack("<8s6I", b"QPCAUS06", d, ff, layers, pos, 12288, 32)
            return header, len(header) + matrices + 4 * (scales + norms_and_bias)
        if width == "8m" and quantization == MIX4:
            if ff_dim < 256 or ff_dim > 2048 or (ff_dim % 64) != 0 or not (4 <= layers <= 12):
                raise ValueError("Unsupported QPCAUS09 geometry")
            d, pos = 256, 64
            emb_bytes = 12288 * 4 + 12288 * d
            bias_skip_out = 12288 * 4 + d * 4 + d * 4
            def p4(out_f, in_f):
                n = out_f * in_f
                return (n // 64) * 2 + (n // 2)
            per_layer = (d * 4 + p4(d + 128, d) + 64 * 4 + 10 * 4 +
                         p4(d, d) + d * 4 + p4(2 * ff_dim, d) + p4(d, ff_dim))
            header = struct.pack("<8s6I", b"QPCAUS09", d, ff_dim, layers, pos, 12288, 32)
            return header, len(header) + emb_bytes + bias_skip_out + layers * per_layer
        if width == "8m" and quantization == INT8_V2:
            if ff_dim < 256 or ff_dim > 2048 or (ff_dim % 16) != 0 or not (4 <= layers <= 12):
                raise ValueError("Unsupported QPCAUS10 geometry")
            d, pos = 256, 64
            emb_bytes = 12288 * 4 + 12288 * d
            bias_skip_out = 12288 * 4 + d * 4 + d * 4
            def p8(out_f, in_f):
                return out_f * 4 + out_f * in_f
            per_layer = (d * 4 + p8(d + 128, d) + 64 * 4 + 10 * 4 +
                         p8(d, d) + d * 4 + p8(2 * ff_dim, d) + p8(d, ff_dim))
            header = struct.pack("<8s6I", b"QPCAUS10", d, ff_dim, layers, pos, 12288, 32)
            return header, len(header) + emb_bytes + bias_skip_out + layers * per_layer
        raise ValueError("Unsupported ModernLM native configuration")
    d, ff = {"8m": (256, 1024), "16m": (384, 1664)}[width]
    matrices = 12288*d + 6*(4*d*d + 2*d*ff)
    channels = 12288 + 6*(5*d + ff)
    floats = channels + 32*d + 6*4*d + 2*d  # Bias, positions and normalization
    if quantization == "int8-weights-fp16-matmul":
        tag = b"QPCAUS01"
        packed = matrices + 4*channels
    elif quantization == "int4-block64-fp16-matmul":
        tag = b"QPCAUS04"
        packed = matrices//2 + 2*(matrices//64)
    else:
        raise ValueError("Unknown native quantization")
    header = struct.pack("<8s6I", tag, d, ff, 6, 32, 12288, 20)
    return header, len(header) + packed + 4*floats


def standalone_files(folder):
    """Validate the independent export before copying anything into a bundle."""
    source = Path(folder)
    meta = json.loads((source / "model.json").read_text())
    formats = {"qingpin-native-v1": "lm.qpc", "qingpin-causal-v1": "lm.onnx"}
    if (meta.get("format") not in formats or meta.get("version") != 1 or
            meta.get("context_chars") not in (20, 32) or meta.get("size") not in {"8m", "16m"}):
        raise ValueError("Unsupported QingPin model")
    graph = formats[meta["format"]]
    if graph == "lm.qpc":
        with (source / graph).open("rb") as f:
            raw_hdr = f.read(32)
        if len(raw_hdr) == 32 and meta.get("quantization") in (MIX4, INT8_V2) and meta.get("context_chars") == 32:
            _, _, ff_hdr, l_hdr, _, _, _ = struct.unpack("<8s6I", raw_hdr)
            header, size = native_size(meta["size"], meta.get("quantization"), 32, ff_dim=ff_hdr, layers=l_hdr)
        else:
            header, size = native_size(meta["size"], meta.get("quantization"), meta.get("context_chars"))
        if raw_hdr[:len(header)] != header or (source / graph).stat().st_size != size or meta.get("graph_bytes") != size:
            raise ValueError("Native weight file does not match its configuration")
    for name, digest in ((graph, "graph"), ("vocab.json", "vocabulary")):
        if hashlib.sha256((source / name).read_bytes()).hexdigest() != meta.get(digest):
            raise ValueError(f"SHA-256 mismatch for {name}")
    tokens = json.loads((source / "vocab.json").read_text())["tokens"]
    if (not isinstance(tokens, list) or len(tokens) != 12288 or
            tokens[:4] != ["<pad>", "<unk>", "<bos>", "<eos>"] or
            not all(isinstance(t, str) and len(t) == 1 and "一" <= t <= "鿿" for t in tokens[4:]) or
            len(set(tokens)) != len(tokens)):
        raise ValueError("Unsupported QingPin vocabulary")
    paths = [source / name for name in (graph, "vocab.json", "model.json", "NOTICE", "LCCC-LICENSE")]
    spelling = source / "variants.qpv"
    if "variants" in meta or spelling.exists():
        if (graph != "lm.qpc" or meta["size"] != "8m" or meta.get("quantization") not in (INT8, INT8_V2, MIX4)
                or meta.get("variants_parameters") not in (0, 66752) or not spelling.is_file()
                or not 0 < spelling.stat().st_size <= 1024 * 1024):
            raise ValueError("Missing or invalid spelling resource")
        data = spelling.read_bytes()
        tag = b"QPRDG001" if meta.get("variants_parameters") == 0 else b"QPVAR001"
        binding = tag + bytes.fromhex(meta["graph"] + meta["vocabulary"])
        if not data.startswith(binding) or hashlib.sha256(data).hexdigest() != meta.get("variants"):
            raise ValueError("Mismatched spelling resource")
        paths.append(spelling)
    if not all(path.is_file() for path in paths):
        raise ValueError("Missing model attribution or resource")
    return paths


def native_notice(source):
    """Append model attribution to the common dictionary credits."""
    return (source.rstrip() + "\n\n智能选词使用字在独立模型和 macOS Accelerate。"
            "模型与语料署名见 Smart/NOTICE，对话语料许可见 Smart/LCCC-LICENSE。\n")


def default_files(folder):
    folder = Path(folder)
    files = standalone_files(folder)
    meta = json.loads((folder / "model.json").read_text())
    if (meta.get("size"), meta.get("parameters"), meta.get("context_chars"), meta.get("quantization"),
            meta.get("graph"), meta.get("vocabulary")) != (
            "8m", 7914574, 32, INT8_V2, GRAPH_8M, VOCAB_8M):
        raise ValueError("Expected the pinned QingPin 8M INT8 export")
    if (meta.get("variants"), meta.get("variants_parameters")) != (VARIANTS, 0) or "variants_source" in meta:
        raise ValueError("Expected the pinned QingPin reading index")
    if set(folder.iterdir()) != set(files):
        raise ValueError("Unexpected files in the default model directory")
    return files


def checked_pairs(resources):
    path = resources / "pairs.qpl"
    if (not path.is_file() or path.stat().st_size != 992940 or
            hashlib.sha256(path.read_bytes()).hexdigest() != PAIRS_8M):
        raise ValueError("Missing or invalid QingPin character transitions")
    return path


def checked_names(resources):
    path = resources / "name-scores.json"
    if (not path.is_file() or path.stat().st_size > 65536 or
            hashlib.sha256(path.read_bytes()).hexdigest() != NAMES_8M or
            json.loads(path.read_text(encoding="utf8")).get("graph") != GRAPH_8M):
        raise ValueError("Missing or invalid name scores for the current INT8 model")
    return path


def checked_short_words(resources):
    path = resources / "short.qps"
    if (not path.is_file() or path.stat().st_size != 2184652 or
            hashlib.sha256(path.read_bytes()).hexdigest() != SHORT_WORDS):
        raise ValueError("Missing or invalid QingPin short-word index")
    return path


def verify_bundle(app):
    contents = Path(app) / "Contents"
    smart = contents / "Resources/Smart"
    checked_pairs(smart.parent)
    checked_names(smart.parent)
    checked_short_words(smart.parent)
    strokes = smart.parent / "strokes.qps"
    if strokes.exists() or (contents / "Info.plist").exists():
        if not strokes.is_file() or hashlib.sha256(strokes.read_bytes()).hexdigest() != STROKES:
            raise ValueError("Missing or invalid Mac stroke index")
    if (contents / "Frameworks/libonnxruntime.dylib").exists():
        raise ValueError("Unexpected inference runtime")
    for source, target in zip(default_files(DEFAULT), default_files(smart)):
        if source.name != "lm.qpc" and source.read_bytes() != target.read_bytes():
            raise ValueError(f"Outdated model resource {target.name}")


def prepare(contents, obj, *, offline=True, standalone=None, reference=False):
    if reference and standalone is not None:
        raise ValueError("Choose only one scoring backend")
    if not reference and standalone is None:
        standalone = DEFAULT
    smart = contents / "Resources/Smart"
    smart.mkdir(parents=True, exist_ok=True)
    frameworks = contents / "Frameworks"
    if standalone is not None:
        if (smart / "lm_step.ort").exists() or (smart / "Compact").exists():
            raise ValueError("Use a clean resource tree for independent models")
        standard = Path(standalone).resolve() == DEFAULT
        files = default_files(standalone) if standard else standalone_files(standalone)
        if standard:
            for resource in (checked_pairs(DEFAULT.parent), checked_names(DEFAULT.parent),
                             checked_short_words(DEFAULT.parent)):
                shutil.copyfile(resource, smart.parent / resource.name)
        elif any((smart.parent / s).exists() for s in ("pairs.qpl", "name-scores.json", "short.qps")):
            raise ValueError("Use a clean resource tree for experimental models")
        native = files[0].name == "lm.qpc"
        if native and ((frameworks / "libonnxruntime.dylib").exists()
                       or {p.name for p in smart.iterdir()} - {p.name for p in files}):
            raise ValueError("Unexpected resources in native build")
        if (smart / ("lm.onnx" if native else "lm.qpc")).exists():
            raise ValueError("Cannot combine scoring backends")
        for path in files:
            shutil.copyfile(path, smart / path.name)
        if native:
            if obj is None:  # Xcode compiles SmartRanker.mm for each target architecture.
                return
            subprocess.run(["clang++", "-std=c++17", "-O3", "-fno-math-errno",
                            "-Wall", "-Wextra", "-Werror", "-fobjc-arc", "-DQP_NATIVE_ONLY",
                            "-c", "Sources/SmartRanker.mm", "-o", obj], check=True)
            return
    else:
        if (smart / "lm.onnx").exists() or (smart / "lm.qpc").exists():
            raise ValueError("Use a clean resource tree for the reference model")
        base = f"https://huggingface.co/{MODEL['id']}/resolve/{MODEL['revision']}"
        for name, digest in MODEL["files"].items():
            shutil.copyfile(fetch("ms/" + name, f"{base}/{name}", digest, offline), smart / name)
    frameworks.mkdir(exist_ok=True)
    archive = fetch("ort.tgz", f"https://github.com/microsoft/onnxruntime/releases/download/v1.23.2/{ORT}.tgz",
                    ARCHIVE_SHA, offline)
    with tempfile.TemporaryDirectory(dir=CACHE) as temp:
        subprocess.run(["tar", "-xzf", archive, "-C", temp], check=True)
        ort = Path(temp) / ORT
        for name in ["LICENSE", "Privacy.md", "ThirdPartyNotices.txt"]:
            shutil.copyfile(ort / name, smart / ("ORT-" + name))
        shutil.copy(ort / "lib/libonnxruntime.dylib", frameworks / "libonnxruntime.dylib")
        subprocess.run(["clang++", "-std=c++17", "-Os", "-Wall", "-Wextra", "-Werror",
                        "-fobjc-arc", "-DQP_TRAINING_ORT", "-ITraining/solo", "-isystem", ort / "include",
                        "-c", "Sources/SmartRanker.mm",
                        "-o", obj], check=True)


if __name__ == "__main__":
    import argparse
    parser = argparse.ArgumentParser()
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--native", type=Path)
    mode.add_argument("--reference", action="store_true", help="Prepare the isolated legacy benchmark")
    mode.add_argument("--check-bundle", type=Path)
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    if args.check_bundle:
        if args.output:
            parser.error("--check-bundle does not produce a build")
        try:
            verify_bundle(args.check_bundle)
        except (OSError, ValueError, KeyError) as error:
            parser.exit(1, f"{error}\n")
    elif args.reference:
        if args.output:
            parser.error("--reference uses only the research cache")
        Path("build").mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir="build") as folder:
            prepare(Path(folder), Path(folder)/"reference.o", offline=False, reference=True)
    elif args.output is None and args.native is None:
        default_files(DEFAULT)
        print("QingPin 8M INT8 verified", GRAPH_8M)
    else:
        if args.output is None or (args.native and not (args.native / "lm.qpc").is_file()):
            parser.error("--native needs a native model folder and a separate --output directory")
        path = args.output / "QingPin.app/Contents"
        if (path / "Resources/Smart").exists():
            parser.error("A new output directory is required for the independent model")
        prepare(path, args.output / "SmartRanker.o", offline=True, standalone=args.native)
        notice = native_notice(Path("Data/NOTICE.md").read_text())
        (path / "Resources/NOTICE.md").write_text(notice)
