// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import io show BIG-ENDIAN
import net show IpAddress
import net.tcpip.checksum show internet-checksum internet-checksum-sum_
import net.tcpip.configuration show Ipv4Configuration
import net.tcpip.dhcp4-server show DhcpServerConfig
import net.tcpip.effects show *
import net.tcpip.packet show PacketView
import net.tcpip.stack show Stack
import net.tcpip.tcp show *
import net.tcpip.tcp-listener show TcpListener
import net.tcpip.udp show UdpEndpoint

/**
Changes, drops and repeats the frames between two stacks.

An exception in the stack would close the network of the device. No frame may
  thus cause one, and the state must stay within its limits. The random numbers
  are always the same. A failure can be repeated with its seed as argument.
*/
main args:
  if args.size == 1:
    run (int.parse args[0])
    return
  8.repeat: run it
  print "OK"

run seed/int -> none:
  world := World seed
  exception := catch --trace:
    300.repeat: world.round
    world.finish
  if exception: throw "seed $seed: $exception"

class Random:
  state_/int := ?
  constructor .state_:

  below limit/int -> int:
    state_ = state_ * 6364136223846793005 + 1442695040888963407
    return ((state_ >>> 33) & 0x7fff_ffff) % limit

  one-in count/int -> bool: return (below count) == 0

class Host:
  stack/Stack
  effects/Effects := Effects
  ipv4-peer/ByteArray
  ipv6-peer/ByteArray
  listener/TcpListener
  endpoint/UdpEndpoint
  connections/List := []

  constructor id/int now/int --policy/TcpPolicy --dhcp/bool:
    peer := 3 - id
    ipv4-peer = #[10, 0, 0, peer]
    ipv6-peer = (IpAddress.parse "2001:db8::$peer").raw
    configuration := Ipv4Configuration #[10, 0, 0, id] 24
    stack = Stack #[2, 0, 0, 0, 0, id] --ipv4=(dhcp ? null : configuration) --tcp-policy=policy
    listener = stack.tcp-listen 80
    endpoint = stack.udp-bind 7000
    stack.set-link-up true now effects
    stack.enable-ipv6 now effects --address=(IpAddress.parse "2001:db8::$id").raw

class World:
  random/Random
  a/Host
  b/Host
  now/int := 1_000_000
  noise/bool := true
  recorded_/List := []

  constructor seed/int:
    random = Random seed
    policy := TcpPolicy --receive-capacity=[1460, 5840, 0xffff][random.below 3]
    dhcp := seed % 2 == 1
    a = Host 1 now --policy=policy --dhcp=dhcp
    b = Host 2 now --policy=policy --no-dhcp
    if dhcp:
      b.stack.start-dhcp-server now b.effects --config=(DhcpServerConfig --lease-seconds=60)
      a.stack.start-dhcp now a.effects

  round -> none:
    use a
    use b
    exchange
    advance (random.below (random.one-in 10 ? 5_000_000 : 50_000))

  /** Without more noise, all connections come to an end. */
  finish -> none:
    noise = false
    [a, b].do: | host/Host |
      host.stack.tcp-connections_.copy.do: | connection/TcpConnection |
        host.stack.tcp-close connection now host.effects
    400.repeat:
      exchange
      advance 1_000_000
    expect-equals 0 a.stack.tcp-connection-count
    expect-equals 0 b.stack.tcp-connection-count

  advance us/int -> none:
    now += us
    [a, b].do: | host/Host |
      host.stack.handle-timeouts now host.effects
      check host

  /** Does something that an application could do. */
  use host/Host -> none:
    stack := host.stack
    effects := host.effects
    action := random.below 8
    if action == 0 and host.connections.size < 4:
      peer := random.one-in 2 ? host.ipv4-peer : host.ipv6-peer
      // There is no route as long as the address is missing.
      catch: host.connections.add (stack.tcp-connect peer 80 now effects)
    else if action == 1:
      if connection := stack.tcp-accept host.listener: host.connections.add connection
    else if action == 2:
      peer := random.one-in 2 ? host.ipv4-peer : host.ipv6-peer
      stack.udp-send-to host.endpoint peer 7000 (ByteArray (random.below 4000)) now effects
      while stack.udp-receive host.endpoint: null
    else if action == 3:
      host.connections.do: if random.one-in 8: stack.tcp-close it now effects
    else if action == 4:
      host.connections.do: if random.one-in 8: stack.tcp-close-write it now effects
    else if action == 5:
      host.connections.do: stack.tcp-read it now effects --max-size=(1 + (random.below 6000))
    else:
      host.connections.do: | connection/TcpConnection |
        catch --unwind=(: it != "NOT_CONNECTED" and it != "WRITE_CLOSED"):
          stack.tcp-write connection (ByteArray 1 + (random.below 4000)) now effects
    host.connections.filter --in-place: it.is-open

  exchange -> none:
    transfer a b
    transfer b a

  transfer from/Host to/Host -> none:
    frames := []
    from.effects.drain: if it is TransmitEffect: frames.add it.frame
    frames.do: | frame/ByteArray |
      if noise:
        if random.one-in 20: recorded_.add frame
        if recorded_.size > 40: recorded_.remove --at=0
        if random.one-in 3: deliver to (mutate frame)
        if recorded_.size > 0 and random.one-in 6: deliver to (mutate recorded_[random.below recorded_.size])
        if random.one-in 40: continue.do  // Lost.
      deliver to frame

  deliver host/Host frame/ByteArray -> none:
    host.stack.handle-frame frame now host.effects
    check host

  check host/Host -> none:
    stack := host.stack
    expect stack.neighbor-count <= 16
    expect stack.time-wait-count <= 16
    expect stack.ipv4-reassembly-bytes <= 16384
    stack.tcp-connections_.do: | connection/TcpConnection |
      expect 0 <= connection.receive-window_ <= 0xffff
      expect-equals connection.flight-bytes_
          connection.flights_.reduce --initial=0: | sum flight | sum + flight.payload-size
      expect connection.unsent-bytes_ >= 0

  mutate frame/ByteArray -> ByteArray:
    result := frame.copy
    if random.one-in 5: result = result[..random.below frame.size].copy
    if random.one-in 8: result += ByteArray (random.below 40): random.below 256
    if result.size < 15: return result
    (1 + (random.below 3)).repeat:
      // Most of the interesting bytes are in the headers.
      at := 14 + (random.below (min 90 (result.size - 14)))
      kind := random.below 3
      if kind == 0: result[at] = random.below 256
      else if kind == 1: result[at] = [0, 1, 2, 4, 8, 20, 64, 127, 128, 255][random.below 10]
      else: result[at] ^= 1 << (random.below 8)
    if not random.one-in 8: repair-checksums result
    return result

/** Makes sure that a changed frame isn't just dropped because of its checksum. */
repair-checksums frame/ByteArray -> none:
  type := BIG-ENDIAN.uint16 frame 12
  at := 14
  end := 14
  protocol := 0
  addresses := 0
  if type == 0x800 and frame.size >= 34:
    at += (frame[14] & 15) * 4
    end += BIG-ENDIAN.uint16 frame 16
    if not 34 <= at <= end <= frame.size: return
    protocol = frame[23]
    addresses = 26
    BIG-ENDIAN.put-uint16 frame 24 0
    BIG-ENDIAN.put-uint16 frame 24 (internet-checksum (PacketView frame --from=14 --to=at))
  else if type == 0x86dd and frame.size >= 54:
    at += 40
    end = at + (BIG-ENDIAN.uint16 frame 18)
    if end > frame.size: return
    protocol = frame[20]
    addresses = 22
  offset := {1: 2, 6: 16, 17: 6, 58: 2}.get protocol
  if not offset or at + offset + 2 > end: return
  sum := 0
  if protocol != 1:
    sum = internet-checksum-sum_ frame addresses (type == 0x800 ? 34 : 54) protocol
    sum += end - at
    if sum > 0xffff: sum -= 0xffff
  BIG-ENDIAN.put-uint16 frame (at + offset) 0
  BIG-ENDIAN.put-uint16 frame (at + offset) (0xffff - (internet-checksum-sum_ frame at end sum))
