// Copyright (C) 2022 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import uuid
import system.services show ServiceSelector ServiceClient
import system.containers show ContainerImage

interface ContainerService:
  static SELECTOR ::= ServiceSelector
      --uuid="358ee529-45a4-409e-8fab-7a28f71e5c51"
      --major=0
      --minor=10

  static FLAG-RUN-BOOT     /int ::= 1 << 0
  static FLAG-RUN-CRITICAL /int ::= 1 << 1
  // Containers from images with this flag always run with the untrusted
  // (sandbox) policy. A start request can only change their quotas.
  static FLAG-UNTRUSTED    /int ::= 1 << 2

  // Policy kinds, as returned by the process-policy primitive. Keep in sync
  // with PrimitivePolicy::Kind in src/primitive_policy.h.
  static POLICY-TRUSTED   /int ::= 1
  static POLICY-UNTRUSTED /int ::= 2

  // A policy list holds the grants of the container at this index, after
  // the kind and the eight quotas. The VM ignores the entry; the system
  // process enforces the grants.
  static POLICY-GRANTS-INDEX /int ::= 9
  // Grant: a sandboxed (untrusted) container may register service
  // providers. They are only discovered by trusted clients that opt in
  // (see TAG-UNTRUSTED-PROVIDER in the system.services library).
  static POLICY-GRANT-PROVIDE-SERVICES /int ::= 1 << 0
  // A policy list holds the services a sandboxed container may use at this
  // index: a list of service uuids (strings), or $ALL-SERVICES. A sandbox
  // discovers and opens only providers of these services that accept
  // sandboxed clients, and the service discovery and print services, which
  // are always available. Missing or empty: no other service (the
  // default). The VM ignores the entry.
  static POLICY-SERVICES-INDEX /int ::= 10
  // The services entry that lets a sandbox use every provider that accepts
  // sandboxed clients.
  static ALL-SERVICES /string ::= "all"
  // The most service uuids a policy may list, and their largest size.
  static MAX-POLICY-SERVICES /int ::= 16
  static MAX-POLICY-SERVICE-SIZE /int ::= 64

  list-images -> List
  static LIST-IMAGES-INDEX /int ::= 0

  load-image id/uuid.Uuid -> List?
  static LOAD-IMAGE-INDEX /int ::= 1

  /**
  Starts the container with the given $handle.

  The $policy is null (use the default of the image), a policy kind
    (see $POLICY-TRUSTED), or a list of a policy kind followed by
    quotas and grants (see `start` in the system.containers library and
    $POLICY-GRANTS-INDEX).
  */
  start-container handle/int arguments/any --policy/any=null -> none
  static START-CONTAINER-INDEX /int ::= 7

  stop-container handle/int -> none
  static STOP-CONTAINER-INDEX /int ::= 6

  uninstall-image id/uuid.Uuid -> none
  static UNINSTALL-IMAGE-INDEX /int ::= 2

  image-writer-open size/int -> int
  static IMAGE-WRITER-OPEN-INDEX /int ::= 3

  image-writer-write handle/int bytes/ByteArray -> none
  static IMAGE-WRITER-WRITE-INDEX /int ::= 4

  image-writer-commit handle/int flags/int data/int -> uuid.Uuid
  static IMAGE-WRITER-COMMIT-INDEX /int ::= 5

  notify-background-state-changed new-state/any -> none
  static NOTIFY-BACKGROUND-STATE-CHANGED-INDEX /int ::= 8

  /**
  The identity of the running container with the group id $gid: a list of
    the id of its image (16 bytes), the image's install stamp (16 bytes),
    whether the container runs sandboxed and whether the image's id is
    checked (see `identity-of` in the system.containers library), or null
    if no container with that group id runs. Refused (PERMISSION_DENIED) for
    sandboxed callers.
  */
  container-identity gid/int -> List?
  static CONTAINER-IDENTITY-INDEX /int ::= 9

  /**
  The SHA-256 (32 bytes) of the bytes written to the image writer $handle,
    with the image id's 16 bytes zeroed, whose first 16 bytes are the
    content id; null if bytes were written after it was asked for. See
    `ContainerImageWriter.content-digest` in the system.containers library.
  */
  image-writer-content-digest handle/int -> ByteArray?
  static IMAGE-WRITER-CONTENT-DIGEST-INDEX /int ::= 10

class ContainerServiceClient extends ServiceClient implements ContainerService:
  static SELECTOR ::= ContainerService.SELECTOR
  constructor selector/ServiceSelector=SELECTOR:
    assert: selector.matches SELECTOR
    super selector

  list-images -> List:
    array := invoke_ ContainerService.LIST-IMAGES-INDEX null
    return List array.size / 4:
      cursor := it * 4
      ContainerImage
          --id=uuid.Uuid array[cursor]
          --name=array[cursor + 1]
          --flags=array[cursor + 2]
          --data=array[cursor + 3]

  load-image id/uuid.Uuid -> List?:
    return invoke_ ContainerService.LOAD-IMAGE-INDEX id.to-byte-array

  start-container handle/int arguments/any --policy/any=null -> none:
    invoke_ ContainerService.START-CONTAINER-INDEX [handle, arguments, policy]

  stop-container handle/int -> none:
    invoke_ ContainerService.STOP-CONTAINER-INDEX handle

  uninstall-image id/uuid.Uuid -> none:
    invoke_ ContainerService.UNINSTALL-IMAGE-INDEX id.to-byte-array

  image-writer-open size/int -> int:
    return invoke_ ContainerService.IMAGE-WRITER-OPEN-INDEX size

  image-writer-write handle/int bytes/ByteArray -> none:
    invoke_ ContainerService.IMAGE-WRITER-WRITE-INDEX [handle, bytes]

  image-writer-commit handle/int flags/int data/int -> uuid.Uuid:
    return uuid.Uuid (invoke_ ContainerService.IMAGE-WRITER-COMMIT-INDEX [handle, flags, data])

  notify-background-state-changed new-state/bool -> none:
    invoke_ ContainerService.NOTIFY-BACKGROUND-STATE-CHANGED-INDEX new-state

  container-identity gid/int -> List?:
    return invoke_ ContainerService.CONTAINER-IDENTITY-INDEX gid

  image-writer-content-digest handle/int -> ByteArray?:
    return invoke_ ContainerService.IMAGE-WRITER-CONTENT-DIGEST-INDEX handle
