# Copyright (C) 2026 Toit contributors.
# Use of this source code is governed by a Zero-Clause BSD license that can
# be found in the examples/LICENSE file.

import unittest

from analyze import (
    ARENA,
    EXTERNAL,
    FINALIZER,
    FREE,
    FREE_PAGES,
    HEADER,
    HELD,
    HELD_PAGE,
    PAGE,
    PREFIX,
    Span,
    measure,
    snapshots,
)


BLOCK = 1024
SLOT = BLOCK + HEADER
TAIL = 976


def arena(base, *chunks):
    spans = [Span(base, base + PAGE, ARENA)]
    start = base + PREFIX
    for kind, size in chunks:
        spans.append(Span(start, start + size, kind))
        start += size
    return spans


class MeasureTest(unittest.TestCase):
    def test_validate_snapshot_before_replay(self):
        digest = ((2166136261 ^ 0x1005) * 16777619) & 0xffffffff
        trace = ["EVAC 0 0 00001005", f"EVAC_END 0 0 1 {digest:08x} 0"]
        self.assertEqual(list(snapshots(trace)), [(0, [Span(0, PAGE, FREE_PAGES)])])
        for bad in (trace[:1], trace[1:], ["EVAC 0 0 00002005", trace[1]],
                    [trace[0], trace[1][:-1] + "1"]):
            with self.assertRaises(ValueError):
                list(snapshots(bad))

    def test_repack_can_combine_holes_separated_by_a_live_buffer(self):
        spans = arena(0, (HELD, SLOT), (FREE, 2 * SLOT + TAIL))
        spans.extend(arena(PAGE, (FREE, 512), (HELD, SLOT), (FREE, 520), (EXTERNAL, 2008)))
        result = measure(spans, BLOCK)
        self.assertEqual(result["gain"], 0)
        self.assertEqual(result["repack"], 1)

    def test_full_arena_tail_cannot_fit_a_buffer(self):
        spans = arena(0, (HELD, SLOT), (HELD, SLOT), (HELD, SLOT), (FREE, TAIL))

        result = measure(spans, BLOCK)

        self.assertEqual(result["held_kib"], 3)
        self.assertEqual(result["holes"], 0)
        self.assertEqual(result["gain"], 0)
        self.assertEqual(result["run_after"], 0)

    def test_source_arena_cannot_use_its_own_holes(self):
        spans = arena(0, (HELD, SLOT), (FREE, 2 * SLOT + TAIL))

        result = measure(spans, BLOCK)

        self.assertEqual(result["holes"], 2)
        self.assertEqual(result["candidates"], 1)
        self.assertEqual(result["gain"], 0)
        self.assertEqual(result["run_after"], 0)

    def test_churn_can_extend_a_run_when_destinations_fit(self):
        after_churn = (FREE, SLOT), (HELD, SLOT), (FREE, SLOT + TAIL)
        for slots in (1, 2):
            with self.subTest(slots=slots):
                spans = arena(0, *after_churn)
                spans.append(Span(PAGE, 2 * PAGE, FREE_PAGES))
                spans.extend(arena(2 * PAGE, *after_churn))
                spans.extend(arena(
                    4 * PAGE, (EXTERNAL, (3 - slots) * SLOT),
                    (FREE, slots * SLOT + TAIL),
                ))

                result = measure(spans, BLOCK)

                self.assertEqual(result["gain"], slots)
                self.assertEqual(result["run_before"], PAGE)
                self.assertEqual(result["run_after"], (slots + 1) * PAGE)

    def test_finalizer_blocks_release_even_with_destination_holes(self):
        for kind, finalizer_only in ((FINALIZER, 1), (EXTERNAL, 0)):
            with self.subTest(kind=kind):
                spans = arena(0, (HELD, SLOT), (kind, SLOT), (FREE, SLOT + TAIL))
                spans.extend(arena(PAGE, (EXTERNAL, SLOT), (FREE, 2 * SLOT + TAIL)))

                result = measure(spans, BLOCK)

                self.assertEqual(result["finalizer_only"], finalizer_only)
                self.assertEqual(result["gain"], 0)
                self.assertEqual(result["run_before"], 0)
                self.assertEqual(result["run_after"], 0)

    def test_whole_page_move_joins_runs_without_gaining_pages(self):
        spans = [
            Span(0, PAGE, FREE_PAGES),
            Span(PAGE, 2 * PAGE, HELD_PAGE),
            Span(2 * PAGE, 3 * PAGE, FREE_PAGES),
        ]

        result = measure(spans, PAGE)

        self.assertEqual(result["gain"], 0)
        self.assertEqual(result["run_before"], PAGE)
        self.assertEqual(result["run_after"], 2 * PAGE)


if __name__ == "__main__":
    unittest.main()
