// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

/** Conservative RFC 5681 congestion bookkeeping with RFC 6582 NewReno. */
class TcpReno:
  smss_/int := ?
  congestion-window_/int := 0
  slow-start-threshold_/int := 0
  duplicate-acks_/int := 0
  fast-recovery_/bool := false
  congestion-avoidance-acknowledged_/int := 0

  constructor smss/int --initial-threshold/int=0x3fff_ffff --initial-segments/int=4:
    if smss <= 0 or initial-threshold < 2 * smss or not 1 <= initial-segments <= 4: throw "INVALID_ARGUMENT"
    smss_ = smss
    // RFC 5681 section 3.1 initial window.
    congestion-window_ = min (initial-segments * smss) (max (2 * smss) 4380)
    slow-start-threshold_ = max initial-threshold congestion-window_

  smss -> int: return smss_
  congestion-window -> int: return congestion-window_
  slow-start-threshold -> int: return slow-start-threshold_
  duplicate-acks -> int: return duplicate-acks_
  in-fast-recovery -> bool: return fast-recovery_

  /** Returns an independent copy for failure-atomic TCP state preparation. */
  copy -> TcpReno:
    result := TcpReno smss_ --initial-threshold=slow-start-threshold_
    result.congestion-window_ = congestion-window_
    result.duplicate-acks_ = duplicate-acks_
    result.fast-recovery_ = fast-recovery_
    result.congestion-avoidance-acknowledged_ = \
        congestion-avoidance-acknowledged_
    return result

  /** Conservatively rescales byte state after a downward path-MSS change. */
  resize-smss-downward_ next-smss/int -> none:
    if not 0 < next-smss <= smss_: throw "INVALID_ARGUMENT"
    if next-smss == smss_: return
    old-smss := smss_
    next-window := max next-smss ((congestion-window_ * next-smss) / old-smss)
    next-threshold := max \
        (2 * next-smss) ((slow-start-threshold_ * next-smss) / old-smss)
    smss_ = next-smss
    congestion-window_ = next-window
    slow-start-threshold_ = next-threshold
    duplicate-acks_ = 0
    fast-recovery_ = false
    congestion-avoidance-acknowledged_ = 0

  /** Returns additional bytes allowed by both congestion and peer windows. */
  send-allowance flight-size/int peer-window/int -> int:
    if flight-size < 0 or peer-window < 0: throw "INVALID_ARGUMENT"
    return max 0 ((min congestion-window_ peer-window) - flight-size)

  /** Records a forward ACK and grows for congestion-counted payload bytes. */
  acknowledge newly-acknowledged/int -> none:
    if newly-acknowledged < 0: throw "INVALID_ARGUMENT"
    duplicate-acks_ = 0
    if fast-recovery_:
      congestion-window_ = slow-start-threshold_
      fast-recovery_ = false
      congestion-avoidance-acknowledged_ = 0
      return
    if newly-acknowledged == 0: return
    if congestion-window_ < slow-start-threshold_:
      congestion-window_ += min newly-acknowledged smss_
    else:
      // Appropriate byte counting prevents ACK division from growing the
      // window by more than one SMSS for one window of newly acknowledged data.
      congestion-avoidance-acknowledged_ += newly-acknowledged
      if congestion-avoidance-acknowledged_ >= congestion-window_:
        congestion-avoidance-acknowledged_ -= congestion-window_
        congestion-window_ += smss_

  /** Applies RFC 6582 partial-window deflation without leaving recovery. */
  acknowledge-partial newly-acknowledged/int -> none:
    if newly-acknowledged <= 0: throw "INVALID_ARGUMENT"
    if not fast-recovery_: throw "INVALID_STATE"
    duplicate-acks_ = 3
    congestion-window_ = max 0 (congestion-window_ - newly-acknowledged)
    if newly-acknowledged >= smss_: congestion-window_ += smss_

  /** Records one qualifying duplicate ACK and reports fast-retransmit entry. */
  duplicate-ack flight-size/int --may-enter/bool=true \
      --limited-transmit-bytes/int=0 -> bool:
    if flight-size <= 0 or not 0 <= limited-transmit-bytes <= flight-size:
      throw "INVALID_ARGUMENT"
    duplicate-acks_++
    if fast-recovery_:
      // Additional duplicate ACKs may inflate recovery, but cannot enter it
      // again or halve ssthresh until a forward ACK has exited recovery.
      duplicate-acks_ = max 4 duplicate-acks_
      ceiling := slow-start-threshold_ + 3 * smss_ + flight-size
      congestion-window_ = min ceiling (congestion-window_ + smss_)
      return false
    if duplicate-acks_ == 3 and may-enter:
      // RFC 5681 excludes Limited Transmit data from this loss response.
      slow-start-threshold_ = max \
          ((flight-size - limited-transmit-bytes) / 2) (2 * smss_)
      congestion-window_ = slow-start-threshold_ + 3 * smss_
      fast-recovery_ = true
      congestion-avoidance-acknowledged_ = 0
      return true
    return false

  /** Breaks a run of duplicate ACKs without changing the window. */
  reset-duplicate-acks -> none:
    if not fast-recovery_: duplicate-acks_ = 0

  /** Applies the RFC 5681 response to an RTO. */
  timeout flight-size/int --reduce-threshold/bool=true -> none:
    if flight-size < 0: throw "INVALID_ARGUMENT"
    if reduce-threshold:
      slow-start-threshold_ = max (flight-size / 2) (2 * smss_)
    congestion-window_ = smss_
    duplicate-acks_ = 0
    fast-recovery_ = false
    congestion-avoidance-acknowledged_ = 0

  /** Applies the restart-window cap after an idle interval of at least one RTO. */
  restart-after-idle -> none:
    congestion-window_ = min congestion-window_ (min (4 * smss_) (max (2 * smss_) 4380))
    congestion-avoidance-acknowledged_ = 0
