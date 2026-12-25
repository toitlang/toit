// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// The method has arguments with a few types each. Analyzing it for each of the
// 4^12 combinations would take hours.

main:
  v := pick
  many v v v v v v v v v v v v
  few v v

pick:
  result := null
  4.repeat:
    if it == 1: result = 1
    if it == 2: result = "2"
    if it == 3: result = 3.0
  return result

many a b c d e f g h i j k l:
  a
  l

few a b:
  a
  b
