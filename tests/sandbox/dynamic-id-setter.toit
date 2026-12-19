// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Input of untrusted-compile-test.toit: assigns 'id_' on a receiver of
// unknown type. The call keeps every setter named 'id_' in the program,
// among them the one of the task's 'id_' field, which the VM owns. In a
// sandboxed program that setter stores with the checked STORE_FIELD
// (ByteGen::visit_FieldStore), so the program verifies; the store into a
// task raises INVALID_PROGRAM and leaves the task's id unchanged.

class Counter:
  id_ := 0

set-id receiver value:
  receiver.id_ = value

main:
  counter := Counter
  set-id counter 3
  print "counter: $counter.id_"

  task/any := Task.current
  before := task.id
  exception := catch: set-id task 12345
  print "task store: $exception"
  print "task id unchanged: $(task.id == before)"
