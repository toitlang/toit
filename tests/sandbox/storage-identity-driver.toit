// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// The driver of sandbox-storage-identity-test.toit, run in a child VM whose
// flash registry is a file (TOIT_FLASH_REGISTRY_FILE): every run of the
// driver is one boot of a device.
//   install IMAGE...: installs each IMAGE flagged untrusted and prints its id.
//   run ID...: runs the sandbox storage provider as its production main
//     (services/sandbox_storage/main.toit) builds it, on the flash bucket
//     "sandbox-storage", then starts each image ID in turn as a sandbox that
//     may use the service, and prints its group id and exit code.
//   uninstall ID: uninstalls the image.
//   peek ID: whether the provider's bucket holds a namespace for image ID.

import host.file
import system.containers
import system.storage
import uuid
import system.api.sandbox-storage show SandboxStorageService
import ...services.sandbox_storage.storage_service show
    SandboxStorageProvider BucketStorageBacking StorageQuota

main args:
  command := args[0]
  if command == "install":
    args[1..].do: | path/string |
      bytes := file.read-contents path
      writer := containers.ContainerImageWriter bytes.size
      writer.write bytes
      exception := catch:
        id := writer.commit --untrusted
        print "installed $path: $id"
      if exception: print "install failed $path: $exception"
  else if command == "peek":
    // Whether the provider's bucket holds a record for the namespace of
    // the image ID (named by the image id; "gid-N" before).
    bucket := storage.Bucket.open --scheme="flash" --path="sandbox-storage"
    print "stored $args[1]: $((bucket.get "ns/$args[1]") != null)"
    bucket.close
  else if command == "uninstall":
    containers.uninstall (uuid.Uuid.parse args[1])
    print "uninstalled $args[1]"
  else if command == "run":
    // As services/sandbox_storage/main.toit does without a configuration.
    backing := BucketStorageBacking (storage.Bucket.open --scheme="flash" --path="sandbox-storage")
    provider := SandboxStorageProvider --backing=backing --default-quota=StorageQuota
    provider.install
    try:
      args[1..].do: | id/string |
        container := containers.start (uuid.Uuid.parse id) []
            --untrusted
            --services=[SandboxStorageService.SELECTOR.uuid]
        print "gid $id: $container.gid"
        print "exit $id: $container.wait"
    finally:
      provider.uninstall
  else:
    throw "unknown command $command"
