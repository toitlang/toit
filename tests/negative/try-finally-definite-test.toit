// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

foo -> bool: return true

class A:
  x/int
  constructor:
    try:
      if foo: x = 3
    finally:
      null

class B:
  x/int
  constructor:
    try:
      x = 3
    finally:
      // The assignment might not have happened.
      print x

final-in-both:
  x ::= ?
  try:
    x = 1
  finally:
    x = 2
  print x

final-afterwards:
  x ::= ?
  try:
    x = 1
  finally:
    null
  x = 2

final-after-break:
  x ::= ?
  while true:
    try:
      break
    finally:
      x = 1
  x = 2

final-after-return-in-body:
  x ::= ?
  try:
    x = 1
    return
  finally:
    x = 2

use-in-finally:
  x := ?
  try:
    x = 1
  finally:
    print x

partial-body:
  x := ?
  try:
    if foo: x = 1
  finally:
    null
  print x

partial-handler:
  x := ?
  try:
    null
  finally:
    if foo: x = 1
  print x

use-after-break:
  x := ?
  while true:
    try:
      if foo: break
      x = 1
    finally:
      null
    break
  print x

break-in-returned-value -> int:
  while true:
    return if foo: break
    else: 1

use-after-break-in-returned-value:
  x := ?
  while true:
    if foo:
      x = 1
      break
    return if foo: break
    else: 1
  return x

final-after-defer:
  x ::= ?
  defer: if foo: x = 1
  if foo:
    x = 2
    return

main:
  A
  B
  final-in-both
  final-afterwards
  final-after-break
  final-after-return-in-body
  use-in-finally
  partial-body
  partial-handler
  use-after-break
  break-in-returned-value
  use-after-break-in-returned-value
  final-after-defer
