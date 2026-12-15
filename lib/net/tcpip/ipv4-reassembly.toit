// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can
// be found in the lib/LICENSE file.

import io show BIG-ENDIAN

import .checksum show internet-checksum
import .packet show PacketView
import .wire.ipv4 as ipv4

DEFAULT-IPV4-REASSEMBLY-POLICY ::= Ipv4ReassemblyPolicy

/**
Bounds incomplete IPv4 datagrams on one interface.

Byte limits charge copied payload and the saved fragment-zero header, not
  object overhead. Slots, fragment counts and maximum output size additionally
  bound the object population and completion buffer. Defaults are policy,
  not protocol maxima. Source quotas supplement, but cannot replace, global
  limits because source addresses can be forged.
*/
class Ipv4ReassemblyPolicy:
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
        not 576 <= max-datagram-size <= 0xffff or
        not max-datagram-size <= max-source-bytes <= max-bytes or
        not 2 <= max-datagram-fragments <= max-source-fragments <= max-fragments or
        timeout-us <= 0:
      throw "INVALID_ARGUMENT"

/** Reports queued, duplicate, complete, or dropped fragment input. */
class Ipv4ReassemblyResult:
  status/string
  reason/string?
  packet/ByteArray?
  quote/ByteArray?

  constructor .status .reason .packet --.quote=null:

/** Transfers one expired entry's optional fragment-zero ICMP quote. */
class Ipv4ReassemblyExpiry:
  quote/ByteArray?

  constructor .quote:

QUEUED_ ::= Ipv4ReassemblyResult "queued" null null
DUPLICATE_ ::= Ipv4ReassemblyResult "duplicate" null null

/**
Reassembles IPv4 fragments with bounded, owned sparse storage.

The caller must enforce link, destination, source-address and protocol policy
  before admission. This engine checks IPv4 structure/checksum/TTL and fragment
  geometry. It is interface-scoped and must be cleared on configuration/link
  authority changes.

Exact duplicate spans are tolerated without refreshing expiry. Other overlaps,
  contradictory terminal lengths and incompatible ECN mixtures quarantine the
  tuple until its original deadline, releasing all payload storage. Completion
  and admission prepare all allocations before replacing one slot reference.
*/
class Ipv4Reassembler:
  policy/Ipv4ReassemblyPolicy
  slots_/List
  generation_/int := 0

  constructor --.policy/Ipv4ReassemblyPolicy=Ipv4ReassemblyPolicy:
    slots_ = List policy.max-datagrams

  /** Returns the number of occupied slots, including quarantined tuples. */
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

  /** Returns charged payload and saved-header bytes. */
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

  /**
  Admits a fragment at monotonic $now-us and possibly returns a complete packet.

  Expired entries are not silently reused: the owner must drain $take-expired
    to preserve required ICMP timeout reporting. Admission does not evict other
    entries to make room. Input mutation after this call cannot alter retained
    fragments. Exceptions before publication leave the old slot unchanged.
  */
  accept bytes/PacketView now-us/int -> Ipv4ReassemblyResult:
    return accept bytes now-us: | _result | null

  /**
  Delivers a completed result through $completed before releasing its tuple.

  The block is called only for completion, never for queued, duplicate or
    rejected input. If it throws, earlier fragments and their original deadline
    remain available; the caller may retry just the completing input. Mutation
    reentry is rejected while the block runs. The block must finish fallible
    delivery before returning: no allocation or testing callback follows it.
  */
  accept bytes/PacketView now-us/int [completed] -> Ipv4ReassemblyResult:
    if now-us < 0: throw "INVALID_ARGUMENT"
    return accept_ bytes now-us completed

  accept_ bytes/PacketView now-us/int [completed] -> Ipv4ReassemblyResult:
    packet := ipv4.parse bytes
    if not packet: return dropped_ "invalid-ipv4"
    if not packet.checksum-valid: return dropped_ "invalid-ipv4-checksum"
    if error := packet.options-error: return dropped_ error
    if packet.ttl == 0: return dropped_ "expired-ipv4"
    flags := packet.fragmentation
    start := (flags & 0x1fff) * 8
    more := (flags & 0x2000) != 0
    if start == 0 and not more: return dropped_ "not-fragmented"
    if (flags & 0xc000) != 0: return dropped_ "invalid-fragment-flags"
    payload := packet.payload
    end := start + payload.size
    if payload.size == 0 or (more and payload.size % 8 != 0) or end > 0xffff - 20:
      return dropped_ "invalid-fragment-size"
    if end + 20 > policy.max-datagram-size: return dropped_ "datagram-size-limit"
    source/int := bytes.uint32 12
    destination/int := bytes.uint32 16
    identification/int := bytes.uint16 4
    protocol := packet.protocol
    index := -1
    free := -1
    source-count := 0
    source-bytes := 0
    source-fragments := 0
    slots_.size.repeat: | i/int |
      entry/Entry_? := slots_[i]
      if not entry:
        if free < 0: free = i
        continue.repeat
      if entry.source == source:
        source-count++
        source-bytes += entry.bytes
        if entry.pieces: source-fragments += entry.pieces.size
        if entry.destination == destination and entry.identification == identification and
            entry.protocol == protocol:
          index = i
    old/Entry_? := index < 0 ? null : slots_[index]
    if old and old.deadline <= now-us: return dropped_ "reassembly-expired"
    if old and not old.pieces: return dropped_ "reassembly-quarantined"
    // A late fragment zero can reveal a larger header than the conservative
    // 20-byte bound used before it arrived. Include already retained tails.
    header-size := old and old.header
        ? old.header.size
        : start == 0 ? packet.header-length : 20
    extent := old ? (max end (old.pieces.last as Piece_).end) : end
    if header-size + extent > 0xffff:
      return quarantine_ old "invalid-fragment-size"
    if header-size + extent > policy.max-datagram-size:
      return quarantine_ old "datagram-size-limit"
    terminal/int? := old and old.terminal
    ecn := (old ? old.ecn : 0) | (1 << ((bytes.byte-at 1) & 3))
    // CE survives any ECT mixture. Not-ECT mixed with an ECN-capable codepoint
    // is rejected; a non-CE ECT(0)/ECT(1) mixture is conservatively rejected.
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
            // CE on an exact duplicate still contributes to the final packet.
            if old.ecn != ecn:
              old.ecn = ecn
              generation_++
            return DUPLICATE_
          return quarantine_ old "overlapping-fragment"
    if not more: terminal = end
    if not old:
      if free < 0: return dropped_ "datagram-limit"
      if source-count >= policy.max-source-datagrams: return dropped_ "source-datagram-limit"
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
    header/ByteArray? := old and old.header
    if start == 0:
      header = (bytes.subview 0 --to=packet.header-length).copy
    complete := false
    if header and terminal:
      position := 0
      contiguous := true
      pieces.do: | item/Piece_ |
        if item.start != position: contiguous = false
        if contiguous: position = item.end
      complete = contiguous and position == terminal
    if complete:
      assembled := ByteArray (header.size + terminal)
      assembled.replace 0 header
      pieces.do: | item/Piece_ | assembled.replace (header.size + item.start) item.data
      codepoint := (ecn & 8) != 0 ? 3 : ecn == 4 ? 2 : ecn == 2 ? 1 : 0
      assembled[1] = (assembled[1] & 0xfc) | codepoint
      BIG-ENDIAN.put-uint16 assembled 2 assembled.size
      BIG-ENDIAN.put-uint16 assembled 6 0
      BIG-ENDIAN.put-uint16 assembled 10 0
      BIG-ENDIAN.put-uint16 assembled 10
          internet-checksum (PacketView assembled --to=header.size)
      quote := ByteArray (header.size + 8)
      quote.replace 0 header
      quote.replace header.size (pieces.first as Piece_).data 0 8
      result := Ipv4ReassemblyResult "complete" null assembled --quote=quote
      completed.call result
      slots_[index] = null
      generation_++
      return result
    replacement := Entry_ source destination identification protocol \
        (old ? old.deadline : now-us + policy.timeout-us) pieces header terminal ecn
    slots_[index] = replacement
    generation_++
    return QUEUED_

  /**
  Removes one expired entry and returns its optional owned ICMP quote.

  The quote is the original fragment-zero header plus its first eight payload
    bytes. Quarantined or zero-fragment-missing entries return a null quote.
  The caller must apply ICMP suppression/rate policy before sending an error.
  Allocation failure leaves the entry available for retry or terminal cleanup.
  */
  take-expired now-us/int -> Ipv4ReassemblyExpiry?:
    return take-expired now-us: | _expiry | null

  /**
  Reports an expired entry through $publish before releasing its storage.

  The block receives the prepared expiry result and must complete all fallible
    reporting before returning. If it throws, the entry and its original
    deadline remain available for retry. Reentrant mutation is rejected while
    the block runs. No allocation or testing callback follows the block.
  */
  take-expired now-us/int [publish] -> Ipv4ReassemblyExpiry?:
    if now-us < 0: throw "INVALID_ARGUMENT"
    selected := -1
    earliest := now-us
    slots_.size.repeat: | index/int |
      candidate/Entry_? := slots_[index]
      if candidate and candidate.deadline <= now-us and
          (selected < 0 or candidate.deadline < earliest):
        selected = index
        earliest = candidate.deadline
    if selected < 0: return null
    entry := slots_[selected] as Entry_
    quote/ByteArray? := null
    if entry.header:
      first/Piece_ := entry.pieces.first
      quote = ByteArray (entry.header.size + 8)
      quote.replace 0 entry.header
      quote.replace entry.header.size first.data 0 8
    result := Ipv4ReassemblyExpiry quote
    publish.call result
    slots_[selected] = null
    generation_++
    return result

  /** Releases all fragments and quarantines without allocating. */
  clear -> none:
    slots_.size.repeat: slots_[it] = null
    generation_++

  quarantine_ entry/Entry_? reason/string -> Ipv4ReassemblyResult:
    result := dropped_ reason
    if entry:
      entry.pieces = null
      entry.header = null
      generation_++
    return result


class Entry_:
  source/int
  destination/int
  identification/int
  protocol/int
  deadline/int
  pieces/List? := ?
  header/ByteArray? := ?
  terminal/int?
  ecn/int := ?

  constructor .source .destination .identification .protocol .deadline .pieces .header .terminal .ecn:

  bytes -> int:
    count := header ? header.size : 0
    if pieces: pieces.do: | piece/Piece_ | count += piece.data.size
    return count

class Piece_:
  start/int
  more/bool
  data/ByteArray

  constructor .start .more .data:

  end -> int: return start + data.size

dropped_ reason/string -> Ipv4ReassemblyResult:
  return Ipv4ReassemblyResult "dropped" reason null
