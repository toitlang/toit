// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// The driver of sandbox-storage-identity-test.toit, run in a child VM whose
// flash registry is a file (TOIT_FLASH_REGISTRY_FILE): every run of the
// driver is one boot of a device.
//   install IMAGE...: installs each IMAGE flagged untrusted and prints its id.
//   install-trusted IMAGE...: the same, without the untrusted flag.
//   install-digest IMAGE...: as install, and prints the writer's content
//     digest first.
//   install-digest IMAGE...: as install, and prints the writer's content
//     digest first.
//   install-flagged IMAGE...: as install-trusted, through the container
//     service directly, with the flags 1 << 3 (the system's "content id
//     checked" header flag, which no installer may set).
//   run ID...: runs the sandbox storage provider as its production main
//     (services/sandbox_storage/main.toit) builds it, on the flash bucket
//     "sandbox-storage", then starts each image ID in turn as a sandbox that
//     may use the service, and prints its group id, its install stamp (if
//     it still runs when asked) and its exit code.
//   run-trusted ID...: the same, but starts the images trusted (images
//     installed trusted only).
//   uninstall ID: uninstalls the image.
//   gpio GRANTED ID...: runs the GPIO provider (mock hardware) with pin 5
//     granted to the image GRANTED, then starts each image ID in turn.
//   peek ID: whether the provider's bucket holds a namespace for image ID.

import host.file
import system.containers
import system.storage
import system.containers show ContainerIdentity
import uuid
import system.api.containers show ContainerServiceClient
import system.api.sandbox-gpio show SandboxGpioService
import system.api.sandbox-storage show SandboxStorageService
import ...services.sandbox_gpio.gpio_service show SandboxGpioProvider MockGpioHardware
import ...services.sandbox_storage.storage_service show
    SandboxStorageProvider BucketStorageBacking StorageQuota

hex bytes/ByteArray -> string:
  return (List bytes.size: "$(%02x bytes[it])").join ""

start-and-report id/string arguments/List services/List --trusted/bool=false -> none:
  container := trusted
      ? containers.start (uuid.Uuid.parse id) arguments
      : containers.start (uuid.Uuid.parse id) arguments
          --untrusted
          --services=services
  print "gid $id: $container.gid"
  identity/ContainerIdentity? := containers.identity-of container.gid
  if identity: print "stamp $id: $(hex identity.stamp)"
  print "exit $id: $container.wait"

main args:
  command := args[0]
  if command == "install" or command == "install-trusted":
    args[1..].do: | path/string |
      bytes := file.read-contents path
      writer := containers.ContainerImageWriter bytes.size
      writer.write bytes
      exception := catch:
        id := writer.commit --untrusted=(command == "install")
        print "installed $path: $id"
      if exception: print "install failed $path: $exception"
  else if command == "install-digest":
    // As install, printing the writer's content digest before the commit.
    args[1..].do: | path/string |
      bytes := file.read-contents path
      writer := containers.ContainerImageWriter bytes.size
      writer.write bytes
      print "digest $path: $(hex writer.content-digest)"
      exception := catch:
        id := writer.commit --untrusted
        print "installed $path: $id"
      if exception: print "install failed $path: $exception"
  else if command == "install-digest":
    // As install, printing the writer's content digest before the commit.
    args[1..].do: | path/string |
      bytes := file.read-contents path
      writer := containers.ContainerImageWriter bytes.size
      writer.write bytes
      print "digest $path: $(hex writer.content-digest)"
      exception := catch:
        id := writer.commit --untrusted
        print "installed $path: $id"
      if exception: print "install failed $path: $exception"
  else if command == "install-flagged":
    client := ContainerServiceClient
    client.open
    args[1..].do: | path/string |
      bytes := file.read-contents path
      handle := client.image-writer-open bytes.size
      client.image-writer-write handle bytes
      exception := catch:
        id := client.image-writer-commit handle (1 << 3) 0
        print "installed $path: $id"
      if exception: print "install failed $path: $exception"
    client.close
  else if command == "peek":
    // Whether the provider's bucket holds a record for the namespace of
    // the image ID (named by the image id; "gid-N" before).
    bucket := storage.Bucket.open --scheme="flash" --path="sandbox-storage"
    print "stored $args[1]: $((bucket.get "ns/$args[1]") != null)"
    bucket.close
  else if command == "uninstall":
    containers.uninstall (uuid.Uuid.parse args[1])
    print "uninstalled $args[1]"
  else if command == "run" or command == "run-trusted":
    // As services/sandbox_storage/main.toit does without a configuration.
    backing := BucketStorageBacking (storage.Bucket.open --scheme="flash" --path="sandbox-storage")
    provider := SandboxStorageProvider --backing=backing --default-quota=StorageQuota
    provider.install
    try:
      args[1..].do: | id/string |
        start-and-report id [] [SandboxStorageService.SELECTOR.uuid]
            --trusted=(command == "run-trusted")
    finally:
      provider.uninstall
  else if command == "gpio":
    // Grants pin 5 to the image args[1] (mock hardware), then starts the
    // images args[2..] in turn with the argument "gpio".
    provider := SandboxGpioProvider
        --hardware=MockGpioHardware
        --policies={args[1]: {5: "rw"}}
    provider.install
    try:
      args[2..].do: | id/string |
        start-and-report id ["gpio"] [SandboxGpioService.SELECTOR.uuid]
    finally:
      provider.uninstall
  else:
    throw "unknown command $command"
