#!/usr/bin/env python3
# Copyright (C) 2026 Toit contributors.
# Use of this source code is governed by a Zero-Clause BSD license that can
# be found in the examples/LICENSE file.

"""Generate a SoftAP pressure station for build/txperf and evacuation firmware."""

import argparse
from pathlib import Path
import sys


PRESSURE_STEP = """\
    if blocks < held.size:
      while held.size > blocks: held.remove-last
      system.process-stats --gc
    (blocks - held.size).repeat:
      held.add (ByteArray.external PRESSURE-BLOCK-BYTES)
    sleep --ms=SETTLE-MS
"""

EXTERNAL_PRESSURE_STEP = """\
    if blocks < held.size:
      if blocks == 0:
        held.clear
      else:
        // Keep the even-indexed arrays and release the rest.
        blocks.repeat:
          held[it] = held[it * 2]
        held.resize blocks
      system.process-stats --gc
    (blocks - held.size).repeat:
      held.add (ByteArray.external PRESSURE-BLOCK-BYTES)
    sleep --ms=SETTLE-MS
    capture held stage
"""

PACKED_PRESSURE_STEP = """\
    compact := 0 < blocks < held.size
    if blocks < held.size:
      if compact:
        blocks.repeat:
          held[it] = held[it * 2]
        held.resize blocks
      else:
        held.clear
        pages.clear
      system.process-stats --gc
    while held.size < blocks:
      index := held.size
      if index % SLICES-PER-PAGE == 0: pages.add (ByteArray.external PACKED-PAGE-BYTES)
      slice := page-slice pages index
      slice[0] = index + 1
      held.add slice
    verify-slices held (compact ? 2 : 1)
    sleep --ms=SETTLE-MS
    capture pages capture-stage
    if compact:
      pack-slices held pages
      system.process-stats --gc
      verify-slices held 2
      sleep --ms=SETTLE-MS
      capture-stage++
      capture pages capture-stage
    capture-stage++
"""

PACKED_HELPERS = """
page-slice pages/List index/int -> ByteArray:
  page/ByteArray := pages[index / SLICES-PER-PAGE]
  offset := (index % SLICES-PER-PAGE) * PRESSURE-BLOCK-BYTES
  return page[offset..offset + PRESSURE-BLOCK-BYTES]

verify-slices held/List stride/int -> none:
  held.size.repeat: | index/int |
    if held[index][0] != index * stride + 1: throw "Invalid pressure slice marker"

pack-slices held/List pages/List -> none:
  // Source slice 2 * index moves to index, ahead of any data still to move.
  held.size.repeat: | index/int |
    if index == 0: continue.repeat
    slice := page-slice pages index
    slice.replace 0 held[index]
    held[index] = slice
  pages.resize ((held.size + SLICES-PER-PAGE - 1) / SLICES-PER-PAGE)
"""


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("block_bytes", type=int, choices=(512, 1024, 4096))
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument(
        "--churn", action="store_true", help="Drop alternate blocks at 56 KiB."
    )
    mode.add_argument(
        "--packed", action="store_true", help="Pack 1024-byte views into 4096-byte pages."
    )
    mode.add_argument(
        "--vm", action="store_true", help="Check ordinary arrays on an uninstrumented VM."
    )
    args = parser.parse_args()
    if args.packed and args.block_bytes != 1024:
        parser.error("--packed requires 1024-byte blocks")

    template = Path(__file__).resolve().parents[1] / "softap-pressure-station.toit"
    source = template.read_text(encoding="utf-8")
    stages = [0, 32, 48, 56, 28, 0] if args.churn else [0, 32, 48, 56, 64, 32, 0]
    replacements = {
        "import .softap-bench-common show *":
            "import ...examples.tcpip.softap-bench-common show *",
        "import .wifi-test-config show *":
            "import ...examples.tcpip.wifi-test-config show *",
        "PRESSURE-KIB ::= [0, 24, 40, 48, 0]": f"PRESSURE-KIB ::= {stages}",
        "PRESSURE-BLOCK-BYTES ::= 1024":
            f"PRESSURE-BLOCK-BYTES ::= {args.block_bytes}",
        PRESSURE_STEP: PACKED_PRESSURE_STEP if args.packed else EXTERNAL_PRESSURE_STEP,
    }
    if args.vm:
        replacements[PRESSURE_STEP] = EXTERNAL_PRESSURE_STEP.replace(
            "      held.add (ByteArray.external PRESSURE-BLOCK-BYTES)",
            """      bytes := ByteArray.external PRESSURE-BLOCK-BYTES
      bytes[0] = held.size + 1
      bytes[bytes.size - 1] = 255 - held.size
      held.add bytes""",
        ).replace(
            "    capture held stage",
            """    held.size.repeat: | index/int |
      bytes := held[index]
      original := stage == 5 ? index * 2 : index
      if bytes[0] != original + 1 or bytes[bytes.size - 1] != 255 - original:
        throw "Corrupt pressure buffer"
    stats := system.process-stats
    print "SOFTAP_POOL stage=$stage reserved=$stats[system.STATS-INDEX-RESERVED-MEMORY] largest=$stats[system.STATS-INDEX-SYSTEM-LARGEST-FREE]"
""".rstrip(),
        )
    if args.packed:
        replacements.update({
            "SETTLE-MS ::= 300\n": (
                "SETTLE-MS ::= 300\n"
                "PACKED-PAGE-BYTES ::= 4096\n"
                "SLICES-PER-PAGE ::= PACKED-PAGE-BYTES / PRESSURE-BLOCK-BYTES\n"
            ),
            "  held := []\n": "  held := []\n  pages := []\n  capture-stage := 0\n",
        })
    for original, replacement in replacements.items():
        if source.count(original) != 1:
            parser.error(f"Expected one occurrence of {original.strip()!r} in {template}")
        source = source.replace(original, replacement, 1)

    sys.stdout.write(source)
    if args.vm:
        return
    if args.packed:
        sys.stdout.write(PACKED_HELPERS)
    sys.stdout.write(
        "\ncapture held/List stage/int -> none:\n"
        "  #primitive.core.serial-print-heap-report\n"
    )


if __name__ == "__main__":
    main()
