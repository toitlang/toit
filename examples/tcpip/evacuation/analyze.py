#!/usr/bin/env python3
# Copyright (C) 2026 Toit contributors.
# Use of this source code is governed by a Zero-Clause BSD license that can
# be found in the examples/LICENSE file.

"""Replay classic ESP32 cmpctmalloc snapshots without moving live data."""

import argparse
from dataclasses import dataclass
from pathlib import Path


ARENA, FREE, HELD, FINALIZER, EXTERNAL, FREE_PAGES, HELD_PAGE = range(7)
PAGE = 4096
HEADER = 8
PREFIX = 16


@dataclass(frozen=True, order=True)
class Span:
    start: int
    end: int
    kind: int

    @property
    def size(self):
        return self.end - self.start


def snapshots(lines, only=None):
    records = []
    stage = 0 if only is None else only
    seen = False
    for line in lines:
        if only is not None and not line.startswith((f"EVAC {only} ", f"EVAC_END {only} ")):
            continue
        if line.startswith("EVAC "):
            _, index, offset, data = line.split()
            if int(index) != stage or int(offset) != len(records) or len(data) % 8:
                raise ValueError(f"Missing or corrupt record at stage {stage}")
            records.extend(int(data[i:i + 8], 16) for i in range(0, len(data), 8))
        elif line.startswith("EVAC_END "):
            _, index, count, size, checksum, overflow = line.split()
            digest = 2166136261
            spans = []
            for value in records:
                digest = ((digest ^ value) * 16777619) & 0xffffffff
                start = (value >> 16) * 8
                spans.append(Span(start, start + (value & 0xfff8), value & 7))
            if (int(index) != stage or int(size) != len(records) or int(overflow)
                    or int(checksum, 16) != digest):
                raise ValueError(f"Corrupt or overflowing snapshot at stage {stage}")
            if sum(s.kind in (HELD, HELD_PAGE) for s in spans) != int(count):
                raise ValueError(f"Missing test arrays at stage {stage}")
            yield stage, sorted(spans)
            seen = True
            records.clear()
            stage += 1
    if records or not seen:
        raise ValueError("Incomplete trace")


def longest_run(costs, budget):
    """Longest contiguous set of pages whose combined cost fits the budget."""
    best = 0
    for start in costs:
        left = budget
        page = start
        while page in costs and costs[page] <= left:
            left -= costs[page]
            page += PAGE
        best = max(best, page - start)
    return best


def measure(spans, block):
    """Count attainable page releases using only existing destination holes."""
    whole = block == PAGE
    unit = block + HEADER
    pages = {}
    holes = 0
    free = 0
    largest = 0
    held = 0
    for s in spans:
        if s.kind == FREE_PAGES:
            if s.start % PAGE or s.size % PAGE:
                raise ValueError("Unaligned page run")
            for base in range(s.start, s.end, PAGE):
                pages[base] = 0
            free += s.size
            if whole:
                holes += s.size // PAGE
        elif s.kind == FREE:
            free += s.size
            largest = max(largest, s.size - HEADER)
            if not whole:
                holes += s.size // unit
        elif s.kind in (HELD, HELD_PAGE):
            if whole != (s.kind == HELD_PAGE) or s.size < block or s.size > block + 48:
                raise ValueError("Unexpected allocation size or page type")
            held += 1

    before = longest_run(pages, 0)
    # Each source page consumes one destination slot per live buffer and
    # removes its own empty slots from the destination pool.
    costs = {}
    blocked = 0
    if whole:
        costs = {s.start: 1 for s in spans if s.kind == HELD_PAGE}
    else:
        for arena in spans:
            if arena.kind != ARENA or arena.start % PAGE or arena.size != PAGE:
                continue
            inside = [s for s in spans if s.kind != ARENA
                      and arena.start + PREFIX <= s.start < arena.end - HEADER]
            live = sum(s.kind == HELD for s in inside)
            if not live:
                continue
            available = sum(s.size for s in inside if s.kind in (FREE, HELD))
            if available == PAGE - PREFIX - HEADER:
                costs[arena.start] = live + sum(s.size // unit for s in inside if s.kind == FREE)
            elif available + sum(s.size for s in inside if s.kind == FINALIZER) == PAGE - PREFIX - HEADER:
                blocked += 1

    if whole:
        # Relocating one whole page consumes another. It can still join runs.
        gain = 0
        repack = 0
        # A desired run must fit within the original number of free pages.
        after = min(longest_run(pages | costs, holes), holes * PAGE)
    else:
        remaining = holes
        gain = 0
        for cost in sorted(costs.values()):
            if cost > remaining:
                break
            gain += 1
            remaining -= cost
        after = longest_run(pages | costs, holes)
        # Allow rearranging the survivors inside partial arenas, too. Each
        # contiguous extent bounded by stationary objects is an independent bin.
        slots = 0
        end = None
        for s in sorted(spans):
            if s.kind not in (HELD, FREE):
                continue
            if s.start != end:
                remainder = 0
            slots += (remainder + s.size) // unit
            remainder = (remainder + s.size) % unit
            end = s.end
        slots_per_page = (PAGE - PREFIX - HEADER) // unit
        repack = min(len(costs), (slots - held) // slots_per_page)
    return dict(held_kib=held * block // 1024, free=free, largest=max(before, largest),
                pages=len(pages), holes=holes, candidates=len(costs), finalizer_only=blocked,
                gain=gain, repack=repack, run_before=before, run_after=after)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("block", type=int, choices=(512, 1024, 4096))
    parser.add_argument("log", type=Path)
    parser.add_argument("--stage", type=int, help="Validate and replay a single snapshot")
    args = parser.parse_args()
    with args.log.open(errors="replace") as log:
        try:
            for stage, spans in snapshots(log, args.stage):
                result = measure(spans, args.block)
                print(f"stage={stage}", *(f"{k}={v}" for k, v in result.items()))
        except ValueError as error:
            parser.error(str(error))


if __name__ == "__main__":
    main()
