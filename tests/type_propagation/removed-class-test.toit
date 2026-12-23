// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

main:
  test 0

/**
Calls a method on a variable whose class is never instantiated.

The propagated types show that the call isn't reached, but its method is
  still compiled. The compiler used to crash with -O2.
*/
test index/int:
  owners := [1, "x"]
  handle owners[index]
  // Keeps the Entry class alive, but not Listener.
  if owners.size == 7: Entry create

create -> Listener:
  throw "unreachable"

handle owner:
  if owner is Entry: timeout owner

timeout entry/Entry:
  listener := entry.listener
  if not listener.waiting.contains entry: return
  listener.waiting.remove entry

class Listener:
  waiting/List := []

class Entry:
  listener/Listener
  constructor .listener:
