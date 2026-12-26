// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

/**
Tests that variables and fields that are assigned in a try-body or a
  finally-block are considered to be initialized afterwards.
*/

class A:
  x/int
  constructor:
    try:
      x = 3
    finally:
      null

class B:
  x/int
  y/int
  constructor a:
    try:
      if a: x = 1
      else: x = 2
    finally:
      y = 4

main:
  test-body-assignment
  test-handler-assignment
  test-either
  test-final
  test-breaks
  test-returns
  expect-equals 3 (A).x
  expect-equals 1 (B true).x
  expect-equals 2 (B false).x
  expect-equals 4 (B false).y

test-body-assignment:
  x := ?
  try:
    x = 1
  finally:
    null
  expect-equals 1 x

  y := ?
  try:
    try:
      y = 2
    finally:
      null
    expect-equals 2 y
  finally:
    null
  expect-equals 2 y

test-handler-assignment:
  x := ?
  try:
    null
  finally:
    x = 1
  expect-equals 1 x

test-either:
  x := ?
  try:
    x = 1
  finally:
    x = 2
  expect-equals 2 x

test-final:
  x ::= ?
  try:
    x = 1
  finally:
    null
  expect-equals 1 x

  y ::= ?
  try:
    null
  finally:
    y = 2
  expect-equals 2 y

test-breaks:
  // The finally-block runs before the break reaches its target.
  x := ?
  while true:
    try:
      break
    finally:
      x = 1
  expect-equals 1 x

  y := ?
  while true:
    try:
      y = 2
      break
    finally:
      null
  expect-equals 2 y

test-returns:
  expect-equals 1 (return-in-body true)
  expect-equals 2 (return-in-body false)
  expect-equals 3 return-instead-of-break

return-in-body a:
  x := ?
  try:
    if a: return 1
    x = 2
  finally:
    null
  return x

// The break never reaches its target, so there is no need for a return after
// the loop.
return-instead-of-break -> int:
  while true:
    try:
      break
    finally:
      return 3
