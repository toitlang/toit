// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Run with 'toit run --untrusted'. A weak map large enough that its backing
// list's array is a large array (more than LargeArray_.ARRAYLET-SIZE slots,
// lib/core/collections.toit) still has its otherwise unreachable values
// replaced by null by a collection: the collector walks the arraylets
// (src/heap_roots.cc, zap_dead_values_in_backing; the proved collector,
// verified/gc/src/itrace.rs, weak_large). The strongly held value stays.

class Payload:
  value/int
  constructor .value:

main:
  map := Map.weak
  1000.repeat: map[it] = Payload it
  strong := Payload 7
  map[1000] = strong
  large := (map.backing_ as List_).array_ is LargeArray_
  rounds := 0
  keep := []
  while (map[42] != null or map[942] != null) and rounds < 100000:
    keep.add (ByteArray 1000)
    if keep.size > 300: keep = []
    rounds++
  first := map[42] == null ? "null" : "present"
  last := map[942] == null ? "null" : "present"
  kept := identical map[1000] strong ? "present" : "lost"
  print "large=$large first=$first last=$last kept=$kept $strong.value"
