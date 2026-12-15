// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import encoding.hex as hex
import io
import .tcpip-conformance-support show is-conformance-command

// Test-only Ethernet control; never passed to the production stack. Commands
// carry corpus indices, not application data supplied by the remote peer.
class ConformanceControl:
  sut-mac_/ByteArray
  peer-mac_/ByteArray
  commands_/List := []
  cursor_/int := 0

  constructor document/Map:
    fixture/Map := document["fixture"]
    sut-mac_ = hex.decode (fixture["sut_mac"] as string)
    peer-mac_ = hex.decode (fixture["peer_mac"] as string)
    scenarios/List := document["scenarios"]
    scenarios.size.repeat: | scenario-index |
      scenario/Map := scenarios[scenario-index]
      steps/List := scenario["steps"]
      steps.size.repeat: | step-index |
        step/Map := steps[step-index]
        if is-conformance-command step["op"]:
          commands_.add [scenario-index, step-index, step]

  done -> bool: return cursor_ == commands_.size

  prepare frame/ByteArray -> Map?:
    if frame.size < 14 or (io.BIG-ENDIAN.uint16 frame 12) != 0x88b5:
      return null
    if done: throw "UNEXPECTED_CONFORMANCE_CONTROL"
    command/List := commands_[cursor_]
    expected := conformance-control-frame sut-mac_ peer-mac_ command[0] command[1]
    if frame.size != expected.size: throw "INVALID_CONFORMANCE_CONTROL_SIZE"
    expected.size.repeat: | index |
      if frame[index] != expected[index]: throw "INVALID_CONFORMANCE_CONTROL"
    return command[2]

  // Called only after the application command succeeds. Reply before dispatching
  // its effects, so TCP output cannot overtake the command acknowledgment.
  complete -> ByteArray:
    if done: throw "UNEXPECTED_CONFORMANCE_CONTROL"
    command/List := commands_[cursor_]
    reply := conformance-control-frame peer-mac_ sut-mac_ command[0] command[1] --reply
    cursor_++
    return reply

conformance-control-frame -> ByteArray
    destination/ByteArray
    source/ByteArray
    scenario-index/int
    step-index/int
    --reply/bool=false:
  result := ByteArray 60
  6.repeat: | index |
    result[index] = destination[index]
    result[index + 6] = source[index]
  io.BIG-ENDIAN.put-uint16 result 12 0x88b5
  magic := "TOITTEST".to-byte-array
  magic.size.repeat: result[it + 14] = magic[it]
  io.BIG-ENDIAN.put-uint32 result 22 scenario-index
  io.BIG-ENDIAN.put-uint32 result 26 step-index
  result[30] = reply ? 2 : 1
  return result

/** Builds the server's final all-effects-and-state-checked barrier. */
conformance-completion-frame destination/ByteArray source/ByteArray -> ByteArray:
  result := conformance-control-frame destination source 0xffff_ffff 0xffff_ffff
  result[30] = 3
  return result
