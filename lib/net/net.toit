// Copyright (C) 2021 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import .net as net
import .tcp as tcp
import .udp as udp

import .ip-address
import .socket-address

import .modules.dns as dns-module
import .modules.tcp as tcp-module
import .modules.udp as udp-module

import system.api.network show NetworkService NetworkServiceClient
import system.base.network show NetworkServiceClientBase
import system.base.network show NetworkResourceProxy

export IpAddress SocketAddress

service-cache_/NetworkServiceClient? := null

service_ -> NetworkServiceClient?:
  if not service-cache_:
    service-cache_ = (NetworkServiceClient).open --if-absent=: null
  return service-cache_

/**
Gets the default network interface.

Uses the installed network service with the highest priority. Network providers
  installed by a separate container (such as Ethernet or cellular) may not be
  available immediately after boot; if a program specifically requires one, use
  its dedicated open function (such as `ethernet.open` from `net.ethernet`),
  which waits for the provider.

The service is remembered for later calls. If no connection can be
  established, then the next call looks for the best service again.
*/
open -> Client
    --name/string?=null
    --service/NetworkServiceClientBase?=service_:
  if not service: throw "Network unavailable"
  connection/List? := null
  try:
    connection = service.connect
  finally: | is-exception _ |
    // A better service might be available when the caller tries again. Networks
    // that already use the service keep it alive.
    if is-exception and identical service service-cache_: service-cache_ = null
  return Client service --name=name connection

interface Interface implements udp.Interface tcp.Interface:
  name -> string
  address -> IpAddress
  is-closed -> bool

  resolve host/string -> List /* of IpAddress. */

  udp-open -> udp.Socket
  udp-open --port/int? -> udp.Socket

  tcp-connect host/string port/int -> tcp.Socket
  tcp-connect address/SocketAddress -> tcp.Socket
  tcp-listen port/int -> tcp.ServerSocket

  /**
  Calls the $lambda when this network is closed.

  The network can be closed by this program (see $close), or because the network
    itself is gone. For example, because the connection to the access point is lost, or
    because the process that provides the network has stopped.

  If this network is already closed, calls the $lambda immediately. There can be only
    one $lambda. If it is null, removes the current one.
  */
  on-closed lambda/Lambda? -> none

  close -> none

class Client extends NetworkResourceProxy implements Interface udp.MulticastInterface:
  name/string

  // The proxy mask contains bits for all the operations that must be
  // proxied through the service client. The service definition tells the
  // client about the bits on connect.
  proxy-mask/int

  constructor service/NetworkServiceClientBase --name/string? connection/List:
    handle := connection[0]
    proxy-mask = connection[1]
    this.name = name or connection[2]
    super service handle

  constructor service/NetworkServiceClientBase
      --handle/int
      --.proxy-mask
      --.name:
    super service handle

  address -> IpAddress:
    if is-closed: throw "Network closed"
    if (proxy-mask & NetworkService.PROXY-ADDRESS) != 0: return super
    socket := udp-module.Socket this
    try:
      // This doesn't actually cause any network traffic, but it picks an
      // interface for 8.8.8.8, which is not on the LAN.
      socket.connect
          SocketAddress
              IpAddress.parse "8.8.8.8"
              80
      // Get the IP of the default interface.
      return socket.local-address.ip
    finally:
      socket.close

  resolve host/string -> List /* of IpAddress */:
    if is-closed: throw "Network closed"
    if (proxy-mask & NetworkService.PROXY-RESOLVE) != 0: return super host
    return dns-module.dns-lookup-multi host --network=this

  quarantine -> none:
    if (proxy-mask & NetworkService.PROXY-QUARANTINE) == 0: return
    (client_ as NetworkServiceClientBase).quarantine name

  udp-open --port/int?=null -> udp.Socket:
    if is-closed: throw "Network closed"
    if (proxy-mask & NetworkService.PROXY-UDP) != 0: return super --port=port
    return udp-module.Socket this "0.0.0.0" (port ? port : 0)

  udp-open-multicast -> udp.MulticastSocket
      --port/int?=null
      --if-addr/IpAddress?=null
      --reuse-address/bool=true
      --reuse-port/bool=false
      --loopback/bool=true
      --ttl/int=1:
    if is-closed: throw "Network closed"
    if (proxy-mask & NetworkService.PROXY-UDP) != 0:
      return super
          --port=port
          --if-addr=if-addr
          --reuse-address=reuse-address
          --reuse-port=reuse-port
          --loopback=loopback
          --ttl=ttl
    return udp-module.Socket.multicast this
        --port=port
        --if-addr=if-addr
        --reuse-address=reuse-address
        --reuse-port=reuse-port
        --loopback=loopback
        --ttl=ttl

  udp-open-multicast -> udp.MulticastSocket
      address/IpAddress
      port/int
      --if-addr/IpAddress?=null
      --reuse-address/bool=true
      --reuse-port/bool=false
      --loopback/bool=true
      --ttl/int=1:
    if is-closed: throw "Network closed"
    if (proxy-mask & NetworkService.PROXY-UDP) != 0:
      return super
          address
          port
          --if-addr=if-addr
          --reuse-address=reuse-address
          --reuse-port=reuse-port
          --loopback=loopback
          --ttl=ttl
    socket := udp-module.Socket.multicast this
        --port=port
        --if-addr=if-addr
        --reuse-address=reuse-address
        --reuse-port=reuse-port
        --loopback=loopback
        --ttl=ttl
    is-member := false
    try:
      socket.multicast-add-membership address
      is-member = true
    finally:
      if not is-member: socket.close
    return socket

  tcp-connect host/string port/int -> tcp.Socket:
    ips := resolve host
    return tcp-connect
        SocketAddress
            dns-module.select-random-ip_ host ips
            port

  tcp-connect address/net.SocketAddress -> tcp.Socket:
    if is-closed: throw "Network closed"
    if (proxy-mask & NetworkService.PROXY-TCP) != 0: return super address
    result := tcp-module.TcpSocket this
    result.connect address.ip.stringify address.port
    return result

  tcp-listen port/int -> tcp.ServerSocket:
    if is-closed: throw "Network closed"
    if (proxy-mask & NetworkService.PROXY-TCP) != 0: return super port
    result := tcp-module.TcpServerSocket this
    result.listen "0.0.0.0" port
    return result

  on-notified_ notification/any -> none:
    if notification == NetworkService.NOTIFY-CLOSED: close-handle_
