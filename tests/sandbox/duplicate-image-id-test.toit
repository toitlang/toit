// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Two installed images with one id (left by a firmware that didn't refuse
// the second install): at boot the container manager registers the last
// one it finds in the flash registry, as before the refusal, and frees the
// others (they could never run or be uninstalled: both go by id). It kept
// the first one, and the flash of the others stayed allocated for good.
//
// Tests the split the container manager makes over the registry's program
// allocations (ContainerManager.last-by-id_); a flash registry with two
// allocations of one id can't be made through the image writer.

import expect show *
import ...system.containers show ContainerManager

main:
  items := [["a", 1], ["b", 2], ["a", 3], ["c", 4], ["a", 5], ["b", 6]]
  result := ContainerManager.last-by-id_ items --id=: it[0]
  kept := result[0]
  shadowed := result[1]
  expect-equals [["c", 4], ["a", 5], ["b", 6]] kept
  expect-equals [["a", 1], ["b", 2], ["a", 3]] shadowed
  // No duplicates: everything is kept.
  result = ContainerManager.last-by-id_ [["x", 1], ["y", 2]] --id=: it[0]
  expect-equals [["x", 1], ["y", 2]] result[0]
  expect result[1].is-empty
  print "duplicate-image-id-test OK"
