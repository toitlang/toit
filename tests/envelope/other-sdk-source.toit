// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// The boot container of other-sdk-test.toit. Does one action, chosen by the
// TEST_ACTION environment variable, and stops the boot script:
//   install: installs the image TEST_IMAGE and prints its id.
//   start: starts the image TEST_ID and waits for it. If TEST_REGISTRY is set,
//     then first replaces the version of the SDK in all programs of that file,
//     which is mapped by the running system.
// Prints the error if the action fails.

import host.file
import host.os
import host.pipe
import system
import system.containers
import uuid
import .exit-codes

ACTION ::= "TEST_ACTION"
IMAGE ::= "TEST_IMAGE"
ID ::= "TEST_ID"
REGISTRY ::= "TEST_REGISTRY"

VERSION ::= system.app-sdk-version
// Has the same length, so that the version can be replaced in a file.
OTHER-VERSION ::= "x$VERSION[1..]"

main:
  error := catch:
    action := os.env.get ACTION
    if action == "install":
      install
    else if action == "start":
      registry := os.env.get REGISTRY
      if registry: replace-version registry
      container := containers.start (uuid.Uuid.parse os.env[ID])
      print "exit code: $container.wait"
    else:
      throw "No action specified"
  if error: print "error: $error"
  print "images: $containers.images.size"
  exit EXIT-CODE-STOP

install:
  bytes := file.read-contents os.env[IMAGE]
  writer := containers.ContainerImageWriter bytes.size
  writer.write bytes
  print "installed: $writer.commit"

/** Replaces the version of the SDK in all programs of the file at $path. */
replace-version path/string -> none:
  version ::= VERSION.to-byte-array
  positions := []
  stream := file.Stream.for-read path
  try:
    offset := 0
    // The end of the previous part, as a version could start there.
    rest := #[]
    while part := stream.in.read:
      bytes := rest + part
      position := bytes.index-of version[0]
      while position >= 0 and position + version.size <= bytes.size:
        if bytes[position .. position + version.size] == version: positions.add offset + position
        position = bytes.index-of version[0] --from=(position + 1)
      rest-size := min bytes.size (version.size - 1)
      rest = bytes[bytes.size - rest-size ..].copy
      offset += bytes.size - rest-size
  finally:
    stream.close
  if positions.is-empty: throw "Version not found"
  positions.do: | position/int |
    // A stream can't write in the middle of a file.
    process := pipe.fork --use-path --create-stdin "dd"
        ["dd", "of=$path", "bs=1", "seek=$position", "conv=notrunc"]
    process.stdin.out.write OTHER-VERSION[..1]
    process.stdin.close
    if (pipe.exit-code process.wait) != 0: throw "Writing failed"
