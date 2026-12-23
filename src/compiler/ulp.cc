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

// The memory is split into the following sections:
//   header | shared variables | captured values | local variables | code
//
// The header must be kept in sync with `src/ulp_esp32.h` and
// `lib/esp32/ulp.toit`.
const int HEADER_ENTRY = 5;
const int HEADER_STATUS = 6;
const int HEADER_ERROR_POSITION = 7;
const int HEADER_WAKE_PENDING = 8;
const int HEADER_RESUME = 9;
const int HEADER_SIZE = 10;

const int MEMORY_WORDS = 512;

const int STATUS_ENDED = 1;
const int STATUS_OVERFLOW = 2;
const int STATUS_THROWN = 3;

const int CYCLES_PER_US = 8;
// The loader relies on the fact that no instruction takes longer than this.
const int MAX_WAIT_CYCLES = 1000;
// Half a period of the I2C clock.
const int I2C_DELAY_CYCLES = 40;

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
  // The result of the last ALU operation was 0.
  ZERO = 1,
  // The last addition had a carry, or the last subtraction had a borrow.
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

/// Returns the index of the pin in the RTC registers, or -1 if the pin isn't
/// connected to the RTC peripheral.
int rtc_gpio_index(int64 gpio) {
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
}

/// Returns the channel of the pin in the first ADC unit, or -1.
int adc_channel(int64 gpio) {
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

/// Collects the instructions of a program, and resolves labels and slots.
class Assembler {
 public:
  typedef int Label;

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
  /// Jumps if the unsigned value of R0 is less than the immediate.
  void jump_if_less(Label label, int immediate) {
    add(Item::RELATIVE_JUMP, (8u << 28) | (1 << 25) | (immediate & 0xffff), label);
  }
  /// Jumps if the unsigned value of R0 is greater or equal to the immediate.
  void jump_if_greater_equal(Label label, int immediate) {
    add(Item::RELATIVE_JUMP, (8u << 28) | (1 << 25) | (1 << 16) | (immediate & 0xffff), label);
  }

  // The stage counter is only used for the bits of an I2C byte.
  void stage_reset() { add(Item::PLAIN, (7u << 28) | (2 << 25) | (2 << 21)); }
  void stage_increment() { add(Item::PLAIN, (7u << 28) | (2 << 25) | (0 << 21) | (1 << 4)); }
  void jump_if_stage_less(Label label, int immediate) {
    add(Item::STAGE_JUMP, (8u << 28) | (2 << 25) | immediate, label);
  }

  void halt() { add(Item::PLAIN, 11u << 28); }
  void wake() { add(Item::PLAIN, (9u << 28) | 1); }
  void wait(int cycles) {
    ASSERT(0 < cycles && cycles <= MAX_WAIT_CYCLES);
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

  /// Lays out the program and returns the complete image.
  /// The size might be bigger than the available memory.
  std::vector<uint32> assemble(int shared_count, int captured_count, Label entry) {
    captured_start_ = HEADER_SIZE + shared_count;
    local_start_ = captured_start_ + captured_count;
    int code_start = local_start_ + local_count_;

    // Initially assume that all relative jumps are short, and then lengthen the
    // ones that can't reach their target.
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
            // Invert the condition and jump over an absolute jump.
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

  /// Only valid after the program has been assembled.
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

/// Helps to identify the elements of the `esp32.ulp` library.
class UlpLibrary {
 public:
  UlpLibrary(ir::Program* program, SourceManager* source_manager)
      : source_manager_(source_manager) {
    static const std::unordered_set<std::string> names = {
      "spawn", "compile_", "spawn-image_", "yield", "wake-main", "wait-us", "int16", "image_",
      "add-location_", "add-resource_", "add-pin_", "add-captured-int_", "add-captured-bool_",
    };
    for (auto method : program->methods()) {
      if (!method->is_global_fun() || method->holder() != null) continue;
      // Looking up the source is expensive. Most programs don't use the library.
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
    // Windows paths might have backslashes.
    for (auto& c : path) if (c == '\\') c = '/';
    return path.size() >= suffix.size() &&
        path.compare(path.size() - suffix.size(), suffix.size(), suffix) == 0;
  }

  /// Whether the method is a function of the core library with the given name.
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

/// The kind of value an expression has.
enum Kind {
  INT,
  BOOL,
  NONE,
  // One of the objects of the ulp library. Always known at compile time.
  OBJECT,
  // A variable without explicit type that hasn't been assigned yet.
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
  // For `PIN`: the RTC-GPIO index. For `ADC`: the channel. For `I2C`: the sda.
  int index = -1;
  int scl_index = -1;
  // For `PIN`: the GPIO number, and the flags for `add-pin_`.
  int gpio = -1;
  int pin_flags = 0;
  bool is_input = false;
  bool is_output = false;
  // The helper functions of an I2C bus. They are only generated when needed.
  Assembler::Label i2c_start = -1;
  Assembler::Label i2c_write = -1;
  Assembler::Label i2c_read = -1;
  Assembler::Label i2c_stop = -1;
};

struct ConstantValue {
  Kind kind;
  int64 value;
};

/// Compiles a single lambda.
///
/// Once an error has been reported, the compilation functions continue with
/// dummy values. The result is then discarded.
class UlpCompiler {
 public:
  /// If `is_spawn` is false, then the program is only compiled for a test. In
  /// that case the generated code doesn't open any pin.
  UlpCompiler(ir::Lambda* lambda,
              bool is_spawn,
              const UlpLibrary& library,
              SourceManager* source_manager,
              Diagnostics* diagnostics)
      : lambda_(lambda)
      , is_spawn_(is_spawn)
      , library_(library)
      , source_manager_(source_manager)
      , diagnostics_(diagnostics) {}

  /// Returns an expression that creates the image of the program.
  /// Returns null if there was an error.
  ir::Expression* compile();

 private:
  typedef Assembler::Label Label;

  struct Variable {
    Kind kind;
    Slot slot;
    // Only for OBJECT.
    Resource* resource;
    // Only for blocks.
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

  /// The target of a `return`.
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

  struct Loop {
    Label break_label;
    Label continue_label;
  };

  struct Location {
    Label label;
    Source::Position position;
  };

  // Error handling.
  void error(Source::Range range, const char* format, ...);
  /// Checks that the actual kind is the expected one.
  bool check_kind(Source::Range range, Kind expected, Kind actual);

  // Compile-time evaluation.
  bool try_constant(ir::Expression* expression, ConstantValue* result);
  ir::Expression* global_value(ir::Global* global);
  Resource* try_resource(ir::Expression* expression);
  Resource* resource_for(ir::Global* global);
  Resource* pin_resource_for(ir::Global* global, ir::CallStatic* call);
  bool check_final(ir::Global* global);
  ir::Expression* constructor_argument(ir::CallStatic* call, const char* name);
  bool constant_argument(ir::CallStatic* call,
                         const char* name,
                         Kind kind,
                         int64 default_value,
                         int64* result);
  int check_int16(Source::Range range, int64 value);

  // Code generation for expressions. The result is in R0.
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

  /// Whether the expression can be loaded into any register without modifying
  /// other registers.
  bool is_simple(ir::Expression* node);
  Kind load_simple(ir::Expression* node, Register reg);
  /// Evaluates the left expression into R0, and the right expression into R1.
  void visit_operands(ir::Expression* left, ir::Expression* right, Kind* left_kind, Kind* right_kind);

  bool visit_comparison(ir::CallVirtual* node, Label yes, Label no);
  void visit_shift(ir::CallVirtual* node, const std::string& op);

  // Traps.
  void mark_location(Source::Range range);
  void call_helper(Label* helper, Source::Range range);
  void trap_overflow(Source::Range range);

  Variable* variable_for(ir::Local* local, Source::Range range);
  bool kind_from_type(ir::Type type, Kind* kind);
  Function* function_for(ir::Method* method, Source::Range range);
  void compile_function(Function* function);
  bool check_recursion(Function* function);

  void emit_entry();
  void emit_helpers();
  void emit_i2c(Resource* resource);
  void sda(Resource* resource, bool high);
  void scl(Resource* resource, bool high);

  void yield();

  ir::Expression* build_image(const std::vector<uint32>& words);
  ir::Expression* call_library(const char* name, const std::vector<ir::Expression*>& arguments);

  ir::Lambda* lambda_;
  bool is_spawn_;
  const UlpLibrary& library_;
  SourceManager* source_manager_;
  Diagnostics* diagnostics_;
  bool has_error_ = false;

  Assembler assembler_;
  std::unordered_map<ir::Local*, Variable> variables_;
  std::vector<ir::Local*> captured_;
  std::vector<std::unique_ptr<Resource>> resources_;
  int shared_count_ = 0;
  std::unordered_set<ir::Global*> active_globals_;
  // The temporary variables that are used in the initializers of globals.
  std::unordered_map<ir::Local*, ir::Expression*> global_temporaries_;
  std::unordered_map<ir::Method*, Function*> functions_;
  std::vector<std::unique_ptr<Function>> function_queue_;
  Function* current_function_ = null;
  std::vector<Frame> frames_;
  std::vector<Loop> loops_;
  std::vector<Location> locations_;
  std::vector<Slot> free_temporaries_;

  Label entry_ = -1;
  Label end_ = -1;
  Label pause_ = -1;
  Label finish_ = -1;
  Label add_ = -1;
  Label subtract_ = -1;
  Label overflow_ = -1;
  Label thrown_ = -1;
};

#define __ assembler_.

Slot header_slot(int index) { return { Slot::HEADER, index }; }

void UlpCompiler::error(Source::Range range, const char* format, ...) {
  // Often a single mistake leads to several errors. Only report the first one.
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

/// Returns the expression that is used to initialize the global.
ir::Expression* UlpCompiler::global_value(ir::Global* global) {
  auto body = global->body();
  while (body != null) {
    if (body->is_Sequence()) {
      auto expressions = body->as_Sequence()->expressions();
      if (expressions.is_empty()) return null;
      // The arguments of a call might be assigned to temporary variables first.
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
  // Check the operator first, so that this function is cheap for normal calls.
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
    if (right.value == 0 || right.value == -1) return false;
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

/// Returns the argument for the given parameter. Returns null, if the argument
/// wasn't provided.
ir::Expression* UlpCompiler::constructor_argument(ir::CallStatic* call, const char* name) {
  auto parameters = call->target()->target()->parameters();
  auto arguments = call->arguments();
  // The first parameter of a constructor is `this`. Factories don't have it.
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

/// Returns the resource for a call to one of the constructors of `gpio.Pin`.
/// Returns null if the call is something else.
Resource* UlpCompiler::pin_resource_for(ir::Global* global, ir::CallStatic* call) {
  auto method = call->target()->target();
  // The constructors of the interface are factories.
  if (!method->is_factory() || method->holder() == null) return null;
  if (strcmp(method->holder()->name().c_str(), "Pin") != 0) return null;
  if (!library_.is_in_sdk_file(method->holder()->range(), "gpio/gpio.toit")) return null;
  // Other constructors, like the one for Linux, don't have a number as first parameter.
  auto parameters = method->parameters();
  if (parameters.is_empty() || strcmp(parameters[0]->name().c_str(), "num") != 0) return null;
  if (!check_final(global)) return null;

  std::string name = method->name().c_str();
  int64 num, input, output, pull_up, pull_down, open_drain;
  if (!constant_argument(call, "num", INT, -1, &num)) return null;
  if (!constant_argument(call, "input", BOOL, name == "in" ? 1 : 0, &input)) return null;
  if (!constant_argument(call, "output", BOOL, name == "out" ? 1 : 0, &output)) return null;
  if (!constant_argument(call, "pull-up", BOOL, 0, &pull_up)) return null;
  if (!constant_argument(call, "pull-down", BOOL, 0, &pull_down)) return null;
  if (!constant_argument(call, "open-drain", BOOL, 0, &open_drain)) return null;
  int index = rtc_gpio_index(num);
  if (index < 0) {
    error(call->range(), "ULP code: pin %d can't be used by the ULP", static_cast<int>(num));
    return null;
  }
  if (num >= 34 && output != 0) {
    error(call->range(), "ULP code: pin %d can't be used as output", static_cast<int>(num));
    return null;
  }
  if (num >= 34 && (pull_up != 0 || pull_down != 0)) {
    error(call->range(), "ULP code: pin %d doesn't have pull resistors", static_cast<int>(num));
    return null;
  }
  if (input == 0 && output == 0) {
    error(call->range(), "ULP code: the pin must be opened with '--input' or '--output'");
    return null;
  }

  std::unique_ptr<Resource> resource(new Resource());
  resource->kind = Resource::PIN;
  resource->global = global;
  resource->index = index;
  resource->is_input = input != 0;
  resource->is_output = output != 0;
  resource->gpio = static_cast<int>(num);
  // Keep in sync with `PinResource_` in `lib/esp32/ulp.toit`.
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
    // An alias.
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
    resource->index = adc_channel(num);
    if (resource->index < 0) {
      error(call->range(),
            "ULP code: pin %d can't be used as analog input by the ULP",
            static_cast<int>(num));
      return null;
    }
  } else if (class_name == "I2c") {
    resource->kind = Resource::I2C;
    int64 scl;
    if (!constant_argument(call, "sda", INT, -1, &num)) return null;
    if (!constant_argument(call, "scl", INT, -1, &scl)) return null;
    resource->index = rtc_gpio_index(num);
    resource->scl_index = rtc_gpio_index(scl);
    if (resource->index < 0 || resource->scl_index < 0 || num >= 34 || scl >= 34 || num == scl) {
      error(call->range(), "ULP code: these pins can't be used for I2C by the ULP");
      return null;
    }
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

UlpCompiler::Variable* UlpCompiler::variable_for(ir::Local* local, Source::Range range) {
  auto probe = variables_.find(local);
  if (probe == variables_.end()) {
    error(range, "ULP code: the variable '%s' can't be used here", local->name().c_str());
    return null;
  }
  return &probe->second;
}

// ---------------------------------------------------------------------------
// Traps.

/// Associates the current address with the given range.
void UlpCompiler::mark_location(Source::Range range) {
  auto label = __ new_label();
  __ bind(label);
  locations_.push_back({ label, range.from() });
}

/// Calls one of the shared helper functions.
/// The helper is only generated if it is used at least once.
void UlpCompiler::call_helper(Label* helper, Source::Range range) {
  if (*helper == -1) *helper = __ new_label();
  auto return_label = __ new_label();
  __ move_label(R2, return_label);
  __ jump(*helper);
  __ bind(return_label);
  // If there is an error, then the helper stores the return address.
  if (range.is_valid()) mark_location(range);
}

void UlpCompiler::trap_overflow(Source::Range range) {
  if (overflow_ == -1) overflow_ = __ new_label();
  auto label = __ new_label();
  __ move_label(R2, label);
  __ jump(overflow_);
  __ bind(label);
  mark_location(range);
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

Kind UlpCompiler::load_simple(ir::Expression* node, Register reg) {
  ConstantValue constant;
  if (try_constant(node, &constant)) {
    __ move_imm(reg, check_int16(node->range(), constant.value));
    return constant.kind;
  }
  if (node->is_ReferenceLocal()) {
    auto variable = variable_for(node->as_ReferenceLocal()->target(), node->range());
    if (variable == null) return INT;
    __ load(reg, variable->slot);
    return variable->kind;
  }
  __ load(reg, try_resource(node->as_CallVirtual()->receiver())->slot);
  return INT;
}

void UlpCompiler::visit_operands(ir::Expression* left,
                                 ir::Expression* right,
                                 Kind* left_kind,
                                 Kind* right_kind) {
  *left_kind = visit_for_value(left);
  if (is_simple(right)) {
    *right_kind = load_simple(right, R1);
    return;
  }
  auto temporary = __ new_local();
  __ store(R0, temporary);
  *right_kind = visit_for_value(right);
  __ move(R1, R0);
  __ load(R0, temporary);
}

Kind UlpCompiler::control_to_value(ir::Expression* node) {
  auto yes = __ new_label();
  auto no = __ new_label();
  auto done = __ new_label();
  visit_for_control(node, yes, no);
  __ bind(yes);
  __ move_imm(R0, 1);
  __ jump(done);
  __ bind(no);
  __ move_imm(R0, 0);
  __ bind(done);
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
    auto maybe = __ new_label();
    if (binary->op() == ir::LogicalBinary::AND) {
      visit_for_control(binary->left(), maybe, no);
    } else {
      visit_for_control(binary->left(), yes, maybe);
    }
    __ bind(maybe);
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
    __ jump(constant.value != 0 ? yes : no);
    return;
  }
  Kind kind = visit_for_value(node);
  if (kind != BOOL) {
    // In Toit all integers are true.
    error(node->range(), "ULP code: conditions must be booleans");
    return;
  }
  __ jump_if_less(no, 1);
  __ jump(yes);
}

/// Compiles a comparison. Returns false if the node isn't a comparison.
bool UlpCompiler::visit_comparison(ir::CallVirtual* node, Label yes, Label no) {
  std::string op = node->selector().c_str();
  bool is_equality = op == "==";
  bool is_less = op == "<";
  bool is_less_equal = op == "<=";
  bool is_greater = op == ">";
  bool is_greater_equal = op == ">=";
  if (!is_equality && !is_less && !is_less_equal && !is_greater && !is_greater_equal) return false;
  if (node->arguments().length() != 1) return false;

  auto left = node->receiver();
  auto right = node->arguments()[0];
  if (right->is_LiteralNull() || left->is_LiteralNull()) {
    error(node->range(), "ULP code: 'null' isn't supported");
    return true;
  }

  ConstantValue constant;
  bool has_constant = try_constant(right, &constant);
  if (has_constant) {
    Kind left_kind = visit_for_value(left);
    if (!check_kind(right->range(), left_kind, constant.kind)) return true;
    int value = check_int16(right->range(), constant.value);
    if (is_equality) {
      if (value != 0) {
        __ alu_imm(SUB, R0, R0, value);
        __ jump(yes, ZERO);
        __ jump(no);
      } else {
        __ jump_if_less(yes, 1);
        __ jump(no);
      }
      return true;
    }
    if (!check_kind(left->range(), INT, left_kind)) return true;
    // Shift the range so that we can use an unsigned comparison.
    int unsigned_value = value + 0x8000;
    if (is_less_equal || is_greater) {
      // Transform `x <= c` to `x < c + 1`.
      unsigned_value++;
      if (unsigned_value == 0x10000) {
        // `x <= 32767` is always true.
        __ jump(is_less_equal ? yes : no);
        return true;
      }
    }
    __ alu_imm(ADD, R0, R0, 0x8000);
    __ jump_if_less((is_less || is_less_equal) ? yes : no, unsigned_value);
    __ jump((is_less || is_less_equal) ? no : yes);
    return true;
  }

  Kind left_kind, right_kind;
  visit_operands(left, right, &left_kind, &right_kind);
  if (!check_kind(right->range(), left_kind, right_kind)) return true;
  if (is_equality) {
    __ alu(SUB, R0, R0, R1);
    __ jump(yes, ZERO);
    __ jump(no);
    return true;
  }
  if (!check_kind(left->range(), INT, left_kind)) return true;
  __ alu_imm(ADD, R0, R0, 0x8000);
  __ alu_imm(ADD, R1, R1, 0x8000);
  if (is_less || is_greater_equal) {
    __ alu(SUB, R0, R0, R1);
  } else {
    __ alu(SUB, R0, R1, R0);
  }
  // Now there was a borrow for `left < right`, or `right < left`.
  bool jump_yes = is_less || is_greater;
  __ jump(jump_yes ? yes : no, CARRY);
  __ jump(jump_yes ? no : yes);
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
  if (amount == 0) return;
  auto ok = __ new_label();
  if (op == "<<") {
    // The result must fit into 16 bits. Check that the value is in the range
    // `-limit` to `limit - 1`.
    int limit = 1 << (15 - amount);
    __ alu_imm(ADD, R0, R0, limit);
    __ jump_if_less(ok, 2 * limit);
    trap_overflow(node->range());
    __ bind(ok);
    __ alu_imm(SUB, R0, R0, limit);
    __ alu_imm(LSH, R0, R0, amount);
  } else if (op == ">>") {
    // The shift operation of the ULP is unsigned.
    __ alu_imm(ADD, R0, R0, 0x8000);
    __ alu_imm(RSH, R0, R0, amount);
    __ alu_imm(SUB, R0, R0, 0x8000 >> amount);
  } else {
    // The result of shifting a negative number doesn't fit into 16 bits.
    __ jump_if_less(ok, 0x8000);
    trap_overflow(node->range());
    __ bind(ok);
    __ alu_imm(RSH, R0, R0, amount);
  }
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
        __ move(R1, R0);
        __ move_imm(R0, 0);
        call_helper(&subtract_, node->range());
        return INT;
      }
      if (op == "~") {
        visit_for_int(node->receiver());
        __ move(R1, R0);
        __ move_imm(R0, -1);
        __ alu(SUB, R0, R0, R1);
        return INT;
      }
      if (op == "abs") {
        visit_for_int(node->receiver());
        auto done = __ new_label();
        __ jump_if_less(done, 0x8000);
        __ move(R1, R0);
        __ move_imm(R0, 0);
        call_helper(&subtract_, node->range());
        __ bind(done);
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
        if (op == "+") {
          call_helper(&add_, node->range());
        } else if (op == "-") {
          call_helper(&subtract_, node->range());
        } else if (op == "&") {
          __ alu(AND, R0, R0, R1);
        } else if (op == "|") {
          __ alu(OR, R0, R0, R1);
        } else {
          // `a ^ b` is the same as `(a | b) - (a & b)`.
          __ alu(OR, R2, R0, R1);
          __ alu(AND, R0, R0, R1);
          __ alu(SUB, R0, R2, R0);
        }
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
        __ store(R0, resource->slot);
      } else {
        __ load(R0, resource->slot);
      }
      return INT;

    case Resource::PIN: {
      int bit = RTC_GPIO_SHIFT + resource->index;
      if (name == "get") {
        if (!resource->is_input) {
          error(node->range(), "ULP code: the pin must be opened with '--input'");
          return INT;
        }
        __ read_bit(RTC_IO, RTC_GPIO_IN, bit);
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
          __ write_bit(RTC_IO, constant.value != 0 ? RTC_GPIO_OUT_W1TS : RTC_GPIO_OUT_W1TC, bit, 1);
          return NONE;
        }
        visit_for_int(arguments[0]);
        auto low = __ new_label();
        auto done = __ new_label();
        __ jump_if_less(low, 1);
        __ write_bit(RTC_IO, RTC_GPIO_OUT_W1TS, bit, 1);
        __ jump(done);
        __ bind(low);
        __ write_bit(RTC_IO, RTC_GPIO_OUT_W1TC, bit, 1);
        __ bind(done);
        return NONE;
      }
      break;
    }

    case Resource::ADC:
      if (name != "get") break;
      __ adc(R0, resource->index);
      return INT;

    case Resource::I2C: {
      bool is_start_read = name == "start-read";
      if (is_start_read || name == "start-write") {
        visit_for_int(arguments[0]);
        // The byte is in the lower 8 bits. The helper ignores the others.
        __ alu_imm(LSH, R0, R0, 1);
        if (is_start_read) __ alu_imm(OR, R0, R0, 1);
        call_helper(&resource->i2c_start, Source::Range::invalid());
        return BOOL;
      }
      if (name == "write") {
        visit_for_int(arguments[0]);
        call_helper(&resource->i2c_write, Source::Range::invalid());
        return BOOL;
      }
      if (name == "read") {
        if (arguments.length() == 0 || arguments[0]->is_LiteralNull()) {
          __ move_imm(R0, 0);
        } else {
          check_kind(arguments[0]->range(), BOOL, visit_for_value(arguments[0]));
        }
        call_helper(&resource->i2c_read, Source::Range::invalid());
        return INT;
      }
      if (name == "stop") {
        call_helper(&resource->i2c_stop, Source::Range::invalid());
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

  auto limit = __ new_local();
  auto counter = __ new_local();
  // Bias the limit, so that the loop only needs an unsigned comparison.
  // The counter is always positive. By setting its highest bit it is biased.
  __ alu_imm(ADD, R0, R0, 0x8000);
  __ store(R0, limit);
  __ move_imm(R0, 0);
  __ store(R0, counter);
  auto loop = __ new_label();
  auto next = __ new_label();
  auto done = __ new_label();
  __ bind(loop);
  __ load(R1, counter);
  __ load(R2, limit);
  __ alu_imm(ADD, R0, R1, 0x8000);
  __ alu(SUB, R0, R0, R2);
  auto body = __ new_label();
  __ jump(body, CARRY);
  __ jump(done);
  __ bind(body);
  if (block->parameters().length() == 1) {
    auto parameter = block->parameters()[0];
    // The block might be compiled more than once.
    auto slot = __ new_local();
    variables_[parameter] = { INT, slot, null, null };
    __ store(R1, slot);
  } else if (block->parameters().length() > 1) {
    error(block->range(), "ULP code: unsupported block");
  }
  frames_.push_back({ Frame::BLOCK, next, NONE });
  visit_for_effect(block->body());
  frames_.pop_back();
  __ bind(next);
  __ load(R0, counter);
  __ alu_imm(ADD, R0, R0, 1);
  __ store(R0, counter);
  __ jump(loop);
  __ bind(done);
  return NONE;
}

void UlpCompiler::visit_min_max(ir::CallStatic* node, bool is_min) {
  auto left = node->arguments()[0];
  auto right = node->arguments()[1];
  auto left_slot = __ new_local();
  auto right_slot = __ new_local();
  visit_for_int(left);
  __ store(R0, left_slot);
  visit_for_int(right);
  __ store(R0, right_slot);
  __ load(R1, left_slot);
  __ alu_imm(ADD, R0, R0, 0x8000);
  __ alu_imm(ADD, R1, R1, 0x8000);
  __ alu(SUB, R0, R1, R0);
  // There was a borrow if the left value is smaller.
  auto left_is_smaller = __ new_label();
  auto done = __ new_label();
  __ jump(left_is_smaller, CARRY);
  __ load(R0, is_min ? right_slot : left_slot);
  __ jump(done);
  __ bind(left_is_smaller);
  __ load(R0, is_min ? left_slot : right_slot);
  __ bind(done);
}

void UlpCompiler::visit_wait(ir::CallStatic* node) {
  auto argument = node->arguments()[0];
  ConstantValue constant;
  if (!try_constant(argument, &constant) ||
      constant.kind != INT || constant.value < 1 || constant.value > 10000) {
    error(argument->range(), "ULP code: the argument must be a constant in the range 1 to 10000");
    return;
  }
  int cycles = static_cast<int>(constant.value) * CYCLES_PER_US;
  int chunks = cycles / MAX_WAIT_CYCLES;
  int rest = cycles % MAX_WAIT_CYCLES;
  if (chunks > 0) {
    auto loop = __ new_label();
    __ move_imm(R0, chunks);
    __ bind(loop);
    __ wait(MAX_WAIT_CYCLES);
    __ alu_imm(SUB, R0, R0, 1);
    __ jump_if_greater_equal(loop, 1);
  }
  if (rest > 0) __ wait(rest);
}

void UlpCompiler::yield() {
  auto resume = __ new_label();
  __ move_label(R0, resume);
  __ jump(pause_);
  __ bind(resume);
}

UlpCompiler::Function* UlpCompiler::function_for(ir::Method* method, Source::Range range) {
  auto probe = functions_.find(method);
  if (probe != functions_.end()) return probe->second;

  const char* name = method->name().c_str();
  std::unique_ptr<Function> function(new Function());
  function->method = method;
  function->entry = __ new_label();
  function->return_address = __ new_local();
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
    auto slot = __ new_local();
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
    yield();
    return NONE;
  }
  if (library_.is_function(method, "wake-main")) {
    __ move_imm(R0, 1);
    __ store(R0, header_slot(HEADER_WAKE_PENDING));
    return NONE;
  }
  if (library_.is_function(method, "wait-us")) {
    visit_wait(node);
    return NONE;
  }
  if (library_.is_function(method, "int16")) {
    // The named arguments are sorted.
    ASSERT(arguments.length() == 2);
    auto high = __ new_local();
    visit_for_int(arguments[0]);
    __ alu_imm(LSH, R0, R0, 8);
    __ store(R0, high);
    visit_for_int(arguments[1]);
    __ alu_imm(AND, R0, R0, 0xff);
    __ load(R1, high);
    __ alu(OR, R0, R0, R1);
    return INT;
  }
  if (library_.is_core_function(method, "throw")) {
    // The value isn't available for the main processor, but the location is.
    if (!arguments[0]->is_Literal()) {
      error(arguments[0]->range(), "ULP code: only literals can be thrown");
      return NONE;
    }
    if (thrown_ == -1) thrown_ = __ new_label();
    auto label = __ new_label();
    __ move_label(R2, label);
    __ jump(thrown_);
    __ bind(label);
    mark_location(node->range());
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

  // The evaluation of an argument might call the same function. The parameters
  // must thus only be written when all arguments have been evaluated.
  std::vector<Slot> temporaries;
  int count = arguments.length();
  for (int i = 0; i < count; i++) {
    Kind expected = variables_[method->parameters()[i]].kind;
    // Local variables could be changed by a later argument, so only the last one
    // can be handled directly.
    check_kind(arguments[i]->range(), expected, visit_for_value(arguments[i]));
    if (i == count - 1) {
      __ store(R0, function->parameters[i]);
    } else {
      auto temporary = __ new_local();
      __ store(R0, temporary);
      temporaries.push_back(temporary);
    }
  }
  for (int i = 0; i < count - 1; i++) {
    __ load(R0, temporaries[i]);
    __ store(R0, function->parameters[i]);
  }
  call_helper(&function->entry, Source::Range::invalid());
  return function->return_kind;
}

Kind UlpCompiler::visit_typecheck(ir::Typecheck* node, bool for_effect) {
  if (!node->is_as_check()) {
    error(node->range(), "ULP code: type checks aren't supported");
    return BOOL;
  }
  // The checks for parameters are only executed for their effect.
  if (for_effect && node->expression()->is_ReferenceLocal()) return NONE;
  if (node->expression()->is_LiteralNull()) {
    // At the end of functions. The compiler already checked that this code
    // can't be reached.
    return NONE;
  }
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
      // The kind is determined by the first assignment.
      kind = UNKNOWN;
    }
    variables_[local] = { kind, __ new_local(), null, null };
    return NONE;
  }
  if (right->is_LiteralNull()) {
    error(node->range(), "ULP code: 'null' isn't supported");
    return NONE;
  }
  kind = visit_for_value(right);
  auto slot = __ new_local();
  variables_[local] = { kind, slot, null, null };
  __ store(R0, slot);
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
  __ store(R0, variable->slot);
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
  __ load(R0, variable->slot);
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
  auto yes = __ new_label();
  auto no = __ new_label();
  auto done = __ new_label();
  visit_for_control(node->condition(), yes, no);
  __ bind(yes);
  Kind yes_kind = visit(node->yes(), for_effect);
  bool has_else = !node->no()->is_LiteralNull() && !node->no()->is_Nop();
  if (has_else) __ jump(done);
  __ bind(no);
  Kind no_kind = NONE;
  if (has_else) no_kind = visit(node->no(), for_effect);
  __ bind(done);
  if (for_effect) return NONE;
  // If only one of the branches has a value, then the node doesn't have one.
  if (yes_kind == NONE || no_kind == NONE) return NONE;
  check_kind(node->range(), yes_kind, no_kind);
  return yes_kind;
}

void UlpCompiler::visit_while(ir::While* node) {
  auto entry = __ new_label();
  auto body = __ new_label();
  auto update = __ new_label();
  auto done = __ new_label();
  __ bind(entry);
  visit_for_control(node->condition(), body, done);
  __ bind(body);
  loops_.push_back({ done, update });
  visit_for_effect(node->body());
  loops_.pop_back();
  __ bind(update);
  visit_for_effect(node->update());
  __ jump(entry);
  __ bind(done);
}

void UlpCompiler::visit_return(ir::Return* node) {
  int index = node->depth() == -1 ? 0 : static_cast<int>(frames_.size()) - 1 - node->depth();
  ASSERT(index >= 0);
  auto frame = frames_[index];
  auto value = node->value();
  // A missing value is represented as `null`.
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
  __ jump(frame.end);
}

Kind UlpCompiler::visit(ir::Expression* node, bool for_effect) {
  // Once there is an error, the result isn't used anymore.
  if (has_error_) return for_effect ? NONE : INT;

  ConstantValue constant;
  if (try_constant(node, &constant)) {
    int value = check_int16(node->range(), constant.value);
    if (!for_effect) __ move_imm(R0, value);
    return constant.kind;
  }
  if (node->is_Sequence()) return visit_sequence(node->as_Sequence(), for_effect);
  if (node->is_Nop() || node->is_LiteralNull()) {
    if (!for_effect && node->is_LiteralNull() ) return NONE;
    return NONE;
  }
  if (node->is_If()) return visit_if(node->as_If(), for_effect);
  if (node->is_Not() || node->is_LogicalBinary()) return control_to_value(node);
  if (node->is_While()) {
    visit_while(node->as_While());
    return NONE;
  }
  if (node->is_LoopBranch()) {
    ASSERT(!loops_.empty());
    auto loop = loops_.back();
    __ jump(node->as_LoopBranch()->is_break() ? loop.break_label : loop.continue_label);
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

// ---------------------------------------------------------------------------
// The runtime.

void UlpCompiler::emit_entry() {
  auto ended = __ new_label();
  __ bind(entry_);
  __ move_imm(R3, 0);
  __ load(R0, header_slot(HEADER_STATUS));
  // If the program has ended, then the timer only runs to deliver a wakeup.
  __ jump_if_greater_equal(ended, 1);
  __ load(R0, header_slot(HEADER_RESUME));
  __ jump_register(R0);

  // Pauses the program. The address where it should continue is in R0.
  __ bind(pause_);
  __ store(R0, header_slot(HEADER_RESUME));
  auto halt = __ new_label();
  auto no_wake = __ new_label();
  __ bind(ended);
  __ load(R0, header_slot(HEADER_WAKE_PENDING));
  __ jump_if_less(no_wake, 1);
  // The request can only be delivered when the main processor sleeps.
  __ read_bit(RTC_CNTL, RTC_CNTL_LOW_POWER_ST, RTC_CNTL_READY_FOR_WAKEUP_BIT);
  __ jump_if_less(halt, 1);
  __ store(R3, header_slot(HEADER_WAKE_PENDING));
  __ wake();
  __ bind(no_wake);
  __ load(R0, header_slot(HEADER_STATUS));
  __ jump_if_less(halt, 1);
  // The program has ended and there is nothing to do anymore.
  __ write_bit(RTC_CNTL, RTC_CNTL_STATE0, RTC_CNTL_ULP_TIMER_ENABLE_BIT, 0);
  __ bind(halt);
  __ halt();
}

void UlpCompiler::emit_helpers() {
  if (add_ != -1) {
    // Checked addition: R0 = R0 + R1.
    // Both operands are biased by 0x8000. The biased sum has an excess of
    // 0x10000 which is exactly the carry. The result is thus correct if the
    // carry is set and the result positive, or the carry isn't set, and the
    // result is negative.
    if (overflow_ == -1) overflow_ = __ new_label();
    auto carry = __ new_label();
    auto done = __ new_label();
    __ bind(add_);
    __ alu_imm(ADD, R0, R0, 0x8000);
    __ alu_imm(ADD, R1, R1, 0x8000);
    __ alu(ADD, R0, R0, R1);
    __ jump(carry, CARRY);
    __ jump_if_less(overflow_, 0x8000);
    __ jump_register(R2);
    __ bind(carry);
    __ jump_if_greater_equal(overflow_, 0x8000);
    __ bind(done);
    __ jump_register(R2);
  }
  if (subtract_ != -1) {
    // Checked subtraction: R0 = R0 - R1.
    // There is a borrow if the result is negative.
    if (overflow_ == -1) overflow_ = __ new_label();
    auto borrow = __ new_label();
    __ bind(subtract_);
    __ alu_imm(ADD, R0, R0, 0x8000);
    __ alu_imm(ADD, R1, R1, 0x8000);
    __ alu(SUB, R0, R0, R1);
    __ jump(borrow, CARRY);
    __ jump_if_greater_equal(overflow_, 0x8000);
    __ jump_register(R2);
    __ bind(borrow);
    __ jump_if_less(overflow_, 0x8000);
    __ jump_register(R2);
  }
  for (auto& resource : resources_) {
    if (resource->kind == Resource::I2C) emit_i2c(resource.get());
  }
  auto fail = __ new_label();
  if (overflow_ != -1) {
    __ bind(overflow_);
    __ move_imm(R0, STATUS_OVERFLOW);
    __ jump(fail);
  }
  if (thrown_ != -1) {
    __ bind(thrown_);
    __ move_imm(R0, STATUS_THROWN);
    __ jump(fail);
  }
  if (overflow_ != -1 || thrown_ != -1) {
    // Report the error, and wake the main processor so that it can handle it.
    __ bind(fail);
    __ store(R2, header_slot(HEADER_ERROR_POSITION));
    __ move_imm(R1, 1);
    __ store(R1, header_slot(HEADER_WAKE_PENDING));
    __ jump(finish_);
  }
  __ bind(end_);
  __ move_imm(R0, STATUS_ENDED);
  __ bind(finish_);
  __ store(R0, header_slot(HEADER_STATUS));
  // The resume address isn't used anymore.
  __ jump(pause_);
}

// The output of the pins is always 0. The lines are changed by enabling and
// disabling the output.
void UlpCompiler::sda(Resource* resource, bool high) {
  __ write_bit(RTC_IO,
               high ? RTC_GPIO_ENABLE_W1TC : RTC_GPIO_ENABLE_W1TS,
               RTC_GPIO_SHIFT + resource->index,
               1);
}

void UlpCompiler::scl(Resource* resource, bool high) {
  __ write_bit(RTC_IO,
               high ? RTC_GPIO_ENABLE_W1TC : RTC_GPIO_ENABLE_W1TS,
               RTC_GPIO_SHIFT + resource->scl_index,
               1);
}

void UlpCompiler::emit_i2c(Resource* resource) {
  auto r = resource;
  if (r->i2c_start != -1 && r->i2c_write == -1) r->i2c_write = __ new_label();

  if (r->i2c_start != -1) {
    // Creates a (repeated) start condition, and then continues with the write of
    // the address byte.
    __ bind(r->i2c_start);
    sda(r, true);
    __ wait(I2C_DELAY_CYCLES);
    scl(r, true);
    __ wait(I2C_DELAY_CYCLES);
    sda(r, false);
    __ wait(I2C_DELAY_CYCLES);
    scl(r, false);
  }
  if (r->i2c_write != -1) {
    // Writes the lower 8 bits of R0. Returns whether there was an acknowledge.
    auto loop = __ new_label();
    auto one = __ new_label();
    auto clock = __ new_label();
    __ bind(r->i2c_write);
    __ alu_imm(LSH, R0, R0, 8);
    __ stage_reset();
    __ bind(loop);
    __ jump_if_greater_equal(one, 0x8000);
    sda(r, false);
    __ jump(clock);
    __ bind(one);
    sda(r, true);
    __ bind(clock);
    __ wait(I2C_DELAY_CYCLES);
    scl(r, true);
    __ wait(I2C_DELAY_CYCLES);
    scl(r, false);
    __ alu_imm(LSH, R0, R0, 1);
    __ stage_increment();
    __ jump_if_stage_less(loop, 8);
    sda(r, true);
    __ wait(I2C_DELAY_CYCLES);
    scl(r, true);
    __ wait(I2C_DELAY_CYCLES);
    __ read_bit(RTC_IO, RTC_GPIO_IN, RTC_GPIO_SHIFT + r->index);
    scl(r, false);
    // An acknowledge is a 0.
    __ move_imm(R1, 1);
    __ alu(SUB, R0, R1, R0);
    __ jump_register(R2);
  }
  if (r->i2c_read != -1) {
    // Reads 8 bits. R0 is 1 if this is the last byte.
    auto loop = __ new_label();
    auto last = __ new_label();
    __ bind(r->i2c_read);
    // R3 is used as additional register, and must be set to 0 again.
    __ move(R3, R0);
    __ move_imm(R1, 0);
    sda(r, true);
    __ stage_reset();
    __ bind(loop);
    __ wait(I2C_DELAY_CYCLES);
    scl(r, true);
    __ wait(I2C_DELAY_CYCLES);
    __ read_bit(RTC_IO, RTC_GPIO_IN, RTC_GPIO_SHIFT + r->index);
    scl(r, false);
    __ alu_imm(LSH, R1, R1, 1);
    __ alu(OR, R1, R1, R0);
    __ stage_increment();
    __ jump_if_stage_less(loop, 8);
    __ move(R0, R3);
    __ move_imm(R3, 0);
    __ jump_if_greater_equal(last, 1);
    sda(r, false);
    __ bind(last);
    __ wait(I2C_DELAY_CYCLES);
    scl(r, true);
    __ wait(I2C_DELAY_CYCLES);
    scl(r, false);
    sda(r, true);
    __ move(R0, R1);
    __ jump_register(R2);
  }
  if (r->i2c_stop != -1) {
    __ bind(r->i2c_stop);
    sda(r, false);
    __ wait(I2C_DELAY_CYCLES);
    scl(r, true);
    __ wait(I2C_DELAY_CYCLES);
    sda(r, true);
    __ wait(I2C_DELAY_CYCLES);
    __ jump_register(R2);
  }
}

// ---------------------------------------------------------------------------
// The program.

void UlpCompiler::compile_function(Function* function) {
  current_function_ = function;
  auto end = __ new_label();
  __ bind(function->entry);
  __ store(R2, function->return_address);
  ASSERT(frames_.empty() && loops_.empty());
  frames_.push_back({ Frame::FUNCTION, end, function->return_kind });
  if (function->method->has_body()) visit_for_effect(function->method->body());
  frames_.pop_back();
  __ bind(end);
  __ load(R2, function->return_address);
  __ jump_register(R2);
  current_function_ = null;
}

/// All variables of a function are static. Recursive functions would
/// overwrite their own variables.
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
    // If the type isn't known to be a boolean, then it is checked at runtime that
    // the value is an integer.
    Kind kind;
    if (!kind_from_type(local->type(), &kind)) kind = INT;
    Slot slot = { Slot::CAPTURED, static_cast<int>(captured_.size()) };
    variables_[local] = { kind, slot, null, null };
    captured_.push_back(local);
  }

  entry_ = __ new_label();
  end_ = __ new_label();
  pause_ = __ new_label();
  finish_ = __ new_label();
  auto start = __ new_label();

  emit_entry();
  __ bind(start);
  frames_.push_back({ Frame::LAMBDA, end_, NONE });
  visit_for_effect(code->body());
  frames_.pop_back();
  __ jump(end_);
  // The queue grows while the functions are compiled.
  for (size_t i = 0; i < function_queue_.size() && !has_error_; i++) {
    compile_function(function_queue_[i].get());
  }
  for (size_t i = 0; i < function_queue_.size() && !has_error_; i++) {
    check_recursion(function_queue_[i].get());
  }
  if (has_error_) return null;
  emit_helpers();

  auto words = assembler_.assemble(shared_count_, static_cast<int>(captured_.size()), entry_);
  if (words.size() > MEMORY_WORDS) {
    error(lambda_->range(),
          "ULP code: the program is too big. It needs %d words, but only %d are available",
          static_cast<int>(words.size()),
          MEMORY_WORDS);
    return null;
  }
  words[HEADER_RESUME] = __ label_address(start);
  return build_image(words);
}

ir::Expression* UlpCompiler::call_library(const char* name,
                                          const std::vector<ir::Expression*>& arguments) {
  auto range = lambda_->range();
  auto target = _new ir::ReferenceMethod(library_.function(name), range);
  auto list = ListBuilder<ir::Expression*>::allocate(static_cast<int>(arguments.size()));
  for (int i = 0; i < list.length(); i++) list[i] = arguments[i];
  return _new ir::CallStatic(target, CallShape(list.length()), list, range);
}

/// Creates the calls that construct the image of the program.
ir::Expression* UlpCompiler::build_image(const std::vector<uint32>& words) {
  auto range = lambda_->range();
  auto bytes = ListBuilder<uint8>::allocate(static_cast<int>(words.size()) * 4);
  for (size_t i = 0; i < words.size(); i++) {
    for (int j = 0; j < 4; j++) bytes[i * 4 + j] = (words[i] >> (8 * j)) & 0xff;
  }
  // This call is executed before any of the pins is opened. It throws if the
  // device can't run the program.
  auto result = call_library("image_", {
    _new ir::LiteralByteArray(bytes, range),
    _new ir::LiteralBoolean(is_spawn_, range),
  });

  // Mapping from addresses to source locations.
  std::map<std::string, std::vector<uint8>> tables;
  for (auto& entry : locations_) {
    auto location = source_manager_->compute_location(entry.position);
    auto& table = tables[location.source->error_path()];
    int address = __ label_address(entry.label);
    int line = Utils::min(location.line_number, 0xffff);
    table.push_back(address & 0xff);
    table.push_back(address >> 8);
    table.push_back(line & 0xff);
    table.push_back(line >> 8);
  }
  for (auto& entry : tables) {
    auto path = Symbol::synthetic(entry.first);
    auto table = ListBuilder<uint8>::allocate(static_cast<int>(entry.second.size()));
    for (int i = 0; i < table.length(); i++) table[i] = entry.second[i];
    result = call_library("add-location_", {
      result,
      _new ir::LiteralString(path.c_str(), static_cast<int>(entry.first.size()), range),
      _new ir::LiteralByteArray(table, range),
    });
  }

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
  for (auto local : captured_) {
    bool is_bool = variables_[local].kind == BOOL;
    result = call_library(is_bool ? "add-captured-bool_" : "add-captured-int_", {
      result,
      _new ir::ReferenceLocal(local, depths.at(local), range),
    });
  }
  return result;
}

#undef __

/// Finds all calls to `ulp.spawn` and compiles their lambdas.
class UlpVisitor : public ir::ReplacingVisitor {
 public:
  UlpVisitor(const UlpLibrary& library, SourceManager* source_manager, Diagnostics* diagnostics)
      : library_(library)
      , source_manager_(source_manager)
      , diagnostics_(diagnostics) {}

  ir::Node* visit_AssignmentDefine(ir::AssignmentDefine* node) {
    auto result = ReplacingVisitor::visit_AssignmentDefine(node);
    // If a call has named arguments, then the arguments are first assigned to
    // temporary variables.
    auto local = node->local();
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
    UlpCompiler compiler(lambda->as_Lambda(), is_spawn, library_, source_manager_, diagnostics_);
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
