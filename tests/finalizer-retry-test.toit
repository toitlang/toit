// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

/**
Tests that a finalizer that runs out of memory is called again until it works,
  also if there isn't enough memory for a longer time, and that the other
  finalizers aren't blocked by it.
*/

class Resource:

attempts := 0
is-released := false
others := 0

main:
  create-resources
  with-timeout --ms=20_000:
    while others < 5 or attempts < 5:
      make-garbage
    // The memory is still full. The other finalizers have run nevertheless.
    expect-not is-released
    while not is-released: make-garbage
  // It isn't called again after it has worked.
  attempts-at-release := attempts
  10.repeat: make-garbage
  expect-equals attempts-at-release attempts

create-resources -> none:
  add-finalizer Resource::
    // As if there weren't enough memory for about a second.
    if ++attempts <= 30: throw "OUT_OF_MEMORY"
    is-released = true
  5.repeat: add-finalizer Resource:: others++

make-garbage -> none:
  1000.repeat: ByteArray 100
  sleep --ms=10
