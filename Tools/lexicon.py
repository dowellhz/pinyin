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
TONE_NOTE_RE = re.compile(r'[a-zāáǎàēéěèīíǐìōóǒòūúǔùǖǘǚǜ]+')
TONE_VOWELS = set('āáǎàēéěèīíǐìōóǒòūúǔùǖǘǚǜ')


def read_misreadings_tsv(path):
    for i, line in enumerate(path.read_text(encoding='utf-8-sig').splitlines(), 1):
        if line.startswith('#') or not line.strip():
            continue
        fields = line.split('\t')
        if len(fields) != 4:
            raise ValueError(f'{path}:{i} 需要「词语<Tab>分音节拼音<Tab>权重<Tab>正音提示」')
        word, py, raw_weight, note = fields
        sounds = tuple(py.lower().replace('ü', 'v').split())
        weight = int(raw_weight)
        stripped = TONE_NOTE_RE.sub('', note)
        if (not HAN.fullmatch(word) or len(word) != len(sounds) or weight <= 0 or
                not all(re.fullmatch('[a-z]{1,6}', s) for s in sounds) or
                stripped != word or not (set(note) & TONE_VOWELS)):
            raise ValueError(f'{path}:{i} 无效异读或正音标注')
        yield word, sounds, weight, note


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


def base_entries():
    return read_tsv(ROOT / 'Data/base.tsv')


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
        if len(parts) >= 3:
            # Both ends can be fully spelled, e.g. shujk and sjku.
            yield parts[0] + ''.join(p[0] for p in parts[1:])
            yield ''.join(p[0] for p in parts[:-1]) + parts[-1]
        for i in range(1, len(parts[-1])):
            yield ''.join(parts[:-1]) + parts[-1][:i]


def spellings(parts):
    """Keep the same syllable boundaries for lüe/nüe with either keyboard spelling."""
    key = ''.join(parts)
    if 'lve' in parts or 'nve' in parts:
        return key, ''.join(s.replace('v', 'u') if s in ('lve', 'nve') else s for s in parts)
    return (key,)


def continuations(entries):
    """Index a known word when a short collocation is typed in two parts."""
    words = {(word, parts) for word, parts, _ in entries}
    for word, parts in sorted(words):
        for cut in range(1, min(len(parts), 4)):
            suffix = parts[cut:]
            follows_dou = word[:cut] == '都' and parts[0] == 'dou' and len(suffix) == 1
            if not follows_dou and (word[cut:], suffix) not in words:
                continue
            for key in spellings(suffix):
                yield '^' + key, word, cut


def build(output, local, imports, *, include_second_tier=True):
    # File layout: magic + count + uint32 offsets. Rows are ordered by key
    # then cost. Store syllable boundaries so xi'an cannot match 先.
    rows = {}
    short = defaultdict(dict)
    known = {}
    def add(word, parts, weight, suggest=False):
        variants = spellings(parts)
        key = variants[0]
        if not re.fullmatch('[a-z]{1,63}', key):
            return
        boundaries, length = 0, 0
        for part in parts[:-1]:
            length += len(part)
            boundaries |= 1 << length
        cost = max(200, 2000 - round(100 * math.log1p(weight)) - 135 * (len(parts)-1))
        for spelling in variants:
            k = (spelling, word)
            if k not in rows or rows[k][0] > cost:
                rows[k] = (cost, boundaries)
        if suggest and weight >= 500:
            for alias in set(aliases(parts)) - {key}:
                choices = short[alias]
                choices[word] = min(choices.get(word, 65535), cost)

    base = sorted(base_entries(), key=lambda r: r[2])
    for word, parts, freq in base + list(read_tsv(ROOT / 'Data/phrases.tsv')):
        known[word] = parts
        add(word, parts, freq, True)
    for word, parts, weight in read_tsv(ROOT / 'Data/spoken.tsv'):
        add(word, parts, weight)
    # Productive verb + 一下 collocations also work in longer requests.
    # Index the aliases up front so no extra search runs on the typing path.
    for verb in ('检查 确认 修改 测试 保存 查看 试用 关注 更新 安装 部署 解释 优化 '
                 '整理 翻译 处理 修复 审查 分析 研究 验证 同步 调整 看 改 查 发 试').split():
        parts = known.get(verb)
        if parts:
            add(verb + '一下', parts + ('yi', 'xia'), 155000, True)
    for word, parts, weight in read_tsv(ROOT / 'Data/places.tsv'):
        known[word] = parts
        add(word, parts, weight, True)

    # Store only the three short forms of productive combinations. In
    # particular, don't change segmentation or weights of full sentences.
    def combine(left, right):
        for a in left.split():
            for b in right.split():
                parts = sound_for(a, known) + sound_for(b, known)
                initials = ''.join(s[0] for s in parts)
                for alias in (initials, parts[0] + initials[1:], initials[:-1] + parts[-1]):
                    choices = short[alias]
                    choices[a+b] = min(choices.get(a+b, 65535), 780)

    combine('我 你 他 她 我们 你们 大家', '到家了 出发了 知道了 在哪里 在干嘛 在干什么 先走了 马上就到 还在路上')
    combine('你 你们 大家', '吃饭了吗 下班了吗 到了吗 有空吗 有时间吗')
    combine('今天 明天 后天 周末 上午 下午 晚上 下周 明天上午 明天下午',
            '去哪里 几点见 几点出发 一起吃饭 有时间吗 有安排吗 可以吗 再聊 再约')
    combine('现在 晚点 这样 明天 今天 下次', '可以吗 方便吗 怎么办 有空吗')
    combine('可以 能不能', '帮我吗 帮忙吗')
    combine('可以 能不能 麻烦 请 帮忙', '查一下 看一下 试一下 确认一下 检查一下 发一下')
    combine('重新 再次 确认 取消', '发送 提交 安装 下载 登录 支付 预约')
    combine('确认 已经 尚未 是否', '收到 完成 提交 发货 付款')
    combine('什么时候 几点', '出发 到达 上班 下班 开始 结束 回来 回家')
    combine('这个 那个', '多少钱 怎么用 怎么办')
    combine('一共 总共', '多少钱 多少人 多少次')
    combine('我想 我们想 大家想', '请个假 出去玩 喝咖啡 休息一下 去旅行')
    for day in '一二三四五六日':
        combine('上周 这周 下周', day+'上午 '+day+'下午')
    combine('软件 系统 应用 版本', '更新 升级 设置 信息 管理 测试')
    combine('查看 自动 关闭 手动 立即', '更新 同步 下载 备份')
    combine('检查', '更新 版本 网络 连接')
    combine('这是 那是 到底 究竟', '怎么回事 什么意思 什么情况 为什么')
    combine('不好意思 没关系 没问题', '打扰了 麻烦了 谢谢你 辛苦了')
    combine('我 你 我们 大家', '不知道 不清楚 没问题 不好意思 来不及')

    # Domain entries are full-spelling only. Keep them out of the short
    # candidate lists and use their verified readings before guessing locally.
    for word, parts, freq in read_tsv(ROOT / 'Data/domains.tsv'):
        known.setdefault(word, parts)
        add(word, parts, freq)
    if include_second_tier:
        # Keep the second tier out of the abbreviation and one-edit indexes.
        # A small prior lets the local model recover homophones without giving
        # these words the same standing as a high-frequency spelling.
        for word, parts, freq in read_tsv(ROOT / 'Data/common.tsv'):
            add(word, parts, min(600, freq // 50))
    # Keep two-letter shortcuts from being flooded by new homophones.
    online = list(read_tsv(ROOT / 'Data/online.tsv'))
    colloquial = list(read_tsv(ROOT / 'Data/colloquial.tsv'))
    for word, parts, freq in online:
        add(word, parts, freq, len(parts) >= 3)
    for word, parts, freq in colloquial:
        add(word, parts, freq, word.startswith('都') and parts[0] == 'dou')
    # Common colloquial heteronyms & orthographic misreadings (MIT, Data/misreadings.tsv),
    # plus automatic full-pinyin compound derivation and inline tone-marked correction notes ('!' namespace).
    misreadings_path = ROOT / 'Data/misreadings.tsv'
    misreadings = list(read_misreadings_tsv(misreadings_path)) if misreadings_path.is_file() else []
    misread_notes = {}
    high_recall_misread_abbr = {'模板', '模版', '模样', '模具', '角色', '曝光', '给予', '供给'}
    for word, parts, freq, note in misreadings:
        suggest_abbr = word in high_recall_misread_abbr
        add(word, parts, freq, suggest_abbr)
        for sp in spellings(parts):
            misread_notes[(sp, word)] = note
        if suggest_abbr and len(parts) == 2:
            # Annotate prefix completions where the first syllable is spelled as the misread sound (e.g. mob/moba -> 模mú板),
            # but never pure initials (mb -> 模板, since 'm' matches standard mú).
            for cut in range(1, len(parts[1])):
                misread_notes[(parts[0] + parts[1][:cut], word)] = note
    compound_roots = (
        ('模板', ('mu', 'ban'), ('mo', 'ban'), '模mú板'),
        ('模版', ('mu', 'ban'), ('mo', 'ban'), '模mú版'),
        ('模具', ('mu', 'ju'), ('mo', 'ju'), '模mú具'),
        ('模样', ('mu', 'yang'), ('mo', 'yang'), '模mú样'),
        ('角色', ('jue', 'se'), ('jiao', 'se'), '角jué色'),
        ('主角', ('zhu', 'jue'), ('zhu', 'jiao'), '主角jué'),
        ('配角', ('pei', 'jue'), ('pei', 'jiao'), '配角jué'),
        ('曝光', ('bao', 'guang'), ('pu', 'guang'), '曝bào光'),
        ('给予', ('ji', 'yu'), ('gei', 'yu'), '给jǐ予'),
        ('供给', ('gong', 'ji'), ('gong', 'gei'), '供给jǐ'),
        ('补给', ('bu', 'ji'), ('bu', 'gei'), '补给jǐ'),
        ('说服', ('shuo', 'fu'), ('shui', 'fu'), '说shuō服'),
        ('发酵', ('fa', 'jiao'), ('fa', 'xiao'), '发酵jiào'),
        ('酵母', ('jiao', 'mu'), ('xiao', 'mu'), '酵jiào母'),
        ('阈值', ('yu', 'zhi'), ('fa', 'zhi'), '阈yù值'),
        ('标识', ('biao', 'shi'), ('biao', 'zhi'), None),
        ('标识', ('biao', 'zhi'), ('biao', 'shi'), '标识zhì'),
        ('地壳', ('di', 'qiao'), ('di', 'ke'), '地壳qiào'),
        ('卡壳', ('qia', 'ke'), ('ka', 'ke'), '卡qiǎ壳'),
        ('关卡', ('guan', 'qia'), ('guan', 'ka'), '关卡qiǎ'),
        ('剥削', ('bo', 'xue'), ('bao', 'xue'), '剥bō削'),
        ('证券', ('zheng', 'quan'), ('zheng', 'juan'), '证券quàn'),
        ('债券', ('zhai', 'quan'), ('zhai', 'juan'), '债券quàn'),
        ('塑料', ('su', 'liao'), ('suo', 'liao'), '塑sù料'),
        ('纤维', ('xian', 'wei'), ('qian', 'wei'), '纤xiān维'),
        ('粗糙', ('cu', 'cao'), ('cu', 'zao'), '粗糙cāo'),
        ('剖析', ('pou', 'xi'), ('pao', 'xi'), '剖pōu析'),
        ('噱头', ('xue', 'tou'), ('jue', 'tou'), '噱xué头'),
        ('埋怨', ('man', 'yuan'), ('mai', 'yuan'), '埋mán怨'),
    )
    compound_sources = (
        base + list(read_tsv(ROOT / 'Data/phrases.tsv')) +
        list(read_tsv(ROOT / 'Data/domains.tsv')) + online + colloquial
    )
    standard_keys = {(''.join(sp_parts), w) for w, sp_parts, _ in compound_sources}
    for word, parts, freq in compound_sources:
        if not 3 <= len(word) <= 8:
            continue
        for r_word, std_p, alt_p, r_note in compound_roots:
            r_len = len(r_word)
            idx = word.find(r_word)
            if idx >= 0 and parts[idx:idx + r_len] == std_p:
                alt_full = parts[:idx] + alt_p + parts[idx + r_len:]
                add(word, alt_full, max(800, min(freq, 85000)))
                if r_note:
                    comp_note = word[:idx] + r_note + word[idx + r_len:]
                    for sp in spellings(alt_full):
                        if (sp, word) not in standard_keys:
                            misread_notes[(sp, word)] = comp_note
    # Include the polyphonic 都 in the seven readings explored per syllable,
    # behind 度、读、毒、独. The model can then use both sides of the word.
    add('都', ('du',), 140000)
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
    # The prefix length lives in the cost field of these context-only rows.
    for key, word, cut in continuations(online + colloquial):
        rows[(key, word)] = (cut, 0)
    # Context-only place index, independent of the normal spelling prior.
    place_words = set()
    for source in ('cities', 'places'):
        for word, parts, _ in read_tsv(ROOT / ('Data/' + source + '.tsv')):
            place_words.add(word)
            rows[('}' + ''.join(parts), word)] = (0, 0)
    place_words.update({'六安', '蚌埠', '厦门', '秘鲁', '番禺', '单县', '铅山', '亳州', '涪陵', '东莞', '会稽', '大栅栏', '蔚县', '珲春'})
    for word, parts, _, _ in misreadings:
        if word in place_words:
            rows[('}' + ''.join(parts), word)] = (0, 0)
    for (sp, word), note in misread_notes.items():
        if len(sp) <= 62:
            rows[('!' + sp, word + '\t' + note)] = (0, 0)
    # Two other private key namespaces, unreachable from parse(). Store only the
    # components, never the Cartesian product. Third column is preference order.
    for marker, source in (('{', 'surnames'), ('|', 'given')):
        for word, parts, order in read_tsv(ROOT / ('Data/' + source + '.tsv')):
            rows[(marker + ''.join(parts), word)] = (order, 0)
    # Dedicated pure-initials phrase namespace ('@'), queried strictly when input has no vowels (!hasVowel),
    # so multi-word pure-initial recall never collides with full-pinyin decoding or 1-edit keyboard repairs.
    initials_path = ROOT / 'Data/initials.tsv'
    if initials_path.is_file():
        pure_init = defaultdict(dict)
        for word, parts, weight in read_tsv(initials_path):
            if 3 <= len(parts) <= 8:
                ikey = ''.join(p[0] for p in parts)
                if not any(ch in 'aeiouv' for ch in ikey):
                    icost = max(200, 2000 - round(100 * math.log1p(weight)) - 110 * (len(parts) - 1))
                    pure_init[ikey][word] = min(pure_init[ikey].get(word, 65535), icost)
        for ikey, words_map in pure_init.items():
            for word, icost in sorted(words_map.items(), key=lambda x: x[1])[:10]:
                rows[('@' + ikey, word)] = (icost, 0)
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
