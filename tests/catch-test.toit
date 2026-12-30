// Copyright (C) 2020 Toitware ApS.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

main:
  exception := null

  exception = catch: 42
  expect-null exception
  exception = catch: throw "dog"
  expect-equals "dog" exception

  exception = catch:
    nested := catch --unwind: throw "cat"
    expect false --message="should not reach here"
  expect-equals "cat" exception

  exception = catch:
    nested := catch --unwind: throw "fish"
    expect false --message="should not reach here"
  expect-equals "fish" exception

  exception = catch
    --unwind=:
      expect-equals "lemur" it
      false
    :
      throw "lemur"
      expect false --message="should not reach here"
  expect-equals "lemur" exception

  exception = catch
    --unwind=: | e trace |
      expect-equals "pig" e
      expect-not-null trace
      false
    :
      throw "pig"
      expect false --message="should not reach here"
  expect-equals "pig" exception

  exception = catch:
    nested := catch
      --unwind=:
        expect-equals "horse" it
        true
      :
        throw "horse"
    expect false --message="should not reach here"
  expect-equals "horse" exception

  exception = catch:
    nested := catch
      --unwind=: | e trace |
        expect-equals "bird" e
        expect-not-null trace
        true
      :
        throw "bird"
    expect false --message="should not reach here"
  expect-equals "bird" exception

  // TODO(kasper): Find a good way to test stack traces.

  test-custom-equality
  test-canceled

/**
An exception whose operator doesn't work for other types.
*/
class CustomException:
  code/int
  constructor .code:
  operator == other/CustomException -> bool:
    return code == other.code

test-custom-equality:
  thrown := CustomException 42
  expect (identical thrown (catch: throw thrown))
  expect (identical thrown (catch --unwind=(: false): throw thrown))

test-canceled:
  thrown := CustomException 42
  caught := null
  caught-with-block := null
  is-canceled-caught := false
  is-done := false
  task::
    try:
      Task.current.cancel
      caught = catch: throw thrown
      caught-with-block = catch --unwind=(: false): throw thrown
      // The exception of a cancelation isn't caught. Its value can be a copy, for
      // example from another process.
      catch: throw "xCANCELED"[1..].copy
      is-canceled-caught = true
    finally:
      is-done = true
  while not is-done: yield
  expect (identical thrown caught)
  expect (identical thrown caught-with-block)
  expect-not is-canceled-caught
