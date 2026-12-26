// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import system show process-stats
import system.api.trace show TraceService
import system.services show ServiceHandler ServiceProvider

class TraceCounter extends ServiceProvider
    implements TraceService ServiceHandler:
  count := 0

  constructor:
    super "system/trace/test" --major=1 --minor=2
    provides TraceService.SELECTOR --handler=this

  handle index/int arguments/any --gid/int --client/int -> any:
    if index == TraceService.HANDLE-TRACE-INDEX: return handle-trace arguments
    unreachable

  handle-trace message/ByteArray -> ByteArray?:
    count++
    return message

main:
  test-emptied
  test-new-keys
  test-same-keys
  test-iteration
  test-emptied-iteration
  test-emptied-update

collect-garbage -> none:
  process-stats --gc

wait-for-cleanup -> none:
  // The cleanup runs in the finalization task.
  10.repeat: yield
  sleep --ms=1

/**
Tests that the cleanup doesn't throw when the map was emptied between the garbage
  collection and the cleanup.
*/
test-emptied:
  traces := TraceCounter
  traces.install
  [4, 100].do: | size/int |
    weak := Map.weak
    size.repeat: weak[it] = "value $it"
    collect-garbage
    weak.clear
    wait-for-cleanup
    expect weak.is-empty

    size.repeat: weak[it] = "value $it"
    collect-garbage
    size.repeat: weak.remove it
    wait-for-cleanup
    expect weak.is-empty

    // The map still works.
    weak["key"] = traces
    expect-identical traces weak["key"]
  traces.uninstall
  expect-equals 0 traces.count

/**
Tests that a weak map whose keys are only used once doesn't grow.
*/
test-new-keys:
  // Without and with entries that stay alive.
  [0, 10].do: | alive/int |
    weak := Map.weak
    keep-alive := List alive: "alive $it"
    alive.repeat: weak[-it - 1] = keep-alive[it]
    20.repeat: | round/int |
      100.repeat: weak[round * 100 + it] = "value $it"
      collect-garbage
      wait-for-cleanup
      expect-equals alive weak.size
      alive.repeat: expect-equals keep-alive[it] weak[-it - 1]
    // Two positions for each entry.
    expect (not weak.backing_ or weak.backing_.size <= 1000)

/**
Tests that a weak map doesn't grow when the same keys are added again and again.
*/
test-same-keys:
  // Without and with entries that stay alive.
  [0, 10].do: | alive/int |
    weak := Map.weak
    keep-alive := List alive: "alive $it"
    alive.repeat: weak[-it - 1] = keep-alive[it]
    20.repeat:
      100.repeat: weak[it] = "value $it"
      100.repeat: expect-equals "value $it" weak[it]
      collect-garbage
      wait-for-cleanup
      expect-equals alive weak.size
      alive.repeat: expect-equals keep-alive[it] weak[-it - 1]
    // Two positions for each entry.
    expect weak.backing_.size <= 1000

/**
Tests that the cleanup doesn't disturb the iteration of another task.
*/
test-iteration:
  weak := Map.weak
  keep-alive := List 100: "value $it"
  // Only every tenth value stays alive.
  100.repeat: weak[it] = it % 10 == 0 ? keep-alive[it] : "$it"
  collect-garbage
  seen := []
  weak.do: | key value |
    if value:
      expect-identical keep-alive[key] value
      seen.add key
    wait-for-cleanup
  expect-equals (List 10: it * 10) seen
  expect-equals 10 weak.size

/**
Tests that an iteration survives when the cleanup removes all entries.
*/
test-emptied-iteration:
  [false, true].do: | reversed/bool |
    weak := Map.weak
    keep-alive := List 100: "value $it"
    // A large gap in the middle.
    100.repeat: weak[it] = 30 <= it < 60 ? "$it" : keep-alive[it]
    collect-garbage
    wait-for-cleanup
    expect-equals 70 weak.size

    count := 0
    block := : | key value |
      count++
      if count == 50:
        keep-alive = []
        value = null
        collect-garbage
      else if count > 50:
        expect-null value
        wait-for-cleanup
        expect-equals 0 weak.size
        // A lookup of another task doesn't disturb the iteration either.
        expect-not (weak.contains key)
    if reversed: weak.do --reversed block
    else: weak.do block
    expect-equals 51 count

/**
Tests that a key can be added while the cleanup removes all other entries.
*/
test-emptied-update:
  weak := Map.weak
  100.repeat: weak[it] = "value $it"
  collect-garbage
  value := weak.update "key" --init=(: wait-for-cleanup; "initial") (: "updated $it")
  expect-equals "updated initial" value
  expect-equals 1 weak.size
  expect-equals value weak["key"]
  // The next key squeezes out the deleted positions.
  weak["key2"] = value
  expect-equals 2 weak.size
  expect-equals value weak["key"]
  expect-equals value weak["key2"]
  expect weak.backing_.size <= 20
