// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import system.containers

// The program that is combined with lifecycle.toit.

counter := 0

main arguments:
  // Each container has its own globals.
  counter++
  if arguments[0] == "print": print "worker $arguments[1]: $counter $containers.current"
  else if arguments[0] == "sleep": sleep --ms=100_000
  else: throw "crash"
