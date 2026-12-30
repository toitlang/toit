// Copyright (C) 2022 Toitware ApS.
//
// This library is free software; you can redistribute it and/or
// modify it under the terms of the GNU Lesser General Public
// License as published by the Free Software Foundation; version
// 2.1 only.
//
// This library is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
// Lesser General Public License for more details.
//
// The license can be found in the file `LICENSE` in the top level
// directory of this repository.

import io show LITTLE-ENDIAN
import uuid
import monitor

import encoding.base64
import encoding.tison
import crypto.sha256 show Sha256

import system
import system.assets
import system.services show ServiceHandler ServiceProvider ServiceResource
import system.api.containers show ContainerService
import system.containers as system-containers

import .flash.allocation
import .flash.image-writer
import .flash.registry
import .flash.reservation
import .out-of-memory
import .services

class Container:
  image/ContainerImage ::= ?
  gid_/int ::= ?
  pids_/Set? := null
  resources/Set ::= {}
  traced_/bool := false

  /**
  The policy the container runs with: a policy kind (see
    $ContainerService.POLICY-TRUSTED) or a list of a policy kind followed
    by quotas. Determined when the container is started.
  */
  policy/any := ContainerService.POLICY-TRUSTED

  /**
  Whether an error in this container terminates the system. Containers
    from run-critical images are critical, unless they were explicitly
    started as untrusted: sandboxed code must not be able to bring down
    the system by failing.
  */
  critical/bool := false

  constructor .image .gid_:

  id -> int:
    return gid_

  /**
  Whether the policy of this container grants it to register service
    providers when it is sandboxed (see
    $ContainerService.POLICY-GRANT-PROVIDE-SERVICES).
  */
  may-provide-services -> bool:
    if policy is not Array_: return false
    index := ContainerService.POLICY-GRANTS-INDEX
    if policy.size <= index: return false
    grants := policy[index]
    return grants & ContainerService.POLICY-GRANT-PROVIDE-SERVICES != 0

  is-process-running pid/int -> bool:
    return pids_.contains pid

  start arguments/any=image.default-arguments --policy/any=null -> none:
    if pids_: throw "Already started"
    validated := null
    try:
      validated = policy-for_ policy --image-untrusted=image.untrusted
    finally: | is-exception exception |
      // A malformed policy refuses the container like the VM does: the
      // manager must not wait for it.
      if is-exception: image.manager.on-container-refused_ this
    kind := validated is Array_ ? validated[0] : validated
    explicitly-untrusted := policy != null and kind == ContainerService.POLICY-UNTRUSTED
    this.policy = validated
    critical = image.run-critical and not explicitly-untrusted
    pids_ = {}
    try:
      if image.manager.booting_:
        // At boot, a container the system process can't start for lack of
        // memory restarts the device (system/boot.toit): a firmware that
        // isn't validated yet is then rolled back.
        pids_.add (image.spawn this arguments)
      else:
        // A system process out of memory fails the start (the spawn leaves
        // nothing behind) instead of restarting the device. For a trusted
        // container, sandboxed containers are stopped first.
        relieve := kind != ContainerService.POLICY-UNTRUSTED
        pids_.add (with-out-of-memory-retry_ --relieve=relieve: image.spawn this arguments)
    finally: | is-exception exception |
      // The VM refused to run the program (for example because the
      // verifier rejected an untrusted program). It never ran, so the
      // manager must not wait for it.
      if is-exception: image.manager.on-container-refused_ this

  /**
  Returns the validated policy of a container that is started with the
    given $policy (null for the default of the image).

  The $ContainerService.FLAG-UNTRUSTED flag of an image is binding: a
    container from a flagged image always runs with the untrusted policy,
    with the quotas of the request. Running a container from an image
    without the flag untrusted is up to the caller.
  */
  static policy-for_ policy/any --image-untrusted/bool -> any:
    if image-untrusted:
      if policy == null: return ContainerService.POLICY-UNTRUSTED
      validated := validate-policy_ policy
      if validated is Array_:
        validated[0] = ContainerService.POLICY-UNTRUSTED
        return validated
      return ContainerService.POLICY-UNTRUSTED
    return validate-policy_ (policy or ContainerService.POLICY-TRUSTED)

  static validate-policy_ policy/any -> any:
    kind := policy is List ? (policy.is-empty ? null : policy[0]) : policy
    if kind != ContainerService.POLICY-TRUSTED and kind != ContainerService.POLICY-UNTRUSTED:
      throw "INVALID_ARGUMENT"
    if policy is List:
      if policy.size > ContainerService.POLICY-SERVICES-INDEX + 1: throw "INVALID_ARGUMENT"
      for i := 0; i < policy.size; i++:
        if i == ContainerService.POLICY-SERVICES-INDEX:
          validate-service-list_ policy[i]
        else if policy[i] is not int:
          throw "WRONG_OBJECT_TYPE"
      return Array_.from policy
    return policy

  /**
  Whether a sandboxed container may use the service with the given $uuid:
    it is on the services list of its policy, or the list is
    $ContainerService.ALL-SERVICES (see
    $ContainerService.POLICY-SERVICES-INDEX).
  */
  may-use-service uuid/string -> bool:
    index := ContainerService.POLICY-SERVICES-INDEX
    if policy is not Array_ or policy.size <= index: return false
    services := policy[index]
    return services == ContainerService.ALL-SERVICES or services.contains uuid

  stop -> none:
    if not pids_: throw "Not started"
    if pids_.is-empty: return
    stop_ 0

  stop_ code/int -> none:
    pids_.do: container-kill-pid_ it
    pids_.clear
    image.manager.on-container-stop_ this code
    resources.do: it.on-container-stop code

  /** Whether this container runs with the untrusted (sandbox) policy. */
  is-sandboxed -> bool:
    kind := policy is Array_ ? policy[0] : policy
    return kind == ContainerService.POLICY-UNTRUSTED

  /** Whether this container's processes run. */
  is-running -> bool:
    return pids_ != null and not pids_.is-empty

  /**
  The bytes the heaps of this container's processes reserve, or 0 if they
    can't be read.
  */
  reserved-memory -> int:
    total := 0
    pids_.do: | pid/int |
      catch:
        stats := system.process-stats gid_ pid
        if stats: total += stats[system.STATS-INDEX-RESERVED-MEMORY]
    return total

  /**
  Stops this sandboxed container to free memory for the system process
    (see $with-out-of-memory-retry_). Its clients see the exit code
    $system-containers.EXIT-EVICTED.
  */
  evict_ -> none:
    if not is-running: return
    stop_ system-containers.EXIT-EVICTED

  send-event event/any:
    if not pids_: throw "Not started"
    if pids_.is-empty: return
    resources.do: it.send-event event

  on-stop_ -> none:
    pids_.do: on-process-stop_ it 0

  on-process-start_ pid/int -> none:
    assert: not pids_.is-empty
    pids_.add pid

  on-process-stop_ pid/int error/int -> none:
    pids_.remove pid
    if error != 0:
      pids_.do: container-kill-pid_ it
      pids_.clear
    else if not pids_.is-empty:
      return
    image.manager.on-container-stop_ this error
    resources.do: it.on-container-stop error

class ContainerResource extends ServiceResource:
  container/Container
  hash-code/int ::= hash-code-next

  constructor .container provider/ServiceProvider client/int:
    super provider client --notifiable
    container.resources.add this

  static hash-code-next_/int := 0
  static hash-code-next -> int:
    next := hash-code-next_
    hash-code-next_ = (next + 1) & 0x1fff_ffff
    return next

  on-container-stop code/int -> none:
    if is-closed: return
    notify_ code

  send-event event/List -> none:
    if is-closed: return
    notify_ event

  on-closed -> none:
    container.resources.remove this

abstract class ContainerImage:
  manager/ContainerManager ::= ?
  constructor .manager:

  abstract id -> uuid.Uuid

  load -> Container:
    // We load the container without starting it, so we can
    // register the container correctly before we receive the
    // first events from it. This avoids a race condition
    // that could occur because spawning a new process is
    // inherently asynchronous and we need the client and the
    // container manager to be ready for processing messages
    // and close notifications.
    gid ::= container-next-gid_
    container := Container this gid
    manager.on-container-load_ container
    return container

  trace encoded/ByteArray -> bool:
    return false

  flags -> int:
    return 0

  data -> int:
    return 0

  run-boot -> bool:
    return flags & ContainerService.FLAG-RUN-BOOT != 0

  run-critical -> bool:
    return flags & ContainerService.FLAG-RUN-CRITICAL != 0

  untrusted -> bool:
    return flags & ContainerService.FLAG-UNTRUSTED != 0

  /**
  The install stamp of this image (see `ContainerIdentity` in the
    system.containers library): images that are part of the firmware have
    the all-zero stamp.
  */
  stamp -> ByteArray:
    return system-containers.ContainerIdentity.FIRMWARE-STAMP

  /**
  Whether the system established that the id of this image can be trusted
    for a sandbox (see `ContainerIdentity` in the system.containers
    library). False unless a subclass knows better: an installed image only
    if the system checked at its install that its id is its content id
    (see $FLASH-PROGRAM-CONTENT-ID-MASK), an image in the VM's embedded
    image list (a device's firmware) because the firmware's trusted build
    gave it its id.
  */
  id-checked -> bool:
    return false

  /**
  Whether the id of the program that `toit run` runs (an image with the
    $flags, see ApplicationContainerImage in
    system/extensions/host/toit.run.toit) is taken as checked: only if it
    runs trusted.
  */
  static run-program-id-checked --flags/int -> bool:
    return flags & ContainerService.FLAG-UNTRUSTED == 0

  default-arguments -> any:
    // TODO(kasper): For now, the default arguments passed
    // to a container on start is an empty list. We could
    // consider making it null instead.
    return []

  abstract spawn container/Container arguments/any -> int
  abstract stop-all -> none
  abstract delete -> none

class ContainerImageFlash extends ContainerImage:
  allocation_/FlashAllocation? := ?
  // Whether the image is part of the firmware (bundled), not installed in
  // the flash registry.
  bundled_/bool
  stamp_/ByteArray? := null

  constructor manager/ContainerManager .allocation_ --bundled/bool=false:
    bundled_ = bundled
    super manager

  is-bundled -> bool:
    return bundled_

  id-checked -> bool:
    return bundled_ or (allocation_.metadata[0] & FLASH-PROGRAM-CONTENT-ID-MASK) != 0

  /**
  The first 16 bytes of the SHA-256 of the image's id, the offset of its
    allocation in the flash registry, its program pages (relocated to that
    offset) and its assets (with their length word and padding; a byte
    says whether the image has assets), computed once per boot. The rest
    of the header (flags, verdict, epoch, checksum) and the certificate
    block that may follow the assets are left out: the firmware writes
    those (the installer and the verifier), and the certificate doesn't
    change what the program does. The assets do (a program may read its
    configuration from them), so an image with the same program and other
    assets gets another stamp.
  */
  stamp -> ByteArray:
    if bundled_: return super
    if not stamp_:
      offset := allocation_.offset
      bytes := container-allocation-bytes_ offset
      pages := LITTLE-ENDIAN.uint16 bytes FLASH-ALLOCATION-HEADER-SIZE-OFFSET
      end := min bytes.size (pages * FLASH-REGISTRY-PAGE-SIZE)
      has-assets := (allocation_.metadata[0] & FLASH-PROGRAM-HAS-ASSETS-MASK_) != 0
      if has-assets and end + 4 <= bytes.size:
        assets-length := LITTLE-ENDIAN.uint32 bytes end
        assets-end := end + (round-up (assets-length + 4) FLASH-REGISTRY-PAGE-SIZE)
        end = min bytes.size assets-end
      where := ByteArray 5
      LITTLE-ENDIAN.put-uint32 where 0 offset
      where[4] = has-assets ? 1 : 0
      sha := Sha256
      sha.add allocation_.id.to-byte-array
      sha.add where
      sha.add bytes FLASH-ALLOCATION-HEADER-SIZE end
      stamp_ = sha.get[..16]
    return stamp_

  id -> uuid.Uuid:
    return allocation_.id

  flags -> int:
    return allocation_.metadata[0]

  data -> int:
    return LITTLE-ENDIAN.uint32 allocation_.metadata 1

  spawn container/Container arguments/any:
    return container-spawn_ allocation_.offset container.id arguments container.policy

  stop-all -> none:
    attempts := 0
    while container-is-running_ allocation_.offset:
      result := container-kill-flash-image_ allocation_.offset
      if result: attempts++
      sleep --ms=10
    manager.on-image-stop-all_ this

  delete -> none:
    stop-all
    // TODO(kasper): We clear the allocation field, so maybe we should check for
    // null in the methods that use the field?
    allocation := allocation_
    allocation_ = null
    try:
      manager.unregister-image allocation.id
    finally:
      manager.image-registry.free allocation

abstract class ContainerServiceProvider extends ServiceProvider
    implements ContainerService ServiceHandler:
  /**
  The flags an installer gives an image (bits 0 to 2 of the first metadata
    byte of its flash header, lib/system/api/containers.toit). A client's
    flags are masked to them where they enter: the other bits are set only
    by the system: bit 3 by the system process's image writer, bits 4 to 7
    by the VM (src/flash_allocation.h; bit 4 is the verdict log, which a
    firmware of d5a355134..4ba75b7be took from the installer unchecked).
  */
  static INSTALLER-FLAGS_ ::= ContainerService.FLAG-RUN-BOOT
      | ContainerService.FLAG-RUN-CRITICAL
      | ContainerService.FLAG-UNTRUSTED

  constructor:
    super "system/containers" --major=0 --minor=2
    provides ContainerService.SELECTOR --handler=this
    install

  handle index/int arguments/any --gid/int --client/int -> any:
    if index == ContainerService.LIST-IMAGES-INDEX:
      return list-images
    if index == ContainerService.LOAD-IMAGE-INDEX:
      return load-image client (uuid.Uuid arguments)
    if index == ContainerService.START-CONTAINER-INDEX:
      resource ::= (resource client arguments[0]) as ContainerResource
      policy := arguments.size > 2 ? arguments[2] : null
      return start-container resource arguments[1] --policy=policy
    if index == ContainerService.STOP-CONTAINER-INDEX:
      resource ::= (resource client arguments) as ContainerResource
      return stop-container resource
    if index == ContainerService.UNINSTALL-IMAGE-INDEX:
      return uninstall-image (uuid.Uuid arguments)
    if index == ContainerService.IMAGE-WRITER-OPEN-INDEX:
      return image-writer-open client arguments
    if index == ContainerService.IMAGE-WRITER-WRITE-INDEX:
      writer ::= (resource client arguments[0]) as ContainerImageWriter
      return image-writer-write writer arguments[1]
    if index == ContainerService.IMAGE-WRITER-COMMIT-INDEX:
      writer ::= (resource client arguments[0]) as ContainerImageWriter
      flags := arguments[1] & INSTALLER-FLAGS_
      return (image-writer-commit writer flags arguments[2]).to-byte-array
    if index == ContainerService.IMAGE-WRITER-CONTENT-DIGEST-INDEX:
      writer ::= (resource client arguments) as ContainerImageWriter
      return image-writer-content-digest writer
    if index == ContainerService.NOTIFY-BACKGROUND-STATE-CHANGED-INDEX:
      return send-container-event --gid=gid
          system-containers.Container.EVENT-BACKGROUND-STATE-CHANGE
          arguments
    if index == ContainerService.CONTAINER-IDENTITY-INDEX:
      // Sandboxes may not map group ids to images.
      if SystemServiceManager.is-untrusted_ ((pid --client=client) or -1): throw "PERMISSION_DENIED"
      if arguments is not int: throw "WRONG_OBJECT_TYPE"
      return container-identity arguments
    unreachable

  abstract image-registry -> FlashRegistry
  abstract images -> List
  abstract add-flash-image allocation/FlashAllocation --bundled/bool=false -> ContainerImage
  abstract lookup-image id/uuid.Uuid -> ContainerImage?
  abstract send-container-event --gid/int event-kind/int event-value/any -> none
  abstract container-identity gid/int -> List?

  list-images -> List:
    names := {:}
    assets.decode.get "images" --if-present=: | encoded |
      map := tison.decode encoded
      map.do: | name/string id/ByteArray | names[uuid.Uuid id] = name
    raw := images
    result := []
    raw.do: | image/ContainerImage |
      id/uuid.Uuid := image.id
      result.add id.to-byte-array
      result.add (names.get id)
      result.add image.flags
      result.add image.data
    return result

  load-image id/uuid.Uuid -> List?:
    unreachable  // <-- TODO(kasper): Nasty.

  load-image client/int id/uuid.Uuid -> List?:
    image/ContainerImage? := lookup-image id
    if not image: return null
    container := image.load
    resource := ContainerResource container this client
    return [resource.serialize-for-rpc, container.id]

  start-container resource/ContainerResource arguments/any --policy/any=null -> none:
    resource.container.start arguments --policy=policy

  stop-container resource/ContainerResource -> none:
    resource.container.stop

  uninstall-image id/uuid.Uuid -> none:
    image/ContainerImage? := lookup-image id
    if not image: return
    image.delete

  image-writer-open size/int -> int:
    unreachable  // <-- TODO(kasper): Nasty.

  image-writer-open client/int size/int -> ServiceResource:
    relocated-size := size - (size / IMAGE-CHUNK-SIZE) * IMAGE-WORD-SIZE
    // A system process out of memory fails the request instead of
    // restarting the device; the reservation doesn't outlive a failure.
    reservation := with-out-of-memory-retry_ --relieve: image-registry.reserve relocated-size
    if not reservation: throw "No space left in flash"
    try:
      return with-out-of-memory-retry_ --relieve: create-container-image-writer_ client reservation
    finally: | is-exception _ |
      if is-exception: reservation.close

  /**
  Creates a new container image writer service resource.

  # Inheritance
  This method may be overridden by subclasses to provide a custom
    implementation of the `ContainerImageWriter` service resource.
  */
  create-container-image-writer_ client/int reservation/FlashReservation -> ContainerImageWriter:
    return ContainerImageWriter this client reservation

  image-writer-write writer/ContainerImageWriter bytes/ByteArray -> none:
    writer.write bytes

  image-writer-commit writer/ContainerImageWriter flags/int data/int -> uuid.Uuid:
    // An untrusted image whose id is its content id is the same image as
    // an installed untrusted one with that id: committing it again, with
    // the same flags and data, changes nothing and succeeds.
    if flags & ContainerService.FLAG-UNTRUSTED != 0:
      id := writer.content-id
      installed := id and lookup-image id
      if installed and (same-install_ installed flags data):
        writer.close
        return id
    allocation := writer.commit --flags=flags --data=data
    // The commit verified an untrusted image with its shipped certificate
    // and erased the pages after the allocation (which keeps the
    // certificate block of a program verified with it): they are free again.
    image-registry.release-tail allocation writer.reserved-size
    // An image id names one installed image: services key stored data and
    // grants by it (see `ContainerIdentity` in the system.containers
    // library). An untrusted image's id is its content id (checked by the
    // writer), a trusted one's is what its installer chose: an image with
    // the id of an installed one (or of one in the firmware) is refused
    // instead of shadowing it.
    if lookup-image allocation.id:
      image-registry.free allocation
      throw "ALREADY_INSTALLED"
    image := add-flash-image allocation
    return image.id

  image-writer-content-digest writer/ContainerImageWriter -> ByteArray?:
    return writer.content-digest

  notify-background-state-changed new-state/bool:
    unreachable  // Here to satisfy the checker.

  /**
  Whether $image is an installed untrusted image (its id is its content
    id) committed with the $flags and $data a client asks for.
  */
  static same-install_ image/ContainerImage flags/int data/int -> bool:
    if image is not ContainerImageFlash: return false
    flash := image as ContainerImageFlash
    if flash.is-bundled or not flash.id-checked: return false
    requested := ContainerService.FLAG-RUN-BOOT | ContainerService.FLAG-RUN-CRITICAL | ContainerService.FLAG-UNTRUSTED
    return (flash.flags & requested) == (flags & requested) and flash.data == data

class ContainerManager extends ContainerServiceProvider implements SystemMessageHandler_:
  image-registry/FlashRegistry ::= ?
  service-manager_/SystemServiceManager ::= ?

  images_/Map ::= {:}               // Map<uuid.Uuid, ContainerImage>
  containers-by-id_/Map ::= {:}     // Map<int, Container>
  containers-by-image_/Map ::= {:}  // Map<uuid.Uuid, Container>

  system-image_/ContainerImage? := null
  done_ ::= monitor.Latch
  // Set while boot (boot.toit) starts the boot containers one after the
  // other: a container that is refused or stops meanwhile must not end the
  // system before the others are started (see $end-boot).
  booting_/bool := false
  postponed_/bool := false  // A check was skipped while booting.

  constructor .image-registry .service-manager_:
    service-manager_.container-of = :: | gid/int | lookup-container gid
    set-system-message-handler_ SYSTEM-TERMINATED_ this
    set-system-message-handler_ SYSTEM-SPAWNED_ this
    set-system-message-handler_ SYSTEM-TRACE_ this
    out-of-memory-relief_ = :: evict-sandbox_

    programs := []
    image-registry.do: | allocation/FlashAllocation |
      if allocation.type == FLASH-ALLOCATION-TYPE-PROGRAM: programs.add allocation
    // Two installed images with the same id (installed by a firmware that
    // didn't refuse it, see $image-writer-commit): the last one found is
    // the image of the id, as before the refusal. The others could never
    // run or be uninstalled (both go by id): their flash is freed.
    picked := last-by-id_ programs --id=(: | allocation/FlashAllocation | allocation.id)
    picked[0].do: | allocation/FlashAllocation | add-flash-image allocation
    picked[1].do: | allocation/FlashAllocation |
      catch: print_ "[containers: freeing a shadowed image with id $allocation.id]"
      catch: image-registry.free allocation

    // Run through the bundled images in the VM, but skip the
    // first one which is always the system image. Every image
    // takes up two entries in the $bundled array: The first
    // entry is the address and the second is the size.
    bundled := container-bundled-images_
    for i := 2; i < bundled.size; i += 2:
      allocation := FlashAllocation bundled[i]
      if not images_.contains allocation.id: add-flash-image allocation --bundled

  system-image -> ContainerImage:
    return system-image_

  /**
  Splits $items into the last one with each id ($id gives it), in their
    order, and the others: `[kept, shadowed]`.
  */
  static last-by-id_ items/List [--id] -> List:
    last := {:}
    items.do: last[id.call it] = it
    kept := items.filter: identical last[id.call it] it
    shadowed := items.filter: not identical last[id.call it] it
    return [kept, shadowed]

  images -> List:
    return images_.values.filter: it != system-image_

  lookup-image id/uuid.Uuid -> ContainerImage?:
    return images_.get id

  register-image image/ContainerImage -> none:
    images_[image.id] = image

  register-system-image image/ContainerImage -> none:
    register-image image
    system-image_ = image

  unregister-image id/uuid.Uuid -> none:
    images_.remove id

  lookup-container id/int -> Container?:
    return containers-by-id_.get id

  add-flash-image allocation/FlashAllocation --bundled/bool=false -> ContainerImage:
    image := ContainerImageFlash this allocation --bundled=bundled
    register-image image
    return image

  /**
  Stops the running sandboxed container that reserves the most memory, so
    that a request of trusted code or an operation of the system that ran
    out of memory can succeed ($out-of-memory-relief_). Returns false if no
    sandboxed container runs. Critical containers are never stopped.
  */
  evict-sandbox_ -> bool:
    victim/Container? := null
    most := -1
    containers-by-id_.do: | gid/int container/Container |
      if container.is-sandboxed and container.is-running and not container.critical:
        reserved := container.reserved-memory
        if reserved > most:
          victim = container
          most = reserved
    if not victim: return false
    catch: print_ "[out of memory in system process: stopping sandboxed container $victim.id ($most bytes)]"
    victim.evict_
    return true

  // TODO(kasper): Not so happy with this name.
  wait-until-done -> int:
    if containers-by-id_.is-empty: return 0
    return done_.get

  on-container-load_ container/Container -> none:
    containers/Map ::= containers-by-image_.get container.image.id --init=: {:}
    containers[container.id] = container
    containers-by-id_[container.id] = container

  on-container-refused_ container/Container -> none:
    containers-by-id_.remove container.id
    containers-by-image_.get container.image.id --if-present=: | containers/Map |
      containers.remove container.id
    // A refused run-critical container is a fatal error, like a critical
    // container that fails.
    if container.critical:
      if not done_.has-value: done_.set 1
      return
    if booting_:
      postponed_ = true
      return
    remaining ::= containers-by-id_.size
    if remaining <= 1 and not done_.has-value: done_.set 0

  /** Called by boot before it starts the boot containers. */
  start-boot -> none:
    booting_ = true

  /**
  Called by boot after it has started (or tried to start) every boot
    container: the system is done if none of them is running.
  */
  end-boot -> none:
    booting_ = false
    if postponed_ and containers-by-id_.size <= 1 and not done_.has-value: done_.set 0

  on-container-stop_ container/Container error/int -> none:
    containers-by-id_.remove container.id
    service-manager_.on-group-stop container.id
    // If we've got an error in an image that run with the run.critical
    // flag, we treat that as a fatal error and terminate the system process.
    if error != 0 and container.critical:
      done_.set error
      return
    // TODO(kasper): We are supposed to always have a running system process. Maybe
    // we can generalize this handling and support background processes that do not
    // restrict us from exiting?
    if booting_:
      postponed_ = true
      return
    remaining ::= containers-by-id_.size
    if remaining <= 1 and not done_.has-value: done_.set 0

  on-image-stop-all_ image/ContainerImage -> none:
    containers/Map? ::= containers-by-image_.get image.id
    containers-by-image_.remove image.id
    if containers:
      containers.do: | id/int container/Container |
        container.on-stop_

  on-message type/int gid/int pid/int arguments/any -> none:
    container/Container? := lookup-container gid
    if type == SYSTEM-TERMINATED_:
      service-manager_.on-process-stop pid
      if container:
        error/int := arguments
        container.on-process-stop_ pid error
    else if type == SYSTEM-SPAWNED_:
      if container: container.on-process-start_ pid
    else if type == SYSTEM-TRACE_:
      // Any process can send trace messages; drop malformed ones.
      if arguments is not ByteArray: return
      // Decoded only for a sender known to be trusted: the system process
      // itself, or a process of a known container that isn't sandboxed (the
      // pid and gid come from the VM, not from the message). Every other
      // trace is printed as on a device, see $print-unknown-trace_.
      trusted := pid == Process.current.id or (container and not container.is-sandboxed)
      if not trusted:
        print-unknown-trace_ arguments --gid=gid --container=container
        return
      origin-id/uuid.Uuid? ::= trace-find-origin-id arguments
      origin/ContainerImage? ::= origin-id and lookup-image origin-id
      if not (origin and origin.trace arguments):
        trace-using-print arguments
    else:
      unreachable

  /**
  The console budget (see `SystemServiceManager.admit-sandbox-output`) of
    the traces of groups without a container: no group has a negative id.
  */
  static UNKNOWN-TRACE-GROUP_ ::= -1

  /**
  Prints the $trace message of a sender that isn't known to be trusted: a
    sandboxed container ($container), or a group $gid without a container
    (for example a sandbox whose container was stopped while messages it
    sent were still queued).

  The sender may have chosen every byte of the message: it is printed as on
    a device (fixed text and base64, $trace-using-print), never decoded
    here. The decoder isn't bounded for hostile input (a typed UBJSON list
    of nulls with a huge count takes no input bytes per element), and the
    decoded text would reach the console as the sender wrote it.

  The output is charged with what it writes ($trace-print-size): to the
    sandbox's group, except for the first trace of a container, which is
    always printed; for a group without a container to one budget that all
    such groups share ($UNKNOWN-TRACE-GROUP_).
  */
  print-unknown-trace_ trace/ByteArray --gid/int --container/Container? -> none:
    size := trace-print-size trace.size
    if container:
      if not container.traced_:
        container.traced_ = true
      else if not (service-manager_.admit-sandbox-output gid size):
        return
    else if not (service-manager_.admit-sandbox-output UNKNOWN-TRACE-GROUP_ size):
      return
    trace-using-print trace

  send-container-event --gid/int event-kind/int event-value/any -> none:
    container/Container? := lookup-container gid
    if container: container.send-event [event-kind, event-value]

  /**
  The identity of the running container of group $gid: [image id, stamp,
    whether the container is sandboxed, whether the image's id is checked]
    (see `ContainerIdentity` in the system.containers library), or null.

  A group id is handed out once per boot (programs-registry.next-group-id)
    and the container keeps its image, so the answer never changes while
    the container runs; after it stopped there is no answer.
  */
  container-identity gid/int -> List?:
    container/Container? := lookup-container gid
    if not container: return null
    image/ContainerImage := container.image
    return [image.id.to-byte-array, image.stamp, container.is-sandboxed, image.id-checked]

trace-using-print message/ByteArray --from=0 --to=message.size:
  // Print a trace message on output so that that you can easily decode.
  // The message is base64 encoded to limit the output size.
  print_ "----"
  print_ "Received a Toit system message. Executing the command below will"
  print_ "make it human readable:"
  print_ "----"
  // Block size must be a multiple of 3 for this to work, due to the 3/4 nature
  // of base64 encoding.
  BLOCK-SIZE := 1500
  for i := from; i < to; i += BLOCK-SIZE:
    end := i >= to - BLOCK-SIZE
    prefix := i == from ? "jag decode " : ""
    base64-text := base64.encode message[i..(end ? to : i + BLOCK-SIZE)]
    postfix := end ? "\n" : ""
    write-on-stdout_ "$prefix$base64-text$postfix" false

/**
The number of bytes $trace-using-print writes for a message of $size bytes:
  the four fixed lines (99 bytes), "jag decode " (11), the base64 text and
  the final newline (1).
*/
trace-print-size size/int -> int:
  return 111 + ((size + 2) / 3) * 4

trace-find-origin-id trace/ByteArray -> uuid.Uuid?:
  // Short strings are encoded with a single unsigned byte length ('U').
  skip-string ::= : | p |
    if trace[p] != 'S' or trace[p + 1] != 'U': return null
    p + trace[p + 2] + 3

  catch --no-trace:
    // The trace is a ubjson encoded array with 5 elements. The first entry
    // is an integer encoding of the 'X' character.
    if trace[0..6] != #['[', '#', 'U', 5, 'U', 'X']: return null
    // The next two entries are short version strings.
    position := skip-string.call 6
    position = skip-string.call position
    // The fourth entry is the byte array for the program id.
    if trace[position..position + 6] != #['[', '$', 'U', '#', 'U', 16]: return null
    return uuid.Uuid trace[position + 6..position + 22]
  return null

// ----------------------------------------------------------------------------

container-spawn_ offset gid arguments policy -> int:
  #primitive.programs-registry.spawn

container-is-running_ offset -> bool:
  #primitive.programs-registry.is-running

container-kill-flash-image_ offset -> bool:
  #primitive.programs-registry.kill

container-next-gid_ -> int:
  #primitive.programs-registry.next-group-id

container-kill-pid_ pid/int -> bool:
  #primitive.core.process-signal-kill

container-bundled-images_ -> Array_:
  #primitive.programs-registry.bundled-images

// The metadata flag of a program with assets (FlashAllocation::Header::
// FLAGS_PROGRAM_HAS_ASSETS_MASK, src/flash_allocation.h).
FLASH-PROGRAM-HAS-ASSETS-MASK_ ::= 1 << 7

container-allocation-bytes_ offset/int -> ByteArray:
  #primitive.flash.get-all-pages
