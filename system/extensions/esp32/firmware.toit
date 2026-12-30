// Copyright (C) 2022 Toitware ApS.
//
// This library is free software; you can redistribute it and/or
// modify it under the terms of the GNU Lesser General Public
// License as published by the Free Software Foundation; version
// 2.1 only.
//
// This library is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
// Lesser General Public License for more details.
//
// The license can be found in the file `LICENSE` in the top level
// directory of this repository.

import system.services show ServiceProvider ServiceResource
import system.base.firmware show FirmwareWriter

import esp32

import ..shared.firmware show EmbeddedFirmwareServiceProviderBase

class FirmwareServiceProvider extends EmbeddedFirmwareServiceProviderBase:
  // There is only one OTA process. It belongs to the writer that was opened last.
  current-writer_/FirmwareWriter_? := null

  constructor:
    super "system/firmware/esp32"

  is-validation-pending -> bool:
    return (ota-state_ OTA-STATE-VALIDATION-PENDING_) != 0

  is-rollback-possible -> bool:
    return (ota-state_ OTA-STATE-ROLLBACK-POSSIBLE_) != 0

  validate -> bool:
    return ota-validate_

  rollback -> none:
    ota-rollback_

  upgrade -> none:
    // TODO(kasper): Verify that we have a new firmware installed?
    // TODO(kasper): Before resetting, shut down other containers and system
    // services, including network connections, properly.
    esp32.reset

  uri -> string?:
    return "partition:$ota-current-partition-name_"

  firmware-writer-open client/int from/int to/int -> FirmwareWriter:
    // While the validation is pending, the other partition holds the last good
    // firmware. If we overwrite it, then the device can't go back to it anymore.
    if is-validation-pending: throw "FIRMWARE_NOT_VALIDATED"
    writer := FirmwareWriter_ this client from to
    current-writer_ = writer
    return writer

/**
The $FirmwareWriter_ uses the OTA support of the ESP32 to let you
  update the firmware image. After writing and commiting the firmware,
  you must reboot (use deep_sleep) for the update to take effect.
*/
class FirmwareWriter_ extends ServiceResource implements FirmwareWriter:
  static REQUIRED-WRITE-ALIGNMENT ::= 16
  static PAGE-SIZE ::= 4096

  buffer_/ByteArray? := ByteArray PAGE-SIZE
  fullness_/int := 0
  written_/int := ?
  provider_/FirmwareServiceProvider

  constructor provider/FirmwareServiceProvider client/int from/int to/int:
    provider_ = provider
    ota-begin_ from to
    written_ = from
    super provider client

  write bytes/ByteArray -> int:
    return write_ bytes.size: | index from to |
      buffer_.replace index bytes from to

  pad size/int value/int -> int:
    return write_ size: | index from to |
      buffer_.fill --from=index --to=(index + to - from) value

  is-current_ -> bool:
    return identical this provider_.current-writer_

  check-current_ -> none:
    // A newer writer has started over.
    if not is-current_: throw "ALREADY_CLOSED"

  write_ size [block] -> int:
    check-current_
    // We try to write just enough to get back to writing full pages
    // after an early flush. We do this by computing the fullness level
    // at which we want to flush. If we're already page aligned, we will
    // flush after writing another page.
    fullness-flush := (round-up (written_ + 1) PAGE-SIZE) - written_
    return List.chunk-up 0 size (fullness-flush - fullness_) PAGE-SIZE: | from to |
      block.call fullness_ from to
      fullness_ += to - from
      if fullness_ == fullness-flush:
        unflushed := flush
        assert: unflushed == 0
        fullness-flush = PAGE-SIZE

  flush -> int:
    check-current_
    flushable := round-down fullness_ REQUIRED-WRITE-ALIGNMENT
    if flushable == 0: return 0
    written_ = ota-write_ buffer_[..flushable]
    buffer_.replace 0 buffer_ flushable fullness_
    fullness_ -= flushable
    return fullness_

  commit checksum/ByteArray? -> none:
    // Always commit. Always.
    flush
    ota-end_ written_ checksum
    buffer_ = null
    provider_.current-writer_ = null

  on-closed -> none:
    if not buffer_: return
    buffer_ = null
    // The writer can be closed long after its last use, for example by a
    // finalizer. Don't stop the OTA process of a newer writer.
    if not is-current_: return
    provider_.current-writer_ = null
    ota-end_ 0 null  // Ensure that the OTA process is cleared so a new one can start.

// ----------------------------------------------------------------------------

ota-current-partition-name_ -> string:
  #primitive.esp32.ota-current-partition-name

ota-begin_ from/int to/int -> none:
  #primitive.esp32.ota-begin

ota-write_ bytes/ByteArray -> int:
  #primitive.esp32.ota-write

/// If size is non-zero, checks the new partition and sets the system to boot from it.
/// If checksum is non-null, uses that SHA256 hash to perform the check.
/// Also clears the current OTA process so a new one can start.
ota-end_ size/int checksum/ByteArray? -> none:
  #primitive.esp32.ota-end

OTA-STATE-VALIDATION-PENDING_ /int ::= 1 << 0
OTA-STATE-ROLLBACK-POSSIBLE_  /int ::= 1 << 1

/**
Returns the OTA-STATE-* bits selected by $mask.

Only the requested states are computed: $OTA-STATE-ROLLBACK-POSSIBLE_ verifies
  the image in the other OTA partition, which is slow.
*/
ota-state_ mask/int -> int:
  #primitive.esp32.ota-state

ota-validate_ -> bool:
  #primitive.esp32.ota-validate

ota-rollback_ -> none:
  #primitive.esp32.ota-rollback
