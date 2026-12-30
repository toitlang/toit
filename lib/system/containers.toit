// Copyright (C) 2022 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

/**
User-space side of the RPC API for installing container images in flash, and
  stopping and starting containers based on them.
*/

import uuid
import monitor

import system.api.containers show ContainerService ContainerServiceClient
import system.services show ServiceResourceProxy ServiceHandler ServiceSelector

_client_ /ContainerServiceClient ::=
    (ContainerServiceClient).open as ContainerServiceClient

images -> List:
  return _client_.list-images

current -> uuid.Uuid:
  // TODO(kasper): It is unfortunate, but we have to copy
  // the id here because we cannot transfer non-disposable
  // external byte arrays across the RPC boundary.
  return uuid.Uuid current-image-id_.copy

/**
Exit code of a container process that was killed because it exceeded its
  run-time limit or CPU budget.
*/
EXIT-CPU-BUDGET ::= 241

/**
Exit code of a sandboxed container process that tried to deep sleep or
  reset the device.
*/
EXIT-DEVICE-HALT ::= 242

/**
Exit code of a sandboxed container that the system stopped because a
  request of trusted code (for example a WiFi connect or a container start)
  or an operation of the system ran out of memory: sandboxed containers
  lose first.
*/
EXIT-EVICTED ::= 243

/**
Exit code of a sandboxed container that the VM ended because an RPC reply
  to it could be neither delivered (its mailbox or the memory floor refused
  it) nor replaced by an error reply: its call would have waited forever.
*/
EXIT-REPLY-LOST ::= 244

/**
Starts a new container from the image with the given $id.

If $untrusted is true, the container runs with the untrusted (sandbox)
  policy: it can only call the allowed set of primitives, it can only send
  messages to the system process and to service providers it discovered,
  and it is subject to quotas. If $untrusted is false (the default), the
  container runs with the trusted policy, unless the image was installed
  with $ContainerService.FLAG-UNTRUSTED: containers from such images
  always run with the untrusted policy. A firmware built without sandbox
  support (Kconfig TOIT_SANDBOX, off by default) refuses to start an
  untrusted container with the error "SANDBOX_NOT_SUPPORTED".

The $quotas map can override the default quotas of the policy. The keys
  are "heap", "mailbox-messages", "mailbox-bytes", "message-bytes",
  "timers", "processes", "run-time-ms", and "cpu-ms". A value of 0 means
  unlimited.

A sandboxed container can't register service providers, unless
  $may-provide-services is true. Its providers are then only discovered
  by trusted clients whose selector explicitly allows the
  `TAG-UNTRUSTED-PROVIDER` tag (see the system.services library); plain
  selectors never match them,
  and other sandboxes never discover them. Trusted containers can always
  register providers.

A sandboxed container can only use the services in $services (a list of
  service uuids, strings, or $ServiceSelector objects; at most
  $ContainerService.MAX-POLICY-SERVICES), and only if their providers
  accept sandboxed clients. Service discovery and printing are always
  available. Without $services (the default), a sandbox can use no other
  service; with $services set to "all" ($ContainerService.ALL-SERVICES) it
  can use every provider that accepts sandboxed clients, for example the
  sandbox network services. The list doesn't restrict trusted containers.
*/
start id/uuid.Uuid arguments/any=[] -> Container
    --on-event/Lambda?=null
    --on-stopped/Lambda?=null
    --untrusted/bool=false
    --quotas/Map?=null
    --may-provide-services/bool=false
    --services/any=null:
  policy/any := null
  if untrusted or quotas or may-provide-services or services:
    kind := untrusted ? ContainerService.POLICY-UNTRUSTED : ContainerService.POLICY-TRUSTED
    if quotas or may-provide-services or services:
      quotas = quotas or {:}
      policy = [
        kind,
        quotas.get "heap" --if-absent=: -1,
        quotas.get "mailbox-messages" --if-absent=: -1,
        quotas.get "mailbox-bytes" --if-absent=: -1,
        quotas.get "message-bytes" --if-absent=: -1,
        quotas.get "timers" --if-absent=: -1,
        quotas.get "processes" --if-absent=: -1,
        quotas.get "run-time-ms" --if-absent=: -1,
        quotas.get "cpu-ms" --if-absent=: -1,
        may-provide-services ? ContainerService.POLICY-GRANT-PROVIDE-SERVICES : 0,
      ]
      if services is string:
        policy.add services
      else if services:
        policy.add (services.map: it is ServiceSelector ? (it as ServiceSelector).uuid : it)
    else:
      policy = kind
  image/List? := _client_.load-image id
  if not image: throw "No such container: $id"
  handle := image[0]
  gid := image[1]
  container := Container.internal_
      --handle=handle
      --id=id
      --gid=gid
      --on-event=on-event
      --on-stopped=on-stopped
  try:
    _client_.start-container handle arguments --policy=policy
    return container
  finally: | is-exception exception |
    if is-exception: container.close

uninstall id/uuid.Uuid -> none:
  _client_.uninstall-image id

/** Notifies the system about a background-state change. */
notify-background-state-changed new-state/bool -> none:
  _client_.notify-background-state-changed new-state

/**
The identity of the running container with the group id $gid, or null if
  no container with that group id runs.

A service provider learns the group id of every request from the VM (the
  `--gid` of $ServiceHandler.handle), which the sender can't choose. A
  group id is a counter of the current boot, handed out in load order: it
  names a different container after every reboot, so nothing that outlives
  the boot (stored data, grants in a configuration) may be keyed by it.
  This function maps it, through the system process, to the container's
  image, which stays the same across reboots. Group ids are not reused
  while the device runs, so the answer for a $gid never changes during a
  boot (see $ContainerIdentityCache).

Only trusted callers may ask: the system process refuses sandboxed ones
  with PERMISSION_DENIED.
*/
identity-of gid/int -> ContainerIdentity?:
  result := _client_.container-identity gid
  if result == null: return null
  return ContainerIdentity
      --id=(uuid.Uuid result[0])
      --stamp=result[1]
      --sandboxed=(result.size > 2 ? result[2] : true)
      --id-checked=(result.size > 3 ? result[3] : false)

/**
The identity of a container: the $id of its image, which stays the same
  across reboots, and the $stamp of the installed copy of the image.

The $id comes from the image's header. For an image installed untrusted
  it is the image's content id: the first 16 bytes of the SHA-256 of the
  bytes given to $ContainerImageWriter, with the id's 16 bytes zeroed
  (`toit tool snapshot-to-image` writes it into an image with a
  certificate, or with `--untrusted` into any; the system process
  refuses another id with INVALID_IMAGE_ID). So an untrusted image's
  author can't choose its id: it names the program, the assets and the
  certificate. An image installed trusted, or part of the firmware, has
  the id its trusted installer or firmware build gave it. No two installed images share an id
  (a commit of an image with the id of an installed one is refused with
  ALREADY_INSTALLED). After an image is uninstalled, an image with the
  same id can be installed again.

The $stamp tells two installations of an id apart: it is the first 16
  bytes of the SHA-256 of the image's id, the offset of its allocation in
  flash, its program (relocated to that offset) and its assets. The other
  header fields (flags, verdict, epoch, checksum) and the certificate are
  not covered: the firmware writes them, and they don't change what the
  program does. The stamp is the same across reboots and differs when the
  image is uninstalled and an image with the same id is installed in its
  place, unless the new one has the same program and assets and lands at
  the same offset (then it is the same image). Images that are part of the
  firmware have the stamp $FIRMWARE-STAMP.

Whether the $id can be trusted for a sandbox: $id-checked holds for an
  image whose id the system checked at its install (installed untrusted by
  a firmware with the check), for the images in the VM's embedded image
  list (a device's firmware) and for the program `toit run` runs trusted;
  not for images installed trusted (on a host envelope also its startup
  and bundled images), whose id their installer chose, not for a program
  run with `toit run --untrusted`, nor for images installed by an earlier
  firmware. A container started
  sandboxed ($sandboxed) from an image whose id is not checked could carry
  the id of another application, so the providers serve it by its id only
  if $id-usable (see $ContainerIdentityCache.get): such a sandbox gets no
  grants and no storage.
*/
class ContainerIdentity:
  static FIRMWARE-STAMP ::= ByteArray 16

  id/uuid.Uuid
  stamp/ByteArray
  /** Whether the container runs sandboxed (with the untrusted policy). */
  sandboxed/bool
  /** Whether the image's id is bound to its bytes (see above). */
  id-checked/bool

  constructor --.id --.stamp --.sandboxed/bool=false --.id-checked/bool=false:

  /**
  Whether a provider may serve the container by its image id: a trusted
    container may, a sandboxed one only if the image's id is checked.
  */
  id-usable -> bool:
    return not sandboxed or id-checked

  operator == other -> bool:
    return other is ContainerIdentity and id == other.id and stamp == other.stamp

  hash-code -> int:
    return id.hash-code

  stringify -> string:
    return "$id"

/**
A bounded cache of $identity-of answers for a service provider.

Caching is sound because a group id is not reused during a boot and the
  image of a container never changes. Negative answers (no such running
  container) are not cached. Holds at most $capacity entries (a few
  hundred bytes for the default); the oldest is dropped first.
*/
class ContainerIdentityCache:
  capacity/int
  lookup_/Lambda
  entries_/Map ::= {:}  // Map<int, ContainerIdentity>, oldest first.

  /**
  Creates a cache; $lookup maps a group id to a $ContainerIdentity or null
    (default: $identity-of). Tests give a lookup of their own.
  */
  constructor --.capacity/int=8 --lookup/Lambda?=null:
    lookup_ = lookup or (:: | gid/int | identity-of gid)

  /**
  The identity of the container of $gid; throws PERMISSION_DENIED if no
    container with that group id runs, or if it runs sandboxed from an
    image whose id is not checked (see $ContainerIdentity.id-usable).
  */
  get gid/int -> ContainerIdentity:
    entries_.get gid --if-present=: return it
    identity := lookup_.call gid
    if identity is not ContainerIdentity: throw "PERMISSION_DENIED"
    if not identity.id-usable: throw "PERMISSION_DENIED"
    if entries_.size >= capacity:
      oldest := entries_.first
      entries_.remove oldest
    entries_[gid] = identity
    return identity

class ContainerImage:
  id/uuid.Uuid
  name/string?
  flags/int
  data/int
  constructor --.id --.name --.flags --.data:

class Container extends ServiceResourceProxy:
  static EVENT-BACKGROUND-STATE-CHANGE ::= 0

  // TODO(kasper): Rename this and document it.
  id/uuid.Uuid

  /**
  The $gid is shared among all processes that run within the
    same container. When a process invokes a service method,
    the $gid is passed to
    $(ServiceHandler.handle index arguments --gid --client)
    as a way to identify the running container that the
    invocation originates from.

  The container gets a new and unique $gid when it starts, but
    any process that is spawned from within the container gets
    the current $gid from its container.
  */
  gid/int

  result_/monitor.Latch ::= monitor.Latch
  on-event_/Lambda? := ?
  on-stopped_/Lambda? := ?

  // Identity hash so containers can go in hashed collections (see $waited-on_);
  // same pattern as the service framework's resources.
  hash-code/int ::= hash-code-counter_++
  static hash-code-counter_/int := 0

  constructor.internal_ --handle/int --.id --.gid --on-event/Lambda? --on-stopped/Lambda?:
    on-event_ = on-event
    on-stopped_ = on-stopped
    super _client_ handle

  close -> none:
    // Make sure anyone waiting for the result now or in the future
    // knows that we got closed before getting an exit code.
    if not result_.has-value: result_.set null
    super

  stop -> int:
    _client_.stop-container handle_
    return wait

  // Containers with a blocked $wait. The exit-code notification that wakes a
  // waiter is delivered through the proxy manager's weak map, so a waited-on
  // container must be strongly rooted: a task blocked on the latch is itself
  // only reachable through the latch, so without this the GC can collect the
  // {container, latch, task} cluster and the finalizer closes the proxy
  // mid-wait (a spurious CLOSED instead of the exit code).
  static waited-on_/Set ::= {}

  wait -> int:
    code/int? := null
    waited-on_.add this
    try:
      code = result_.get
    finally:
      waited-on_.remove this
    if not code: throw "CLOSED"
    return code

  /// Deprecated.
  on-stopped lambda/Lambda? -> none:
    if not lambda:
      on-stopped_ = null
      return
    if on-stopped_: throw "ALREADY_IN_USE"
    if result_.has-value:
      code := result_.get
      if not code: throw "CLOSED"
      lambda.call code
    else:
      on-stopped_ = lambda

  /// Deprecated.
  on-event lambda/Lambda? -> none:
    if not lambda:
      on-event_ = null
      return
    if on-event_: throw "ALREADY_IN_USE"
    on-event_ = lambda

  on-notified_ notification/any -> none:
    if notification is int:
      code/int := notification
      result_.set code
      on-stopped := on-stopped_
      on-stopped_ = null
      if on-stopped: on-stopped.call code
      // We no longer expect or care about notifications, so
      // close the resource.
      close
    else if on-event_:
      if notification is not List or notification.size != 2 or notification[0] is not int:
        // Discard unknown event.
        return
      event-kind := notification[0]
      event-value := notification[1]
      on-event_.call event-kind event-value

class ContainerImageWriter extends ServiceResourceProxy:
  size/int ::= ?

  constructor .size:
    super _client_ (_client_.image-writer-open size)

  write bytes/ByteArray -> none:
    _client_.image-writer-write handle_ bytes

  /**
  The SHA-256 (32 bytes) of the bytes written, with the image id's 16 bytes
    (at offset 8 of the image's header, which follows the relocation bits of
    the first chunk, one word) zeroed; its first 16 bytes are the image's
    content id (see $ContainerIdentity). Call it when every byte is
    written, before $commit; null if bytes are written after it.

  The image id has 128 bits: an author could look for two images with one
    id (a chosen-prefix collision, about 2^64 SHA-256 computations), for
    example a harmless one for review and a hostile one to install. An
    installer that installs an image that was reviewed compares this digest
    with the one computed the same way over the reviewed image file (`toit
    tool snapshot-to-image` prints nothing for it; compute the SHA-256 of
    the file with its 16 id bytes zeroed) and commits only if they are
    equal; otherwise it closes the writer.
  */
  content-digest -> ByteArray?:
    return _client_.image-writer-content-digest handle_

  /**
  Commits the written image.

  With $untrusted the image is verified now (with the shipped
    certificate), and its containers always run sandboxed. A firmware
    built without sandbox support (Kconfig TOIT_SANDBOX) refuses the
    image with the error "SANDBOX_NOT_SUPPORTED", after the id check
    below. One case is not refused there: an identical untrusted image
    that is already installed (by an earlier firmware with sandbox
    support) and is committed with the same flags and data is not written
    again, and the commit returns its id; its containers cannot start
    ("SANDBOX_NOT_SUPPORTED").

  The id of an untrusted image must be its content id (see
    `ContainerIdentity`; `toit tool snapshot-to-image` writes it into an
    image with a certificate, or with `--untrusted` into any), or the
    commit fails with the error "INVALID_IMAGE_ID".

  The image of an untrusted program must come from a snapshot compiled
    with `toit compile --untrusted` (the compiler checks the program with
    the same verifier and adds the certificate). An image compiled
    without it is refused with the error "FORMAT_2_REQUIRED" (bytecode
    format 1) or "VERIFICATION_FAILED" (trusted-only bytecodes, or no
    certificate).
  */
  commit -> uuid.Uuid
      --data/int=0
      --run-boot/bool=false
      --run-critical/bool=false
      --untrusted/bool=false:
    flags := 0
    if run-boot: flags |= ContainerService.FLAG-RUN-BOOT
    if run-critical: flags |= ContainerService.FLAG-RUN-CRITICAL
    if untrusted: flags |= ContainerService.FLAG-UNTRUSTED
    return _client_.image-writer-commit handle_ flags data

// ----------------------------------------------------------------------------

current-image-id_ -> ByteArray:
  #primitive.image.current-id
