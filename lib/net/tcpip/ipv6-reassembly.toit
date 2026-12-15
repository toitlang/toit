// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import io show BIG-ENDIAN

import .wire.ipv6 as ipv6

/** Bounds incomplete IPv6 datagrams on one interface. */
class Ipv6ReassemblyPolicy:
  max-datagrams/int
  max-source-datagrams/int
  max-bytes/int
  max-source-bytes/int
  max-fragments/int
  max-source-fragments/int
  max-datagram-fragments/int
  max-datagram-size/int
  timeout-us/int

  constructor --.max-datagrams=4 --.max-source-datagrams=2
      --.max-bytes=16_384 --.max-source-bytes=8192
      --.max-fragments=64 --.max-source-fragments=32 --.max-datagram-fragments=32
      --.max-datagram-size=8192 --.timeout-us=60_000_000:
    if not 1 <= max-source-datagrams <= max-datagrams or
        not 1500 <= max-datagram-size <= 65_575 or
        not max-datagram-size <= max-source-bytes <= max-bytes or
        not 2 <= max-datagram-fragments <= max-source-fragments <= max-fragments or
        timeout-us <= 0:
      throw "INVALID_ARGUMENT"

/** Reports queued, duplicate, complete, or dropped fragment input. */
class Ipv6ReassemblyResult:
  status/string
  reason/string?
  packet/ByteArray?
  quote/ByteArray?

  constructor .status .reason .packet --.quote=null:

/** Transfers one expired entry's optional fragment-zero ICMPv6 quote. */
class Ipv6ReassemblyExpiry:
  quote/ByteArray?

  constructor .quote:

QUEUED_ ::= Ipv6ReassemblyResult "queued" null null
DUPLICATE_ ::= Ipv6ReassemblyResult "duplicate" null null
MAXIMUM-PACKET-SIZE_ ::= ipv6.MINIMUM-HEADER-SIZE + ipv6.MAXIMUM-PAYLOAD-SIZE
FRAGMENT-HEADER-SIZE_ ::= 8
MAXIMUM-QUOTE-SIZE_ ::= 1280 - ipv6.MINIMUM-HEADER-SIZE - 8

/**
Reassembles IPv6 fragments with bounded, owned sparse storage.

The caller enforces link and address policy before calling $accept. Atomic
  fragments bypass the reassembler. Byte quotas charge copied payload and the
  first-fragment header. Admission never evicts another datagram. Exact
  duplicate fragments keep the original deadline. Overlapping fragments and
  inconsistent geometry discard the datagram and quarantine its association
  until the original deadline.
*/
class Ipv6Reassembler:
  policy/Ipv6ReassemblyPolicy
  slots_/List

  constructor --.policy/Ipv6ReassemblyPolicy=Ipv6ReassemblyPolicy:
    slots_ = List policy.max-datagrams

  /** Returns the number of occupied slots, including quarantined datagrams. */
  datagrams -> int:
    count := 0
    slots_.do: if it: count++
    return count

  /** Returns the number of copied fragment payloads. */
  fragments -> int:
    count := 0
    slots_.do: | entry/Entry_? |
      if entry and entry.pieces: count += entry.pieces.size
    return count

  /** Returns the charged payload and saved-header bytes. */
  retained-bytes -> int:
    count := 0
    slots_.do: | entry/Entry_? |
      if entry: count += entry.bytes
    return count

  /** Returns the earliest absolute expiry, or null when empty. */
  next-deadline -> int?:
    result/int? := null
    slots_.do: | entry/Entry_? |
      if entry and (not result or entry.deadline < result): result = entry.deadline
    return result

  /** Admits $packet at monotonic $now-us and returns a rebuilt packet on completion. */
  accept packet/ipv6.Packet now-us/int -> Ipv6ReassemblyResult:
    if now-us < 0: throw "INVALID_ARGUMENT"
    if not packet.fragmented: return dropped_ "not-fragmented"
    start := packet.fragment-offset
    more := packet.more-fragments
    payload := packet.payload
    end := start + payload.size
    index := -1
    free := -1
    source-datagrams := 0
    source-bytes := 0
    source-fragments := 0
    slots_.size.repeat: | slot/int |
      entry/Entry_? := slots_[slot]
      if not entry:
        if free < 0: free = slot
        continue.repeat
      if not (packet.source-equals entry.source): continue.repeat
      source-datagrams++
      source-bytes += entry.bytes
      if entry.pieces: source-fragments += entry.pieces.size
      if packet.identification == entry.identification and (packet.destination-equals entry.destination):
        index = slot
    old/Entry_? := index < 0 ? null : slots_[index]
    if old and old.deadline <= now-us: return dropped_ "reassembly-expired"
    if old and not old.pieces: return dropped_ "reassembly-quarantined"

    header/ByteArray? := old and old.header
    header-size := header ? header.size - FRAGMENT-HEADER-SIZE_ : ipv6.MINIMUM-HEADER-SIZE
    if not header and start == 0: header-size = packet.header-length - FRAGMENT-HEADER-SIZE_
    extent := old ? (max end (old.pieces.last as Piece_).end) : end
    if header-size + extent > MAXIMUM-PACKET-SIZE_:
      return quarantine_ old "invalid-fragment-size"
    if header-size + extent > policy.max-datagram-size:
      return quarantine_ old "datagram-size-limit"

    terminal/int? := old and old.terminal
    packet-header := packet.header
    codepoint := ((packet-header.byte-at 1) >> 4) & 3
    ecn := (old ? old.ecn : 0) | (1 << codepoint)
    if ((ecn & 1) != 0 and ecn != 1) or ecn == 6:
      return quarantine_ old "inconsistent-fragment-ecn"
    if old:
      if terminal and (end > terminal or (more and end >= terminal) or
          (not more and end != terminal)):
        return quarantine_ old "inconsistent-fragment-end"
      old.pieces.do: | piece/Piece_ |
        if not more and piece.end > end:
          return quarantine_ old "inconsistent-fragment-end"
        if start < piece.end and piece.start < end:
          if start == piece.start and end == piece.end and more == piece.more and
              payload.equals-bytes piece.data:
            old.ecn = ecn
            return DUPLICATE_
          return quarantine_ old "overlapping-fragment"
    if not more: terminal = end

    if not old:
      if free < 0: return dropped_ "datagram-limit"
      if source-datagrams >= policy.max-source-datagrams: return dropped_ "source-datagram-limit"
      if now-us > int.MAX - policy.timeout-us: return dropped_ "invalid-time"
      index = free
    added := payload.size + (start == 0 ? packet.header-length : 0)
    if retained-bytes + added > policy.max-bytes: return dropped_ "byte-limit"
    if source-bytes + added > policy.max-source-bytes: return dropped_ "source-byte-limit"
    if fragments >= policy.max-fragments: return dropped_ "fragment-limit"
    if source-fragments >= policy.max-source-fragments: return dropped_ "source-fragment-limit"
    if old and old.pieces.size >= policy.max-datagram-fragments:
      return dropped_ "datagram-fragment-limit"

    piece := Piece_ start more payload.copy
    pieces := old ? old.pieces.copy : []
    pieces.add piece
    pieces.sort --in-place: | first/Piece_ second/Piece_ | first.start - second.start
    link-offset/int? := old and old.link-offset
    if start == 0:
      header = packet-header.copy
      link-offset = packet.fragment-link-offset
    if header and terminal and complete_ pieces terminal:
      result := assemble_ header link-offset pieces terminal ecn
      slots_[index] = null
      return result

    source := old ? old.source : packet.source
    destination := old ? old.destination : packet.destination
    deadline := old ? old.deadline : now-us + policy.timeout-us
    slots_[index] = Entry_ source destination packet.identification deadline pieces terminal ecn
        --header=header
        --link-offset=link-offset
    return QUEUED_

  /** Removes the earliest expired datagram and returns its optional first-fragment quote. */
  take-expired now-us/int -> Ipv6ReassemblyExpiry?:
    if now-us < 0: throw "INVALID_ARGUMENT"
    selected := -1
    earliest := now-us
    slots_.size.repeat: | index/int |
      entry/Entry_? := slots_[index]
      if entry and entry.deadline <= now-us and (selected < 0 or entry.deadline < earliest):
        selected = index
        earliest = entry.deadline
    if selected < 0: return null
    entry/Entry_ := slots_[selected]
    quote := entry.header ? (make-quote_ entry.header (entry.pieces.first as Piece_).data) : null
    result := Ipv6ReassemblyExpiry quote
    slots_[selected] = null
    return result

  /** Releases all fragments and quarantined associations. */
  clear -> none:
    slots_.size.repeat: slots_[it] = null

  quarantine_ entry/Entry_? reason/string -> Ipv6ReassemblyResult:
    result := dropped_ reason
    if entry:
      entry.pieces = null
      entry.header = null
    return result

  static complete_ pieces/List terminal/int -> bool:
    position := 0
    pieces.do: | piece/Piece_ |
      if piece.start != position: return false
      position = piece.end
    return position == terminal

  static assemble_ header/ByteArray link-offset/int pieces/List terminal/int ecn/int -> Ipv6ReassemblyResult:
    header-size := header.size - FRAGMENT-HEADER-SIZE_
    packet := ByteArray (header-size + terminal)
    packet.replace 0 header 0 header-size
    packet[link-offset] = header[header-size]
    BIG-ENDIAN.put-uint16 packet 4 (packet.size - ipv6.MINIMUM-HEADER-SIZE)
    codepoint := (ecn & 8) != 0 ? 3 : ecn == 4 ? 2 : ecn == 2 ? 1 : 0
    packet[1] = (packet[1] & 0xcf) | (codepoint << 4)
    pieces.do: | piece/Piece_ | packet.replace (header-size + piece.start) piece.data
    quote := make-quote_ header (pieces.first as Piece_).data
    return Ipv6ReassemblyResult "complete" null packet --quote=quote

  static make-quote_ header/ByteArray first-payload/ByteArray -> ByteArray:
    header-size := min header.size MAXIMUM-QUOTE-SIZE_
    payload-size := min first-payload.size (MAXIMUM-QUOTE-SIZE_ - header-size)
    quote := ByteArray (header-size + payload-size)
    quote.replace 0 header 0 header-size
    quote.replace header-size first-payload 0 payload-size
    return quote

class Entry_:
  source/ByteArray
  destination/ByteArray
  identification/int
  deadline/int
  pieces/List? := ?
  terminal/int?
  ecn/int := ?
  header/ByteArray? := ?
  link-offset/int?

  constructor .source .destination .identification .deadline .pieces .terminal .ecn
      --.header --.link-offset:

  bytes -> int:
    size := header ? header.size : 0
    if pieces: pieces.do: | piece/Piece_ | size += piece.data.size
    return size

class Piece_:
  start/int
  more/bool
  data/ByteArray

  constructor .start .more .data:

  end -> int: return start + data.size

dropped_ reason/string -> Ipv6ReassemblyResult:
  return Ipv6ReassemblyResult "dropped" reason null
