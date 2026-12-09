// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that the finalizer nodes of a sandboxed program are charged to its heap
  quota (docs/sandbox-guarantee.md, 1.2 "heap jobs", the VM-wide floor).

The untrusted container registers a finalizer on a fresh object, NODES
  times, and drops the object. A collection queues the node of a dead
  object for its finalizer task, with the object cleared: the node (malloc,
  outside the object heap) then holds no heap memory at all, and stays
  until the program runs its finalizers, which a program that never yields
  doesn't. The driver measures the VM's peak resident set (VmHWM) before
  and after the container ran.

Before the nodes were charged, the container registered all NODES
  finalizers with a heap quota of 32 KB (64 KB on 64-bit hosts): about 10
  MB of malloced nodes on the 32-bit host build with 4 KB pages, without
  bound (on a device, 32 bytes of system heap per node: the 130 KB of free
  system heap of a classic ESP32 after about 4,000 calls).
*/

import expect show *
import host.file
import system
import system.containers

NODES ::= 300_000

EXIT-ALL-REGISTERED ::= 0
EXIT-QUOTA ::= 1

main args:
  if args is Map:
    flood
    return
  quota := system.BITS-PER-WORD == 32 ? 32 * 1024 : 64 * 1024
  before := peak-resident-bytes
  container := containers.start containers.current {:} --untrusted --quotas={"heap": quota}
  code := container.wait
  after := peak-resident-bytes
  growth := after - before
  print "heap quota $quota bytes, exit code $code, peak resident set grew by $growth bytes"
  // The hole (before the nodes were charged): every node registered, the
  // VM grew by many times the quota.
  expect-equals EXIT-ALL-REGISTERED code
  expect growth > 10 * quota

flood:
  lambda := :: null
  count := 0
  exception := catch:
    NODES.repeat:
      add-finalizer Object lambda
      count++
  code := exception ? EXIT-QUOTA : EXIT-ALL-REGISTERED
  catch: print "finalizer nodes registered: $count ($(exception or "no error"))"
  exit code

/// The peak resident set size of this VM in bytes.
peak-resident-bytes -> int:
  stream := file.Stream.for-read "/proc/self/status"
  text := stream.in.read-all.to-string
  stream.close
  text.split "\n": | line/string |
    if line.starts-with "VmHWM:":
      fields := (line[6..].trim.split " ").filter: it != ""
      return (int.parse fields[0]) * 1024
  throw "no VmHWM"
