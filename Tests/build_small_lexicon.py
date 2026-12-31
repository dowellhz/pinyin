"""Build a public regression fixture without the second-tier vocabulary."""
from pathlib import Path
import struct
import sys

from Tools import lexicon


def row_count(path):
    with path.open('rb') as stream:
        magic, count = struct.unpack('<4sI', stream.read(8))
    if magic != b'QPY1' or not count:
        raise SystemExit(f'无效词库 {path}')
    return count


if __name__ == '__main__':
    public = Path(sys.argv[1])
    small = Path('build/small.bin')
    total = row_count(public)
    if small.exists() and small.samefile(public):
        raise SystemExit('精简测试词库不能覆盖公开词库')
    lexicon.build(small, local=False, imports=(), include_second_tier=False)
    reduced = row_count(small)
    if reduced >= total or small.stat().st_size >= public.stat().st_size:
        raise SystemExit('精简词库的索引行数和文件大小必须都小于公开词库')
    print(f'公开词库 {total} 行，精简测试词库 {reduced} 行')
