// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import esp32.ulp
import io

/**
A pure-Toit RV32I simulator for the ULP-RISC-V (ESP32-S2, ESP32-S3) and
  LP-Core (ESP32-C6) coprocessors.

Models RAM layout, reset vectors, and the exact MMIO registers used by the
  Toit ULP compiler for GPIO, ADC, timer wakeup, main-CPU wakeup, and halt.
*/
class RiscvSimulator:
  static HEADER-STATUS ::= 6
  static HEADER-ERROR-POSITION ::= 7
  static HEADER-WAKE-PENDING ::= 8
  static RV-HEADER-TIMER-RELOAD ::= 10
  static RV-HEADER-TIMER-COUNT ::= 11
  static C6-SLEEP-TICKS-LOW ::= 10
  static C6-SLEEP-TICKS-HIGH ::= 11

  target/int
  ram-base_/int
  header-offset_/int
  slot-offset_/int
  reset-pc_/int
  is-lp-core_/bool
  gpio-base_/int
  gpio-shift_/int
  rtc-state0_/int
  rtc-low-power-st_/int
  rtc-timer_/int
  rtc-cocpu-ctrl_/int
  sens-base_/int

  memory/List ::= List 1024: 0
  regs_/List ::= List 32: 0

  /** Whether the periodic timer is still enabled. */
  is-timer-enabled/bool := true
  /** Whether the main processor is in deep sleep. */
  is-main-sleeping/bool := false
  /** On ESP32-C6, optional raw PMU_CLK_STATE0_REG override for testing HP_MODEM. */
  c6-pmu-clk-state0-override/int? := null
  wake-count/int := 0
  /** The number of instructions executed in the last call to $tick. */
  instruction-count/int := 0
  max-instruction-count/int := 0
  cycle-count_/int := 0

  /** Output latches and output-enable bits, indexed by RTC/LP GPIO number. */
  outputs/List
  enabled/List

  /** Called with the RTC/LP GPIO index to get the current input level. */
  read-pin/Lambda := :: 0
  /** Called when an output or output-enable register changes. */
  on-pin-change/Lambda := :: null
  /** Called with the ADC1 channel (0..9) to get an analog value. */
  read-adc/Lambda := :: 0

  // Internal peripheral state.
  cocpu-ctrl_/int := 0
  ulp-cp-timer_/int := 0x8000_0000  // ULP_CP_SLP_TIMER_EN initially set.
  sar-meas1-ctrl2_/int := 0x8004_0000  // EN_PAD_FORCE | START_FORCE set by main CPU.
  lp-timer-counter_/int := 1000
  lp-timer-update_/int := 0xE000_0000  // High control bits 29..31 must be preserved by RMW.
  lp-timer-snap-lo_/int := 0
  lp-timer-snap-hi_/int := 0
  lp-timer-tar1-lo_/int := 0
  lp-timer-tar1-hi_/int := 0
  lp-timer-armed_/bool := false
  halted_/bool := false

  constructor image/ByteArray --target/int:
    this.target = target
    if target == ulp.TARGET-ESP32S2_:
      ram-base_ = 0x0000_0000
      header-offset_ = 1
      slot-offset_ = 13
      reset-pc_ = 0x0000_0000
      is-lp-core_ = false
      gpio-base_ = 0x0000_A400
      gpio-shift_ = 10
      rtc-state0_ = 0x0000_8018
      rtc-low-power-st_ = 0x0000_80CC
      rtc-timer_ = 0x0000_80F8
      rtc-cocpu-ctrl_ = 0x0000_8100
      sens-base_ = 0x0000_C800
      outputs = List 22: 0
      enabled = List 22: 0
    else if target == ulp.TARGET-ESP32S3_:
      ram-base_ = 0x0000_0000
      header-offset_ = 1
      slot-offset_ = 13
      reset-pc_ = 0x0000_0000
      is-lp-core_ = false
      gpio-base_ = 0x0000_A400
      gpio-shift_ = 10
      rtc-state0_ = 0x0000_8018
      rtc-low-power-st_ = 0x0000_80D0
      rtc-timer_ = 0x0000_80FC
      rtc-cocpu-ctrl_ = 0x0000_8104
      sens-base_ = 0x0000_C800
      outputs = List 22: 0
      enabled = List 22: 0
    else if target == ulp.TARGET-ESP32C6_:
      ram-base_ = 0x5000_0000
      header-offset_ = 0
      slot-offset_ = 33
      reset-pc_ = 0x5000_0080
      is-lp-core_ = true
      gpio-base_ = 0x600B_2000
      gpio-shift_ = 0
      rtc-state0_ = 0
      rtc-low-power-st_ = 0
      rtc-timer_ = 0
      rtc-cocpu-ctrl_ = 0
      sens-base_ = 0
      outputs = List 8: 0
      enabled = List 8: 0
    else:
      throw "UNSUPPORTED_TARGET $target"

    if image.size / 4 > memory.size: throw "IMAGE_TOO_BIG"
    (image.size / 4).repeat: memory[it] = io.LITTLE-ENDIAN.uint32 image (it * 4)
    if is-lp-core_:
      // Simulate main CPU configuring sleep duration ticks in header.
      memory[C6-SLEEP-TICKS-LOW] = 150
      memory[C6-SLEEP-TICKS-HIGH] = 0

  static signed16 value/int -> int:
    v := value & 0xffff
    return v >= 0x8000 ? v - 0x1_0000 : v

  static signed32 value/int -> int:
    v := value & 0xffff_ffff
    return v >= 0x8000_0000 ? v - 0x1_0000_0000 : v

  static sign-extend value/int bits/int -> int:
    sign-bit := 1 << (bits - 1)
    mask := (1 << bits) - 1
    v := value & mask
    return (v & sign-bit) != 0 ? v - (1 << bits) : v

  /** The value of the slot with the given $index. */
  slot index/int -> int:
    return signed16 memory[slot-offset_ + index]

  set-slot index/int value/int -> none:
    memory[slot-offset_ + index] = value & 0xffff

  status -> int: return memory[header-offset_ + HEADER-STATUS] & 0xffff
  error-position -> int: return memory[header-offset_ + HEADER-ERROR-POSITION] & 0xffff

  /** Configures the S2/S3 software timer prescaler for >24-bit periods. */
  set-timer-prescaler reload/int --initial-count/int=1 -> none:
    if is-lp-core_: throw "UNSUPPORTED_ON_C6"
    memory[header-offset_ + RV-HEADER-TIMER-RELOAD] = reload & 0xffff
    memory[header-offset_ + RV-HEADER-TIMER-COUNT] = initial-count & 0xffff

  /** Runs the program from the reset vector until it halts/sleeps. */
  tick --limit/int=200_000 -> none:
    if not is-timer-enabled: return
    // Registers are NOT preserved across ULP halt/reset.
    regs_.size.repeat: regs_[it] = it == 0 ? 0 : 0xdead_beef
    halted_ = false
    if not is-lp-core_:
      // Monitor sets DONE/SHUT_RESET_EN before wakeup; startup must rescue.
      cocpu-ctrl_ = (1 << 25) | (1 << 22)
    else:
      lp-timer-counter_ += 150
      lp-timer-armed_ = false

    pc := reset-pc_
    instruction-count = 0
    while not halted_:
      if instruction-count++ > limit: throw "TOO_MANY_INSTRUCTIONS"
      cycle-count_ = (cycle-count_ + 1) & 0xffff_ffff
      pc = step_ pc
    max-instruction-count = max max-instruction-count instruction-count

  step_ pc/int -> int:
    if (pc & 3) != 0: throw "UNALIGNED_PC $(%08x pc)"
    word-idx := (pc - ram-base_) >> 2
    if not 0 <= word-idx < memory.size: throw "BAD_PC $(%08x pc)"
    insn := memory[word-idx]
    opcode := insn & 0x7f
    rd := (insn >> 7) & 0x1f
    funct3 := (insn >> 12) & 0x7
    rs1 := (insn >> 15) & 0x1f
    rs2 := (insn >> 20) & 0x1f
    funct7 := (insn >> 25) & 0x7f
    next-pc := (pc + 4) & 0xffff_ffff

    if opcode == 0x37:  // LUI
      write-reg_ rd (insn & 0xffff_f000)
      return next-pc

    if opcode == 0x17:  // AUIPC
      write-reg_ rd ((pc + (insn & 0xffff_f000)) & 0xffff_ffff)
      return next-pc

    if opcode == 0x6f:  // JAL
      imm := (((insn >> 31) & 1) << 20)
          | (((insn >> 12) & 0xff) << 12)
          | (((insn >> 20) & 1) << 11)
          | (((insn >> 21) & 0x3ff) << 1)
      offset := sign-extend imm 21
      write-reg_ rd next-pc
      return (pc + offset) & 0xffff_ffff

    if opcode == 0x67:  // JALR
      if funct3 != 0: throw "BAD_JALR"
      offset := sign-extend (insn >> 20) 12
      target-pc := (regs_[rs1] + offset) & 0xffff_fffe
      write-reg_ rd next-pc
      return target-pc

    if opcode == 0x63:  // BRANCH
      imm := (((insn >> 31) & 1) << 12)
          | (((insn >> 7) & 1) << 11)
          | (((insn >> 25) & 0x3f) << 5)
          | (((insn >> 8) & 0xf) << 1)
      offset := sign-extend imm 13
      a := regs_[rs1]
      b := regs_[rs2]
      taken/bool := false
      if funct3 == 0: taken = a == b
      else if funct3 == 1: taken = a != b
      else if funct3 == 4: taken = (signed32 a) < (signed32 b)
      else if funct3 == 5: taken = (signed32 a) >= (signed32 b)
      else if funct3 == 6: taken = a < b
      else if funct3 == 7: taken = a >= b
      else: throw "BAD_BRANCH funct3=$funct3"
      return taken ? ((pc + offset) & 0xffff_ffff) : next-pc

    if opcode == 0x03:  // LOAD
      if funct3 != 2: throw "UNSUPPORTED_LOAD funct3=$funct3"
      offset := sign-extend (insn >> 20) 12
      addr := (regs_[rs1] + offset) & 0xffff_ffff
      write-reg_ rd (read-mem32_ addr)
      return next-pc

    if opcode == 0x23:  // STORE
      if funct3 != 2: throw "UNSUPPORTED_STORE funct3=$funct3"
      imm := (((insn >> 25) & 0x7f) << 5) | ((insn >> 7) & 0x1f)
      offset := sign-extend imm 12
      addr := (regs_[rs1] + offset) & 0xffff_ffff
      write-mem32_ addr regs_[rs2]
      return next-pc

    if opcode == 0x13:  // OP-IMM
      imm := sign-extend (insn >> 20) 12
      a := regs_[rs1]
      shamt := (insn >> 20) & 0x1f
      res/int := 0
      if funct3 == 0: res = a + imm
      else if funct3 == 2: res = ((signed32 a) < imm) ? 1 : 0
      else if funct3 == 3: res = (a < (imm & 0xffff_ffff)) ? 1 : 0
      else if funct3 == 4: res = a ^ (imm & 0xffff_ffff)
      else if funct3 == 6: res = a | (imm & 0xffff_ffff)
      else if funct3 == 7: res = a & (imm & 0xffff_ffff)
      else if funct3 == 1: res = a << shamt
      else if funct3 == 5:
        if funct7 == 0x00: res = a >>> shamt
        else if funct7 == 0x20: res = (signed32 a) >> shamt
        else: throw "BAD_SHIFT_IMM funct7=$funct7"
      else: throw "BAD_OP_IMM funct3=$funct3"
      write-reg_ rd res
      return next-pc

    if opcode == 0x33:  // OP
      a := regs_[rs1]
      b := regs_[rs2]
      shamt := b & 0x1f
      res/int := 0
      if funct3 == 0 and funct7 == 0x00: res = a + b
      else if funct3 == 0 and funct7 == 0x20: res = a - b
      else if funct3 == 1 and funct7 == 0x00: res = a << shamt
      else if funct3 == 2 and funct7 == 0x00: res = ((signed32 a) < (signed32 b)) ? 1 : 0
      else if funct3 == 3 and funct7 == 0x00: res = (a < b) ? 1 : 0
      else if funct3 == 4 and funct7 == 0x00: res = a ^ b
      else if funct3 == 5 and funct7 == 0x00: res = a >>> shamt
      else if funct3 == 5 and funct7 == 0x20: res = (signed32 a) >> shamt
      else if funct3 == 6 and funct7 == 0x00: res = a | b
      else if funct3 == 7 and funct7 == 0x00: res = a & b
      else: throw "BAD_OP funct3=$funct3 funct7=$funct7"
      write-reg_ rd res
      return next-pc

    if opcode == 0x73:  // SYSTEM (CSRRS rd, csr, x0 for cycle/mcycle)
      if funct3 == 2 and rs1 == 0:
        csr := (insn >> 20) & 0xfff
        expected-csr := is-lp-core_ ? 0xB00 : 0xC00
        if csr != expected-csr: throw "UNSUPPORTED_CSR $(%03x csr)"
        write-reg_ rd cycle-count_
        return next-pc
      throw "BAD_SYSTEM funct3=$funct3 rs1=$rs1"

    throw "UNKNOWN_INSN $(%08x insn) at $(%08x pc)"

  write-reg_ rd/int value/int -> none:
    if rd != 0: regs_[rd] = value & 0xffff_ffff

  read-mem32_ addr/int -> int:
    if (addr & 3) != 0: throw "UNALIGNED_READ $(%08x addr)"
    ram-end := ram-base_ + memory.size * 4
    if ram-base_ <= addr < ram-end:
      return memory[(addr - ram-base_) >> 2] & 0xffff_ffff
    return read-mmio_ addr

  write-mem32_ addr/int value/int -> none:
    if (addr & 3) != 0: throw "UNALIGNED_WRITE $(%08x addr)"
    ram-end := ram-base_ + memory.size * 4
    if ram-base_ <= addr < ram-end:
      word-idx := (addr - ram-base_) >> 2
      if word-idx < header-offset_ + HEADER-STATUS:
        throw "BAD_STORE word=$word-idx"
      memory[word-idx] = value & 0xffff_ffff
      return
    write-mmio_ addr (value & 0xffff_ffff)

  read-mmio_ addr/int -> int:
    // GPIO input register (RTC_IO on S2/S3, LP_IO on C6).
    if addr == gpio-base_ + 0x24:
      bits := 0
      outputs.size.repeat: | idx |
        level := read-pin.call idx
        if level != 0: bits |= (1 << (gpio-shift_ + idx))
      return bits

    if not is-lp-core_:
      if addr == rtc-cocpu-ctrl_: return cocpu-ctrl_
      if addr == rtc-low-power-st_: return is-main-sleeping ? (1 << 19) : 0
      if addr == rtc-state0_: return 0
      if addr == rtc-timer_: return ulp-cp-timer_
      if addr == sens-base_ + 0x40: return 0  // SENS_MEAS_STATUS == 0 (idle).
      if addr == sens-base_ + 0x0C: return sar-meas1-ctrl2_
      throw "UNSUPPORTED_MMIO_READ $(%08x addr)"

    // ESP32-C6 LP-Core PMU and LP_TIMER registers.
    if addr == 0x600B_0194:  // PMU_CLK_STATE0_REG
      if c6-pmu-clk-state0-override != null: return c6-pmu-clk-state0-override
      // HP_SLEEP: i2c_iso_en=1, modem_code=0, icg_sysclk_en=0, sysclk_slp_sel=1.
      // HP_ACTIVE: i2c_iso_en=0, modem_code=2, icg_sysclk_en=1, sysclk_slp_sel=0.
      return is-main-sleeping ? 0x0400_8000 : 0x0048_0000
    if addr == 0x600B_0C10:  // LP_TIMER_UPDATE_REG
      return lp-timer-update_
    if addr == 0x600B_0C14:  // LP_TIMER_MAIN_BUF0_LOW_REG
      return lp-timer-snap-lo_
    if addr == 0x600B_0C18:  // LP_TIMER_MAIN_BUF0_HIGH_REG
      return lp-timer-snap-hi_
    throw "UNSUPPORTED_C6_MMIO_READ $(%08x addr)"

  write-mmio_ addr/int value/int -> none:
    // GPIO W1TS / W1TC registers.
    if addr == gpio-base_ + 0x04 or addr == gpio-base_ + 0x08 or
        addr == gpio-base_ + 0x10 or addr == gpio-base_ + 0x14:
      mask := value >>> gpio-shift_
      outputs.size.repeat: | idx |
        if ((mask >> idx) & 1) != 0:
          if addr == gpio-base_ + 0x04: outputs[idx] = 1
          else if addr == gpio-base_ + 0x08: outputs[idx] = 0
          else if addr == gpio-base_ + 0x10: enabled[idx] = 1
          else if addr == gpio-base_ + 0x14: enabled[idx] = 0
      on-pin-change.call
      return

    if not is-lp-core_:
      if addr == rtc-state0_:
        if (value & 1) != 0 and is-main-sleeping:
          wake-count++
          is-main-sleeping = false
        return
      if addr == rtc-timer_:
        ulp-cp-timer_ = value
        is-timer-enabled = (value & 0x8000_0000) != 0
        return
      if addr == rtc-cocpu-ctrl_:
        cocpu-ctrl_ = value
        // Halt triggers when DONE (bit 25) and SHUT_RESET_EN (bit 22) are set.
        if (value & ((1 << 25) | (1 << 22))) == ((1 << 25) | (1 << 22)):
          shut-delay := (value >> 14) & 0xff
          if shut-delay != 0x3f: throw "BAD_SHUT_2_CLK_DIS $shut-delay"
          halted_ = true
        return
      if addr == sens-base_ + 0x0C:
        prev-start := (sar-meas1-ctrl2_ >> 17) & 1
        new-start := (value >> 17) & 1
        sar-meas1-ctrl2_ = value & 0xffff_0000
        if prev-start == 0 and new-start == 1:
          pad-mask := (value >> 19) & 0xfff
          ch := -1
          10.repeat: | i |
            if ((pad-mask >> i) & 1) != 0: ch = i
          if ch < 0: throw "BAD_ADC_CHANNEL mask=$(%x pad-mask)"
          reading := (read-adc.call ch) & 0xffff
          sar-meas1-ctrl2_ = (value & 0xfffe_0000) | (1 << 16) | reading
        return
      throw "UNSUPPORTED_MMIO_WRITE $(%08x addr) = $(%08x value)"

    // ESP32-C6 LP-Core PMU and LP_TIMER registers.
    if addr == 0x600B_0178:  // PMU_LP_INT_CLR_REG
      return
    if addr == 0x600B_0184:  // PMU_HP_LP_CPU_COMM_REG
      if (value & (1 << 30)) != 0 and is-main-sleeping:
        wake-count++
        is-main-sleeping = false
      return
    if addr == 0x600B_0180:  // PMU_LP_CPU_PWR1_REG
      wakeup-en := value & 0xffff
      is-timer-enabled = (wakeup-en & (1 << 4)) != 0
      if (value & 0x8000_0000) != 0:
        if is-timer-enabled and not lp-timer-armed_:
          throw "LP_TIMER_NOT_REARMED_BEFORE_SLEEP"
        halted_ = true
      return
    if addr == 0x600B_0C10:  // LP_TIMER_UPDATE_REG
      if (value & 0xE000_0000) != 0xE000_0000:
        throw "LP_TIMER_UPDATE_CLOBBERED_HIGH_BITS $(%08x value)"
      lp-timer-update_ = value & ~(1 << 28)
      if (value & (1 << 28)) != 0:
        lp-timer-snap-lo_ = lp-timer-counter_ & 0xffff_ffff
        lp-timer-snap-hi_ = (lp-timer-counter_ >>> 32) & 0xffff
      return
    if addr == 0x600B_0C08:  // LP_TIMER_TAR1_LOW_REG
      lp-timer-tar1-lo_ = value
      return
    if addr == 0x600B_0C0C:  // LP_TIMER_TAR1_HIGH_REG
      lp-timer-tar1-hi_ = value & 0xffff
      lp-timer-armed_ = (value & 0x8000_0000) != 0
      if lp-timer-armed_:
        target-ticks := (lp-timer-tar1-hi_ << 32) | lp-timer-tar1-lo_
        if target-ticks - lp-timer-counter_ < 2:
          throw "LP_TIMER_DELTA_TOO_SMALL"
      return
    if addr == 0x600B_0C44:  // LP_TIMER_LP_INT_CLR_REG
      return
    throw "UNSUPPORTED_C6_MMIO_WRITE $(%08x addr) = $(%08x value)"
