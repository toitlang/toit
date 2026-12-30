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

import monitor
import system.services show ServiceProvider ServiceHandler ServiceResource TAG-UNTRUSTED-PROVIDER
import system.api.service-discovery show ServiceDiscoveryService
import system.api.print show PrintService
import system.api.containers show ContainerService

/**
Services with this tag that are provided by the system process are only
  discovered by sandboxed (untrusted) clients.
*/
TAG-SANDBOX-ONLY ::= "sandbox-only"

class DiscoverableService:
  pid/int
  id/int
  uuid/string
  name/string
  major/int
  minor/int
  priority/int
  tags/List?
  // Whether the provider serves sandboxed (untrusted) clients.
  accepts-untrusted/bool
  constructor --.pid --.id --.uuid --.name --.major --.minor --.priority --.tags --.accepts-untrusted:

class DiscoveryResource extends ServiceResource:
  uuid/string
  manager/SystemServiceManager
  pid/int
  // Whether the waiting process is sandboxed (untrusted).
  untrusted/bool
  // Whether the waiting process opted in to providers in sandboxes.
  untrusted-providers/bool
  // Whether the waiting process may use the service (see
  // $SystemServiceManager.sandbox-may-use_); always true for trusted ones.
  allowed/bool

  constructor .uuid .manager client/int --.pid --.untrusted --.untrusted-providers --.allowed:
    super manager client --notifiable
    manager.waiting-by-pid_.update pid --init=0: it + 1

  on-closed -> none:
    count := manager.waiting-by-pid_.get pid --if-absent=: 0
    if count <= 1:
      manager.waiting-by-pid_.remove pid
    else:
      manager.waiting-by-pid_[pid] = count - 1
    list := manager.waiting_[uuid]
    if list.size == 1:
      assert: list[0] == this
      manager.waiting_.remove uuid
    else:
      list.remove this

class SystemServiceManager extends ServiceProvider
    implements ServiceDiscoveryService ServiceHandler:
  service-managers_/Map ::= {:}  // Map<int, Set<int>>

  services-by-pid_/Map ::= {:}   // Map<int, Map<int, DiscoverableService>>>
  services-by-uuid_/Map ::= {:}  // Map<string, List<DiscoverableService>>

  waiting_/Map ::= {:}  // Map<uuid, List<DiscoveryResource>>
  waiting-by-pid_/Map ::= {:}  // Map<int, int>
  output-budgets_/Map ::= {:}  // Map<int, SandboxOutputBudget_>

  // Limits for sandboxed (untrusted) processes. Everything they register
  // here lives in the system process, which has no heap limit, so without
  // them a sandbox could exhaust the memory of the whole system.
  static MAX-UNTRUSTED-SERVICES ::= 16     // Registered services per process.
  static MAX-UNTRUSTED-WAITING ::= 16      // Pending discoveries per process.
  static MAX-UNTRUSTED-STRING-SIZE ::= 128 // Size of a uuid, name or tag.
  static MAX-UNTRUSTED-TAGS ::= 8
  static MAX-OUTPUT-BUDGET-GROUPS_ ::= 256

  /**
  Called with the group id of a sandboxed process; returns its container
    (a `Container` of system/containers.toit) or null. Set by the container
    manager. The container says whether its launch policy grants it to
    provide services (see $ContainerService.POLICY-GRANT-PROVIDE-SERVICES)
    and which services it may use (see
    $ContainerService.POLICY-SERVICES-INDEX). Without it, sandboxes can't
    provide services and can only use the services in $ALWAYS-AVAILABLE.
  */
  container-of/Lambda? := null

  /** The services every sandbox may use: discovery and printing. */
  static ALWAYS-AVAILABLE ::= [
    ServiceDiscoveryService.SELECTOR.uuid,
    PrintService.SELECTOR.uuid,
  ]

  constructor:
    super "system/service-discovery" --major=0 --minor=1 --patch=1
    provides ServiceDiscoveryService.SELECTOR --handler=this --id=0
    install
    (SandboxPrintServiceProvider this).install

  /**
  Whether the sandboxed process group $gid may use the service with the
    given $uuid: the service is always available or on the allow-list of
    its container.
  */
  sandbox-may-use_ gid/int uuid/string -> bool:
    if ALWAYS-AVAILABLE.contains uuid: return true
    lookup := container-of
    container := lookup ? lookup.call gid : null
    return container != null and container.may-use-service uuid

  // Every process needs service discovery, sandboxed ones included.
  accepts-untrusted-clients -> bool:
    return true

  handle index/int arguments/any --gid/int --client/int -> any:
    pid := pid --client=client
    if index == ServiceDiscoveryService.DISCOVER-INDEX:
      // Older clients don't send the opt-in for providers in sandboxes.
      untrusted-providers := arguments.size > 2 and arguments[2] == true
      return discover arguments[0] --wait=arguments[1] client --pid=pid --gid=gid
          --untrusted-providers=untrusted-providers
    if index == ServiceDiscoveryService.WATCH-INDEX:
      return watch pid arguments
    if index == ServiceDiscoveryService.LISTEN-INDEX:
      return listen pid arguments --gid=gid
    if index == ServiceDiscoveryService.UNLISTEN-INDEX:
      return unlisten pid arguments
    unreachable

  listen pid/int arguments/List --gid/int -> none:
    id := arguments[0]
    uuid := arguments[1]
    service-name := arguments[2]
    service-priority := arguments[5]
    service-tags := arguments[6]
    // Older clients don't send the opt-in for sandboxed clients.
    accepts-untrusted := arguments.size > 7 ? arguments[7] : false
    // Clients look at every discovered entry, so an entry with a value of
    // the wrong type (for example a tag that isn't a string) would make
    // the discovery of the service fail for all of them.
    if id is not int or uuid is not string or service-name is not string
        or arguments[3] is not int or arguments[4] is not int
        or service-priority is not int
        or (service-tags != null and service-tags is not List)
        or accepts-untrusted is not bool:
      throw "WRONG_OBJECT_TYPE"
    if service-tags and (service-tags.any: it is not string): throw "WRONG_OBJECT_TYPE"

    // A sandbox reaches the providers of the system process without the
    // send grant that discovery hands out, so the service list can't
    // protect them: the ones that serve sandboxes must be meant for every
    // sandbox.
    if accepts-untrusted and pid == Process.current.id and not ALWAYS-AVAILABLE.contains uuid:
      throw "a system service for sandboxes must be always available"

    check-running_ pid
    untrusted := is-untrusted_ pid
    if untrusted:
      // Providing services is a privilege: a sandbox could otherwise offer
      // services that trusted clients expect from trusted providers.
      lookup := container-of
      container := lookup ? lookup.call gid : null
      if not (container and container.may-provide-services): throw "SERVICE_REGISTRATION_DENIED"
      if uuid.size > MAX-UNTRUSTED-STRING-SIZE or service-name.size > MAX-UNTRUSTED-STRING-SIZE:
        throw "INVALID_ARGUMENT"
      if service-tags and (service-tags.size > MAX-UNTRUSTED-TAGS
          or (service-tags.any: it.size > MAX-UNTRUSTED-STRING-SIZE)):
        throw "INVALID_ARGUMENT"
      existing := services-by-pid_.get pid
      if existing and existing.size >= MAX-UNTRUSTED-SERVICES: throw "QUOTA_EXCEEDED"

    services := services-by-pid_.get pid --init=(: {:})
    if services.contains id: throw "Service id $id is already in use"

    if untrusted:
      // Sandboxed providers live in their own namespace: the tag puts them
      // there (see $is-visible_), so only trusted clients that opt in
      // discover them, and never instead of a trusted provider. Other
      // sandboxes don't discover them.
      service-priority = ServiceProvider.PRIORITY-UNPREFERRED-STRONGLY
      service-tags = service-tags ? (service-tags + [TAG-UNTRUSTED-PROVIDER]) : [TAG-UNTRUSTED-PROVIDER]
      accepts-untrusted = false
    service := DiscoverableService
        --pid=pid
        --id=id
        --uuid=uuid
        --name=service-name
        --major=arguments[3]
        --minor=arguments[4]
        --priority=service-priority
        --tags=service-tags
        --accepts-untrusted=accepts-untrusted
    services[id] = service

    // Register the service based on its uuid and sort the all services
    // with the same uuid by descending priority.
    uuids := services-by-uuid_.get uuid --init=(: [])
    uuids.add service
    uuids.sort --in-place: | a b | b.priority.compare-to a.priority

    // If anyone is waiting for this service, signal them.
    waiting_.get uuid --if-present=: | resources/List |
      resources.do: | resource/DiscoveryResource |
        if is-visible_ service --untrusted=resource.untrusted --untrusted-providers=resource.untrusted-providers --allowed=resource.allowed:
          if resource.untrusted:
            // The grant can fail (QUOTA_EXCEEDED: the client's set of
            // allowed targets is full). The client is notified all the
            // same: it discovers again (ServiceClient.open does), and that
            // discovery's own grant reports the error to it instead of
            // leaving it waiting for its timeout. One client's failure must
            // not stop the provider's registration either, so it is caught
            // here. (discovery-wait-grant-full-test.)
            catch: process-grant-send_ resource.pid service.pid
          resource.notify_ (array-of-services_ [service])

    // Register the process as a service manager and signal
    // anyone waiting for services to appear.
    service-managers_.get pid --init=(: {})

  unlisten pid/int id/int -> none:
    services := services-by-pid_.get pid
    if not services: return
    service := services.get id
    if not service: return
    services.remove id

    uuid := service.uuid
    uuids := services-by-uuid_.get uuid
    if uuids:
      uuids.remove service
      if uuids.is-empty: services-by-uuid_.remove uuid

    if not services.is-empty: return
    services-by-pid_.remove pid

  discover uuid/string --wait/bool client/int --pid/int --gid/int --untrusted-providers/bool -> List:
    services/List? := null
    resource-serialized := null
    untrusted := is-untrusted_ pid
    // A sandbox only discovers the services its container may use.
    allowed := not untrusted or (sandbox-may-use_ gid uuid)
    if wait:
      check-running_ pid
      if untrusted:
        if uuid.size > MAX-UNTRUSTED-STRING-SIZE: throw "INVALID_ARGUMENT"
        if (waiting-by-pid_.get pid --if-absent=: 0) >= MAX-UNTRUSTED-WAITING:
          throw "QUOTA_EXCEEDED"
      resource := DiscoveryResource uuid this client
          --pid=pid
          --untrusted=untrusted
          --untrusted-providers=untrusted-providers
          --allowed=allowed
      (waiting_.get uuid --init=: []).add resource
      resource-serialized = resource.serialize-for-rpc
    services = services-by-uuid_.get uuid
    if services:
      services = services.filter: | service/DiscoverableService |
        is-visible_ service --untrusted=untrusted --untrusted-providers=untrusted-providers --allowed=allowed
      if untrusted:
        // Discovery is how a sandboxed process gets the capability to send
        // messages to a provider: grant it for every discovered provider.
        services.do: | service/DiscoverableService |
          process-grant-send_ pid service.pid
      if services.is-empty: services = null
    return [array-of-services_ services, resource-serialized]

  /**
  Whether a client discovers the given $service.

  Providers tagged with $TAG-UNTRUSTED-PROVIDER (every provider in a
    sandbox) are only discovered by trusted clients that opt in to them
    ($untrusted-providers): plain selectors never get them, not even when
    no trusted provider of the service runs.

  Sandboxed ($untrusted) clients only discover providers that serve them
    (that accept sandboxed clients), and only if their container may use
    the service ($allowed, see $sandbox-may-use_). The providers in the
    system process are reachable without discovery (no send grant is
    needed for the system process), so the only ones that accept sandboxed
    clients are the ones every sandbox may use ($ALWAYS-AVAILABLE; see
    $listen).
    Other clients don't discover the system services that only exist for
    sandboxed clients.
  */
  static is-visible_ service/DiscoverableService --untrusted/bool --untrusted-providers/bool --allowed/bool -> bool:
    tags := service.tags
    if tags and tags.contains TAG-UNTRUSTED-PROVIDER:
      if untrusted or not untrusted-providers: return false
    in-system-process := service.pid == Process.current.id
    if untrusted: return allowed and service.accepts-untrusted
    return not (in-system-process and tags and tags.contains TAG-SANDBOX-ONLY)

  /**
  Whether the process $pid is sandboxed. A process that is gone has no
    policy (-1) and may have been a sandbox: it counts as one.
  */
  static is-untrusted_ pid/int -> bool:
    kind := process-policy_ pid
    return kind == ContainerService.POLICY-UNTRUSTED or kind < 0

  /**
  Throws if the process $pid is gone.

  A request that a process sent just before it ended is handled after it
    is gone, possibly after its termination cleanup ($on-process-stop) ran:
    what the request registers for it (a service, a pending discovery)
    would stay. While the process exists, its termination notice hasn't
    been sent (the VM removes the process first), so the cleanup comes
    after the registration: the caller must not yield between this check
    and the registration.
  */
  static check-running_ pid/int -> none:
    if (process-policy_ pid) < 0: throw "NO_SUCH_PROCESS"

  // TODO(kasper): Consider keeping the list of
  // services in a form that is ready to send
  // back without any transformations.
  static array-of-services_ services/List? -> Array_?:
    if not services: return null
    result := Array_ 7 * services.size
    index := 0
    services.do: | service/DiscoverableService |
      result[index++] = service.pid
      result[index++] = service.id
      result[index++] = service.name
      result[index++] = service.major
      result[index++] = service.minor
      result[index++] = service.priority
      result[index++] = service.tags
    return result

  watch pid/int target/any -> none:
    if target is not int or target < 0: throw "INVALID_ARGUMENT"
    if pid == target: return
    if is-untrusted_ pid:
      if not (process-grant-send_ pid (-1 - target)):
        throw "PERMISSION_DENIED"
    // A watch can arrive after the stop notification has already been handled.
    // Report that terminal state now rather than retaining an unwakeable watch.
    error := catch --unwind=(: it != "INVALID_ARGUMENT"):
      process-get-priority_ target
    if error:
      process-send_ pid SYSTEM-RPC-NOTIFY-TERMINATED_ target
      return
    (service-managers_.get pid --init=(: {})).add target

  admit-sandbox-output gid/int bytes/int -> bool:
    budget/SandboxOutputBudget_? := output-budgets_.get gid
    if not budget:
      if output-budgets_.size >= MAX-OUTPUT-BUDGET-GROUPS_: return false
      budget = SandboxOutputBudget_
      output-budgets_[gid] = budget
    dropped := budget.admit bytes
    if dropped < 0: return false
    if dropped > 0:
      write-on-stdout_ "[$dropped console messages from sandbox group $gid dropped]" true
    return true

  on-group-stop gid/int -> none:
    output-budgets_.remove gid

  on-process-stop pid/int -> none:
    service-managers_.remove pid
    services := services-by-pid_.get pid
    // Iterate over a copy of the values, so we can manipulate the
    // underlying map in the call to unlisten.
    if services: services.values.do: | service/DiscoverableService |
      unlisten service.pid service.id
    // Tell service managers about the termination.
    service-managers_.do: | manager/int processes/Set |
      if not processes.contains pid: continue.do
      processes.remove pid
      process-send_ manager SYSTEM-RPC-NOTIFY-TERMINATED_ pid

  discover uuid/string --wait/bool --untrusted-providers/bool=false -> List:
    unreachable  // <-- TODO(kasper): nasty

  listen id/int uuid/string -> none
      --name/string
      --major/int
      --minor/int
      --priority/int
      --tags/List
      --accepts-untrusted/bool=false:
    unreachable  // <-- TODO(kasper): nasty

  unlisten id/int -> none:
    unreachable  // <-- TODO(kasper): nasty

  watch target/int -> none:
    unreachable  // <-- TODO(kasper): nasty

/**
Per-container token bucket bounding console output (prints and repeated stack
  traces) from sandboxed groups so one noisy sandbox cannot starve a UART
  console or drown other containers' output.
*/
class SandboxOutputBudget_:
  static BURST-BYTES ::= 16 * 1024
  static REFILL-BYTES-PER-S ::= 4 * 1024

  tokens_/int := BURST-BYTES
  last-us_/int := Time.monotonic-us
  dropped_/int := 0

  /**
  Charges $bytes against the group's console budget.
  Returns `-1` when dropped (over budget), or the count of previously dropped
    messages (`>= 0`) when admitted.
  */
  admit bytes/int -> int:
    now := Time.monotonic-us
    elapsed-us := now - last-us_
    if elapsed-us > 0:
      added := (elapsed-us * REFILL-BYTES-PER-S) / 1_000_000
      if added > 0:
        tokens_ = min BURST-BYTES (tokens_ + added)
        last-us_ = now
    charge := max 1 bytes
    if tokens_ < charge:
      dropped_++
      return -1
    tokens_ -= charge
    previously-dropped := dropped_
    dropped_ = 0
    return previously-dropped

/**
A print service in the system process for sandboxed (untrusted) clients.

Sandboxed processes can't write to stdout themselves, so their $print
  goes through this service. It is only discovered by sandboxed clients;
  other processes keep printing directly.
*/
class SandboxPrintServiceProvider extends ServiceProvider implements PrintService ServiceHandler:
  static MAX-MESSAGE-SIZE ::= 4096
  manager_/SystemServiceManager

  constructor .manager_:
    super "system/print/sandbox" --major=0 --minor=1 --tags=[TAG-SANDBOX-ONLY]
    provides PrintService.SELECTOR --handler=this

  accepts-untrusted-clients -> bool:
    return true

  handle index/int arguments/any --gid/int --client/int -> any:
    if index == PrintService.PRINT-INDEX:
      if arguments is not string: throw "WRONG_OBJECT_TYPE"
      return print-sandboxed_ arguments --gid=gid
    unreachable

  /**
  Writes $message for the sandboxed group $gid, line by line: every line
    starts with "[sandbox $gid] " (also the lines after an embedded
    newline), and every control character but tab (C0, DEL, and C1 in its
    UTF-8 encoding), the Unicode line and paragraph separators and the
    bidirectional embeddings, overrides and isolates (see
    $is-console-control_), and every byte that isn't part of a valid UTF-8
    sequence is replaced by '?'. So a sandbox can neither make a line that
    looks like the system's or another container's nor move the cursor or
    change the terminal. A line longer than the terminal is wide still
    wraps without a prefix (the width is unknown here).

  The output is charged to the group's console budget as it is written,
    prefixes included, before anything is written: a message is written
    whole or not at all. Only one line is built at a time, so the memory
    the system process needs is bounded by $MAX-MESSAGE-SIZE, however many
    lines the message has.
  */
  static write-console_ message/string --gid/int --manager/SystemServiceManager? -> none:
    prefix := "[sandbox $gid] "
    size := message.size
    lines := 1
    for i := 0; i < size; i++:
      if (message.at --raw i) == '\n': lines++
    // The sanitized lines are at most as long as the raw ones.
    if manager and not (manager.admit-sandbox-output gid (size + lines * (prefix.size + 1))): return
    start := 0
    while start <= size:
      end := start
      while end < size and (message.at --raw end) != '\n': end++
      write-on-stdout_ (console-line_ message start end --prefix=prefix) true
      start = end + 1

  /** The bytes $from..$to of $message as a console line after $prefix. */
  static console-line_ message/string from/int to/int --prefix/string -> string:
    line := ByteArray prefix.size + (to - from)
    line.replace 0 prefix
    n := prefix.size
    i := from
    while i < to:
      length := utf-8-length_ message i to
      if length == 0:
        // A byte that isn't valid UTF-8.
        line[n++] = '?'
        i++
      else if is-console-control_ message i length:
        line[n++] = '?'
        i += length
      else:
        length.repeat: line[n++] = message.at --raw i + it
        i += length
    return line[..n].to-string

  /**
  Whether the valid UTF-8 sequence of $length bytes at $i in $message
    encodes a character that the console must not get from a sandbox: a
    control character other than tab (C0, DEL, C1: U+0080..U+009F), a line
    or paragraph separator (U+2028, U+2029: line breaks in some log
    viewers), or a bidirectional embedding, override or isolate
    (U+202A..U+202E, U+2066..U+2069: they reorder the text after them in
    viewers that apply the bidirectional algorithm).
  */
  static is-console-control_ message/string i/int length/int -> bool:
    b := message.at --raw i
    if length == 1: return (b < 0x20 and b != '\t') or b == 0x7f
    second := message.at --raw i + 1
    if length == 2: return b == 0xc2 and second < 0xa0
    if length != 3 or b != 0xe2: return false
    third := message.at --raw i + 2
    return (second == 0x80 and 0xa8 <= third <= 0xae) or (second == 0x81 and 0xa6 <= third <= 0xa9)

  /**
  The length of the valid UTF-8 sequence at $i (before $to) in $message, or
    0 if it isn't one.
  */
  static utf-8-length_ message/string i/int to/int -> int:
    b := message.at --raw i
    if b < 0x80: return 1
    length := 0
    low := 0x80
    high := 0xbf
    if 0xc2 <= b <= 0xdf:
      length = 2
    else if 0xe0 <= b <= 0xef:
      length = 3
      if b == 0xe0: low = 0xa0  // Overlong.
      if b == 0xed: high = 0x9f  // Surrogates.
    else if 0xf0 <= b <= 0xf4:
      length = 4
      if b == 0xf0: low = 0x90  // Overlong.
      if b == 0xf4: high = 0x8f  // Above U+10FFFF.
    else:
      return 0
    if i + length > to: return 0
    second := message.at --raw i + 1
    if not (low <= second <= high): return 0
    for j := 2; j < length; j++:
      if (message.at --raw i + j) & 0xc0 != 0x80: return 0
    return length

  print-sandboxed_ message/string --gid/int -> none:
    if message.size > MAX-MESSAGE-SIZE:
      // Cut at a character boundary. UTF-8 continuation bytes are
      // 0b10xx_xxxx.
      end := MAX-MESSAGE-SIZE
      while end > 0 and (message.at --raw end) & 0xc0 == 0x80: end--
      message = message[..end] + "..."
    write-console_ message --gid=gid --manager=manager_

  print message/string -> none:
    print-sandboxed_ message --gid=0

/**
Checks the services list of a launch policy (see
  $ContainerService.POLICY-SERVICES-INDEX): $ContainerService.ALL-SERVICES
  or a list of at most
  $ContainerService.MAX-POLICY-SERVICES non-empty strings of at most
  $ContainerService.MAX-POLICY-SERVICE-SIZE bytes. The list is kept in the
  system process for as long as the container lives.
*/
validate-service-list_ services/any -> none:
  if services == ContainerService.ALL-SERVICES: return
  if services is not List: throw "WRONG_OBJECT_TYPE"
  if services.size > ContainerService.MAX-POLICY-SERVICES: throw "INVALID_ARGUMENT"
  services.do: | uuid |
    if uuid is not string: throw "WRONG_OBJECT_TYPE"
    if uuid.is-empty or uuid.size > ContainerService.MAX-POLICY-SERVICE-SIZE:
      throw "INVALID_ARGUMENT"

/**
Returns the policy kind of the process with the given $pid, or -1 if
  there is no such process.
*/
process-policy_ pid/int -> int:
  #primitive.core.process-policy

/**
Allows the process with the given $pid to send messages to $target, if the
  policy of $pid restricts messaging. Only the system process may call this.

Throws QUOTA_EXCEEDED if the allowed-target set of the process' group is
  full.
*/
process-grant-send_ pid/int target/int -> bool:
  #primitive.core.process-grant-send
