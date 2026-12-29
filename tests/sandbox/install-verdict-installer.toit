// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// The installer of install-verdict-test.toit, run in a child VM:
//   install IMAGE: installs IMAGE flagged untrusted, prints its id, whether
//     the verdict is recorded (flags bit 6) and runs it.
//   start ID [COUNT]: whether the image is listed, and runs it (COUNT times,
//     default once, in this VM).
//   install-raw FLAGS IMAGE: installs IMAGE with the raw flags FLAGS (as a
//     client that does not use the commit method of system.containers
//     sends them) and prints the flags of the installed image.

import host.file
import system.containers
import system.api.containers show ContainerServiceClient
import uuid

main args:
  if args[0] == "install-raw":
    flags := int.parse args[1]
    bytes := file.read-contents args[2]
    client := ContainerServiceClient
    client.open
    handle := client.image-writer-open bytes.size
    client.image-writer-write handle bytes
    id := client.image-writer-commit handle flags 0
    image := (containers.images.filter: it.id == id).first
    print "flags: $image.flags"
    return
  if args[0] == "install":
    bytes := file.read-contents args[1]
    writer := containers.ContainerImageWriter bytes.size
    writer.write bytes
    id := null
    exception := catch: id = writer.commit --untrusted
    if exception:
      print "commit failed: $exception"
      return
    print "id: $id"
    image := (containers.images.filter: it.id == id).first
    print "verified: $((image.flags >> 6) & 1)"
    print "untrusted: $((image.flags >> 2) & 1)"
    container := containers.start id
    print "exit: $container.wait"
  else:
    id := uuid.Uuid.parse args[1]
    count := args.size > 2 ? int.parse args[2] : 1
    listed := containers.images.any: it.id == id
    print "listed: $listed"
    count.repeat:
      exception := catch:
        container := containers.start id
        print "exit: $container.wait"
      if exception: print "start failed: $exception"
