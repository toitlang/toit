// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import io
import monitor
import system
import net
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
import .raw-wifi show RawWifiLink  // Temporary, for the close trace.
import .neighbors show NeighborEntry  // Temporary, for the status trace.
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
class StackNetwork implements net.Interface net-udp.MulticastInterface:
  name/string
  link_/ReactorLink
  reactor_/Reactor_
  state_/NetworkState_ := NetworkState_
  on-closed_/Lambda? := null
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

  address -> net.IpAddress:
    config := ipv4-configuration
    if not config: throw "NETWORK_UNCONFIGURED"
    return net.IpAddress config.address

  ipv4-configuration -> Ipv4Configuration?:
    return reactor_.command: | stack/Stack _ | stack.ipv4-configuration

  is-link-up -> bool:
    return reactor_.command: | stack/Stack _ | stack.link-up

  /** DNS servers of the current configuration, as strings. */
  dns-servers -> List:
    config := ipv4-configuration
    if not config: return []
    return config.dns-servers.map: (net.IpAddress it).stringify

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
    servers := dns-servers
    if servers.is-empty: return dns.dns-lookup-multi host --network=this
    client := dns.DnsClient servers
    return dns.dns-lookup-multi host --network=this --client=client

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
  dropped-frames_/int := 0
  // Temporary: reactor busy time (microseconds) and pass counts.
  busy-us_/int := 0
  services_/int := 0
  commands_/int := 0
  constructor .stack_ .link_ .state_:

  is-closed -> bool: return closed_

  start_ on-failure/Lambda -> none:
    link_.attach-wakeup wakeup_
    effects_.transmitter = :: | frame/ByteArray length/int | transmit_ frame length
    task --background::
      try:
        catch --trace: run_
      finally:
        if not closed_:
          failed_ = true
          on-failure.call
    if TRACE-STATUS-MS_ > 0: task --background:: trace-status_

  /** Temporary: periodically prints the stack state for device debugging. */
  trace-status_ -> none:
    while not closed_:
      sleep --ms=TRACE-STATUS-MS_
      if closed_: return
      line := command: | stack/Stack now/int effects/Effects |
        parts := []
        stack.tcp-connections_.do: | connection/TcpConnection |
          parts.add "$connection.local-port>$connection.remote-port:$connection.state u=$connection.unacknowledged-bytes r=$connection.unread-bytes f=$connection.flights_.size d=$(connection.next-deadline ? connection.next-deadline - now : null)"
        listeners := []
        stack.tcp-listeners_.do: | listener/TcpListener |
          listeners.add "$listener.local-port:h$listener.half-open-count/a$listener.accept-queue_.size"
        neighbors := []
        stack.neighbors_.do: | entry/NeighborEntry |
          neighbors.add "$entry.ip-address:s$entry.state/a$entry.attempts/p$entry.pending_.size/d$(entry.deadline.deadline-us - now)"
        next := stack.next-deadline
        "tcpip: status connections=$parts listeners=$listeners neighbors=$neighbors deadlines=$stack.deadline-count next=$(next ? next - now : null) drops=$stack.drop-counts_ dropped=$dropped-frames_ busy=$busy-us_ services=$services_ commands=$commands_"
      link := link_
      link-stats := link is RawWifiLink ? (link as RawWifiLink).statistics.stringify : ""
      stats := system.process-stats
      print "$line gcs=$stats[0]/$stats[9] free=$stats[7] largest=$stats[8] $link-stats"

  transmit_ frame/ByteArray length/int -> bool:
    if not link_.try-transmit frame --length=length --generation=link-generation_:
      dropped-frames_++
      return false
    return true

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
      busy-us_ += Time.monotonic-us - now
      commands_++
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
    busy-us_ += Time.monotonic-us - now
    services_++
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
        if not closed_: transmit_ effect.frame effect.length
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
        notify-tcp_ effect.connection --connected
      else if effect is TcpReadableEffect:
        notify-tcp_ effect.connection --readable
      else if effect is TcpWritableEffect:
        notify-tcp_ effect.connection --writable
      else if effect is TcpEofEffect:
        notify-tcp_ effect.connection --readable
      else if effect is TcpClosedEffect:
        notify-tcp_ effect.connection --closed=effect.reason
      else if effect is TcpAcceptableEffect:
        owner := effect.listener.owner
        if owner: (owner as TcpServerSocket_).signal_.notify --readable
      else if effect is TcpListenerClosedEffect:
        owner := effect.listener.owner
        if owner: (owner as TcpServerSocket_).signal_.notify --closed=effect.reason

  notify-tcp_ connection/TcpConnection --connected/bool=false --readable/bool=false
      --writable/bool=false --closed/string?=null -> none:
    owner := connection.owner
    if not owner: return
    (owner as TcpSocket_).signal_.notify --connected=connected --readable=readable \
        --writable=writable --closed=closed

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
        now := Time.monotonic-us
        try:
          stack_.discard-all now effects_ --send-resets=(not failed_ and not link_.is-closed)
          dispatch_ now
        finally:
          link_.detach-wakeup wakeup_
    finally:
      wakeup_.signal

/** Readiness flags of one socket facade. */
monitor SocketSignal_:
  connected_/bool := false
  readable_/bool := false
  writable_/bool := false
  closed_/string? := null

  notify --connected/bool=false --readable/bool=false --writable/bool=false
      --closed/string?=null --error/string?=null -> none:
    if connected: connected_ = true
    if readable: readable_ = true
    if writable: writable_ = true
    if closed: closed_ = closed
    if error: closed_ = error

  closed-reason -> string?: return closed_

  wait-connected -> none:
    await: connected_ or closed_
    if closed_: throw closed_

  /** Waits for readability. Returns false when the socket is closed. */
  wait-readable -> bool:
    await: readable_ or closed_
    readable_ = false
    return closed_ == null

  wait-writable -> bool:
    await: writable_ or closed_
    writable_ = false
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
      source := stack.ipv4-source-address_ endpoint.remote-address
      return net.SocketAddress (net.IpAddress (source ? source.copy : #[0, 0, 0, 0])) endpoint.local-port

  receive -> net-udp.Datagram?:
    while true:
      if not endpoint__: return null
      datagram := network_.reactor_.command --if-open: | stack/Stack _ |
        endpoint := endpoint__
        endpoint and stack.udp-receive endpoint
      if datagram:
        return net-udp.Datagram datagram.data \
            (net.SocketAddress (net.IpAddress datagram.source-address) datagram.source-port)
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
    return network_.reactor_.command: | stack/Stack _ | stack.mtu - 28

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
      stack.udp-join-multicast endpoint_ (ipv4-key address.raw) now effects

  multicast-leave-membership address/net.IpAddress -> none:
    network_.reactor_.command: | stack/Stack now/int effects/Effects |
      stack.udp-leave-multicast endpoint_ (ipv4-key address.raw) now effects

  multicast-interface -> net.IpAddress:
    return multicast-interface_ or network_.address

  multicast-interface= address/net.IpAddress -> none:
    multicast-interface_ = address

// Temporary tuning aid: logs per-connection counters on close.
TRACE-CLOSE_ ::= false
// Temporary: interval of the periodic status trace, 0 to disable.
TRACE-STATUS-MS_ ::= 0

/**
Default largest read result. Four segments per read keep the number of
  proxied read calls low; results above the in-heap limit are external
  byte arrays that the messaging layer hands to the client without
  copying. Targets short of memory choose a smaller size.
*/
READ-CHUNK-SIZE-DEFAULT_ ::= 5840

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
        stack.tcp-read connection now effects --max-size=network_.read-chunk-size
      if result: return result.size == 0 ? null : result
      if not signal_.wait-readable:
        reason := signal_.closed-reason
        if reason == "closed" or connection__ == null: return null
        throw reason

  write data/io.Data from/int=0 to/int=data.byte-size -> int:
    return try-write_ data from to

  /**
  Writes all of $data, giving up the array: the stack keeps it until the
    bytes are acknowledged instead of copying them. For proxied writes,
    whose argument arrays belong to nobody else.
  */
  write-owned data/ByteArray -> int:
    if data.size == 0: return 0
    while true:
      connection := connection_
      // Small or non-fitting chunks take the ordinary copying path.
      if data.size > connection.send-free-bytes: return try-write_ data 0 data.size
      queued := network_.reactor_.command: | stack/Stack now/int effects/Effects |
        stack.tcp-write-owned connection data now effects
      if queued: return data.size
      if not signal_.wait-writable:
        throw (signal_.closed-reason or "NOT_CONNECTED")

  try-write_ data/io.Data from/int to/int -> int:
    if not 0 <= from <= to <= data.byte-size: throw "OUT_OF_BOUNDS"
    if from == to: return 0
    while true:
      connection := connection_
      // Offer at most what fits; a zero-length acceptance registers the
      // writer as blocked so a writable notification follows.
      count := min (to - from) (max 1 connection.send-free-bytes)
      written := network_.reactor_.command: | stack/Stack now/int effects/Effects |
        stack.tcp-write connection data now effects
            --from=from
            --to=(from + count)
      if written > 0: return written
      if not signal_.wait-writable:
        throw (signal_.closed-reason or "NOT_CONNECTED")

  close-reader_ -> none:
    // Nothing to release until the socket is closed; reads keep draining.

  close-write -> none: close-writer_

  close-writer_ -> none:
    connection := connection__
    if TRACE-CLOSE_: print "tcpip: close-writer called connection=$(connection != null)"
    if not connection: return
    network_.reactor_.command --if-open: | stack/Stack now/int effects/Effects |
      stack.tcp-close-write connection now effects

  close -> none:
    connection := connection__
    if TRACE-CLOSE_: print "tcpip: close called connection=$(connection != null)"
    if not connection: return
    critical-do --respect-deadline=false:
      connection__ = null
      connection.owner = null
      try:
        if TRACE-CLOSE_:
          link := network_.reactor_.link_
          link-stats := link is RawWifiLink ? (link as RawWifiLink).statistics.stringify : ""
          stats := system.process-stats
          reactor := network_.reactor_
          print "tcpip: close $connection.statistics dropped=$reactor.dropped-frames_ busy-us=$reactor.busy-us_ services=$reactor.services_ commands=$reactor.commands_ gcs=$stats[0]/$stats[9] allocated=$stats[4] $link-stats"
        network_.reactor_.command --if-open: | stack/Stack now/int effects/Effects |
          stack.tcp-close connection now effects
      finally:
        signal_.notify --closed="closed"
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
    config := network_.ipv4-configuration
    return net.SocketAddress (net.IpAddress (config ? config.address : #[0, 0, 0, 0])) listener.local-port

  accept -> net-tcp.Socket?:
    while true:
      listener := listener_
      if not listener: return null
      socket := TcpSocket_ network_
      connection := network_.reactor_.command --if-open: | stack/Stack _ |
        if not listener_: return null
        connection := stack.tcp-accept listener
        if connection: connection.owner = socket
        connection
      if connection:
        socket.connection__ = connection
        socket.signal_.notify --connected
        return socket
      if not signal_.wait-readable: return null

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
