// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

class Node:
  next/Node? := null

find -> Node?: return null

unchanged-global := Node
changed-global := Node
typed-global/Node := Node

main:
  test-no-warning
  test-warning
  unresolved

test-no-warning:
  // The type of these variables comes from the first value. They can become null.
  node := Node
  while node: node = node.next

  other := Node
  if not other: null
  other = find

  in-lambda := Node
  (:: in-lambda = find).call
  if in-lambda: null

  in-block := Node
  if true:
    [1].do: in-block = find
  if in-block and true: null

  for current := Node; current; current = current.next: null

  if changed-global: null
  if not changed-global: null
  changed-global = find

  captured := Node
  captured = find
  (:: if captured: null).call

test-warning:
  unchanged := Node
  if unchanged: null
  if not unchanged: null
  (:: if unchanged: null).call

  // The explicit type rejects null.
  typed/Node := Node
  if typed: null
  if not typed: null
  typed = find

  if unchanged-global: null
  if typed-global: null
  typed-global = find

  if Node: null
