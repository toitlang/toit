// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

import system.base.network show ClosableNetworkModule NetworkModule NetworkState

class SelfClosingModule implements ClosableNetworkModule:
  is-closed/bool := false
  disconnects/int := 0

  connect -> none:

  disconnect -> none:
    disconnects++
    is-closed = true

class PlainModule implements NetworkModule:
  connect -> none:
  disconnect -> none:

main:
  test-up-creates-new-module
  test-up-if-unconnected
  test-plain-module

/**
A module that lost its connection must not be handed out again, even if one of
  its users didn't call $NetworkState.down yet.
*/
test-up-creates-new-module:
  state := NetworkState
  first := SelfClosingModule
  second := SelfClosingModule
  expect-identical first (state.up: first)
  expect-identical first (state.up: unreachable)

  // The connection is lost. Only one of the two users notices.
  first.is-closed = true
  state.down

  expect-identical second (state.up: second)
  expect-identical second state.module

  // The late user of the first module doesn't turn off the second one.
  state.down
  expect-not second.is-closed
  expect-identical second state.module

  state.down
  expect second.is-closed
  expect-equals 1 second.disconnects
  expect-equals 0 first.disconnects
  expect-null state.module

test-up-if-unconnected:
  state := NetworkState
  module := SelfClosingModule
  state.up: module
  expect-identical module (state.up --if-unconnected=: unreachable)
  state.down

  module.is-closed = true
  called := false
  expect-null (state.up --if-unconnected=: called = true)
  expect called
  expect-null state.module

test-plain-module:
  state := NetworkState
  module := PlainModule
  state.up: module
  expect-identical module (state.up: unreachable)
  state.down
  state.down
  expect-null state.module
