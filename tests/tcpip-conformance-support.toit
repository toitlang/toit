// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Support code for the deterministic TCP conformance runner.

Validates the closed v1 corpus schema in `tests/conformance/` and executes
  scenarios against a fresh synchronous $Stack driven by a virtual clock.
  Transmissions and typed events are consumed from one ordered observation
  queue in the exact order the stack appended them to its $Effects.

The fixture supplies the addresses, MTU, listener, receive window, ACK
  timing, challenge limits and a deterministic ISN sequence. A one-segment
  initial congestion window lets the peer exercise Limited Transmit. The
  harness subscribes to write progress even without a blocked writer.
*/

import encoding.hex as hex
import io show BIG-ENDIAN

import net.tcpip.configuration show Ipv4Configuration
import net.tcpip.effects show *
import net.tcpip.packet show PacketView
import net.tcpip.stack show Stack
import net.tcpip.tcp show TcpConnection TcpPolicy STATE-CLOSED state-name
import net.tcpip.tcp-listener show TcpListener
import net.tcpip.checksum show internet-checksum
import net.tcpip.wire.arp as arp
import net.tcpip.wire.ethernet as ethernet
import net.tcpip.wire.ipv4 as ipv4
import net.tcpip.wire.tcp as tcp

UINT16-MAX_ ::= 0xffff
UINT32-MAX_ ::= 0xffff_ffff

/** Identifies application commands in the test corpus. */
is-conformance-command operation/string -> bool:
  return operation == "write" or operation == "read" or
      operation == "close_write" or operation == "abort"

/**
Builds the fixture policy with a one-segment initial congestion window so
  the peer can observe Limited Transmit.
*/
conformance-tcp-policy fixture/Map -> TcpPolicy:
  return TcpPolicy
      --initial-segments=1
      --receive-capacity=(required-int_ fixture "receive_capacity")
      --delayed-ack-us=(required-int_ fixture "delayed_ack_us")
      --challenge-ack-burst=(required-int_ fixture "challenge_ack_burst")
      --challenge-ack-refill-us=(required-int_ fixture "challenge_ack_refill_us")

/** Executes one application command, checking read bytes and abort cleanup. */
perform-conformance-command stack/Stack connection/TcpConnection step/Map now-us/int effects/Effects -> none:
  operation := step["op"]
  if operation == "write":
    payload := hex.decode (required-string_ step "payload")
    count := stack.tcp-write connection payload now-us effects
    if count != payload.size: throw "CONFORMANCE_WRITE_SHORT_$(count)_OF_$(payload.size)"
  else if operation == "read":
    payload := stack.tcp-read connection now-us effects --max-size=4096
    if not payload or payload.is-empty: throw "CONFORMANCE_READ_MISMATCH"
    require-bytes-equal_ (hex.decode (required-string_ step "payload")) payload "READ"
  else if operation == "close_write":
    stack.tcp-close-write connection now-us effects
  else if operation == "abort":
    stack.tcp-abort connection now-us effects --reason="aborted"
    if connection.state != STATE-CLOSED or connection.unread-bytes != 0 or
        connection.send-free-bytes != connection.policy.send-capacity or
        connection.next-deadline or stack.tcp-contains-connection connection:
      throw "CONFORMANCE_ABORT_RETAINED_STATE"
  else:
    throw "UNKNOWN_CONFORMANCE_COMMAND"

// --- Document validation ------------------------------------------------------

/** Validates the complete closed v1 TCP conformance document before use. */
validate-conformance-document document/Map -> none:
  validate-keys_ document ["version", "fixture", "scenarios"]
  if (required-int_ document "version") != 1:
    throw "UNSUPPORTED_CONFORMANCE_VERSION"
  fixture := required_ document "fixture"
  if fixture is not Map: throw "INVALID_CONFORMANCE_FIXTURE"
  validate-fixture_ fixture
  scenarios := required_ document "scenarios"
  if scenarios is not List or scenarios.is-empty:
    throw "INVALID_CONFORMANCE_SCENARIOS"
  names := {:}
  scenarios.do: | value |
    if value is not Map: throw "INVALID_CONFORMANCE_SCENARIO"
    validate-scenario_ value
    name := required-string_ value "name"
    if names.contains name: throw "DUPLICATE_CONFORMANCE_SCENARIO_$name"
    names[name] = true

validate-fixture_ fixture/Map -> none:
  validate-keys_ fixture [
    "sut_mac",
    "sut_ip",
    "peer_mac",
    "peer_ip",
    "prefix_length",
    "mtu",
    "listen_port",
    "server_isn",
    "server_isn_step",
    "receive_capacity",
    "delayed_ack_us",
    "challenge_ack_burst",
    "challenge_ack_refill_us",
    "expected_server",
  ]
  validate-mac_ fixture "sut_mac"
  validate-mac_ fixture "peer_mac"
  parse-conformance-ipv4 (required-string_ fixture "sut_ip")
  parse-conformance-ipv4 (required-string_ fixture "peer_ip")
  required-int-range_ fixture "prefix_length" 0 32
  required-int-range_ fixture "mtu" 68 UINT16-MAX_
  required-int-range_ fixture "listen_port" 1 UINT16-MAX_
  required-int-range_ fixture "server_isn" 0 UINT32-MAX_
  required-int-range_ fixture "server_isn_step" 1 UINT32-MAX_
  required-int-range_ fixture "receive_capacity" 1 UINT16-MAX_
  required-int-range_ fixture "delayed_ack_us" 0 499_999
  required-int-range_ fixture "challenge_ack_burst" 1 64
  required-int-range_ fixture "challenge_ack_refill_us" 1_000 UINT32-MAX_
  expected := required_ fixture "expected_server"
  if expected is not List or expected.is-empty:
    throw "INVALID_CONFORMANCE_EXPECTED_SERVER"
  ports := {:}
  expected-closes := 0
  expected.do: | value |
    if value is not Map: throw "INVALID_CONFORMANCE_EXPECTED_ENTRY"
    validate-keys_ value [
      "source_port",
      "accepted",
      "readable",
      "reset_closed",
      "writable",
      "eof",
      "graceful_closed",
      "aborted",
    ]
    port := required-int-range_ value "source_port" 1 UINT16-MAX_
    if ports.contains port: throw "DUPLICATE_CONFORMANCE_SOURCE_PORT_$port"
    ports[port] = true
    accepted := required-nonnegative-int_ value "accepted"
    required-nonnegative-int_ value "readable"
    if value.contains "writable": required-nonnegative-int_ value "writable"
    if value.contains "eof": required-nonnegative-int_ value "eof"
    graceful := optional-int_ value "graceful_closed" 0
    aborted := optional-int_ value "aborted" 0
    if graceful < 0 or aborted < 0: throw "INVALID_CONFORMANCE_CLOSE_COUNT"
    resets := required-nonnegative-int_ value "reset_closed"
    if graceful > accepted or aborted > accepted - graceful or
        resets != accepted - graceful - aborted:
      throw "INCOMPLETE_CONFORMANCE_CONNECTION_LIFETIME"
    expected-closes += accepted
  if expected-closes == 0: throw "MISSING_CONFORMANCE_TERMINAL_CLOSE"

validate-scenario_ scenario/Map -> none:
  validate-keys_ scenario ["name", "steps"]
  name := required-string_ scenario "name"
  if name.size == 0: throw "EMPTY_CONFORMANCE_SCENARIO_NAME"
  steps := required_ scenario "steps"
  if steps is not List or steps.is-empty: throw "INVALID_CONFORMANCE_STEPS"
  captures := {:}
  accepted-port/int? := null
  preceding-admitted-transmission := false
  steps.do: | value |
    if value is not Map: throw "INVALID_CONFORMANCE_STEP"
    validate-step_ value captures
    operation/string := value["op"]
    if operation == "inject_icmp_error" and not preceding-admitted-transmission:
      throw "ICMP_ERROR_REQUIRES_PRECEDING_ADMITTED_TRANSMISSION"
    if operation == "accept":
      accepted-port = value.get "source_port" --if-absent=: null
    else if operation == "expect_event" and value["kind"] == "closed":
      accepted-port = null
    else if operation == "expect_event" and
        value["kind"] == "network_error" and
        value["source_port"] != accepted-port:
      throw "NETWORK_ERROR_REQUIRES_MATCHING_CONFORMANCE_HANDLE"
    else if (is-conformance-command operation) and value["source_port"] != accepted-port:
      throw "COMMAND_REQUIRES_MATCHING_CONFORMANCE_HANDLE"
    if operation == "abort": accepted-port = null
    preceding-admitted-transmission = operation == "expect_tx" and
        (value.get "admission" --if-absent=: "none") == "accept"

SEGMENT-KEYS_ ::= [
  "op",
  "source_port",
  "destination_port",
  "sequence",
  "acknowledgment",
  "flags",
  "window",
  "mss",
  "urgent_pointer",
  "payload",
]

TRANSMISSION-KEYS_ ::= SEGMENT-KEYS_ + ["admission", "tap_timeout_ms"]

validate-step_ step/Map captures/Map -> none:
  operation := required-string_ step "op"
  if operation == "inject":
    validate-keys_ step SEGMENT-KEYS_
    required-int-range_ step "source_port" 1 UINT16-MAX_
    optional-int-range_ step "destination_port" 1 UINT16-MAX_
    validate-word32-specification_ (required_ step "sequence") false captures
    validate-word32-specification_ (required_ step "acknowledgment") false captures
    validate-flags_ (required_ step "flags")
    required-int-range_ step "window" 0 UINT16-MAX_
    optional-int-range_ step "mss" 1 UINT16-MAX_
    optional-int-range_ step "urgent_pointer" 0 UINT16-MAX_
    optional-hex_ step "payload"
    return
  if operation == "expect_tx":
    validate-keys_ step TRANSMISSION-KEYS_
    validate-word16-specification_ (required_ step "source_port") true false captures
    validate-word16-specification_ (required_ step "destination_port") true false captures
    validate-word32-specification_ (required_ step "sequence") true captures
    validate-word32-specification_ (required_ step "acknowledgment") true captures
    validate-flags_ (required_ step "flags")
    required-int-range_ step "window" 0 UINT16-MAX_
    optional-int-range_ step "mss" 1 UINT16-MAX_
    optional-int-range_ step "urgent_pointer" 0 UINT16-MAX_
    optional-hex_ step "payload"
    admission := optional-string_ step "admission" "none"
    if admission != "none" and admission != "accept" and admission != "accept_drop":
      throw "UNKNOWN_ADMISSION_$admission"
    if step.contains "tap_timeout_ms":
      required-int-range_ step "tap_timeout_ms" 1 60_000
    return
  if operation == "inject_icmp_error":
    validate-keys_ step ["op", "icmp_type", "icmp_code", "next_hop_mtu"]
    validate-icmp-error-kind_ step
    return
  if operation == "expect_event":
    kind := required-string_ step "kind"
    if kind == "network_error":
      validate-keys_ step [
        "op", "kind", "source_port", "icmp_type", "icmp_code",
        "quoted_sequence", "next_hop_mtu",
      ]
      required-int-range_ step "source_port" 1 UINT16-MAX_
      validate-icmp-error-kind_ step
      quoted-sequence := required_ step "quoted_sequence"
      validate-word32-specification_ quoted-sequence false captures
      if quoted-sequence is Map and quoted-sequence["ref"] != "server_isn":
        throw "UNSUPPORTED_NETWORK_ERROR_SEQUENCE_REFERENCE"
      return
    validate-keys_ step ["op", "kind", "reason"]
    if kind == "closed":
      reason := required-string_ step "reason"
      if reason.size == 0: throw "EMPTY_CONFORMANCE_CLOSE_REASON"
    else:
      if kind != "acceptable" and kind != "readable" and kind != "writable" and kind != "eof":
        throw "UNKNOWN_EVENT_$kind"
      if step.contains "reason": throw "UNEXPECTED_CONFORMANCE_REASON"
    return
  if operation == "accept":
    validate-keys_ step ["op", "as", "source_port"]
    if (required-string_ step "as") != "connection": throw "UNKNOWN_HANDLE"
    optional-int-range_ step "source_port" 1 UINT16-MAX_
    return
  if operation == "write" or operation == "read":
    validate-keys_ step ["op", "source_port", "payload"]
    required-int-range_ step "source_port" 1 UINT16-MAX_
    payload := required-string_ step "payload"
    optional-hex_ step "payload"
    if not 2 <= payload.size <= 8192: throw "INVALID_CONFORMANCE_PAYLOAD_SIZE"
    return
  if operation == "close_write" or operation == "abort":
    validate-keys_ step ["op", "source_port"]
    required-int-range_ step "source_port" 1 UINT16-MAX_
    return
  if operation == "advance":
    validate-keys_ step ["op", "to_us"]
    required-nonnegative-int_ step "to_us"
    return
  if operation == "expect_quiet":
    validate-keys_ step ["op", "until_us", "tap_ms"]
    if step.contains "until_us": required-nonnegative-int_ step "until_us"
    if step.contains "tap_ms": required-int-range_ step "tap_ms" 0 60_000
    return
  if operation == "assert":
    validate-keys_ step ["op", "target", "equals"]
    target := required-string_ step "target"
    if target == "connection.state":
      state := required-string_ step "equals"
      if state.size == 0: throw "EMPTY_CONFORMANCE_STATE"
    else if target == "stack.tcp_connection_count" or
        target == "connection.receive_window" or
        target == "connection.send_mss":
      required-nonnegative-int_ step "equals"
    else:
      throw "UNKNOWN_ASSERTION_$target"
    return
  throw "UNKNOWN_CONFORMANCE_OPERATION_$operation"

validate-icmp-error-kind_ step/Map -> none:
  type := required-int-range_ step "icmp_type" 0 0xff
  code := required-int-range_ step "icmp_code" 0 0xff
  if type != 3 and type != 11 and type != 12:
    throw "UNSUPPORTED_CONFORMANCE_ICMP_TYPE"
  if (type == 3 and code > 15) or (type == 11 and code > 1) or
      (type == 12 and code > 2):
    throw "UNSUPPORTED_CONFORMANCE_ICMP_CODE"
  if step.contains "next_hop_mtu":
    if type != 3 or code != 4: throw "UNEXPECTED_CONFORMANCE_NEXT_HOP_MTU"
    required-int-range_ step "next_hop_mtu" 68 UINT16-MAX_

validate-word16-specification_ specification allow-capture/bool allow-zero/bool
    captures/Map -> none:
  if specification is int:
    minimum := allow-zero ? 0 : 1
    if not minimum <= specification <= UINT16-MAX_:
      throw "INVALID_CONFORMANCE_WORD16"
    return
  validate-reference-specification_ specification allow-capture captures

validate-word32-specification_ specification allow-capture/bool captures/Map -> none:
  if specification is int:
    if not 0 <= specification <= UINT32-MAX_:
      throw "INVALID_CONFORMANCE_WORD32"
    return
  validate-reference-specification_ specification allow-capture captures

validate-reference-specification_ specification allow-capture/bool captures/Map -> none:
  if specification is not Map:
    throw "INVALID_CONFORMANCE_INTEGER_SPECIFICATION"
  if specification.contains "capture":
    if not allow-capture: throw "UNEXPECTED_CONFORMANCE_CAPTURE"
    validate-keys_ specification ["capture"]
    name := required-string_ specification "capture"
    if name.size == 0: throw "EMPTY_CONFORMANCE_CAPTURE"
    if captures.contains name: throw "DUPLICATE_CAPTURE_$name"
    captures[name] = true
    return
  validate-keys_ specification ["ref", "add"]
  name := required-string_ specification "ref"
  if name.size == 0: throw "EMPTY_CONFORMANCE_REFERENCE"
  if not captures.contains name: throw "MISSING_CAPTURE_$name"
  if specification.contains "add": required-int_ specification "add"

validate-flags_ value -> none:
  if value is not List: throw "INVALID_CONFORMANCE_FLAGS"
  seen := {:}
  value.do: | flag |
    if flag is not string: throw "INVALID_CONFORMANCE_FLAG"
    if flag != "fin" and flag != "syn" and flag != "rst" and
        flag != "psh" and flag != "ack" and flag != "urg":
      throw "UNKNOWN_TCP_FLAG_$flag"
    if seen.contains flag: throw "DUPLICATE_TCP_FLAG_$flag"
    seen[flag] = true

validate-mac_ map/Map key/string -> none:
  value := required-string_ map key
  if value.size != 12: throw "INVALID_CONFORMANCE_MAC_$key"
  bytes := hex.decode value
  if bytes.size != 6: throw "INVALID_CONFORMANCE_MAC_$key"

optional-hex_ map/Map key/string -> none:
  if not map.contains key: return
  value := required-string_ map key
  if value.size % 2 != 0: throw "INVALID_CONFORMANCE_HEX_$key"
  hex.decode value

// --- Execution ----------------------------------------------------------------

/** One decoded TCP transmission of the stack under test. */
class Transmission_:
  bytes/ByteArray
  ip/ipv4.Packet
  segment/tcp.Packet

  constructor .bytes .ip .segment:

  describe -> string:
    ports := "$(segment.source-port)>$(segment.destination-port)"
    numbers := "seq=$(segment.sequence-number) ack=$(segment.acknowledgment-number)"
    flags := "flags=$(flag-names_ segment.flags) win=$(segment.window)"
    return "$ports $numbers $flags payload=$(segment.payload-size)"

/** Supplies the fixture's deterministic sequence numbers only in tests. */
class ConformanceStack extends Stack:
  next-isn_/int := ?
  step_/int

  constructor mac/ByteArray --mtu/int --ipv4/Ipv4Configuration --tcp-policy/TcpPolicy
      --isn/int --step/int:
    next-isn_ = isn
    step_ = step
    super mac --mtu=mtu --ipv4=ipv4 --tcp-policy=tcp-policy

  tcp-initial-sequence local/ByteArray local-port/int remote/ByteArray remote-port/int now-us/int -> int:
    result := next-isn_
    next-isn_ = (result + step_) & UINT32-MAX_
    return result

/** Runs the closed v1 TCP conformance scenario model against a pure $Stack. */
class ConformanceHarness:
  fixture_/Map
  sut-mac_/ByteArray
  sut-ip_/ByteArray
  peer-mac_/ByteArray
  peer-ip_/ByteArray
  listen-port_/int
  stack/Stack
  listener/TcpListener
  now-us/int := 0
  effects_/Effects := Effects
  observations_/Deque := Deque
  captures_/Map := {:}
  connection_/TcpConnection? := null
  accepted_/Map := {:}
  last-tcp-quote_/ByteArray? := null
  identification_/int := 1

  constructor .fixture_:
    validate-fixture_ fixture_
    sut-mac_ = hex.decode (required-string_ fixture_ "sut_mac")
    peer-mac_ = hex.decode (required-string_ fixture_ "peer_mac")
    sut-ip_ = parse-conformance-ipv4 (required-string_ fixture_ "sut_ip")
    peer-ip_ = parse-conformance-ipv4 (required-string_ fixture_ "peer_ip")
    listen-port_ = required-int_ fixture_ "listen_port"
    effects_.notify-write-progress = true
    effects_.notify-read-progress = true
    policy := conformance-tcp-policy fixture_
    stack = ConformanceStack sut-mac_
        --isn=(required-int_ fixture_ "server_isn")
        --step=(required-int_ fixture_ "server_isn_step")
        --mtu=(required-int_ fixture_ "mtu")
        --ipv4=(Ipv4Configuration sut-ip_ (required-int_ fixture_ "prefix_length"))
        --tcp-policy=policy
    listener = stack.tcp-listen listen-port_ --connection-policy=policy
    stack.set-link-up true now-us effects_
    if not effects_.is-empty: throw "UNEXPECTED_CONFORMANCE_SETUP_EFFECT"
    seed-neighbor_

  /**
  Teaches the stack the peer's hardware address.

  The corpus scripts TCP only; without this the first segment would be
    queued behind an ARP request. Learning from an unsolicited reply keeps
    the setup free of transmissions.
  */
  seed-neighbor_ -> none:
    reply := ByteArray arp.ARP-IPV4-SIZE
    BIG-ENDIAN.put-uint16 reply 0 arp.HARDWARE-ETHERNET
    BIG-ENDIAN.put-uint16 reply 2 arp.PROTOCOL-IPV4
    reply[4] = 6
    reply[5] = 4
    BIG-ENDIAN.put-uint16 reply 6 arp.OPERATION-REPLY
    reply.replace 8 peer-mac_
    reply.replace 14 peer-ip_
    reply.replace 18 sut-mac_
    reply.replace 24 sut-ip_
    frame := ethernet.build sut-mac_ peer-mac_ ethernet.ETHERTYPE-ARP (PacketView reply)
    result := stack.handle-frame frame now-us effects_
    if not result.is-accepted or not effects_.is-empty or stack.neighbor-count != 1:
      throw "CONFORMANCE_NEIGHBOR_SEED_FAILED"

  /**
  Runs every step in $scenario and requires quiescent output afterward.

  Throws a string naming the one-based failing step and its operation.
  */
  run scenario/Map -> none:
    validate-scenario_ scenario
    steps/List := scenario["steps"]
    steps.size.repeat: | index |
      step/Map := steps[index]
      error := catch: run-step_ step
      if error: throw "step $(index + 1) ($(step["op"])): $error"
    if not observations_.is-empty:
      throw "UNEXPECTED_TRAILING_$(describe-observation_ observations_.first)"
    if stack.tcp-connection-count != 0 or listener.half-open-count != 0 or
        listener.pending-count != 0:
      throw "UNEXPECTED_LIVE_CONFORMANCE_TCP_STATE"

  run-step_ step/Map -> none:
    operation/string := step["op"]
    if operation == "inject":
      inject_ step
    else if operation == "expect_tx":
      expect-transmission_ step
    else if operation == "inject_icmp_error":
      inject-icmp-error_ step
    else if operation == "expect_event":
      expect-event_ step
    else if operation == "accept":
      accept_ step
    else if is-conformance-command operation:
      connection := connection_
      if not connection or connection.remote-port != step["source_port"]:
        throw "MISSING_CONFORMANCE_COMMAND_CONNECTION"
      perform-conformance-command stack connection step now-us effects_
      capture-effects_
    else if operation == "advance":
      advance-to_ (required-int_ step "to_us")
    else if operation == "expect_quiet":
      if step.contains "until_us": advance-to_ (required-int_ step "until_us")
      if not observations_.is-empty:
        throw "UNEXPECTED_$(describe-observation_ observations_.first)"
    else if operation == "assert":
      assert-state_ step
    else:
      throw "UNKNOWN_CONFORMANCE_OPERATION_$operation"

  inject_ step/Map -> none:
    // The reset-limiter corpus interleaves traffic on multiple live flows.
    port := required-int_ step "source_port"
    if (optional-int_ step "destination_port" listen-port_) == listen-port_ and accepted_.contains port:
      connection_ = accepted_[port]
    payload := step.contains "payload"
        ? hex.decode (required-string_ step "payload")
        : #[]
    maximum-segment-size/int? := step.contains "mss" ? required-int_ step "mss" : null
    segment := tcp.build
        peer-ip_
        sut-ip_
        (required-int_ step "source_port")
        (optional-int_ step "destination_port" listen-port_)
        (resolve-int_ (required_ step "sequence"))
        (resolve-int_ (required_ step "acknowledgment"))
        (flags_ (required_ step "flags"))
        (required-int_ step "window")
        (PacketView payload)
        --maximum-segment-size=maximum-segment-size
        --urgent-pointer=(optional-int_ step "urgent_pointer" 0)
    inject-ipv4_ tcp.PROTOCOL-NUMBER segment

  inject-icmp-error_ step/Map -> none:
    if not observations_.is-empty:
      throw "STALE_OBSERVATION_BEFORE_ICMP_ERROR"
    quote := last-tcp-quote_
    last-tcp-quote_ = null
    if not quote: throw "MISSING_CONFORMANCE_ICMP_QUOTE"
    message := ByteArray (8 + quote.size)
    message[0] = required-int_ step "icmp_type"
    message[1] = required-int_ step "icmp_code"
    if step.contains "next_hop_mtu":
      BIG-ENDIAN.put-uint16 message 6 (required-int_ step "next_hop_mtu")
    message.replace 8 quote
    BIG-ENDIAN.put-uint16 message 2 (internet-checksum (PacketView message))
    inject-ipv4_ ipv4.PROTOCOL-ICMP message

  inject-ipv4_ protocol/int payload/ByteArray -> none:
    packet := ipv4.build peer-ip_ sut-ip_ protocol (PacketView payload)
        --identification=identification_
    identification_ = (identification_ + 1) & 0xffff
    frame := ethernet.build sut-mac_ peer-mac_ ethernet.ETHERTYPE-IPV4 (PacketView packet)
    stack.handle-frame frame now-us effects_
    capture-effects_

  expect-transmission_ step/Map -> none:
    if observations_.is-empty: throw "MISSING_TRANSMISSION"
    observation := observations_.remove-first
    if observation is not TransmitEffect:
      throw "UNEXPECTED_EVENT_BEFORE_TRANSMISSION_$(describe-observation_ observation)"
    transmission := decode-transmission_ observation
    segment := transmission.segment
    expect-or-capture-int_ step "source_port" segment.source-port
    expect-or-capture-int_ step "destination_port" segment.destination-port
    expect-or-capture-int_ step "sequence" segment.sequence-number
    expect-or-capture-int_ step "acknowledgment" segment.acknowledgment-number
    expected-flags := flags_ (required_ step "flags")
    if expected-flags != segment.flags:
      throw "CONFORMANCE_MISMATCH_TCP_FLAGS_EXPECTED_$(flag-names_ expected-flags)_ACTUAL_$(flag-names_ segment.flags)"
    require-equal_ (required-int_ step "window") segment.window "TCP_WINDOW"
    require-equal_ (optional-int_ step "urgent_pointer" 0) segment.urgent-pointer "TCP_URGENT_POINTER"
    if step.contains "mss":
      require-equal_ (required-int_ step "mss") segment.maximum-segment-size "TCP_MSS"
      require-equal_ 24 segment.header-length "TCP_HEADER_LENGTH"
    else if segment.maximum-segment-size:
      throw "UNEXPECTED_TCP_MSS"
    else:
      require-equal_ 20 segment.header-length "TCP_HEADER_LENGTH"
    expected-payload := step.contains "payload"
        ? hex.decode (required-string_ step "payload")
        : #[]
    require-bytes-equal_ expected-payload segment.payload.copy "TCP_PAYLOAD"

    // The lean stack starts retransmission timers when it builds a segment,
    // so admission only decides whether the frame can be quoted by a later
    // ICMP error; `accept_drop` simply means the scripted peer stays silent.
    last-tcp-quote_ = null
    admission := optional-string_ step "admission" "none"
    if admission == "accept":
      if transmission.ip.header-length != ipv4.MINIMUM-HEADER-SIZE:
        throw "UNSUPPORTED_QUOTED_IPV4_HEADER_LENGTH"
      // Own only the exact quoted prefix: IPv4 header plus eight TCP bytes.
      last-tcp-quote_ = transmission.bytes[ethernet.ETHERNET-HEADER-SIZE..ethernet.ETHERNET-HEADER-SIZE + 28].copy
    else if admission != "none" and admission != "accept_drop":
      throw "UNKNOWN_ADMISSION_$admission"

  expect-event_ step/Map -> none:
    kind := required-string_ step "kind"
    if observations_.is-empty: throw "MISSING_EVENT_$kind"
    event := observations_.remove-first
    if (event-kind_ event) != kind:
      throw "UNEXPECTED_OBSERVATION_EXPECTED_EVENT_$(kind)_ACTUAL_$(describe-observation_ event)"
    if kind == "acceptable":
      if not identical event.listener listener: throw "UNEXPECTED_EVENT_LISTENER"
      return
    if connection_ and not identical event.connection connection_:
      throw "UNEXPECTED_EVENT_CONNECTION"
    if kind == "closed":
      require-equal_ (required-string_ step "reason") event.reason "CLOSE_REASON"
      accepted_.remove event.connection.remote-port
    if event is TcpNetworkErrorEffect:
      if not connection_: throw "MISSING_CONFORMANCE_NETWORK_ERROR_CONNECTION"
      require-equal_ (required-int_ step "source_port") event.connection.remote-port "NETWORK_ERROR_SOURCE_PORT"
      require-equal_ (required-int_ step "icmp_type") event.icmp-type "ICMP_TYPE"
      require-equal_ (required-int_ step "icmp_code") event.icmp-code "ICMP_CODE"
      require-equal_ (resolve-int_ (required_ step "quoted_sequence")) event.quoted-sequence "QUOTED_SEQUENCE"
      require-equal_ (step.get "next_hop_mtu" --if-absent=: null) event.next-hop-mtu "NEXT_HOP_MTU"

  accept_ step/Map -> none:
    connection := stack.tcp-accept listener
    if not connection: throw "MISSING_ACCEPTED_CONNECTION"
    if step.contains "source_port" and connection.remote-port != step["source_port"]:
      throw "CONFORMANCE_ACCEPT_PORT_MISMATCH"
    connection_ = connection
    accepted_[connection.remote-port] = connection

  assert-state_ step/Map -> none:
    target := required-string_ step "target"
    expected := required_ step "equals"
    if target == "stack.tcp_connection_count":
      require-equal_ expected stack.tcp-connection-count target
      return
    connection := connection_
    if not connection: throw "MISSING_CONNECTION_HANDLE"
    if target == "connection.state":
      require-equal_ expected (state-name connection.state) target
    else if target == "connection.receive_window":
      require-equal_ expected (connection.policy.receive-capacity - connection.unread-bytes) target
    else if target == "connection.send_mss":
      require-equal_ expected connection.send-mss target
    else:
      throw "UNKNOWN_ASSERTION_$target"

  /** Moves the clock to $target-us, running every deadline due on the way. */
  advance-to_ target-us/int -> none:
    if target-us < now-us: throw "PAST_CONFORMANCE_TIME"
    iterations := 0
    while deadline := stack.next-deadline:
      if deadline > target-us: break
      if iterations++ > 10_000: throw "CONFORMANCE_DEADLINE_LOOP"
      if deadline > now-us: now-us = deadline
      stack.handle-timeouts now-us effects_
      capture-effects_
    now-us = target-us

  capture-effects_ -> none:
    while effect := effects_.take-first: observations_.add effect

  describe-observation_ observation -> string:
    if observation is TransmitEffect:
      return "transmission $((decode-transmission_ observation).describe)"
    return describe-event_ observation

  decode-transmission_ effect/TransmitEffect -> Transmission_:
    bytes := effect.frame[..effect.length].copy
    frame := ethernet.parse (PacketView bytes)
    if not frame: throw "INVALID_ETHERNET_TRANSMISSION"
    if not frame.destination-equals peer-mac_ or not frame.source-equals sut-mac_ or
        frame.ether-type != ethernet.ETHERTYPE-IPV4:
      throw "INVALID_ETHERNET_ENVELOPE"
    packet := ipv4.parse frame.payload
    if not packet: throw "INVALID_IPV4_TRANSMISSION"
    if packet.protocol != tcp.PROTOCOL-NUMBER or
        not packet.source-equals sut-ip_ or
        not packet.destination-equals peer-ip_ or
        packet.fragmentation != 0x4000:
      throw "INVALID_IPV4_ENVELOPE"
    if not packet.checksum-valid: throw "INVALID_IPV4_CHECKSUM"
    segment := tcp.parse packet.payload
    if not segment: throw "INVALID_TCP_TRANSMISSION"
    if not segment.checksum-valid packet.source packet.destination:
      throw "INVALID_TCP_CHECKSUM"
    return Transmission_ bytes packet segment

  expect-or-capture-int_ step/Map key/string actual/int -> none:
    specification := required_ step key
    if specification is int:
      require-equal_ specification actual key
      return
    map/Map := specification
    if map.contains "capture":
      name := required-string_ map "capture"
      if captures_.contains name: throw "DUPLICATE_CAPTURE_$name"
      captures_[name] = actual
      return
    require-equal_ (resolve-int_ map) actual key

  resolve-int_ specification -> int:
    if specification is int: return specification
    map/Map := specification
    name := required-string_ map "ref"
    value := captures_.get name --if-absent=: throw "MISSING_CAPTURE_$name"
    return (value + (optional-int_ map "add" 0)) & UINT32-MAX_

/** The corpus name of $event's kind, or a description of an unexpected effect. */
event-kind_ event -> string:
  if event is TcpAcceptableEffect: return "acceptable"
  if event is TcpReadableEffect: return "readable"
  if event is TcpWritableEffect: return "writable"
  if event is TcpNetworkErrorEffect: return "network_error"
  if event is TcpEofEffect: return "eof"
  if event is TcpClosedEffect: return "closed"
  if event is TcpConnectedEffect: return "connected"
  if event is TcpListenerClosedEffect: return "listener-closed"
  return "event $event"

describe-event_ event -> string:
  kind := event-kind_ event
  if event is TcpClosedEffect: return "$kind($(event.reason))"
  return kind

FLAG-NAMES_ ::= ["fin", "syn", "rst", "psh", "ack", "urg", "ece", "cwr"]

flag-names_ flags/int -> string:
  names := []
  FLAG-NAMES_.size.repeat: | index |
    if (flags & (1 << index)) != 0: names.add FLAG-NAMES_[index]
  return names.join ","

flags_ value -> int:
  flags/List := value
  result := 0
  flags.do: | flag |
    if flag == "fin": result |= tcp.FLAG-FIN
    else if flag == "syn": result |= tcp.FLAG-SYN
    else if flag == "rst": result |= tcp.FLAG-RST
    else if flag == "psh": result |= tcp.FLAG-PSH
    else if flag == "ack": result |= tcp.FLAG-ACK
    else if flag == "urg": result |= tcp.FLAG-URG
    else: throw "UNKNOWN_TCP_FLAG_$flag"
  return result

/** Parses a canonical dotted-decimal fixture address. */
parse-conformance-ipv4 value/string -> ByteArray:
  parts := value.split "."
  if parts.size != 4: throw "INVALID_IPV4_ADDRESS"
  result := ByteArray 4
  4.repeat: | index |
    octet := int.parse parts[index]
    if not 0 <= octet <= 0xff or "$octet" != parts[index]:
      throw "INVALID_IPV4_ADDRESS"
    result[index] = octet
  return result

required_ map/Map key/string:
  return map.get key --if-absent=: throw "MISSING_CONFORMANCE_KEY_$key"

required-int_ map/Map key/string -> int:
  value := required_ map key
  if value is not int: throw "INVALID_CONFORMANCE_INT_$key"
  return value

required-int-range_ map/Map key/string minimum/int maximum/int -> int:
  value := required-int_ map key
  if not minimum <= value <= maximum:
    throw "INVALID_CONFORMANCE_RANGE_$key"
  return value

required-nonnegative-int_ map/Map key/string -> int:
  value := required-int_ map key
  if value < 0: throw "INVALID_CONFORMANCE_RANGE_$key"
  return value

optional-int_ map/Map key/string default/int -> int:
  value := map.get key --if-absent=: default
  if value is not int: throw "INVALID_CONFORMANCE_INT_$key"
  return value

optional-int-range_ map/Map key/string minimum/int maximum/int -> none:
  if not map.contains key: return
  required-int-range_ map key minimum maximum

required-string_ map/Map key/string -> string:
  value := required_ map key
  if value is not string: throw "INVALID_CONFORMANCE_STRING_$key"
  return value

optional-string_ map/Map key/string default/string -> string:
  value := map.get key --if-absent=: default
  if value is not string: throw "INVALID_CONFORMANCE_STRING_$key"
  return value

validate-keys_ map/Map allowed/List -> none:
  map.keys.do:
    if not allowed.contains it: throw "UNKNOWN_CONFORMANCE_KEY_$it"

require-equal_ expected actual label/string -> none:
  if expected != actual:
    throw "CONFORMANCE_MISMATCH_$(label)_EXPECTED_$(expected)_ACTUAL_$(actual)"

require-bytes-equal_ expected/ByteArray actual/ByteArray label/string -> none:
  if expected.size != actual.size:
    throw "CONFORMANCE_MISMATCH_$(label)_SIZE_EXPECTED_$(expected.size)_ACTUAL_$(actual.size)"
  expected.size.repeat: | index |
    if expected[index] != actual[index]:
      throw "CONFORMANCE_MISMATCH_$(label)_BYTE_$index"
