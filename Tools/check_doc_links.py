"""Check inline Markdown file links against the Git index, including staged edits."""
from pathlib import Path, PurePosixPath
from posixpath import normpath
import re
import subprocess
from urllib.parse import unquote, urlsplit


def git(*args):
    return subprocess.check_output(
        ['git', *args], cwd=Path(__file__).resolve().parents[1]
    ).decode('utf-8')


def main():
    files = set(git('ls-files', '-z').split('\0')) - {''}
    targets = files | {str(parent) for path in files for parent in PurePosixPath(path).parents}
    missing = set()
    checked = 0
    for doc in sorted(path for path in files if path.endswith('.md')):
        for line, text in enumerate(git('show', ':' + doc).splitlines(), 1):
            for link in re.findall(r'\]\(([^)\s]+)\)', text):
                url = urlsplit(link)
                if url.scheme or url.netloc or not url.path:
                    continue
                target = normpath(PurePosixPath(doc).parent / unquote(url.path))
                checked += 1
                if target not in targets:
                    print(f'{doc}:{line} 缺少 {target}')
                    missing.add(target)
    print(f'暂存区检查了 {checked} 个相对文件链接，缺少 {len(missing)} 个目标')
    return bool(missing)


if __name__ == '__main__':
    raise SystemExit(main())
