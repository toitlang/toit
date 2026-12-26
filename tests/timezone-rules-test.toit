// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

/**
Rules, as they are in the zoneinfo files of Linux, with the changes in 2025.
Each change has the time, the new offset to UTC in seconds, and whether
  daylight saving is active.
*/
RULES ::= {
  "CET-1CEST,M3.5.0,M10.5.0/3": [[1743296400, 7200, true], [1761440400, 3600, false]],
  "EST5EDT,M3.2.0,M11.1.0": [[1741503600, -14400, true], [1762063200, -18000, false]],
  // Names with more than three letters, and the southern hemisphere.
  "AEST-10AEDT,M10.1.0,M4.1.0/3": [[1743868800, 36000, false], [1759593600, 39600, true]],
  // Names that aren't letters, and a change of half an hour.
  "<+1030>-10:30<+11>-11,M10.1.0,M4.1.0": [[1743865200, 37800, false], [1759591800, 39600, true]],
  // Changes at the end of the day, and more than a day later.
  "<-04>4<-03>,M9.1.6/24,M4.1.6/24": [[1743908400, -14400, false], [1757217600, -10800, true]],
  "EET-2EEST,M3.4.4/50,M10.4.4/50": [[1743206400, 10800, true], [1761346800, 7200, false]],
}

FIXED-OFFSETS ::= {
  "<-03>3": -10800,
  "IST-5:30": 19800,
  "<+0545>-5:45": 20700,
  "AEST-10": 36000,
}

main:
  RULES.do: | rules/string changes/List |
    set-timezone rules
    check-change changes[0] --before=changes[1]
    check-change changes[1] --before=changes[0]

  FIXED-OFFSETS.do: | rules/string offset/int |
    set-timezone rules
    check 1736942400 offset --no-is-dst  // In January.
    check 1752580800 offset --no-is-dst  // In July.

check-change change/List --before/List:
  time/int := change[0]
  // The last and first second, and some weeks around the change.
  check (time - 1) before[1] --is-dst=before[2]
  check time change[1] --is-dst=change[2]
  check (time - 20 * 24 * 3600) before[1] --is-dst=before[2]
  check (time + 20 * 24 * 3600) change[1] --is-dst=change[2]

check timestamp/int offset/int --is-dst/bool:
  time := Time.epoch --s=timestamp
  local := time.local
  expected := (Time.epoch --s=timestamp + offset).utc
  expect-equals expected.to-iso8601-string[..19] local.to-iso8601-string
  expect-equals is-dst local.is-dst

  // Also in the other direction.
  back := Time.local local.year local.month local.day local.h local.m local.s --dst=is-dst
  expect-equals timestamp back.s-since-epoch
