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

"""Check that the results of test shards are combined correctly."""

from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


CHECKER = Path(__file__).with_name("check-test-results.py").resolve()


class CheckTestResultsTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="check-test-results-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name) / "flaky-result"

    def store(self, attempt, shard, result):
        directory = self.root / f"flaky-result-46320511408-{attempt}-{shard}"
        directory.mkdir(parents=True)
        (directory / f"{shard}.txt").write_text(f"{result}\n")

    def check(self, *args):
        return subprocess.run([sys.executable, CHECKER, self.root, *args],
                              stdout=subprocess.PIPE).returncode

    def test_success(self):
        self.store(1, "ubuntu-22.04-1", "success")
        self.store(1, "macos-latest-1", "success")
        self.assertEqual(0, self.check("--require"))

    def test_failure(self):
        self.store(1, "ubuntu-22.04-1", "success")
        self.store(1, "macos-latest-1", "fail")
        self.assertEqual(1, self.check("--require"))

    def test_failure_in_earlier_attempt(self):
        # The macOS shard was repeated, the Linux shard wasn't.
        self.store(1, "ubuntu-22.04-1", "fail")
        self.store(2, "macos-latest-1", "success")
        self.assertEqual(1, self.check("--require"))

    def test_repeated_shard(self):
        self.store(9, "ubuntu-22.04-1", "fail")
        self.store(10, "ubuntu-22.04-1", "success")
        self.assertEqual(0, self.check("--require"))

    def test_broken_result(self):
        self.store(1, "ubuntu-22.04-1", "")
        self.assertEqual(1, self.check("--require"))

    def test_no_results(self):
        # Without tests there aren't any artifacts, and no directory.
        self.assertEqual(0, self.check())
        self.assertEqual(1, self.check("--require"))


if __name__ == "__main__":
    unittest.main()
