// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import io
import monitor
import net
import net.connectivity show ConnectivitySource_ ConnectivityListener_
import net.tcp as net-tcp
import net.udp as net-udp
import net.modules.dns as dns

import .configuration
import .dhcp4 show DhcpClientPolicy dhcp-state-name
import .dhcp4-server show DhcpServerConfig
import .effects
import .packet show PacketView
import .reactor-link show ReactorLink LinkEvent
import .reactor-wakeup show ReactorWakeup_
import rpc.broker show RpcRequest_ RpcAnswerer_

import .stack show Stack
import .tcp show TcpConnection TcpPolicy STATE-CLOSED
import .tcp-listener show TcpListener TcpListenerPolicy
import .udp show UdpEndpoint UdpDatagram UdpReceivePolicy

/**
A network interface backed by a $Stack running on a $ReactorLink.

One reactor task owns the stack. It delivers link events and timers, and
  every socket operation runs as a short synchronous command under the
  reactor's lock. Socket facades block on their own monitors until the
  reactor reports readiness through effects.
*/
class StackNetwork implements net.ConnectivityInterface net-udp.MulticastInterface ConnectivitySource_:
  name/string
  link_/ReactorLink
  reactor_/Reactor_
  state_/NetworkState_ := NetworkState_
  on-closed_/Lambda? := null
  listener_/ConnectivityListener_? := null
  closed_/bool := false
  /** Largest byte array a socket read returns; see $READ-CHUNK-SIZE-DEFAULT_. */
  read-chunk-size/int

  /** Creates an interface with a static IPv4 configuration. */
  constructor .name link/ReactorLink config/InterfaceConfig
      --tcp-policy/TcpPolicy=TcpPolicy
      --udp-policy/UdpReceivePolicy=UdpReceivePolicy
      --.read-chunk-size=READ-CHUNK-SIZE-DEFAULT_:
    link_ = link
    stack := Stack.with-config config --tcp-policy=tcp-policy --udp-policy=udp-policy
    stack.enable-igmp
    reactor_ = Reactor_ stack link state_
    reactor_.start_ (:: close)

  /** Creates an interface without an address; use $start-dhcp or $set-ipv4-configuration. */
  constructor.unconfigured .name link/ReactorLink hardware-address/ByteArray
      --mtu/int=1500
      --tcp-policy/TcpPolicy=TcpPolicy
      --udp-policy/UdpReceivePolicy=UdpReceivePolicy
      --.read-chunk-size=READ-CHUNK-SIZE-DEFAULT_:
    link_ = link
    stack := Stack hardware-address --mtu=mtu --tcp-policy=tcp-policy --udp-policy=udp-policy
    stack.enable-igmp
    reactor_ = Reactor_ stack link state_
    reactor_.start_ (:: close)

  is-closed -> bool: return closed_ or reactor_.is-closed

  /** Runs $block with the stack and the current time under the reactor lock. */
  stack-do [block] -> any:
    return reactor_.command block

  /** Returns the IPv4 address if configured, otherwise a usable IPv6 address. */
  address -> net.IpAddress:
    return reactor_.command: | stack/Stack _ |
      address := preferred-address_ stack
      if not address: throw "NETWORK_UNCONFIGURED"
      net.IpAddress address.copy

  static preferred-address_ stack/Stack -> ByteArray?:
    config := stack.ipv4-configuration
    if config: return config.address
    addresses := stack.ipv6-addresses
    return addresses.is-empty ? null : addresses.last

  static bound-address_ stack/Stack -> net.IpAddress:
    address := preferred-address_ stack
    bytes := address ? address.copy : (ByteArray (stack.ipv6-enabled ? 16 : 4))
    return net.IpAddress bytes

  ipv4-configuration -> Ipv4Configuration?:
    return reactor_.command: | stack/Stack _ | stack.ipv4-configuration

  /**
  Enables IPv6 with an automatically configured link-local address.
    An optional $address adds a static address on a /64 prefix.
  */
  enable-ipv6 --address/net.IpAddress?=null -> none:
    reactor_.command: | stack/Stack now/int effects/Effects |
      stack.enable-ipv6 now effects --address=(address and address.raw)

  ipv6-enabled -> bool:
    return reactor_.command: | stack/Stack _ | stack.ipv6-enabled

  /** Returns the IPv6 addresses that are ready for traffic. */
  ipv6-addresses -> List:
    return reactor_.command: | stack/Stack _ |
      stack.ipv6-addresses.map: net.IpAddress it

  is-link-up -> bool:
    return reactor_.command: | stack/Stack _ | stack.link-up

  /** Returns the configured IPv4 and IPv6 DNS servers as strings. */
  dns-servers -> List:
    return reactor_.command: | stack/Stack _ |
      config := stack.ipv4-configuration
      ipv4-servers := config ? config.dns-servers : []
      (ipv4-servers + stack.ipv6-dns-servers).map: (net.IpAddress it).stringify

  set-ipv4-configuration configuration/Ipv4Configuration -> none:
    reactor_.command: | stack/Stack now/int effects/Effects |
      stack.set-ipv4-configuration configuration now effects

  clear-ipv4-configuration -> none:
    reactor_.command: | stack/Stack now/int effects/Effects |
      stack.clear-ipv4-configuration now effects

  start-dhcp --hostname/string?=null --policy/DhcpClientPolicy=DhcpClientPolicy -> none:
    reactor_.command: | stack/Stack now/int effects/Effects |
      stack.start-dhcp now effects --hostname=hostname --policy=policy

  stop-dhcp -> none:
    reactor_.command: | stack/Stack now/int effects/Effects | stack.stop-dhcp now effects

  dhcp-state -> string?:
    state := reactor_.command: | stack/Stack _ | stack.dhcp-state
    return state ? (dhcp-state-name state) : null

  start-dhcp-server --config/DhcpServerConfig=DhcpServerConfig -> none:
    reactor_.command: | stack/Stack now/int effects/Effects |
      stack.start-dhcp-server now effects --config=config

  /** Waits until the link is up. Returns false on timeout or closure. */
  wait-for-link --timeout/Duration?=null -> bool:
    return state_.wait-link-up --deadline=(deadline_ timeout)

  /** Waits until an IPv4 address is configured. Returns false on timeout or closure. */
  wait-for-ipv4 --timeout/Duration?=null -> bool:
    return state_.wait-configured --deadline=(deadline_ timeout)

  static deadline_ timeout/Duration? -> int?:
    return timeout ? Time.monotonic-us + timeout.in-us : null

  resolve host/string -> List:
    if is-closed: throw "NETWORK_CLOSED"
    if (host.contains ":") or (net.IpAddress.is-valid host): return [net.IpAddress.parse host]
    if host == "localhost": return [net.IpAddress.parse "127.0.0.1"]
    // A link-local address alone cannot reach Internet AAAA results.
    // On IPv6-only links an A response would win the race with a usable AAAA.
    ipv4 := true
    ipv6 := false
    reactor_.command: | stack/Stack _ |
      ipv6 = stack.ipv6-enabled and (stack.ipv6_.has-global-address or (host.ends-with ".local"))
      ipv4 = stack.is-ipv4-configured or not ipv6
    servers := dns-servers
    client := servers.is-empty ? null : (dns.DnsClient servers)
    return dns.dns-lookup-multi host --network=this --client=client --accept-ipv4=ipv4 --accept-ipv6=ipv6

  udp-open -> net-udp.Socket: return udp-open --port=null
  udp-open --port/int? -> net-udp.Socket:
    return open-udp_ (port or 0)

  udp-open-multicast -> net-udp.MulticastSocket
      --port/int?=null
      --if-addr/net.IpAddress?=null
      --reuse-address/bool=true
      --reuse-port/bool=false
      --loopback/bool=true
      --ttl/int=1:
    socket := open-udp_ (port or 0) --reuse-address=reuse-address --reuse-port=reuse-port
    socket.multicast-interface_ = if-addr
    try:
      reactor_.command: | stack/Stack _ |
        stack.udp-set-multicast socket.endpoint_ --ttl=ttl --loopback=loopback
      return socket
    finally: | is-exception _ |
      if is-exception: catch --trace: socket.close

  udp-open-multicast -> net-udp.MulticastSocket
      address/net.IpAddress
      port/int
      --if-addr/net.IpAddress?=null
      --reuse-address/bool=true
      --reuse-port/bool=false
      --loopback/bool=true
      --ttl/int=1:
    socket := udp-open-multicast --port=port --if-addr=if-addr
        --reuse-address=reuse-address
        --reuse-port=reuse-port
        --loopback=loopback
        --ttl=ttl
    try:
      socket.multicast-add-membership address
      return socket
    finally: | is-exception _ |
      if is-exception: catch --trace: socket.close

  open-udp_ port/int --reuse-address/bool=false --reuse-port/bool=false -> UdpSocket_:
    socket := UdpSocket_ this
    endpoint := reactor_.command: | stack/Stack _ |
      endpoint := stack.udp-bind port --reuse-port=reuse-port --reuse-address=reuse-address
      endpoint.owner = socket
      endpoint
    socket.endpoint__ = endpoint
    return socket

  tcp-connect host/string port/int -> net-tcp.Socket:
    addresses := resolve host
    if addresses.is-empty: throw "DNS lookup failed for $host"
    return tcp-connect (net.SocketAddress addresses[0] port)

  tcp-connect address/net.SocketAddress -> net-tcp.Socket:
    socket := TcpSocket_ this
    connection := reactor_.command: | stack/Stack now/int effects/Effects |
      connection := stack.tcp-connect address.ip.raw address.port now effects
      connection.owner = socket
      connection
    socket.connection__ = connection
    try:
      socket.signal_.wait-connected
      return socket
    finally: | is-exception _ |
      if is-exception: catch --trace: socket.close

  tcp-listen port/int -> net-tcp.ServerSocket:
    socket := TcpServerSocket_ this
    listener := reactor_.command: | stack/Stack _ |
      listener := stack.tcp-listen port
      listener.owner = socket
      listener
    socket.listener_ = listener
    return socket

  supports-connectivity-events -> bool: return true

  on-connectivity-changed lambda/Lambda? -> none:
    if not lambda:
      if listener_: remove-connectivity-listener_ listener_
      listener_ = null
      return
    if is-closed: throw "NETWORK_CLOSED"
    if listener_: throw "ALREADY_IN_USE"
    listener := ConnectivityListener_ lambda
    listener_ = listener
    try:
      add-connectivity-listener_ listener
    finally: | failed _ |
      if failed and identical listener listener_:
        remove-connectivity-listener_ listener
        listener_ = null

  add-connectivity-listener_ listener/ConnectivityListener_ -> none:
    reactor_.command: | stack/Stack _ |
      if listener.is-cancelled: return
      if not reactor_.listeners_: reactor_.listeners_ = []
      reactor_.listeners_.add listener
      listener.update stack.link-up (preferred-address_ stack)

  remove-connectivity-listener_ listener/ConnectivityListener_ -> none:
    listener.cancel
    if reactor_.listeners_: reactor_.listeners_.remove listener

  on-closed lambda/Lambda? -> none:
    if not lambda:
      on-closed_ = null
      return
    if on-closed_: throw "ALREADY_IN_USE"
    if is-closed: lambda.call
    else: on-closed_ = lambda

  close -> none:
    if closed_: return
    critical-do --respect-deadline=false:
      closed_ = true
      listener_ = null
      callback := on-closed_
      on-closed_ = null
      try:
        reactor_.close
      finally:
        state_.mark-closed
        if callback: callback.call

/** Interface-level readiness shared between the reactor and waiters. */
monitor NetworkState_:
  link-up_/bool := false
  configured_/bool := false
  closed_/bool := false

  set-link-up value/bool -> none: link-up_ = value
  set-configured value/bool -> none: configured_ = value
  mark-closed -> none: closed_ = true

  wait-link-up --deadline/int? -> bool:
    try-await --deadline=deadline: link-up_ or closed_
    return link-up_ and not closed_

  wait-configured --deadline/int? -> bool:
    try-await --deadline=deadline: configured_ or closed_
    return configured_ and not closed_

/**
Owns the stack and the link. All stack access goes through $mutex_.
*/
class Reactor_:
  static MAX-LINK-EVENTS-PER-PASS_ ::= 12

  stack_/Stack
  link_/ReactorLink
  state_/NetworkState_
  mutex_/monitor.Mutex := monitor.Mutex
  wakeup_/ReactorWakeup_ := ReactorWakeup_
  effects_/Effects := Effects
  closed_/bool := false
  failed_/bool := false
  link-generation_/int := 0
  listeners_/List? := null

  constructor .stack_ .link_ .state_:

  is-closed -> bool: return closed_

  start_ on-failure/Lambda -> none:
    link_.attach-wakeup wakeup_
    effects_.transmitter = :: | frame/ByteArray length/int |
      link_.try-transmit frame --length=length --generation=link-generation_
    task --background::
      try:
        catch --trace: run_
      finally:
        if not closed_:
          failed_ = true
          on-failure.call

  /** Executes $block with the stack, the time and an effects collector. */
  command --if-open/bool=false [block] -> any:
    return mutex_.do:
      if closed_:
        if if-open: return null
        throw "NETWORK_CLOSED"
      now := Time.monotonic-us
      before := next-deadline_
      result := block.call stack_ now effects_
      dispatch_ now

      // The reactor sleeps until the deadline it last saw; wake it only
      // when the command armed an earlier one.
      after := next-deadline_
      if after and (not before or after < before): wakeup_.signal
      result

  /** Services link events and timers; returns the next deadline. */
  service_ -> int?:
    now := Time.monotonic-us
    remaining := MAX-LINK-EVENTS-PER-PASS_
    while remaining > 0:
      event := link_.poll-event
      if not event: break
      if event.kind == LinkEvent.LINK-STATE:
        link-generation_ = event.generation
        stack_.set-link-up event.connected now effects_
        state_.set-link-up event.connected
      else if event.frame:
        try:
          stack_.handle-view (PacketView event.frame --to=event.length) now effects_
        finally:
          link_.release-frame
      remaining--
    after-link := Time.monotonic-us
    stack_.handle-timeouts after-link effects_
    dispatch_ after-link

    // Continue draining after yielding so a busy link cannot starve sockets.
    if remaining == 0: return after-link
    return next-deadline_

  next-deadline_ -> int?:
    next := stack_.next-deadline
    link-deadline := link_.next-deadline
    if link-deadline and (not next or link-deadline < next): next = link-deadline
    return next

  dispatch_ now/int -> none:
    effects_.drain: | effect |
      if effect is TransmitEffect:
        if not closed_: link_.try-transmit effect.frame --length=effect.length --generation=link-generation_
      else if effect is ConfigurationChangedEffect:
        state_.set-configured (effect.configuration != null)
        if not closed_ and effect.configuration: link_.ipv4-ready --generation=link-generation_
      else if effect is UdpReadableEffect:
        owner := effect.endpoint.owner
        if owner: (owner as UdpSocket_).signal_.notify --readable
      else if effect is UdpClosedEffect:
        owner := effect.endpoint.owner
        if owner: (owner as UdpSocket_).signal_.notify --closed="closed"
      else if effect is UdpErrorEffect:
        owner := effect.endpoint.owner
        if owner: (owner as UdpSocket_).signal_.notify --error=effect.reason
      else if effect is TcpConnectedEffect:
        notify-tcp_ effect.connection now --connected
      else if effect is TcpReadableEffect:
        notify-tcp_ effect.connection now --readable
      else if effect is TcpWritableEffect:
        notify-tcp_ effect.connection now --writable
      else if effect is TcpEofEffect:
        notify-tcp_ effect.connection now --readable
      else if effect is TcpClosedEffect:
        notify-tcp_ effect.connection now --closed=effect.reason
      else if effect is TcpAcceptableEffect:
        owner := effect.listener.owner
        if owner: (owner as TcpServerSocket_).signal_.notify --readable
      else if effect is TcpListenerClosedEffect:
        owner := effect.listener.owner
        if owner: (owner as TcpServerSocket_).signal_.notify --closed=effect.reason

    if effects_.connectivity-changed_:
      effects_.connectivity-changed_ = false
      if listeners_ and not listeners_.is-empty:
        address := StackNetwork.preferred-address_ stack_
        listeners_.do: | listener/ConnectivityListener_ |
          listener.update stack_.link-up address

  notify-tcp_ connection/TcpConnection now/int --connected/bool=false --readable/bool=false
      --writable/bool=false --closed/string?=null -> none:
    owner := connection.owner
    if not owner: return
    socket := owner as TcpSocket_
    socket.signal_.notify --connected=connected --readable=readable \
        --writable=writable --closed=closed
    if socket.waiters_: socket.answer-waiters_ stack_ now effects_

  run_ -> none:
    while not closed_:
      next := mutex_.do:
        if closed_: return
        if link_.is-closed: throw "LINK_CLOSED"
        service_
      if closed_: return
      if next and next <= Time.monotonic-us:
        yield
      else:
        wakeup_.wait --deadline=next

  close -> none:
    try:
      mutex_.do:
        if closed_: return
        closed_ = true
        if listeners_:
          listeners_.do: | listener/ConnectivityListener_ | listener.cancel
          listeners_ = null
        now := Time.monotonic-us
        try:
          stack_.discard-all now effects_ --send-resets=(not failed_ and not link_.is-closed)
          dispatch_ now
        finally:
          link_.detach-wakeup wakeup_
    finally:
      wakeup_.signal

/**
Readiness flags of one socket facade.

Several tasks may wait for the same flag, and one notification can stand for
  more than one datagram or connection. The wait methods therefore leave the
  flags set, so that all waiting tasks try again. A task that finds nothing
  clears the flag. It does so inside its reactor command: no notification
  can come between the failed attempt and the clearing.
*/
monitor SocketSignal_:
  connected_/bool := false
  readable_/bool := false
  writable_/bool := false
  closed_/string? := null
  // An error that is reported to one waiting task. The socket stays usable.
  error_/string? := null

  notify --connected/bool=false --readable/bool=false --writable/bool=false
      --closed/string?=null --error/string?=null -> none:
    if connected: connected_ = true
    if readable: readable_ = true
    if writable: writable_ = true
    if closed: closed_ = closed
    if error: error_ = error

  clear-readable -> none: readable_ = false
  clear-writable -> none: writable_ = false

  closed-reason -> string?: return closed_

  wait-connected -> none:
    await: connected_ or closed_
    if closed_: throw closed_

  /**
  Waits for readability. Returns false when the socket is closed.
  Throws a pending error once.
  */
  wait-readable -> bool:
    await: readable_ or error_ or closed_
    if error_ and not closed_:
      error := error_
      error_ = null
      throw error
    return closed_ == null

  wait-writable -> bool:
    await: writable_ or closed_
    return closed_ == null

class UdpSocket_ implements net-udp.MulticastSocket:
  network_/StackNetwork
  endpoint__/UdpEndpoint? := null
  signal_/SocketSignal_ := SocketSignal_
  multicast-interface_/net.IpAddress? := null

  constructor .network_:

  endpoint_ -> UdpEndpoint:
    endpoint := endpoint__
    if not endpoint: throw "NOT_CONNECTED"
    return endpoint

  local-address -> net.SocketAddress:
    return network_.reactor_.command: | stack/Stack _ |
      endpoint := endpoint_
      remote := endpoint.remote-address
      if not remote: return net.SocketAddress (StackNetwork.bound-address_ stack) endpoint.local-port
      ipv6 := stack.ipv6_
      source := remote.size == 16
          ? (ipv6 and (ipv6.source-for remote))
          : (stack.ipv4-source-address_ remote)
      bytes := source ? source.copy : (ByteArray remote.size)
      return net.SocketAddress (net.IpAddress bytes) endpoint.local-port

  receive -> net-udp.Datagram?:
    while true:
      if not endpoint__: return null
      datagram := network_.reactor_.command --if-open: | stack/Stack _ |
        endpoint := endpoint__
        received := endpoint and stack.udp-receive endpoint
        if not received: signal_.clear-readable
        received
      if datagram:
        return net-udp.Datagram datagram.data \
            (net.SocketAddress (net.IpAddress datagram.source-address) datagram.source-port)
      if network_.reactor_.is-closed: return null
      if not signal_.wait-readable:
        reason := signal_.closed-reason
        if reason == "closed": return null
        throw reason

  send datagram/net-udp.Datagram -> none:
    address := datagram.address
    result := network_.reactor_.command: | stack/Stack now/int effects/Effects |
      stack.udp-send-to endpoint_ address.ip.raw address.port datagram.data now effects
    if result.is-rejected: throw result.reason

  connect address/net.SocketAddress -> none:
    network_.reactor_.command: | stack/Stack _ | stack.udp-connect endpoint_ address.ip.raw address.port

  read -> ByteArray?:
    datagram := receive
    return datagram ? datagram.data : null

  write data/io.Data from/int=0 to/int=data.byte-size -> int:
    bytes := data is ByteArray and from == 0 and to == data.byte-size
        ? data
        : ByteArray.from (data.byte-slice from to)
    result := network_.reactor_.command: | stack/Stack now/int effects/Effects |
      stack.udp-send endpoint_ bytes now effects
    if result.is-rejected: throw result.reason
    return to - from

  close -> none:
    endpoint := endpoint__
    if not endpoint: return
    critical-do --respect-deadline=false:
      endpoint__ = null
      endpoint.owner = null
      try:
        network_.reactor_.command --if-open: | stack/Stack now/int effects/Effects |
          stack.udp-close endpoint now effects
      finally:
        signal_.notify --closed="closed"

  mtu -> int:
    return network_.reactor_.command: | stack/Stack _ |
      endpoint := endpoint__
      remote := endpoint and endpoint.remote-address
      ipv4-limit := stack.mtu - 28
      if remote and remote.size == 4: return ipv4-limit
      ipv6 := stack.ipv6_
      if not ipv6: return ipv4-limit
      ipv6-limit := ipv6.mtu - 48
      return remote ? ipv6-limit : (min ipv4-limit ipv6-limit)

  broadcast -> bool: return endpoint_.broadcast-enabled
  broadcast= value/bool -> none:
    network_.reactor_.command: | stack/Stack _ | stack.udp-set-broadcast endpoint_ value

  multicast-loopback -> bool: return endpoint_.multicast-loopback
  multicast-loopback= value/bool -> none:
    network_.reactor_.command: | stack/Stack _ |
      stack.udp-set-multicast endpoint_ --ttl=endpoint_.multicast-ttl --loopback=value

  multicast-ttl -> int: return endpoint_.multicast-ttl
  multicast-ttl= value/int -> none:
    network_.reactor_.command: | stack/Stack _ |
      stack.udp-set-multicast endpoint_ --ttl=value --loopback=endpoint_.multicast-loopback

  reuse-address -> bool: return endpoint_.reuse-address
  reuse-address= value/bool -> none: endpoint_.reuse-address = value
  reuse-port -> bool: return endpoint_.reuse-port
  reuse-port= value/bool -> none: endpoint_.reuse-port = value

  multicast-add-membership address/net.IpAddress -> none:
    network_.reactor_.command: | stack/Stack now/int effects/Effects |
      group := address.is-ipv6 ? address.raw : (ipv4-key address.raw)
      stack.udp-join-multicast endpoint_ group now effects

  multicast-leave-membership address/net.IpAddress -> none:
    network_.reactor_.command: | stack/Stack now/int effects/Effects |
      group := address.is-ipv6 ? address.raw : (ipv4-key address.raw)
      stack.udp-leave-multicast endpoint_ group now effects

  multicast-interface -> net.IpAddress:
    return multicast-interface_ or network_.address

  multicast-interface= address/net.IpAddress -> none:
    multicast-interface_ = address


/**
Default largest read result. Four segments per read keep the number of
  proxied read calls low; results above the in-heap limit are external
  byte arrays that the messaging layer hands to the client without
  copying. Targets short of memory choose a smaller size.
*/
READ-CHUNK-SIZE-DEFAULT_ ::= 5840

/** A read or write of another process that waits for its socket. */
class TcpWaiter_ implements RpcAnswerer_:
  socket/TcpSocket_
  request/RpcRequest_
  data/ByteArray?  // The data to write, or null for a read.
  next/TcpWaiter_? := null

  constructor .socket .request .data:

  on-canceled _ -> none: socket.remove-waiter_ this

class TcpSocket_ extends Object with io.CloseableInMixin io.CloseableOutMixin
    implements net-tcp.Socket:
  network_/StackNetwork
  connection__/TcpConnection? := null
  signal_/SocketSignal_ := SocketSignal_

  constructor .network_:

  connection_ -> TcpConnection:
    connection := connection__
    if not connection: throw "NOT_CONNECTED"
    return connection

  local-address -> net.SocketAddress:
    connection := connection_
    return net.SocketAddress (net.IpAddress connection.local-address) connection.local-port

  peer-address -> net.SocketAddress:
    connection := connection_
    return net.SocketAddress (net.IpAddress connection.remote-address) connection.remote-port

  keep-alive -> bool: return connection_.keepalive
  keep-alive= value/bool -> none:
    network_.reactor_.command: | stack/Stack now/int effects/Effects |
      stack.tcp-set-keepalive connection_ value now effects

  no-delay -> bool: return connection_.no-delay
  no-delay= value/bool -> none:
    network_.reactor_.command: | stack/Stack now/int effects/Effects |
      stack.tcp-set-no-delay connection_ value now effects

  read -> ByteArray?: return read_

  read_ -> ByteArray?:
    while true:
      connection := connection__
      if not connection: return null
      result := network_.reactor_.command: | stack/Stack now/int effects/Effects |
        received := read-now_ connection stack now effects
        if not received: signal_.clear-readable
        received
      if result: return result.size == 0 ? null : result
      if not signal_.wait-readable:
        reason := signal_.closed-reason
        if reason == "closed" or connection__ == null: return null
        throw reason

  read-now_ connection/TcpConnection stack/Stack now/int effects/Effects -> ByteArray?:
    return stack.tcp-read connection now effects --max-size=(min network_.read-chunk-size stack.tcp-buffer-limit_)

  // The reads and writes of other processes that wait, in the order of their arrival.
  waiters_/TcpWaiter_? := null

  /**
  Reads for the $request of another process, or writes $data if it is given.

  Returns the result, which can be null at the end of the data. If the read or
    write has to wait, returns $request instead, and answers it later. The
    handler must return the result to the broker, so that no task waits
    together with the caller.

  Keeps $data until the peer has acknowledged it. Only data that is larger
    than the send buffer is written partially.
  */
  serve request/RpcRequest_ --data/ByteArray?=null -> any:
    if data and data.size == 0: return 0
    if not connection__ and not data: return null
    connection := connection_
    return network_.reactor_.command: | stack/Stack now/int effects/Effects |
      result := transfer_ connection data stack now effects
      if not result:
        if closed := signal_.closed_:
          if closed != "closed" or data: throw closed
          return null
        add-waiter_ (TcpWaiter_ this request data)
        continue.command request
      result == #[] ? null : result

  /**
  Reads, or writes $data if it isn't null.

  Returns the bytes or the number of written bytes. Returns null if the
    connection isn't ready, and an empty array at the end of the data.
  */
  transfer_ connection/TcpConnection data/ByteArray? stack/Stack now/int effects/Effects -> any:
    if not data: return read-now_ connection stack now effects
    count := stack.tcp-write-owned connection data now effects
    return count == 0 ? null : count

  add-waiter_ waiter/TcpWaiter_ -> none:
    waiter.request.answerer = waiter
    last := waiters_
    if not last:
      waiters_ = waiter
      return
    while last.next: last = last.next
    last.next = waiter

  remove-waiter_ waiter/TcpWaiter_ -> none:
    previous/TcpWaiter_? := null
    current := waiters_
    while current and not identical current waiter:
      previous = current
      current = current.next
    if not current: return
    if previous: previous.next = waiter.next
    else: waiters_ = waiter.next

  /** Answers the requests that can continue. Must run in a reactor command. */
  answer-waiters_ stack/Stack now/int effects/Effects -> none:
    // The notification of $signal_ yields. Another task might have started to
    // close the socket. It then waits for the reactor, and answers the requests.
    connection := connection__
    if not connection: return
    closed := signal_.closed_
    waiter := waiters_
    while waiter:
      next := waiter.next
      request := waiter.request
      if request.is-answered:
        // The command that added the waiter failed after that, and the caller got
        // an exception.
        remove-waiter_ waiter
        waiter = next
        continue
      result := null
      error := catch: result = transfer_ connection waiter.data stack now effects
      if closed and (error or not result or result == #[]):
        // The reason tells more than the state of the connection.
        if closed == "closed" and not waiter.data: request.answer null
        else: request.fail closed
      else if error:
        request.fail error.stringify
      else if result:
        request.answer (result == #[] ? null : result)
      if request.is-answered: remove-waiter_ waiter
      waiter = next

  write data/io.Data from/int=0 to/int=data.byte-size -> int:
    return try-write_ data from to

  try-write_ data/io.Data from/int to/int -> int:
    if not 0 <= from <= to <= data.byte-size: throw "OUT_OF_BOUNDS"
    if from == to: return 0
    while true:
      connection := connection_
      // Offer at most what fits; a zero-length acceptance registers the
      // writer as blocked so a writable notification follows.
      count := min (to - from) (max 1 connection.send-free-bytes)
      written := network_.reactor_.command: | stack/Stack now/int effects/Effects |
        accepted := stack.tcp-write connection data now effects
            --from=from
            --to=(from + count)
        if accepted == 0: signal_.clear-writable
        accepted
      if written > 0: return written
      if not signal_.wait-writable:
        throw (signal_.closed-reason or "NOT_CONNECTED")

  close-reader_ -> none:
    // Nothing to release until the socket is closed; reads keep draining.

  close-write -> none: close-writer_

  close-writer_ -> none:
    connection := connection__
    if not connection: return
    network_.reactor_.command --if-open: | stack/Stack now/int effects/Effects |
      stack.tcp-close-write connection now effects

  close -> none:
    connection := connection__
    if not connection: return
    critical-do --respect-deadline=false:
      connection__ = null
      connection.owner = null
      try:
        network_.reactor_.command --if-open: | stack/Stack now/int effects/Effects |
          stack.tcp-close connection now effects
      finally:
        signal_.notify --closed="closed"
        while waiter := waiters_:
          waiters_ = waiter.next
          if waiter.data: waiter.request.fail "closed"
          else: waiter.request.answer null
        mark-reader-closed_
        mark-writer-closed_

  mtu -> int: return connection_.send-mss

class TcpServerSocket_ implements net-tcp.ServerSocket:
  network_/StackNetwork
  listener_/TcpListener? := null
  signal_/SocketSignal_ := SocketSignal_

  constructor .network_:

  local-address -> net.SocketAddress:
    listener := listener_
    if not listener: throw "NOT_CONNECTED"
    return network_.reactor_.command: | stack/Stack _ |
      net.SocketAddress (StackNetwork.bound-address_ stack) listener.local-port

  accept -> net-tcp.Socket:
    while true:
      listener := listener_
      if not listener: throw "NOT_CONNECTED"
      socket := TcpSocket_ network_
      connection := network_.reactor_.command --if-open: | stack/Stack _ |
        if not listener_: throw "NOT_CONNECTED"
        connection := stack.tcp-accept listener
        if connection: connection.owner = socket
        else: signal_.clear-readable
        connection
      if connection:
        socket.connection__ = connection
        socket.signal_.notify --connected
        return socket
      if network_.reactor_.is-closed: throw "NOT_CONNECTED"
      if not signal_.wait-readable: throw "NOT_CONNECTED"

  close -> none:
    listener := listener_
    if not listener: return
    critical-do --respect-deadline=false:
      listener_ = null
      listener.owner = null
      try:
        network_.reactor_.command --if-open: | stack/Stack now/int effects/Effects |
          stack.tcp-close-listener listener now effects
      finally:
        signal_.notify --closed="closed"
