# Copyright (C) 2026 Toit contributors.
"""Extract per-connection samples from QEMU logs or summarize an existing CSV."""

import csv
import statistics
import sys
from pathlib import Path

FIELDS = "name boot round idle start tcp handshake_min established open closed round_min largest_after setup_cost".split()
STARTS = {"local": 0, "remote": 1, "dynamic": 3}


def read_log(directory, name, layout, boot):
    text = (directory / f"{name}-{boot}.log").read_text()
    assert "LAB-DONE" in text, name
    assert text.count("PROVIDER-READY") == STARTS[layout]
    phases = [line.split()[1:] for line in text.splitlines() if line.startswith("MEM ")]
    assert len(phases) == 16 and phases[0][0] == "idle"
    for r in range(3):
        start, tcp, established, live, end = phases[1 + r * 5 : 6 + r * 5]
        assert [v[0] for v in (start, tcp, established, live, end)] == [
            f"start{r}",
            "tcp",
            "established",
            "open",
            "closed",
        ]
        # Each MEM line has phase, free bytes, largest block, low watermark, reserved heap.
        values = [
            int(x)
            for x in (
                phases[0][1],
                start[1],
                tcp[1],
                established[3],
                established[1],
                live[1],
                end[1],
                end[3],
                end[2],
            )
        ]
        yield [name, boot, r, *values, values[1] - values[3]]


def summarize(path):
    if path.is_dir():
        rows = [
            row
            for engine in ("native", "toit")
            for layout in STARTS
            for boot in range(3)
            for row in read_log(path, engine + "-" + layout, layout, boot)
        ]
        path = path / "samples.csv"
        with path.open("w", newline="") as f:
            writer = csv.writer(f, lineterminator="\n")
            writer.writerow(FIELDS)
            writer.writerows(rows)
    with path.open() as f:
        samples = list(csv.DictReader(f))
    assert len(samples) == 54
    print("Free KiB             idle  median low  worst low  open  closed")
    for engine in ("native", "toit"):
        for layout in STARTS:
            name = engine + "-" + layout
            group = [s for s in samples if s["name"] == name]
            assert {(int(s["boot"]), int(s["round"])) for s in group} == {
                (b, r) for b in range(3) for r in range(3)
            }

            def kib(field, fn=statistics.median):
                return fn(int(s[field]) for s in group) / 1024

            print(
                f"{name:16} {kib('idle'):8.1f} {kib('handshake_min'):10.1f} {kib('handshake_min', min):10.1f} {kib('open'):6.1f} {kib('closed'):7.1f}"
            )


if __name__ == "__main__":
    summarize(Path(sys.argv[1] if len(sys.argv) > 1 else "out"))
