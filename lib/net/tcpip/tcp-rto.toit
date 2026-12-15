// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

// RFC 6298 recommends a 1 s floor but notes that lower values are common;
// a 300 ms floor keeps loss recovery on a LAN responsive.
MINIMUM-RTO-US_ ::= 300_000
INITIAL-RTO-US_ ::= 1_000_000
DEFAULT-MAXIMUM-RTO-US_ ::= 60_000_000
DATA-RTO-AFTER-RETRANSMITTED-SYN-US_ ::= 3_000_000

/** Integer-microsecond RFC 6298 retransmission-timeout estimator. */
class TcpRtoEstimator:
  clock-granularity-us_/int
  maximum-rto-us_/int
  srtt-us_/int? := null
  rttvar-us_/int := 0
  rto-us_/int := INITIAL-RTO-US_
  syn-retransmitted_/bool := false

  constructor --clock-granularity-us/int=1_000 --maximum-rto-us/int=60_000_000:
    if clock-granularity-us <= 0 or
        maximum-rto-us < DEFAULT-MAXIMUM-RTO-US_:
      throw "INVALID_ARGUMENT"
    clock-granularity-us_ = clock-granularity-us
    maximum-rto-us_ = maximum-rto-us

  smoothed-rtt-us -> int?: return srtt-us_
  variation-us -> int: return rttvar-us_
  rto-us -> int: return rto-us_

  copy -> TcpRtoEstimator:
    result := TcpRtoEstimator \
        --clock-granularity-us=clock-granularity-us_ \
        --maximum-rto-us=maximum-rto-us_
    result.srtt-us_ = srtt-us_
    result.rttvar-us_ = rttvar-us_
    result.rto-us_ = rto-us_
    result.syn-retransmitted_ = syn-retransmitted_
    return result

  /** Incorporates one unambiguous RTT sample; retransmitted samples are ignored. */
  sample measured-us/int --retransmitted/bool=false -> none:
    if measured-us <= 0: throw "INVALID_ARGUMENT"
    if retransmitted: return
    old-srtt := srtt-us_
    if not old-srtt:
      srtt-us_ = measured-us
      rttvar-us_ = measured-us / 2
    else:
      difference := absolute_ (old-srtt - measured-us)
      // RFC 6298 requires RTTVAR to use the old SRTT.
      rttvar-us_ = (3 * rttvar-us_ + difference) / 4
      srtt-us_ = (7 * old-srtt + measured-us) / 8
    recompute_

  /** Applies the required exponential timeout backoff. */
  backoff --syn/bool=false -> none:
    if syn: syn-retransmitted_ = true
    rto-us_ = min maximum-rto-us_ (rto-us_ * 2)

  /**
  Undoes timeout backoff once the peer acknowledges new data, as Linux and
    BSD do; Karn's rule alone could otherwise keep the RTO at its maximum
    through a lossy period.
  */
  acknowledged -> none:
    if srtt-us_: recompute_
    else: rto-us_ = INITIAL-RTO-US_

  /** Records a SYN retransmission that was not caused by the RTO timer. */
  note-syn-retransmitted -> none:
    syn-retransmitted_ = true

  /** Applies RFC 6298's conservative post-handshake reset when needed. */
  enter-established -> none:
    if syn-retransmitted_ and rto-us_ < DATA-RTO-AFTER-RETRANSMITTED-SYN-US_:
      rto-us_ = DATA-RTO-AFTER-RETRANSMITTED-SYN-US_

  recompute_ -> none:
    srtt := srtt-us_
    if not srtt: return
    variation := max clock-granularity-us_ (4 * rttvar-us_)
    rto-us_ = max MINIMUM-RTO-US_ (min maximum-rto-us_ (srtt + variation))

absolute_ value/int -> int: return value < 0 ? -value : value
