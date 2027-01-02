// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import system

main:
  test-ambiguous-hour
  test-end-of-daylight-saving
  test-early-years
  test-year-padding

// The changes from daylight saving to normal time in 2024 and 2025.
CHANGES ::= {
  "CET-1CEST,M3.5.0,M10.5.0/3": [1729990800, 1761440400],
  "EST5EDT,M3.2.0,M11.1.0": [1730613600, 1762063200],
}

/** Small changes must not move the time by an hour. */
test-ambiguous-hour:
  CHANGES.do: | timezone/string changes/List |
    set-timezone timezone
    changes.do: | change/int |
      // Go through the times in different orders, since some systems remember
      // the last used offset.
      [1, -1].do: | direction/int |
        for offset := -7200; offset < 7200; offset += 300:
          time := Time.epoch --s=(change + direction * offset + 7) --ns=5
          info := time.local
          expect-equals time.s-since-epoch (info.with --ns=0).time.s-since-epoch
          expect-equals time (info.with --ns=5).time
          expect-equals time (info.plus).time
          expect-equals (time + (Duration --s=1)) (info.plus --s=1).time

/** The other side of the change is still reachable. */
test-end-of-daylight-saving:
  // Windows ignores the dates in the rules and uses the ones of the USA.
  if system.platform == system.PLATFORM-WINDOWS: return

  set-timezone "CET-1CEST,M3.5.0,M10.5.0/3"

  // 2024-10-27 at 02:30, before and after the change.
  first := Time.epoch --s=1729989000
  second := Time.epoch --s=1729992600
  expect first.local.is-dst
  expect-not second.local.is-dst
  expect-equals second (first.local.with --dst=false).time
  expect-equals first (second.local.with --dst=true).time

  // A time of the other half of the year isn't ambiguous.
  winter := (first.local.plus --months=1)
  expect-equals "2024-11-27T02:30:00" winter.to-iso8601-string
  expect-not winter.is-dst
  summer := (second.local.with --month=7)
  expect-equals "2024-07-27T02:30:00" summer.to-iso8601-string
  expect summer.is-dst

  // The day of the change has 25 hours.
  midnight := Time.local 2024 10 27
  expect-equals (Duration --h=25) (midnight.to (midnight.local.plus --days=1).time)

/**
Whether the platform only supports the years from 1901 to 2038.

Linux programs with 32 bits can have a time_t with 32 bits.
*/
has-narrow-time-t -> bool:
  return system.BYTES-PER-WORD == 4
      and system.platform != system.PLATFORM-WINDOWS
      and (catch: (Time.epoch --s=1 << 33).utc) == "OUT_OF_RANGE"

test-early-years:
  if has-narrow-time-t: return
  [
    ["0001-01-01T00:00:00Z", -62135596800],
    ["1500-01-01T00:00:00Z", -14831769600],
    ["1500-02-28T00:00:00Z", -14826758400],
    ["1500-03-01T00:00:00Z", -14826672000],
    ["1600-02-29T00:00:00Z", -11670998400],
    ["1600-12-31T23:59:59Z", -11644473601],
    ["1601-01-01T00:00:00Z", -11644473600],
    ["2000-02-29T00:00:00Z", 951782400],
  ].do: | entry/List |
    info := (Time.epoch --s=entry[1]).utc
    expect-equals entry[0] info.to-iso8601-string
    time := Time.utc info.year info.month info.day info.h info.m info.s
    expect-equals entry[1] time.s-since-epoch

test-year-padding:
  if has-narrow-time-t: return
  info := (Time.utc 987 6 5).utc
  expect-equals "0987-06-05T00:00:00Z" info.to-iso8601-string
  expect-equals "0987-06-05" info.to-iso-date-string
