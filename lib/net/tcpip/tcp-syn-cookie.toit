// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import crypto.siphash show siphash
import io show BIG-ENDIAN

import .tcp-serial as serial

EPOCH-US ::= 15_000_000
MSS-CLASSES ::= [256, 468, 536, 996, 1300, 1440, 1460, 8960]

DOMAIN-0_ ::= 0x54  // T.
DOMAIN-1_ ::= 0x43  // C.
DOMAIN-2_ ::= 0x30  // 0.
DOMAIN-3_ ::= 0x31  // 1.
TAG-MASK_ ::= 0x0fff_ffff

/** Work policy for global cookie responses and per-listener verification. */
class TcpSynCookiePolicy:
  burst/int
  refill-interval-us/int
  verification-burst/int
  verification-refill-interval-us/int

  constructor --.burst=8 --.refill-interval-us=50_000
      --.verification-burst=16
      --.verification-refill-interval-us=20_000:
    if not 0 < burst <= 256 or refill-interval-us < 1_000 or
        not 0 < verification-burst <= 1_024 or
        verification-refill-interval-us < 100:
      throw "INVALID_ARGUMENT"

/** Snapshot of counters for the stack's SYN-cookie fallback. */
class TcpSynCookieStatistics:
  generated/int
  admitted/int
  rejected/int
  rate-limited/int
  validated/int
  invalid/int
  expired/int
  promotion-full/int
  secret-failures/int
  verification-rate-limited/int

  constructor .generated .admitted .rejected .rate-limited .validated
      .invalid .expired .promotion-full .secret-failures
      .verification-rate-limited:

/** One stateless SYN-ACK sequence and its authenticated peer MSS class. */
class TcpSynCookie:
  initial-sequence/int
  epoch/int
  peer-mss/int
  mss-index/int

  constructor .initial-sequence .epoch .peer-mss .mss-index:

/** Result of checking a candidate final ACK. */
class TcpSynCookieValidation:
  valid/bool
  expired/bool
  epoch/int?
  initial-sequence/int
  remote-initial-sequence/int
  peer-mss/int?

  constructor .valid .expired .epoch .initial-sequence
      .remote-initial-sequence .peer-mss:

/** Two-slot, lazily rotating SipHash SYN-cookie secrets. */
class TcpSynCookies:
  secret-source_/Lambda
  keys_/List := [null, null]
  epochs_/List := [-1, -1]
  epoch-floor_/int := -1
  generation_/int := 0

  constructor .secret-source_:

  /** Advances the domain generation for counter-boundary tests. */
  advance-generation-for-testing_ value/int -> none:
    if value < generation_: throw "INVALID_ARGUMENT"
    generation_ = value

  /** Returns detached authority and key bytes for failure-atomicity tests. */
  state-for-testing_ -> List:
    key-0/ByteArray? := keys_[0]
    key-1/ByteArray? := keys_[1]
    return [generation_, epoch-floor_, epochs_[0], epochs_[1],
        key-0 ? key-0.copy : null, key-1 ? key-1.copy : null]

  /** Retains one owned key for erasure tests. */
  key-for-testing_ slot/int -> ByteArray?:
    return keys_[slot]

  /**
  Erases both key slots and advances the domain generation without moving time.

  A prior cookie can validate under a later repeated key only with the 28-bit
    tag's forgery/collision probability. Stack pairs this cryptographic change
    with exact listener admission-generation invalidation.

  Calculates the successor generation before erasing either key. Exhausting
    the domain counter throws `INVALID_STATE` without changing authority.
  */
  invalidate -> none:
    // Domain boxing must succeed before any owned secret is erased.
    next-generation := prepare-invalidation_
    commit-invalidation_ next-generation

  /** Calculates a successor domain without allowing signed integer rollover. */
  prepare-invalidation_ -> int:
    if generation_ == int.MAX: throw "INVALID_STATE"
    return generation_ + 1

  /**
  Erases secrets using a precomputed successor domain generation.

  The Stack publisher must revalidate the old generation before calling this
    non-reentrant commit. Ordinary callers use $invalidate.
  */
  commit-invalidation_ next-generation/int -> none:
    key-0/ByteArray? := keys_[0]
    key-1/ByteArray? := keys_[1]
    // Avoid nested fill/iteration helpers after the first byte is erased.
    index := 0
    while index < 16:
      if key-0: key-0[index] = 0
      if key-1: key-1[index] = 0
      index++
    epochs_[0] = -1
    epochs_[1] = -1
    keys_[0] = null
    keys_[1] = null
    generation_ = next-generation

  /** Returns the monotonic current cookie epoch. */
  current-epoch now-us/int -> int:
    if now-us < 0: throw "INVALID_ARGUMENT"
    epoch := now-us / EPOCH-US
    if epoch > epoch-floor_: epoch-floor_ = epoch
    return epoch-floor_

  /** Returns the candidate epoch selected by the encoded cookie slot. */
  candidate-epoch acknowledgment/int sequence/int now-us/int -> int:
    initial-sequence := serial.add acknowledgment -1
    remote-initial-sequence := serial.add sequence -1
    encoded := initial-sequence ^ remote-initial-sequence
    slot := encoded & 1
    current := current-epoch now-us
    return (current & 1) == slot ? current : current - 1

  /** Creates a cookie for the current epoch, rotating that slot lazily. */
  generate listener-instance/int local-address/ByteArray remote-address/ByteArray
      local-port/int remote-port/int remote-initial-sequence/int
      advertised-mss/int now-us/int -> TcpSynCookie?:
    validate-input_ listener-instance local-address remote-address local-port \
        remote-port remote-initial-sequence advertised-mss now-us
    mss-index := mss-index_ advertised-mss
    if mss-index < 0: return null
    epoch := current-epoch now-us
    slot := epoch & 1
    ensure-secret_ slot epoch
    tag := tag_ slot epoch listener-instance local-address remote-address \
        local-port remote-port remote-initial-sequence mss-index
    encoded := ((tag << 4) | (mss-index << 1) | slot) & 0xffff_ffff
    initial-sequence := remote-initial-sequence ^ encoded
    return TcpSynCookie initial-sequence epoch MSS-CLASSES[mss-index] mss-index

  /** Authenticates one syntactically eligible final ACK. */
  validate listener-instance/int local-address/ByteArray remote-address/ByteArray
      local-port/int remote-port/int acknowledgment/int sequence/int now-us/int
      -> TcpSynCookieValidation:
    if not 0 <= acknowledgment <= 0xffff_ffff or
        not 0 <= sequence <= 0xffff_ffff:
      throw "INVALID_ARGUMENT"
    validate-input_ listener-instance local-address remote-address local-port \
        remote-port 0 536 now-us
    initial-sequence := serial.add acknowledgment -1
    remote-initial-sequence := serial.add sequence -1
    encoded := initial-sequence ^ remote-initial-sequence
    slot := encoded & 1
    mss-index := (encoded >> 1) & 7
    received-tag := (encoded >> 4) & TAG-MASK_
    epoch := candidate-epoch acknowledgment sequence now-us
    current := current-epoch now-us
    minimum := max 0 (current - 1)
    if not minimum <= epoch <= current or
        epochs_[slot] != epoch or not keys_[slot]:
      return TcpSynCookieValidation false true epoch initial-sequence \
          remote-initial-sequence null
    expected := tag_ slot epoch listener-instance local-address remote-address \
        local-port remote-port remote-initial-sequence mss-index
    valid := (received-tag ^ expected) == 0
    return TcpSynCookieValidation valid false epoch initial-sequence \
        remote-initial-sequence (valid ? MSS-CLASSES[mss-index] : null)

  ensure-secret_ slot/int epoch/int -> none:
    if epochs_[slot] == epoch and keys_[slot]: return
    expected-generation := generation_
    expected-epoch-floor := epoch-floor_
    expected-key-0 := keys_[0]
    expected-key-1 := keys_[1]
    expected-epoch-0 := epochs_[0]
    expected-epoch-1 := epochs_[1]
    supplied := secret-source_.call
    if not supplied is ByteArray or supplied.size != 16:
      throw "INVALID_SYN_COOKIE_SECRET"
    replacement := supplied.copy
    // Entropy is application supplied and may reenter the stack.  Never
    // install a key against cookie authority that changed while it ran.
    if generation_ != expected-generation or
        epoch-floor_ != expected-epoch-floor or
        not identical keys_[0] expected-key-0 or
        not identical keys_[1] expected-key-1 or
        epochs_[0] != expected-epoch-0 or epochs_[1] != expected-epoch-1:
      replacement.fill 0
      throw "INVALID_STATE"
    old/ByteArray? := keys_[slot]
    if old: old.fill 0
    keys_[slot] = replacement
    epochs_[slot] = epoch

  tag_ slot/int epoch/int listener-instance/int local-address/ByteArray
      remote-address/ByteArray local-port/int remote-port/int
      remote-initial-sequence/int mss-index/int -> int:
    key/ByteArray := keys_[slot]
    ports-offset := 12 + local-address.size + remote-address.size
    input := ByteArray (ports-offset + 25)
    input[0] = DOMAIN-0_
    input[1] = DOMAIN-1_
    input[2] = DOMAIN-2_
    input[3] = DOMAIN-3_
    put-uint64_ input 4 listener-instance
    input.replace 12 local-address
    input.replace (12 + local-address.size) remote-address
    BIG-ENDIAN.put-uint16 input ports-offset local-port
    BIG-ENDIAN.put-uint16 input (ports-offset + 2) remote-port
    BIG-ENDIAN.put-uint32 input (ports-offset + 4) remote-initial-sequence
    put-uint64_ input (ports-offset + 8) epoch
    put-uint64_ input (ports-offset + 16) generation_
    input[ports-offset + 24] = mss-index
    digest := siphash input key --output-length=8
    return (digest[0] << 24 | digest[1] << 16 |
        digest[2] << 8 | digest[3]) & TAG-MASK_

  validate-input_ listener-instance/int local-address/ByteArray
      remote-address/ByteArray local-port/int remote-port/int
      remote-initial-sequence/int advertised-mss/int now-us/int -> none:
    if listener-instance < 0 or local-address.size != remote-address.size or
        (local-address.size != 4 and local-address.size != 16) or
        not 0 < local-port <= 0xffff or
        not 0 < remote-port <= 0xffff or
        not 0 <= remote-initial-sequence <= 0xffff_ffff or
        not 0 < advertised-mss <= 0xffff or now-us < 0:
      throw "INVALID_ARGUMENT"

mss-index_ advertised/int -> int:
  result := -1
  MSS-CLASSES.size.repeat: | index |
    if MSS-CLASSES[index] <= advertised: result = index
  return result

put-uint64_ bytes/ByteArray offset/int value/int -> none:
  if value < 0: throw "INVALID_ARGUMENT"
  8.repeat: | index |
    shift := (7 - index) * 8
    bytes[offset + index] = (value >> shift) & 0xff
