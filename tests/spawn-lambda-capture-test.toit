// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor
import system.services

// Tests that a spawned lambda sees exactly the values it captured.
// A lambda stores a single captured value directly and several captured
// values in an array, and the message encoding that copies them to the new
// process turns lists into arrays. A lambda that captured a single list used
// to see the elements of the list as its captured values.
//
// Each lambda below captures only the values of its shape: the spawned
// process reports what it sees through a service, which it finds without
// the parent's process id.

interface ReportService:
  static SELECTOR ::= services.ServiceSelector
      --uuid="5d1f9a3e-6c2b-4f0e-9b7a-3e8d2c1a4f60"
      --major=1
      --minor=0

  report description/string -> none
  static REPORT-INDEX ::= 0

main:
  provider := ReportServiceProvider
  provider.install

  expect-report provider "none": spawn:: report "none"

  expect-report provider "42":
    value := 42
    spawn:: report (describe value)
  expect-report provider "null":
    value := null
    spawn:: report (describe value)
  expect-report provider "\"abc\"":
    value := "abc"
    spawn:: report (describe value)
  expect-report provider "#[0x01, 0x02, 0x03]":
    value := #[1, 2, 3]
    spawn:: report (describe value)
  expect-report provider "#[]":
    value := #[]
    spawn:: report (describe value)
  expect-report provider "{a: 1}":
    value := {"a": 1}
    spawn:: report (describe value)

  // A single captured list.
  expect-report provider "[]":
    value := []
    spawn:: report (describe value)
  expect-report provider "[7]":
    value := [7]
    spawn:: report (describe value)
  expect-report provider "[1, 2, 3]":
    value := [1, 2, 3]
    spawn:: report (describe value)
  expect-report provider "[[1, 2]]":
    value := [[1, 2]]
    spawn:: report (describe value)
  expect-report provider "[[1, 2], [3]]":
    value := [[1, 2], [3]]
    spawn:: report (describe value)
  expect-report provider "[[]]":
    value := [[]]
    spawn:: report (describe value)
  expect-report provider "[#[0x01], \"b\"]":
    value := [#[1], "b"]
    spawn:: report (describe value)
  expect-report provider "[2, 3]":
    value := [1, 2, 3, 4][1..3]
    spawn:: report (describe value)

  // A single captured array.
  expect-report provider "[]":
    value := Array_ 0
    spawn:: report (describe value)
  expect-report provider "[7]":
    value := Array_ 1: 7
    spawn:: report (describe value)
  expect-report provider "[1, 2, 3]":
    value := Array_ 3: it + 1
    spawn:: report (describe value)

  // Several captured values.
  expect-report provider "[1, 2, 3] 5":
    first := [1, 2, 3]
    second := 5
    spawn:: report "$(describe first) $(describe second)"
  expect-report provider "[1, 2] [3]":
    first := [1, 2]
    second := [3]
    spawn:: report "$(describe first) $(describe second)"
  expect-report provider "[] [[4]]":
    first := []
    second := [[4]]
    spawn:: report "$(describe first) $(describe second)"
  expect-report provider "[1, 2] #[0x03]":
    first := [1, 2]
    second := #[3]
    spawn:: report "$(describe first) $(describe second)"
  expect-report provider "[1] \"x\" null":
    first := [1]
    second := "x"
    third := null
    spawn:: report "$(describe first) $(describe second) $(describe third)"

  provider.uninstall

expect-report provider/ReportServiceProvider expected/string [block]:
  block.call
  expect-equals expected
      with-timeout --ms=10_000: provider.reports.receive

describe value/any -> string:
  if value is string: return "\"$value\""
  if value is ByteArray: return "$value"
  if value is List: return "[$((value.map: describe it).join ", ")]"
  return "$value"

report description/string -> none:
  client := ReportServiceClient
  client.open
  client.report description
  client.close

class ReportServiceClient extends services.ServiceClient implements ReportService:
  static SELECTOR ::= ReportService.SELECTOR
  constructor selector/services.ServiceSelector=SELECTOR:
    assert: selector.matches SELECTOR
    super selector

  report description/string -> none:
    invoke_ ReportService.REPORT-INDEX description

class ReportServiceProvider extends services.ServiceProvider
    implements services.ServiceHandler:
  reports ::= monitor.Channel 1

  constructor:
    super "spawn-lambda-capture-test" --major=1 --minor=0
    provides ReportService.SELECTOR --handler=this

  handle index/int arguments/any --gid/int --client/int -> any:
    if index == ReportService.REPORT-INDEX:
      reports.send arguments
      return null
    unreachable
