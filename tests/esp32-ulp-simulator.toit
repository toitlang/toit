// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import io

/**
A simulator for the finite-state machine of the ESP32's ULP coprocessor.

Only supports the instructions that are used by the compiler.

The semantics of the instructions, and specifically of the flags, were
  determined by running all operations on an ESP32.
*/
class Simulator:
  static HEADER-ENTRY ::= 5
  static HEADER-STATUS ::= 6
  static HEADER-ERROR-POSITION ::= 7
  static HEADER-WAKE-PENDING ::= 8
  static HEADER-SIZE ::= 10

  static RTC-CNTL ::= 0
  static RTC-IO ::= 1

  static GPIO-SHIFT ::= 14

  memory/List ::= List 512: 0
  registers/List ::= List 4: 0xdead
  stage_/int := 0
  is-zero_/bool := false
  // Null if we don't know the value.
  is-carry_/bool? := false

  /** Whether the timer is still running. */
  is-timer-enabled/bool := true
  /** Whether the main processor is in deep sleep. */
  is-main-sleeping/bool := false
  wake-count/int := 0
  /** The number of instructions that were executed in the last call to $tick. */
  instruction-count/int := 0
  max-instruction-count/int := 0

  /** The output latches and the output-enable bits. Indexed by RTC GPIO. */
  outputs/List ::= List 18: 0
  enabled/List ::= List 18: 0

  /** Called with the RTC GPIO to get the current level of a pin. */
  read-pin/Lambda := :: 0
  /** Called when a pin is changed. */
  on-pin-change/Lambda := :: null
  /** Called with the channel to get an analog value. */
  read-adc/Lambda := :: 0

  constructor image/ByteArray:
    (image.size / 4).repeat: memory[it] = io.LITTLE-ENDIAN.uint32 image (it * 4)

  static signed value/int -> int:
    return value >= 0x8000 ? value - 0x10000 : value

  /** The value of the slot with the given $index. */
  slot index/int -> int:
    return signed (memory[HEADER-SIZE + index] & 0xffff)

  set-slot index/int value/int -> none:
    memory[HEADER-SIZE + index] = value & 0xffff

  status -> int: return memory[HEADER-STATUS] & 0xffff
  error-position -> int: return memory[HEADER-ERROR-POSITION] & 0xffff

  /** Runs the program until it halts. */
  tick --limit/int=100_000 -> none:
    if not is-timer-enabled: return
    // The registers aren't preserved.
    registers.size.repeat: registers[it] = 0xdead
    pc := memory[HEADER-ENTRY]
    instruction-count = 0
    while pc >= 0:
      if instruction-count++ > limit: throw "TOO_MANY_INSTRUCTIONS"
      pc = step_ pc
    max-instruction-count = max max-instruction-count instruction-count

  step_ pc/int -> int:
    if not HEADER-SIZE <= pc < memory.size: throw "BAD_PC $pc"
    instruction := memory[pc]
    opcode := instruction >> 28
    next := pc + 1
    if opcode == 1 or opcode == 2:
      address := instruction & 0xff
      peripheral := (instruction >> 8) & 3
      data := (instruction >> 10) & 0xff
      low := (instruction >> 18) & 0x1f
      high := (instruction >> 23) & 0x1f
      if low != high: throw "UNSUPPORTED"
      if opcode == 1: write-register_ peripheral address low data
      else: registers[0] = read-register_ peripheral address low
      return next
    if opcode == 4: return next
    if opcode == 5:
      registers[instruction & 3] = read-adc.call (((instruction >> 2) & 0xf) - 1)
      return next
    if opcode == 6:
      if (instruction >> 25) & 7 != 4: throw "UNSUPPORTED"
      address := registers[(instruction >> 2) & 3] + ((instruction >> 10) & 0x7ff)
      if address < HEADER-STATUS: throw "BAD_STORE $address"
      memory[address] = (pc << 21) | registers[instruction & 3]
      return next
    if opcode == 7: return alu_ instruction next
    if opcode == 8: return jump_ instruction pc
    if opcode == 9:
      if instruction & 0xfff_ffff != 1: throw "UNSUPPORTED"
      // Is ignored if the main processor is awake.
      if is-main-sleeping:
        wake-count++
        is-main-sleeping = false
      return next
    if opcode == 11: return -1
    if opcode == 13:
      address := registers[(instruction >> 2) & 3] + ((instruction >> 10) & 0x7ff)
      registers[instruction & 3] = memory[address] & 0xffff
      return next
    throw "UNKNOWN_INSTRUCTION $(%08x instruction) at $pc"

  alu_ instruction/int next/int -> int:
    sub := (instruction >> 25) & 7
    op := (instruction >> 21) & 0xf
    if sub == 2:
      if op == 0: stage_ += (instruction >> 4) & 0xff
      else if op == 2: stage_ = 0
      else: throw "UNSUPPORTED"
      return next
    left := registers[(instruction >> 2) & 3]
    right := sub == 1
        ? (instruction >> 4) & 0xffff
        : registers[(instruction >> 4) & 3]
    result/int := ?
    if op == 0: result = left + right
    else if op == 1: result = left - right
    else if op == 2: result = left & right
    else if op == 3: result = left | right
    else if op == 4: result = sub == 1 ? right : left
    else if op == 5: result = left << (right & 0xf)
    else if op == 6: result = left >> (right & 0xf)
    else: throw "UNSUPPORTED"
    if op <= 1: is-carry_ = not 0 <= result <= 0xffff
    else if op != 4: is-carry_ = null
    result &= 0xffff
    is-zero_ = result == 0
    registers[instruction & 3] = result
    return next

  jump_ instruction/int pc/int -> int:
    sub := (instruction >> 25) & 7
    if sub == 0:
      type := (instruction >> 22) & 7
      if type == 1 and not is-zero_: return pc + 1
      if type == 2:
        if is-carry_ == null: throw "UNDEFINED_CARRY"
        if not is-carry_: return pc + 1
      if (instruction >> 21) & 1 == 1: return registers[instruction & 3]
      return (instruction >> 2) & 0x7ff
    offset := (instruction >> 17) & 0x7f
    if (instruction >> 24) & 1 == 1: offset = -offset
    is-taken/bool := ?
    if sub == 1:
      immediate := instruction & 0xffff
      is-taken = (instruction >> 16) & 1 == 1
          ? registers[0] >= immediate
          : registers[0] < immediate
    else if sub == 2:
      if (instruction >> 15) & 3 != 0: throw "UNSUPPORTED"
      is-taken = stage_ < (instruction & 0xff)
    else:
      throw "UNSUPPORTED"
    return is-taken ? pc + offset : pc + 1

  read-register_ peripheral/int address/int bit/int -> int:
    if peripheral == RTC-IO and address == 0x24 / 4:
      return read-pin.call (bit - GPIO-SHIFT)
    if peripheral == RTC-CNTL and address == 0xc0 / 4 and bit == 19:
      return is-main-sleeping ? 1 : 0
    throw "UNSUPPORTED"

  write-register_ peripheral/int address/int bit/int data/int -> none:
    if peripheral == RTC-CNTL and address == 0x18 / 4 and bit == 24 and data == 0:
      is-timer-enabled = false
      return
    if peripheral != RTC-IO or data != 1: throw "UNSUPPORTED"
    index := bit - GPIO-SHIFT
    if address == 0x04 / 4: outputs[index] = 1
    else if address == 0x08 / 4: outputs[index] = 0
    else if address == 0x10 / 4: enabled[index] = 1
    else if address == 0x14 / 4: enabled[index] = 0
    else: throw "UNSUPPORTED"
    on-pin-change.call
