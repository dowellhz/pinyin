"""Pack the generated PNG representations, including Retina identifiers."""
from pathlib import Path
import struct
import sys

folder = Path(sys.argv[1])
entries = []
for size, tags in [(16, ('icp4', 'ic11')), (32, ('icp5', 'ic12')),
                   (128, ('ic07', 'ic13')), (256, ('ic08', 'ic14')), (512, ('ic09', 'ic10'))]:
    for scale, tag in enumerate(tags, 1):
        suffix = '@2x' if scale == 2 else ''
        raw = (folder / f'icon_{size}x{size}{suffix}.png').read_bytes()
        assert raw.startswith(b'\x89PNG') and struct.unpack_from('>II', raw, 16) == (size*scale, size*scale)
        entries.append(struct.pack('>4sI', tag.encode(), len(raw)+8) + raw)
body = b''.join(entries)
Path(sys.argv[2]).write_bytes(struct.pack('>4sI', b'icns', len(body)+8) + body)
