#!/usr/bin/env python3
# Zero-Clause BSD License

# Copyright (C) 2026 Toit contributors.

# Permission to use, copy, modify, and/or distribute this software for any
# purpose with or without fee is hereby granted.

# THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES WITH
# REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF MERCHANTABILITY AND
# FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR ANY SPECIAL, DIRECT,
# INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES WHATSOEVER RESULTING FROM
# LOSS OF USE, DATA OR PROFITS, WHETHER IN AN ACTION OF CONTRACT, NEGLIGENCE OR
# OTHER TORTIOUS ACTION, ARISING OUT OF OR IN CONNECTION WITH THE USE OR
# PERFORMANCE OF THIS SOFTWARE.

"""Check the results that the test shards of a CI run stored as artifacts.

Each shard stores a file "<container>-<shard>.txt" with "success" or "fail" in
an artifact "<kind>-result-<run ID>-<attempt>-<container>-<shard>".

GitHub's "Re-run failed jobs" doesn't repeat the shards that succeeded, so their
results only exist for an earlier attempt. For each shard the newest attempt
counts.
"""

import argparse
from pathlib import Path
import re
import sys


def newest_results(directory):
    """Returns the newest result file for each shard."""
    newest = {}
    for path in sorted(directory.rglob("*.txt")):
        match = re.search(r"-result-\d+-(\d+)-", path.parent.name)
        attempt = int(match.group(1)) if match else 0
        if path.name not in newest or attempt > newest[path.name][0]:
            newest[path.name] = (attempt, path)
    return {name: path for name, (_, path) in sorted(newest.items())}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path, help="The downloaded artifacts.")
    parser.add_argument("--require", action="store_true",
                        help="Fail if there aren't any results.")
    args = parser.parse_args()

    results = newest_results(args.directory)
    failed = False
    for name, path in results.items():
        result = path.read_text().strip()
        print(f"{path}: {result}")
        if result != "success":
            failed = True
    if args.require and not results:
        print(f"No results in '{args.directory}'.")
        failed = True
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
