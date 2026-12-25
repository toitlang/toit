// Copyright (C) 2026 Toit contributors.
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

#include <cstdarg>
#include <limits>
#include <map>
#include <memory>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#include "ulp.h"

#include "diagnostic.h"
#include "sources.h"

namespace toit {
namespace compiler {

namespace {

// Target IDs. Keep in sync with `src/ulp_esp32.h` and `lib/esp32/ulp.toit`.
enum UlpTarget {
  TARGET_ESP32 = 0,
  TARGET_ESP32S2 = 1,
  TARGET_ESP32S3 = 2,
  TARGET_ESP32C6 = 3,
  TARGET_COUNT = 4,
};

const uint32 ALL_TARGETS_MASK =
    (1u << TARGET_ESP32) | (1u << TARGET_ESP32S2) |
    (1u << TARGET_ESP32S3) | (1u << TARGET_ESP32C6);

// Relative header word offsets (added to a target's header_offset).
// Keep in sync with `src/ulp_esp32.h` and `lib/esp32/ulp.toit`.
const int HEADER_ENTRY = 5;
const int HEADER_STATUS = 6;
const int HEADER_ERROR_POSITION = 7;
const int HEADER_WAKE_PENDING = 8;
const int HEADER_RESUME = 9;
const int HEADER_SIZE = 10;

// ESP32-S2 / ESP32-S3 extra header slots for >24-bit wakeup period countdown.
const int RV_HEADER_TIMER_RELOAD = 10;
const int RV_HEADER_TIMER_COUNT = 11;
const int RV_SLOTS_START = 1 + HEADER_SIZE + 2;

// ESP32-C6 extra header slots for LP-timer sleep duration ticks.
const int C6_HEADER_SLEEP_TICKS_LOW = 10;
const int C6_HEADER_SLEEP_TICKS_HIGH = 11;
const int C6_RESET_VECTOR_WORD = 32;  // 0x80 bytes.

const int FSM_MEMORY_WORDS = 512;
const int RISCV_MEMORY_WORDS = 1024;
// ESP32-C6 reserves CONFIG_ULP_SHARED_MEM (16 bytes) at the end of 4096 bytes.
const int LP_CORE_MEMORY_WORDS = 1020;

const int STATUS_ENDED = 1;
const int STATUS_OVERFLOW = 2;
const int STATUS_THROWN = 3;

const int FSM_CYCLES_PER_US = 8;
// The loader relies on the fact that no FSM instruction takes longer than this.
const int FSM_MAX_WAIT_CYCLES = 1000;
// Half a period of the I2C clock on the FSM.
const int FSM_I2C_DELAY_CYCLES = 40;

/// Returns the RTC/LP GPIO index for the given pin on `target`, or -1.
int rtc_gpio_index(UlpTarget target, int64 gpio) {
  switch (target) {
    case TARGET_ESP32:
      switch (gpio) {
        case 36: return 0;
        case 37: return 1;
        case 38: return 2;
        case 39: return 3;
        case 34: return 4;
        case 35: return 5;
        case 25: return 6;
        case 26: return 7;
        case 33: return 8;
        case 32: return 9;
        case 4: return 10;
        case 0: return 11;
        case 2: return 12;
        case 15: return 13;
        case 13: return 14;
        case 12: return 15;
        case 14: return 16;
        case 27: return 17;
        default: return -1;
      }
    case TARGET_ESP32S2:
    case TARGET_ESP32S3:
      if (gpio >= 0 && gpio <= 21) return static_cast<int>(gpio);
      return -1;
    case TARGET_ESP32C6:
      if (gpio >= 0 && gpio <= 7) return static_cast<int>(gpio);
      return -1;
    case TARGET_COUNT:
      break;
  }
  UNREACHABLE();
}

/// Whether the given RTC pin is input-only (and lacks pull resistors) on `target`.
bool is_input_only_pin(UlpTarget target, int64 gpio) {
  return target == TARGET_ESP32 && gpio >= 34 && gpio <= 39;
}

/// Returns the ULP-accessible ADC1 channel for `gpio` on `target`, or -1.
int adc_channel(UlpTarget target, int64 gpio) {
  switch (target) {
    case TARGET_ESP32:
      switch (gpio) {
        case 36: return 0;
        case 37: return 1;
        case 38: return 2;
        case 39: return 3;
        case 32: return 4;
        case 33: return 5;
        case 34: return 6;
        case 35: return 7;
        default: return -1;
      }
    case TARGET_ESP32S2:
    case TARGET_ESP32S3:
      // ADC1 channels 0..9 map to GPIO 1..10.
      if (gpio >= 1 && gpio <= 10) return static_cast<int>(gpio - 1);
      return -1;
    case TARGET_ESP32C6:
      // ESP32-C6 has no LP-domain ADC accessible from the LP-Core.
      return -1;
    case TARGET_COUNT:
      break;
  }
  UNREACHABLE();
}

int max_memory_words(UlpTarget target) {
  switch (target) {
    case TARGET_ESP32: return FSM_MEMORY_WORDS;
    case TARGET_ESP32S2:
    case TARGET_ESP32S3: return RISCV_MEMORY_WORDS;
    case TARGET_ESP32C6: return LP_CORE_MEMORY_WORDS;
    case TARGET_COUNT: break;
  }
  UNREACHABLE();
}

int target_header_offset(UlpTarget target) {
  switch (target) {
    case TARGET_ESP32: return 0;
    case TARGET_ESP32S2:
    case TARGET_ESP32S3: return 1;
    case TARGET_ESP32C6: return 0;
    case TARGET_COUNT: break;
  }
  UNREACHABLE();
}

int target_slot_offset(UlpTarget target) {
  switch (target) {
    case TARGET_ESP32: return HEADER_SIZE;
    case TARGET_ESP32S2:
    case TARGET_ESP32S3: return RV_SLOTS_START;
    case TARGET_ESP32C6: return C6_RESET_VECTOR_WORD + 1;
    case TARGET_COUNT: break;
  }
  UNREACHABLE();
}

/// A 16-bit variable in the memory of the ULP.
struct Slot {
  enum Section {
    HEADER,
    SHARED,
    CAPTURED,
    LOCAL,
  };
  Section section;
  int index;
};

Slot header_slot(int index) { return { Slot::HEADER, index }; }

/// Abstract virtual registers shared by the compiler frontend.
enum VReg {
  VREG_0 = 0,  // Accumulator. Holds the result of expressions.
  VREG_1 = 1,  // Second operand.
  VREG_2 = 2,  // Scratch.
};

enum CmpOp {
  CMP_EQ,
  CMP_LT,
  CMP_LE,
  CMP_GT,
  CMP_GE,
};

typedef int Label;

struct LocationEntry {
  Label label;
  Source::Position position;
};

// ---------------------------------------------------------------------------
// ESP32 ULP-FSM Assembler & Backend.

namespace fsm {

enum Register {
  R0 = 0,  // The accumulator. Holds the result of expressions.
  R1 = 1,  // The second operand.
  R2 = 2,  // The return address and scratch.
  R3 = 3,  // Always 0. The base for all loads and stores.
};

enum AluOp {
  ADD = 0,
  SUB = 1,
  AND = 2,
  OR = 3,
  MOVE = 4,
  LSH = 5,
  RSH = 6,
};

enum JumpCondition {
  ALWAYS = 0,
  ZERO = 1,
  CARRY = 2,
};

enum Peripheral {
  RTC_CNTL = 0,
  RTC_IO = 1,
};

const int RTC_CNTL_STATE0 = 0x18 / 4;
const int RTC_CNTL_ULP_TIMER_ENABLE_BIT = 24;
const int RTC_CNTL_LOW_POWER_ST = 0xc0 / 4;
const int RTC_CNTL_READY_FOR_WAKEUP_BIT = 19;
const int RTC_GPIO_OUT_W1TS = 0x04 / 4;
const int RTC_GPIO_OUT_W1TC = 0x08 / 4;
const int RTC_GPIO_ENABLE_W1TS = 0x10 / 4;
const int RTC_GPIO_ENABLE_W1TC = 0x14 / 4;
const int RTC_GPIO_IN = 0x24 / 4;
const int RTC_GPIO_SHIFT = 14;

Register to_reg(VReg reg) {
  switch (reg) {
    case VREG_0: return R0;
    case VREG_1: return R1;
    case VREG_2: return R2;
  }
  UNREACHABLE();
}

/// Collects the FSM instructions of a program, and resolves labels and slots.
class Assembler {
 public:
  Label new_label() {
    label_addresses_.push_back(-1);
    return static_cast<int>(label_addresses_.size()) - 1;
  }

  void bind(Label label) { add(Item::LABEL, 0, label); }

  Slot new_local() { return { Slot::LOCAL, local_count_++ }; }

  void alu(AluOp op, Register dst, Register left, Register right) {
    add(Item::PLAIN, (7u << 28) | (op << 21) | (right << 4) | (left << 2) | dst);
  }
  void alu_imm(AluOp op, Register dst, Register left, int immediate) {
    add(Item::PLAIN, alu_imm_word(op, dst, left, immediate));
  }
  void move(Register dst, Register src) { alu(MOVE, dst, src, R0); }
  void move_imm(Register dst, int immediate) { alu_imm(MOVE, dst, R0, immediate); }
  void move_label(Register dst, Label label) {
    add(Item::IMMEDIATE_LABEL, alu_imm_word(MOVE, dst, R0, 0), label);
  }

  void load(Register dst, Slot slot) {
    add(Item::SLOT, (13u << 28) | (R3 << 2) | dst, -1, slot);
  }
  void store(Register src, Slot slot) {
    add(Item::SLOT, (6u << 28) | (4 << 25) | (R3 << 2) | src, -1, slot);
  }

  void jump(Label label, JumpCondition condition = ALWAYS) {
    add(Item::JUMP, (8u << 28) | (condition << 22), label);
  }
  void jump_register(Register reg) { add(Item::PLAIN, (8u << 28) | (1 << 21) | reg); }
  void jump_if_less(Label label, int immediate) {
    add(Item::RELATIVE_JUMP, (8u << 28) | (1 << 25) | (immediate & 0xffff), label);
  }
  void jump_if_greater_equal(Label label, int immediate) {
    add(Item::RELATIVE_JUMP, (8u << 28) | (1 << 25) | (1 << 16) | (immediate & 0xffff), label);
  }

  void stage_reset() { add(Item::PLAIN, (7u << 28) | (2 << 25) | (2 << 21)); }
  void stage_increment() { add(Item::PLAIN, (7u << 28) | (2 << 25) | (0 << 21) | (1 << 4)); }
  void jump_if_stage_less(Label label, int immediate) {
    add(Item::STAGE_JUMP, (8u << 28) | (2 << 25) | immediate, label);
  }

  void halt() { add(Item::PLAIN, 11u << 28); }
  void wake() { add(Item::PLAIN, (9u << 28) | 1); }
  void wait(int cycles) {
    ASSERT(0 < cycles && cycles <= FSM_MAX_WAIT_CYCLES);
    add(Item::PLAIN, (4u << 28) | cycles);
  }
  void write_bit(Peripheral peripheral, int address, int bit, int value) {
    add(Item::PLAIN,
        (1u << 28) | (bit << 23) | (bit << 18) | (value << 10) | (peripheral << 8) | address);
  }
  void read_bit(Peripheral peripheral, int address, int bit) {
    add(Item::PLAIN, (2u << 28) | (bit << 23) | (bit << 18) | (peripheral << 8) | address);
  }
  void adc(Register dst, int channel) {
    add(Item::PLAIN, (5u << 28) | ((channel + 1) << 2) | dst);
  }

  std::vector<uint32> assemble(int shared_count, int captured_count, Label entry) {
    captured_start_ = HEADER_SIZE + shared_count;
    local_start_ = captured_start_ + captured_count;
    int code_start = local_start_ + local_count_;

    bool changed = true;
    while (changed) {
      changed = false;
      compute_addresses(code_start);
      int address = code_start;
      for (auto& item : items_) {
        if (item.kind == Item::RELATIVE_JUMP && !item.is_long) {
          int offset = label_addresses_[item.label] - address;
          if (offset < -127 || offset > 127) {
            item.is_long = true;
            changed = true;
          }
        }
        address += item.size();
      }
    }

    std::vector<uint32> result(code_start, 0);
    for (auto& item : items_) {
      int address = static_cast<int>(result.size());
      int target = item.label == -1 ? -1 : label_addresses_[item.label];
      switch (item.kind) {
        case Item::PLAIN:
          result.push_back(item.word);
          break;
        case Item::LABEL:
          break;
        case Item::IMMEDIATE_LABEL:
          result.push_back(item.word | (target << 4));
          break;
        case Item::JUMP:
          result.push_back(item.word | (target << 2));
          break;
        case Item::RELATIVE_JUMP:
          if (item.is_long) {
            result.push_back((item.word ^ (1 << 16)) | encode_offset(2));
            result.push_back((8u << 28) | (target << 2));
          } else {
            result.push_back(item.word | encode_offset(target - address));
          }
          break;
        case Item::STAGE_JUMP:
          ASSERT(target - address >= -127 && target - address <= 127);
          result.push_back(item.word | encode_offset(target - address));
          break;
        case Item::SLOT:
          result.push_back(item.word | (slot_address(item.slot) << 10));
          break;
      }
    }
    result[HEADER_ENTRY] = label_addresses_[entry];
    return result;
  }

  int label_address(Label label) const { return label_addresses_[label]; }

 private:
  struct Item {
    enum Kind {
      PLAIN,
      LABEL,
      IMMEDIATE_LABEL,
      JUMP,
      RELATIVE_JUMP,
      STAGE_JUMP,
      SLOT,
    };
    Kind kind;
    uint32 word;
    Label label;
    Slot slot;
    bool is_long;

    int size() const {
      if (kind == LABEL) return 0;
      return is_long ? 2 : 1;
    }
  };

  static uint32 alu_imm_word(AluOp op, Register dst, Register left, int immediate) {
    return (7u << 28) | (1 << 25) | (op << 21) | ((immediate & 0xffff) << 4) | (left << 2) | dst;
  }

  static uint32 encode_offset(int offset) {
    return offset < 0 ? ((-offset) << 17) | (1 << 24) : (offset << 17);
  }

  void add(Item::Kind kind, uint32 word, Label label = -1, Slot slot = { Slot::HEADER, 0 }) {
    items_.push_back({ kind, word, label, slot, false });
  }

  int slot_address(Slot slot) const {
    switch (slot.section) {
      case Slot::HEADER: return slot.index;
      case Slot::SHARED: return HEADER_SIZE + slot.index;
      case Slot::CAPTURED: return captured_start_ + slot.index;
      case Slot::LOCAL: return local_start_ + slot.index;
    }
    UNREACHABLE();
  }

  void compute_addresses(int code_start) {
    int address = code_start;
    for (auto& item : items_) {
      if (item.kind == Item::LABEL) label_addresses_[item.label] = address;
      address += item.size();
    }
  }

  std::vector<Item> items_;
  std::vector<int> label_addresses_;
  int local_count_ = 0;
  int captured_start_ = -1;
  int local_start_ = -1;
};

} // namespace fsm

// ---------------------------------------------------------------------------
// RV32I Assembler (ESP32-S2, ESP32-S3, ESP32-C6).

namespace rv32 {

enum Reg {
  ZERO = 0,
  RA = 1,
  SP = 2,
  GP = 3,
  T0 = 5,
  T1 = 6,
  T2 = 7,
  A0 = 10,  // VREG_0 (signed 16-bit sign-extended to 32-bit).
  A1 = 11,  // VREG_1 (signed 16-bit sign-extended to 32-bit).
  A2 = 12,  // VREG_2.
  T3 = 28,
  T4 = 29,
  T5 = 30,
  T6 = 31,
};

Reg to_reg(VReg reg) {
  switch (reg) {
    case VREG_0: return A0;
    case VREG_1: return A1;
    case VREG_2: return A2;
  }
  UNREACHABLE();
}

enum BranchCond {
  BEQ = 0,
  BNE = 1,
  BLT = 4,
  BGE = 5,
  BLTU = 6,
  BGEU = 7,
};

struct TargetConfig {
  UlpTarget target;
  uint32 ram_base;           // Coprocessor view of RAM start (0x0 on S2/S3, 0x50000000 on C6).
  int header_offset;         // Word offset of header (1 on S2/S3, 0 on C6).
  int reset_vector_word;     // Word offset of hardware reset vector (0 on S2/S3, 32 on C6).
  int slot_offset;           // First word offset of shared slots (13 on S2/S3, 33 on C6).
  bool is_lp_core;           // True for ESP32-C6 LP-Core; false for S2/S3 ULP-RISC-V.
  uint32 gpio_base;          // 0xA400 on S2/S3, 0x600B2000 on C6.
  int gpio_shift;            // 10 on S2/S3, 0 on C6.
  // ULP-RISC-V (S2/S3) RTC_CNTL & SENS registers (coprocessor address space).
  uint32 rtc_cntl_state0;         // 0x8018
  uint32 rtc_cntl_low_power_st;   // 0x80CC (S2) / 0x80D0 (S3)
  uint32 rtc_cntl_ulp_cp_timer;   // 0x80F8 (S2) / 0x80FC (S3)
  uint32 rtc_cntl_cocpu_ctrl;     // 0x8100 (S2) / 0x8104 (S3)
  uint32 sens_base;               // 0xC800
  // Hardware cycle counter CSR (`cycle` 0xC00 on S2/S3, `mcycle` 0xB00 on C6).
  uint32 cycle_csr;
  // Clock cycles per 2 microseconds (e.g. 17 for 8.5 MHz, 35 for 17.5 MHz, 32 for 16 MHz).
  int cycles_per_2us;
  // Cycles per I2C half-period (~5 us => < 100 kHz).
  int i2c_delay_cycles;
};

TargetConfig config_for(UlpTarget target) {
  switch (target) {
    case TARGET_ESP32S2:
      return {
        TARGET_ESP32S2,
        0x00000000u,  // ram_base
        1,            // header_offset
        0,            // reset_vector_word
        RV_SLOTS_START,
        false,        // is_lp_core
        0x0000A400u,  // gpio_base (RTCIO)
        10,           // gpio_shift
        0x00008018u,  // RTC_CNTL_STATE0_REG
        0x000080CCu,  // RTC_CNTL_LOW_POWER_ST_REG
        0x000080F8u,  // RTC_CNTL_ULP_CP_TIMER_REG
        0x00008100u,  // RTC_CNTL_COCPU_CTRL_REG
        0x0000C800u,  // SENS
        0xC00u,       // rdcycle CSR
        17,           // ~8.5 MHz (17 cycles / 2 us)
        43,           // ~5 us I2C half-period
      };
    case TARGET_ESP32S3:
      return {
        TARGET_ESP32S3,
        0x00000000u,  // ram_base
        1,            // header_offset
        0,            // reset_vector_word
        RV_SLOTS_START,
        false,        // is_lp_core
        0x0000A400u,  // gpio_base (RTCIO)
        10,           // gpio_shift
        0x00008018u,  // RTC_CNTL_STATE0_REG
        0x000080D0u,  // RTC_CNTL_LOW_POWER_ST_REG
        0x000080FCu,  // RTC_CNTL_ULP_CP_TIMER_REG
        0x00008104u,  // RTC_CNTL_COCPU_CTRL_REG
        0x0000C800u,  // SENS
        0xC00u,       // rdcycle CSR
        35,           // ~17.5 MHz (35 cycles / 2 us)
        88,           // ~5 us I2C half-period
      };
    case TARGET_ESP32C6:
      return {
        TARGET_ESP32C6,
        0x50000000u,  // ram_base
        0,            // header_offset
        C6_RESET_VECTOR_WORD,
        C6_RESET_VECTOR_WORD + 1,
        true,         // is_lp_core
        0x600B2000u,  // gpio_base (LP_IO)
        0,            // gpio_shift
        0, 0, 0, 0, 0,
        0xB00u,       // mcycle CSR
        32,           // ~16 MHz (32 cycles / 2 us)
        80,           // ~5 us I2C half-period
      };
    case TARGET_ESP32:
    case TARGET_COUNT:
      break;
  }
  UNREACHABLE();
}

// ESP32-C6 PMU and LP_TIMER MMIO addresses (verified from third_party/esp-idf).
const uint32 C6_PMU_BASE = 0x600B0000u;
const int C6_PMU_LP_INT_CLR_OFF = 0x178;
const int C6_PMU_LP_CPU_PWR1_OFF = 0x180;
const int C6_PMU_HP_LP_CPU_COMM_OFF = 0x184;
const int C6_PMU_CLK_STATE0_OFF = 0x194;
const uint32 C6_PMU_HP_SW_TRIGGER_INT_CLR = 1u << 31;
const uint32 C6_PMU_LP_CPU_SLEEP_REQ = 1u << 31;
const uint32 C6_PMU_LP_CPU_WAKEUP_LP_TIMER = 1u << 4;
const uint32 C6_PMU_LP_TRIGGER_HP = 1u << 30;
// HP deep-sleep state check in PMU_CLK_STATE0_REG (verified from esp32c6/pmu_param.c):
// - PMU_ANA_I2C_ISO_EN_STATE (bit 26) is 1 ONLY in HP_SLEEP (0 in reset/HP_ACTIVE/HP_MODEM).
// - PMU_ICG_MODEM_CODE_STATE (bits 22:21) is 0 in HP_SLEEP (2 in HP_ACTIVE, 1 in HP_MODEM).
// - PMU_ICG_SYS_CLK_EN_STATE (bit 19) is 0 in HP_SLEEP (1 in HP_ACTIVE and HP_MODEM).
const uint32 C6_PMU_HP_SLEEP_STATE_MASK = (1u << 26) | (3u << 21) | (1u << 19);
const uint32 C6_PMU_HP_SLEEP_STATE_VAL = (1u << 26);

const uint32 C6_LP_TIMER_BASE = 0x600B0C00u;
const int C6_LP_TIMER_TAR1_LOW_OFF = 0x08;
const int C6_LP_TIMER_TAR1_HIGH_OFF = 0x0C;
const int C6_LP_TIMER_UPDATE_OFF = 0x10;
const int C6_LP_TIMER_MAIN_BUF0_LOW_OFF = 0x14;
const int C6_LP_TIMER_MAIN_BUF0_HIGH_OFF = 0x18;
const int C6_LP_TIMER_LP_INT_CLR_OFF = 0x44;
const uint32 C6_LP_TIMER_TAR_EN1 = 1u << 31;
const uint32 C6_LP_TIMER_UPDATE = 1u << 28;
const uint32 C6_LP_TIMER_LP_INT_CLR = 1u << 31;

// GPIO register offsets (identical across RTC_IO on S2/S3 and LP_IO on C6).
const int GPIO_OUT_W1TS_OFF = 0x04;
const int GPIO_OUT_W1TC_OFF = 0x08;
const int GPIO_ENABLE_W1TS_OFF = 0x10;
const int GPIO_ENABLE_W1TC_OFF = 0x14;
const int GPIO_IN_OFF = 0x24;

// SENS SAR ADC1 offsets on S2/S3.
const int SENS_SAR_MEAS1_CTRL2_OFF = 0x0C;
const int SENS_SAR_SLAVE_ADDR1_OFF = 0x40;

class Assembler {
 public:
  explicit Assembler(const TargetConfig& config) : config_(config) {}

  Label new_label() {
    label_addresses_.push_back(-1);
    return static_cast<int>(label_addresses_.size()) - 1;
  }

  void bind(Label label) { add_item(Item::LABEL, 0, label); }

  Slot new_local() { return { Slot::LOCAL, local_count_++ }; }

  // R-type ALU.
  void add(Reg rd, Reg rs1, Reg rs2)  { emit_r(0x00, 0x0, rd, rs1, rs2); }
  void sub(Reg rd, Reg rs1, Reg rs2)  { emit_r(0x20, 0x0, rd, rs1, rs2); }
  void sll(Reg rd, Reg rs1, Reg rs2)  { emit_r(0x00, 0x1, rd, rs1, rs2); }
  void slt(Reg rd, Reg rs1, Reg rs2)  { emit_r(0x00, 0x2, rd, rs1, rs2); }
  void sltu(Reg rd, Reg rs1, Reg rs2) { emit_r(0x00, 0x3, rd, rs1, rs2); }
  void xor_(Reg rd, Reg rs1, Reg rs2) { emit_r(0x00, 0x4, rd, rs1, rs2); }
  void srl(Reg rd, Reg rs1, Reg rs2)  { emit_r(0x00, 0x5, rd, rs1, rs2); }
  void sra(Reg rd, Reg rs1, Reg rs2)  { emit_r(0x20, 0x5, rd, rs1, rs2); }
  void or_(Reg rd, Reg rs1, Reg rs2)  { emit_r(0x00, 0x6, rd, rs1, rs2); }
  void and_(Reg rd, Reg rs1, Reg rs2) { emit_r(0x00, 0x7, rd, rs1, rs2); }

  // I-type ALU.
  void addi(Reg rd, Reg rs1, int imm) { emit_i(0x0, rd, rs1, imm); }
  void slti(Reg rd, Reg rs1, int imm) { emit_i(0x2, rd, rs1, imm); }
  void xori(Reg rd, Reg rs1, int imm) { emit_i(0x4, rd, rs1, imm); }
  void ori(Reg rd, Reg rs1, int imm)  { emit_i(0x6, rd, rs1, imm); }
  void andi(Reg rd, Reg rs1, int imm) { emit_i(0x7, rd, rs1, imm); }
  void slli(Reg rd, Reg rs1, int shamt) {
    ASSERT(0 <= shamt && shamt < 32);
    emit_i(0x1, rd, rs1, shamt);
  }
  void srli(Reg rd, Reg rs1, int shamt) {
    ASSERT(0 <= shamt && shamt < 32);
    emit_i(0x5, rd, rs1, shamt);
  }
  void srai(Reg rd, Reg rs1, int shamt) {
    ASSERT(0 <= shamt && shamt < 32);
    emit_plain((0x20u << 25) | (static_cast<uint32>(shamt) << 20) |
               (static_cast<uint32>(rs1) << 15) | (0x5u << 12) |
               (static_cast<uint32>(rd) << 7) | 0x13u);
  }

  void mv(Reg rd, Reg rs) { addi(rd, rs, 0); }

  void lui(Reg rd, uint32 upper_bits) {
    ASSERT((upper_bits & 0xfffu) == 0);
    emit_plain(upper_bits | (static_cast<uint32>(rd) << 7) | 0x37u);
  }

  /// Loads an arbitrary 32-bit value into `rd`.
  void li(Reg rd, uint32 value) {
    int32 s = static_cast<int32>(value);
    if (s >= -2048 && s <= 2047) {
      addi(rd, ZERO, s);
      return;
    }
    uint32 lo = value & 0xfffu;
    uint32 hi = value & 0xfffff000u;
    if (lo >= 0x800u) hi += 0x1000u;
    lui(rd, hi);
    if (lo != 0) {
      int32 lo_signed = lo >= 0x800u ? static_cast<int32>(lo) - 4096 : static_cast<int32>(lo);
      addi(rd, rd, lo_signed);
    }
  }

  /// Reads CSR `csr` into `rd` (`csrrs rd, csr, x0`).
  void csrr(Reg rd, uint32 csr) {
    ASSERT((csr & ~0xfffu) == 0);
    emit_plain((csr << 20) | (0x2u << 12) | (static_cast<uint32>(rd) << 7) | 0x73u);
  }

  void lw(Reg rd, Reg base, int imm) {
    ASSERT(imm >= -2048 && imm <= 2047);
    emit_plain(((static_cast<uint32>(imm) & 0xfffu) << 20) |
               (static_cast<uint32>(base) << 15) | (0x2u << 12) |
               (static_cast<uint32>(rd) << 7) | 0x03u);
  }

  void sw(Reg rs2, Reg base, int imm) {
    ASSERT(imm >= -2048 && imm <= 2047);
    uint32 u = static_cast<uint32>(imm);
    emit_plain((((u >> 5) & 0x7fu) << 25) | (static_cast<uint32>(rs2) << 20) |
               (static_cast<uint32>(base) << 15) | (0x2u << 12) |
               ((u & 0x1fu) << 7) | 0x23u);
  }

  void jal(Reg rd, Label label) {
    add_item(Item::JAL, (static_cast<uint32>(rd) << 7) | 0x6fu, label);
  }
  void j(Label label) { jal(ZERO, label); }
  void call(Label label) { jal(RA, label); }

  void jalr(Reg rd, Reg rs1, int imm = 0) {
    ASSERT(imm >= -2048 && imm <= 2047);
    emit_plain(((static_cast<uint32>(imm) & 0xfffu) << 20) |
               (static_cast<uint32>(rs1) << 15) | (0x0u << 12) |
               (static_cast<uint32>(rd) << 7) | 0x67u);
  }
  void ret() { jalr(ZERO, RA, 0); }

  void branch(BranchCond cond, Reg rs1, Reg rs2, Label label) {
    uint32 base = (static_cast<uint32>(rs2) << 20) |
                  (static_cast<uint32>(rs1) << 15) |
                  (static_cast<uint32>(cond) << 12) | 0x63u;
    add_item(Item::BRANCH, base, label);
  }
  void beq(Reg rs1, Reg rs2, Label label) { branch(BEQ, rs1, rs2, label); }
  void bne(Reg rs1, Reg rs2, Label label) { branch(BNE, rs1, rs2, label); }
  void blt(Reg rs1, Reg rs2, Label label) { branch(BLT, rs1, rs2, label); }
  void bge(Reg rs1, Reg rs2, Label label) { branch(BGE, rs1, rs2, label); }

  /// Infinite self-loop (`jal x0, 0`) used after requesting halt/sleep.
  void halt_loop() { emit_plain(0x0000006fu); }

  /// Loads a 32-bit word from a ULP memory slot via GP (`gp = ram_base + 0x800`).
  void load_slot_raw(Reg dst, Slot slot) {
    add_item(Item::LOAD_SLOT, static_cast<uint32>(dst), -1, slot);
  }

  /// Stores a 32-bit word into a ULP memory slot via GP.
  void store_slot_raw(Reg src, Slot slot) {
    add_item(Item::STORE_SLOT, static_cast<uint32>(src), -1, slot);
  }

  /// Loads a signed 16-bit integer from `slot` and sign-extends it into `dst`.
  void load_slot_i16(Reg dst, Slot slot) {
    load_slot_raw(dst, slot);
    slli(dst, dst, 16);
    srai(dst, dst, 16);
  }

  /// Stores the lower 16 bits of `src` (zero-extended to 32 bits) into `slot`.
  /// Uses T6 as scratch without clobbering `src`.
  void store_slot_u16(Reg src, Slot slot) {
    slli(T6, src, 16);
    srli(T6, T6, 16);
    store_slot_raw(T6, slot);
  }

  std::vector<uint32> assemble(int shared_count, int captured_count, Label entry) {
    captured_start_ = config_.slot_offset + shared_count;
    local_start_ = captured_start_ + captured_count;
    int code_start_word = local_start_ + local_count_;
    int code_start_byte = code_start_word * 4;

    // Resolve long branches and slot accesses beyond GP's +/-2048 byte window.
    bool changed = true;
    while (changed) {
      changed = false;
      compute_addresses(code_start_byte);
      int byte_addr = code_start_byte;
      for (auto& item : items_) {
        if (item.kind == Item::BRANCH && !item.is_long) {
          int offset = label_addresses_[item.label] - byte_addr;
          if (offset < -4096 || offset > 4094) {
            item.is_long = true;
            changed = true;
          }
        } else if ((item.kind == Item::LOAD_SLOT || item.kind == Item::STORE_SLOT) && !item.is_long) {
          int gp_off = slot_byte_offset(item.slot) - 0x800;
          if (gp_off < -2048 || gp_off > 2047) {
            item.is_long = true;
            changed = true;
          }
        }
        byte_addr += item.size_words() * 4;
      }
    }

    std::vector<uint32> result(code_start_word, 0);
    for (auto& item : items_) {
      int byte_addr = static_cast<int>(result.size()) * 4;
      int target = item.label == -1 ? -1 : label_addresses_[item.label];
      switch (item.kind) {
        case Item::PLAIN:
          result.push_back(item.word);
          break;
        case Item::LABEL:
          break;
        case Item::JAL:
          result.push_back(encode_jal(item.word, target - byte_addr));
          break;
        case Item::BRANCH:
          if (item.is_long) {
            // Invert condition (flip bit 12) and skip over the 4-byte JAL.
            uint32 inverted = item.word ^ (1u << 12);
            result.push_back(encode_branch(inverted, 8));
            result.push_back(encode_jal(0x6fu, target - (byte_addr + 4)));
          } else {
            result.push_back(encode_branch(item.word, target - byte_addr));
          }
          break;
        case Item::LOAD_SLOT: {
          Reg dst = static_cast<Reg>(item.word);
          int byte_off = slot_byte_offset(item.slot);
          if (!item.is_long) {
            int gp_off = byte_off - 0x800;
            result.push_back(encode_lw(dst, GP, gp_off));
          } else {
            emit_long_addr(result, T5, config_.ram_base + static_cast<uint32>(byte_off));
            result.push_back(encode_lw(dst, T5, 0));
          }
          break;
        }
        case Item::STORE_SLOT: {
          Reg src = static_cast<Reg>(item.word);
          int byte_off = slot_byte_offset(item.slot);
          if (!item.is_long) {
            int gp_off = byte_off - 0x800;
            result.push_back(encode_sw(src, GP, gp_off));
          } else {
            emit_long_addr(result, T5, config_.ram_base + static_cast<uint32>(byte_off));
            result.push_back(encode_sw(src, T5, 0));
          }
          break;
        }
      }
    }

    // Patch reset vector (`jal x0, entry`) and HEADER_ENTRY.
    int entry_byte = label_addresses_[entry];
    int reset_byte = config_.reset_vector_word * 4;
    result[config_.reset_vector_word] = encode_jal(0x6fu, entry_byte - reset_byte);
    result[config_.header_offset + HEADER_ENTRY] = static_cast<uint32>(entry_byte);
    return result;
  }

  /// Byte offset relative to `ram_base`. Only valid after `assemble()`.
  int label_byte_offset(Label label) const { return label_addresses_[label]; }

 private:
  struct Item {
    enum Kind {
      PLAIN,
      LABEL,
      JAL,
      BRANCH,
      LOAD_SLOT,
      STORE_SLOT,
    };
    Kind kind;
    uint32 word;
    Label label;
    Slot slot;
    bool is_long;

    int size_words() const {
      if (kind == LABEL) return 0;
      if (kind == BRANCH) return is_long ? 2 : 1;
      if (kind == LOAD_SLOT || kind == STORE_SLOT) return is_long ? 3 : 1;
      return 1;
    }
  };

  static uint32 encode_jal(uint32 base_rd_op, int offset) {
    ASSERT((offset & 1) == 0 && offset >= -1048576 && offset <= 1048574);
    uint32 u = static_cast<uint32>(offset);
    return (((u >> 20) & 1u) << 31) |
           (((u >> 1) & 0x3ffu) << 21) |
           (((u >> 11) & 1u) << 20) |
           (((u >> 12) & 0xffu) << 12) |
           base_rd_op;
  }

  static uint32 encode_branch(uint32 base, int offset) {
    ASSERT((offset & 1) == 0 && offset >= -4096 && offset <= 4094);
    uint32 u = static_cast<uint32>(offset);
    return (((u >> 12) & 1u) << 31) |
           (((u >> 5) & 0x3fu) << 25) |
           (((u >> 1) & 0xfu) << 8) |
           (((u >> 11) & 1u) << 7) |
           base;
  }

  static uint32 encode_lw(Reg rd, Reg base, int imm) {
    ASSERT(imm >= -2048 && imm <= 2047);
    return ((static_cast<uint32>(imm) & 0xfffu) << 20) |
           (static_cast<uint32>(base) << 15) | (0x2u << 12) |
           (static_cast<uint32>(rd) << 7) | 0x03u;
  }

  static uint32 encode_sw(Reg rs2, Reg base, int imm) {
    ASSERT(imm >= -2048 && imm <= 2047);
    uint32 u = static_cast<uint32>(imm);
    return (((u >> 5) & 0x7fu) << 25) | (static_cast<uint32>(rs2) << 20) |
           (static_cast<uint32>(base) << 15) | (0x2u << 12) |
           ((u & 0x1fu) << 7) | 0x23u;
  }

  // Always emits exactly 2 words (`lui` + `addi`) so Item::size_words() is fixed at 3.
  static void emit_long_addr(std::vector<uint32>& out, Reg rd, uint32 value) {
    uint32 lo = value & 0xfffu;
    uint32 hi = value & 0xfffff000u;
    if (lo >= 0x800u) hi += 0x1000u;
    int32 lo_signed = lo >= 0x800u ? static_cast<int32>(lo) - 4096 : static_cast<int32>(lo);
    out.push_back(hi | (static_cast<uint32>(rd) << 7) | 0x37u);
    out.push_back(((static_cast<uint32>(lo_signed) & 0xfffu) << 20) |
                  (static_cast<uint32>(rd) << 15) | (0x0u << 12) |
                  (static_cast<uint32>(rd) << 7) | 0x13u);
  }

  void emit_plain(uint32 word) { add_item(Item::PLAIN, word); }

  void emit_r(uint32 funct7, uint32 funct3, Reg rd, Reg rs1, Reg rs2) {
    emit_plain((funct7 << 25) | (static_cast<uint32>(rs2) << 20) |
               (static_cast<uint32>(rs1) << 15) | (funct3 << 12) |
               (static_cast<uint32>(rd) << 7) | 0x33u);
  }

  void emit_i(uint32 funct3, Reg rd, Reg rs1, int imm) {
    ASSERT(imm >= -2048 && imm <= 2047);
    emit_plain(((static_cast<uint32>(imm) & 0xfffu) << 20) |
               (static_cast<uint32>(rs1) << 15) | (funct3 << 12) |
               (static_cast<uint32>(rd) << 7) | 0x13u);
  }

  void add_item(Item::Kind kind, uint32 word, Label label = -1, Slot slot = { Slot::HEADER, 0 }) {
    items_.push_back({ kind, word, label, slot, false });
  }

  int slot_byte_offset(Slot slot) const {
    int word = 0;
    switch (slot.section) {
      case Slot::HEADER: word = config_.header_offset + slot.index; break;
      case Slot::SHARED: word = config_.slot_offset + slot.index; break;
      case Slot::CAPTURED: word = captured_start_ + slot.index; break;
      case Slot::LOCAL: word = local_start_ + slot.index; break;
    }
    return word * 4;
  }

  void compute_addresses(int code_start_byte) {
    int byte_addr = code_start_byte;
    for (auto& item : items_) {
      if (item.kind == Item::LABEL) label_addresses_[item.label] = byte_addr;
      byte_addr += item.size_words() * 4;
    }
  }

  TargetConfig config_;
  std::vector<Item> items_;
  std::vector<int> label_addresses_;
  int local_count_ = 0;
  int captured_start_ = -1;
  int local_start_ = -1;
};

} // namespace rv32

// ---------------------------------------------------------------------------
// Shared Library & Resource Metadata.

/// Helps to identify the elements of the `esp32.ulp` library.
class UlpLibrary {
 public:
  UlpLibrary(ir::Program* program, SourceManager* source_manager)
      : source_manager_(source_manager) {
    static const std::unordered_set<std::string> names = {
      "spawn", "compile_", "spawn-image_", "yield", "wake-main", "wait-us", "int16", "image_",
      "add-target_", "add-oversized-target_", "add-location_", "finalize-targets_",
      "add-resource_", "add-pin_", "add-captured-int_", "add-captured-bool_",
    };
    for (auto method : program->methods()) {
      if (!method->is_global_fun() || method->holder() != null) continue;
      if (names.count(method->name().c_str()) == 0) continue;
      if (!contains(method->range())) continue;
      functions_[method->name().c_str()] = method;
    }
    if (functions_.empty()) return;
    for (auto klass : program->classes()) {
      if (std::string(klass->name().c_str()) == "Image_" && contains(klass->range())) {
        image_class_ = klass;
      }
    }
  }

  bool is_used() const { return !functions_.empty() && image_class_ != null; }

  bool contains(Source::Range range) const {
    return is_in_sdk_file(range, "esp32/ulp.toit");
  }

  bool is_in_sdk_file(Source::Range range, const std::string& suffix) const {
    if (!range.is_valid()) return false;
    auto source = source_manager_->source_for_position(range.from());
    if (source == null || !source->package().is_sdk_prefix()) return false;
    std::string path = source->absolute_path();
    for (auto& c : path) if (c == '\\') c = '/';
    return path.size() >= suffix.size() &&
        path.compare(path.size() - suffix.size(), suffix.size(), suffix) == 0;
  }

  bool is_core_function(ir::Method* method, const char* name) const {
    if (!method->is_global_fun() || method->holder() != null) return false;
    if (std::string(name) != method->name().c_str()) return false;
    if (!method->range().is_valid()) return false;
    auto source = source_manager_->source_for_position(method->range().from());
    if (source == null || !source->package().is_sdk_prefix()) return false;
    std::string path = source->absolute_path();
    for (auto& c : path) if (c == '\\') c = '/';
    return path.find("/core/") != std::string::npos;
  }

  bool is_function(ir::Method* method, const char* name) const {
    auto probe = functions_.find(name);
    return probe != functions_.end() && probe->second == method;
  }

  ir::Method* function(const char* name) const { return functions_.at(name); }
  ir::Class* image_class() const { return image_class_; }

 private:
  SourceManager* source_manager_;
  std::map<std::string, ir::Method*> functions_;
  ir::Class* image_class_ = null;
};

enum Kind {
  INT,
  BOOL,
  NONE,
  OBJECT,
  UNKNOWN,
};

const char* kind_name(Kind kind) {
  switch (kind) {
    case INT: return "an int";
    case BOOL: return "a bool";
    case NONE: return "no value";
    case OBJECT: return "an object";
    case UNKNOWN: return "an unknown value";
  }
  UNREACHABLE();
}

/// An object of the ulp library that is stored in a global.
struct Resource {
  enum ResourceKind {
    SHARED,
    PIN,
    ADC,
    I2C,
  };
  ResourceKind kind;
  ir::Global* global;
  // For `SHARED`.
  Slot slot;
  // GPIO numbers (chip-independent!). For `PIN` and `ADC`: `gpio`.
  // For `I2C`: `gpio` is SDA, `scl_gpio` is SCL.
  int gpio = -1;
  int scl_gpio = -1;
  int pin_flags = 0;
  bool is_input = false;
  bool is_output = false;
  // Per-backend I2C helper labels (reset per backend compilation).
  Label i2c_start = -1;
  Label i2c_write = -1;
  Label i2c_read = -1;
  Label i2c_stop = -1;
};

struct ConstantValue {
  Kind kind;
  int64 value;
};

struct CompiledTarget {
  UlpTarget target;
  int header_offset;
  int slot_offset;
  std::vector<uint32> words;
  // Maps resolved error address -> source position.
  std::vector<std::pair<int, Source::Position>> locations;
};

// ---------------------------------------------------------------------------
// Backend Interface.

class UlpBackend {
 public:
  virtual ~UlpBackend() = default;

  virtual UlpTarget target() const = 0;
  virtual Label new_label() = 0;
  virtual void bind(Label label) = 0;
  virtual Slot new_local() = 0;

  virtual void move(VReg dst, VReg src) = 0;
  virtual void move_imm(VReg dst, int value) = 0;
  virtual void load(VReg dst, Slot slot) = 0;
  virtual void store(VReg src, Slot slot) = 0;

  virtual void jump(Label label) = 0;
  virtual void branch_if_bool(Label yes, Label no) = 0;
  virtual void branch_cmp_imm(CmpOp op, int value, Label yes, Label no) = 0;
  virtual void branch_cmp_reg(CmpOp op, Label yes, Label no) = 0;

  virtual void emit_add(Source::Range range) = 0;
  virtual void emit_sub(Source::Range range) = 0;
  virtual void emit_neg(Source::Range range) = 0;
  virtual void emit_not() = 0;
  virtual void emit_abs(Source::Range range) = 0;
  virtual void emit_and() = 0;
  virtual void emit_or() = 0;
  virtual void emit_xor() = 0;
  virtual void emit_shl(int amount, Source::Range range) = 0;
  virtual void emit_shr(int amount) = 0;
  virtual void emit_ushr(int amount, Source::Range range) = 0;
  virtual void emit_pack_int16(Slot high_slot) = 0;
  virtual void emit_min_max(Slot left_slot, Slot right_slot, bool is_min) = 0;

  virtual void emit_repeat_init(Slot limit, Slot counter) = 0;
  virtual void emit_repeat_check(Slot limit, Slot counter, Label loop, Label done,
                                 Slot* iter_value_target) = 0;
  virtual void emit_repeat_step(Slot counter, Label loop) = 0;

  virtual void emit_function_prologue(Label entry, Slot return_address) = 0;
  virtual void emit_function_epilogue(Label end, Slot return_address) = 0;
  virtual void emit_call_function(Label entry) = 0;

  virtual void emit_yield() = 0;
  virtual void emit_wake_main() = 0;
  virtual void emit_wait_us(int us) = 0;
  virtual void emit_throw(Source::Range range) = 0;

  virtual void emit_pin_get(int gpio) = 0;
  virtual void emit_pin_set_const(int gpio, bool high) = 0;
  virtual void emit_pin_set_reg(int gpio) = 0;
  virtual void emit_adc_get(int gpio) = 0;
  virtual void emit_i2c_start(Resource* resource, bool is_read) = 0;
  virtual void emit_i2c_write(Resource* resource) = 0;
  virtual void emit_i2c_read(Resource* resource) = 0;
  virtual void emit_i2c_stop(Resource* resource) = 0;

  virtual Label begin_program() = 0;
  virtual void finish_lambda(Label end) = 0;
  virtual void emit_helpers(const std::vector<std::unique_ptr<Resource>>& resources) = 0;
  virtual CompiledTarget assemble(int shared_count, int captured_count, Label start) = 0;

  Label end_label() const { return end_; }

 protected:
  Label entry_ = -1;
  Label end_ = -1;
  Label pause_ = -1;
  Label finish_ = -1;
  Label overflow_ = -1;
  Label thrown_ = -1;
  std::vector<LocationEntry> locations_;
};

/// No-op backend used when we only want to validate IR and discover resources.
class AnalysisBackend : public UlpBackend {
 public:
  UlpTarget target() const override { return TARGET_ESP32; }
  Label new_label() override { return next_label_++; }
  void bind(Label) override {}
  Slot new_local() override { return { Slot::LOCAL, next_local_++ }; }
  void move(VReg, VReg) override {}
  void move_imm(VReg, int) override {}
  void load(VReg, Slot) override {}
  void store(VReg, Slot) override {}
  void jump(Label) override {}
  void branch_if_bool(Label, Label) override {}
  void branch_cmp_imm(CmpOp, int, Label, Label) override {}
  void branch_cmp_reg(CmpOp, Label, Label) override {}
  void emit_add(Source::Range) override {}
  void emit_sub(Source::Range) override {}
  void emit_neg(Source::Range) override {}
  void emit_not() override {}
  void emit_abs(Source::Range) override {}
  void emit_and() override {}
  void emit_or() override {}
  void emit_xor() override {}
  void emit_shl(int, Source::Range) override {}
  void emit_shr(int) override {}
  void emit_ushr(int, Source::Range) override {}
  void emit_pack_int16(Slot) override {}
  void emit_min_max(Slot, Slot, bool) override {}
  void emit_repeat_init(Slot, Slot) override {}
  void emit_repeat_check(Slot, Slot, Label, Label, Slot*) override {}
  void emit_repeat_step(Slot, Label) override {}
  void emit_function_prologue(Label, Slot) override {}
  void emit_function_epilogue(Label, Slot) override {}
  void emit_call_function(Label) override {}
  void emit_yield() override {}
  void emit_wake_main() override {}
  void emit_wait_us(int) override {}
  void emit_throw(Source::Range) override {}
  void emit_pin_get(int) override {}
  void emit_pin_set_const(int, bool) override {}
  void emit_pin_set_reg(int) override {}
  void emit_adc_get(int) override {}
  void emit_i2c_start(Resource*, bool) override {}
  void emit_i2c_write(Resource*) override {}
  void emit_i2c_read(Resource*) override {}
  void emit_i2c_stop(Resource*) override {}
  Label begin_program() override {
    end_ = new_label();
    return new_label();
  }
  void finish_lambda(Label) override {}
  void emit_helpers(const std::vector<std::unique_ptr<Resource>>&) override {}
  CompiledTarget assemble(int, int, Label) override {
    return { TARGET_ESP32, 0, HEADER_SIZE, {}, {} };
  }

 private:
  int next_label_ = 0;
  int next_local_ = 0;
};

// ---------------------------------------------------------------------------
// ESP32 ULP-FSM Backend.

class FsmBackend : public UlpBackend {
 public:
  UlpTarget target() const override { return TARGET_ESP32; }
  Label new_label() override { return asm_.new_label(); }
  void bind(Label label) override { asm_.bind(label); }
  Slot new_local() override { return asm_.new_local(); }

  void move(VReg dst, VReg src) override { asm_.move(fsm::to_reg(dst), fsm::to_reg(src)); }
  void move_imm(VReg dst, int value) override { asm_.move_imm(fsm::to_reg(dst), value); }
  void load(VReg dst, Slot slot) override { asm_.load(fsm::to_reg(dst), slot); }
  void store(VReg src, Slot slot) override { asm_.store(fsm::to_reg(src), slot); }

  void jump(Label label) override { asm_.jump(label); }

  void branch_if_bool(Label yes, Label no) override {
    asm_.jump_if_less(no, 1);
    asm_.jump(yes);
  }

  void branch_cmp_imm(CmpOp op, int value, Label yes, Label no) override {
    if (op == CMP_EQ) {
      if (value != 0) {
        asm_.alu_imm(fsm::SUB, fsm::R0, fsm::R0, value);
        asm_.jump(yes, fsm::ZERO);
        asm_.jump(no);
      } else {
        asm_.jump_if_less(yes, 1);
        asm_.jump(no);
      }
      return;
    }
    int unsigned_value = value + 0x8000;
    bool is_less = (op == CMP_LT || op == CMP_LE);
    if (op == CMP_LE || op == CMP_GT) {
      unsigned_value++;
      if (unsigned_value == 0x10000) {
        asm_.jump(op == CMP_LE ? yes : no);
        return;
      }
    }
    asm_.alu_imm(fsm::ADD, fsm::R0, fsm::R0, 0x8000);
    asm_.jump_if_less(is_less ? yes : no, unsigned_value);
    asm_.jump(is_less ? no : yes);
  }

  void branch_cmp_reg(CmpOp op, Label yes, Label no) override {
    if (op == CMP_EQ) {
      asm_.alu(fsm::SUB, fsm::R0, fsm::R0, fsm::R1);
      asm_.jump(yes, fsm::ZERO);
      asm_.jump(no);
      return;
    }
    asm_.alu_imm(fsm::ADD, fsm::R0, fsm::R0, 0x8000);
    asm_.alu_imm(fsm::ADD, fsm::R1, fsm::R1, 0x8000);
    if (op == CMP_LT || op == CMP_GE) {
      asm_.alu(fsm::SUB, fsm::R0, fsm::R0, fsm::R1);
    } else {
      asm_.alu(fsm::SUB, fsm::R0, fsm::R1, fsm::R0);
    }
    bool jump_yes = (op == CMP_LT || op == CMP_GT);
    asm_.jump(jump_yes ? yes : no, fsm::CARRY);
    asm_.jump(jump_yes ? no : yes);
  }

  void emit_add(Source::Range range) override { call_helper(&add_, range); }
  void emit_sub(Source::Range range) override { call_helper(&subtract_, range); }

  void emit_neg(Source::Range range) override {
    asm_.move(fsm::R1, fsm::R0);
    asm_.move_imm(fsm::R0, 0);
    call_helper(&subtract_, range);
  }

  void emit_not() override {
    asm_.move(fsm::R1, fsm::R0);
    asm_.move_imm(fsm::R0, -1);
    asm_.alu(fsm::SUB, fsm::R0, fsm::R0, fsm::R1);
  }

  void emit_abs(Source::Range range) override {
    auto done = asm_.new_label();
    asm_.jump_if_less(done, 0x8000);
    asm_.move(fsm::R1, fsm::R0);
    asm_.move_imm(fsm::R0, 0);
    call_helper(&subtract_, range);
    asm_.bind(done);
  }

  void emit_and() override { asm_.alu(fsm::AND, fsm::R0, fsm::R0, fsm::R1); }
  void emit_or() override { asm_.alu(fsm::OR, fsm::R0, fsm::R0, fsm::R1); }

  void emit_xor() override {
    asm_.alu(fsm::OR, fsm::R2, fsm::R0, fsm::R1);
    asm_.alu(fsm::AND, fsm::R0, fsm::R0, fsm::R1);
    asm_.alu(fsm::SUB, fsm::R0, fsm::R2, fsm::R0);
  }

  void emit_shl(int amount, Source::Range range) override {
    if (amount == 0) return;
    auto ok = asm_.new_label();
    int limit = 1 << (15 - amount);
    asm_.alu_imm(fsm::ADD, fsm::R0, fsm::R0, limit);
    asm_.jump_if_less(ok, 2 * limit);
    trap_overflow(range);
    asm_.bind(ok);
    asm_.alu_imm(fsm::SUB, fsm::R0, fsm::R0, limit);
    asm_.alu_imm(fsm::LSH, fsm::R0, fsm::R0, amount);
  }

  void emit_shr(int amount) override {
    if (amount == 0) return;
    asm_.alu_imm(fsm::ADD, fsm::R0, fsm::R0, 0x8000);
    asm_.alu_imm(fsm::RSH, fsm::R0, fsm::R0, amount);
    asm_.alu_imm(fsm::SUB, fsm::R0, fsm::R0, 0x8000 >> amount);
  }

  void emit_ushr(int amount, Source::Range range) override {
    if (amount == 0) return;
    auto ok = asm_.new_label();
    asm_.jump_if_less(ok, 0x8000);
    trap_overflow(range);
    asm_.bind(ok);
    asm_.alu_imm(fsm::RSH, fsm::R0, fsm::R0, amount);
  }

  void emit_pack_int16(Slot high_slot) override {
    asm_.alu_imm(fsm::AND, fsm::R0, fsm::R0, 0xff);
    asm_.load(fsm::R1, high_slot);
    asm_.alu_imm(fsm::LSH, fsm::R1, fsm::R1, 8);
    asm_.alu(fsm::OR, fsm::R0, fsm::R0, fsm::R1);
  }

  void emit_min_max(Slot left_slot, Slot right_slot, bool is_min) override {
    asm_.load(fsm::R1, left_slot);
    asm_.alu_imm(fsm::ADD, fsm::R0, fsm::R0, 0x8000);
    asm_.alu_imm(fsm::ADD, fsm::R1, fsm::R1, 0x8000);
    asm_.alu(fsm::SUB, fsm::R0, fsm::R1, fsm::R0);
    auto left_is_smaller = asm_.new_label();
    auto done = asm_.new_label();
    asm_.jump(left_is_smaller, fsm::CARRY);
    asm_.load(fsm::R0, is_min ? right_slot : left_slot);
    asm_.jump(done);
    asm_.bind(left_is_smaller);
    asm_.load(fsm::R0, is_min ? left_slot : right_slot);
    asm_.bind(done);
  }

  void emit_repeat_init(Slot limit, Slot counter) override {
    asm_.alu_imm(fsm::ADD, fsm::R0, fsm::R0, 0x8000);
    asm_.store(fsm::R0, limit);
    asm_.move_imm(fsm::R0, 0);
    asm_.store(fsm::R0, counter);
  }

  void emit_repeat_check(Slot limit, Slot counter, Label loop, Label done,
                         Slot* iter_value_target) override {
    asm_.bind(loop);
    asm_.load(fsm::R1, counter);
    asm_.load(fsm::R2, limit);
    asm_.alu_imm(fsm::ADD, fsm::R0, fsm::R1, 0x8000);
    asm_.alu(fsm::SUB, fsm::R0, fsm::R0, fsm::R2);
    auto body = asm_.new_label();
    asm_.jump(body, fsm::CARRY);
    asm_.jump(done);
    asm_.bind(body);
    if (iter_value_target != null) {
      asm_.store(fsm::R1, *iter_value_target);
    }
  }

  void emit_repeat_step(Slot counter, Label loop) override {
    asm_.load(fsm::R0, counter);
    asm_.alu_imm(fsm::ADD, fsm::R0, fsm::R0, 1);
    asm_.store(fsm::R0, counter);
    asm_.jump(loop);
  }

  void emit_function_prologue(Label entry, Slot return_address) override {
    asm_.bind(entry);
    asm_.store(fsm::R2, return_address);
  }

  void emit_function_epilogue(Label end, Slot return_address) override {
    asm_.bind(end);
    asm_.load(fsm::R2, return_address);
    asm_.jump_register(fsm::R2);
  }

  void emit_call_function(Label entry) override {
    call_helper(&entry, Source::Range::invalid());
  }

  void emit_yield() override {
    auto resume = asm_.new_label();
    asm_.move_label(fsm::R0, resume);
    asm_.jump(pause_);
    asm_.bind(resume);
  }

  void emit_wake_main() override {
    asm_.move_imm(fsm::R0, 1);
    asm_.store(fsm::R0, header_slot(HEADER_WAKE_PENDING));
  }

  void emit_wait_us(int us) override {
    int cycles = us * FSM_CYCLES_PER_US;
    int chunks = cycles / FSM_MAX_WAIT_CYCLES;
    int rest = cycles % FSM_MAX_WAIT_CYCLES;
    if (chunks > 0) {
      auto loop = asm_.new_label();
      asm_.move_imm(fsm::R0, chunks);
      asm_.bind(loop);
      asm_.wait(FSM_MAX_WAIT_CYCLES);
      asm_.alu_imm(fsm::SUB, fsm::R0, fsm::R0, 1);
      asm_.jump_if_greater_equal(loop, 1);
    }
    if (rest > 0) asm_.wait(rest);
  }

  void emit_throw(Source::Range range) override {
    if (thrown_ == -1) thrown_ = asm_.new_label();
    auto label = asm_.new_label();
    asm_.move_label(fsm::R2, label);
    asm_.jump(thrown_);
    asm_.bind(label);
    mark_location(range);
  }

  void emit_pin_get(int gpio) override {
    int index = rtc_gpio_index(TARGET_ESP32, gpio);
    ASSERT(index >= 0);
    asm_.read_bit(fsm::RTC_IO, fsm::RTC_GPIO_IN, fsm::RTC_GPIO_SHIFT + index);
  }

  void emit_pin_set_const(int gpio, bool high) override {
    int index = rtc_gpio_index(TARGET_ESP32, gpio);
    ASSERT(index >= 0);
    asm_.write_bit(fsm::RTC_IO,
                   high ? fsm::RTC_GPIO_OUT_W1TS : fsm::RTC_GPIO_OUT_W1TC,
                   fsm::RTC_GPIO_SHIFT + index,
                   1);
  }

  void emit_pin_set_reg(int gpio) override {
    int index = rtc_gpio_index(TARGET_ESP32, gpio);
    ASSERT(index >= 0);
    int bit = fsm::RTC_GPIO_SHIFT + index;
    auto low = asm_.new_label();
    auto done = asm_.new_label();
    asm_.jump_if_less(low, 1);
    asm_.write_bit(fsm::RTC_IO, fsm::RTC_GPIO_OUT_W1TS, bit, 1);
    asm_.jump(done);
    asm_.bind(low);
    asm_.write_bit(fsm::RTC_IO, fsm::RTC_GPIO_OUT_W1TC, bit, 1);
    asm_.bind(done);
  }

  void emit_adc_get(int gpio) override {
    int ch = adc_channel(TARGET_ESP32, gpio);
    ASSERT(ch >= 0);
    asm_.adc(fsm::R0, ch);
  }

  void emit_i2c_start(Resource* resource, bool is_read) override {
    asm_.alu_imm(fsm::LSH, fsm::R0, fsm::R0, 1);
    if (is_read) asm_.alu_imm(fsm::OR, fsm::R0, fsm::R0, 1);
    call_helper(&resource->i2c_start, Source::Range::invalid());
  }

  void emit_i2c_write(Resource* resource) override {
    call_helper(&resource->i2c_write, Source::Range::invalid());
  }

  void emit_i2c_read(Resource* resource) override {
    call_helper(&resource->i2c_read, Source::Range::invalid());
  }

  void emit_i2c_stop(Resource* resource) override {
    call_helper(&resource->i2c_stop, Source::Range::invalid());
  }

  Label begin_program() override {
    entry_ = asm_.new_label();
    end_ = asm_.new_label();
    pause_ = asm_.new_label();
    finish_ = asm_.new_label();
    auto start = asm_.new_label();
    emit_entry();
    asm_.bind(start);
    return start;
  }

  void finish_lambda(Label end) override {
    asm_.jump(end);
  }

  void emit_helpers(const std::vector<std::unique_ptr<Resource>>& resources) override {
    if (add_ != -1) {
      if (overflow_ == -1) overflow_ = asm_.new_label();
      auto carry = asm_.new_label();
      auto done = asm_.new_label();
      asm_.bind(add_);
      asm_.alu_imm(fsm::ADD, fsm::R0, fsm::R0, 0x8000);
      asm_.alu_imm(fsm::ADD, fsm::R1, fsm::R1, 0x8000);
      asm_.alu(fsm::ADD, fsm::R0, fsm::R0, fsm::R1);
      asm_.jump(carry, fsm::CARRY);
      asm_.jump_if_less(overflow_, 0x8000);
      asm_.jump_register(fsm::R2);
      asm_.bind(carry);
      asm_.jump_if_greater_equal(overflow_, 0x8000);
      asm_.bind(done);
      asm_.jump_register(fsm::R2);
    }
    if (subtract_ != -1) {
      if (overflow_ == -1) overflow_ = asm_.new_label();
      auto borrow = asm_.new_label();
      asm_.bind(subtract_);
      asm_.alu_imm(fsm::ADD, fsm::R0, fsm::R0, 0x8000);
      asm_.alu_imm(fsm::ADD, fsm::R1, fsm::R1, 0x8000);
      asm_.alu(fsm::SUB, fsm::R0, fsm::R0, fsm::R1);
      asm_.jump(borrow, fsm::CARRY);
      asm_.jump_if_greater_equal(overflow_, 0x8000);
      asm_.jump_register(fsm::R2);
      asm_.bind(borrow);
      asm_.jump_if_less(overflow_, 0x8000);
      asm_.jump_register(fsm::R2);
    }
    for (auto& resource : resources) {
      if (resource->kind == Resource::I2C) emit_i2c(resource.get());
    }
    auto fail = asm_.new_label();
    if (overflow_ != -1) {
      asm_.bind(overflow_);
      asm_.move_imm(fsm::R0, STATUS_OVERFLOW);
      asm_.jump(fail);
    }
    if (thrown_ != -1) {
      asm_.bind(thrown_);
      asm_.move_imm(fsm::R0, STATUS_THROWN);
      asm_.jump(fail);
    }
    if (overflow_ != -1 || thrown_ != -1) {
      asm_.bind(fail);
      asm_.store(fsm::R2, header_slot(HEADER_ERROR_POSITION));
      asm_.move_imm(fsm::R1, 1);
      asm_.store(fsm::R1, header_slot(HEADER_WAKE_PENDING));
      asm_.jump(finish_);
    }
    asm_.bind(end_);
    asm_.move_imm(fsm::R0, STATUS_ENDED);
    asm_.bind(finish_);
    asm_.store(fsm::R0, header_slot(HEADER_STATUS));
    asm_.jump(pause_);
  }

  CompiledTarget assemble(int shared_count, int captured_count, Label start) override {
    auto words = asm_.assemble(shared_count, captured_count, entry_);
    words[HEADER_RESUME] = asm_.label_address(start);
    CompiledTarget result;
    result.target = TARGET_ESP32;
    result.header_offset = target_header_offset(TARGET_ESP32);
    result.slot_offset = target_slot_offset(TARGET_ESP32);
    result.words = std::move(words);
    for (auto& entry : locations_) {
      result.locations.push_back({ asm_.label_address(entry.label), entry.position });
    }
    return result;
  }

 private:
  void mark_location(Source::Range range) {
    auto label = asm_.new_label();
    asm_.bind(label);
    locations_.push_back({ label, range.from() });
  }

  void call_helper(Label* helper, Source::Range range) {
    if (*helper == -1) *helper = asm_.new_label();
    auto return_label = asm_.new_label();
    asm_.move_label(fsm::R2, return_label);
    asm_.jump(*helper);
    asm_.bind(return_label);
    if (range.is_valid()) mark_location(range);
  }

  void trap_overflow(Source::Range range) {
    if (overflow_ == -1) overflow_ = asm_.new_label();
    auto label = asm_.new_label();
    asm_.move_label(fsm::R2, label);
    asm_.jump(overflow_);
    asm_.bind(label);
    mark_location(range);
  }

  void emit_entry() {
    auto ended = asm_.new_label();
    asm_.bind(entry_);
    asm_.move_imm(fsm::R3, 0);
    asm_.load(fsm::R0, header_slot(HEADER_STATUS));
    asm_.jump_if_greater_equal(ended, 1);
    asm_.load(fsm::R0, header_slot(HEADER_RESUME));
    asm_.jump_register(fsm::R0);

    asm_.bind(pause_);
    asm_.store(fsm::R0, header_slot(HEADER_RESUME));
    auto halt = asm_.new_label();
    auto no_wake = asm_.new_label();
    asm_.bind(ended);
    asm_.load(fsm::R0, header_slot(HEADER_WAKE_PENDING));
    asm_.jump_if_less(no_wake, 1);
    asm_.read_bit(fsm::RTC_CNTL, fsm::RTC_CNTL_LOW_POWER_ST, fsm::RTC_CNTL_READY_FOR_WAKEUP_BIT);
    asm_.jump_if_less(halt, 1);
    asm_.store(fsm::R3, header_slot(HEADER_WAKE_PENDING));
    asm_.wake();
    asm_.bind(no_wake);
    asm_.load(fsm::R0, header_slot(HEADER_STATUS));
    asm_.jump_if_less(halt, 1);
    asm_.write_bit(fsm::RTC_CNTL, fsm::RTC_CNTL_STATE0, fsm::RTC_CNTL_ULP_TIMER_ENABLE_BIT, 0);
    asm_.bind(halt);
    asm_.halt();
  }

  void sda(int sda_idx, bool high) {
    asm_.write_bit(fsm::RTC_IO,
                   high ? fsm::RTC_GPIO_ENABLE_W1TC : fsm::RTC_GPIO_ENABLE_W1TS,
                   fsm::RTC_GPIO_SHIFT + sda_idx,
                   1);
  }

  void scl(int scl_idx, bool high) {
    asm_.write_bit(fsm::RTC_IO,
                   high ? fsm::RTC_GPIO_ENABLE_W1TC : fsm::RTC_GPIO_ENABLE_W1TS,
                   fsm::RTC_GPIO_SHIFT + scl_idx,
                   1);
  }

  void emit_i2c(Resource* r) {
    int sda_idx = rtc_gpio_index(TARGET_ESP32, r->gpio);
    int scl_idx = rtc_gpio_index(TARGET_ESP32, r->scl_gpio);
    if (r->i2c_start != -1 && r->i2c_write == -1) r->i2c_write = asm_.new_label();

    if (r->i2c_start != -1) {
      asm_.bind(r->i2c_start);
      sda(sda_idx, true);
      asm_.wait(FSM_I2C_DELAY_CYCLES);
      scl(scl_idx, true);
      asm_.wait(FSM_I2C_DELAY_CYCLES);
      sda(sda_idx, false);
      asm_.wait(FSM_I2C_DELAY_CYCLES);
      scl(scl_idx, false);
    }
    if (r->i2c_write != -1) {
      auto loop = asm_.new_label();
      auto one = asm_.new_label();
      auto clock = asm_.new_label();
      asm_.bind(r->i2c_write);
      asm_.alu_imm(fsm::LSH, fsm::R0, fsm::R0, 8);
      asm_.stage_reset();
      asm_.bind(loop);
      asm_.jump_if_greater_equal(one, 0x8000);
      sda(sda_idx, false);
      asm_.jump(clock);
      asm_.bind(one);
      sda(sda_idx, true);
      asm_.bind(clock);
      asm_.wait(FSM_I2C_DELAY_CYCLES);
      scl(scl_idx, true);
      asm_.wait(FSM_I2C_DELAY_CYCLES);
      scl(scl_idx, false);
      asm_.alu_imm(fsm::LSH, fsm::R0, fsm::R0, 1);
      asm_.stage_increment();
      asm_.jump_if_stage_less(loop, 8);
      sda(sda_idx, true);
      asm_.wait(FSM_I2C_DELAY_CYCLES);
      scl(scl_idx, true);
      asm_.wait(FSM_I2C_DELAY_CYCLES);
      asm_.read_bit(fsm::RTC_IO, fsm::RTC_GPIO_IN, fsm::RTC_GPIO_SHIFT + sda_idx);
      scl(scl_idx, false);
      asm_.move_imm(fsm::R1, 1);
      asm_.alu(fsm::SUB, fsm::R0, fsm::R1, fsm::R0);
      asm_.jump_register(fsm::R2);
    }
    if (r->i2c_read != -1) {
      auto loop = asm_.new_label();
      auto last = asm_.new_label();
      asm_.bind(r->i2c_read);
      asm_.move(fsm::R3, fsm::R0);
      asm_.move_imm(fsm::R1, 0);
      sda(sda_idx, true);
      asm_.stage_reset();
      asm_.bind(loop);
      asm_.wait(FSM_I2C_DELAY_CYCLES);
      scl(scl_idx, true);
      asm_.wait(FSM_I2C_DELAY_CYCLES);
      asm_.read_bit(fsm::RTC_IO, fsm::RTC_GPIO_IN, fsm::RTC_GPIO_SHIFT + sda_idx);
      scl(scl_idx, false);
      asm_.alu_imm(fsm::LSH, fsm::R1, fsm::R1, 1);
      asm_.alu(fsm::OR, fsm::R1, fsm::R1, fsm::R0);
      asm_.stage_increment();
      asm_.jump_if_stage_less(loop, 8);
      asm_.move(fsm::R0, fsm::R3);
      asm_.move_imm(fsm::R3, 0);
      asm_.jump_if_greater_equal(last, 1);
      sda(sda_idx, false);
      asm_.bind(last);
      asm_.wait(FSM_I2C_DELAY_CYCLES);
      scl(scl_idx, true);
      asm_.wait(FSM_I2C_DELAY_CYCLES);
      scl(scl_idx, false);
      sda(sda_idx, true);
      asm_.move(fsm::R0, fsm::R1);
      asm_.jump_register(fsm::R2);
    }
    if (r->i2c_stop != -1) {
      asm_.bind(r->i2c_stop);
      sda(sda_idx, false);
      asm_.wait(FSM_I2C_DELAY_CYCLES);
      scl(scl_idx, true);
      asm_.wait(FSM_I2C_DELAY_CYCLES);
      sda(sda_idx, true);
      asm_.wait(FSM_I2C_DELAY_CYCLES);
      asm_.jump_register(fsm::R2);
    }
  }

  fsm::Assembler asm_;
  Label add_ = -1;
  Label subtract_ = -1;
};

// ---------------------------------------------------------------------------
// RV32I Backend (ESP32-S2, ESP32-S3, ESP32-C6).

class RiscvBackend : public UlpBackend {
 public:
  explicit RiscvBackend(UlpTarget target)
      : config_(rv32::config_for(target))
      , asm_(config_) {}

  UlpTarget target() const override { return config_.target; }
  Label new_label() override { return asm_.new_label(); }
  void bind(Label label) override { asm_.bind(label); }
  Slot new_local() override { return asm_.new_local(); }

  void move(VReg dst, VReg src) override { asm_.mv(rv32::to_reg(dst), rv32::to_reg(src)); }
  void move_imm(VReg dst, int value) override {
    // Sign-extend int16 into 32-bit register.
    int32 signed16 = static_cast<int16>(value);
    asm_.li(rv32::to_reg(dst), static_cast<uint32>(signed16));
  }
  void load(VReg dst, Slot slot) override { asm_.load_slot_i16(rv32::to_reg(dst), slot); }
  void store(VReg src, Slot slot) override { asm_.store_slot_u16(rv32::to_reg(src), slot); }

  void jump(Label label) override { asm_.j(label); }

  void branch_if_bool(Label yes, Label no) override {
    asm_.bne(rv32::A0, rv32::ZERO, yes);
    asm_.j(no);
  }

  void branch_cmp_imm(CmpOp op, int value, Label yes, Label no) override {
    int32 signed16 = static_cast<int16>(value);
    if (signed16 == 0) {
      emit_branch_regs(op, rv32::A0, rv32::ZERO, yes, no);
      return;
    }
    asm_.li(rv32::T0, static_cast<uint32>(signed16));
    emit_branch_regs(op, rv32::A0, rv32::T0, yes, no);
  }

  void branch_cmp_reg(CmpOp op, Label yes, Label no) override {
    emit_branch_regs(op, rv32::A0, rv32::A1, yes, no);
  }

  void emit_add(Source::Range range) override { call_helper(&add_, range); }
  void emit_sub(Source::Range range) override { call_helper(&subtract_, range); }

  void emit_neg(Source::Range range) override {
    asm_.mv(rv32::A1, rv32::A0);
    asm_.mv(rv32::A0, rv32::ZERO);
    call_helper(&subtract_, range);
  }

  void emit_not() override { asm_.xori(rv32::A0, rv32::A0, -1); }

  void emit_abs(Source::Range range) override {
    auto done = asm_.new_label();
    asm_.bge(rv32::A0, rv32::ZERO, done);
    asm_.mv(rv32::A1, rv32::A0);
    asm_.mv(rv32::A0, rv32::ZERO);
    call_helper(&subtract_, range);
    asm_.bind(done);
  }

  void emit_and() override { asm_.and_(rv32::A0, rv32::A0, rv32::A1); }
  void emit_or() override { asm_.or_(rv32::A0, rv32::A0, rv32::A1); }
  void emit_xor() override { asm_.xor_(rv32::A0, rv32::A0, rv32::A1); }

  void emit_shl(int amount, Source::Range range) override {
    if (amount == 0) return;
    auto ok = asm_.new_label();
    asm_.slli(rv32::A0, rv32::A0, amount);
    asm_.slli(rv32::T0, rv32::A0, 16);
    asm_.srai(rv32::T0, rv32::T0, 16);
    asm_.beq(rv32::A0, rv32::T0, ok);
    trap_overflow(range);
    asm_.bind(ok);
  }

  void emit_shr(int amount) override {
    if (amount == 0) return;
    asm_.srai(rv32::A0, rv32::A0, amount);
  }

  void emit_ushr(int amount, Source::Range range) override {
    if (amount == 0) return;
    auto ok = asm_.new_label();
    asm_.bge(rv32::A0, rv32::ZERO, ok);
    trap_overflow(range);
    asm_.bind(ok);
    asm_.srli(rv32::A0, rv32::A0, amount);
  }

  void emit_pack_int16(Slot high_slot) override {
    asm_.andi(rv32::A0, rv32::A0, 0xff);
    asm_.load_slot_raw(rv32::T0, high_slot);
    asm_.slli(rv32::T0, rv32::T0, 8);
    asm_.or_(rv32::A0, rv32::A0, rv32::T0);
    asm_.slli(rv32::A0, rv32::A0, 16);
    asm_.srai(rv32::A0, rv32::A0, 16);
  }

  void emit_min_max(Slot left_slot, Slot right_slot, bool is_min) override {
    USE(right_slot);
    asm_.load_slot_i16(rv32::A1, left_slot);
    auto done = asm_.new_label();
    if (is_min) {
      asm_.bge(rv32::A1, rv32::A0, done);
    } else {
      asm_.bge(rv32::A0, rv32::A1, done);
    }
    asm_.mv(rv32::A0, rv32::A1);
    asm_.bind(done);
  }

  void emit_repeat_init(Slot limit, Slot counter) override {
    asm_.store_slot_u16(rv32::A0, limit);
    asm_.store_slot_u16(rv32::ZERO, counter);
  }

  void emit_repeat_check(Slot limit, Slot counter, Label loop, Label done,
                         Slot* iter_value_target) override {
    asm_.bind(loop);
    asm_.load_slot_i16(rv32::A1, counter);
    asm_.load_slot_i16(rv32::A2, limit);
    asm_.bge(rv32::A1, rv32::A2, done);
    if (iter_value_target != null) {
      asm_.store_slot_u16(rv32::A1, *iter_value_target);
    }
  }

  void emit_repeat_step(Slot counter, Label loop) override {
    asm_.load_slot_i16(rv32::A0, counter);
    asm_.addi(rv32::A0, rv32::A0, 1);
    asm_.store_slot_u16(rv32::A0, counter);
    asm_.j(loop);
  }

  void emit_function_prologue(Label entry, Slot return_address) override {
    asm_.bind(entry);
    // Store return address as 16-bit byte offset relative to `ram_base`, so it
    // survives `ulp.yield` in RTC/LP RAM even on C6 (`ram_base = 0x50000000`).
    pc_to_ram_offset(rv32::T0, rv32::RA);
    asm_.store_slot_u16(rv32::T0, return_address);
  }

  void emit_function_epilogue(Label end, Slot return_address) override {
    asm_.bind(end);
    asm_.load_slot_raw(rv32::T0, return_address);
    ram_offset_to_pc(rv32::T0, rv32::T0);
    asm_.jalr(rv32::ZERO, rv32::T0, 0);
  }

  void emit_call_function(Label entry) override {
    asm_.call(entry);
  }

  void emit_yield() override {
    // `jal a0, pause_` puts the resume PC into A0 and jumps to `pause_`.
    asm_.jal(rv32::A0, pause_);
  }

  void emit_wake_main() override {
    asm_.addi(rv32::T0, rv32::ZERO, 1);
    asm_.store_slot_u16(rv32::T0, header_slot(HEADER_WAKE_PENDING));
  }

  void emit_wait_us(int us) override {
    uint32 cycles = static_cast<uint32>((us * config_.cycles_per_2us + 1) / 2);
    if (cycles < 1) cycles = 1;
    emit_delay_cycles(cycles);
  }

  void emit_throw(Source::Range range) override {
    if (thrown_ == -1) thrown_ = asm_.new_label();
    asm_.call(thrown_);
    mark_location(range);
  }

  void emit_pin_get(int gpio) override {
    int index = rtc_gpio_index(config_.target, gpio);
    ASSERT(index >= 0);
    asm_.li(rv32::T0, config_.gpio_base);
    asm_.lw(rv32::A0, rv32::T0, rv32::GPIO_IN_OFF);
    int bit = config_.gpio_shift + index;
    if (bit > 0) asm_.srli(rv32::A0, rv32::A0, bit);
    asm_.andi(rv32::A0, rv32::A0, 1);
  }

  void emit_pin_set_const(int gpio, bool high) override {
    int index = rtc_gpio_index(config_.target, gpio);
    ASSERT(index >= 0);
    asm_.li(rv32::T0, config_.gpio_base);
    asm_.li(rv32::T1, 1u << (config_.gpio_shift + index));
    asm_.sw(rv32::T1, rv32::T0, high ? rv32::GPIO_OUT_W1TS_OFF : rv32::GPIO_OUT_W1TC_OFF);
  }

  void emit_pin_set_reg(int gpio) override {
    int index = rtc_gpio_index(config_.target, gpio);
    ASSERT(index >= 0);
    auto low = asm_.new_label();
    auto done = asm_.new_label();
    asm_.li(rv32::T0, config_.gpio_base);
    asm_.li(rv32::T1, 1u << (config_.gpio_shift + index));
    asm_.beq(rv32::A0, rv32::ZERO, low);
    asm_.sw(rv32::T1, rv32::T0, rv32::GPIO_OUT_W1TS_OFF);
    asm_.j(done);
    asm_.bind(low);
    asm_.sw(rv32::T1, rv32::T0, rv32::GPIO_OUT_W1TC_OFF);
    asm_.bind(done);
  }

  void emit_adc_get(int gpio) override {
    ASSERT(!config_.is_lp_core);
    int ch = adc_channel(config_.target, gpio);
    ASSERT(ch >= 0);
    // Matches ESP-IDF `ulp_riscv_adc_read_channel(ADC_UNIT_1, ch)`.
    asm_.li(rv32::T0, config_.sens_base);
    // Wait until SENS_MEAS_STATUS (bits [29:22]) == 0.
    auto wait_idle = asm_.new_label();
    asm_.li(rv32::T1, 0x3FC00000u);
    asm_.bind(wait_idle);
    asm_.lw(rv32::T2, rv32::T0, rv32::SENS_SAR_SLAVE_ADDR1_OFF);
    asm_.and_(rv32::T2, rv32::T2, rv32::T1);
    asm_.bne(rv32::T2, rv32::ZERO, wait_idle);

    // Select channel (`sar1_en_pad = 1 << ch`), ensure SW force bits (31, 18)
    // are set, clear `meas1_start_sar` (bit 17), then set `meas1_start_sar = 1`.
    asm_.lw(rv32::T2, rv32::T0, rv32::SENS_SAR_MEAS1_CTRL2_OFF);
    asm_.li(rv32::T1, ~0x7FFA0000u);
    asm_.and_(rv32::T2, rv32::T2, rv32::T1);
    uint32 sel = (1u << 31) | (1u << (19 + ch)) | (1u << 18);
    asm_.li(rv32::T1, sel);
    asm_.or_(rv32::T2, rv32::T2, rv32::T1);
    asm_.sw(rv32::T2, rv32::T0, rv32::SENS_SAR_MEAS1_CTRL2_OFF);
    asm_.li(rv32::T1, 1u << 17);
    asm_.or_(rv32::T2, rv32::T2, rv32::T1);
    asm_.sw(rv32::T2, rv32::T0, rv32::SENS_SAR_MEAS1_CTRL2_OFF);

    // Poll `meas1_done_sar` (bit 16).
    auto wait_done = asm_.new_label();
    asm_.li(rv32::T1, 1u << 16);
    asm_.bind(wait_done);
    asm_.lw(rv32::A0, rv32::T0, rv32::SENS_SAR_MEAS1_CTRL2_OFF);
    asm_.and_(rv32::T2, rv32::A0, rv32::T1);
    asm_.beq(rv32::T2, rv32::ZERO, wait_done);

    // Extract raw data (bits [15:0]). ESP32-S2 SAR ADC is 13-bit (0..8191),
    // while ESP32 and ESP32-S3 are 12-bit (0..4095); shift S2 right by 1 so
    // `ulp.Adc.get` uniformly returns 0..4095 across all targets.
    asm_.slli(rv32::A0, rv32::A0, 16);
    asm_.srli(rv32::A0, rv32::A0, config_.target == TARGET_ESP32S2 ? 17 : 16);
  }

  void emit_i2c_start(Resource* resource, bool is_read) override {
    asm_.slli(rv32::A0, rv32::A0, 1);
    if (is_read) asm_.ori(rv32::A0, rv32::A0, 1);
    if (resource->i2c_start == -1) resource->i2c_start = asm_.new_label();
    asm_.call(resource->i2c_start);
  }

  void emit_i2c_write(Resource* resource) override {
    if (resource->i2c_write == -1) resource->i2c_write = asm_.new_label();
    asm_.call(resource->i2c_write);
  }

  void emit_i2c_read(Resource* resource) override {
    if (resource->i2c_read == -1) resource->i2c_read = asm_.new_label();
    asm_.call(resource->i2c_read);
  }

  void emit_i2c_stop(Resource* resource) override {
    if (resource->i2c_stop == -1) resource->i2c_stop = asm_.new_label();
    asm_.call(resource->i2c_stop);
  }

  Label begin_program() override {
    entry_ = asm_.new_label();
    end_ = asm_.new_label();
    pause_ = asm_.new_label();
    finish_ = asm_.new_label();
    auto start = asm_.new_label();
    emit_entry();
    asm_.bind(start);
    return start;
  }

  void finish_lambda(Label end) override {
    asm_.j(end);
  }

  void emit_helpers(const std::vector<std::unique_ptr<Resource>>& resources) override {
    if (add_ != -1) {
      if (overflow_ == -1) overflow_ = asm_.new_label();
      asm_.bind(add_);
      asm_.add(rv32::A0, rv32::A0, rv32::A1);
      asm_.slli(rv32::T0, rv32::A0, 16);
      asm_.srai(rv32::T0, rv32::T0, 16);
      asm_.bne(rv32::A0, rv32::T0, overflow_);
      asm_.ret();
    }
    if (subtract_ != -1) {
      if (overflow_ == -1) overflow_ = asm_.new_label();
      asm_.bind(subtract_);
      asm_.sub(rv32::A0, rv32::A0, rv32::A1);
      asm_.slli(rv32::T0, rv32::A0, 16);
      asm_.srai(rv32::T0, rv32::T0, 16);
      asm_.bne(rv32::A0, rv32::T0, overflow_);
      asm_.ret();
    }
    for (auto& resource : resources) {
      if (resource->kind == Resource::I2C) emit_i2c(resource.get());
    }
    if (i2c_delay_ != -1) {
      auto loop = asm_.new_label();
      asm_.bind(i2c_delay_);
      asm_.csrr(rv32::A2, config_.cycle_csr);
      asm_.li(rv32::T5, static_cast<uint32>(config_.i2c_delay_cycles));
      asm_.bind(loop);
      asm_.csrr(rv32::T6, config_.cycle_csr);
      asm_.sub(rv32::T6, rv32::T6, rv32::A2);
      asm_.branch(rv32::BLTU, rv32::T6, rv32::T5, loop);
      asm_.jalr(rv32::ZERO, rv32::T0, 0);
    }
    auto fail = asm_.new_label();
    if (overflow_ != -1) {
      asm_.bind(overflow_);
      asm_.addi(rv32::A0, rv32::ZERO, STATUS_OVERFLOW);
      asm_.j(fail);
    }
    if (thrown_ != -1) {
      asm_.bind(thrown_);
      asm_.addi(rv32::A0, rv32::ZERO, STATUS_THROWN);
      asm_.j(fail);
    }
    if (overflow_ != -1 || thrown_ != -1) {
      asm_.bind(fail);
      // RA holds the PC immediately after the trapping `call`.
      pc_to_ram_offset(rv32::T0, rv32::RA);
      asm_.store_slot_u16(rv32::T0, header_slot(HEADER_ERROR_POSITION));
      asm_.addi(rv32::T0, rv32::ZERO, 1);
      asm_.store_slot_u16(rv32::T0, header_slot(HEADER_WAKE_PENDING));
      asm_.j(finish_);
    }
    asm_.bind(end_);
    asm_.addi(rv32::A0, rv32::ZERO, STATUS_ENDED);
    asm_.bind(finish_);
    asm_.store_slot_u16(rv32::A0, header_slot(HEADER_STATUS));
    // Resume address isn't used anymore.
    asm_.j(pause_);
  }

  CompiledTarget assemble(int shared_count, int captured_count, Label start) override {
    auto words = asm_.assemble(shared_count, captured_count, entry_);
    int start_byte = asm_.label_byte_offset(start);
    words[config_.header_offset + HEADER_RESUME] = static_cast<uint32>(start_byte & 0xffff);
    if (!config_.is_lp_core) {
      // Default to 1 wakeup per period (updated by `PRIMITIVE(start)` for >60s periods).
      words[config_.header_offset + RV_HEADER_TIMER_RELOAD] = 1;
      words[config_.header_offset + RV_HEADER_TIMER_COUNT] = 1;
    }
    CompiledTarget result;
    result.target = config_.target;
    result.header_offset = config_.header_offset;
    result.slot_offset = config_.slot_offset;
    result.words = std::move(words);
    for (auto& entry : locations_) {
      result.locations.push_back({ asm_.label_byte_offset(entry.label), entry.position });
    }
    return result;
  }

 private:
  void mark_location(Source::Range range) {
    auto label = asm_.new_label();
    asm_.bind(label);
    locations_.push_back({ label, range.from() });
  }

  void call_helper(Label* helper, Source::Range range) {
    if (*helper == -1) *helper = asm_.new_label();
    asm_.call(*helper);
    if (range.is_valid()) mark_location(range);
  }

  void trap_overflow(Source::Range range) {
    if (overflow_ == -1) overflow_ = asm_.new_label();
    asm_.call(overflow_);
    mark_location(range);
  }

  void pc_to_ram_offset(rv32::Reg dst, rv32::Reg pc_reg) {
    if (config_.ram_base == 0) {
      if (dst != pc_reg) asm_.mv(dst, pc_reg);
    } else {
      asm_.lui(rv32::T5, config_.ram_base);
      asm_.sub(dst, pc_reg, rv32::T5);
    }
  }

  void ram_offset_to_pc(rv32::Reg dst, rv32::Reg off_reg) {
    if (config_.ram_base == 0) {
      if (dst != off_reg) asm_.mv(dst, off_reg);
    } else {
      asm_.lui(rv32::T5, config_.ram_base);
      asm_.add(dst, off_reg, rv32::T5);
    }
  }

  void emit_branch_regs(CmpOp op, rv32::Reg left, rv32::Reg right, Label yes, Label no) {
    switch (op) {
      case CMP_EQ: asm_.beq(left, right, yes); break;
      case CMP_LT: asm_.blt(left, right, yes); break;
      case CMP_LE: asm_.bge(right, left, yes); break;
      case CMP_GT: asm_.blt(right, left, yes); break;
      case CMP_GE: asm_.bge(left, right, yes); break;
    }
    asm_.j(no);
  }

  void emit_delay_cycles(uint32 cycles) {
    // Wrap-safe unsigned busy-wait using hardware cycle counter CSR.
    auto loop = asm_.new_label();
    asm_.csrr(rv32::T0, config_.cycle_csr);
    asm_.li(rv32::T5, cycles);
    asm_.bind(loop);
    asm_.csrr(rv32::T6, config_.cycle_csr);
    asm_.sub(rv32::T6, rv32::T6, rv32::T0);
    asm_.branch(rv32::BLTU, rv32::T6, rv32::T5, loop);
  }

  void emit_i2c_delay() {
    if (i2c_delay_ == -1) i2c_delay_ = asm_.new_label();
    asm_.jal(rv32::T0, i2c_delay_);
  }

  void emit_entry() {
    auto ended = asm_.new_label();
    asm_.bind(entry_);
    // Initialize GP = ram_base + 0x800 so signed 12-bit offsets cover 0..4095.
    asm_.li(rv32::GP, config_.ram_base + 0x800u);

    if (!config_.is_lp_core) {
      // ULP-RISC-V (ESP32-S2 / ESP32-S3): rescue from monitor state.
      // Matches `ulp_riscv_rescue_from_monitor()`.
      asm_.li(rv32::T0, config_.rtc_cntl_cocpu_ctrl);
      asm_.lw(rv32::T1, rv32::T0, 0);
      asm_.li(rv32::T2, ~((1u << 25) | (1u << 22)));
      asm_.and_(rv32::T1, rv32::T1, rv32::T2);
      asm_.sw(rv32::T1, rv32::T0, 0);

      asm_.load_slot_raw(rv32::T0, header_slot(HEADER_STATUS));
      asm_.bne(rv32::T0, rv32::ZERO, ended);

      // Software wakeup prescaler for periods exceeding the 24-bit HW timer.
      auto run_program = asm_.new_label();
      asm_.load_slot_raw(rv32::T0, header_slot(RV_HEADER_TIMER_COUNT));
      asm_.addi(rv32::T0, rv32::T0, -1);
      asm_.bge(rv32::ZERO, rv32::T0, run_program);
      asm_.store_slot_u16(rv32::T0, header_slot(RV_HEADER_TIMER_COUNT));
      asm_.j(ended);

      asm_.bind(run_program);
      asm_.load_slot_raw(rv32::T0, header_slot(RV_HEADER_TIMER_RELOAD));
      asm_.store_slot_u16(rv32::T0, header_slot(RV_HEADER_TIMER_COUNT));
    } else {
      // ESP32-C6 LP-Core: clear HP SW trigger and LP timer alarm interrupt status.
      asm_.li(rv32::T0, rv32::C6_PMU_BASE);
      asm_.li(rv32::T1, rv32::C6_PMU_HP_SW_TRIGGER_INT_CLR);
      asm_.sw(rv32::T1, rv32::T0, rv32::C6_PMU_LP_INT_CLR_OFF);
      asm_.li(rv32::T0, rv32::C6_LP_TIMER_BASE);
      asm_.li(rv32::T1, rv32::C6_LP_TIMER_LP_INT_CLR);
      asm_.sw(rv32::T1, rv32::T0, rv32::C6_LP_TIMER_LP_INT_CLR_OFF);

      asm_.load_slot_raw(rv32::T0, header_slot(HEADER_STATUS));
      asm_.bne(rv32::T0, rv32::ZERO, ended);
    }

    asm_.load_slot_raw(rv32::T0, header_slot(HEADER_RESUME));
    ram_offset_to_pc(rv32::T0, rv32::T0);
    asm_.jalr(rv32::ZERO, rv32::T0, 0);

    // Pause entry: A0 holds the resume PC (from `jal a0, pause_`).
    asm_.bind(pause_);
    pc_to_ram_offset(rv32::T0, rv32::A0);
    asm_.store_slot_u16(rv32::T0, header_slot(HEADER_RESUME));

    auto halt = asm_.new_label();
    auto no_wake = asm_.new_label();
    asm_.bind(ended);
    asm_.load_slot_raw(rv32::T0, header_slot(HEADER_WAKE_PENDING));
    asm_.beq(rv32::T0, rv32::ZERO, no_wake);

    if (!config_.is_lp_core) {
      // Check RTC_CNTL_RDY_FOR_WAKEUP (bit 19) in RTC_CNTL_LOW_POWER_ST_REG.
      asm_.li(rv32::T0, config_.rtc_cntl_low_power_st);
      asm_.lw(rv32::T1, rv32::T0, 0);
      asm_.li(rv32::T2, 1u << 19);
      asm_.and_(rv32::T1, rv32::T1, rv32::T2);
      asm_.beq(rv32::T1, rv32::ZERO, halt);
      asm_.store_slot_u16(rv32::ZERO, header_slot(HEADER_WAKE_PENDING));
      // Trigger main CPU wakeup: set RTC_CNTL_SW_CPU_INT (bit 0) in RTC_CNTL_STATE0_REG.
      asm_.li(rv32::T0, config_.rtc_cntl_state0);
      asm_.lw(rv32::T1, rv32::T0, 0);
      asm_.ori(rv32::T1, rv32::T1, 1);
      asm_.sw(rv32::T1, rv32::T0, 0);
    } else {
      // Check that HP is in HP_SLEEP (not HP_ACTIVE or HP_MODEM) via PMU_CLK_STATE0_REG.
      asm_.li(rv32::T0, rv32::C6_PMU_BASE);
      asm_.lw(rv32::T1, rv32::T0, rv32::C6_PMU_CLK_STATE0_OFF);
      asm_.li(rv32::T2, rv32::C6_PMU_HP_SLEEP_STATE_MASK);
      asm_.and_(rv32::T1, rv32::T1, rv32::T2);
      asm_.li(rv32::T2, rv32::C6_PMU_HP_SLEEP_STATE_VAL);
      asm_.bne(rv32::T1, rv32::T2, halt);
      asm_.store_slot_u16(rv32::ZERO, header_slot(HEADER_WAKE_PENDING));
      // Trigger HP CPU wakeup: write PMU_LP_TRIGGER_HP (bit 30) to PMU_HP_LP_CPU_COMM_REG.
      asm_.li(rv32::T1, rv32::C6_PMU_LP_TRIGGER_HP);
      asm_.sw(rv32::T1, rv32::T0, rv32::C6_PMU_HP_LP_CPU_COMM_OFF);
    }

    asm_.bind(no_wake);
    asm_.load_slot_raw(rv32::T0, header_slot(HEADER_STATUS));
    asm_.beq(rv32::T0, rv32::ZERO, halt);

    if (!config_.is_lp_core) {
      // Program has ended and no wakeup is pending: stop ULP timer.
      asm_.li(rv32::T0, config_.rtc_cntl_ulp_cp_timer);
      asm_.lw(rv32::T1, rv32::T0, 0);
      asm_.li(rv32::T2, ~(1u << 31));
      asm_.and_(rv32::T1, rv32::T1, rv32::T2);
      asm_.sw(rv32::T1, rv32::T0, 0);

      // Halt & reset ULP-RISC-V (matches `ulp_riscv_halt()`).
      asm_.bind(halt);
      asm_.li(rv32::T0, config_.rtc_cntl_cocpu_ctrl);
      asm_.lw(rv32::T1, rv32::T0, 0);
      // Set RTC_CNTL_COCPU_SHUT_2_CLK_DIS (bits [21:14]) = 0x3F.
      asm_.li(rv32::T2, ~(0xFFu << 14));
      asm_.and_(rv32::T1, rv32::T1, rv32::T2);
      asm_.li(rv32::T2, 0x3Fu << 14);
      asm_.or_(rv32::T1, rv32::T1, rv32::T2);
      asm_.sw(rv32::T1, rv32::T0, 0);
      // Set RTC_CNTL_COCPU_DONE (bit 25) | RTC_CNTL_COCPU_SHUT_RESET_EN (bit 22).
      asm_.li(rv32::T2, (1u << 25) | (1u << 22));
      asm_.or_(rv32::T1, rv32::T1, rv32::T2);
      asm_.sw(rv32::T1, rv32::T0, 0);
      asm_.halt_loop();
    } else {
      // Program has ended and no wakeup is pending: disable LP timer target 1,
      // clear wakeup_en, and request sleep (two separate stores matching IDF).
      asm_.li(rv32::T0, rv32::C6_LP_TIMER_BASE);
      asm_.sw(rv32::ZERO, rv32::T0, rv32::C6_LP_TIMER_TAR1_HIGH_OFF);
      asm_.li(rv32::T0, rv32::C6_PMU_BASE);
      asm_.sw(rv32::ZERO, rv32::T0, rv32::C6_PMU_LP_CPU_PWR1_OFF);
      asm_.li(rv32::T1, rv32::C6_PMU_LP_CPU_SLEEP_REQ);
      asm_.sw(rv32::T1, rv32::T0, rv32::C6_PMU_LP_CPU_PWR1_OFF);
      asm_.halt_loop();

      // Re-arm LP timer target 1 (48-bit now + sleep_ticks) and request LP sleep.
      asm_.bind(halt);
      asm_.li(rv32::T0, rv32::C6_LP_TIMER_BASE);
      // Read-modify-write LP_TIMER_UPDATE_REG so bits 29..31 are preserved.
      asm_.lw(rv32::T1, rv32::T0, rv32::C6_LP_TIMER_UPDATE_OFF);
      asm_.li(rv32::T2, rv32::C6_LP_TIMER_UPDATE);
      asm_.or_(rv32::T1, rv32::T1, rv32::T2);
      asm_.sw(rv32::T1, rv32::T0, rv32::C6_LP_TIMER_UPDATE_OFF);
      asm_.lw(rv32::T1, rv32::T0, rv32::C6_LP_TIMER_MAIN_BUF0_LOW_OFF);
      asm_.lw(rv32::T2, rv32::T0, rv32::C6_LP_TIMER_MAIN_BUF0_HIGH_OFF);
      asm_.load_slot_raw(rv32::T3, header_slot(C6_HEADER_SLEEP_TICKS_LOW));
      asm_.load_slot_raw(rv32::T4, header_slot(C6_HEADER_SLEEP_TICKS_HIGH));
      asm_.add(rv32::T5, rv32::T1, rv32::T3);       // target_lo
      asm_.sltu(rv32::T6, rv32::T5, rv32::T1);      // carry
      asm_.add(rv32::T2, rv32::T2, rv32::T4);
      asm_.add(rv32::T2, rv32::T2, rv32::T6);       // target_hi
      asm_.slli(rv32::T2, rv32::T2, 16);
      asm_.srli(rv32::T2, rv32::T2, 16);            // mask to 16 bits
      asm_.li(rv32::T1, rv32::C6_LP_TIMER_LP_INT_CLR);
      asm_.sw(rv32::T1, rv32::T0, rv32::C6_LP_TIMER_LP_INT_CLR_OFF);
      asm_.sw(rv32::T2, rv32::T0, rv32::C6_LP_TIMER_TAR1_HIGH_OFF);
      asm_.sw(rv32::T5, rv32::T0, rv32::C6_LP_TIMER_TAR1_LOW_OFF);
      asm_.li(rv32::T1, rv32::C6_LP_TIMER_TAR_EN1);
      asm_.or_(rv32::T2, rv32::T2, rv32::T1);
      asm_.sw(rv32::T2, rv32::T0, rv32::C6_LP_TIMER_TAR1_HIGH_OFF);

      // Program wakeup_en first, then request sleep (matching IDF lp_core_utils.c).
      asm_.li(rv32::T0, rv32::C6_PMU_BASE);
      asm_.li(rv32::T1, rv32::C6_PMU_LP_CPU_WAKEUP_LP_TIMER);
      asm_.sw(rv32::T1, rv32::T0, rv32::C6_PMU_LP_CPU_PWR1_OFF);
      asm_.li(rv32::T1, rv32::C6_PMU_LP_CPU_SLEEP_REQ | rv32::C6_PMU_LP_CPU_WAKEUP_LP_TIMER);
      asm_.sw(rv32::T1, rv32::T0, rv32::C6_PMU_LP_CPU_PWR1_OFF);
      asm_.halt_loop();
    }
  }

  void drive_i2c_line(int pin_idx, bool high) {
    // Assumes T4 holds `config_.gpio_base`.
    asm_.li(rv32::T5, 1u << (config_.gpio_shift + pin_idx));
    asm_.sw(rv32::T5, rv32::T4, high ? rv32::GPIO_ENABLE_W1TC_OFF : rv32::GPIO_ENABLE_W1TS_OFF);
  }

  void emit_i2c(Resource* r) {
    int sda_idx = rtc_gpio_index(config_.target, r->gpio);
    int scl_idx = rtc_gpio_index(config_.target, r->scl_gpio);
    ASSERT(sda_idx >= 0 && scl_idx >= 0);
    if (r->i2c_start != -1 && r->i2c_write == -1) r->i2c_write = asm_.new_label();

    if (r->i2c_start != -1) {
      asm_.bind(r->i2c_start);
      asm_.li(rv32::T4, config_.gpio_base);
      drive_i2c_line(sda_idx, true);
      emit_i2c_delay();
      drive_i2c_line(scl_idx, true);
      emit_i2c_delay();
      drive_i2c_line(sda_idx, false);
      emit_i2c_delay();
      drive_i2c_line(scl_idx, false);
      // Fall through into i2c_write.
    }
    if (r->i2c_write != -1) {
      auto loop = asm_.new_label();
      auto one = asm_.new_label();
      auto clock = asm_.new_label();
      asm_.bind(r->i2c_write);
      asm_.li(rv32::T4, config_.gpio_base);
      asm_.slli(rv32::T2, rv32::A0, 24);
      asm_.addi(rv32::T1, rv32::ZERO, 8);
      asm_.bind(loop);
      asm_.blt(rv32::T2, rv32::ZERO, one);
      drive_i2c_line(sda_idx, false);
      asm_.j(clock);
      asm_.bind(one);
      drive_i2c_line(sda_idx, true);
      asm_.bind(clock);
      emit_i2c_delay();
      drive_i2c_line(scl_idx, true);
      emit_i2c_delay();
      drive_i2c_line(scl_idx, false);
      asm_.slli(rv32::T2, rv32::T2, 1);
      asm_.addi(rv32::T1, rv32::T1, -1);
      asm_.bne(rv32::T1, rv32::ZERO, loop);
      drive_i2c_line(sda_idx, true);
      emit_i2c_delay();
      drive_i2c_line(scl_idx, true);
      emit_i2c_delay();
      asm_.lw(rv32::A0, rv32::T4, rv32::GPIO_IN_OFF);
      int sda_bit = config_.gpio_shift + sda_idx;
      if (sda_bit > 0) asm_.srli(rv32::A0, rv32::A0, sda_bit);
      asm_.andi(rv32::A0, rv32::A0, 1);
      drive_i2c_line(scl_idx, false);
      // An acknowledge is a 0.
      asm_.xori(rv32::A0, rv32::A0, 1);
      asm_.ret();
    }
    if (r->i2c_read != -1) {
      auto loop = asm_.new_label();
      auto last = asm_.new_label();
      asm_.bind(r->i2c_read);
      asm_.li(rv32::T4, config_.gpio_base);
      asm_.mv(rv32::T3, rv32::A0);  // T3 = is_last
      asm_.mv(rv32::T2, rv32::ZERO);
      asm_.addi(rv32::T1, rv32::ZERO, 8);
      drive_i2c_line(sda_idx, true);
      asm_.bind(loop);
      emit_i2c_delay();
      drive_i2c_line(scl_idx, true);
      emit_i2c_delay();
      asm_.lw(rv32::A0, rv32::T4, rv32::GPIO_IN_OFF);
      int sda_bit = config_.gpio_shift + sda_idx;
      if (sda_bit > 0) asm_.srli(rv32::A0, rv32::A0, sda_bit);
      asm_.andi(rv32::A0, rv32::A0, 1);
      drive_i2c_line(scl_idx, false);
      asm_.slli(rv32::T2, rv32::T2, 1);
      asm_.or_(rv32::T2, rv32::T2, rv32::A0);
      asm_.addi(rv32::T1, rv32::T1, -1);
      asm_.bne(rv32::T1, rv32::ZERO, loop);
      asm_.bne(rv32::T3, rv32::ZERO, last);
      drive_i2c_line(sda_idx, false);
      asm_.bind(last);
      emit_i2c_delay();
      drive_i2c_line(scl_idx, true);
      emit_i2c_delay();
      drive_i2c_line(scl_idx, false);
      drive_i2c_line(sda_idx, true);
      asm_.mv(rv32::A0, rv32::T2);
      asm_.ret();
    }
    if (r->i2c_stop != -1) {
      asm_.bind(r->i2c_stop);
      asm_.li(rv32::T4, config_.gpio_base);
      drive_i2c_line(sda_idx, false);
      emit_i2c_delay();
      drive_i2c_line(scl_idx, true);
      emit_i2c_delay();
      drive_i2c_line(sda_idx, true);
      emit_i2c_delay();
      asm_.ret();
    }
  }

  rv32::TargetConfig config_;
  rv32::Assembler asm_;
  Label add_ = -1;
  Label subtract_ = -1;
  Label i2c_delay_ = -1;
};

// ---------------------------------------------------------------------------
// Frontend Compiler (Chip-Independent IR Validation & Backend-Driven Codegen).

/// Compiles a single lambda for all compatible ULP targets.
///
/// Once an error has been reported, compilation continues with dummy values
/// and the result is discarded.
class UlpCompiler {
 public:
  UlpCompiler(ir::Lambda* lambda,
              bool is_spawn,
              const UlpLibrary& library,
              SourceManager* source_manager,
              Diagnostics* diagnostics,
              const std::unordered_map<ir::Local*, ir::Expression*>& local_definitions)
      : lambda_(lambda)
      , is_spawn_(is_spawn)
      , library_(library)
      , source_manager_(source_manager)
      , diagnostics_(diagnostics)
      , local_definitions_(local_definitions) {}

  /// Returns an expression that creates the multi-target image of the program.
  /// Returns null if there was an error.
  ir::Expression* compile();

 private:
  struct Variable {
    Kind kind;
    Slot slot;
    Resource* resource;
    ir::Code* block;
  };

  struct Function {
    ir::Method* method;
    Label entry;
    Slot return_address;
    std::vector<Slot> parameters;
    Kind return_kind;
    std::unordered_set<Function*> callees;
    enum { UNVISITED, ACTIVE, DONE } state = UNVISITED;
  };

  struct Frame {
    enum FrameKind {
      LAMBDA,
      FUNCTION,
      BLOCK,
    };
    FrameKind kind;
    Label end;
    Kind return_kind;
  };

  struct CapturedLocal {
    ir::Local* local;
    Kind kind;
  };

  struct Loop {
    Label break_label;
    Label continue_label;
  };

  // Compiles `lambda_` once using `backend`.
  bool compile_with_backend(UlpBackend* backend, CompiledTarget* out_target);

  // Error handling.
  void error(Source::Range range, const char* format, ...);
  bool check_kind(Source::Range range, Kind expected, Kind actual);

  // Compile-time evaluation.
  bool try_constant(ir::Expression* expression, ConstantValue* result);
  ir::Expression* global_value(ir::Global* global);
  Resource* try_resource(ir::Expression* expression);
  Resource* resource_for(ir::Global* global);
  Resource* pin_resource_for(ir::Global* global, ir::CallStatic* call);
  bool claim_gpio(int gpio, Source::Range range);
  bool check_final(ir::Global* global);
  ir::Expression* constructor_argument(ir::CallStatic* call, const char* name);
  bool constant_argument(ir::CallStatic* call,
                         const char* name,
                         Kind kind,
                         int64 default_value,
                         int64* result);
  int check_int16(Source::Range range, int64 value);

  // Code generation for expressions. Result is in VREG_0.
  Kind visit_for_value(ir::Expression* node);
  void visit_for_int(ir::Expression* node);
  void visit_for_effect(ir::Expression* node);
  void visit_for_control(ir::Expression* node, Label yes, Label no);

  Kind visit(ir::Expression* node, bool for_effect);
  Kind visit_sequence(ir::Sequence* node, bool for_effect);
  Kind visit_if(ir::If* node, bool for_effect);
  void visit_while(ir::While* node);
  void visit_return(ir::Return* node);
  Kind visit_define(ir::AssignmentDefine* node);
  Kind visit_assignment(ir::AssignmentLocal* node);
  Kind visit_reference_local(ir::ReferenceLocal* node);
  Kind visit_typecheck(ir::Typecheck* node, bool for_effect);
  Kind visit_call_static(ir::CallStatic* node);
  Kind visit_call_virtual(ir::CallVirtual* node, bool for_effect);
  Kind visit_resource_call(ir::CallVirtual* node, Resource* resource);
  Kind visit_repeat(ir::CallVirtual* node);
  void visit_min_max(ir::CallStatic* node, bool is_min);
  void visit_wait(ir::CallStatic* node);
  Kind control_to_value(ir::Expression* node);

  bool is_simple(ir::Expression* node);
  Kind load_simple(ir::Expression* node, VReg reg);
  void visit_operands(ir::Expression* left, ir::Expression* right, Kind* left_kind, Kind* right_kind);

  bool visit_comparison(ir::CallVirtual* node, Label yes, Label no);
  void visit_shift(ir::CallVirtual* node, const std::string& op);

  Variable* variable_for(ir::Local* local, Source::Range range);
  bool kind_from_type(ir::Type type, Kind* kind);
  bool infer_captured_kind(ir::Local* local, Kind* kind, int depth = 0);
  Function* function_for(ir::Method* method, Source::Range range);
  void compile_function(Function* function);
  bool check_recursion(Function* function);

  ir::Expression* build_image(const std::vector<CompiledTarget>& targets,
                              const std::vector<UlpTarget>& oversized);
  ir::Expression* call_library(const char* name, const std::vector<ir::Expression*>& arguments);

  ir::Lambda* lambda_;
  bool is_spawn_;
  const UlpLibrary& library_;
  SourceManager* source_manager_;
  Diagnostics* diagnostics_;
  const std::unordered_map<ir::Local*, ir::Expression*>& local_definitions_;
  bool has_error_ = false;
  uint32 compatible_targets_ = ALL_TARGETS_MASK;

  UlpBackend* backend_ = null;
  std::unordered_map<ir::Local*, Variable> variables_;
  std::vector<CapturedLocal> captured_;
  std::vector<std::unique_ptr<Resource>> resources_;
  std::unordered_set<int> used_gpios_;
  int shared_count_ = 0;
  std::unordered_set<ir::Global*> active_globals_;
  std::unordered_map<ir::Local*, ir::Expression*> global_temporaries_;
  std::unordered_map<ir::Method*, Function*> functions_;
  std::vector<std::unique_ptr<Function>> function_queue_;
  Function* current_function_ = null;
  std::vector<Frame> frames_;
  std::vector<Loop> loops_;
};

void UlpCompiler::error(Source::Range range, const char* format, ...) {
  if (has_error_) return;
  has_error_ = true;
  va_list arguments;
  va_start(arguments, format);
  diagnostics_->report_error(range, format, arguments);
  va_end(arguments);
}

bool UlpCompiler::check_kind(Source::Range range, Kind expected, Kind actual) {
  if (expected == actual) return true;
  error(range, "ULP code: expected %s, but got %s", kind_name(expected), kind_name(actual));
  return false;
}

int UlpCompiler::check_int16(Source::Range range, int64 value) {
  if (value < -0x8000 || value > 0x7fff) {
    error(range, "ULP code: integers must be in the range -32768 to 32767");
    return 0;
  }
  return static_cast<int>(value);
}

ir::Expression* UlpCompiler::global_value(ir::Global* global) {
  auto body = global->body();
  while (body != null) {
    if (body->is_Sequence()) {
      auto expressions = body->as_Sequence()->expressions();
      if (expressions.is_empty()) return null;
      for (int i = 0; i < expressions.length() - 1; i++) {
        if (!expressions[i]->is_AssignmentDefine()) return null;
        auto definition = expressions[i]->as_AssignmentDefine();
        if (!definition->local()->is_effectively_final()) return null;
        global_temporaries_[definition->local()] = definition->right();
      }
      body = expressions.last();
    } else if (body->is_Return()) {
      body = body->as_Return()->value();
    } else if (body->is_Typecheck() && body->as_Typecheck()->is_as_check()) {
      body = body->as_Typecheck()->expression();
    } else {
      return body;
    }
  }
  return null;
}

bool UlpCompiler::try_constant(ir::Expression* node, ConstantValue* result) {
  if (node->is_LiteralInteger()) {
    *result = { INT, node->as_LiteralInteger()->value() };
    return true;
  }
  if (node->is_LiteralBoolean()) {
    *result = { BOOL, node->as_LiteralBoolean()->value() ? 1 : 0 };
    return true;
  }
  if (node->is_ReferenceGlobal()) {
    auto global = node->as_ReferenceGlobal()->target();
    if (!global->is_final() && !global->is_effectively_final()) return false;
    if (active_globals_.count(global) != 0) return false;
    auto value = global_value(global);
    if (value == null) return false;
    active_globals_.insert(global);
    bool success = try_constant(value, result);
    active_globals_.erase(global);
    return success;
  }
  if (node->is_ReferenceLocal()) {
    auto probe = global_temporaries_.find(node->as_ReferenceLocal()->target());
    return probe != global_temporaries_.end() && try_constant(probe->second, result);
  }
  if (!node->is_CallVirtual()) return false;

  auto call = node->as_CallVirtual();
  if (call->shape().is_setter() || call->shape().total_block_count() != 0) return false;
  std::string op = call->selector().c_str();
  auto arguments = call->arguments();
  ConstantValue left;
  static const std::unordered_set<std::string> operators = {
    "+", "-", "*", "/", "%", "&", "|", "^", "~", "<<", ">>",
  };
  if (operators.count(op) == 0) return false;
  if (!try_constant(call->receiver(), &left) || left.kind != INT) return false;
  if (arguments.length() == 0) {
    if (op == "-") {
      *result = { INT, static_cast<int64>(-static_cast<uint64>(left.value)) };
      return true;
    }
    if (op == "~") {
      *result = { INT, ~left.value };
      return true;
    }
    return false;
  }
  ConstantValue right;
  if (arguments.length() != 1 || !try_constant(arguments[0], &right) || right.kind != INT) return false;
  uint64 unsigned_left = static_cast<uint64>(left.value);
  uint64 unsigned_right = static_cast<uint64>(right.value);
  uint64 value;
  if (op == "+") {
    value = unsigned_left + unsigned_right;
  } else if (op == "-") {
    value = unsigned_left - unsigned_right;
  } else if (op == "*") {
    value = unsigned_left * unsigned_right;
  } else if (op == "/" || op == "%") {
    if (right.value == 0 ||
        (left.value == std::numeric_limits<int64>::min() && right.value == -1)) {
      return false;
    }
    value = op == "/" ? left.value / right.value : left.value % right.value;
  } else if (op == "&") {
    value = unsigned_left & unsigned_right;
  } else if (op == "|") {
    value = unsigned_left | unsigned_right;
  } else if (op == "^") {
    value = unsigned_left ^ unsigned_right;
  } else if (op == "<<") {
    if (right.value < 0 || right.value > 63) return false;
    value = unsigned_left << right.value;
  } else if (op == ">>") {
    if (right.value < 0 || right.value > 63) return false;
    value = left.value >> right.value;
  } else {
    return false;
  }
  *result = { INT, static_cast<int64>(value) };
  return true;
}

ir::Expression* UlpCompiler::constructor_argument(ir::CallStatic* call, const char* name) {
  auto parameters = call->target()->target()->parameters();
  auto arguments = call->arguments();
  int offset = call->is_CallConstructor() ? 1 : 0;
  if (parameters.length() != arguments.length() + offset) return null;
  for (int i = 0; i < arguments.length(); i++) {
    if (strcmp(parameters[i + offset]->name().c_str(), name) != 0) continue;
    return arguments[i]->is_LiteralNull() ? null : arguments[i];
  }
  return null;
}

bool UlpCompiler::constant_argument(ir::CallStatic* call,
                                    const char* name,
                                    Kind kind,
                                    int64 default_value,
                                    int64* result) {
  *result = default_value;
  auto argument = constructor_argument(call, name);
  if (argument == null) return true;
  ConstantValue constant;
  if (!try_constant(argument, &constant) || constant.kind != kind) {
    error(argument->range(), "ULP code: the argument '%s' must be a constant", name);
    return false;
  }
  *result = constant.value;
  return true;
}

bool UlpCompiler::check_final(ir::Global* global) {
  if (global->is_final() || global->is_effectively_final()) return true;
  error(global->range(), "ULP code: the global '%s' must be final", global->name().c_str());
  return false;
}

bool UlpCompiler::claim_gpio(int gpio, Source::Range range) {
  if (!used_gpios_.insert(gpio).second) {
    error(range, "ULP code: pin %d is used by more than one resource", gpio);
    return false;
  }
  return true;
}

Resource* UlpCompiler::pin_resource_for(ir::Global* global, ir::CallStatic* call) {
  auto method = call->target()->target();
  if (!method->is_factory() || method->holder() == null) return null;
  if (strcmp(method->holder()->name().c_str(), "Pin") != 0) return null;
  if (!library_.is_in_sdk_file(method->holder()->range(), "gpio/gpio.toit")) return null;
  std::string name = method->name().c_str();
  if (method->name() != Symbols::constructor && name != "in" && name != "out") return null;
  auto parameters = method->parameters();
  if (parameters.is_empty() || strcmp(parameters[0]->name().c_str(), "num") != 0) return null;
  if (!check_final(global)) return null;

  int64 num, input, output, pull_up, pull_down, open_drain;
  if (!constant_argument(call, "num", INT, -1, &num)) return null;
  if (!constant_argument(call, "input", BOOL, name == "in" ? 1 : 0, &input)) return null;
  if (!constant_argument(call, "output", BOOL, name == "out" ? 1 : 0, &output)) return null;
  if (!constant_argument(call, "pull-up", BOOL, 0, &pull_up)) return null;
  if (!constant_argument(call, "pull-down", BOOL, 0, &pull_down)) return null;
  if (!constant_argument(call, "open-drain", BOOL, 0, &open_drain)) return null;
  if (input == 0 && output == 0) {
    error(call->range(), "ULP code: the pin must be opened with '--input' or '--output'");
    return null;
  }

  uint32 pin_exists_mask = 0;
  uint32 pin_valid_mask = 0;
  bool rejected_for_output = false;
  bool rejected_for_pull = false;
  for (int t = 0; t < TARGET_COUNT; t++) {
    auto target = static_cast<UlpTarget>(t);
    if (rtc_gpio_index(target, num) < 0) continue;
    pin_exists_mask |= (1u << t);
    if (is_input_only_pin(target, num) && output != 0) {
      rejected_for_output = true;
      continue;
    }
    if (is_input_only_pin(target, num) && (pull_up != 0 || pull_down != 0)) {
      rejected_for_pull = true;
      continue;
    }
    pin_valid_mask |= (1u << t);
  }
  if (pin_exists_mask == 0) {
    error(call->range(), "ULP code: pin %d can't be used by the ULP", static_cast<int>(num));
    return null;
  }
  if (pin_valid_mask == 0) {
    if (rejected_for_output) {
      error(call->range(), "ULP code: pin %d can't be used as output", static_cast<int>(num));
    } else if (rejected_for_pull) {
      error(call->range(), "ULP code: pin %d doesn't have pull resistors", static_cast<int>(num));
    }
    return null;
  }
  if ((compatible_targets_ & pin_valid_mask) == 0) {
    error(call->range(),
          "ULP code: pin %d can't be used by the ULP together with the other pins",
          static_cast<int>(num));
    return null;
  }
  compatible_targets_ &= pin_valid_mask;
  if (!claim_gpio(static_cast<int>(num), call->range())) return null;

  std::unique_ptr<Resource> resource(new Resource());
  resource->kind = Resource::PIN;
  resource->global = global;
  resource->is_input = input != 0;
  resource->is_output = output != 0;
  resource->gpio = static_cast<int>(num);
  resource->pin_flags = (input != 0 ? 1 : 0) | (output != 0 ? 2 : 0) | (pull_up != 0 ? 4 : 0) |
      (pull_down != 0 ? 8 : 0) | (open_drain != 0 ? 16 : 0);
  auto result = resource.get();
  resources_.push_back(std::move(resource));
  return result;
}

Resource* UlpCompiler::resource_for(ir::Global* global) {
  for (auto& resource : resources_) {
    if (resource->global == global) return resource.get();
  }
  auto value = global_value(global);
  if (value == null) return null;
  if (value->is_ReferenceGlobal()) {
    auto target = value->as_ReferenceGlobal()->target();
    if (active_globals_.count(global) != 0) return null;
    active_globals_.insert(global);
    auto result = resource_for(target);
    active_globals_.erase(global);
    return result;
  }
  if (value->is_CallStatic() && !value->is_CallConstructor()) {
    return pin_resource_for(global, value->as_CallStatic());
  }
  if (!value->is_CallConstructor()) return null;
  auto call = value->as_CallConstructor();
  if (!library_.contains(call->klass()->range())) return null;
  if (!check_final(global)) return null;

  std::unique_ptr<Resource> resource(new Resource());
  resource->global = global;
  std::string class_name = call->klass()->name().c_str();
  int64 num;
  if (class_name == "Shared") {
    resource->kind = Resource::SHARED;
    resource->slot = { Slot::SHARED, shared_count_++ };
  } else if (class_name == "Adc") {
    resource->kind = Resource::ADC;
    if (!constant_argument(call, "num", INT, -1, &num)) return null;
    uint32 valid_mask = 0;
    for (int t = 0; t < TARGET_COUNT; t++) {
      if (adc_channel(static_cast<UlpTarget>(t), num) >= 0) valid_mask |= (1u << t);
    }
    if (valid_mask == 0) {
      error(call->range(),
            "ULP code: pin %d can't be used as analog input by the ULP",
            static_cast<int>(num));
      return null;
    }
    if ((compatible_targets_ & valid_mask) == 0) {
      error(call->range(),
            "ULP code: pin %d can't be used as analog input together with the other pins",
            static_cast<int>(num));
      return null;
    }
    compatible_targets_ &= valid_mask;
    if (!claim_gpio(static_cast<int>(num), call->range())) return null;
    resource->gpio = static_cast<int>(num);
  } else if (class_name == "I2c") {
    resource->kind = Resource::I2C;
    int64 scl;
    if (!constant_argument(call, "sda", INT, -1, &num)) return null;
    if (!constant_argument(call, "scl", INT, -1, &scl)) return null;
    uint32 valid_mask = 0;
    if (num != scl) {
      for (int t = 0; t < TARGET_COUNT; t++) {
        auto target = static_cast<UlpTarget>(t);
        if (rtc_gpio_index(target, num) >= 0 && rtc_gpio_index(target, scl) >= 0 &&
            !is_input_only_pin(target, num) && !is_input_only_pin(target, scl)) {
          valid_mask |= (1u << t);
        }
      }
    }
    if (valid_mask == 0) {
      error(call->range(), "ULP code: these pins can't be used for I2C by the ULP");
      return null;
    }
    if ((compatible_targets_ & valid_mask) == 0) {
      error(call->range(),
            "ULP code: these I2C pins can't be used together with the other pins");
      return null;
    }
    compatible_targets_ &= valid_mask;
    if (!claim_gpio(static_cast<int>(num), call->range())) return null;
    if (!claim_gpio(static_cast<int>(scl), call->range())) return null;
    resource->gpio = static_cast<int>(num);
    resource->scl_gpio = static_cast<int>(scl);
  } else {
    return null;
  }
  auto result = resource.get();
  resources_.push_back(std::move(resource));
  return result;
}

Resource* UlpCompiler::try_resource(ir::Expression* node) {
  if (node->is_ReferenceGlobal()) return resource_for(node->as_ReferenceGlobal()->target());
  if (node->is_ReferenceLocal()) {
    auto probe = variables_.find(node->as_ReferenceLocal()->target());
    if (probe != variables_.end() && probe->second.kind == OBJECT) return probe->second.resource;
  }
  return null;
}

bool UlpCompiler::kind_from_type(ir::Type type, Kind* kind) {
  if (!type.is_valid() || !type.is_class() || type.is_nullable()) return false;
  std::string name = type.klass()->name().c_str();
  if (!library_.is_in_sdk_file(type.klass()->range(), "core/numbers.toit") &&
      !library_.is_in_sdk_file(type.klass()->range(), "core/objects.toit")) {
    return false;
  }
  if (name == "int") {
    *kind = INT;
    return true;
  }
  if (name == "bool" || name == "True" || name == "False") {
    *kind = BOOL;
    return true;
  }
  return false;
}

bool UlpCompiler::infer_captured_kind(ir::Local* local, Kind* kind, int depth) {
  if (kind_from_type(local->type(), kind)) return true;
  if (!local->type().is_any()) return false;
  if (depth > 8) return false;
  auto probe = local_definitions_.find(local);
  if (probe == local_definitions_.end()) return false;
  auto init = probe->second;
  if (init->is_LiteralInteger()) {
    *kind = INT;
    return true;
  }
  if (init->is_LiteralBoolean()) {
    *kind = BOOL;
    return true;
  }
  if (init->is_Typecheck()) {
    if (!init->as_Typecheck()->is_as_check()) {
      *kind = BOOL;
      return true;
    }
    return kind_from_type(init->as_Typecheck()->type(), kind);
  }
  if (init->is_ReferenceLocal()) {
    return infer_captured_kind(init->as_ReferenceLocal()->target(), kind, depth + 1);
  }
  if (init->is_CallStatic()) {
    return kind_from_type(init->as_CallStatic()->target()->target()->return_type(), kind);
  }
  ConstantValue constant;
  if (try_constant(init, &constant)) {
    *kind = constant.kind;
    return true;
  }
  return false;
}

UlpCompiler::Variable* UlpCompiler::variable_for(ir::Local* local, Source::Range range) {
  auto probe = variables_.find(local);
  if (probe == variables_.end()) {
    error(range, "ULP code: the variable '%s' can't be used here", local->name().c_str());
    return null;
  }
  return &probe->second;
}

// ---------------------------------------------------------------------------
// Expressions.

Kind UlpCompiler::visit_for_value(ir::Expression* node) {
  Kind kind = visit(node, false);
  if (kind == NONE) {
    error(node->range(), "ULP code: this expression doesn't have a value");
    return INT;
  }
  if (kind == OBJECT) {
    error(node->range(), "ULP code: objects can't be used as values");
    return INT;
  }
  return kind;
}

void UlpCompiler::visit_for_int(ir::Expression* node) {
  check_kind(node->range(), INT, visit_for_value(node));
}

void UlpCompiler::visit_for_effect(ir::Expression* node) { visit(node, true); }

bool UlpCompiler::is_simple(ir::Expression* node) {
  ConstantValue constant;
  if (try_constant(node, &constant)) return true;
  if (node->is_ReferenceLocal()) {
    return !node->as_ReferenceLocal()->is_block() && try_resource(node) == null;
  }
  if (node->is_CallVirtual()) {
    auto call = node->as_CallVirtual();
    if (call->shape().is_setter() || strcmp(call->selector().c_str(), "value") != 0) return false;
    auto resource = try_resource(call->receiver());
    return resource != null && resource->kind == Resource::SHARED;
  }
  return false;
}

Kind UlpCompiler::load_simple(ir::Expression* node, VReg reg) {
  ConstantValue constant;
  if (try_constant(node, &constant)) {
    backend_->move_imm(reg, check_int16(node->range(), constant.value));
    return constant.kind;
  }
  if (node->is_ReferenceLocal()) {
    auto variable = variable_for(node->as_ReferenceLocal()->target(), node->range());
    if (variable == null) return INT;
    backend_->load(reg, variable->slot);
    return variable->kind;
  }
  backend_->load(reg, try_resource(node->as_CallVirtual()->receiver())->slot);
  return INT;
}

void UlpCompiler::visit_operands(ir::Expression* left,
                                 ir::Expression* right,
                                 Kind* left_kind,
                                 Kind* right_kind) {
  *left_kind = visit_for_value(left);
  if (is_simple(right)) {
    *right_kind = load_simple(right, VREG_1);
    return;
  }
  auto temporary = backend_->new_local();
  backend_->store(VREG_0, temporary);
  *right_kind = visit_for_value(right);
  backend_->move(VREG_1, VREG_0);
  backend_->load(VREG_0, temporary);
}

Kind UlpCompiler::control_to_value(ir::Expression* node) {
  auto yes = backend_->new_label();
  auto no = backend_->new_label();
  auto done = backend_->new_label();
  visit_for_control(node, yes, no);
  backend_->bind(yes);
  backend_->move_imm(VREG_0, 1);
  backend_->jump(done);
  backend_->bind(no);
  backend_->move_imm(VREG_0, 0);
  backend_->bind(done);
  return BOOL;
}

void UlpCompiler::visit_for_control(ir::Expression* node, Label yes, Label no) {
  if (has_error_) return;
  if (node->is_Not()) {
    visit_for_control(node->as_Not()->value(), no, yes);
    return;
  }
  if (node->is_LogicalBinary()) {
    auto binary = node->as_LogicalBinary();
    auto maybe = backend_->new_label();
    if (binary->op() == ir::LogicalBinary::AND) {
      visit_for_control(binary->left(), maybe, no);
    } else {
      visit_for_control(binary->left(), yes, maybe);
    }
    backend_->bind(maybe);
    visit_for_control(binary->right(), yes, no);
    return;
  }
  if (node->is_CallVirtual() && visit_comparison(node->as_CallVirtual(), yes, no)) return;
  ConstantValue constant;
  if (try_constant(node, &constant)) {
    if (constant.kind != BOOL) {
      error(node->range(), "ULP code: conditions must be booleans");
      return;
    }
    backend_->jump(constant.value != 0 ? yes : no);
    return;
  }
  Kind kind = visit_for_value(node);
  if (kind != BOOL) {
    error(node->range(), "ULP code: conditions must be booleans");
    return;
  }
  backend_->branch_if_bool(yes, no);
}

bool UlpCompiler::visit_comparison(ir::CallVirtual* node, Label yes, Label no) {
  std::string op_str = node->selector().c_str();
  CmpOp op;
  if (op_str == "==") op = CMP_EQ;
  else if (op_str == "<") op = CMP_LT;
  else if (op_str == "<=") op = CMP_LE;
  else if (op_str == ">") op = CMP_GT;
  else if (op_str == ">=") op = CMP_GE;
  else return false;
  if (node->arguments().length() != 1) return false;

  auto left = node->receiver();
  auto right = node->arguments()[0];
  if (right->is_LiteralNull() || left->is_LiteralNull()) {
    error(node->range(), "ULP code: 'null' isn't supported");
    return true;
  }

  ConstantValue constant;
  if (try_constant(right, &constant)) {
    Kind left_kind = visit_for_value(left);
    if (!check_kind(right->range(), left_kind, constant.kind)) return true;
    int value = check_int16(right->range(), constant.value);
    if (op != CMP_EQ && !check_kind(left->range(), INT, left_kind)) return true;
    backend_->branch_cmp_imm(op, value, yes, no);
    return true;
  }

  Kind left_kind, right_kind;
  visit_operands(left, right, &left_kind, &right_kind);
  if (!check_kind(right->range(), left_kind, right_kind)) return true;
  if (op != CMP_EQ && !check_kind(left->range(), INT, left_kind)) return true;
  backend_->branch_cmp_reg(op, yes, no);
  return true;
}

void UlpCompiler::visit_shift(ir::CallVirtual* node, const std::string& op) {
  auto amount_node = node->arguments()[0];
  visit_for_int(node->receiver());
  ConstantValue constant;
  if (!try_constant(amount_node, &constant) || constant.kind != INT) {
    error(amount_node->range(), "ULP code: the shift amount must be a constant");
    return;
  }
  if (constant.value < 0 || constant.value > 15) {
    error(amount_node->range(), "ULP code: the shift amount must be in the range 0 to 15");
    return;
  }
  int amount = static_cast<int>(constant.value);
  if (op == "<<") backend_->emit_shl(amount, node->range());
  else if (op == ">>") backend_->emit_shr(amount);
  else backend_->emit_ushr(amount, node->range());
}

Kind UlpCompiler::visit_call_virtual(ir::CallVirtual* node, bool for_effect) {
  auto resource = try_resource(node->receiver());
  if (has_error_) return INT;
  if (resource != null) return visit_resource_call(node, resource);

  std::string op = node->selector().c_str();
  auto arguments = node->arguments();
  if (op == "repeat" && node->shape().total_block_count() == 1) return visit_repeat(node);

  if (!node->shape().is_setter() && node->shape().names().length() == 0) {
    if (op == "==" || op == "<" || op == "<=" || op == ">" || op == ">=") {
      return control_to_value(node);
    }
    if (arguments.length() == 0) {
      if (op == "-") {
        visit_for_int(node->receiver());
        backend_->emit_neg(node->range());
        return INT;
      }
      if (op == "~") {
        visit_for_int(node->receiver());
        backend_->emit_not();
        return INT;
      }
      if (op == "abs") {
        visit_for_int(node->receiver());
        backend_->emit_abs(node->range());
        return INT;
      }
    }
    if (arguments.length() == 1) {
      if (op == "<<" || op == ">>" || op == ">>>") {
        visit_shift(node, op);
        return INT;
      }
      if (op == "+" || op == "-" || op == "&" || op == "|" || op == "^") {
        Kind left_kind, right_kind;
        visit_operands(node->receiver(), arguments[0], &left_kind, &right_kind);
        if (!check_kind(node->receiver()->range(), INT, left_kind)) return INT;
        if (!check_kind(arguments[0]->range(), INT, right_kind)) return INT;
        if (op == "+") backend_->emit_add(node->range());
        else if (op == "-") backend_->emit_sub(node->range());
        else if (op == "&") backend_->emit_and();
        else if (op == "|") backend_->emit_or();
        else backend_->emit_xor();
        return INT;
      }
      if (op == "*" || op == "/" || op == "%") {
        error(node->range(), "ULP code: '%s' isn't supported by the coprocessor", op.c_str());
        return INT;
      }
    }
  }
  error(node->range(), "ULP code: '%s' isn't supported", op.c_str());
  return INT;
}

Kind UlpCompiler::visit_resource_call(ir::CallVirtual* node, Resource* resource) {
  std::string name = node->selector().c_str();
  auto arguments = node->arguments();
  switch (resource->kind) {
    case Resource::SHARED:
      if (name != "value") break;
      if (node->shape().is_setter()) {
        visit_for_int(arguments[0]);
        backend_->store(VREG_0, resource->slot);
      } else {
        backend_->load(VREG_0, resource->slot);
      }
      return INT;

    case Resource::PIN: {
      if (name == "get") {
        if (!resource->is_input) {
          error(node->range(), "ULP code: the pin must be opened with '--input'");
          return INT;
        }
        backend_->emit_pin_get(resource->gpio);
        return INT;
      }
      if (name == "set") {
        if (!resource->is_output) {
          error(node->range(), "ULP code: the pin must be opened with '--output'");
          return NONE;
        }
        ConstantValue constant;
        if (try_constant(arguments[0], &constant)) {
          if (!check_kind(arguments[0]->range(), INT, constant.kind)) return NONE;
          check_int16(arguments[0]->range(), constant.value);
          backend_->emit_pin_set_const(resource->gpio, constant.value != 0);
          return NONE;
        }
        visit_for_int(arguments[0]);
        backend_->emit_pin_set_reg(resource->gpio);
        return NONE;
      }
      break;
    }

    case Resource::ADC:
      if (name != "get") break;
      backend_->emit_adc_get(resource->gpio);
      return INT;

    case Resource::I2C: {
      bool is_start_read = name == "start-read";
      if (is_start_read || name == "start-write") {
        visit_for_int(arguments[0]);
        backend_->emit_i2c_start(resource, is_start_read);
        return BOOL;
      }
      if (name == "write") {
        visit_for_int(arguments[0]);
        backend_->emit_i2c_write(resource);
        return BOOL;
      }
      if (name == "read") {
        if (arguments.length() == 0 || arguments[0]->is_LiteralNull()) {
          backend_->move_imm(VREG_0, 0);
        } else {
          check_kind(arguments[0]->range(), BOOL, visit_for_value(arguments[0]));
        }
        backend_->emit_i2c_read(resource);
        return INT;
      }
      if (name == "stop") {
        backend_->emit_i2c_stop(resource);
        return NONE;
      }
      break;
    }
  }
  error(node->range(), "ULP code: '%s' can't be used on the ULP", name.c_str());
  return INT;
}

Kind UlpCompiler::visit_repeat(ir::CallVirtual* node) {
  auto block_node = node->arguments()[0];
  ir::Code* block = null;
  if (block_node->is_Code()) {
    block = block_node->as_Code();
  } else if (block_node->is_ReferenceLocal()) {
    auto variable = variable_for(block_node->as_ReferenceLocal()->target(), block_node->range());
    if (variable != null) block = variable->block;
  }
  if (block == null) {
    error(node->range(), "ULP code: unsupported block");
    return NONE;
  }
  visit_for_int(node->receiver());

  auto limit = backend_->new_local();
  auto counter = backend_->new_local();
  backend_->emit_repeat_init(limit, counter);
  auto loop = backend_->new_label();
  auto next = backend_->new_label();
  auto done = backend_->new_label();

  Slot iter_slot = { Slot::LOCAL, 0 };
  Slot* iter_target = null;
  if (block->parameters().length() == 1) {
    auto parameter = block->parameters()[0];
    iter_slot = backend_->new_local();
    variables_[parameter] = { INT, iter_slot, null, null };
    iter_target = &iter_slot;
  } else if (block->parameters().length() > 1) {
    error(block->range(), "ULP code: unsupported block");
  }
  backend_->emit_repeat_check(limit, counter, loop, done, iter_target);
  frames_.push_back({ Frame::BLOCK, next, NONE });
  visit_for_effect(block->body());
  frames_.pop_back();
  backend_->bind(next);
  backend_->emit_repeat_step(counter, loop);
  backend_->bind(done);
  return NONE;
}

void UlpCompiler::visit_min_max(ir::CallStatic* node, bool is_min) {
  auto left = node->arguments()[0];
  auto right = node->arguments()[1];
  auto left_slot = backend_->new_local();
  auto right_slot = backend_->new_local();
  visit_for_int(left);
  backend_->store(VREG_0, left_slot);
  visit_for_int(right);
  backend_->store(VREG_0, right_slot);
  backend_->emit_min_max(left_slot, right_slot, is_min);
}

void UlpCompiler::visit_wait(ir::CallStatic* node) {
  auto argument = node->arguments()[0];
  ConstantValue constant;
  if (!try_constant(argument, &constant) ||
      constant.kind != INT || constant.value < 1 || constant.value > 10000) {
    error(argument->range(), "ULP code: the argument must be a constant in the range 1 to 10000");
    return;
  }
  backend_->emit_wait_us(static_cast<int>(constant.value));
}

UlpCompiler::Function* UlpCompiler::function_for(ir::Method* method, Source::Range range) {
  auto probe = functions_.find(method);
  if (probe != functions_.end()) return probe->second;

  const char* name = method->name().c_str();
  std::unique_ptr<Function> function(new Function());
  function->method = method;
  function->entry = backend_->new_label();
  function->return_address = backend_->new_local();
  for (auto parameter : method->parameters()) {
    Kind kind;
    if (parameter->is_block() || parameter->has_default_value()) {
      error(range,
            "ULP code: '%s' can't be called, as it has blocks or optional parameters",
            name);
      return null;
    }
    if (!kind_from_type(parameter->type(), &kind)) {
      error(range,
            "ULP code: '%s' can't be called, as the type of '%s' isn't 'int' or 'bool'",
            name,
            parameter->name().c_str());
      return null;
    }
    auto slot = backend_->new_local();
    variables_[parameter] = { kind, slot, null, null };
    function->parameters.push_back(slot);
  }
  if (!kind_from_type(method->return_type(), &function->return_kind)) {
    if (method->return_type().is_class()) {
      error(range, "ULP code: '%s' can't be called, as it doesn't return an 'int' or 'bool'", name);
      return null;
    }
    function->return_kind = NONE;
  }
  auto result = function.get();
  functions_[method] = result;
  function_queue_.push_back(std::move(function));
  return result;
}

Kind UlpCompiler::visit_call_static(ir::CallStatic* node) {
  auto method = node->target()->target();
  auto arguments = node->arguments();

  if (node->is_CallConstructor()) {
    error(node->range(), "ULP code: objects can't be allocated");
    return INT;
  }
  if (node->is_Lambda()) {
    error(node->range(), "ULP code: lambdas aren't supported");
    return INT;
  }
  if (library_.is_function(method, "yield")) {
    backend_->emit_yield();
    return NONE;
  }
  if (library_.is_function(method, "wake-main")) {
    backend_->emit_wake_main();
    return NONE;
  }
  if (library_.is_function(method, "wait-us")) {
    visit_wait(node);
    return NONE;
  }
  if (library_.is_function(method, "int16")) {
    ASSERT(arguments.length() == 2);
    auto high = backend_->new_local();
    visit_for_int(arguments[0]);
    backend_->store(VREG_0, high);
    visit_for_int(arguments[1]);
    backend_->emit_pack_int16(high);
    return INT;
  }
  if (library_.is_core_function(method, "throw")) {
    if (!arguments[0]->is_Literal()) {
      error(arguments[0]->range(), "ULP code: only literals can be thrown");
      return NONE;
    }
    backend_->emit_throw(node->range());
    return NONE;
  }
  if (arguments.length() == 2 &&
      (library_.is_core_function(method, "min") || library_.is_core_function(method, "max"))) {
    visit_min_max(node, library_.is_core_function(method, "min"));
    return INT;
  }
  if (library_.is_core_function(method, "sleep") || library_.is_core_function(method, "yield")) {
    error(node->range(), "ULP code: use 'ulp.yield' to pause the program");
    return NONE;
  }
  if (!method->is_global_fun() || library_.contains(method->range())) {
    error(node->range(), "ULP code: '%s' can't be called on the ULP", method->name().c_str());
    return INT;
  }

  auto function = function_for(method, node->range());
  if (function == null) return INT;
  if (current_function_ != null) current_function_->callees.insert(function);
  ASSERT(static_cast<int>(function->parameters.size()) == arguments.length());

  std::vector<Slot> temporaries;
  int count = arguments.length();
  for (int i = 0; i < count; i++) {
    Kind expected = variables_[method->parameters()[i]].kind;
    check_kind(arguments[i]->range(), expected, visit_for_value(arguments[i]));
    if (i == count - 1) {
      backend_->store(VREG_0, function->parameters[i]);
    } else {
      auto temporary = backend_->new_local();
      backend_->store(VREG_0, temporary);
      temporaries.push_back(temporary);
    }
  }
  for (int i = 0; i < count - 1; i++) {
    backend_->load(VREG_0, temporaries[i]);
    backend_->store(VREG_0, function->parameters[i]);
  }
  backend_->emit_call_function(function->entry);
  return function->return_kind;
}

Kind UlpCompiler::visit_typecheck(ir::Typecheck* node, bool for_effect) {
  if (!node->is_as_check()) {
    error(node->range(), "ULP code: type checks aren't supported");
    return BOOL;
  }
  if (for_effect && node->expression()->is_ReferenceLocal()) return NONE;
  if (node->expression()->is_LiteralNull()) return NONE;
  Kind kind = visit(node->expression(), false);
  if (node->type().is_none() || node->type().is_any()) return kind;
  Kind expected;
  if (!kind_from_type(node->type(), &expected)) {
    error(node->range(), "ULP code: only the types 'int' and 'bool' are supported");
    return kind;
  }
  check_kind(node->range(), expected, kind);
  return expected;
}

Kind UlpCompiler::visit_define(ir::AssignmentDefine* node) {
  auto local = node->local();
  auto right = node->right();
  if (local->is_Block()) {
    if (!right->is_Code()) {
      error(node->range(), "ULP code: unsupported block");
      return NONE;
    }
    variables_[local] = { NONE, header_slot(0), null, right->as_Code() };
    return NONE;
  }
  if (auto resource = try_resource(right)) {
    if (!local->is_effectively_final()) {
      error(node->range(), "ULP code: variables for objects must not be changed");
      return NONE;
    }
    variables_[local] = { OBJECT, header_slot(0), resource, null };
    return OBJECT;
  }
  Kind kind;
  if (right->is_LiteralUndefined()) {
    if (!kind_from_type(local->type(), &kind)) {
      if (local->has_explicit_type()) {
        error(node->range(), "ULP code: the type of '%s' must be 'int' or 'bool'", local->name().c_str());
        return NONE;
      }
      kind = UNKNOWN;
    }
    variables_[local] = { kind, backend_->new_local(), null, null };
    return NONE;
  }
  if (right->is_LiteralNull()) {
    error(node->range(), "ULP code: 'null' isn't supported");
    return NONE;
  }
  kind = visit_for_value(right);
  auto slot = backend_->new_local();
  variables_[local] = { kind, slot, null, null };
  backend_->store(VREG_0, slot);
  return kind;
}

Kind UlpCompiler::visit_assignment(ir::AssignmentLocal* node) {
  Kind kind = visit_for_value(node->right());
  auto variable = variable_for(node->local(), node->range());
  if (variable == null) return kind;
  if (variable->slot.section == Slot::CAPTURED) {
    error(node->range(),
          "ULP code: variables of the surrounding function can't be changed. Use 'ulp.Shared' instead");
    return kind;
  }
  if (variable->kind == UNKNOWN) variable->kind = kind;
  check_kind(node->right()->range(), variable->kind, kind);
  backend_->store(VREG_0, variable->slot);
  return kind;
}

Kind UlpCompiler::visit_reference_local(ir::ReferenceLocal* node) {
  auto variable = variable_for(node->target(), node->range());
  if (variable == null) return INT;
  if (variable->kind == OBJECT) return OBJECT;
  if (variable->block != null) {
    error(node->range(), "ULP code: unsupported block");
    return INT;
  }
  backend_->load(VREG_0, variable->slot);
  return variable->kind;
}

Kind UlpCompiler::visit_sequence(ir::Sequence* node, bool for_effect) {
  auto expressions = node->expressions();
  for (int i = 0; i < expressions.length(); i++) {
    if (i == expressions.length() - 1) return visit(expressions[i], for_effect);
    visit_for_effect(expressions[i]);
  }
  return NONE;
}

Kind UlpCompiler::visit_if(ir::If* node, bool for_effect) {
  auto yes = backend_->new_label();
  auto no = backend_->new_label();
  auto done = backend_->new_label();
  visit_for_control(node->condition(), yes, no);
  backend_->bind(yes);
  Kind yes_kind = visit(node->yes(), for_effect);
  bool has_else = !node->no()->is_LiteralNull() && !node->no()->is_Nop();
  if (has_else) backend_->jump(done);
  backend_->bind(no);
  Kind no_kind = NONE;
  if (has_else) no_kind = visit(node->no(), for_effect);
  backend_->bind(done);
  if (for_effect) return NONE;
  if (yes_kind == NONE || no_kind == NONE) return NONE;
  check_kind(node->range(), yes_kind, no_kind);
  return yes_kind;
}

void UlpCompiler::visit_while(ir::While* node) {
  auto entry = backend_->new_label();
  auto body = backend_->new_label();
  auto update = backend_->new_label();
  auto done = backend_->new_label();
  backend_->bind(entry);
  visit_for_control(node->condition(), body, done);
  backend_->bind(body);
  loops_.push_back({ done, update });
  visit_for_effect(node->body());
  loops_.pop_back();
  backend_->bind(update);
  visit_for_effect(node->update());
  backend_->jump(entry);
  backend_->bind(done);
}

void UlpCompiler::visit_return(ir::Return* node) {
  int index = node->depth() == -1 ? 0 : static_cast<int>(frames_.size()) - 1 - node->depth();
  ASSERT(index >= 0);
  auto frame = frames_[index];
  auto value = node->value();
  bool has_value = !value->is_LiteralNull();
  if (frame.kind == Frame::BLOCK) {
    if (has_value) visit_for_effect(value);
  } else if (frame.kind == Frame::LAMBDA) {
    if (has_value) visit_for_effect(value);
  } else if (frame.return_kind == NONE) {
    if (has_value) {
      Kind kind = visit(value, false);
      if (kind != NONE) {
        error(node->range(), "ULP code: the function must declare its return type");
      }
    }
  } else if (has_value) {
    Kind kind = visit_for_value(value);
    check_kind(value->range(), frame.return_kind, kind);
  }
  backend_->jump(frame.end);
}

Kind UlpCompiler::visit(ir::Expression* node, bool for_effect) {
  if (has_error_) return for_effect ? NONE : INT;

  ConstantValue constant;
  if (try_constant(node, &constant)) {
    int value = check_int16(node->range(), constant.value);
    if (!for_effect) backend_->move_imm(VREG_0, value);
    return constant.kind;
  }
  if (node->is_Sequence()) return visit_sequence(node->as_Sequence(), for_effect);
  if (node->is_Nop() || node->is_LiteralNull()) return NONE;
  if (node->is_If()) return visit_if(node->as_If(), for_effect);
  if (node->is_Not() || node->is_LogicalBinary()) return control_to_value(node);
  if (node->is_While()) {
    visit_while(node->as_While());
    return NONE;
  }
  if (node->is_LoopBranch()) {
    ASSERT(!loops_.empty());
    auto loop = loops_.back();
    backend_->jump(node->as_LoopBranch()->is_break() ? loop.break_label : loop.continue_label);
    return NONE;
  }
  if (node->is_Return()) {
    visit_return(node->as_Return());
    return NONE;
  }
  if (node->is_AssignmentDefine()) return visit_define(node->as_AssignmentDefine());
  if (node->is_AssignmentLocal()) return visit_assignment(node->as_AssignmentLocal());
  if (node->is_ReferenceLocal()) return visit_reference_local(node->as_ReferenceLocal());
  if (node->is_Typecheck()) return visit_typecheck(node->as_Typecheck(), for_effect);
  if (node->is_CallStatic()) return visit_call_static(node->as_CallStatic());
  if (node->is_CallVirtual()) return visit_call_virtual(node->as_CallVirtual(), for_effect);

  if (node->is_ReferenceGlobal()) {
    auto global = node->as_ReferenceGlobal()->target();
    if (resource_for(global) != null) return OBJECT;
    error(node->range(),
          "ULP code: the global '%s' can't be used, as it isn't a constant. Use 'ulp.Shared' for "
          "values that change",
          global->name().c_str());
    return INT;
  }
  if (node->is_AssignmentGlobal()) {
    error(node->range(), "ULP code: globals can't be changed. Use 'ulp.Shared' instead");
    return INT;
  }
  if (node->is_LiteralString() || node->is_LiteralFloat() || node->is_LiteralByteArray()) {
    error(node->range(), "ULP code: only integers and booleans are supported");
    return INT;
  }
  if (node->is_TryFinally()) {
    error(node->range(), "ULP code: 'try' isn't supported");
    return INT;
  }
  if (node->is_CallBlock() || node->is_Code()) {
    error(node->range(), "ULP code: blocks are only supported for 'repeat'");
    return INT;
  }
  error(node->range(), "ULP code: this expression isn't supported");
  return INT;
}

void UlpCompiler::compile_function(Function* function) {
  current_function_ = function;
  auto end = backend_->new_label();
  backend_->emit_function_prologue(function->entry, function->return_address);
  ASSERT(frames_.empty() && loops_.empty());
  frames_.push_back({ Frame::FUNCTION, end, function->return_kind });
  if (function->method->has_body()) visit_for_effect(function->method->body());
  frames_.pop_back();
  backend_->emit_function_epilogue(end, function->return_address);
  current_function_ = null;
}

bool UlpCompiler::check_recursion(Function* function) {
  if (function->state == Function::DONE) return true;
  if (function->state == Function::ACTIVE) {
    error(function->method->range(),
          "ULP code: the function '%s' is recursive",
          function->method->name().c_str());
    return false;
  }
  function->state = Function::ACTIVE;
  for (auto callee : function->callees) {
    if (!check_recursion(callee)) return false;
  }
  function->state = Function::DONE;
  return true;
}

bool UlpCompiler::compile_with_backend(UlpBackend* backend, CompiledTarget* out_target) {
  backend_ = backend;
  variables_.clear();
  functions_.clear();
  function_queue_.clear();
  frames_.clear();
  loops_.clear();
  current_function_ = null;
  for (auto& r : resources_) {
    r->i2c_start = -1;
    r->i2c_write = -1;
    r->i2c_read = -1;
    r->i2c_stop = -1;
  }

  for (size_t i = 0; i < captured_.size(); i++) {
    Slot slot = { Slot::CAPTURED, static_cast<int>(i) };
    variables_[captured_[i].local] = { captured_[i].kind, slot, null, null };
  }

  auto start = backend_->begin_program();
  frames_.push_back({ Frame::LAMBDA, backend_->end_label(), NONE });
  visit_for_effect(lambda_->code()->body());
  frames_.pop_back();
  backend_->finish_lambda(backend_->end_label());

  for (size_t i = 0; i < function_queue_.size() && !has_error_; i++) {
    compile_function(function_queue_[i].get());
  }
  for (size_t i = 0; i < function_queue_.size() && !has_error_; i++) {
    check_recursion(function_queue_[i].get());
  }
  if (has_error_) return false;
  backend_->emit_helpers(resources_);
  if (out_target != null) {
    *out_target = backend_->assemble(shared_count_, static_cast<int>(captured_.size()), start);
  }
  return true;
}

ir::Expression* UlpCompiler::compile() {
  auto code = lambda_->code();
  if (code == null) {
    error(lambda_->range(), "ULP code: unsupported lambda");
    return null;
  }
  if (code->parameters().length() != 0) {
    error(code->parameters()[0]->range(), "ULP code: the lambda must not have any parameters");
    return null;
  }

  auto captured_depths = lambda_->captured_depths();
  for (auto local : captured_depths.keys()) {
    if (local->is_block()) {
      error(lambda_->range(), "ULP code: blocks can't be captured");
      return null;
    }
    if (!local->is_effectively_final() && !local->is_effectively_final_loop_variable()) {
      error(lambda_->range(),
            "ULP code: the captured variable '%s' must not be changed. Use 'ulp.Shared' instead",
            local->name().c_str());
      return null;
    }
    Kind kind;
    if (!infer_captured_kind(local, &kind)) {
      if (!local->type().is_any()) {
        error(lambda_->range(),
              "ULP code: the captured variable '%s' must have type 'int' or 'bool'",
              local->name().c_str());
      } else {
        error(lambda_->range(),
              "ULP code: the captured variable '%s' needs a type annotation ('int' or 'bool')",
              local->name().c_str());
      }
      return null;
    }
    captured_.push_back({ local, kind });
  }

  // Pass 1: validate language semantics & discover resources / compatible targets.
  AnalysisBackend analysis;
  if (!compile_with_backend(&analysis, null)) return null;
  ASSERT(compatible_targets_ != 0);

  // Pass 2: compile machine code for every compatible target.
  std::vector<CompiledTarget> compiled;
  std::vector<UlpTarget> oversized;
  int overflow_words = 0;
  int overflow_limit = 0;
  for (int t = 0; t < TARGET_COUNT; t++) {
    if ((compatible_targets_ & (1u << t)) == 0) continue;
    auto target = static_cast<UlpTarget>(t);
    std::unique_ptr<UlpBackend> backend;
    if (target == TARGET_ESP32) {
      backend.reset(new FsmBackend());
    } else {
      backend.reset(new RiscvBackend(target));
    }
    CompiledTarget target_result;
    if (!compile_with_backend(backend.get(), &target_result)) return null;
    int limit = max_memory_words(target);
    if (static_cast<int>(target_result.words.size()) > limit) {
      oversized.push_back(target);
      // Track the largest-limit target's overflow in case no target fits.
      if (limit >= overflow_limit) {
        overflow_words = static_cast<int>(target_result.words.size());
        overflow_limit = limit;
      }
      continue;
    }
    compiled.push_back(std::move(target_result));
  }

  if (compiled.empty()) {
    error(lambda_->range(),
          "ULP code: the program is too big. It needs %d words, but only %d are available",
          overflow_words,
          overflow_limit);
    return null;
  }

  return build_image(compiled, oversized);
}

ir::Expression* UlpCompiler::call_library(const char* name,
                                          const std::vector<ir::Expression*>& arguments) {
  auto range = lambda_->range();
  auto target = _new ir::ReferenceMethod(library_.function(name), range);
  auto list = ListBuilder<ir::Expression*>::allocate(static_cast<int>(arguments.size()));
  for (int i = 0; i < list.length(); i++) list[i] = arguments[i];
  return _new ir::CallStatic(target, CallShape(list.length()), list, range);
}

ir::Expression* UlpCompiler::build_image(const std::vector<CompiledTarget>& targets,
                                         const std::vector<UlpTarget>& oversized) {
  auto range = lambda_->range();
  // Executed before any pin is opened. Throws if the device has no ULP.
  auto result = call_library("image_", {
    _new ir::LiteralBoolean(is_spawn_, range),
  });

  for (const auto& t : targets) {
    auto bytes = ListBuilder<uint8>::allocate(static_cast<int>(t.words.size()) * 4);
    for (size_t i = 0; i < t.words.size(); i++) {
      for (int j = 0; j < 4; j++) bytes[i * 4 + j] = (t.words[i] >> (8 * j)) & 0xff;
    }
    result = call_library("add-target_", {
      result,
      _new ir::LiteralInteger(t.target, range),
      _new ir::LiteralByteArray(bytes, range),
      _new ir::LiteralInteger(t.header_offset, range),
      _new ir::LiteralInteger(t.slot_offset, range),
    });

    std::map<std::string, std::vector<uint8>> tables;
    for (const auto& entry : t.locations) {
      auto location = source_manager_->compute_location(entry.second);
      auto& table = tables[location.source->error_path()];
      int address = entry.first;
      int line = Utils::min(location.line_number, 0xffff);
      table.push_back(address & 0xff);
      table.push_back((address >> 8) & 0xff);
      table.push_back(line & 0xff);
      table.push_back((line >> 8) & 0xff);
    }
    for (const auto& entry : tables) {
      auto path = Symbol::synthetic(entry.first);
      auto table = ListBuilder<uint8>::allocate(static_cast<int>(entry.second.size()));
      for (int i = 0; i < table.length(); i++) table[i] = entry.second[i];
      result = call_library("add-location_", {
        result,
        _new ir::LiteralInteger(t.target, range),
        _new ir::LiteralString(path.c_str(), static_cast<int>(entry.first.size()), range),
        _new ir::LiteralByteArray(table, range),
      });
    }
  }

  for (auto target : oversized) {
    result = call_library("add-oversized-target_", {
      result,
      _new ir::LiteralInteger(target, range),
    });
  }

  // Ensures the current chip is in the bundle and fits in available memory
  // before any pin global is evaluated or opened.
  result = call_library("finalize-targets_", { result });

  for (auto& resource : resources_) {
    ir::Expression* object = _new ir::ReferenceGlobal(resource->global, true, range);
    if (resource->kind == Resource::PIN) {
      if (!is_spawn_) object = _new ir::LiteralNull(range);
      result = call_library("add-pin_", {
        result,
        object,
        _new ir::LiteralInteger(resource->gpio, range),
        _new ir::LiteralInteger(resource->pin_flags, range),
      });
      continue;
    }
    result = call_library("add-resource_", { result, object });
  }

  auto depths = lambda_->captured_depths();
  for (const auto& entry : captured_) {
    bool is_bool = (entry.kind == BOOL);
    result = call_library(is_bool ? "add-captured-bool_" : "add-captured-int_", {
      result,
      _new ir::ReferenceLocal(entry.local, depths.at(entry.local), range),
    });
  }
  return result;
}

/// Finds all calls to `ulp.spawn` and `ulp.compile_` and compiles their lambdas.
class UlpVisitor : public ir::ReplacingVisitor {
 public:
  UlpVisitor(const UlpLibrary& library, SourceManager* source_manager, Diagnostics* diagnostics)
      : library_(library)
      , source_manager_(source_manager)
      , diagnostics_(diagnostics) {}

  ir::Node* visit_AssignmentDefine(ir::AssignmentDefine* node) {
    local_definitions_[node->local()] = node->right();
    auto result = ReplacingVisitor::visit_AssignmentDefine(node);
    auto local = node->local();
    local_definitions_[local] = node->right();
    if (node->right()->is_Lambda() && strcmp(local->name().c_str(), "<tmp>") == 0) {
      temporaries_[local] = node;
    }
    return result;
  }

  ir::Node* visit_CallStatic(ir::CallStatic* node) {
    auto result = ReplacingVisitor::visit_CallStatic(node);
    if (node->is_Lambda() || node->is_CallConstructor()) return result;
    auto method = node->target()->target();
    bool is_spawn = library_.is_function(method, "spawn");
    if (!is_spawn && !library_.is_function(method, "compile_")) return result;

    auto argument = node->arguments()[0];
    ir::AssignmentDefine* definition = null;
    if (argument->is_ReferenceLocal()) {
      auto probe = temporaries_.find(argument->as_ReferenceLocal()->target());
      if (probe != temporaries_.end()) definition = probe->second;
    }
    auto lambda = definition == null ? argument : definition->right();
    if (!lambda->is_Lambda()) {
      diagnostics_->report_error(argument->range(),
                                 "ULP code: the code must be given as a literal lambda ('::')");
      return result;
    }
    UlpCompiler compiler(lambda->as_Lambda(),
                         is_spawn,
                         library_,
                         source_manager_,
                         diagnostics_,
                         local_definitions_);
    auto image = compiler.compile();
    if (image == null) return result;

    if (definition != null) {
      definition->replace_right(image);
      definition->local()->set_type(ir::Type(library_.image_class()));
      image = argument;
    }
    if (!is_spawn) return image;
    auto target = _new ir::ReferenceMethod(library_.function("spawn-image_"), node->range());
    return _new ir::CallStatic(target,
                               CallShape(2),
                               ListBuilder<ir::Expression*>::build(image, node->arguments()[1]),
                               node->range());
  }

 private:
  const UlpLibrary& library_;
  SourceManager* source_manager_;
  Diagnostics* diagnostics_;
  std::unordered_map<ir::Local*, ir::AssignmentDefine*> temporaries_;
  std::unordered_map<ir::Local*, ir::Expression*> local_definitions_;
};

} // Anonymous namespace.

void compile_ulp(ir::Program* program,
                 SourceManager* source_manager,
                 Diagnostics* diagnostics) {
  UlpLibrary library(program, source_manager);
  if (!library.is_used()) return;
  UlpVisitor visitor(library, source_manager, diagnostics);
  program->accept(&visitor);
}

} // namespace toit::compiler
} // namespace toit
