# Copyright (C) 2026 Toit contributors.
import struct
import subprocess
import sys
from pathlib import Path

out = Path("out")


def header(path):
    data = path.read_bytes()
    for pos in range(0, len(data) - 20, 4):
        if data[pos : pos + 4] != b"\x01\xc3\xdf\x98":
            continue
        magic, used, padding, count, checksum = struct.unpack_from("<5I", data, pos)
        if magic ^ used ^ padding ^ count ^ checksum != 0xB3147EE9:
            continue
        starts = [
            struct.unpack_from("<I", data, pos + 20 + i * 8)[0] for i in range(count)
        ]
        starts.append(starts[0] + used - 20 - 8 * count)
        sizes = [b - a for a, b in zip(starts, starts[1:])]
        assert used == 20 + 8 * count + sum(sizes), (pos, used, padding, count, sizes)
        return len(data), used, padding, sizes
    raise ValueError(path)


for style in sys.argv[1:]:
    first = out / (style + ".app")
    print(style, header(first), flush=True)
    if not style.endswith("-local"):
        print("provider only", flush=True)
        subprocess.run(
            [
                "../build/host/sdk/bin/toit",
                "tool",
                "firmware",
                "-e",
                out / (style + "-provider.envelope"),
                "extract",
                "--format",
                "binary",
                "-o",
                out / (style + "-provider.app"),
            ],
            check=True,
        )
        print(header(out / (style + "-provider.app")), flush=True)
    current = out / (style + ".envelope")
    for count in (2, 3, 4):
        new = out / (style + str(count) + ".envelope")
        subprocess.run(
            [
                "../build/host/sdk/bin/toit",
                "tool",
                "firmware",
                "-e",
                current,
                "container",
                "install",
                "--trigger=none",
                "-o",
                new,
                "app" + str(count),
                out / (style + ".snapshot"),
            ],
            check=True,
        )
        current = new
        if count == 3:
            continue
        path = new.with_suffix(".app")
        subprocess.run(
            [
                "../build/host/sdk/bin/toit",
                "tool",
                "firmware",
                "-e",
                current,
                "extract",
                "--format",
                "binary",
                "-o",
                path,
            ],
            check=True,
        )
        print(style, count, header(path), flush=True)
