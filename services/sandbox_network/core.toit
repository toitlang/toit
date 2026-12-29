// Copyright (C) 2026 Toit contributors.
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

/**
The part of the sandbox network provider (experimental) that both
  variants share: connections that are made, read and written in the
  background, so that no request of a sandbox waits for the network in one
  of the provider's RPC tasks; the limits of the clients' containers; the
  clients' root certificates.

The provider is a trusted container (see main.toit). Its network policy
  is its own configuration and applies to every client whose image has no
  policy of its own (the policies by image id). A policy's connection limit
  is per client container (group); its rates and budgets (attempts per
  minute, bytes per second, bytes per day) are per image, shared by the
  image's containers and kept while the provider runs. It learns the
  group id of every request from the VM (the `--gid` of a service call,
  which the sender can't choose; group ids are not reused during a boot)
  and asks the system process for the image of that group (see
  `ContainerIdentity` in the system.containers library): a group id is a
  per-boot counter in load order, so it can't name a container in a
  configuration.

A connection is a notifiable service resource: it is closed (and its
  socket with it) when the client closes it, closes its service client, or
  ends (stopped, killed or evicted), through the services framework, which
  watches the client's process.

Bounds per connection (see $Profile): the read buffers ($Profile.read-buffers
  chunks of $Profile.chunk-size: one being filled, one handed out and not
  yet acknowledged), the chunk the client wrote and that isn't written yet
  (at most $CHUNK-SIZE), three tasks, the socket (and with TLS, the TLS
  session). A connection gives its socket, its buffers and its place in the
  limits back as soon as it has ended in both directions or failed, without
  waiting for the client's close (which a client short of memory can lose).
  Per container: the policy's connection limit. In total:
  $Profile.max-connections connections and one TLS handshake at a time;
  these bounds stay with every policy, also "all". A new connection is
  refused (NETWORK_QUOTA_EXCEEDED) while the device has less free memory
  than $Profile.min-free, a new TLS connection while it has less than
  $Profile.tls-min-free (checked again right before its handshake, when it
  may have waited for another one): a handshake needs memory outside the
  provider's heap (mbedTLS).

The provider opens the network (net.open) for the first connection,
  opens it again when it was closed (the WiFi was lost, or closed), and
  closes it when it had no connection for $Profile.idle-close-ms, so that
  the WiFi can power down when nothing else uses it.
*/

import monitor
import net
import system
import tls
import rpc.broker
import uuid
import system.containers show ContainerIdentityCache
import system.services show ServiceProvider ServiceHandler ServiceResource
import system.api.sandbox-network show CHUNK-SIZE STATE-CONNECTING STATE-OPEN
    STATE-INDEX READ-INDEX WRITE-INDEX CLOSE-WRITE-INDEX ADD-ROOT-INDEX STATS-INDEX
    root-bytes

import .policy
import .roots

/**
The bounds of the provider: "normal" for devices with memory to spare,
  "small" for devices with little heap, such as a classic ESP32 without
  SPIRAM (opentoit-sandbox-artifacts/net-device-fixes has the
  measurements).
*/
class Profile:
  name/string
  /** Connections of all clients together. */
  max-connections/int
  /** The size of the chunks the provider reads and hands to the clients. */
  chunk-size/int
  /**
  Read buffers per connection: 2 reads ahead while the client hasn't
    acknowledged the previous chunk, 1 waits for the acknowledgment (the
    socket's receive window still buffers).
  */
  read-buffers/int
  /**
  The free memory of the system (`system.process-stats`) below which new
    connections are refused; 0 for no check.
  */
  min-free/int
  /**
  The free memory of the system below which new TLS connections are
    refused (NETWORK_QUOTA_EXCEEDED), checked when the connection is opened
    and again right before its handshake; 0 for no check beyond $min-free.
    A handshake takes memory outside the provider's heap (mbedTLS: on a
    classic ESP32 about 13 KB of its own and 9 KB of record buffers, for
    less than a second), which no heap quota bounds.
  */
  tls-min-free/int
  /** How long the network stays open without connections; 0: forever. */
  idle-close-ms/int
  /** The heap quota the provider sets on itself; 0: none. */
  heap/int
  /**
  Whether the provider opens the network before it offers its services, so
    that the WiFi comes up before sandboxes use the provider (and before
    the provider holds memory for them).
  */
  open-first/bool

  constructor --.name --.max-connections --.chunk-size --.read-buffers --.min-free --.tls-min-free
      --.idle-close-ms --.heap --.open-first:

  static NORMAL ::= Profile --name="normal"
      --max-connections=8
      --chunk-size=CHUNK-SIZE
      --read-buffers=2
      --min-free=32 * 1024
      --tls-min-free=48 * 1024
      --idle-close-ms=30_000
      --heap=0
      --open-first=false

  static SMALL ::= Profile --name="small"
      --max-connections=2
      --chunk-size=1024
      --read-buffers=1
      --min-free=20 * 1024
      --tls-min-free=32 * 1024
      --idle-close-ms=30_000
      --heap=24 * 1024
      --open-first=true

  /**
  The system's free memory at the provider's start below which the small
    profile is the default: a classic ESP32 has about 110 KB free before
    the WiFi starts, chips with SPIRAM megabytes.
  */
  static SMALL-DEVICE-FREE ::= 192 * 1024

  /**
  The profile for the given configuration $value: "small", "normal", or
    null for the default by the device's free memory ($free).
  */
  static select value/any --free/int -> Profile:
    if value == "small": return SMALL
    if value == "normal": return NORMAL
    if value != null: throw "INVALID_ARGUMENT"
    return free < SMALL-DEVICE-FREE ? SMALL : NORMAL

  /**
  A copy with the values of the configuration map $settings changed (the
    keys "max-connections", "chunk-size", "read-buffers", "min-free", "tls-min-free",
    "idle-close-ms", "heap", "open-first"). Throws INVALID_ARGUMENT.
  */
  with-settings settings/Map -> Profile:
    settings.do: | key value |
      if key == "open-first":
        if value is not bool: throw "INVALID_ARGUMENT"
      else if not SETTINGS_.contains key:
        throw "INVALID_ARGUMENT"
      else if value is not int or value < (SETTINGS_[key] as List)[0]
          or value > (SETTINGS_[key] as List)[1]:
        throw "INVALID_ARGUMENT"
    return with
        --max-connections=settings.get "max-connections"
        --chunk-size=settings.get "chunk-size"
        --read-buffers=settings.get "read-buffers"
        --min-free=settings.get "min-free"
        --tls-min-free=settings.get "tls-min-free"
        --idle-close-ms=settings.get "idle-close-ms"
        --heap=settings.get "heap"
        --open-first=settings.get "open-first"

  // The integer settings and their ranges.
  static SETTINGS_ ::= {
    "max-connections": [1, 8],
    "chunk-size": [256, CHUNK-SIZE],
    "read-buffers": [1, 2],
    "min-free": [0, 1 << 30],
    "tls-min-free": [0, 1 << 30],
    "idle-close-ms": [0, 1 << 30],
    "heap": [0, 1 << 30],
  }

  stringify -> string:
    return "$name: $max-connections connections, chunks of $chunk-size, $read-buffers read buffers, min-free $min-free, tls-min-free $tls-min-free, idle-close $idle-close-ms ms, heap $heap, open-first $open-first"

  /** A copy with the given values changed. */
  with --max-connections/int?=null --chunk-size/int?=null --read-buffers/int?=null
      --min-free/int?=null --tls-min-free/int?=null --idle-close-ms/int?=null --heap/int?=null
      --open-first/bool?=null -> Profile:
    return Profile --name=name
        --max-connections=(max-connections or this.max-connections)
        --chunk-size=(chunk-size or this.chunk-size)
        --read-buffers=(read-buffers or this.read-buffers)
        --min-free=(min-free or this.min-free)
        --tls-min-free=(tls-min-free or this.tls-min-free)
        --idle-close-ms=(idle-close-ms or this.idle-close-ms)
        --heap=(heap or this.heap)
        --open-first=(open-first == null ? this.open-first : open-first)

/** The system's free memory, as `system.process-stats` reports it. */
system-free-memory -> int:
  return (system.process-stats)[system.STATS-INDEX-SYSTEM-FREE-MEMORY]

/** What the services of both variants share. */
class SandboxNetworkCore:
  /** Containers whose policy is kept when they have no connection. */
  static MAX-CACHED-GRANTS ::= 32
  static MAX-BUDGETS ::= 32
  static CONNECT-TIMEOUT-MS ::= 10_000
  static HANDSHAKE-TIMEOUT-MS ::= 15_000

  profile/Profile
  open-network_/Lambda
  free-memory_/Lambda
  network_/net.Interface? := null
  network-opens/int := 0   // For tests and measurements.
  network-closes/int := 0  // Closed by the provider when idle.
  tls-refusals/int := 0    // TLS connections refused for memory.
  idle-task_/Task? := null
  connections_/int := 0
  // TLS handshakes need the most memory, so they take turns.
  handshakes_ ::= monitor.Semaphore --count=1
  // The grants by group id (false for a group without a policy), most
  // recently used last. A grant holds the parsed policy of the group's
  // image and the group's open connections (the connection limit is per
  // running container), so it stays while the group has connections.
  grants_/Map ::= {:}
  // The rates and budgets of the policies (attempts per minute, bytes per
  // second, bytes per day) by image id, most recently used last: shared by
  // the containers of an image, so a restarted container doesn't get fresh
  // ones. At most $MAX-BUDGETS; beyond, the least recently used image's
  // start again.
  budgets_/Map ::= {:}
  // The image id of every group in $grants_.
  grant-ids_/Map ::= {:}
  // Policy overrides by image id; the others get the default policy.
  policy-overrides_/Map ::= {:}
  // Returns the network policy of an image id (see `network-policy-list`).
  policy-lookup_/Lambda := :: null
  // Maps the group id of a request to the identity of its container.
  identities_/ContainerIdentityCache

  roots ::= RootStore
  client-roots_/Map ::= {:}  // Map<int, ClientRoots>, by client id.
  // Shared firmware root certificates (used when a client brings none).
  default-roots_/List := []
  // Callbacks returning true when an idle pooled socket was evicted to free
  // a connection slot or memory.
  idle-evictors_/List ::= []

  /**
  Creates the core with the default network $policy (in the form of
    `network-policy-list`; null: no network), optional per-container
    $policies (map of image id, a string, to policy; see `ContainerIdentity`
    in the system.containers library), an optional $policy-lookup lambda
    (`image id -> policy`), and optional firmware $default-roots (list of
    $tls.RootCertificate, DER or PEM bytes/strings). Throws if any policy
    is malformed.

  The $open-network lambda opens the network interface (tests give a fake
    one); $free-memory returns the system's free memory; $identity-lookup
    maps a group id to the identity of its container (default: the system
    process).
  */
  constructor --policy/any
      --policies/Map?=null
      --policy-lookup/Lambda?=null
      --identity-lookup/Lambda?=null
      --default-roots/List=[]
      --.profile/Profile=Profile.NORMAL
      --open-network/Lambda=(:: net.open)
      --free-memory/Lambda=(:: system-free-memory):
    open-network_ = open-network
    free-memory_ = free-memory
    identities_ = ContainerIdentityCache --lookup=identity-lookup
    if policy != null: NetworkGrant policy  // Check it now.
    if policies:
      policies.do: | id p |
        if p != null: NetworkGrant p
        policy-overrides_[check-id_ id] = p
    if policy-lookup:
      policy-lookup_ = policy-lookup
    else:
      policy-lookup_ = :: | id |
        if policy-overrides_.contains id: policy-overrides_[id]
        else: policy
    default-roots_ = default-roots.map: | r |
      roots.acquire (ClientRoots.to-der_ (root-bytes r))

  /**
  Sets or replaces the network policy for the image with the given $id.
    Applies to new connections; open ones stay.
  */
  set-policy id/string policy/any -> none:
    if policy != null: NetworkGrant policy
    id = check-id_ id
    policy-overrides_[id] = policy
    forget-grants_ id

  /** Removes the policy override for the image with the given $id. */
  clear-policy id/string -> none:
    id = check-id_ id
    policy-overrides_.remove id
    forget-grants_ id

  // Drops the cached grants of the groups of the image $id: their next
  // connection gets the image's current policy (the image's budget stays).
  forget-grants_ id/string -> none:
    gids := []
    grant-ids_.do: | gid image-id | if image-id == id: gids.add gid
    gids.do: | gid |
      grants_.remove gid
      grant-ids_.remove gid

  /** The image id, in its canonical form; throws INVALID_ARGUMENT for anything else. */
  static check-id_ id -> string:
    if id is not string: throw "INVALID_ARGUMENT"
    parsed := null
    catch: parsed = uuid.Uuid.parse id
    if not parsed: throw "INVALID_ARGUMENT"
    return parsed.stringify

  /** Registers a callback (`-> bool`) that evicts one idle pooled socket. */
  register-idle-evictor evictor/Lambda -> none:
    idle-evictors_.add evictor

  evict-idle_ -> bool:
    idle-evictors_.do: | evictor/Lambda |
      if evictor.call: return true
    return false

  /**
  The network policy of the image of the container of $gid, with the
    connections of the group and the rates and budgets of the image; throws
    NETWORK_DENIED if there is no policy or no such container runs.
  */
  grant gid/int -> NetworkGrant:
    result := grants_.get gid
    if result != null:
      // Most recently used last.
      grants_.remove gid
      grants_[gid] = result
    else:
      id/string? := null
      catch: id = (identities_.get gid).stringify
      if not id: throw "NETWORK_DENIED"
      policy := policy-lookup_.call id
      result = false
      if policy != null:
        catch: result = NetworkGrant policy --budget=(budget-for_ id)
      evict-grants_
      grants_[gid] = result
      grant-ids_[gid] = id
    if result is not NetworkGrant: throw "NETWORK_DENIED"
    return result

  budget-for_ id/string -> NetworkBudget:
    budget := budgets_.get id
    if budget:
      budgets_.remove id
    else:
      if budgets_.size >= MAX-BUDGETS: budgets_.remove budgets_.first
      budget = NetworkBudget
    budgets_[id] = budget
    return budget

  evict-grants_ -> none:
    if grants_.size < MAX-CACHED-GRANTS: return
    victim := null
    grants_.do: | gid grant |
      if not victim and (grant is not NetworkGrant or grant.connections == 0): victim = gid
    if victim != null:
      grants_.remove victim
      grant-ids_.remove victim

  /** The roots of the client with the given id. */
  roots-of client/int -> ClientRoots:
    return client-roots_.get client --init=: ClientRoots roots

  client-closed client/int -> none:
    client-roots_.get client --if-present=: | r/ClientRoots |
      r.release
      client-roots_.remove client

  /**
  The network, opened when it isn't open (the first connection, or after
    it was closed: by the provider when idle, or by the network service when
    the WiFi was lost). Throws CONNECT_FAILED if it can't be opened.
  */
  network -> net.Interface:
    current := network_
    if current and not current.is-closed: return current
    network_ = null
    if current: catch: current.close
    exception := catch: current = open-network_.call
    if exception:
      catch: print_ "[sandbox network: can't open the network: $exception]"
      throw "CONNECT_FAILED"
    network-opens++
    network_ = current
    return current

  /** Whether the provider holds an open network (for tests). */
  network-is-open -> bool:
    return network_ != null and not network_.is-closed

  /**
  Closes the network after $Profile.idle-close-ms without connections,
    unless a connection is opened before.
  */
  schedule-idle-close -> none:
    if profile.idle-close-ms == 0 or idle-task_ or not network_: return
    idle-task_ = task --background::
      try:
        sleep --ms=profile.idle-close-ms
        if connections_ == 0 and network_:
          network := network_
          network_ = null
          network-closes++
          catch: network.close
      finally:
        if idle-task_ == Task.current: idle-task_ = null

  cancel-idle-close_ -> none:
    task := idle-task_
    idle-task_ = null
    if task and task != Task.current: task.cancel

  /**
  Resolves $host (or parses it, if it is an IPv4 address) and returns the
    first address the $grant allows at $port. Throws CONNECT_FAILED,
    whether the name can't be resolved or resolves to addresses that are
    not allowed: the sandbox doesn't learn which internal names exist. An
    address the client gave that isn't allowed is NETWORK_DENIED.
  */
  resolve host/string port/int grant/NetworkGrant -> net.IpAddress:
    literal := parse-ipv4 host
    if literal:
      if not grant.address-allowed literal port: throw "NETWORK_DENIED"
      return net.IpAddress literal
    candidates/List? := null
    catch: candidates = network.resolve host
    if not candidates: throw "CONNECT_FAILED"
    candidates.do: | address/net.IpAddress |
      if grant.address-allowed address.to-byte-array port: return address
    throw "CONNECT_FAILED"

  /**
  Takes a connection from the limits: the $grant's, the profile's total,
    and the device's free memory (for a $tls connection
    $Profile.tls-min-free). Evicts idle pooled sockets before refusing
    with NETWORK_QUOTA_EXCEEDED.
  */
  open-connection grant/NetworkGrant --tls/bool=false -> none:
    while true:
      exception := catch:
        if connections_ >= profile.max-connections: throw "NETWORK_QUOTA_EXCEEDED"
        if profile.min-free > 0 and free-memory_.call < profile.min-free:
          throw "NETWORK_QUOTA_EXCEEDED"
        if tls: check-tls-memory
        grant.open-connection
        connections_++
        cancel-idle-close_
        return
      if exception == "NETWORK_QUOTA_EXCEEDED" and evict-idle_: continue
      throw exception

  /**
  Throws NETWORK_QUOTA_EXCEEDED if the device has less free memory than a
    TLS handshake needs ($Profile.tls-min-free), after a collection of the
    provider's own heap (its free pages go back to the system).
  */
  check-tls-memory -> none:
    if profile.tls-min-free == 0 or free-memory_.call >= profile.tls-min-free: return
    system.process-stats --gc
    if free-memory_.call < profile.tls-min-free:
      tls-refusals++
      throw "NETWORK_QUOTA_EXCEEDED"

  close-connection grant/NetworkGrant -> none:
    connections_--
    grant.close-connection
    if connections_ == 0: schedule-idle-close

  /**
  Runs $block (a TLS handshake) when no other handshake runs and the device
    has the free memory for it (see $check-tls-memory; it may have changed
    while the handshake waited for another one).
  */
  handshake [block] -> none:
    handshakes_.down
    try:
      check-tls-memory
      with-timeout --ms=HANDSHAKE-TIMEOUT-MS block
    finally:
      handshakes_.up

  /**
  The roots a TLS connection of $client may verify with: the client's roots
    with the given $ids (all if null), falling back to the provider's
    firmware $default-roots_ when the client registered none and $ids is
    null, restricted to the ones the policy pins for the destination.
    Throws NETWORK_DENIED if the policy requires a pin and no rule for the
    destination has one, and TLS_NO_ROOTS if neither the client nor the
    provider supplies a root. Nothing is connected in either case.
  */
  tls-roots client/int ids/List? grant/NetworkGrant host/string port/int --path/string? -> List:
    pins := grant.pins-for host port --path=path
    if pins and pins.is-empty: throw "NETWORK_DENIED"
    selected := (roots-of client).select ids
    if selected.is-empty and ids == null and not default-roots_.is-empty:
      selected = default-roots_
    if selected.is-empty: throw "TLS_NO_ROOTS"
    if not pins: return selected
    return selected.filter: | entry/RootEntry | pins.contains entry.hash

  /**
  The roots' stats, the TLS connections refused for memory, the times the
    network was opened and closed when idle, the provider's heap (allocated
    and reserved bytes), and (last) the open connections.
  */
  stats -> List:
    heap := system.process-stats --gc
    return roots.stats + [
      tls-refusals,
      network-opens,
      network-closes,
      heap[system.STATS-INDEX-ALLOCATED-MEMORY],
      heap[system.STATS-INDEX-RESERVED-MEMORY],
      connections_,
    ]

/**
A stream to a destination, made and transferred by tasks of the provider.
  Subclasses frame the data (HTTP).

The data from the destination is read into a buffer of the profile's chunk
  size and handed to the client from there (a copy: sending a large byte
  array hands its storage to the receiver). The chunk handed out stays
  until the client's next read acknowledges it; its buffer is then filled
  again. With two read buffers the next chunk is read while the client
  hasn't acknowledged the previous one; with one, the reader waits (the
  socket's receive window still buffers).
*/
class SandboxConnection extends ServiceResource:
  core/SandboxNetworkCore
  grant/NetworkGrant
  host/string
  port/int
  use-tls/bool
  roots_/List                  // The RootEntry objects for TLS.
  chunk-size_/int
  read-buffers_/int

  socket_ := null              // A tcp.Socket or tls.Socket.
  reused-socket_/bool := false
  connected_/bool := false
  error_/string? := null
  closed_/bool := false
  released_/bool := false      // The connection was given back (see $release_).
  in_/ByteArray? := null       // The buffer being filled, not yet taken by the client.
  in-size_/int := 0            // The bytes in $in_.
  unacked_/ByteArray? := null  // The buffer of the chunk handed out, not yet acknowledged.
  unacked-size_/int := 0
  spare_/ByteArray? := null    // An acknowledged buffer, to be filled again.
  acked_/int := 0              // Bytes the client acknowledged receiving.
  accepted_/int := 0           // Bytes taken from the client.
  in-ended_/bool := false
  end-delivered_/bool := false // The client read the end of the data.
  out_/ByteArray? := null      // Taken from the client, not yet written.
  out-closing_/bool := false
  out-done_/bool := false      // The writer finished the data.
  client-waits_/bool := false  // The client waits for a notification.
  signal_ ::= monitor.Signal   // Changes for the tasks.
  deadline-task_/Task? := null
  used_/bool := false          // The client called the stream.
  created-us_/int ::= Time.monotonic-us

  /**
  Whether the client never used this stream, although it was opened
    $ORPHAN-MS ms ago: its handle was lost (see
    $SandboxNetworkProvider.open-stream_).
  */
  is-orphan -> bool:
    return not used_ and Time.monotonic-us - created-us_ > ORPHAN-MS * 1000

  static ORPHAN-MS ::= 2_000

  /**
  Starts connecting. The caller checked the destination with
    $NetworkGrant.allows and took the connection from the limits (see
    $SandboxNetworkProvider.open-stream_).
  */
  constructor provider/ServiceProvider client/int .core .grant .host .port .use-tls
      --roots/List=[]
      --deadline-ms/int?=null:
    roots_ = roots
    chunk-size_ = core.profile.chunk-size
    read-buffers_ = core.profile.read-buffers
    super provider client --notifiable
    // The tasks end by themselves when the stream closes (the socket's
    // close ends a read or write; a connect in progress finishes and sees
    // that the stream closed): canceling a connect would leave its socket
    // open in the TCP module.
    task --background:: run_
    if deadline-ms:
      deadline-task_ = (task --background::
        sleep --ms=deadline-ms
        fail_ "TIMEOUT")

  run_ -> none:
    raw := null
    try:
      run-connection_: raw = it
    finally:
      // Closed or released (and this task canceled) while connecting: the
      // socket may not have reached $socket_.
      if (closed_ or released_) and raw: catch: raw.close

  take-pooled-socket_ -> any:
    return null

  retry-pooled-sync_ -> bool:
    return false

  can-retry-after-error_ -> bool:
    return false

  on-socket-retry_ -> none:

  recycle-socket_ -> bool:
    return false

  run-connection_ [connected] -> none:
    exception := catch:
      pooled := take-pooled-socket_
      if pooled:
        socket_ = pooled
        reused-socket_ = true
        connected_ = true
        changed_
        if closed_ or released_: return
        if retry-pooled-sync_:
          retry-err := catch:
            write-head_
            reader_
          if not retry-err:
            wait-empty-writer_
            return
          if not can-retry-after-error_ or closed_ or released_:
            throw retry-err
          close-socket_
          reused-socket_ = false
          on-socket-retry_
        else:
          task --background:: writer_
          reader_
          return
      // Without a root the verification can't succeed (the provider has
      // none of its own).
      if use-tls and roots_.is-empty: throw "TLS_FAILED"
      if use-tls: core.check-tls-memory
      address := core.resolve host port grant
      if closed_ or released_: return
      raw := null
      connect-error := catch:
        with-timeout --ms=SandboxNetworkCore.CONNECT-TIMEOUT-MS:
          raw = core.network.tcp-connect (net.SocketAddress address port)
          connected.call raw
      if connect-error: throw "CONNECT_FAILED"
      // Closed while connecting: $run_ closes the socket.
      if closed_ or released_: return
      // The client's writes are chunks already; don't delay them.
      raw.no-delay = true
      socket_ = raw
      if use-tls:
        certificates := roots_.map: | entry/RootEntry | entry.parsed
        secure := tls.Socket.client raw --server-name=host --root-certificates=certificates
        socket_ = secure
        handshake-error := catch: core.handshake: secure.handshake
        if handshake-error:
          // Refused for memory: the client may try again later.
          if handshake-error == "NETWORK_QUOTA_EXCEEDED": throw handshake-error
          // The reason is for the console, not for the sandbox (one line per
          // connection attempt, as for other failures).
          catch: print_ "[sandbox network: $host:$port: TLS handshake failed: $("$handshake-error".replace --all "\n" " / ")]"
          throw "TLS_FAILED"
        // The handshake's garbage goes back to the system at once: on a small
        // device the client's heap can only grow while the system has more
        // than the sandboxes' growth mark free.
        if core.profile.heap > 0: system.process-stats --gc
      connected_ = true
      changed_
      if closed_ or released_: return
      task --background:: writer_
      reader_
    if exception: fail_ exception

  // Waits for the client's close-write on a zero-body request whose head
  // was already written synchronously on a reused keep-alive socket.
  wait-empty-writer_ -> none:
    signal_.wait: out-closing_ or closed_ or released_
    if closed_ or released_: return
    out-done_ = true
    release-if-done_

  // Writes what the client gives (framed by $write-data_).
  writer_ -> none:
    exception := catch:
      write-head_
      while true:
        signal_.wait: out_ != null or out-closing_ or closed_ or released_
        if closed_ or released_: return
        data := out_
        if not data:
          finish-data_
          out-done_ = true
          release-if-done_
          return
        throttle_ data.size
        write-data_ data
        out_ = null
        changed_
    if exception: fail_ exception

  /** Reads from the socket and hands the data to the client ($deliver_). */
  reader_ -> none:
    while true:
      room := wait-room_
      if room == 0: return
      data := socket_.in.read --max-size=room
      if not data:
        end_
        return
      deliver_ data

  /**
  Waits until a buffer has room and returns how much (0 if the stream
    closed or was released).
  */
  wait-room_ -> int:
    while true:
      signal_.wait: closed_ or released_ or (room_ > 0)
      if closed_ or released_: return 0
      // The client can take the buffer between the wait and here.
      room := room_
      if room > 0: return room

  // The room in the buffer being filled, or in a new one.
  room_ -> int:
    if in_: return chunk-size_ - in-size_
    // With one buffer, the chunk handed out must be acknowledged first.
    if unacked_ and read-buffers_ == 1: return 0
    return chunk-size_

  /**
  Hands $data (at most what $wait-room_ returned) to the client: appended
    to the buffer the client hasn't taken yet, so a client that is slower
    than the network takes full chunks.
  */
  deliver_ data/ByteArray -> none:
    throttle_ data.size
    signal_.wait: closed_ or released_ or (room_ >= data.size)
    if closed_ or released_: return
    if not in_:
      in_ = spare_ or (ByteArray chunk-size_)
      spare_ = null
      in-size_ = 0
    in_.replace in-size_ data
    in-size_ += data.size
    changed_

  /** Ends the data for the client. */
  end_ -> none:
    in-ended_ = true
    changed_

  throttle_ size/int -> none:
    delay := grant.take-bytes size
    if delay > 0: sleep --ms=delay

  write-head_ -> none:
  write-data_ data/ByteArray -> none:
    socket_.out.write data
  finish-data_ -> none:
    socket_.out.close

  /** Notifies the client if it waits for a change. */
  changed_ -> none:
    signal_.raise
    if client-waits_ and not is-closed:
      client-waits_ = false
      catch: notify_ 1

  /**
  Fails the stream with an error for the client: one of the short errors
    of the services, any other exception becomes CONNECTION_FAILED (after
    the connection was made) or CONNECT_FAILED. The connection is given
    back at once ($release_).
  */
  fail_ exception -> none:
    if error_ or closed_ or released_: return
    if exception == DEADLINE-EXCEEDED-ERROR: exception = "TIMEOUT"
    if not KNOWN-ERRORS_.contains exception:
      // The details are for the console, not for the sandbox. A sandbox
      // causes at most one line per connection attempt.
      catch: print_ "[sandbox network: $host:$port: $exception]"
      exception = connected_ ? "CONNECTION_FAILED" : "CONNECT_FAILED"
    error_ = exception
    unacked_ = null
    release_
    changed_

  static KNOWN-ERRORS_ ::= {
    "NETWORK_DENIED", "NETWORK_QUOTA_EXCEEDED", "CONNECT_FAILED", "TLS_FAILED",
    "TIMEOUT", "CONNECTION_FAILED", "RESPONSE_TOO_LARGE", "HTTP_PROTOCOL_ERROR",
    "INVALID_ARGUMENT", "TLS_NO_ROOTS",
  }

  close-socket_ -> none:
    socket := socket_
    socket_ = null
    if socket: catch: socket.close

  /**
  Gives the connection back before the client closes it, when the stream
    ended in both directions (the client read the end and the writer
    finished) or failed: the socket, the buffers and the connection's place
    in the limits. The resource stays until the client closes it (or its
    session ends), so that a repeated read still gets the end of the stream
    or the error. A client that is short of memory can lose its close; this
    way it loses only the resource's entry, not a connection.
  */
  release_ -> none:
    if released_ or closed_: return
    released_ = true
    signal_.raise
    recycled := recycle-socket_
    if recycled:
      socket_ = null
    else:
      close-socket_
    in_ = null
    spare_ = null
    out_ = null
    if deadline-task_ and deadline-task_ != Task.current: deadline-task_.cancel
    deadline-task_ = null
    if not recycled:
      core.close-connection grant

  release-if-done_ -> none:
    if end-delivered_ and out-done_: release_

  on-closed -> none:
    if closed_: return
    release_
    closed_ = true
    unacked_ = null
    signal_.raise

  // The stream calls of the clients.

  state -> int:
    if error_: throw error_
    if connected_: return STATE-OPEN
    client-waits_ = true
    return STATE-CONNECTING

  /**
  Returns the next chunk for a client that has received $received bytes.

  A reply can be lost (refused by the client's full mailbox; the client
    gets QUOTA_EXCEEDED instead), so the chunk handed out stays until the
    next read acknowledges it, and a read that doesn't is answered with
    the same chunk again.

  A failed stream answers every read with its error: $fail_ drops the
    buffers, the chunk handed out included, so the client's count of what
    it received can't be checked against them any more (it got
    INVALID_ARGUMENT for the read that acknowledged that chunk).
  */
  read received/int -> any:
    if error_: throw error_
    if unacked_:
      if received == acked_: return unacked_.copy 0 unacked-size_
      if received != acked_ + unacked-size_: throw "INVALID_ARGUMENT"
      // Acknowledged: the buffer can be filled again.
      if not released_: spare_ = unacked_
      unacked_ = null
      acked_ = received
      signal_.raise
    else if received != acked_:
      throw "INVALID_ARGUMENT"
    if in_ and in-size_ > 0:
      chunk := in_
      size := in-size_
      unacked_ = chunk
      unacked-size_ = size
      in_ = null
      in-size_ = 0
      // The raise can let the reader run, and a failure clears $unacked_.
      signal_.raise
      // Sending a large byte array hands its storage over to the receiver,
      // so the reply gets a copy.
      return chunk.copy 0 size
    if in-ended_:
      if not end-delivered_:
        end-delivered_ = true
        spare_ = null
        release-if-done_
      return null
    if error_: throw error_
    client-waits_ = true
    return 0

  /**
  Takes $data, which starts at byte $offset of what the client sent.
    A chunk that was taken already (the client retries after a lost reply)
    is not taken again.
  */
  write offset/int data/ByteArray -> bool:
    if error_: throw error_
    if offset + data.size <= accepted_ and offset >= 0: return true
    if offset != accepted_ or out-closing_ or released_ or data.size > CHUNK-SIZE:
      throw "INVALID_ARGUMENT"
    if out_:
      client-waits_ = true
      return false
    out_ = data
    accepted_ += data.size
    signal_.raise
    return true

  close-write -> none:
    if error_: throw error_
    out-closing_ = true
    signal_.raise

/**
A provider of a sandbox network service: handles the stream calls; the
  variants add the calls that open streams.
*/
abstract class SandboxNetworkProvider extends ServiceProvider implements ServiceHandler:
  core/SandboxNetworkCore
  // The tokens and handles of the streams each client opened and hasn't
  // used yet (see $open-stream_).
  recent-opens_/Map ::= {:}

  constructor name/string .core:
    super name --major=0 --minor=1

  // The provider exists for sandboxes; which of them may use it is up to
  // the service list of their containers.
  accepts-untrusted-clients -> bool:
    return true

  on-closed client/int -> none:
    recent-opens_.remove client
    core.client-closed client

  handle index/int arguments/any --gid/int --client/int -> any:
    if index == READ-INDEX:
      if arguments is not List or arguments.size != 2 or arguments[1] is not int:
        throw "WRONG_OBJECT_TYPE"
      return (stream_ client arguments[0]).read arguments[1]
    if index == WRITE-INDEX:
      if arguments is not List or arguments.size != 3 or arguments[1] is not int
          or arguments[2] is not ByteArray:
        throw "WRONG_OBJECT_TYPE"
      return (stream_ client arguments[0]).write arguments[1] arguments[2]
    if index == STATE-INDEX: return (stream_ client arguments).state
    if index == CLOSE-WRITE-INDEX: return (stream_ client arguments).close-write
    if index == ADD-ROOT-INDEX:
      if arguments is not List or arguments.size != 3 or arguments[0] is not int
          or arguments[1] is not int or arguments[2] is not ByteArray:
        throw "WRONG_OBJECT_TYPE"
      return (core.roots-of client).add arguments[0] arguments[1] arguments[2]
    if index == STATS-INDEX:
      // Which roots other clients registered is no business of a sandbox.
      if broker.RpcBroker.is-untrusted_ (pid --client=client): throw "PERMISSION_DENIED"
      return core.stats
    return handle-open index arguments --gid=gid --client=client

  abstract handle-open index/int arguments/any --gid/int --client/int -> any

  /**
  Takes a connection from the limits of the $grant and returns the handle
    of the stream that $create makes (a $SandboxConnection).

  A repeated open (with the $token of an open whose request or reply was
    lost) gets the stream that the first one opened. A stream that the
    client hasn't used for $SandboxConnection.ORPHAN-MS after it was
    opened is one whose handle the client lost (the open failed for it
    after all retries): it is closed at the client's next open, and so are
    the client's unused streams when the open would exceed a connection
    limit (they are lost, or another task of the client opens streams at
    the same moment, a rare race that fails that task's stream).
  */
  open-stream_ grant/NetworkGrant client/int token/int --tls/bool [create] -> int:
    // The entries are [token, handle]; the handle is null while the open
    // runs (a repeated open can arrive meanwhile: the stream's tasks start
    // in $create) and -1 if it failed.
    recent/List := recent-opens_.get client --init=: []
    kept := []
    pending/List? := null
    recent.do: | entry/List |
      if entry[1] == null:
        if entry[0] == token: pending = entry
        kept.add entry
        continue.do
      stream := unused-stream_ client entry[1]
      if stream:
        if entry[0] == token: return entry[1]
        if stream.is-orphan:
          stream.close
        else if kept.size < MAX-RECENT-OPENS_ - 1:
          kept.add entry
    recent-opens_[client] = kept
    if pending:
      // Repeated while the first open runs: wait for it.
      with-timeout --ms=10_000:
        while pending[1] == null: sleep --ms=1
      if pending[1] != -1: return pending[1]
    exception := catch: core.open-connection grant --tls=tls
    if exception == "NETWORK_QUOTA_EXCEEDED":
      closed := false
      kept.do: | entry/List |
        stream := entry[1] ? (unused-stream_ client entry[1]) : null
        if stream:
          stream.close
          closed = true
      if closed: exception = catch: core.open-connection grant --tls=tls
    if exception: throw exception
    entry := [token, null]
    kept.add entry
    stream/SandboxConnection? := null
    try:
      stream = create.call
      handle := stream.serialize-for-rpc
      entry[1] = handle
      return handle
    finally:
      if not stream:
        entry[1] = -1
        core.close-connection grant

  // The stream with the $handle if the client hasn't used it yet.
  unused-stream_ client/int handle/int -> SandboxConnection?:
    if handle < 0: return null
    result := null
    catch: result = resource client handle
    if result is not SandboxConnection: return null
    connection := result as SandboxConnection
    return connection.used_ ? null : connection

  static MAX-RECENT-OPENS_ ::= 8

  stream_ client/int handle/any -> SandboxConnection:
    if handle is not int: throw "WRONG_OBJECT_TYPE"
    result := resource client handle
    if result is not SandboxConnection: throw "INVALID_ARGUMENT"
    connection := result as SandboxConnection
    connection.used_ = true
    return connection
