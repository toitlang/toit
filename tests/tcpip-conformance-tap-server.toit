// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import encoding.hex as hex
import encoding.json
import host.file

import net.tcpip show Ipv4Configuration LinkEvent TapLink TcpConnection TcpPolicy
import net.tcpip.effects show *
import net.tcpip.reactor-wakeup show ReactorWakeup_
import net.tcpip.tcp show STATE-ESTABLISHED

import .tcpip-conformance-support show ConformanceStack
import .tcpip-conformance-support show conformance-tcp-policy parse-conformance-ipv4
import .tcpip-conformance-support show perform-conformance-command validate-conformance-document
import .tcpip-conformance-control show ConformanceControl
import .tcpip-conformance-control show conformance-completion-frame

main arguments:
  if arguments.size != 2:
    throw "Usage: tcpip-conformance-tap-server.toit INTERFACE SCENARIOS"
  document/Map := json.decode (file.read-contents arguments[1])
  validate-conformance-document document
  fixture/Map := document["fixture"]
  expected-entries/List := fixture["expected_server"]
  expected-by-port := {:}
  actual-by-port := {:}
  expected-close-total := 0
  network-error-expectations := Deque
  scenarios/List := document["scenarios"]
  scenarios.do: | scenario/Map |
    steps/List := scenario["steps"]
    steps.do: | step/Map |
      if step["op"] == "expect_event" and step["kind"] == "network_error":
        network-error-expectations.add step
  expected-entries.do: | value |
    entry/Map := value
    port/int := entry["source_port"]
    if expected-by-port.contains port: throw "DUPLICATE_EXPECTED_SOURCE_PORT"
    counts := [
      entry["accepted"] as int,
      entry["readable"] as int,
      entry["reset_closed"] as int,
      entry.get "writable" --if-absent=: 0,
      entry.get "eof" --if-absent=: 0,
      entry.get "graceful_closed" --if-absent=: 0,
      entry.get "aborted" --if-absent=: 0,
    ]
    expected-by-port[port] = counts
    actual-by-port[port] = [0, 0, 0, 0, 0, 0, 0]
    expected-close-total += counts[2] + counts[5] + counts[6]
  local-mac := hex.decode (fixture["sut_mac"] as string)
  peer-mac := hex.decode (fixture["peer_mac"] as string)
  local-ip := parse-conformance-ipv4 (fixture["sut_ip"] as string)
  port/int := fixture["listen_port"]
  policy := conformance-tcp-policy fixture

  link := TapLink arguments[0]
  if link.mtu != fixture["mtu"]:
    throw "CONFORMANCE_MTU_MISMATCH"
  stack := TapConformanceStack local-mac
      --isn=(fixture["server_isn"] as int)
      --step=(fixture["server_isn_step"] as int)
      --mtu=link.mtu
      --ipv4=(Ipv4Configuration local-ip (fixture["prefix_length"] as int))
      --tcp-policy=policy
  listener := stack.tcp-listen port
  effects := Effects
  effects.notify-write-progress = true
  effects.notify-read-progress = true
  wakeup := ReactorWakeup_
  link.attach-wakeup wakeup
  close-total := 0
  connections := {:}
  control := ConformanceControl document
  on-event := :: | event |
    if event is TcpAcceptableEffect:
      connection := stack.tcp-accept listener
      if not connection: throw "MISSING_ACCEPTED_CONNECTION"
      increment-count_ expected-by-port actual-by-port connection 0
      if connections.contains connection.remote-port:
        throw "DUPLICATE_CONFORMANCE_CONNECTION"
      connections[connection.remote-port] = connection
    else if event is TcpReadableEffect:
      increment-count_ expected-by-port actual-by-port event.connection 1
    else if event is TcpClosedEffect:
      index := event.reason == "reset" ? 2 : event.reason == "closed" ? 5 : 6
      if index == 6 and event.reason != "aborted": throw "UNEXPECTED_TCP_CLOSE"
      increment-count_ expected-by-port actual-by-port event.connection index
      connections.remove event.connection.remote-port
      close-total++
    else if event is TcpWritableEffect:
      increment-count_ expected-by-port actual-by-port event.connection 3
    else if event is TcpEofEffect:
      increment-count_ expected-by-port actual-by-port event.connection 4
    else if event is TcpNetworkErrorEffect:
      if network-error-expectations.is-empty:
        throw "UNEXPECTED_TCP_NETWORK_ERROR"
      expected/Map := network-error-expectations.remove-first
      source-port/int := expected["source_port"]
      connection/TcpConnection? := connections.get source-port --if-absent=: null
      if not connection or event.connection != connection:
        throw "UNEXPECTED_TCP_NETWORK_ERROR_CONNECTION"
      if connection.state != STATE-ESTABLISHED:
        throw "TCP_NETWORK_ERROR_CHANGED_STATE"
      if event.icmp-type != expected["icmp_type"] or
          event.icmp-code != expected["icmp_code"]:
        throw "UNEXPECTED_TCP_NETWORK_ERROR_CLASS"
      sequence := resolve-server-sequence_ expected["quoted_sequence"] source-port stack.server-isn-by-port
      if event.quoted-sequence != sequence:
        throw "UNEXPECTED_TCP_NETWORK_ERROR_SEQUENCE"
      mtu/int? := expected.contains "next_hop_mtu"
          ? expected["next_hop_mtu"]
          : null
      if event.next-hop-mtu != mtu:
        throw "UNEXPECTED_TCP_NETWORK_ERROR_MTU"
    else:
      throw "UNEXPECTED_TCP_EVENT"

  try:
    stack.set-link-up true Time.monotonic-us effects
    dispatch-effects_ link effects on-event
    print "TCPIP_CONFORMANCE_TAP_READY"
    with-timeout --ms=45_000:
      while true:
        stack.handle-timeouts Time.monotonic-us effects
        dispatch-effects_ link effects on-event
        event := link.poll-event
        if not event:
          if link.is-closed: throw "TAP_CLOSED"
          wakeup.wait --deadline=stack.next-deadline
          continue
        if event.kind == LinkEvent.LINK-STATE:
          stack.set-link-up event.connected Time.monotonic-us effects
          dispatch-effects_ link effects on-event
          continue
        frame := event.frame
        if not frame: throw "MISSING_FRAME"
        try:
          if step := control.prepare frame:
            connection/TcpConnection? := connections.get step["source_port"] --if-absent=: null
            if not connection: throw "MISSING_CONFORMANCE_COMMAND_CONNECTION"
            perform-conformance-command stack connection step Time.monotonic-us effects
            if not (link.try-transmit control.complete): throw "CONTROL_REPLY_SEND_FAILED"
            dispatch-effects_ link effects on-event
            continue
          final-close-was-seen := close-total == expected-close-total
          stack.handle-frame frame Time.monotonic-us effects
          dispatch-effects_ link effects on-event
          // The final barrier response follows the last expected close.
          if final-close-was-seen: break
        finally:
          link.release-frame
    expected-by-port.do: | source-port expected-counts/List |
      actual-counts/List := actual-by-port[source-port]
      7.repeat: | index |
        if actual-counts[index] != expected-counts[index]:
          throw "CONFORMANCE_SERVER_COUNT_MISMATCH port $source-port expected $expected-counts actual $actual-counts"
    if stack.tcp-connection-count != 0 or listener.half-open-count != 0 or listener.pending-count != 0:
      throw "UNEXPECTED_LIVE_CONFORMANCE_TCP_STATE"
    if not control.done: throw "MISSING_CONFORMANCE_COMMANDS"
    if not network-error-expectations.is-empty:
      throw "MISSING_TCP_NETWORK_ERROR"
    // The peer accepts success only after this ordered marker. Any surplus
    // Stack transmission dispatched above necessarily reaches it first.
    if not (link.try-transmit (conformance-completion-frame peer-mac local-mac)):
      throw "COMPLETION_SEND_FAILED"
    print "TCPIP_CONFORMANCE_TAP_PASS"
  finally:
    try:
      stack.discard-all Time.monotonic-us effects --no-send-resets
    finally:
      link.close

class TapConformanceStack extends ConformanceStack:
  server-isn-by-port/Map := {:}

  constructor mac/ByteArray --mtu/int --ipv4/Ipv4Configuration --tcp-policy/TcpPolicy
      --isn/int --step/int:
    super mac --mtu=mtu --ipv4=ipv4 --tcp-policy=tcp-policy --isn=isn --step=step

  tcp-initial-sequence local/ByteArray local-port/int remote/ByteArray remote-port/int now-us/int -> int:
    result := super local local-port remote remote-port now-us
    server-isn-by-port[remote-port] = result
    return result

dispatch-effects_ link/TapLink effects/Effects on-event/Lambda -> none:
  effects.drain: | effect |
    if effect is TransmitEffect:
      if not (link.try-transmit effect.frame --length=effect.length): throw "TAP_SEND_FAILED"
    else:
      on-event.call effect

increment-count_ expected-by-port/Map actual-by-port/Map connection/TcpConnection index/int -> none:
  source-port := connection.remote-port
  expected/List? := expected-by-port.get source-port --if-absent=: null
  if not expected: throw "UNEXPECTED_CONFORMANCE_SOURCE_PORT"
  actual/List := actual-by-port[source-port]
  actual[index]++
  if actual[index] > expected[index]: throw "TOO_MANY_CONFORMANCE_EVENTS"

resolve-server-sequence_ specification source-port/int server-isn-by-port/Map -> int:
  if specification is int: return specification
  map/Map := specification
  if map["ref"] != "server_isn": throw "UNKNOWN_SERVER_SEQUENCE_REFERENCE"
  isn := server-isn-by-port.get source-port --if-absent=: throw "MISSING_SERVER_ISN"
  return (isn + (map.get "add" --if-absent=: 0)) & 0xffff_ffff
