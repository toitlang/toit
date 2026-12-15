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

Before the nodes were charged (CALLABLE_FINALIZER_NODE_BYTES, src/
  heap_roots.h), the container registered all NODES finalizers with a heap
  quota of 32 KB: the 32-bit host build with 4 KB pages grew by 8.8 MB (the
  64-bit host build, 64 KB quota: 14.3 MB), without bound; on a device, 32
  bytes of system heap per node, the 130 KB of free system heap of a classic
  ESP32 after about 4,000 calls. Now the container hits its quota after
  fewer than quota / 32 nodes (896 with 4 KB pages) and the VM grows by
  less than 1 MB (0.4 MB with 4 KB pages, 0.6 MB on 64-bit hosts: the
  container's start).
*/

import expect show *
import host.file
import system
import system.containers

NODES ::= 300_000

EXIT-ALL-REGISTERED ::= 0
EXIT-QUOTA ::= 1
EXIT-TOO-MANY ::= 2

main args:
  if args is Map:
    flood args["quota"]
    return
  quota := system.BITS-PER-WORD == 32 ? 32 * 1024 : 64 * 1024
  before := peak-resident-bytes
  container := containers.start containers.current {"quota": quota} --untrusted --quotas={"heap": quota}
  code := container.wait
  after := peak-resident-bytes
  growth := after - before
  print "heap quota $quota bytes, exit code $code, peak resident set grew by $growth bytes"
  expect-equals EXIT-QUOTA code
  expect growth < 3_000_000

flood quota/int:
  lambda := :: null
  count := 0
  exception := catch:
    NODES.repeat:
      add-finalizer Object lambda
      count++
  // A node is charged at least 32 bytes.
  code := ?
  if not exception: code = EXIT-ALL-REGISTERED
  else if count * 32 > quota: code = EXIT-TOO-MANY
  else: code = EXIT-QUOTA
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
