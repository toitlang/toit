// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

VALID ::= [
  ["2019-12-18T06:22:48Z", 1576650168, 0],
  ["2019-12-18T06:22Z", 1576650120, 0],
  ["2019-12-18T06:22:48.5Z", 1576650168, 500_000_000],
  ["2019-12-18T06:22:48.000000001Z", 1576650168, 1],
  ["2019-12-18T06:22:48+01:30", 1576644768, 0],
  ["2019-12-18T06:22:48-01:30", 1576655568, 0],
  ["2024-02-29T23:59:59Z", 1709251199, 0],
  ["2000-02-29T00:00:00Z", 951782400, 0],
  ["2016-12-31T23:59:60Z", 1483228800, 0],
  ["2016-12-31T24:00:00Z", 1483228800, 0],
  ["1970-01-01T00:00:00Z", 0, 0],
]

INVALID ::= [
  "",
  "Z",
  "T",
  "invalid",
  // Missing parts.
  "2019-12-T06:22:48Z",
  "2019--18T06:22:48Z",
  "-12-18T06:22:48Z",
  "2019-12-18T:22:48Z",
  "2019-12-18T06::48Z",
  "2019-12-18T06:22:Z",
  "2019-12-18TZ",
  "2019-12-18T06:22:48+01:",
  "2019-12-18T06:22:48+:0130",
  // Numbers that aren't plain digits.
  "2019-0x1-18T06:22:48Z",
  "2019-1_2-18T06:22:48Z",
  "2019-12-18T06:22:4 Z",
  "2019-12-18T06:22:48.1_0Z",
  "2019-12-1éT06:22:48Z",
  // Out of range.
  "2019-00-18T06:22:48Z",
  "2019-13-18T06:22:48Z",
  "2019-12-00T06:22:48Z",
  "2019-12-32T06:22:48Z",
  "2019-04-31T06:22:48Z",
  "2019-02-29T06:22:48Z",
  "1900-02-29T06:22:48Z",
  "2019-12-18T24:22:48Z",
  "2019-12-18T06:60:48Z",
  "2019-12-18T06:22:61Z",
  "2019-12-18T24:00:01Z",
]

main:
  VALID.do: | test/List |
    time := Time.parse test[0]
    expect-equals test[1] time.s-since-epoch
    expect-equals test[2] time.ns-part

  INVALID.do: | str/string |
    expect-throw "INVALID_ARGUMENT": Time.parse str
    // The result of the block is returned, even if it is null.
    expect-null (Time.parse str --if-error=: null)
    now := Time.now
    expect-equals now (Time.parse str --if-error=: now)
