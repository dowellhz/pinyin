"""Build a sorted, read-only lexicon. No input method process runs Python."""
import argparse
from collections import defaultdict
from pathlib import Path
import math
import re
import struct
import sys

ROOT = Path(__file__).resolve().parents[1]
APPLE = Path('/System/Library/LinguisticData/RequiredAssets_zh-Hans.bundle/AssetData')
HAN = re.compile(r'[一-鿿]{1,16}')


def read_scel(path):
    data = path.read_bytes()
    if data[:4] != b'\x40\x15\0\0':
        raise ValueError('非标准 SCEL 文件')
    pos = 0x1544
    count, = struct.unpack_from('<I', data, pos - 4)
    if not 1 <= count <= 2048:
        raise ValueError('拼音表长度异常')

    def number():
        nonlocal pos
        value, = struct.unpack_from('<H', data, pos)
        pos += 2
        return value

    def field():
        nonlocal pos
        size = number()
        pos += size
        if pos > len(data):
            raise ValueError('数据不完整')
        return data[pos-size:pos]

    sounds = {}
    for _ in range(count):
        index = number()
        sounds[index] = field().decode('utf-16le').lower().replace('ü', 'v')
    # The phrase area starts immediately after the variable-length sound list.
    groups, expected = struct.unpack_from('<II', data, 0x120)
    total = 0
    for _ in range(groups):
        group = number()
        total += group
        raw = field()
        parts = tuple(sounds[i] for i, in struct.iter_unpack('<H', raw))
        for _ in range(group):
            word = field().decode('utf-16le')
            field()  # extension fields differ across versions
            if len(parts) == len(word) and HAN.fullmatch(word):
                yield word, parts, 1500
    if total != expected:
        raise ValueError('词数与文件头不符')


def apple_words(path):
    # Only use the consecutive, NUL-terminated UTF-16 phrase list. No private APIs.
    data = path.read_bytes()
    if data[:4] != b'i\0\0\0':
        return
    text = data.decode('utf-16le', errors='replace')
    match = re.search(r'(?:(?:[0-9]+,)?[一-鿿]{2,16}\x00){24}', text)
    if match:
        for row in text[match.start():].split('\0'):
            word = row.rsplit(',', 1)[-1]
            if 2 <= len(word) <= 12 and HAN.fullmatch(word):
                yield word


def rime_base():
    chars = defaultdict(list)
    entries = []
    for row in (ROOT / 'Data/rime-ice.tsv').read_text(encoding='utf8').splitlines():
        if not row or row.startswith('#'):
            continue
        key, word, freq = row.split('\t')
        if len(word) == 1:
            chars[word].append((int(freq), key))
        entries.append((key, word, int(freq)))
    for choices in chars.values():
        choices.sort(reverse=True)

    def split(word, key):
        if not word:
            return () if not key else None
        for _, sound in chars[word[0]]:
            if key.startswith(sound):
                tail = split(word[1:], key[len(sound):])
                if tail is not None:
                    return (sound,) + tail
        return None

    for key, word, freq in entries:
        sounds = split(word, key)
        if sounds:
            yield word, sounds, freq


def read_tsv(path):
    for i, line in enumerate(path.read_text(encoding='utf-8-sig').splitlines(), 1):
        if line.startswith('#') or not line.strip():
            continue
        fields = line.split('\t')
        if len(fields) not in (2, 3):
            raise ValueError(f'{path}:{i} 需要「词语<Tab>分音节拼音<Tab>权重」')
        word, py = fields[:2]
        sounds = tuple(py.lower().replace('ü', 'v').split())
        weight = int(fields[2]) if len(fields) == 3 else 1000000
        if not HAN.fullmatch(word) or len(word) != len(sounds) or weight < 0 or not all(
                re.fullmatch('[a-z]{1,6}', s) for s in sounds):
            raise ValueError(f'{path}:{i} 无效词条')
        yield word, sounds, weight


def sound_for(word, readings):
    # Prefer known phrases over isolated polyphonic characters.
    i, result = 0, []
    while i < len(word):
        for j in range(min(len(word), i+4), i, -1):
            reading = readings.get(word[i:j])
            if reading:
                result.extend(reading)
                i = j
                break
        else:
            return None
    return tuple(result)


def aliases(parts):
    if len(parts) == 1:
        for i in range(1, len(parts[0])):
            yield parts[0][:i]
    else:
        yield ''.join(p[0] for p in parts)
        yield parts[0][0] + ''.join(parts[1:])
        for i in range(1, len(parts[-1])):
            yield ''.join(parts[:-1]) + parts[-1][:i]


def build(output, local, imports):
    # File layout: magic + count + uint32 offsets. Rows are ordered by key
    # then cost. Store syllable boundaries so xi'an cannot match 先.
    rows = {}
    short = defaultdict(dict)
    known = {}
    def add(word, parts, weight, suggest=False):
        key = ''.join(parts)
        if not re.fullmatch('[a-z]{1,63}', key):
            return
        boundaries, length = 0, 0
        for part in parts[:-1]:
            length += len(part)
            boundaries |= 1 << length
        cost = max(200, 2000 - round(100 * math.log1p(weight)) - 135 * (len(parts)-1))
        k = (key, word)
        if k not in rows or rows[k][0] > cost:
            rows[k] = (cost, boundaries)
        if suggest and weight >= 500:
            for alias in set(aliases(parts)) - {key}:
                choices = short[alias]
                choices[word] = min(choices.get(word, 65535), cost)

    base = sorted(rime_base(), key=lambda r: r[2])
    for word, parts, freq in base + list(read_tsv(ROOT / 'Data/phrases.tsv')):
        known[word] = parts
        add(word, parts, freq, True)
    # Domain entries are full-spelling only. Keep them out of the short
    # candidate lists and use their verified readings before guessing locally.
    for word, parts, freq in read_tsv(ROOT / 'Data/domains.tsv'):
        known.setdefault(word, parts)
        add(word, parts, freq)
    print('基础字词', len(rows), flush=True)
    if local:
        for name in ('sys.dic', 'supplement.dic'):
            before = len(rows)
            try:
                for word in apple_words(APPLE / name):
                    if word not in known:
                        parts = sound_for(word, known)
                        if parts:
                            add(word, parts, 900 if name == 'sys.dic' else 250)
            except OSError as ex:
                print('跳过', ex, file=sys.stderr)
            print(name, '新增', len(rows) - before, flush=True)
        locations = [Path('/Library/Input Methods/SogouInput.app/Contents/Resources/SogouImeKernelResources.bundle/SogouInput/scd'),
                     Path.home() / 'Library/Application Support/Sogou/InputMethod/SogouPY/scd']
        for folder in locations:
            for path in sorted(folder.glob('*.scel')):
                try:
                    records = list(read_scel(path))
                except (OSError, ValueError, KeyError, struct.error) as ex:
                    print('跳过', path.name, ex, file=sys.stderr)
                    continue
                before = len(rows)
                for entry in records:
                    add(*entry)
                print(path.name, '读入', len(records), '新增', len(rows)-before)
    for path in imports:
        for entry in (read_scel(path) if path.suffix.lower() == '.scel' else read_tsv(path)):
            add(*entry, suggest=True)
    print('全拼', len(rows))
    for alias, words in short.items():
        for word, cost in sorted(words.items(), key=lambda x: x[1])[:16]:
            rows[('~'+alias, word)] = (cost, 0)
    ordered = sorted((key, cost, word, mask) for (key, word), (cost, mask) in rows.items())
    with output.open('wb') as f:
        f.write(struct.pack('<4sI', b'QPY1', len(ordered)))
        offsets = bytearray(len(ordered)*4)
        f.seek(8 + len(offsets))
        for i, (key, cost, word, mask) in enumerate(ordered):
            struct.pack_into('<I', offsets, i*4, f.tell())
            raw = word.encode()
            f.write(struct.pack('<BBHQ', len(key), len(raw), cost, mask))
            f.write(key.encode() + raw)
        f.seek(8)
        f.write(offsets)
    print('含简拼与补全', len(rows), '索引 %.2f MiB' % (output.stat().st_size/1048576))


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--local', action='store_true', help='读取本机的 macOS 简体词库与搜狗细胞词库')
    parser.add_argument('output', type=Path)
    parser.add_argument('imports', type=Path, nargs='*')
    args = parser.parse_intermixed_args()
    build(args.output, args.local, args.imports)
