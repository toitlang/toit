// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Input of untrusted-compile-test.toit: assigns 'id_' on a receiver of
// unknown type. At -O1 the call keeps every setter named 'id_' in the
// program, among them the one of the task's 'id_' field, which the VM owns
// (the sandbox verifier rejects it), so `toit.compile --untrusted` refuses
// the program and names this line.

class Counter:
  id_ := 0

set-id receiver value:
  receiver.id_ = value  // The rejected assignment (line 15).

main:
  counter := Counter
  set-id counter 3
  print counter.id_
