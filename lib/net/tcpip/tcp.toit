// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import io

import .deadline-queue show DeadlineEntry
import .effects show Effects
import .memory-guard show MemoryGuard
import .packet show PacketView
import .stack show Stack
import .configuration show Ipv4RouteSelection
import .neighbors show BROADCAST-HARDWARE-ADDRESS FrameReceipt
import .checksum show internet-checksum-sum_
import .wire.ethernet as ethernet
import .wire.ipv4 as ipv4
import .wire.ipv6 as ipv6
import io show BIG-ENDIAN
import .tcp-congestion show TcpReno
import .tcp-rto show TcpRtoEstimator
import .tcp-serial as serial
import .wire.tcp as wire

STATE-CLOSED ::= 0
STATE-SYN-SENT ::= 1
STATE-SYN-RECEIVED ::= 2
STATE-ESTABLISHED ::= 3
STATE-FIN-WAIT-1 ::= 4
STATE-FIN-WAIT-2 ::= 5
STATE-CLOSING ::= 6
STATE-TIME-WAIT ::= 7
STATE-CLOSE-WAIT ::= 8
STATE-LAST-ACK ::= 9

state-name state/int -> string:
  return ["closed", "syn-sent", "syn-received", "established", "fin-wait-1",
      "fin-wait-2", "closing", "time-wait", "close-wait", "last-ack"][state]

DEFAULT-IPV4-MSS ::= 536
DEFAULT-IPV6-MSS ::= 1220
MAX-OUT-OF-ORDER-RANGES_ ::= 8
MAX-SACK-BLOCKS_ ::= 3

/** Resource and timing policy for one TCP connection. */
class TcpPolicy:
  receive-capacity/int
  send-capacity/int
  /** Prepares bulk read results for transfer to another process. */
  transfer-reads/bool
  /** Caps the initial congestion window in full-sized segments. */
  initial-segments/int
  /** Lower bound on path MTU learned from ICMP. */
  minimum-path-mtu/int
  maximum-flights/int
  maximum-retransmissions/int
  maximum-syn-retransmissions/int
  msl-us/int
  delayed-ack-us/int
  sws-override-us/int
  persist-maximum-us/int
  close-timeout-us/int
  /** Idle time before the first keepalive probe; keepalive is off unless enabled per connection. */
  keepalive-idle-us/int
  keepalive-interval-us/int
  keepalive-probes/int
  /** RFC 5961 challenge ACKs allowed per connection in a burst, and the refill interval. */
  challenge-ack-burst/int
  challenge-ack-refill-us/int

  constructor
      --.receive-capacity=5840
      --.send-capacity=5840
      --.transfer-reads=false
      --.initial-segments=4
      --.minimum-path-mtu=128
      --.maximum-flights=16
      --.maximum-retransmissions=12
      --.maximum-syn-retransmissions=6
      --.msl-us=30_000_000
      --.delayed-ack-us=40_000
      --.sws-override-us=200_000
      --.persist-maximum-us=60_000_000
      --.close-timeout-us=120_000_000
      --.keepalive-idle-us=7_200_000_000
      --.keepalive-interval-us=75_000_000
      --.keepalive-probes=9
      --.challenge-ack-burst=4
      --.challenge-ack-refill-us=500_000:
    if keepalive-idle-us < 1_000_000 or keepalive-interval-us < 1_000_000 or keepalive-probes <= 0:
      throw "INVALID_ARGUMENT"
    if not 0 < challenge-ack-burst <= 64 or challenge-ack-refill-us < 1_000:
      throw "INVALID_ARGUMENT"
    if not 0 < receive-capacity <= 0xffff or not 0 < send-capacity <= 0xffff or
        not 1 <= initial-segments <= 4 or not 68 <= minimum-path-mtu <= 0xffff or
        not 0 < maximum-flights <= 64 or maximum-retransmissions <= 0 or
        maximum-syn-retransmissions <= 0 or msl-us < 1_000_000 or
        not 0 <= delayed-ack-us < 500_000 or sws-override-us < 10_000 or
        persist-maximum-us < 1_000_000 or close-timeout-us < 1_000_000:
      throw "INVALID_ARGUMENT"

/** A pooled buffer holding $size valid bytes at the start of $bytes. */
class Chunk_:
  bytes/ByteArray
  size/int := 0
  next/Chunk_? := null

  pooled/bool
  constructor .bytes --.pooled=true:

  free -> int: return bytes.size - size

/**
Recycles chunk buffers so that steady-state traffic allocates nothing.

Chunks are in-heap byte arrays of $CHUNK-SIZE bytes. The pool keeps at most
  $MAX-FREE idle chunks, so its slack is bounded while buffered data only
  costs what it occupies. Foreign (owned) arrays are never pooled, and neither
  are the shorter chunks of queues with a small capacity.
*/
class ChunkPool_:
  static CHUNK-SIZE ::= 1460
  static MAX-FREE ::= 4

  free_/Chunk_? := null
  free-count_/int := 0
  limit_/int := MAX-FREE

  set-limit limit/int -> none:
    limit_ = limit
    while free-count_ > limit:
      free_ = free_.next
      free-count_--

  /** Returns an empty chunk with space for at most $size bytes. */
  take --size/int=CHUNK-SIZE -> Chunk_:
    if size < CHUNK-SIZE: return Chunk_ (ByteArray size)
    chunk := free_
    if chunk:
      free_ = chunk.next
      free-count_--
      chunk.next = null
      chunk.size = 0
      return chunk
    return Chunk_ (ByteArray CHUNK-SIZE)

  give chunk/Chunk_ -> none:
    if free-count_ >= limit_ or chunk.bytes.size != CHUNK-SIZE: return
    chunk.next = free_
    free_ = chunk
    free-count_++

  /** Drops the idle chunks. */
  trim -> none:
    free_ = null
    free-count_ = 0

/**
A bounded FIFO of pooled chunks (a singly linked list); logical offset 0
  is the oldest byte.

Only buffered bytes occupy chunks, so an idle connection holds no buffer
  memory and nothing is preallocated per connection.
*/
class ChunkQueue_:
  /** The approximate size of the objects around an owned array. */
  static OWNED-OVERHEAD ::= 32

  capacity/int := ?
  pool_/ChunkPool_
  head-chunk_/Chunk_? := null
  tail-chunk_/Chunk_? := null
  head_/int := 0  // Bytes of the first chunk already consumed.
  size/int := 0
  owned-overhead_/int := 0

  constructor .capacity .pool_:

  /**
  The number of bytes that fit.

  The overhead of owned arrays counts as well. Otherwise, thousands of
    writes of a few bytes would fit, and need many times $capacity.
  */
  free -> int:
    // A lower send limit can temporarily leave more bytes queued than fit.
    return max 0 (capacity - size - owned-overhead_)

  /** Returns a chunk with room at the tail, appending a fresh one if needed. */
  tail_ -> Chunk_:
    last := tail-chunk_
    if last and last.free > 0: return last
    // A small queue would otherwise need a multiple of its capacity: up to two
    // full chunks. Larger queues use full chunks, so that they are recycled.
    room := capacity - size
    chunk := capacity < 2 * ChunkPool_.CHUNK-SIZE and 0 < room
        ? pool_.take --size=room
        : pool_.take
    if last: last.next = chunk
    else: head-chunk_ = chunk
    tail-chunk_ = chunk
    return chunk

  /** Appends a copy of $data[$from..$to). */
  append data/io.Data from/int to/int -> none:
    while from < to:
      chunk := tail_
      count := to - from
      if chunk.free < count: count = chunk.free
      chunk.bytes.replace chunk.size data from (from + count)
      chunk.size += count
      size += count
      from += count

  /** Appends $count payload bytes of $segment starting at $from. */
  append-segment segment/wire.Packet from/int count/int -> none:
    while count > 0:
      chunk := tail_
      take := count < chunk.free ? count : chunk.free
      segment.copy-payload-to chunk.bytes --at=chunk.size --from=from --to=(from + take)
      chunk.size += take
      size += take
      from += take
      count -= take

  /**
  Appends $bytes itself, without copying; the caller gives up the array.
    It is dropped, not pooled, once consumed.
  */
  append-owned bytes/ByteArray -> none:
    if bytes.size == 0: return
    chunk := Chunk_ bytes --no-pooled
    chunk.size = bytes.size
    last := tail-chunk_
    if last: last.next = chunk
    else: head-chunk_ = chunk
    tail-chunk_ = chunk
    size += bytes.size
    owned-overhead_ += OWNED-OVERHEAD

  /** Drops $count bytes from the front. */
  consume count/int -> none:
    if not 0 <= count <= size: throw "OUT_OF_BOUNDS"
    size -= count
    while count > 0:
      first := head-chunk_
      available := first.size - head_
      if count < available:
        head_ += count
        return
      count -= available
      remove-head_
    if size == 0 and head-chunk_: remove-head_

  remove-head_ -> none:
    first := head-chunk_
    head-chunk_ = first.next
    if not head-chunk_: tail-chunk_ = null
    head_ = 0
    first.next = null
    if first.pooled: pool_.give first
    else: owned-overhead_ -= OWNED-OVERHEAD

  /** Copies $count bytes from logical $offset into $target at $at. */
  copy-to target/ByteArray at/int offset/int count/int -> none:
    if not 0 <= offset <= size - count: throw "OUT_OF_BOUNDS"
    if count == 0: return
    // A new send often consists of the most recently queued RPC buffer.
    // Locate it from the end, even if the first chunk was partially ACKed.
    last := tail-chunk_
    tail-offset := last.size - (size - offset)
    if tail-offset >= 0:
      target.replace at last.bytes tail-offset (tail-offset + count)
      return
    skip := head_ + offset
    chunk := head-chunk_
    while chunk:
      if skip >= chunk.size:
        skip -= chunk.size
      else:
        available := chunk.size - skip
        take := count < available ? count : available
        target.replace at chunk.bytes skip (skip + take)
        at += take
        count -= take
        skip = 0
        if count == 0: return
      chunk = chunk.next

  /** Removes and returns up to $max-size bytes from the front. */
  take max-size/int --transfer/bool=false -> ByteArray:
    count := size < max-size ? size : max-size
    first := head-chunk_
    if not transfer and first and first.pooled and head_ == 0 and count == first.bytes.size:
      // Hand a whole segment directly to the reader. Do not recycle it.
      head-chunk_ = first.next
      if not head-chunk_: tail-chunk_ = null
      size -= count
      return first.bytes
    // The message encoder inlines up to 128 bytes. For larger RPC replies
    // fill transferable storage directly and keep the receive chunks for reuse.
    result := transfer and count > 128 ? (ByteArray.external count) : (ByteArray count)
    copy-to result 0 0 count
    consume count
    return result

  clear -> none:
    while head-chunk_: remove-head_
    size = 0

/** One transmitted, unacknowledged range of sequence space. */
class Flight_ implements FrameReceipt:
  sequence/int := 0
  length/int := 0
  flags/int := 0
  sent-us/int := 0
  retransmissions/int := 0
  retransmitted/bool := false
  probe/bool := false
  // Sent before a retransmission timeout and not sent again since.
  lost/bool := false
  // Only an admitted transmission can supply evidence for an ICMP report.
  identification/int? := null
  total-length/int := 0
  admitted-length/int := 0
  candidate-mss/int := 0
  candidate-length/int := 0

  record-admission frame/ByteArray -> none:
    // Neighbor resolution may have delayed this copy past a partial acknowledgment.
    ip-size := frame[ethernet.ETHERNET-HEADER-SIZE] >> 4 == 6
        ? ipv6.MINIMUM-HEADER-SIZE
        : ipv4.MINIMUM-HEADER-SIZE
    offset := ethernet.ETHERNET-HEADER-SIZE + ip-size
    if (BIG-ENDIAN.uint32 frame (offset + 4)) != sequence: return
    total := frame.size - ethernet.ETHERNET-HEADER-SIZE
    size := total - ip-size - ((frame[offset + 12] >> 4) * 4)
    if (frame[offset + 13] & (wire.FLAG-FIN | wire.FLAG-SYN)) != 0: size++
    record-attempt frame total size

  record-attempt frame/ByteArray total/int size/int -> none:
    identification = frame[ethernet.ETHERNET-HEADER-SIZE] >> 4 == 4 ? frame[18] << 8 | frame[19] : null
    total-length = total
    admitted-length = size

  constructor .sequence .length .flags .sent-us:

  payload-size -> int:
    result := length
    if (flags & wire.FLAG-SYN) != 0: result--
    if (flags & wire.FLAG-FIN) != 0: result--
    return result

/** Received bytes [start, end) in sequence space, beyond RCV.NXT. */
class Range_:
  start/int
  end/int
  data/ByteArray
  constructor .start .end .data:

/**
One TCP connection.

The connection is driven by a `Stack`: segments arrive through $handle,
  timers through $handle-timeout, and application calls through $write,
  $read, $close-write, $close and $abort. Every call may append effects and
  build segments in the stack's frame buffer for immediate transmission.
*/
class TcpConnection:
  static IPV4-SEGMENT-OFFSET_ ::= 34  // Ethernet and IPv4 headers precede the segment in the stack's frame buffer.
  header-template_/ByteArray? := null
  ip-sum-base_/int := 0
  tcp-sum-base_/int := 0

  stack_/Stack
  policy/TcpPolicy
  /** Opaque owner reference for the socket layer. */
  owner/any := null
  /** The listener queue holding this connection until accept or reset. */
  accept-queue_/Deque? := null
  /** The effects collector of the call in progress; set by the stack. */
  effects_/Effects? := null
  local-address/ByteArray
  local-port/int
  remote-address/ByteArray
  remote-port/int
  is-loopback/bool
  /** The IPv6 addresses as they appear in received packets, or null for IPv4. */
  ipv6-pair_/ByteArray? := null
  // Route cache, valid while the stack's configuration generation matches.
  route_/Ipv4RouteSelection? := null
  route-generation_/int := -1
  state/int := STATE-CLOSED
  close-reason/string? := null
  deadline/DeadlineEntry := DeadlineEntry null

  // Sender.
  send-queue_/ChunkQueue_
  // A small integer even on ESP32. Avoid walking the flight list and
  // repeatedly subtracting boxed sequence numbers on the send path.
  flight-bytes_/int := 0
  repair-tail_/bool := false
  has-lost_/bool := false  // Whether a flight is marked as lost.
  send-una_/int := 0   // Sequence number of send-queue_ logical offset 0.
  send-next_/int := 0
  send-window_/int := 0
  send-wl1_/int := 0
  send-wl2_/int := 0
  max-send-window_/int := 0
  send-mss_/int := DEFAULT-IPV4-MSS
  local-mss_/int := DEFAULT-IPV4-MSS
  flights_/List := []
  congestion_/TcpReno := TcpReno DEFAULT-IPV4-MSS
  rto_/TcpRtoEstimator := TcpRtoEstimator
  pending-fin_/bool := false
  fin-sequence_/int? := null
  no-delay_/bool := false
  // The size of the smallest write that waits for space; 0 when no writer waits.
  blocked-write-size_/int := 0
  recovery-end_/int := 0
  retransmit-deadline-us_/int? := null
  persist-deadline-us_/int? := null
  persist-interval-us_/int := 0
  unanswered-probes_/int := 0
  sws-deadline-us_/int? := null
  sws-override_/bool := false
  last-send-us_/int := 0
  // Karn: segments sent before the latest retransmission yield no RTT sample.
  last-retransmit-us_/int := -1

  // RFC 5961 challenge ACK throttling.
  challenge-tokens_/int := 0
  challenge-refilled-us_/int := 0

  // Receiver.
  receive-queue_/ChunkQueue_
  receive-next_/int := 0
  out-of-order_/List := []
  peer-fin-sequence_/int? := null
  eof-received_/bool := false
  fin-in-window_/bool := false
  reader-closed_/bool := false
  sack-permitted_/bool := false
  last-advertised-window_/int := 0
  ack-deadline-us_/int? := null
  ack-pending-segments_/int := 0
  ack-pending-bytes_/int := 0
  close-deadline-us_/int? := null
  keepalive_/bool := false
  keepalive-deadline-us_/int? := null
  keepalive-probes-sent_/int := 0
  // Diagnostics.
  segments-sent_/int := 0
  retransmits_/int := 0
  timeouts_/int := 0
  fast-retransmits_/int := 0
  duplicate-acks_/int := 0
  zero-windows_/int := 0
  bytes-sent_/int := 0
  bytes-received_/int := 0
  data-segments-received_/int := 0
  out-of-order-segments_/int := 0
  acks-sent_/int := 0
  immediate-acks_/int := 0

  constructor .stack_ .policy .local-address .local-port .remote-address .remote-port
      --local-mss/int --promised-window/int=0:
    is-loopback = local-address == remote-address
    if local-address.size == 16: ipv6-pair_ = remote-address + local-address
    local-mss_ = local-mss
    challenge-tokens_ = policy.challenge-ack-burst
    send-queue_ = ChunkQueue_ (min policy.send-capacity stack_.tcp-buffer-limit_) stack_.chunk-pool_
    target := min policy.receive-capacity stack_.tcp-buffer-limit_
    receive-queue_ = ChunkQueue_ (max promised-window target) stack_.chunk-pool_
    deadline.owner = this
    last-advertised-window_ = receive-queue_.capacity

  receive-target_ -> int: return min policy.receive-capacity stack_.tcp-buffer-limit_

  /** Applies a changed stack budget without revoking credit or discarding data. */
  update-buffer-limits_ now-us/int effects/Effects -> none:
    old := send-queue_.capacity
    send-queue_.capacity = min policy.send-capacity stack_.tcp-buffer-limit_
    if send-queue_.capacity > old: wake-writer_ effects
    target := receive-target_
    if target <= receive-queue_.capacity: return
    receive-queue_.capacity = target
    if state == STATE-ESTABLISHED or state == STATE-FIN-WAIT-1 or state == STATE-FIN-WAIT-2:
      effects_ = effects
      send-ack_ now-us

  // --- Opening ---------------------------------------------------------------

  /** Starts an active open with initial sequence number $iss. */
  open-active iss/int now-us/int -> none:
    send-una_ = iss
    send-next_ = iss
    recovery-end_ = iss
    state = STATE-SYN-SENT
    emit-flight_ (Flight_ iss 1 wire.FLAG-SYN now-us) now-us
    send-next_ = serial.add iss 1

  /**
  Enters ESTABLISHED as the passive side after a completed handshake.

  $iss is our initial sequence number, $irs the peer's, $peer-mss its
    advertised MSS and $window its advertised window.
  */
  open-passive iss/int irs/int --peer-mss/int --window/int --sack-permitted/bool
      now-us/int -> none:
    send-una_ = serial.add iss 1
    send-next_ = send-una_
    recovery-end_ = send-una_
    receive-next_ = serial.add irs 1
    send-mss_ = min local-mss_ peer-mss
    congestion_ = TcpReno send-mss_ --initial-segments=policy.initial-segments
    sack-permitted_ = sack-permitted
    send-window_ = window
    max-send-window_ = window
    send-wl1_ = receive-next_
    send-wl2_ = send-una_
    state = STATE-ESTABLISHED

  // --- Queries ---------------------------------------------------------------

  is-open -> bool:
    return state != STATE-CLOSED

  /** Whether $read can return data or EOF. */
  is-readable -> bool:
    return receive-queue_.size > 0 or eof-received_

  unread-bytes -> int: return receive-queue_.size
  /** The bytes of data that the connection holds. */
  buffered-bytes_ -> int: return receive-queue_.size + send-queue_.size
  send-free-bytes -> int: return send-queue_.free
  /** Bytes in the send buffer not yet sent, excluding the FIN. */
  unsent-bytes_ -> int: return send-queue_.size - flight-bytes_
  unacknowledged-bytes -> int: return serial.distance send-una_ send-next_
  no-delay -> bool: return no-delay_
  no-delay= value/bool -> none: no-delay_ = value
  keepalive -> bool: return keepalive_

  /** Enables or disables RFC 1122 keepalive probing; $now-us restarts the idle timer. */
  set-keepalive value/bool now-us/int -> none:
    keepalive_ = value
    keepalive-probes-sent_ = 0
    keepalive-deadline-us_ = value ? now-us + policy.keepalive-idle-us : null

  /** Whether the application has closed the connection, but the peer lets it wait. */
  is-closed-and-stuck_ -> bool:
    if not reader-closed_: return false
    return state == STATE-FIN-WAIT-2 or unanswered-probes_ > 0 or
        (flights_.size > 0 and (flights_.first as Flight_).retransmissions >= 2)

  smoothed-rtt-us -> int?: return rto_.smoothed-rtt-us
  send-mss -> int: return send-mss_
  congestion-window -> int: return congestion_.congestion-window

  /** Counters for diagnostics. */
  statistics -> Map:
    return {
      "segments-sent": segments-sent_, "bytes-sent": bytes-sent_, "bytes-received": bytes-received_,
      "retransmits": retransmits_, "timeouts": timeouts_, "fast-retransmits": fast-retransmits_,
      "duplicate-acks": duplicate-acks_, "zero-windows": zero-windows_,
      "rto-us": rto_.rto-us, "srtt-us": rto_.smoothed-rtt-us, "cwnd": congestion_.congestion-window,
      "send-window": send-window_, "send-mss": send-mss_,
      "data-segments-received": data-segments-received_, "out-of-order": out-of-order-segments_,
      "acks-sent": acks-sent_, "immediate-acks": immediate-acks_,
    }

  /** The earliest pending deadline for this connection, or null. */
  next-deadline -> int?:
    result := retransmit-deadline-us_
    candidate := persist-deadline-us_
    if candidate and (not result or candidate < result): result = candidate
    candidate = ack-deadline-us_
    if candidate and (not result or candidate < result): result = candidate
    candidate = sws-deadline-us_
    if candidate and (not result or candidate < result): result = candidate
    candidate = close-deadline-us_
    if candidate and (not result or candidate < result): result = candidate
    candidate = keepalive-deadline-us_
    if candidate and (not result or candidate < result): result = candidate
    return result

  // --- Application API --------------------------------------------------------

  /**
  Copies as much of $data[$from..$to] as fits into the send buffer and
    returns the number of bytes accepted. Returns 0 when the buffer is full;
    a `TcpWritableEffect` follows once space is available.
  */
  write data/io.Data from/int to/int now-us/int effects/Effects -> int:
    if not 0 <= from <= to <= data.byte-size: throw "OUT_OF_BOUNDS"
    if state != STATE-ESTABLISHED and state != STATE-CLOSE-WAIT: throw "NOT_CONNECTED"
    if pending-fin_ or fin-sequence_: throw "WRITE_CLOSED"
    count := to - from
    free := send-queue_.free
    if free < count: count = free
    if count == 0:
      block-writer_ 1
      return 0
    send-queue_.append data from (from + count)
    send-pending_ now-us effects
    return count

  /**
  Queues $data without copying and returns its size; the caller must not
    touch $data afterwards. Returns 0, registering the writer as blocked,
    when there is not enough space.

  Filling a small gap with a prefix would cost a copy, a small segment, and
    another call for the rest. The writer waits instead until all of $data
    fits, or until half of the buffer is free. In the latter case the queue
    exceeds its capacity by at most half: $data exists anyway while its
    writer waits. Only data that is larger than the whole buffer is split.
  */
  write-owned data/ByteArray now-us/int effects/Effects -> int:
    if state != STATE-ESTABLISHED and state != STATE-CLOSE-WAIT: throw "NOT_CONNECTED"
    if pending-fin_ or fin-sequence_: throw "WRITE_CLOSED"
    count := data.size
    if not has-space-for_ count:
      block-writer_ count
      return 0
    if count > send-queue_.capacity: return write data 0 count now-us effects
    send-queue_.append-owned data
    send-pending_ now-us effects
    return count

  has-space-for_ count/int -> bool:
    free := send-queue_.free
    return free >= count or 2 * free >= send-queue_.capacity

  block-writer_ count/int -> none:
    if blocked-write-size_ == 0 or count < blocked-write-size_: blocked-write-size_ = count

  /** Wakes the blocked writers when one of them can continue. */
  wake-writer_ effects/Effects -> none:
    if blocked-write-size_ == 0 or not has-space-for_ blocked-write-size_: return
    blocked-write-size_ = 0
    effects.tcp-writable this

  /** Returns up to $max-size unread bytes, an empty array at EOF, or null when nothing is available. */
  read --max-size/int=1460 now-us/int effects/Effects -> ByteArray?:
    if reader-closed_: return #[]
    if receive-queue_.size == 0:
      if eof-received_: return #[]
      return null
    result := receive-queue_.take max-size --transfer=policy.transfer-reads
    // Keep the advertised right edge fixed until enough data has drained.
    // Each byte consumed lets us retire one byte of previously offered space.
    target := receive-target_
    if receive-queue_.capacity > target:
      receive-queue_.capacity = max target (receive-queue_.capacity - result.size)
    if eof-received_ and receive-queue_.size == 0: fin-in-window_ = false
    // RFC 1122 receiver SWS avoidance: advertise the freed space once it
    // is worth a segment.
    window := receive-window_
    if window - last-advertised-window_ >= (min local-mss_ (max 1 (target / 2))):
      request-ack_ now-us --immediate
      send-pending_ now-us effects
    return result

  /** Half-closes the sending side. */
  close-write now-us/int effects/Effects -> none:
    if state == STATE-CLOSED: return
    if state == STATE-SYN-SENT:
      abort "closed" now-us effects
      return
    if pending-fin_ or fin-sequence_: return
    pending-fin_ = true
    send-pending_ now-us effects

  /**
  Closes both directions. Unread data is discarded; data arriving later
    resets the connection.
  */
  close now-us/int effects/Effects -> none:
    if state == STATE-CLOSED: return
    reader-closed_ = true
    receive-queue_.clear
    out-of-order_ = []
    if not close-deadline-us_: close-deadline-us_ = now-us + policy.close-timeout-us
    close-write now-us effects

  /** Aborts the connection using the reset rules of RFC 9293 section 3.10.5. */
  abort reason/string now-us/int effects/Effects -> none:
    if state == STATE-CLOSED: return
    if state != STATE-SYN-SENT and state != STATE-LAST-ACK and state != STATE-CLOSING:
      transmit_ (build-segment_ acceptable-sequence_ wire.FLAG-RST 0 0) now-us
    enter-closed_ reason effects

  // --- Timers ----------------------------------------------------------------

  handle-timeout now-us/int effects/Effects -> none:
    if state == STATE-CLOSED: return
    if close-deadline-us_ and now-us >= close-deadline-us_:
      abort "close-timeout" now-us effects
      return
    if retransmit-deadline-us_ and now-us >= retransmit-deadline-us_:
      retransmit-deadline-us_ = null
      ensure-memory-for-answer_ now-us
      handle-retransmit-timeout_ now-us effects
      if state == STATE-CLOSED: return
    if persist-deadline-us_ and now-us >= persist-deadline-us_:
      persist-deadline-us_ = null
      ensure-memory-for-answer_ now-us
      send-persist-probe_ now-us effects
      if state == STATE-CLOSED: return
    if sws-deadline-us_ and now-us >= sws-deadline-us_:
      sws-deadline-us_ = null
      sws-override_ = true
      send-pending_ now-us effects
    if ack-deadline-us_ and now-us >= ack-deadline-us_:
      send-ack_ now-us
    if keepalive-deadline-us_ and now-us >= keepalive-deadline-us_:
      handle-keepalive-timeout_ now-us effects

  handle-keepalive-timeout_ now-us/int effects/Effects -> none:
    keepalive-deadline-us_ = null
    if not keepalive_: return
    if state != STATE-ESTABLISHED and state != STATE-CLOSE-WAIT and
        state != STATE-FIN-WAIT-1 and state != STATE-FIN-WAIT-2:
      return
    if flights_.size > 0:
      // Data is outstanding; the retransmission timer covers liveness.
      keepalive-deadline-us_ = now-us + policy.keepalive-interval-us
      return
    if keepalive-probes-sent_ >= policy.keepalive-probes:
      abort "timeout" now-us effects
      return
    keepalive-probes-sent_++
    // RFC 1122 4.2.3.6: a segment below SND.NXT with no data elicits an ACK.
    transmit_ (build-segment_ (serial.add send-next_ -1) wire.FLAG-ACK 0 0 --acknowledgment=receive-next_) now-us
    keepalive-deadline-us_ = now-us + policy.keepalive-interval-us

  /**
  Collects garbage if the memory is short.

  The peer might have answered, but the driver had no memory for the frame. If
    all tasks wait for the network, nobody else collects garbage.
  */
  ensure-memory-for-answer_ now-us/int -> none:
    stack_.memory.has MemoryGuard.OPTIONAL-RESERVE now-us: null

  handle-retransmit-timeout_ now-us/int effects/Effects -> none:
    if flights_.size == 0: return
    flight/Flight_ := flights_.first
    maximum := (flight.flags & wire.FLAG-SYN) != 0
        ? policy.maximum-syn-retransmissions
        : policy.maximum-retransmissions
    if flight.retransmissions >= maximum:
      abort "timeout" now-us effects
      return
    if 0 < flight.candidate-mss < send-mss_:
      send-mss_ = flight.candidate-mss
      congestion_.resize-smss-downward_ send-mss_
      flight.candidate-mss = 0
    first-timeout := flight.retransmissions == 0
    flight.retransmissions++
    timeouts_++
    rto_.backoff --syn=((flight.flags & wire.FLAG-SYN) != 0)
    congestion_.timeout flight-bytes_ --reduce-threshold=first-timeout
    recovery-end_ = send-next_
    // Everything else that is outstanding is probably lost as well. Send it
    // again as the congestion window opens, instead of waiting for one timeout
    // per segment.
    if flights_.size > 1:
      has-lost_ = true
      flights_.do: | flight/Flight_ | flight.lost = true
    retransmit_ flight now-us
    retransmit-deadline-us_ = now-us + rto_.rto-us

  /** Sends the segments that a timeout has marked as lost, as far as the windows allow. */
  resend-lost_ now-us/int -> none:
    in-flight := 0
    flights_.do: | flight/Flight_ | if not flight.lost: in-flight += flight.payload-size
    offset := 0
    first := true
    flights_.do: | flight/Flight_ |
      size := flight.payload-size
      if flight.lost:
        // The first one can be sent in parts, and is always worth a segment.
        if send-window_ == 0: return
        if not first and (size > send-mss_ or offset + flight.length > send-window_): return
        if in-flight > 0 and in-flight + size > congestion_.congestion-window: return
        retransmit_ flight now-us --offset=offset
        in-flight += size
      first = false
      offset += size
    has-lost_ = false

  /**
  Retransmits a prefix without splitting or copying the retained flight.

  The $offset is the position of the flight in the send queue.
  */
  retransmit_ flight/Flight_ now-us/int --offset/int=0 -> none:
    length := flight.length
    flags := flight.flags
    if flight.payload-size > 0:
      length = min length (min send-mss_ (max 1 send-window_))
      if length < flight.length: flags &= ~(wire.FLAG-FIN | wire.FLAG-PSH)
    repair-tail_ = false
    flight.retransmitted = true
    flight.lost = false
    emit-segment_ flight length flags now-us --offset=offset
    flight.sent-us = now-us
    last-retransmit-us_ = now-us

  /** Probes a closed window independently of data loss and congestion control. */
  send-persist-probe_ now-us/int effects/Effects -> none:
    if send-window_ != 0: return
    if unanswered-probes_ >= policy.maximum-retransmissions:
      abort "timeout" now-us effects
      return
    if flights_.size > 0:
      flight/Flight_ := flights_.first
      flight.probe = true
      retransmit_ flight now-us
    else if unsent-bytes_ > 0:
      flight := Flight_ send-next_ 1 wire.FLAG-ACK now-us
      flight.probe = true
      emit-flight_ flight now-us
      send-next_ = serial.add send-next_ 1
    else if pending-fin_:
      send-fin_ now-us
      flights_.first.probe = true
    else:
      return
    unanswered-probes_++
    retransmit-deadline-us_ = null
    persist-interval-us_ = min policy.persist-maximum-us (persist-interval-us_ * 2)
    persist-deadline-us_ = now-us + persist-interval-us_

  // --- Input -------------------------------------------------------------------

  /** Processes one validated segment addressed to this connection. */
  handle segment/wire.Packet now-us/int effects/Effects -> none:
    if state == STATE-CLOSED: return
    if keepalive_:
      keepalive-probes-sent_ = 0
      keepalive-deadline-us_ = now-us + policy.keepalive-idle-us
    if state == STATE-SYN-SENT:
      handle-syn-sent_ segment now-us effects
    else:
      handle-synchronized_ segment now-us effects
    if state != STATE-CLOSED: send-pending_ now-us effects

  handle-syn-sent_ segment/wire.Packet now-us/int effects/Effects -> none:
    flags := segment.flags
    has-ack := (flags & wire.FLAG-ACK) != 0
    if has-ack:
      acknowledgment := segment.acknowledgment-number
      if not (serial.less send-una_ acknowledgment and serial.less-equal acknowledgment send-next_):
        if (flags & wire.FLAG-RST) == 0:
          transmit_ (build-segment_ acknowledgment wire.FLAG-RST 0 0) now-us
        return
    if (flags & wire.FLAG-RST) != 0:
      if has-ack: enter-closed_ "connection-refused" effects
      return
    if (flags & wire.FLAG-SYN) == 0: return
    default-mss := remote-address.size == 16 ? DEFAULT-IPV6-MSS : DEFAULT-IPV4-MSS
    peer-mss := segment.maximum-segment-size or default-mss
    send-mss_ = min local-mss_ peer-mss
    congestion_ = TcpReno send-mss_ --initial-segments=policy.initial-segments
    sack-permitted_ = segment.sack-permitted
    receive-next_ = serial.add segment.sequence-number 1
    if has-ack:
      flight/Flight_ := flights_.first
      if not flight.retransmitted: rto_.sample (max 1 (now-us - flight.sent-us))
      rto_.enter-established
      flights_ = []
      retransmit-deadline-us_ = null
      send-una_ = segment.acknowledgment-number
      recovery-end_ = send-una_
      send-window_ = segment.window
      max-send-window_ = segment.window
      send-wl1_ = segment.sequence-number
      send-wl2_ = segment.acknowledgment-number
      state = STATE-ESTABLISHED
      send-ack_ now-us
      effects.tcp-connected this
      if segment.payload-size > 0 or (flags & wire.FLAG-FIN) != 0:
        receive-text_ segment now-us effects
      return
    // Simultaneous open: answer with SYN-ACK and wait for the ACK.
    flight/Flight_ := flights_.first
    flight.flags = wire.FLAG-SYN | wire.FLAG-ACK
    flight.retransmitted = true
    rto_.note-syn-retransmitted
    send-window_ = segment.window
    max-send-window_ = segment.window
    send-wl1_ = segment.sequence-number
    send-wl2_ = segment.acknowledgment-number
    state = STATE-SYN-RECEIVED
    emit-segment_ flight 1 flight.flags now-us
    flight.sent-us = now-us
    retransmit-deadline-us_ = now-us + rto_.rto-us

  handle-synchronized_ segment/wire.Packet now-us/int effects/Effects -> none:
    flags := segment.flags
    sequence := segment.sequence-number
    // RFC 5961: exact-sequence RST resets, in-window RST is challenged.
    if (flags & wire.FLAG-RST) != 0:
      if sequence == receive-next_:
        reason := state == STATE-SYN-RECEIVED ? "connection-refused" : "reset"
        enter-closed_ reason effects
      else if in-receive-window_ sequence:
        challenge-ack_ now-us
      return
    if (flags & wire.FLAG-SYN) != 0:
      if state == STATE-SYN-RECEIVED and (serial.add sequence 1) == receive-next_ and
          (flags & wire.FLAG-ACK) == 0:
        // Retransmitted SYN of a simultaneous open: resend our SYN-ACK.
        if flights_.size > 0: emit-segment_ flights_.first 1 flights_.first.flags now-us
        return
      challenge-ack_ now-us
      return
    acceptable := segment-acceptable_ segment
    if not acceptable and not at-window-edge_ sequence:
      if segment.sequence-length > 0: send-ack_ now-us
      else: challenge-ack_ now-us
      return
    if (flags & wire.FLAG-ACK) == 0: return
    acknowledgment := segment.acknowledgment-number
    // RFC 5961 section 5: acknowledgments far below SND.UNA are challenged.
    if serial.less acknowledgment (serial.add send-una_ (-max-send-window_)):
      challenge-ack_ now-us
      return
    if state == STATE-SYN-RECEIVED:
      if acknowledgment != send-next_:
        transmit_ (build-segment_ acknowledgment wire.FLAG-RST 0 0) now-us
        return
      flight/Flight_ := flights_.first
      if not flight.retransmitted: rto_.sample (max 1 (now-us - flight.sent-us))
      rto_.enter-established
      flights_ = []
      retransmit-deadline-us_ = null
      send-una_ = acknowledgment
      state = STATE-ESTABLISHED
      effects.tcp-connected this
    if serial.less send-next_ acknowledgment:
      // Acknowledges data we have not sent yet.
      challenge-ack_ now-us
      return
    process-ack_ segment acknowledgment now-us effects
    if state == STATE-CLOSED: return
    if not acceptable:
      // Don't answer a plain acknowledgment at the edge. If both windows are
      // full, the peer would answer ours as well, and so on.
      if segment.sequence-length > 0 or not serial.less-equal sequence (serial.add receive-next_ receive-window_):
        send-ack_ now-us
      return
    if segment.payload-size > 0 or (flags & wire.FLAG-FIN) != 0:
      receive-text_ segment now-us effects

  process-ack_ segment/wire.Packet acknowledgment/int now-us/int effects/Effects -> none:
    payload-size := segment.payload-size
    if serial.less send-una_ acknowledgment:
      acknowledge-new_ acknowledgment now-us effects --sequence-count=(serial.distance send-una_ acknowledgment)
      if state == STATE-CLOSED: return
    else if acknowledgment == send-una_ and payload-size == 0 and
        (segment.flags & wire.FLAG-FIN) == 0 and
        segment.window > 0 and segment.window == send-window_ and flights_.size > 0 and
        flight-bytes_ > 0:
      // Duplicate ACK.
      duplicate-acks_++
      if congestion_.duplicate-ack flight-bytes_ --may-enter=(serial.less-equal recovery-end_ send-una_):
        fast-retransmits_++
        recovery-end_ = send-next_
        flight/Flight_ := flights_.first
        retransmit_ flight now-us
    else if payload-size > 0 or (segment.flags & wire.FLAG-FIN) != 0:
      congestion_.reset-duplicate-acks
    update-send-window_ segment.sequence-number acknowledgment segment.window now-us

  /** Processes an acknowledgment of new data, $acknowledgment > SND.UNA. */
  acknowledge-new_ acknowledgment/int now-us/int effects/Effects --sequence-count/int -> none:
    was-recovering := congestion_.in-fast-recovery
    partial := was-recovering and serial.less acknowledgment recovery-end_
    payload-acknowledged := acknowledge-flights_ acknowledgment now-us --remaining=sequence-count
    rto_.acknowledged
    send-una_ = acknowledgment
    if payload-acknowledged > 0:
      flight-bytes_ -= payload-acknowledged
      send-queue_.consume payload-acknowledged
    if was-recovering and partial:
      congestion_.acknowledge-partial (max 1 payload-acknowledged)
      // NewReno: retransmit the next unacknowledged segment.
      if flights_.size > 0:
        flight/Flight_ := flights_.first
        retransmit_ flight now-us
    else:
      congestion_.acknowledge payload-acknowledged
    if payload-acknowledged > 0:
      if effects.notify-write-progress:
        blocked-write-size_ = 0
        effects.tcp-writable this
      else:
        wake-writer_ effects
    retransmit-deadline-us_ = flights_.size == 0 ? null : now-us + rto_.rto-us
    if fin-sequence_ and serial.less fin-sequence_ acknowledgment:
      fin-acknowledged_ now-us effects

  update-send-window_ sequence/int acknowledgment/int window/int now-us/int
      --ack-base/int=acknowledgment -> none:
    // On a one-way upload SEG.SEQ usually stays fixed. The fast path has
    // already proved that ACK is at or ahead of its previous SND.UNA.
    newer := send-wl1_ == sequence
        ? (send-wl2_ == ack-base or (serial.less-equal send-wl2_ acknowledgment))
        : (serial.less send-wl1_ sequence)
    if newer:
      send-window_ = window
      send-wl1_ = sequence
      send-wl2_ = acknowledgment
      if send-window_ == 0:
        zero-windows_++
        // A responsive peer may keep its window closed indefinitely.
        unanswered-probes_ = 0
        if flights_.size > 0:
          retransmit-deadline-us_ = null
          arm-persist_ now-us
        else if not has-send-work_:
          persist-deadline-us_ = null
          persist-interval-us_ = 0
      else if persist-deadline-us_:
        persist-deadline-us_ = null
        persist-interval-us_ = 0
        unanswered-probes_ = 0
        if flights_.size > 0:
          flight/Flight_ := flights_.first
          if flight.probe: retransmit_ flight now-us
          retransmit-deadline-us_ = now-us + rto_.rto-us
      if send-window_ > max-send-window_: max-send-window_ = send-window_

  arm-persist_ now-us/int -> none:
    if persist-deadline-us_: return
    if persist-interval-us_ == 0: persist-interval-us_ = min rto_.rto-us policy.persist-maximum-us
    persist-deadline-us_ = now-us + persist-interval-us_

  /**
  Header prediction (the common in-order case): the segment is established
    traffic with only ACK/PSH set, no options, SEG.SEQ == RCV.NXT, and an
    acknowledgment that needs no recovery handling. Returns false, without
    side effects, when the general path must handle the segment.
  */
  handle-fast data/ByteArray from/int size/int sequence/int acknowledgment/int window/int
      now-us/int effects/Effects -> bool:
    if state != STATE-ESTABLISHED or sequence != receive-next_: return false
    if out-of-order_.size > 0 or peer-fin-sequence_ or (reader-closed_ and size > 0): return false
    if size > receive-window_ or receive-queue_.size + size > stack_.tcp-buffer-limit_: return false
    ack-base := send-una_
    sequence-count := 0
    if acknowledgment != ack-base:
      sequence-count = serial.distance ack-base acknowledgment
      // With the SYN retired and no FIN outstanding, all outstanding sequence bytes are payload.
      if sequence-count > flight-bytes_ or congestion_.in-fast-recovery or fin-sequence_: return false
    else if size == 0 and flights_.size > 0 and window > 0 and window == send-window_:
      // Only a duplicate ACK needs congestion processing on the general path.
      // A pure window update can proceed without parsing the packet again.
      return false
    if keepalive_:
      keepalive-probes-sent_ = 0
      keepalive-deadline-us_ = now-us + policy.keepalive-idle-us
    if sequence-count > 0:
      acknowledge-new_ acknowledgment now-us effects --sequence-count=sequence-count
    else if size > 0:
      congestion_.reset-duplicate-acks
    update-send-window_ sequence acknowledgment window now-us --ack-base=ack-base
    if size > 0:
      was-readable := receive-queue_.size > 0
      receive-queue_.append data from (from + size)
      receive-next_ = serial.add receive-next_ size
      bytes-received_ += size
      data-segments-received_++
      request-ack_ now-us --bytes=size
      if not was-readable or effects.notify-read-progress: effects.tcp-readable this
    send-pending_ now-us effects
    return true

  /** Removes acknowledged flights and returns the acknowledged payload bytes. */
  acknowledge-flights_ acknowledgment/int now-us/int --remaining/int -> int:
    // Flights cover contiguous sequence space from SND.UNA. Work in lengths
    // to avoid computing a potentially boxed end sequence for each flight.
    payload := 0
    sampled := false
    while remaining > 0 and flights_.size > 0:
      flight/Flight_ := flights_.first
      if remaining >= flight.length:
        if not sampled and not flight.retransmitted and not flight.probe and
            flight.sent-us > last-retransmit-us_:
          rto_.sample (max 1 (now-us - flight.sent-us))
          sampled = true
        remaining -= flight.length
        payload += flight.payload-size
        repair-tail_ = false
        flights_.remove --at=0
        continue
      // An ACK for a prefix sent after an MTU reduction makes the
      // next prefix eligible immediately. Wait for the new window first.
      if flight.retransmitted and flight.admitted-length == send-mss_ and
          remaining >= flight.admitted-length:
        repair-tail_ = true
      flight.sequence = acknowledgment
      flight.length -= remaining
      flight.total-length = 0
      if flight.candidate-mss > 0:
        flight.candidate-length -= remaining
        if flight.candidate-length <= 0: flight.candidate-mss = 0
      payload += remaining
      break
    return payload

  fin-acknowledged_ now-us/int effects/Effects -> none:
    if state == STATE-FIN-WAIT-1:
      // No timeout here: after a half-close the peer may send for as long
      // as it likes. A full close has already armed the close deadline.
      state = STATE-FIN-WAIT-2
    else if state == STATE-CLOSING:
      enter-time-wait_ now-us effects
    else if state == STATE-LAST-ACK:
      enter-closed_ "closed" effects

  /** Stores in-window text and FIN, updating RCV.NXT and acknowledgments. */
  receive-text_ segment/wire.Packet now-us/int effects/Effects -> none:
    if state != STATE-ESTABLISHED and state != STATE-FIN-WAIT-1 and state != STATE-FIN-WAIT-2:
      // No new data is accepted after the peer's FIN.
      if segment.payload-size > 0: request-ack_ now-us --immediate
      return
    payload-size := segment.payload-size
    sequence := segment.sequence-number
    if (segment.flags & wire.FLAG-SYN) != 0: sequence = serial.add sequence 1
    text-end := serial.add sequence payload-size
    has-fin := (segment.flags & wire.FLAG-FIN) != 0
    if reader-closed_ and payload-size > 0:
      // RFC 2525 2.17: data after a full close is answered with a reset.
      if serial.less receive-next_ text-end:
        abort "unread-data" now-us effects
        return
    was-readable := is-readable
    window := receive-window_
    // Trim to [RCV.NXT, RCV.NXT + RCV.WND).
    from := 0
    count := payload-size
    if serial.less sequence receive-next_:
      skip := serial.distance sequence receive-next_
      if skip >= count:
        from = count
        count = 0
      else:
        from = skip
        count -= skip
      sequence = receive-next_
    offset := serial.distance receive-next_ sequence
    if offset >= window:
      count = 0
    else if count > window - offset:
      count = window - offset
      has-fin = false
    if offset + count >= window: has-fin = false
    fin-sequence := has-fin ? text-end : null
    in-order := offset == 0
    // Data within the current limit of the queue can always be kept. A window
    // that the peer got earlier can be larger. If the memory is short, that data
    // is treated as if it were lost, and the peer sends it again.
    if count > 0 and in-order and receive-queue_.size + count > receive-target_ and
        not stack_.memory.take count now-us:
      return
    if count > 0:
      bytes-received_ += count
      data-segments-received_++
      if not in-order: out-of-order-segments_++
      if in-order:
        receive-queue_.append-segment segment from count
        receive-next_ = serial.add receive-next_ count
        coalesce-out-of-order_
      else if not store-out-of-order_ sequence segment from count now-us:
        request-ack_ now-us --immediate
        return
    if count > 0 and in-order and (not was-readable or effects.notify-read-progress) and not reader-closed_:
      effects.tcp-readable this
    if fin-sequence: peer-fin-sequence_ = fin-sequence
    if peer-fin-sequence_ and peer-fin-sequence_ == receive-next_:
      receive-next_ = serial.add receive-next_ 1
      peer-fin-sequence_ = null
      eof-received_ = true
      out-of-order_ = []
      // Send the final ACK before entering TIME-WAIT clears our timers.
      fin-in-window_ = true
      send-ack_ now-us
      effects.tcp-eof this
      if state == STATE-ESTABLISHED: state = STATE-CLOSE-WAIT
      else if state == STATE-FIN-WAIT-1: state = STATE-CLOSING
      else if state == STATE-FIN-WAIT-2: enter-time-wait_ now-us effects
    else if count > 0 and in-order and out-of-order_.size == 0 and not has-fin:
      request-ack_ now-us --bytes=count
    else:
      request-ack_ now-us --immediate

  store-out-of-order_ sequence/int segment/wire.Packet from/int count/int now-us/int -> bool:
    end := serial.add sequence count
    // Merge overlapping or adjacent ranges into one contiguous chunk.
    merged-start := sequence
    merged-end := end
    merged := []
    kept := []
    out-of-order_.do: | range/Range_ |
      if serial.less range.end merged-start or serial.less merged-end range.start:
        kept.add range
      else:
        merged.add range
        if serial.less range.start merged-start: merged-start = range.start
        if serial.less merged-end range.end: merged-end = range.end
    if kept.size >= MAX-OUT-OF-ORDER-RANGES_: return false
    if not stack_.memory.take count now-us: return false
    data/ByteArray := ?
    if merged.is-empty:
      data = ByteArray count
      segment.copy-payload-to data --at=0 --from=from --to=(from + count)
    else:
      data = ByteArray (serial.distance merged-start merged-end)
      merged.do: | range/Range_ |
        data.replace (serial.distance merged-start range.start) range.data
      segment.copy-payload-to data --at=(serial.distance merged-start sequence) --from=from --to=(from + count)
    range := Range_ merged-start merged-end data
    kept.add range
    kept.sort --in-place: | a/Range_ b/Range_ | (serial.distance receive-next_ a.start) - (serial.distance receive-next_ b.start)
    out-of-order_ = kept
    // Most recent range first for SACK reporting.
    last-range_ = range
    return true

  last-range_/Range_? := null

  coalesce-out-of-order_ -> none:
    while out-of-order_.size > 0:
      range/Range_ := out-of-order_.first
      if serial.less receive-next_ range.start: return
      out-of-order_.remove --at=0
      // Don't report data as selectively acknowledged that is behind RCV.NXT.
      if identical range last-range_: last-range_ = null
      if serial.less-equal range.end receive-next_: continue
      skip := serial.distance range.start receive-next_
      receive-queue_.append range.data skip range.data.size
      receive-next_ = range.end

  receive-window_ -> int:
    // Out-of-order ranges occupy positions inside this sequence span.
    // Subtracting them again would retract the right edge on reordering.
    return receive-queue_.free - (fin-in-window_ ? 1 : 0)

  in-receive-window_ sequence/int -> bool:
    window := receive-window_
    if window == 0: return false
    return serial.in-half-open-range sequence receive-next_ (serial.add receive-next_ window)

  /** RFC 9293 section 3.10.7.4 segment acceptability. */
  segment-acceptable_ segment/wire.Packet -> bool:
    length := segment.sequence-length
    window := receive-window_
    sequence := segment.sequence-number
    if length == 0:
      if window == 0: return sequence == receive-next_
      return in-receive-window_ sequence
    if window == 0: return false
    last := serial.add sequence (length - 1)
    return (in-receive-window_ sequence) or (in-receive-window_ last)

  /**
  Whether $sequence is just behind the receive window.

  The text of such a segment is dropped, but its acknowledgment and window
    are valid (RFC 9293 section 3.10.7.4). A peer that has filled our window
    has no other sequence number for its acknowledgments. Some peers, like
    lwIP, are one byte further after they have probed a closed window.
  */
  at-window-edge_ sequence/int -> bool:
    window := receive-window_
    offset := serial.distance receive-next_ sequence
    return offset == window or (window == 0 and offset == 1)

  // --- Output ------------------------------------------------------------------

  request-ack_ now-us/int --immediate/bool=false --bytes/int=0 -> none:
    if immediate:
      immediate-acks_++
      ack-deadline-us_ = now-us
      return
    ack-pending-segments_++
    ack-pending-bytes_ += bytes
    if policy.delayed-ack-us == 0 or ack-pending-segments_ >= 2 or
        ack-pending-bytes_ >= 2 * local-mss_:
      ack-deadline-us_ = now-us
    else if not ack-deadline-us_:
      ack-deadline-us_ = now-us + policy.delayed-ack-us

  has-send-work_ -> bool:
    return unsent-bytes_ > 0 or pending-fin_

  /** Sends whatever the windows allow, then a standalone ACK if one is due. */
  send-pending_ now-us/int effects/Effects -> none:
    if state == STATE-CLOSED or state == STATE-SYN-SENT: return
    if state == STATE-SYN-RECEIVED:
      if ack-deadline-us_ and ack-deadline-us_ <= now-us: send-ack_ now-us
      return
    if repair-tail_ and send-window_ > 0 and flights_.size > 0:
      retransmit_ flights_.first now-us
    if has-lost_:
      resend-lost_ now-us
      if has-lost_:
        // New data has to wait for the repairs.
        if ack-deadline-us_ and ack-deadline-us_ <= now-us: send-ack_ now-us
        return
    pending := unsent-bytes_
    if pending == 0 and not pending-fin_:
      // Nothing to send; only a due acknowledgment.
      if ack-deadline-us_ and ack-deadline-us_ <= now-us: send-ack_ now-us
      return
    if flights_.size == 0 and pending > 0 and last-send-us_ > 0 and
        now-us - last-send-us_ >= rto_.rto-us:
      congestion_.restart-after-idle
    sent := 0
    while flights_.size < policy.maximum-flights:
      unsent := unsent-bytes_
      if unsent == 0: break
      in-flight := flight-bytes_
      allowance := congestion_.send-allowance in-flight send-window_
      duplicates := congestion_.duplicate-acks
      if 0 < duplicates < 3 and not congestion_.in-fast-recovery:
        // RFC 3042 Limited Transmit can exceed the congestion window.
        // The normal allowance already respects the peer's window.
        allowance = max allowance (min (2 * send-mss_) (send-window_ - in-flight))
      amount := unsent
      if send-mss_ < amount: amount = send-mss_
      if allowance < amount: amount = allowance
      if amount <= 0: break
      full := amount == send-mss_
      if not no-delay_ and not full and in-flight > 0:
        // Nagle: one small segment outstanding at a time.
        break
      if not full and amount < unsent and not sws-override_ and
          not (max-send-window_ > 0 and 2 * amount >= max-send-window_):
        // Sender SWS avoidance: wait a bit for a full segment or window.
        if not sws-deadline-us_: sws-deadline-us_ = now-us + policy.sws-override-us
        break
      flags := wire.FLAG-ACK
      if amount == unsent: flags |= wire.FLAG-PSH
      emit-flight_ (Flight_ send-next_ amount flags now-us) now-us
      send-next_ = serial.add send-next_ amount
      sws-deadline-us_ = null
      sws-override_ = false
      sent++
      if amount == unsent or (duplicates > 0 and not congestion_.in-fast-recovery): break
    if pending-fin_ and unsent-bytes_ == 0:
      in-flight := flight-bytes_
      if send-window_ - in-flight > 0:
        send-fin_ now-us
        sent++
    if send-window_ == 0 and has-send-work_ and flights_.size == 0: arm-persist_ now-us
    if sent == 0 and ack-deadline-us_ and ack-deadline-us_ <= now-us: send-ack_ now-us

  send-fin_ now-us/int -> none:
    pending-fin_ = false
    fin-sequence_ = send-next_
    emit-flight_ (Flight_ send-next_ 1 (wire.FLAG-ACK | wire.FLAG-FIN) now-us) now-us
    send-next_ = serial.add send-next_ 1
    if state == STATE-ESTABLISHED: state = STATE-FIN-WAIT-1
    else if state == STATE-CLOSE-WAIT: state = STATE-LAST-ACK

  emit-flight_ flight/Flight_ now-us/int -> none:
    flights_.add flight
    flight-bytes_ += flight.payload-size
    emit-segment_ flight flight.length flight.flags now-us
    if not retransmit-deadline-us_: retransmit-deadline-us_ = now-us + rto_.rto-us
    last-send-us_ = now-us

  /**
  Sends the first $length bytes of sequence space covered by $flight.

  A repair has its data at $offset in the send queue.
  */
  emit-segment_ flight/Flight_ length/int flags/int now-us/int --offset/int=0 -> none:
    sequence := flight.sequence
    payload := length
    if (flags & wire.FLAG-SYN) != 0: payload--
    if (flags & wire.FLAG-FIN) != 0: payload--
    segments-sent_++
    bytes-sent_ += payload
    if sequence != send-next_ and payload > 0: retransmits_++
    // New payload is at the end of the outstanding queue.
    if sequence == send-next_: offset = flight-bytes_ - payload
    syn := (flags & wire.FLAG-SYN) != 0
    size := build-segment_ sequence flags offset payload
        --acknowledgment=((flags & wire.FLAG-ACK) != 0 ? receive-next_ : 0)
        --syn=syn
    if stack_.tcp-transmit_ this size now-us effects_ --receipt=flight:
      flight.record-attempt stack_.tx-frame_ (size - ethernet.ETHERNET-HEADER-SIZE) length
    ack-emitted_

  /**
  Sends an RFC 5961 challenge ACK, rate limited per connection (section 5).

  Without the limit, two sides that disagree about the sequence numbers would
    answer each other's acknowledgments forever.
  */
  challenge-ack_ now-us/int -> none:
    if now-us > challenge-refilled-us_:
      refill := (now-us - challenge-refilled-us_) / policy.challenge-ack-refill-us
      if refill > 0:
        challenge-tokens_ = min policy.challenge-ack-burst (challenge-tokens_ + refill)
        challenge-refilled-us_ += refill * policy.challenge-ack-refill-us
    if challenge-tokens_ == 0: return
    challenge-tokens_--
    send-ack_ now-us

  send-ack_ now-us/int -> none:
    acks-sent_++
    size := build-segment_ acceptable-sequence_ wire.FLAG-ACK 0 0 --acknowledgment=receive-next_
    stack_.tcp-transmit_ this size now-us effects_
    ack-emitted_

  /**
  The sequence number for a segment without data.

  After a window probe SND.NXT is beyond the peer's window. The peer would
    drop such a segment, together with its acknowledgment and window.
  */
  acceptable-sequence_ -> int:
    if flights_.size == 0 or state == STATE-SYN-RECEIVED: return send-next_
    if unacknowledged-bytes <= send-window_: return send-next_
    return serial.add send-una_ send-window_

  ack-emitted_ -> none:
    ack-deadline-us_ = null
    ack-pending-segments_ = 0
    ack-pending-bytes_ = 0
    last-advertised-window_ = receive-window_

  /**
  Builds a complete Ethernet/IP/TCP frame in the stack's frame buffer and
    returns its length. The Ethernet destination is filled in by the
    neighbor cache when the frame is sent.
  */
  build-segment_ sequence/int flags/int payload-offset/int payload-size/int
      --acknowledgment/int=0 --syn/bool=false -> int:
    if syn or
        (sack-permitted_ and out-of-order_.size > 0 and (flags & wire.FLAG-RST) == 0):
      return build-segment-with-options_ sequence flags payload-offset payload-size
          --acknowledgment=acknowledgment
          --syn=syn
    // Common case: no options. Start from the per-connection header template.
    frame := stack_.tx-frame_
    template := header-template_
    if not template: template = build-header-template_
    frame.replace 0 template
    header-size := template.size
    if payload-size > 0:
      send-queue_.copy-to frame header-size payload-offset payload-size
    at := header-size - wire.MINIMUM-HEADER-SIZE
    sum := ?
    if at == IPV4-SEGMENT-OFFSET_:
      // IPv4: total length, identification, header checksum.
      total := 40 + payload-size
      identification := stack_.next-identification_
      frame[16] = total >> 8
      frame[17] = total
      frame[18] = identification >> 8
      frame[19] = identification
      sum = ip-sum-base_ + total + identification
      while sum > 0xffff: sum = (sum & 0xffff) + (sum >> 16)
      sum = 0xffff - sum
      frame[24] = sum >> 8
      frame[25] = sum
    else:
      // IPv6: only the payload length changes.
      size := wire.MINIMUM-HEADER-SIZE + payload-size
      frame[18] = size >> 8
      frame[19] = size
    // TCP: sequence, acknowledgment, flags, window, checksum.
    BIG-ENDIAN.put-uint32 frame (at + 4) sequence
    BIG-ENDIAN.put-uint32 frame (at + 8) acknowledgment
    frame[at + 13] = flags
    window := (flags & wire.FLAG-RST) != 0 ? 0 : receive-window_
    frame[at + 14] = window >> 8
    frame[at + 15] = window
    sum = tcp-sum-base_ + 20 + payload-size
    while sum > 0xffff: sum = (sum & 0xffff) + (sum >> 16)
    sum = 0xffff - (internet-checksum-sum_ frame at (header-size + payload-size) sum)
    frame[at + 16] = sum >> 8
    frame[at + 17] = sum
    return header-size + payload-size

  /** Builds a segment with TCP options. */
  build-segment-with-options_ sequence/int flags/int payload-offset/int payload-size/int
      --acknowledgment/int --syn/bool=false -> int:
    edges/List? := null
    if sack-permitted_ and not syn and out-of-order_.size > 0 and (flags & wire.FLAG-RST) == 0:
      edges = sack-edges_
      // A full-size data segment may have no room left for SACK options.
      // Keep as many complete blocks as the path allows.
      if payload-size + 4 + 4 * edges.size > send-mss_:
        count := min edges.size (((send-mss_ - payload-size - 4) / 8) * 2)
        edges = count > 0 ? edges[..count] : null
    header-size := wire.MINIMUM-HEADER-SIZE
    if syn: header-size += 8  // MSS (4) + SACK-permitted (2), padded.
    if edges: header-size += 4 + 4 * edges.size
    header-size = ((header-size + 3) / 4) * 4
    is-ipv6 := local-address.size == 16
    ip-size := is-ipv6 ? ipv6.MINIMUM-HEADER-SIZE : ipv4.MINIMUM-HEADER-SIZE
    segment-offset := ethernet.ETHERNET-HEADER-SIZE + ip-size
    frame := stack_.tx-frame_
    if payload-size > 0:
      send-queue_.copy-to frame (segment-offset + header-size) payload-offset payload-size
    window := (flags & wire.FLAG-RST) != 0 ? 0 : receive-window_
    wire.write-header frame local-address remote-address local-port remote-port
        sequence
        acknowledgment
        flags
        window
        --at=segment-offset
        --payload-size=payload-size
        --maximum-segment-size=(syn ? local-mss_ : null)
        --sack-permitted=syn
        --sack-edges=edges
    segment-size := header-size + payload-size
    if is-ipv6:
      ipv6.write-header frame local-address remote-address wire.PROTOCOL-NUMBER
          --at=ethernet.ETHERNET-HEADER-SIZE
          --payload-size=segment-size
          --hop-limit=stack_.ttl
      ethernet.write-header frame BROADCAST-HARDWARE-ADDRESS stack_.hardware-address ethernet.ETHERTYPE-IPV6
    else:
      ipv4.write-header frame local-address remote-address wire.PROTOCOL-NUMBER
          --at=ethernet.ETHERNET-HEADER-SIZE
          --payload-size=segment-size
          --identification=stack_.next-identification_
          --ttl=stack_.ttl
          --dont-fragment
      ethernet.write-header frame BROADCAST-HARDWARE-ADDRESS stack_.hardware-address ethernet.ETHERTYPE-IPV4
    return segment-offset + segment-size

  /**
  Builds the constant Ethernet, IP and TCP header bytes of this connection
    and the partial checksums over their constant words.
  */
  build-header-template_ -> ByteArray:
    is-ipv6 := local-address.size == 16
    ip-at := ethernet.ETHERNET-HEADER-SIZE
    at := ip-at + (is-ipv6 ? ipv6.MINIMUM-HEADER-SIZE : ipv4.MINIMUM-HEADER-SIZE)
    template := ByteArray (at + wire.MINIMUM-HEADER-SIZE)
    ethernet.write-header template BROADCAST-HARDWARE-ADDRESS stack_.hardware-address
        is-ipv6 ? ethernet.ETHERTYPE-IPV6 : ethernet.ETHERTYPE-IPV4
    if is-ipv6:
      ipv6.write-header template local-address remote-address wire.PROTOCOL-NUMBER
          --at=ip-at
          --payload-size=wire.MINIMUM-HEADER-SIZE
          --hop-limit=stack_.ttl
    else:
      ipv4.write-header template local-address remote-address wire.PROTOCOL-NUMBER
          --at=ip-at
          --payload-size=wire.MINIMUM-HEADER-SIZE
          --identification=0
          --ttl=stack_.ttl
          --dont-fragment
      // Length, identification and checksum are patched per segment.
      template[16] = 0
      template[17] = 0
      template[24] = 0
      template[25] = 0
      ip-sum-base_ = internet-checksum-sum_ template ip-at at 0
    template[at] = local-port >> 8
    template[at + 1] = local-port
    template[at + 2] = remote-port >> 8
    template[at + 3] = remote-port
    template[at + 12] = 0x50  // Data offset 5, no options.
    // Pseudo header: addresses and protocol; the length is added per segment.
    tcp-sum-base_ = internet-checksum-sum_ template (at - 2 * local-address.size) at wire.PROTOCOL-NUMBER
    header-template_ = template
    return template

  /** Receiver SACK edges: the most recent range first, then the rest. */
  sack-edges_ -> List:
    edges := []
    if last-range_:
      edges.add last-range_.start
      edges.add last-range_.end
    out-of-order_.do: | range/Range_ |
      if edges.size >= 2 * MAX-SACK-BLOCKS_: continue.do
      if identical range last-range_: continue.do
      edges.add range.start
      edges.add range.end
    return edges

  /** Hands the segment just built into the stack's frame buffer to the stack. */
  transmit_ length/int now-us/int -> none:
    stack_.tcp-transmit_ this length now-us effects_

  /** Applies a smaller advertised link MTU to new segments and retransmissions. */
  limit-mss_ limit/int -> none:
    local-mss_ = min local-mss_ limit
    if limit < send-mss_:
      send-mss_ = limit
      congestion_.resize-smss-downward_ limit

  /** Checks for an admitted, unacknowledged segment starting at $sequence. */
  has-flight sequence/int --total-length/int?=null -> bool:
    flights_.do: | flight/Flight_ |
      if flight.sequence == sequence and flight.total-length > 0 and
          (not total-length or flight.total-length == total-length): return true
    return false

  /**
  Records a candidate path MTU for an exact quoted transmission. An ACK
    through its end discards the claim. Only a normal RTO applies it.

  The $identification is the IPv4 Identification field, when present.
  */
  reduce-path-mtu mtu/int --sequence/int --identification/int?=null --total-length/int -> none:
    is-ipv6 := local-address.size == 16
    minimum-mtu := is-ipv6 ? (max 1280 policy.minimum-path-mtu) : policy.minimum-path-mtu
    ip-size := is-ipv6 ? ipv6.MINIMUM-HEADER-SIZE : ipv4.MINIMUM-HEADER-SIZE
    if mtu == 0 and not is-ipv6:
      // Older routers omit the MTU. Try the next lower RFC 1191 plateau.
      [68, 296, 508, 1006, 1492, 2002, 4352, 8166, 17914, 32000, 65535].do: | plateau/int |
        if plateau < total-length: mtu = plateau
    candidate-mss := mtu - ip-size - wire.MINIMUM-HEADER-SIZE
    if mtu < minimum-mtu or mtu >= total-length or candidate-mss >= send-mss_: return
    flights_.do: | flight/Flight_ |
      if flight.sequence != sequence: continue.do
      if flight.identification != identification or flight.total-length != total-length: return
      if flight.candidate-mss == 0 or candidate-mss < flight.candidate-mss:
        flight.candidate-mss = candidate-mss
        flight.candidate-length = flight.admitted-length
      return

  // --- Termination -----------------------------------------------------------------

  /**
  Enters TIME-WAIT: the stack keeps a compact entry for 2 MSL and this
    connection closes. Data delivered before the peer's FIN stays readable.
  */
  enter-time-wait_ now-us/int effects/Effects -> none:
    stack_.enter-time-wait_ this now-us
    enter-closed_ "closed" effects

  enter-closed_ reason/string effects/Effects -> none:
    if accept-queue_:
      accept-queue_.remove this
      accept-queue_ = null
    state = STATE-CLOSED
    clear-timers_
    release-buffers_ --keep-unread=(reason == "closed")
    close-reason = reason
    effects.tcp-closed this reason

  clear-timers_ -> none:
    retransmit-deadline-us_ = null
    persist-deadline-us_ = null
    ack-deadline-us_ = null
    sws-deadline-us_ = null
    close-deadline-us_ = null
    keepalive-deadline-us_ = null

  release-buffers_ --keep-unread/bool -> none:
    flights_ = []
    has-lost_ = false
    flight-bytes_ = 0
    send-queue_.clear
    out-of-order_ = []
    last-range_ = null
    if not keep-unread or reader-closed_:
      receive-queue_.clear
      eof-received_ = true
