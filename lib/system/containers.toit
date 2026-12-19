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
  Commits the written image.

  With $untrusted the image is verified now (with the shipped
    certificate), and its containers always run sandboxed. A firmware
    built without sandbox support (Kconfig TOIT_SANDBOX) refuses the
    image with the error "SANDBOX_NOT_SUPPORTED".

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
