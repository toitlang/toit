// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can
// be found in the lib/LICENSE file.

import io

/**
Host-side receive accounting for controller-to-host flow control.

$ReceiveCredits is the window the controller engine charges for every ACL
  packet it receives while the optional controller-to-host flow control is
  on, and $Receipt is the credit for one packet, returned to the controller
  once the packet was consumed or admitted to another bounded stage. The
  engine owns the instance; nothing above the engine sees it.
*/

/**
Tracks a bounded controller-to-host ACL window across connection lifetimes.

Does not enable flow control or send commands. The caller records connection
  events in transport order and releases packets only after consumption or
  admission into another bounded stage. Unknown handles fail closed; early ACL
  delivery before connection registration requires separate integration policy.
  Methods do not wait. Close deterministically; GC never returns protocol credits.
*/
class ReceiveCredits:
  capacity/int
  outstanding_/int := 0
  /** The number of credits that were returned, or invalidated by a disconnection. */
  returned/int := 0
  accounts_/Map := {:}
  receipts_/List := []
  closed_/bool := false

  constructor .capacity:
    if not 1 <= capacity <= 32: throw "INVALID_ARGUMENT"

  /** Returns the number of active packets still charged to the window. */
  outstanding -> int: return outstanding_

  /** Registers a fresh lifetime; duplicate live handles are an error. */
  connected handle/int -> none:
    check-open_
    if not 0 <= handle <= 0x0eff: throw "INVALID_ARGUMENT"
    if accounts_.contains handle: throw "HCI_RX_DUPLICATE_HANDLE"
    if accounts_.size >= 16: throw "HCI_RX_CONNECTION_LIMIT"
    accounts_[handle] = Account_ handle

  /** Tests whether $handle belongs to a registered lifetime. */
  tracks handle/int -> bool: return accounts_.contains handle

  /** Charges one owned H4 ACL packet without copying its payload. */
  received packet/ByteArray -> Receipt:
    check-open_
    if packet.size < 5 or packet[0] != 2 or
        (io.LITTLE-ENDIAN.uint16 packet 3) != packet.size - 5:
      throw "HCI_RX_INVALID_PACKET"
    handle := (io.LITTLE-ENDIAN.uint16 packet 1) & 0x0fff
    account/Account_? := accounts_.get handle
    if not account: throw "HCI_RX_UNKNOWN_HANDLE"
    if find packet: throw "HCI_RX_DUPLICATE_PACKET"
    if outstanding_ == capacity: throw "HCI_RX_WINDOW_EXCEEDED"
    receipt := Receipt.create_ this account packet
    receipts_.add receipt
    outstanding_++
    account.outstanding++
    return receipt

  /**
  Keeps the credit of $packet beyond its processing, until the caller returns it.

  Returns null if there is no such credit.
  */
  hold packet/ByteArray -> Receipt?:
    receipt := find packet
    if receipt: receipt.is-held = true
    return receipt

  /** Whether the controller has no credit left, because all are held. */
  is-stalled -> bool:
    if receipts_.size < capacity: return false
    return receipts_.every: | receipt/Receipt | receipt.is-held

  /** Finds a currently charged packet by identity, not byte equality. */
  find packet/ByteArray -> Receipt?:
    receipts_.do: | receipt/Receipt |
      if identical receipt.packet_ packet: return receipt
    return null

  /**
  Invalidates outstanding receipts before this numeric handle can be reused.

  Returns how many there were. See `Controller.consume` for what happens to them.
  */
  disconnected handle/int -> int:
    check-open_
    account/Account_? := accounts_.get handle
    if not account: throw "HCI_RX_UNKNOWN_HANDLE"
    accounts_.remove handle
    account.active = false
    unreturned := account.outstanding
    outstanding_ -= unreturned
    returned += unreturned
    account.outstanding = 0
    size := receipts_.size
    size.repeat: | i/int |
      index := size - 1 - i
      // Iterate a fixed original range; removals only affect higher indices.
      receipt/Receipt := receipts_[index]
      if identical receipt.account_ account:
        receipt.packet_ = null
        receipts_.remove --at=index
    return unreturned

  /** Invalidates all receipts and drops packet references without sending credits. */
  close -> none:
    // Repeated calls finish any cleanup an earlier call did not complete.
    closed_ = true
    accounts_.do --values: | account/Account_ | account.active = false
    receipts_.do: | receipt/Receipt | receipt.packet_ = null
    accounts_.clear
    receipts_.clear
    outstanding_ = 0

  finish_ receipt/Receipt --submitted/bool -> none:
    if receipt.finished_: throw "HCI_RX_RECEIPT_FINISHED"
    active := receipt.can-submit
    if active and not submitted: throw "HCI_RX_UNRETURNED_CREDIT"
    receipt.finished_ = true
    receipt.packet_ = null
    if active:
      receipts_.remove receipt
      receipt.account_.outstanding--
      outstanding_--
      returned++

  check-open_ -> none:
    if closed_: throw "HCI_RX_CREDITS_CLOSED"

/** A single packet's credit, bound to its original connection lifetime. */
class Receipt:
  owner_/ReceiveCredits
  account_/Account_
  packet_/ByteArray? := ?
  finished_/bool := false
  /** Whether a consumer returns this credit later; see $ReceiveCredits.hold. */
  is-held/bool := false

  constructor.create_ .owner_ .account_ packet/ByteArray:
    packet_ = packet

  /** Tests permission immediately before transport acceptance, without waiting. */
  can-submit -> bool: return not finished_ and not owner_.closed_ and account_.active

  /** Builds the command that returns this credit; see $completed-command. */
  command -> ByteArray:
    if not can-submit: throw "HCI_RX_STALE_RECEIPT"
    return completed-command account_.handle 1

  /**
  Settles a guarded transport submission exactly once.

  Call with its actual $submitted result. A disconnect may retire the account
    between acceptance and settlement; settling then cannot debit a new lifetime.
    A live credit that was not submitted remains outstanding and raises an error.
  */
  finish --submitted/bool -> none: owner_.finish_ this --submitted=submitted

/** Builds one Host Number Of Completed Packets command, including H4 framing. */
completed-command handle/int count/int -> ByteArray:
  result := #[1, 0x35, 0x0c, 5, 1, 0, 0, 0, 0]
  io.LITTLE-ENDIAN.put-uint16 result 5 handle
  io.LITTLE-ENDIAN.put-uint16 result 7 count
  return result

class Account_:
  handle/int
  active/bool := true
  outstanding/int := 0

  constructor .handle:
