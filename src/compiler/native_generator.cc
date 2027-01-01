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

#include "native_generator.h"

#include "native_code_writer.h"

#include "propagation/type_database.h"

#include "../bytecodes.h"
#include "../flags.h"
#include "../interpreter.h"
#include "../native.h"
#include "native_abi_source.h"
#include "../objects_inline.h"
#include "../primitive.h"
#include "../program.h"

#include <algorithm>
#include <cstdlib>
#include <cstring>
#include <map>
#include <utility>
#include <iterator>
#include <vector>
#include <set>
#include <sstream>
#include <tuple>

namespace toit {
namespace compiler {

#define BYTECODE_LENGTH(name, length, format, print) length,
static const int opcode_length[] { BYTECODES(BYTECODE_LENGTH) -1 };
#undef BYTECODE_LENGTH

// Generates C++ for a program. Each basic block of bytecodes becomes a function
// that ends in a tail call, and the top of the stack is in a register.
//
// This happens in two passes. The analysis finds out what can run, which basic
// blocks that leaves, what is hot and what to inline, and nothing changes after
// that. Emitting the code just reads the results, so the two passes can't
// disagree on the shape of the code.
//
// While emitting a block, values that are cheap to get to are tracked instead of
// being written to the stack, and known floats stay unboxed. That lets
// the operations work directly on them. See keep_on_top for how they get written.
class NativeGenerator : private NativeCodeWriter {
 public:
  NativeGenerator(Program* program, TypeDatabase* types, std::vector<int> methods);

  std::string generate();

 private:
  // The result of analyzing the code of a method, which is all that the
  // emission of the code goes by.
  struct BasicBlock {
    uint8* end;
    bool falls_through;       // Continues at the end without a jump in the code of the last bytecode.
    bool has_label;           // Something other than the code of the method can get here.
    int entries;              // The number of places in the method that get here.
    uint8* last_entry;        // The bytecode that gets here. Fall-throughs are from the last in a block.
    bool is_nested;           // Emitted where it's entered, so it isn't a function.
    bool is_hot;              // Part of a loop.
    uint8* last;              // The last bytecode.
    std::vector<uint8*> successors;
  };

  // A call that is replaced by the code of what it calls.
  struct InlinedCall {
    int field;        // The field of an accessor or -1.
    bool can_be_null;
    int leaf;         // The method of a leaf or -1.
    bool is_primitive;
  };

  // The primitives that are done without a call if we know the type of the
  // number that they are for.
  enum NumberPrimitive {
    NOT_INLINED,
    TO_FLOAT,
    NEGATE,
    SQUARE_ROOT,
  };

  struct MethodInfo {
    Method method;
    uint8* end;
    std::set<uint8*> reachable;
    std::map<uint8*, BasicBlock> blocks;
    // Comparisons of integers that are done as a part of the branch that follows them.
    std::set<uint8*> merged_comparisons;
    std::map<uint8*, InlinedCall> inlined_calls;
    // Float operations that can overwrite an operand instead of allocating.
    // The value is the index of the operand on the stack.
    std::map<uint8*, int> reused_floats;
    bool has_inlined_calls;
    // Code in loops is hot. The whole method is hot if it's recursive or if a
    // loop calls it.
    bool is_hot;
    bool has_loops;
  };

  Program* const program_;
  TypeDatabase* const types_;
  std::vector<MethodInfo> methods_;
  std::set<int> method_ids_;
  std::set<int> dead_blocks_;  // Blocks that are only called with too few arguments.
  // The code following a call can be gone, but we still need something to
  // use as the return address, because it tells us where the call is.
  std::set<uint8*> dead_continuations_;
  std::set<uint8*> return_points_;
  std::set<int> branch_targets_;  // Absolute bcis of non-local branch targets.
  uint8* current_end_ = null;
  int nesting_ = 0;

  int bci(uint8* bcp) const { return program_->absolute_bci_from_bcp(bcp); }
  int method_id(Method method) const { return bci(method.header_bcp()); }

  // The labels of the generated functions. The method functions check the stack
  // and fall into the code of the method.
  std::string method_label(int id) const {
    if (method_ids_.count(id) == 0) return "NativeRuntime::illegal";
    return "m" + std::to_string(id);
  }
  std::string method_label(Method method) const { return method_label(method_id(method)); }
  std::string virtual_label(int id) const { return "v" + std::to_string(id); }

  std::vector<uint8> pruned_bytecodes_;
  std::map<int, int> pruned_ids_;
  std::map<int, int> pruned_branch_targets_;
  std::string block_entry_label(int id) const {
    return "e" + std::to_string(id);
  }
  std::string label(uint8* bcp) const {
    // The optimizer can remove the code after calls that don't return.
    if (dead_continuations_.count(bcp) != 0) return "d" + std::to_string(bci(bcp));
    if (bcp == current_end_) return "NativeRuntime::illegal";
    return "b" + std::to_string(bci(bcp));
  }

  // What the propagated types tell us about the two operands of a binary operation.
  struct Operands {
    bool left_is_smi = false;
    bool right_is_smi = false;
    bool can_be_smis = true;
    // Even if we don't know that the integers are smis, knowing that
    // they are integers means that there is no Toit code to run.
    bool are_ints = false;
    // Whether the types are precise enough for us to believe that the
    // inlined path will be taken. If the operand could be pretty much
    // anything, it isn't worth paying for code that may never run.
    bool is_likely = false;
    // Floats need no checks if we know that it's what they are, and it's
    // only worth checking for them if it can be the case for both of them.
    bool are_floats = false;
    bool can_be_floats = false;
    bool are_smis() const { return left_is_smi && right_is_smi; }
  };
  Operands operands(uint8* bcp) const;
  // The condition for the operands being smis; empty if they always are.
  std::string smi_check(const Operands& operands, const std::string& left = "STACK_AT(1)", const std::string& right = "STACK_AT(0)") const;
  bool is_smi_type(TypeSet type) const;
  bool is_int_type(TypeSet type) const;

  // Identifies a selector and its arity for the check in the virtual entries.
  static intptr_t virtual_key(int selector_offset, int stack_offset) {
    return static_cast<intptr_t>(selector_offset) << 8 | stack_offset;
  }
  bool has_virtual_entry(int id) const { return virtual_entries_.count(id) != 0; }
  std::set<int> virtual_entries_;

  bool ends_block(uint8* bcp) const;
  bool stays_in_block(uint8* bcp) const;
  // The code that follows calls that don't return isn't needed.
  bool is_dead_continuation(uint8* bcp, uint8* next) const;

  void compute_pruned_bytecodes(const std::vector<int>& methods);
  void update_program();
  int pruned_id(int id) const { return pruned_ids_.at(id); }
  int pruned_entry(int id) const { return pruned_id(id) + Method::entry_offset(); }
  int pruned_branch_target(int target);

  int accessor_field(uint8* bcp, bool* can_be_null) const;
  int getter_field(Method target) const;
  int setter_field(Method target) const;
  bool emit_inlined_accessor(uint8* bcp, uint8* next);

  void find_branch_targets();
  void find_reachable(MethodInfo* info);
  void find_blocks(MethodInfo* info);
  void find_nested_blocks(MethodInfo* info);
  void find_inlined_calls(MethodInfo* info);
  static int max_height(const MethodInfo& info);
  static int stack_use(const MethodInfo& info);
  void find_float_temporaries(MethodInfo* info);
  void find_successors(MethodInfo* info);
  bool branches_after_comparison(uint8* next) const;
  void find_hot_code(MethodInfo* info);
  void find_hot_methods();
  bool is_hot_code(const MethodInfo& info, uint8* bcp) const;
  const char* attributes(const MethodInfo& info, uint8* bcp) const;
  void emit_declarations();
  void emit_primitive_declarations();
  void emit_tables();
  void emit_method(const MethodInfo& info);
  void emit_block_entry(Method method, bool is_dead);
  void emit_block(const MethodInfo& info, uint8* begin);
  void emit_opcode(const MethodInfo& info, uint8* bcp);

  void push(const std::string& value) { line("PUSH(" + value + ");"); }
  void drop(int count) { line(cat("DROP(", count, ");")); }
  void drop_push(int count, const std::string& value) { line(cat("DROP_PUSH(", count, ", ", value, ");")); }
  void stack_at_put(int index, const std::string& value) { line(cat("STACK_AT_PUT(", index, ", ", value, ");")); }
  void spill() { line("SPILL();"); }
  void reload() { line("RELOAD();"); }
  void tail_call(const std::string& target) { line("NATIVE_TAIL " + target + "(NATIVE_ARGS);"); }
  template<typename X, typename Y>
  void tail_call(const std::string& target, const X& x, const Y& y, const std::string& t) {
    line(cat("NATIVE_TAIL ", target, "(sp, c, ", x, ", ", y, ", ", t, ");"));
  }
  template<typename Y>
  void emit_runtime(const char* helper, const std::string& x, const Y& y) {
    spill();
    tail_call(cat("NativeRuntime::", helper), x, y, "t");  // Unused, but setting it takes code.
  }
  void emit_result_if(const std::string& condition, int count, uint8* next);

  // Within a block, loading locals and constants doesn't need any code until
  // something needs the values on the stack. The tracked values go on top of
  // the real stack, which doesn't change while there are any, except that the
  // elements that are dropped first are still there until they are written.
  struct TrackedValue {
    int slot;          // The element of the real stack or -1.
    std::string text;  // The value if it isn't on the stack.
    bool is_double;    // The value is a double that hasn't been boxed.
    int outer;         // The slot holds a block and this is the local in its frame, or -1.
    std::string at(int adjustment) const {
      if (slot < 0) return text;
      if (outer < 0) return stack_at(slot + adjustment);
      return cat("NativeRuntime::from_block(c, ", stack_at(slot + adjustment), ")[", outer, "]");
    }
  };
  std::vector<TrackedValue> tracked_;
  int pending_drops_ = 0;
  int double_count_ = 0;

  void track(const std::string& text);
  void track_local(int index);
  void pop_tracked(int count);
  int keep_on_top(int count, bool allow_doubles = false);
  void flush_stack();
  std::string operand(int index, int kept) const;
  std::string double_operand(int index, int kept) const;
  void emit_box(const std::string& value);
  void emit_int_operation(uint8* bcp, Opcode opcode, const char* helper);
  void emit_float_operation(uint8* bcp, const char* float_op);
  bool uses_tracked_stack(const MethodInfo& info, uint8* bcp) const;
  std::string pop_for_branch();
  std::string truth_of(uint8* bcp, const std::string& value) const;
  bool needs_write_barrier(uint8* bcp, int index) const;
  bool next_is_float_operation(uint8* next) const;
  void emit_loop_intrinsic(uint8* bcp, uint8* next, bool is_array);
  void emit_store_field(const char* instance, int field, bool needs_barrier);
  void emit_load_field(int field);

  void declare(const char* attributes, const std::string& name);
  void emit_goto(uint8* target);
  void emit_frame(const std::string& return_address, bool is_hot);
  void emit_call(int id, uint8* next);
  void emit_runtime_next(const char* helper, uint8* next, word y);
  typedef std::tuple<int, int, bool> VirtualThunk;
  std::set<VirtualThunk> virtual_thunks_;
  std::string thunk_label(const VirtualThunk& thunk) const {
    return "v" + std::to_string(std::get<0>(thunk)) + "_" + std::to_string(std::get<1>(thunk)) +
        (std::get<2>(thunk) ? "_s" : "");
  }
  bool is_hot_site(uint8* bcp) const { return is_hot_code(*current_info_, bcp); }
  const MethodInfo* current_info_ = null;
  std::string class_id_expression(const std::string& receiver, bool can_be_smi) const;
  bool emit_direct_calls(uint8* bcp, uint8* next, int stack_offset, int selector_offset);
  bool find_targets(uint8* bcp, int stack_offset, int selector_offset, std::set<int>* targets, bool* can_be_null) const;
  bool is_leaf(Method method) const;
  bool find_call_targets(uint8* bcp, std::set<int>* targets, bool* can_be_null) const;
  int leaf_target(uint8* bcp) const;
  bool is_inlined_call(uint8* bcp) const {
    bool is_float = false;
    return leaf_target(bcp) >= 0 || number_primitive(bcp, &is_float) != NOT_INLINED;
  }
  bool emit_inlined_leaf(const MethodInfo& info, uint8* bcp);
  NumberPrimitive number_primitive(uint8* bcp, bool* is_float) const;
  bool emit_number_primitive(uint8* bcp);
  void emit_fast_primitive(int module, int index);
  void emit_virtual(uint8* bcp, uint8* next, int stack_offset, int selector_offset);
  void emit_arithmetic(uint8* bcp, uint8* next, Opcode opcode, const char* helper, const char* float_op = null);
  void emit_relational(uint8* bcp, uint8* next, Opcode opcode, const char* op);
  void emit_bit_operation(uint8* bcp, uint8* next, Opcode opcode, const char* op, const char* helper);
  struct Collection {
    const char* name;
    std::string guard;
  };
  std::vector<Collection> collections_at(uint8* bcp, int stack_offset) const;
  void emit_at(uint8* bcp, uint8* next);
  void emit_at_put(uint8* bcp, uint8* next);
  void emit_size(uint8* bcp, uint8* next);
  void emit_operation(uint8* bcp, uint8* next, Opcode opcode);
  void emit_fast_result(uint8* next, const std::string& result);
  void emit_branch(uint8* target, const std::string& condition, bool is_back, uint8* entry);
  bool has_method(int class_id, int selector_offset) const;
  std::string typecheck_condition(uint8* bcp, const std::string& value, bool is_interface, int encoded) const;
  void emit_is(uint8* bcp, bool is_interface, int encoded);
  void emit_as(uint8* bcp, uint8* next, int stack_offset, bool is_interface, int encoded);
  void emit_tail_frame_move(int height, int outer_arity, int call_arity);
};

NativeGenerator::NativeGenerator(Program* program, TypeDatabase* types, std::vector<int> methods)
    : program_(program)
    , types_(types) {
  std::sort(methods.begin(), methods.end());
  methods.erase(std::unique(methods.begin(), methods.end()), methods.end());
  for (unsigned i = 0; i < methods.size(); i++) {
    if (types->is_dead_method(methods[i])) continue;
    uint8* end = (i + 1 == methods.size())
        ? program->bytecodes.data() + program->bytecodes.length()
        : program->bcp_from_absolute_bci(methods[i + 1]);
    methods_.push_back({ Method(program->bytecodes, methods[i]), end, {}, {}, {}, {}, {}, false, false, false });
    method_ids_.insert(methods[i]);
  }
  find_branch_targets();
  for (auto& info : methods_) {
    find_reachable(&info);
    find_blocks(&info);
    find_hot_code(&info);
  }
  find_hot_methods();
  for (auto& info : methods_) {
    find_inlined_calls(&info);
    find_nested_blocks(&info);
    find_float_temporaries(&info);
  }
  // Global functions are in the dispatch table too, but they have no selector.
  for (int entry : program_->dispatch_table) {
    if (entry < 0 || method_ids_.count(entry) == 0) continue;
    if (Method(program_->bytecodes, entry).selector_offset() >= 0) virtual_entries_.insert(entry);
  }
  compute_pruned_bytecodes(methods);
}

// Native code doesn't need the bytecodes, so the program that goes into the
// snapshot only has the headers of the methods. What used to be the code of a
// method is the original id, so stack traces can use the source map.
void NativeGenerator::compute_pruned_bytecodes(const std::vector<int>& methods) {
  std::set<int> ids(methods.begin(), methods.end());
  for (int entry : program_->dispatch_table) {
    if (entry >= 0) ids.insert(entry);
  }
  auto add_record = [&](const uint8* header, int original_id) {
    if (header == null) {
      pruned_bytecodes_.insert(pruned_bytecodes_.end(), Method::entry_offset(), 0);
    } else {
      pruned_bytecodes_.insert(pruned_bytecodes_.end(), header, header + Method::entry_offset());
    }
    for (int i = 0; i < 4; i++) pruned_bytecodes_.push_back((original_id >> (i * 8)) & 0xff);
  };
  for (int id : ids) {
    pruned_ids_[id] = pruned_bytecodes_.size();
    add_record(program_->bcp_from_absolute_bci(id), id);
  }
  for (auto& info : methods_) {
    if (!info.has_inlined_calls) continue;
    Method(&pruned_bytecodes_[pruned_ids_.at(method_id(info.method))]).set_max_height(max_height(info));
  }
  // Targets of non-local branches only need a record to be found.
  for (int target : branch_targets_) {
    pruned_branch_targets_[target] = pruned_bytecodes_.size() + Method::entry_offset();
    add_record(null, -1);
  }
}

int NativeGenerator::pruned_branch_target(int target) {
  return pruned_branch_targets_.at(target);
}

// Methods with inlined calls check that there is enough stack for one of those
// calls, like the call itself would have done: a frame and the height of an
// accessor or a leaf. Growing the stack can fail, and inlining must not move that
// failure from one of the first calls of a method to a later one that isn't
// inlined, like when a task is only half linked into the list of running tasks.
static const int INLINED_MAX_HEIGHT = 4;  // The heights in methods are multiples of this.
static const int INLINED_STACK_USE = Interpreter::FRAME_SIZE + INLINED_MAX_HEIGHT;

// The height that the generated code of a method can get to. This is also in
// the header of the method, so the runtime grows the stack by enough.
int NativeGenerator::max_height(const MethodInfo& info) {
  return info.method.max_height() + (info.has_inlined_calls ? INLINED_STACK_USE : 0);
}

// The stack that the code of a method checks for when it starts. The top of
// the stack is still in a register at that point.
int NativeGenerator::stack_use(const MethodInfo& info) {
  return max_height(info) + 1;
}

void NativeGenerator::update_program() {
  // The garbage collector must not shrink a stack below what the running
  // method has checked for. Native code can need more than the bytecodes.
  int max_stack_use = program_->global_max_stack_height();
  for (auto& info : methods_) max_stack_use = Utils::max(max_stack_use, stack_use(info));
  program_->set_global_max_stack_height(max_stack_use);
  // Dispatching goes through the generated table, so all the program needs
  // is what it takes to find the entry points.
  int32* entry_points = unvoid_cast<int32*>(malloc(Program::ENTRY_POINTS_COUNT * sizeof(int32)));
  for (int i = 0; i < Program::ENTRY_POINTS_COUNT; i++) {
    int index = program_->entry_point_indexes_[i];
    int entry = index >= 0 ? program_->dispatch_table[index] : -1;
    entry_points[i] = entry >= 0 ? pruned_ids_.at(entry) : -1;
    program_->_set_entry_point_index(i, i);
  }
  program_->set_dispatch_table(List<int32>(entry_points, Program::ENTRY_POINTS_COUNT));
  // The lazily initialized globals know the id of their initializer.
  program_->set_heap_writable(true);
  int initializer_class_id = Smi::value(program_->lazy_initializer_class_id());
  for (int i = 0; i < program_->global_variables.length(); i++) {
    Object* value = program_->global_variables.at(i);
    if (!is_instance(value)) continue;
    Instance* instance = Instance::cast(value);
    if (Smi::value(instance->class_id()) != initializer_class_id) continue;
    instance->at_put_no_write_barrier(0, Smi::from(pruned_ids_.at(Smi::value(instance->at(0)))));
  }
  program_->set_heap_writable(false);
  uint8* bytes = unvoid_cast<uint8*>(malloc(pruned_bytecodes_.size()));
  memcpy(bytes, pruned_bytecodes_.data(), pruned_bytecodes_.size());
  program_->bytecodes = List<uint8>(bytes, pruned_bytecodes_.size());
}

static bool needs_continuation(Opcode opcode) {
  switch (opcode) {
    case LOAD_GLOBAL_VAR_DYNAMIC:
    case LOAD_GLOBAL_VAR_LAZY:
    case LOAD_GLOBAL_VAR_LAZY_WIDE:
    case STORE_GLOBAL_VAR_DYNAMIC:
    case ALLOCATE:
    case ALLOCATE_WIDE:
    case AS_CLASS:
    case AS_CLASS_WIDE:
    case AS_INTERFACE:
    case AS_INTERFACE_WIDE:
    case AS_LOCAL:
    // The code after the loops is for the blocks that they can't call.
    case INTRINSIC_SMI_REPEAT:
    case INTRINSIC_ARRAY_DO:
    case INVOKE_STATIC:
    case INVOKE_BLOCK:
    case INVOKE_VIRTUAL:
    case INVOKE_VIRTUAL_WIDE:
    case INVOKE_VIRTUAL_GET:
    case INVOKE_VIRTUAL_SET:
    case INVOKE_EQ:
    case INVOKE_LT:
    case INVOKE_GT:
    case INVOKE_LTE:
    case INVOKE_GTE:
    case INVOKE_BIT_OR:
    case INVOKE_BIT_XOR:
    case INVOKE_BIT_AND:
    case INVOKE_BIT_SHL:
    case INVOKE_BIT_SHR:
    case INVOKE_BIT_USHR:
    case INVOKE_ADD:
    case INVOKE_SUB:
    case INVOKE_MUL:
    case INVOKE_DIV:
    case INVOKE_MOD:
    case INVOKE_AT:
    case INVOKE_AT_PUT:
    case INVOKE_SIZE:
    case PRIMITIVE:
    case UNWIND:
    case HALT:
      return true;
    default:
      return false;
  }
}

bool NativeGenerator::is_smi_type(TypeSet type) const {
  if (type.is_block()) return false;
  int words = TypeSet::words_per_type(program_);
  return type.size(words) == 1 && type.contains(Smi::value(program_->smi_class_id()));
}

bool NativeGenerator::is_int_type(TypeSet type) const {
  if (type.is_block()) return false;
  int words = TypeSet::words_per_type(program_);
  int count = type.contains(Smi::value(program_->smi_class_id())) ? 1 : 0;
  if (type.contains(Smi::value(program_->large_integer_class_id()))) count++;
  return count > 0 && type.size(words) == count;
}

NativeGenerator::Operands NativeGenerator::operands(uint8* bcp) const {
  Operands result;
  std::vector<TypeSet> input = types_->input(bci(bcp));
  if (input.size() != 2 || input[0].is_block() || input[1].is_block()) return result;
  unsigned smi_id = Smi::value(program_->smi_class_id());
  result.left_is_smi = is_smi_type(input[0]);
  result.right_is_smi = is_smi_type(input[1]);
  result.can_be_smis = input[0].contains(smi_id) && input[1].contains(smi_id);
  result.are_ints = is_int_type(input[0]) && is_int_type(input[1]);
  unsigned double_id = Smi::value(program_->double_class_id());
  int words_per_type = TypeSet::words_per_type(program_);
  auto is_float = [&](TypeSet type) { return type.size(words_per_type) == 1 && type.contains(double_id); };
  result.are_floats = is_float(input[0]) && is_float(input[1]);
  result.can_be_floats = input[0].contains(double_id) && input[1].contains(double_id);
  // Integers take up two of the classes. That leaves room for null or a float.
  static const int LIKELY_TYPES = 3;
  int words = TypeSet::words_per_type(program_);
  result.is_likely = input[0].size(words) <= LIKELY_TYPES && input[1].size(words) <= LIKELY_TYPES;
  return result;
}

std::string NativeGenerator::smi_check(const Operands& operands, const std::string& left, const std::string& right) const {
  if (operands.are_smis()) return "";
  if (operands.left_is_smi) return "native_is_smi(" + right + ")";
  if (operands.right_is_smi) return "native_is_smi(" + left + ")";
  return "native_are_smis(" + left + ", " + right + ")";
}

// These operations cannot fail or call anything if they are working
// on integers, so they are done right where they are and they need no
// continuation. Arithmetic can overflow and the results must be allocated.
bool NativeGenerator::stays_in_block(uint8* bcp) const {
  switch (static_cast<Opcode>(*bcp)) {
    case INVOKE_EQ:
    case INVOKE_LT:
    case INVOKE_GT:
    case INVOKE_LTE:
    case INVOKE_GTE:
      return operands(bcp).are_ints || operands(bcp).are_floats;
    case INVOKE_ADD:
    case INVOKE_SUB:
    case INVOKE_MUL:
      // The slow case is a plain call, because no Toit code has to run.
      return operands(bcp).are_ints || operands(bcp).are_floats;
    case INVOKE_DIV:
      return operands(bcp).are_floats;
    case INVOKE_BIT_OR:
    case INVOKE_BIT_XOR:
    case INVOKE_BIT_AND:
      return operands(bcp).are_smis();
    case INVOKE_VIRTUAL_GET:
    case INVOKE_VIRTUAL_SET: {
      // A receiver that can be null needs a way out of the block.
      bool can_be_null = false;
      if (accessor_field(bcp, &can_be_null) >= 0 && !can_be_null) return true;
      return is_inlined_call(bcp);
    }
    case INVOKE_STATIC:
    case INVOKE_VIRTUAL:
      return is_inlined_call(bcp);
    default:
      return false;
  }
}

// Rows in the dispatch table overlap, so we have to check the selector.
bool NativeGenerator::has_method(int class_id, int selector_offset) const {
  int index = class_id + selector_offset;
  int entry = index < program_->dispatch_table.length() ? program_->dispatch_table[index] : -1;
  return entry >= 0 && Method(program_->bytecodes, entry).selector_offset() == selector_offset;
}

// Returns the field if all methods the types say we can get to at
// this virtual getter or setter access the same field. Returns -1 otherwise.
int NativeGenerator::accessor_field(uint8* bcp, bool* can_be_null) const {
  bool is_getter = static_cast<Opcode>(*bcp) == INVOKE_VIRTUAL_GET;
  int arity = is_getter ? 1 : 2;
  int selector_offset = Utils::read_unaligned_uint16(bcp + 1);
  std::vector<TypeSet> input = types_->input(bci(bcp));
  if (static_cast<int>(input.size()) != arity || input[0].is_block()) return -1;
  int null_id = Smi::value(program_->null_class_id());
  int result = -1;
  TypeSet::Iterator it(input[0], TypeSet::words_per_type(program_));
  while (it.has_next()) {
    int id = it.next();
    if (!has_method(id, selector_offset)) {
      if (id != null_id) return -1;
      *can_be_null = true;
      continue;
    }
    int entry = program_->dispatch_table[id + selector_offset];
    if (method_ids_.count(entry) == 0) return -1;
    Method target(program_->bytecodes, entry);
    if (!target.is_field_accessor()) return -1;
    int field = is_getter ? getter_field(target) : setter_field(target);
    if (field < 0 || (result >= 0 && field != result)) return -1;
    result = field;
  }
  return result;
}

int NativeGenerator::getter_field(Method target) const {
  uint8* entry = target.entry();
  if (entry[0] == LOAD_FIELD_LOCAL && entry[2] == RETURN) return entry[1] >> 4;
  if (entry[0] == LOAD_LOCAL_2 && entry[1] == LOAD_FIELD && entry[3] == RETURN) return entry[2];
  return -1;
}

int NativeGenerator::setter_field(Method target) const {
  uint8* entry = target.entry();
  bool matches = entry[0] == LOAD_LOCAL_3 && entry[1] == LOAD_LOCAL_3 &&
      entry[2] == STORE_FIELD && entry[4] == RETURN;
  return matches ? entry[3] : -1;
}

// Accessors are so small that the call would be much bigger than what it calls.
bool NativeGenerator::emit_inlined_accessor(uint8* bcp, uint8* next) {
  auto probe = current_info_->inlined_calls.find(bcp);
  if (probe == current_info_->inlined_calls.end() || probe->second.field < 0) return false;
  int field = probe->second.field;
  bool is_getter = static_cast<Opcode>(*bcp) == INVOKE_VIRTUAL_GET;
  int stack_offset = is_getter ? 0 : 1;
  if (probe->second.can_be_null) {
    int selector_offset = Utils::read_unaligned_uint16(bcp + 1);
    if_unlikely(cat(stack_at(stack_offset), " == c->null_object"), [&] {
      emit_runtime_next("virtual_fallback", next, virtual_key(selector_offset, stack_offset));
    });
  }
  if (is_getter) {
    stack_at_put(0, field_of(stack_at(0), field));
  } else {
    scope([&] {
      line("Object* value = POP();");
      emit_store_field("STACK_AT(0)", field, needs_write_barrier(bcp, 1));
      stack_at_put(0, "value");
    });
  }
  if (ends_block(bcp)) emit_goto(next);
  return true;
}

bool NativeGenerator::ends_block(uint8* bcp) const {
  return needs_continuation(static_cast<Opcode>(*bcp)) && !stays_in_block(bcp);
}

bool NativeGenerator::is_dead_continuation(uint8* bcp, uint8* next) const {
  if (next >= current_end_) return true;
  switch (static_cast<Opcode>(*bcp)) {
    case INVOKE_STATIC:
    case INVOKE_VIRTUAL:
    case INVOKE_VIRTUAL_WIDE:
    case INVOKE_VIRTUAL_GET:
    case INVOKE_VIRTUAL_SET:
      // The other calls can have their continuation used for other things,
      // like the code following a try-block that is run when unwinding.
      return types_->does_not_return(bci(next));
    default:
      return false;
  }
}

// The number of operands of the operations that have a bytecode of their own.
static int operation_arity(Opcode opcode) {
  ASSERT(opcode >= INVOKE_EQ && opcode <= INVOKE_SIZE);
  if (opcode == INVOKE_SIZE) return 1;
  return opcode == INVOKE_AT_PUT ? 3 : 2;
}

static bool is_call(Opcode opcode) {
  if (opcode >= INVOKE_STATIC && opcode <= INVOKE_SIZE) return true;
  switch (opcode) {
    case LOAD_GLOBAL_VAR_LAZY:
    case LOAD_GLOBAL_VAR_LAZY_WIDE:
    case AS_CLASS:
    case AS_CLASS_WIDE:
    case AS_INTERFACE:
    case AS_INTERFACE_WIDE:
    case AS_LOCAL:
      return true;
    default:
      return false;
  }
}

static bool is_terminal(Opcode opcode) {
  switch (opcode) {
    case BRANCH:
    case BRANCH_BACK:
    case THROW:
    case RETURN:
    case RETURN_NULL:
    case NON_LOCAL_RETURN:
    case NON_LOCAL_RETURN_WIDE:
    case NON_LOCAL_BRANCH:
    case INVOKE_STATIC_TAIL:
    case INVOKE_LAMBDA_TAIL:
    case INVOKE_INITIALIZER_TAIL:
    case INTRINSIC_HASH_DO:
      return true;
    default:
      return false;
  }
}

// The analysis.

// Non-local branches go to bytecodes in other methods.
void NativeGenerator::find_branch_targets() {
  for (auto& info : methods_) {
    uint8* bcp = info.method.entry();
    while (bcp < info.end) {
      Opcode opcode = static_cast<Opcode>(*bcp);
      if (opcode >= ILLEGAL_END) break;
      if (opcode == NON_LOCAL_BRANCH) branch_targets_.insert(Utils::read_unaligned_uint32(bcp + 2));
      bcp += opcode_length[opcode];
    }
  }
}

// Finds the bytecodes that can run. Code that follows a call that doesn't
// return is often left behind, and it would keep what it calls alive through
// the tables of return addresses.
void NativeGenerator::find_reachable(MethodInfo* info) {
  current_end_ = info->end;
  uint8* entry = info->method.entry();
  std::vector<uint8*> pending = { entry };
  if (program_->has_entry_task() && entry == program_->entry_task().entry()) {
    // Tasks start after the first bytecode.
    pending.push_back(entry + LOAD_NULL_LENGTH);
  }
  for (int target : branch_targets_) {
    uint8* bcp = program_->bcp_from_absolute_bci(target);
    if (bcp >= entry && bcp < info->end) pending.push_back(bcp);
  }
  while (!pending.empty()) {
    uint8* bcp = pending.back();
    pending.pop_back();
    while (bcp < info->end && info->reachable.count(bcp) == 0) {
      Opcode opcode = static_cast<Opcode>(*bcp);
      if (opcode >= ILLEGAL_END) break;
      info->reachable.insert(bcp);
      uint8* next = bcp + opcode_length[opcode];
      if (ends_block(bcp) && is_dead_continuation(bcp, next)) break;
      switch (opcode) {
        case BRANCH_IF_TRUE:
        case BRANCH_IF_FALSE:
        case BRANCH_IF_NOT_NULL:
          pending.push_back(bcp + Utils::read_unaligned_uint16(bcp + 1));
          break;
        case BRANCH_BACK_IF_TRUE:
        case BRANCH_BACK_IF_FALSE:
        case BRANCH_BACK_IF_NOT_NULL:
          pending.push_back(bcp - Utils::read_unaligned_uint16(bcp + 1));
          break;
        case BRANCH:
          pending.push_back(bcp + Utils::read_unaligned_uint16(bcp + 1));
          break;
        case BRANCH_BACK:
          pending.push_back(bcp - Utils::read_unaligned_uint16(bcp + 1));
          break;
        default:
          break;
      }
      if (is_terminal(opcode)) break;
      bcp = next;
    }
  }
}

static bool is_comparison(Opcode opcode) {
  return opcode == INVOKE_EQ || opcode == INVOKE_LT || opcode == INVOKE_LTE ||
      opcode == INVOKE_GT || opcode == INVOKE_GTE;
}

// The fast path of a comparison that can also take a slow path doesn't need
// to create a boolean if the next bytecode branches on it.
bool NativeGenerator::branches_after_comparison(uint8* next) const {
  Opcode opcode = static_cast<Opcode>(*next);
  return next < current_end_ && (opcode == BRANCH_IF_TRUE || opcode == BRANCH_IF_FALSE);
}

// Finds the basic blocks of the code that can run, and how they are entered.
void NativeGenerator::find_blocks(MethodInfo* info) {
  current_end_ = info->end;
  auto& blocks = info->blocks;
  auto entered_from = [&](uint8* target, uint8* from) {
    BasicBlock& block = blocks[target];
    block.entries++;
    block.last_entry = from;
  };
  auto has_label = [&](uint8* target) { blocks[target].has_label = true; };

  uint8* entry = info->method.entry();
  has_label(entry);
  if (program_->has_entry_task() && entry == program_->entry_task().entry()) {
    // Tasks start after the first bytecode.
    has_label(entry + LOAD_NULL_LENGTH);
  }
  for (int target : branch_targets_) {
    uint8* bcp = program_->bcp_from_absolute_bci(target);
    if (bcp >= entry && bcp < info->end) has_label(bcp);
  }

  for (uint8* bcp : info->reachable) {
    Opcode opcode = static_cast<Opcode>(*bcp);
    uint8* next = bcp + opcode_length[opcode];
    if (ends_block(bcp) && !is_terminal(opcode)) {
      if (is_dead_continuation(bcp, next)) {
        dead_continuations_.insert(next);
      } else {
        has_label(next);
      }
      // The frames of missing primitives are in the stack traces too.
      if (is_call(opcode) || opcode == PRIMITIVE) return_points_.insert(next);
      if (is_comparison(opcode) && branches_after_comparison(next)) {
        // The fast path goes where the branch goes.
        uint8* target = next + Utils::read_unaligned_uint16(next + 1);
        entered_from(target, bcp);
        entered_from(next + BRANCH_IF_TRUE_LENGTH, bcp);
      }
    }
    if (opcode == INVOKE_LAMBDA_TAIL) {
      // Nothing returns to this, but it is in the stack trace if the lambda gets
      // too few arguments.
      dead_continuations_.insert(next);
      return_points_.insert(next);
    }
    if (opcode == INTRINSIC_SMI_REPEAT || opcode == INTRINSIC_ARRAY_DO || opcode == INTRINSIC_HASH_DO) {
      // The blocks return to the intrinsic.
      has_label(bcp);
      return_points_.insert(bcp);
    }
    switch (opcode) {
      case BRANCH_IF_TRUE:
      case BRANCH_IF_FALSE:
      case BRANCH_IF_NOT_NULL:
        blocks[next];  // The fall-through is found below.
        [[fallthrough]];
      case BRANCH:
        entered_from(bcp + Utils::read_unaligned_uint16(bcp + 1), bcp);
        break;
      case BRANCH_BACK_IF_TRUE:
      case BRANCH_BACK_IF_FALSE:
      case BRANCH_BACK_IF_NOT_NULL:
        blocks[next];  // The fall-through is found below.
        [[fallthrough]];
      case BRANCH_BACK:
        entered_from(bcp - Utils::read_unaligned_uint16(bcp + 1), bcp);
        break;
      default:
        break;
    }
  }

  // A call that doesn't return still passes its return address.
  for (uint8* bcp : dead_continuations_) {
    auto probe = blocks.find(bcp);
    if (probe != blocks.end()) probe->second.has_label = true;
  }
  for (auto& it : blocks) dead_continuations_.erase(it.first);

  BasicBlock* current = null;
  bool can_continue = false;
  uint8* last = null;
  for (uint8* bcp : info->reachable) {
    Opcode opcode = static_cast<Opcode>(*bcp);
    uint8* next = bcp + opcode_length[opcode];
    auto probe = blocks.find(bcp);
    if (probe != blocks.end()) {
      if (can_continue) {
        current->falls_through = true;
        entered_from(bcp, last);
      }
      current = &probe->second;
    }
    current->end = next;
    current->last = bcp;
    bool is_branch = opcode == BRANCH || opcode == BRANCH_BACK;
    can_continue = !is_terminal(opcode) && !ends_block(bcp) && !is_branch;
    last = bcp;
    if (can_continue && is_comparison(opcode) && branches_after_comparison(next) && blocks.count(next) == 0) {
      info->merged_comparisons.insert(bcp);
    }
  }
  if (can_continue) current->falls_through = true;
  // Targets that are never reached have no code.
  for (auto it = blocks.begin(); it != blocks.end();) {
    it = it->second.last == null ? blocks.erase(it) : std::next(it);
  }
  find_successors(info);
}

void NativeGenerator::find_successors(MethodInfo* info) {
  for (auto& it : info->blocks) {
    BasicBlock& block = it.second;
    uint8* last = block.last;
    Opcode opcode = static_cast<Opcode>(*last);
    uint8* next = last + opcode_length[opcode];
    auto add = [&](uint8* target) {
      if (info->blocks.count(target) != 0) block.successors.push_back(target);
    };
    switch (opcode) {
      case BRANCH_IF_TRUE:
      case BRANCH_IF_FALSE:
      case BRANCH_IF_NOT_NULL:
      case BRANCH:
        add(last + Utils::read_unaligned_uint16(last + 1));
        break;
      case BRANCH_BACK_IF_TRUE:
      case BRANCH_BACK_IF_FALSE:
      case BRANCH_BACK_IF_NOT_NULL:
      case BRANCH_BACK:
        add(last - Utils::read_unaligned_uint16(last + 1));
        break;
      default:
        break;
    }
    bool is_jump = opcode == BRANCH || opcode == BRANCH_BACK;
    if (!is_jump && !(is_terminal(opcode) && !block.falls_through)) add(next);
  }
}

// Code that can only be reached from one place doesn't need its own function.
// Hot and cold code is compiled differently, so that has to be kept apart.
//
// Each level of nesting adds a few braces, and C++ compilers have a limit for
// them, which is as low as 256 for some versions of Clang.
static const int MAX_NESTING = 24;

void NativeGenerator::find_nested_blocks(MethodInfo* info) {
  std::map<uint8*, int> levels;
  for (auto& it : info->blocks) {
    uint8* begin = it.first;
    BasicBlock& block = it.second;
    block.is_nested = !block.has_label && block.entries == 1 && block.last_entry < begin &&
        is_hot_code(*info, begin) == is_hot_code(*info, block.last_entry);
    if (!block.is_nested) continue;
    // The blocks are sorted, so the level of the one that gets here is known.
    int level = levels[std::prev(info->blocks.upper_bound(block.last_entry))->first] + 1;
    block.is_nested = level <= MAX_NESTING;
    if (block.is_nested) levels[begin] = level;
  }
}

// The body of a loop is what can get to the branch back without going through
// the head of the loop, which leaves out the paths that leave the loop.
void NativeGenerator::find_hot_code(MethodInfo* info) {
  info->is_hot = false;
  if (Flags::native_all_cold) return;
  for (uint8* bcp : info->reachable) {
    bool is_call_to_self = *bcp == INVOKE_STATIC &&
        program_->dispatch_table[Utils::read_unaligned_uint16(bcp + 1)] == method_id(info->method);
    if (is_call_to_self) info->is_hot = true;
    // The loops of 'repeat' and 'do' are in these methods.
    if (*bcp == INTRINSIC_SMI_REPEAT || *bcp == INTRINSIC_ARRAY_DO || *bcp == INTRINSIC_HASH_DO) {
      info->is_hot = true;
      info->has_loops = true;
    }
  }
  std::map<uint8*, std::vector<uint8*>> predecessors;
  for (auto& it : info->blocks) {
    for (uint8* successor : it.second.successors) predecessors[successor].push_back(it.first);
  }
  for (auto& it : info->blocks) {
    for (uint8* head : it.second.successors) {
      if (head > it.first) continue;
      info->has_loops = true;
      std::set<uint8*> body = { head };
      std::vector<uint8*> pending = { it.first };
      while (!pending.empty()) {
        uint8* bcp = pending.back();
        pending.pop_back();
        if (!body.insert(bcp).second) continue;
        for (uint8* predecessor : predecessors[bcp]) pending.push_back(predecessor);
      }
      for (uint8* bcp : body) info->blocks.at(bcp).is_hot = true;
    }
  }
}

// The result of an operation on floats is a new object, no matter which path
// it takes. Until something else gets a reference to it, the only reference is
// the one on the stack, so the operation that consumes it can reuse the object.
// This follows the top of the stack through code without branches and it
// forgets everything at any bytecode it doesn't know about.
void NativeGenerator::find_float_temporaries(MethodInfo* info) {
  std::vector<bool> stack;  // Whether the elements are temporaries. Below it, nothing is.
  auto pop = [&](int count) {
    while (count-- > 0 && !stack.empty()) stack.pop_back();
  };
  auto load_local = [&](int index) {
    int size = static_cast<int>(stack.size());
    if (index < size) stack[size - 1 - index] = false;
    stack.push_back(false);
  };
  for (uint8* bcp : info->reachable) {
    Opcode opcode = static_cast<Opcode>(*bcp);
    if (info->blocks.count(bcp) != 0) stack.clear();
    switch (opcode) {
      case LOAD_LOCAL:
        load_local(bcp[1]);
        break;
      case LOAD_LOCAL_WIDE:
        load_local(Utils::read_unaligned_uint16(bcp + 1));
        break;
      case LOAD_LOCAL_0:
      case LOAD_LOCAL_1:
      case LOAD_LOCAL_2:
      case LOAD_LOCAL_3:
      case LOAD_LOCAL_4:
      case LOAD_LOCAL_5:
        load_local(opcode - LOAD_LOCAL_0);
        break;
      case LOAD_LITERAL:
      case LOAD_LITERAL_WIDE:
      case LOAD_NULL:
      case LOAD_SMI_0:
      case LOAD_SMI_1:
      case LOAD_SMI_U8:
      case LOAD_SMI_U16:
      case LOAD_SMI_U32:
        stack.push_back(false);
        break;
      case LOAD_FIELD:
      case LOAD_FIELD_WIDE:
        pop(1);
        stack.push_back(false);
        break;
      case POP:
        pop(bcp[1]);
        break;
      case POP_1:
        pop(1);
        break;
      case INVOKE_ADD:
      case INVOKE_SUB:
      case INVOKE_MUL:
      case INVOKE_DIV: {
        if (!operands(bcp).are_floats) {
          stack.clear();
          break;
        }
        int size = static_cast<int>(stack.size());
        bool right_is_temporary = size >= 1 && stack[size - 1];
        bool left_is_temporary = size >= 2 && stack[size - 2];
        if (left_is_temporary) {
          info->reused_floats[bcp] = 1;
        } else if (right_is_temporary) {
          info->reused_floats[bcp] = 0;
        }
        pop(2);
        stack.push_back(true);
        break;
      }
      case INVOKE_STATIC:
      case INVOKE_VIRTUAL:
      case INVOKE_VIRTUAL_GET: {
        bool is_float = false;
        NumberPrimitive primitive = number_primitive(bcp, &is_float);
        if (primitive == NOT_INLINED) {
          stack.clear();
          break;
        }
        pop(1);
        stack.push_back(is_float || primitive == TO_FLOAT);
        break;
      }
      default:
        stack.clear();
        break;
    }
  }
}

// Decides which calls to replace with the code of what they call. It's a
// question of size, so it's worth more in hot code.
void NativeGenerator::find_inlined_calls(MethodInfo* info) {
  // The header of the method must have room for the extra height.
  if (info->method.max_height() + INLINED_STACK_USE > Method::max_encodable_height()) return;
  for (uint8* bcp : info->reachable) {
    Opcode opcode = static_cast<Opcode>(*bcp);
    bool is_accessor_call = opcode == INVOKE_VIRTUAL_GET || opcode == INVOKE_VIRTUAL_SET;
    if (!is_accessor_call && opcode != INVOKE_VIRTUAL && opcode != INVOKE_STATIC) continue;
    if (is_accessor_call) {
      bool can_be_null = false;
      int field = accessor_field(bcp, &can_be_null);
      // It's smaller to let the dispatch table deal with null in cold code.
      if (field >= 0 && (!can_be_null || is_hot_code(*info, bcp))) {
        info->inlined_calls[bcp] = { field, can_be_null, -1, false };
        continue;
      }
    }
    int leaf = leaf_target(bcp);
    if (leaf >= 0) info->inlined_calls[bcp] = { -1, false, leaf, false };
    bool is_float = false;
    if (number_primitive(bcp, &is_float) != NOT_INLINED) info->inlined_calls[bcp] = { -1, false, -1, true };
  }
  info->has_inlined_calls = !info->inlined_calls.empty();
}

// What loops call is hot too, and the types tell us what that is. This also
// goes for the bodies of 'repeat' and 'do'. They are blocks that are passed to
// methods with loops, so they count as loops themselves. The last block loaded
// before a call is the one that is passed to it.
//
// We only go one call away from the loops. Going all the way adds four times as
// much code, but the code that dominates is almost always this close.
void NativeGenerator::find_hot_methods() {
  if (Flags::native_all_cold) return;
  // Calls that can get to more methods than this say little about each of them.
  static const unsigned MAX_TARGETS = 4;
  std::map<int, MethodInfo*> by_id;
  std::vector<MethodInfo*> pending;
  for (auto& info : methods_) {
    by_id[method_id(info.method)] = &info;
    pending.push_back(&info);
  }
  auto mark_hot = [&](int id) {
    auto probe = by_id.find(id);
    if (probe == by_id.end() || probe->second->is_hot) return;
    probe->second->is_hot = true;
    pending.push_back(probe->second);
  };
  std::set<int> callees;
  bool has_added_callees = false;
  while (!pending.empty()) {
    MethodInfo* info = pending.back();
    pending.pop_back();
    int block = -1;
    uint8* bcp = info->method.entry();
    while (bcp < info->end) {
      Opcode opcode = static_cast<Opcode>(*bcp);
      if (opcode >= ILLEGAL_END) break;
      uint8* next = bcp + opcode_length[opcode];
      if (opcode == LOAD_METHOD) {
        block = Utils::read_unaligned_uint32(bcp + 1);
      } else if (is_call(opcode)) {
        std::set<int> targets;
        bool can_be_null = false;
        find_call_targets(bcp, &targets, &can_be_null);
        bool is_hot = is_hot_code(*info, bcp);
        bool has_loops = std::any_of(targets.begin(), targets.end(), [&](int id) {
          auto probe = by_id.find(id);
          return probe != by_id.end() && probe->second->has_loops;
        });
        if (is_hot || has_loops) mark_hot(block);
        // Calls that never return throw, so they aren't what takes the time.
        if (is_hot && targets.size() <= MAX_TARGETS && !types_->does_not_return(bci(next))) {
          callees.insert(targets.begin(), targets.end());
        }
        block = -1;
      }
      bcp = next;
    }
    if (pending.empty() && !has_added_callees) {
      // Now we know all the loops. The blocks in what they call are hot too, so
      // this adds more work, but not more callees.
      has_added_callees = true;
      for (int id : std::set<int>(callees)) mark_hot(id);
    }
  }
}

bool NativeGenerator::is_hot_code(const MethodInfo& info, uint8* bcp) const {
  if (info.is_hot) return true;
  auto probe = info.blocks.upper_bound(bcp);
  return probe != info.blocks.begin() && std::prev(probe)->second.is_hot;
}

const char* NativeGenerator::attributes(const MethodInfo& info, uint8* bcp) const {
  return is_hot_code(info, bcp) ? "" : "NATIVE_COLD ";
}

// Emitting the program.

// The tables are written in assembler, which needs to know the symbols.
void NativeGenerator::declare(const char* attributes, const std::string& name) {
  line(cat("static ", attributes, "void ", name, "(NATIVE_PARAMS) __asm__(\"", name, "\") NATIVE_ON_STACK;"));
}

void NativeGenerator::emit_declarations() {
  for (auto& info : methods_) {
    uint8* bcp = info.method.entry();
    while (bcp < info.end) {
      Opcode opcode = static_cast<Opcode>(*bcp);
      if (opcode >= ILLEGAL_END) break;
      if (opcode == LOAD_METHOD) {
        int id = Utils::read_unaligned_uint32(bcp + 1);
        Method target(program_->bytecodes, id);
        if (target.is_block_method() && method_ids_.count(id) == 0) dead_blocks_.insert(id);
      }
      bcp += opcode_length[opcode];
    }
  }
  for (auto& info : methods_) {
    int id = method_id(info.method);
    declare(attributes(info, info.method.entry()), method_label(id));
    if (has_virtual_entry(id)) {
      declare(attributes(info, info.method.entry()), virtual_label(id));
    }
    if (info.method.is_block_method()) declare("", block_entry_label(id));
    current_end_ = info.end;
    for (auto& it : info.blocks) {
      if (!it.second.is_nested) declare(attributes(info, it.first), label(it.first));
    }
  }
  for (int id : dead_blocks_) declare("", block_entry_label(id));
  for (uint8* bcp : dead_continuations_) declare("", label(bcp));
  line("");
}

struct PrimitiveInfo {
  const char* name;
  int arity;
};

#define PRIMITIVE_INFO(name, arity) { #name, arity },
#define MODULE_INFO(name, entries) static const PrimitiveInfo name##_infos[] = { entries(PRIMITIVE_INFO) { null, 0 } };
MODULES(MODULE_INFO)
#undef MODULE_INFO
#undef PRIMITIVE_INFO

#define MODULE_NAME(name, entries) #name,
static const char* const module_names[] = { MODULES(MODULE_NAME) };
#undef MODULE_NAME
#define MODULE_INFOS(name, entries) name##_infos,
static const PrimitiveInfo* const module_infos[] = { MODULES(MODULE_INFOS) };
#undef MODULE_INFOS

static std::string primitive_name(int module, int index) {
  return "toit::" + std::string(module_names[module]) + "_module::p_" + module_infos[module][index].name;
}

// The primitives are called directly, so the linker can see which ones are
// used and drop the rest of the runtime. See native_module_stubs.cc.in for the
// primitives that a platform doesn't have.
void NativeGenerator::emit_primitive_declarations() {
  std::set<std::pair<int, int>> primitives;
  for (auto& info : methods_) {
    for (uint8* bcp : info.reachable) {
      if (*bcp == PRIMITIVE) primitives.insert({ bcp[1], Utils::read_unaligned_uint16(bcp + 2) });
    }
  }
  line("namespace toit {");
  int current_module = -1;
  for (auto& it : primitives) {
    if (it.first != current_module) {
      if (current_module >= 0) line(cat("}  // namespace ", module_names[current_module], "_module"));
      current_module = it.first;
      line(cat("namespace ", module_names[current_module], "_module {"));
    }
    line(cat("Object* p_", module_infos[it.first][it.second].name, "(Process*, Object**);"));
  }
  if (current_module >= 0) line(cat("}  // namespace ", module_names[current_module], "_module"));
  line("}  // namespace toit");
  line("");
}

void NativeGenerator::emit_tables() {
  List<int32> dispatch_table = program_->dispatch_table;
  line("static const NativeFn vtable[] = {");
  for (int i = 0; i < dispatch_table.length(); i++) {
    int entry = dispatch_table[i];
    bool valid = entry >= 0 && has_virtual_entry(entry);
    this->entry(valid ? virtual_label(entry) : std::string("NativeRuntime::virtual_missing"));
  }
  line("};");
  line("");
  line("static const uint16_t selectors[] = {");
  for (int i = 0; i < dispatch_table.length(); i++) {
    int entry = dispatch_table[i];
    // Interface checks use entries that are never called, so they have no code.
    int selector = entry >= 0 ? Method(program_->bytecodes, entry).selector_offset() : -1;
    this->entry(selector >= 0 ? std::to_string(selector) : "NATIVE_NO_SELECTOR");
  }
  line("};");
  line("");
  // The code for each record in the pruned bytecodes, in order.
  std::vector<std::string> code(pruned_bytecodes_.size() / native_record_size());
  current_end_ = null;
  for (auto& info : methods_) {
    code[native_record_index(pruned_entry(method_id(info.method)))] = method_label(info.method);
  }
  for (int target : branch_targets_) {
    code[native_record_index(pruned_branch_target(target))] = label(program_->bcp_from_absolute_bci(target));
  }
  std::string task_start;
  if (program_->has_entry_task() && method_ids_.count(method_id(program_->entry_task())) != 0) {
    uint8* task = program_->entry_task().entry() + LOAD_NULL_LENGTH;
    task_start = label(task);
    // The return address of the outermost frame. Traces need the original bci.
    return_points_.insert(task);
  }

  std::set<std::string> used;
  for (auto& name : code) {
    if (!name.empty()) used.insert(name);
  }
  if (!task_start.empty()) used.insert(task_start);
  for (uint8* bcp : return_points_) used.insert(label(bcp));
  for (auto& name : used) line("NATIVE_USED(" + name + ");");
  line("");

  // These are the tables described in native_abi.h.
  line("__asm__(NATIVE_TABLE_SECTION R\"__toit__(");
  line(".p2align 2");
  line("toit_native_code:");
  for (auto& name : code) line(name.empty() ? std::string(".long 0") : cat(".long ", name, " - ."));
  line("toit_native_task_start:");
  line(task_start.empty() ? std::string(".long 0") : cat(".long ", task_start, " - ."));
  line("toit_native_returns:");
  for (uint8* bcp : return_points_) line(cat(".long ", label(bcp), " - ."));
  line("toit_native_return_deltas:");
  int last_bci = 0;
  for (uint8* bcp : return_points_) {
    int delta = bci(bcp) - last_bci;
    last_bci = bci(bcp);
    std::string bytes = ".byte ";
    for (; delta >= 0x80; delta >>= 7) bytes += cat((delta & 0x7f) | 0x80, ", ");
    line(bytes + std::to_string(delta));
  }
  line(".text\n)__toit__\");");
  line("");
  line("extern const int32_t code[] __asm__(\"toit_native_code\");");
  line("extern const int32_t task_start[] __asm__(\"toit_native_task_start\");");
  line("extern const int32_t returns[] __asm__(\"toit_native_returns\");");
  line("extern const uint8_t return_deltas[] __asm__(\"toit_native_return_deltas\");");
  line("");

  // The compiler adds these to the end of the file when the program is done.
  line("namespace {");
  line("extern const bool native_is_system;");
  line("extern const uint8_t native_uuid[];");
  line("extern const uint8_t native_image[];");
  line("extern const int native_image_words;");
  line("extern const uint8_t native_image_ranges[];");
  line("extern const int native_image_ranges_size;");
  line("extern const uint8_t native_bundle[];");
  line("extern const int native_bundle_size;");
  line("}  // namespace");
  line("");
  line("static const NativeProgram native_program = {");
  entry("NATIVE_ABI");
  entry(std::to_string(pruned_bytecodes_.size()));
  entry("code");
  entry(std::to_string(code.size()));
  entry("task_start");
  entry("vtable");
  entry("selectors");
  entry("static_cast<int>(sizeof(vtable) / sizeof(vtable[0]))");
  entry("returns");
  entry("return_deltas");
  entry(std::to_string(return_points_.size()));
  entry("native_uuid");
  entry("native_image");
  entry("native_image_words * static_cast<int>(sizeof(intptr_t))");
  entry("reinterpret_cast<const int32_t*>(native_image_ranges)");
  entry("native_image_ranges_size / static_cast<int>(2 * sizeof(int32_t))");
  entry("native_bundle");
  entry("native_bundle_size");
  entry("native_is_system");
  line("};");
  line("");
  line("static int registered = NativeRuntime::register_program(&native_program);");
}

std::string NativeGenerator::generate() {
  line("// Generated by the Toit compiler.");
  line(cat("#define NATIVE_ABI ", NATIVE_ABI, "u"));
  out_ << NATIVE_ABI_SOURCE;
  line("");
  line("#ifndef NATIVE_GUARANTEES_TAIL_CALLS");
  line("#error \"Native code needs a compiler with guaranteed tail calls, like Clang\"");
  line("#endif");
  line("");
  line("using namespace toit;");
  line("");
  line(cat("static const unsigned SMI_ID = ", Smi::value(program_->smi_class_id()), ";"));
  line("");
  emit_primitive_declarations();
  emit_declarations();
  emit_tables();
  line("");
  // The thunks are found while emitting the methods, but must be declared first.
  std::string declarations = out_.str();
  out_.str("");
  for (auto& info : methods_) emit_method(info);
  std::string body = out_.str();
  out_.str("");
  out_ << declarations;
  for (auto& thunk : virtual_thunks_) line("static void " + thunk_label(thunk) + "(NATIVE_PARAMS);");
  line("");
  out_ << body;
  for (int id : dead_blocks_) emit_block_entry(Method(program_->bytecodes, id), true);
  for (uint8* bcp : dead_continuations_) {
    function(label(bcp), [&] {
      tail_call("NativeRuntime::illegal");
    });
  }
  for (auto& thunk : virtual_thunks_) {
    function(thunk_label(thunk), [&] {
      int selector_offset = std::get<0>(thunk);
      int stack_offset = std::get<1>(thunk);
      std::string table_entry = cat("vtable[", class_id_expression(stack_at(stack_offset), std::get<2>(thunk)), " + ", selector_offset, "]");
      tail_call(table_entry, "x", virtual_key(selector_offset, stack_offset), "t");
    });
  }
  update_program();
  return out_.str();
}

// Blocks can be called with too many arguments. The caller leaves the
// number of arguments in y and the return address in x. A block that is
// dead can still be called, because it is the block that checks the
// arguments, so it gets the check without the code of the block.
void NativeGenerator::emit_block_entry(Method method, bool is_dead) {
  int id = method_id(method);
  function(block_entry_label(id), [&] {
    // Calls with too few arguments fail, and calls with too many are rare.
    if_unlikely(cat("y != ", method.arity()), [&] {
      emit_runtime(is_dead ? "block_failure" : "block_arguments", "x", cat("(", pruned_id(id), " << 8) | y"));
    });
    if (is_dead) {
      tail_call("NativeRuntime::illegal");
    } else {
      emit_frame("NATIVE_OBJECT(x)", is_hot_code(*current_info_, method.entry()));
      tail_call(method_label(id));
    }
  });
}

// Emitting methods and blocks.

void NativeGenerator::emit_method(const MethodInfo& info) {
  Method method = info.method;
  int id = method_id(method);
  current_end_ = info.end;
  current_info_ = &info;
  if (method.is_block_method()) emit_block_entry(method, false);
  if (has_virtual_entry(id)) {
    // The rows of the dispatch table overlap, so a receiver that doesn't have
    // the method can end up here. This is where the entry in the table is
    // checked, which leaves the call sites with nothing but the jump.
    function(virtual_label(id), [&] {
      if_unlikely(cat("y != ", virtual_key(method.selector_offset(), method.arity() - 1)), [&] {
        spill();
        tail_call("NativeRuntime::virtual_fallback");
      });
      emit_frame("NATIVE_OBJECT(x)", is_hot_code(info, method.entry()));
      tail_call(method_label(id));
    });
  }
  function(method_label(id), [&] {
    if_unlikely(cat("NativeRuntime::needs_stack_check(c, sp, ", stack_use(info), ")"), [&] {
      spill();
      tail_call("NativeRuntime::stack_overflow", "x", pruned_id(id), "t");
    });
    tail_call(label(method.entry()));
  });

  for (auto& it : info.blocks) {
    if (it.second.is_nested) continue;
    function(label(it.first), [&] { emit_block(info, it.first); });
  }
}

void NativeGenerator::emit_block(const MethodInfo& info, uint8* begin) {
  const BasicBlock& block = info.blocks.at(begin);
  uint8* bcp = begin;
  while (bcp < block.end) {
    bool is_merged = info.merged_comparisons.count(bcp) != 0;
    emit_opcode(info, bcp);
    bcp += opcode_length[*bcp];
    if (is_merged) bcp += opcode_length[*bcp];
  }
  flush_stack();
  if (!block.falls_through) return;
  if (info.blocks.count(block.end) != 0) {
    emit_goto(block.end);
  } else {
    tail_call("NativeRuntime::illegal");
  }
}

// Pushes the two words of a frame. The callee is likely to load its arguments
// right away, so in hot code they are kept out of the paired store with the frame.
void NativeGenerator::emit_frame(const std::string& return_address, bool is_hot) {
  if (is_hot) line("NATIVE_SPLIT_STORES();");
  push(return_address);
  if (is_hot) line("NATIVE_SPLIT_STORES();");
  push("NATIVE_FRAME_MARKER");
}

void NativeGenerator::emit_goto(uint8* target) {
  auto probe = current_info_->blocks.find(target);
  if (probe != current_info_->blocks.end() && probe->second.is_nested) {
    nesting_++;
    emit_block(*current_info_, target);
    nesting_--;
  } else {
    tail_call(label(target));
  }
}

void NativeGenerator::emit_call(int id, uint8* next) {
  emit_frame(return_address(label(next)), is_hot_site(next));
  tail_call(method_label(id));
}

// Leaves the result of the condition on the stack if it worked. Otherwise, the
// code continues with what comes next, which is the slow path.
void NativeGenerator::emit_result_if(const std::string& condition, int count, uint8* next) {
  scope([&] {
    line("Object* result = nullptr;");
    if_likely(condition, [&] {
      drop_push(count, "result");
      emit_goto(next);
    });
  });
}

void NativeGenerator::emit_runtime_next(const char* helper, uint8* next, word y) {
  emit_runtime(helper, address_of(label(next)), y);
}

void NativeGenerator::emit_virtual(uint8* bcp, uint8* next, int stack_offset, int selector_offset) {
  if (emit_direct_calls(bcp, next, stack_offset, selector_offset)) return;
  // Most receivers cannot be smis, so there is no reason to check for it.
  std::vector<TypeSet> input = types_->input(bci(bcp));
  bool can_be_smi = static_cast<int>(input.size()) != stack_offset + 1 ||
      input[0].is_block() ||
      input[0].contains(Smi::value(program_->smi_class_id()));
  std::string address = address_of(label(next));
  if (!is_hot_site(bcp)) {
    // Sites that aren't hot share the code for the lookup.
    auto thunk = std::make_tuple(selector_offset, stack_offset, can_be_smi);
    virtual_thunks_.insert(thunk);
    tail_call(thunk_label(thunk), address, "y", "t");
    return;
  }
  std::string receiver = stack_at(stack_offset);
  tail_call(cat("vtable[", class_id_expression(receiver, can_be_smi), " + ", selector_offset, "]"), address, virtual_key(selector_offset, stack_offset), "t");
}

// Finds the methods the receivers of a virtual call can get to. Returns false
// if there can be receivers other than null that don't have the method.
bool NativeGenerator::find_targets(uint8* bcp, int stack_offset, int selector_offset,
                                   std::set<int>* targets, bool* can_be_null) const {
  std::vector<TypeSet> input = types_->input(bci(bcp));
  if (static_cast<int>(input.size()) != stack_offset + 1 || input[0].is_block()) return false;
  int null_id = Smi::value(program_->null_class_id());
  bool all_found = true;
  TypeSet::Iterator it(input[0], TypeSet::words_per_type(program_));
  while (it.has_next()) {
    int id = it.next();
    if (has_method(id, selector_offset)) {
      int entry = program_->dispatch_table[id + selector_offset];
      if (method_ids_.count(entry) != 0) {
        targets->insert(entry);
      } else {
        all_found = false;
      }
    } else if (id == null_id) {
      *can_be_null = true;
    } else {
      all_found = false;
    }
  }
  return all_found;
}

// The types often leave us with a single method that can be called, even if
// there are many receiver classes. Going directly to it is smaller and
// doesn't need the dispatch table or the check of the selector.
bool NativeGenerator::emit_direct_calls(uint8* bcp, uint8* next, int stack_offset, int selector_offset) {
  std::set<int> targets;
  bool can_be_null = false;
  if (!find_targets(bcp, stack_offset, selector_offset, &targets, &can_be_null)) return false;
  if (targets.size() != 1) return false;
  // The dispatch table deals with null without any extra code at the call site.
  // That's slower, but smaller, because the sites can share the lookup.
  if (can_be_null && !is_hot_site(bcp)) return false;

  std::string receiver = stack_at(stack_offset);
  if (can_be_null) {
    if_unlikely(cat(receiver, " == c->null_object"), [&] {
      emit_runtime_next("virtual_fallback", next, virtual_key(selector_offset, stack_offset));
    });
  }
  emit_call(*targets.begin(), next);
  return true;
}

// A leaf is a short method that doesn't do anything that can call, allocate or
// throw, so it doesn't need a frame. The bytecode compiler inlines many of
// these, but not when the target depends on the propagated types.
bool NativeGenerator::is_leaf(Method method) const {
  static const int MAX_OPCODES = 6;
  // The garbage collector can shrink the stack in the middle of a method. It
  // leaves this much beyond the height of the method for calls.
  static const int MAX_PUSHES = RESERVED_STACK_FOR_CALLS - Interpreter::FRAME_SIZE;
  if (!method.is_normal_method() && !method.is_field_accessor()) return false;
  if (method.max_height() > INLINED_MAX_HEIGHT) return false;
  int pushes = 0;
  uint8* bcp = method.entry();
  for (int i = 0; i < MAX_OPCODES; i++) {
    Opcode opcode = static_cast<Opcode>(*bcp);
    switch (opcode) {
      case LOAD_LOCAL:
      case LOAD_LOCAL_WIDE:
      case LOAD_LOCAL_0:
      case LOAD_LOCAL_1:
      case LOAD_LOCAL_2:
      case LOAD_LOCAL_3:
      case LOAD_LOCAL_4:
      case LOAD_LOCAL_5:
      case LOAD_FIELD_LOCAL:
      case LOAD_LITERAL:
      case LOAD_LITERAL_WIDE:
      case LOAD_NULL:
      case LOAD_SMI_0:
      case LOAD_SMI_1:
      case LOAD_SMI_U8:
      case LOAD_SMI_U16:
      case LOAD_SMI_U32:
        if (++pushes > MAX_PUSHES) return false;
        break;
      case POP_LOAD_LOCAL:
      case STORE_LOCAL:
      case STORE_LOCAL_POP:
      case LOAD_FIELD:
      case LOAD_FIELD_WIDE:
      case POP_LOAD_FIELD_LOCAL:
      case STORE_FIELD:
      case STORE_FIELD_WIDE:
      case STORE_FIELD_POP:
      case POP:
      case POP_1:
        break;
      case RETURN:
      case RETURN_NULL:
        return true;
      default:
        return false;
    }
    bcp += opcode_length[opcode];
  }
  return false;
}

// Finds the methods a call can get to. Returns false if we don't know that it
// always gets to one of them.
bool NativeGenerator::find_call_targets(uint8* bcp, std::set<int>* targets, bool* can_be_null) const {
  Opcode opcode = static_cast<Opcode>(*bcp);
  switch (opcode) {
    case INVOKE_STATIC:
    case INVOKE_STATIC_TAIL:
      targets->insert(program_->dispatch_table[Utils::read_unaligned_uint16(bcp + 1)]);
      return true;
    case INVOKE_VIRTUAL:
      return find_targets(bcp, bcp[1], Utils::read_unaligned_uint16(bcp + 2), targets, can_be_null);
    case INVOKE_VIRTUAL_WIDE:
      return find_targets(bcp, Utils::read_unaligned_uint16(bcp + 1), Utils::read_unaligned_uint16(bcp + 3), targets, can_be_null);
    case INVOKE_VIRTUAL_GET:
      return find_targets(bcp, 0, Utils::read_unaligned_uint16(bcp + 1), targets, can_be_null);
    case INVOKE_VIRTUAL_SET:
      return find_targets(bcp, 1, Utils::read_unaligned_uint16(bcp + 1), targets, can_be_null);
    default:
      if (opcode < INVOKE_EQ || opcode > INVOKE_SIZE) return false;
      return find_targets(bcp, operation_arity(opcode) - 1, program_->invoke_bytecode_offset(opcode), targets, can_be_null);
  }
}

// Returns the method to inline at a call or -1.
int NativeGenerator::leaf_target(uint8* bcp) const {
  Opcode opcode = static_cast<Opcode>(*bcp);
  if (opcode != INVOKE_STATIC && opcode != INVOKE_VIRTUAL &&
      opcode != INVOKE_VIRTUAL_GET && opcode != INVOKE_VIRTUAL_SET) return -1;
  std::set<int> targets;
  bool can_be_null = false;
  if (!find_call_targets(bcp, &targets, &can_be_null) || can_be_null || targets.size() != 1) return -1;
  int entry = *targets.begin();
  if (method_ids_.count(entry) == 0) return -1;
  return is_leaf(Method(program_->bytecodes, entry)) ? entry : -1;
}

// The code of the method works as it does in the method itself if we leave
// room for the frame. Nothing looks at that part of the stack, because
// leaves can't call anything or let the garbage collector run.
bool NativeGenerator::emit_inlined_leaf(const MethodInfo& info, uint8* bcp) {
  auto probe = current_info_->inlined_calls.find(bcp);
  if (probe == current_info_->inlined_calls.end() || probe->second.leaf < 0) return false;
  int entry = probe->second.leaf;
  // Leaves room for the frame.
  for (int i = 0; i < Interpreter::FRAME_SIZE; i++) push("nullptr");
  uint8* leaf = Method(program_->bytecodes, entry).entry();
  while (*leaf != RETURN && *leaf != RETURN_NULL) {
    emit_opcode(info, leaf);
    leaf += opcode_length[*leaf];
  }
  flush_stack();
  int drop = leaf[1] + Interpreter::FRAME_SIZE + leaf[2];
  if (*leaf == RETURN) {
    scope([&] {
      line("Object* result = STACK_AT(0);");
      drop_push(drop, "result");
    });
  } else {
    drop_push(drop, "c->null_object");
  }
  return true;
}

static bool is_primitive(Method method, const char* name) {
  uint8* bcp = method.entry();
  if (*bcp != PRIMITIVE) return false;
  int index = Utils::read_unaligned_uint16(bcp + 2);
  return strcmp(module_names[bcp[1]], "core") == 0 && strcmp(module_infos[bcp[1]][index].name, name) == 0;
}

// Finds out if a call only gets to a primitive that can't fail for the number that
// it's called on, and that needs less code than the call.
NativeGenerator::NumberPrimitive NativeGenerator::number_primitive(uint8* bcp, bool* is_float) const {
  Opcode opcode = static_cast<Opcode>(*bcp);
  if (opcode != INVOKE_STATIC && opcode != INVOKE_VIRTUAL && opcode != INVOKE_VIRTUAL_GET) return NOT_INLINED;
  std::set<int> targets;
  bool can_be_null = false;
  if (!find_call_targets(bcp, &targets, &can_be_null) || can_be_null || targets.empty()) return NOT_INLINED;
  NumberPrimitive result = NOT_INLINED;
  for (int entry : targets) {
    if (method_ids_.count(entry) == 0) return NOT_INLINED;
    Method method(program_->bytecodes, entry);
    if (!method.is_normal_method() || method.arity() != 1) return NOT_INLINED;
    NumberPrimitive primitive = NOT_INLINED;
    if (is_primitive(method, "number_to_float")) {
      primitive = TO_FLOAT;
    } else if (is_primitive(method, "float_sqrt")) {
      primitive = SQUARE_ROOT;
    } else if (is_primitive(method, "smi_unary_minus") || is_primitive(method, "large_integer_unary_minus") ||
               is_primitive(method, "float_unary_minus")) {
      primitive = NEGATE;
    }
    if (primitive == NOT_INLINED || (result != NOT_INLINED && primitive != result)) return NOT_INLINED;
    result = primitive;
  }
  // There are only types for the operands of virtual calls. For other calls we
  // know what the method is called with.
  std::vector<TypeSet> input = opcode == INVOKE_STATIC
      ? types_->arguments(Method(program_->bytecodes, *targets.begin()))
      : types_->input(bci(bcp));
  if (input.size() != 1 || input[0].is_block()) return NOT_INLINED;
  *is_float = input[0].size(TypeSet::words_per_type(program_)) == 1 &&
      input[0].contains(Smi::value(program_->double_class_id()));
  if (*is_float) return result;
  return result != SQUARE_ROOT && is_int_type(input[0]) ? result : NOT_INLINED;
}

// The results that are floats stay unboxed, like the ones of other operations.
bool NativeGenerator::emit_number_primitive(uint8* bcp) {
  auto probe = current_info_->inlined_calls.find(bcp);
  if (probe == current_info_->inlined_calls.end() || !probe->second.is_primitive) return false;
  bool is_float = false;
  NumberPrimitive primitive = number_primitive(bcp, &is_float);
  if (!is_float && primitive == NEGATE) {
    // This is the same as subtracting from zero, for all integers.
    flush_stack();
    scope([&] {
      line("Object* result = nullptr;");
      line("if (NATIVE_LIKELY(native_fast_smi_unary_minus(c, STACK_AT(0), &result))) {");
      stack_at_put(0, "result");
      line("} else {");
      line("result = STACK_AT(0);");
      stack_at_put(0, smi(0));
      push("result");
      line(cat("NATIVE_RUNTIME_CALL(native_call_int_stub(sp, c, ", INVOKE_SUB, "));"));
      line("}");
    });
    return true;
  }
  // If there is more on the tracked stack, the real one doesn't have to change.
  int kept = tracked_.size() > 1 ? 1 : keep_on_top(1, true);
  std::string value = is_float
      ? double_operand(0, kept)
      : cat("static_cast<double>(native_int_value(", operand(0, kept), "))");
  if (primitive == NEGATE) value = cat("-", value);
  if (primitive == SQUARE_ROOT) value = cat("native_sqrt(", value, ")");
  std::string name = cat("d", double_count_++);
  line(cat("double ", name, " = ", value, ";"));
  pop_tracked(1);
  tracked_.push_back({ -1, name, true, -1 });
  return true;
}

// The primitives that are called the most do so little that getting to
// them takes most of the time. Each primitive is only in the method that wraps it,
// so these take up very little space.
void NativeGenerator::emit_fast_primitive(int module, int index) {
  static const char* const FAST_PRIMITIVES[] = {
    "number_to_float", "number_to_integer", "smi_unary_minus", "float_unary_minus", "float_sqrt",
    "min_special_compare_to", "string_length", "string_at", "string_hash_code", "list_add",
  };
  if (strcmp(module_names[module], "core") != 0) return;
  const PrimitiveInfo& info = module_infos[module][index];
  bool is_fast = std::any_of(std::begin(FAST_PRIMITIVES), std::end(FAST_PRIMITIVES),
      [&](const char* name) { return strcmp(name, info.name) == 0; });
  if (!is_fast) return;
  std::string call = cat("native_fast_", info.name, "(c, ");
  if (strcmp(info.name, "list_add") == 0) call += cat(Smi::value(program_->list_class_id()), ", ");
  for (int i = info.arity - 1; i >= 0; i--) call += stack_at(Interpreter::FRAME_SIZE + i) + ", ";
  scope([&] {
    line("Object* result = nullptr;");
    if_likely(call + "&result)", [&] {
      line("NativeFn next = NATIVE_FN(STACK_AT(1));");
      drop_push(Interpreter::FRAME_SIZE + info.arity, "result");
      tail_call("next");
    });
  });
}

std::string NativeGenerator::class_id_expression(const std::string& receiver, bool can_be_smi) const {
  if (can_be_smi) return "native_class_id(" + receiver + ", SMI_ID)";
  return "native_heap_class_id(" + receiver + ")";
}

// Does an operation that has a bytecode of its own in the general way. The
// runtime knows how to do them on the built-in classes, before it looks for a
// method. If the receiver can't be any of those, like for the operators that
// programs define, this is a call like any other, and we often know its target.
//
// Comparing with == never calls a method if an operand is null or if they are
// the same object. The code that gets here must have ruled that out.
void NativeGenerator::emit_operation(uint8* bcp, uint8* next, Opcode opcode) {
  const char* helper = "binary";
  int stack_offset = 1;
  word y = opcode;
  int selector_offset = program_->invoke_bytecode_offset(opcode);
  std::vector<Smi*> built_in = {
    program_->smi_class_id(), program_->large_integer_class_id(), program_->double_class_id()
  };
  if (opcode == INVOKE_AT || opcode == INVOKE_AT_PUT || opcode == INVOKE_SIZE) {
    // These are the classes in Interpreter::fast_at and Interpreter::fast_size,
    // except for list slices. Their methods are faster when they are called
    // directly, which is possible if we know that the receiver is a slice.
    built_in = {
      program_->list_class_id(), program_->array_class_id(), program_->large_array_class_id(),
      program_->byte_array_class_id(), program_->byte_array_slice_class_id(), program_->byte_array_cow_class_id()
    };
    y = 0;
    if (opcode == INVOKE_AT) {
      helper = "at";
    } else if (opcode == INVOKE_AT_PUT) {
      helper = "at_put";
      stack_offset = 2;
    } else {
      helper = "size";
      stack_offset = 0;
      y = selector_offset;
    }
  }
  std::vector<TypeSet> input = types_->input(bci(bcp));
  bool can_be_built_in = static_cast<int>(input.size()) != stack_offset + 1 || input[0].is_block() ||
      std::any_of(built_in.begin(), built_in.end(), [&](Smi* id) { return input[0].contains(Smi::value(id)); });
  if (can_be_built_in) {
    emit_runtime_next(helper, next, y);
  } else {
    emit_virtual(bcp, next, stack_offset, selector_offset);
  }
}

void NativeGenerator::emit_arithmetic(uint8* bcp, uint8* next, Opcode opcode, const char* helper, const char* float_op) {
  Operands info = operands(bcp);
  if (stays_in_block(bcp)) {
    if (info.are_floats) {
      emit_float_operation(bcp, float_op);
    } else {
      emit_int_operation(bcp, opcode, helper);
    }
    return;
  }
  bool is_hot = is_hot_site(bcp);
  bool use_smis = info.can_be_smis && (info.is_likely || is_hot);
  // Boxing the result takes more code than calling the runtime.
  bool use_floats = float_op != null && info.can_be_floats && is_hot;
  if (use_smis || use_floats) {
    int kept = keep_on_top(2);
    std::string left = operand(1, kept);
    std::string right = operand(0, kept);
    auto finish = [&] {
      if (kept == 2) {
        push("result");
      } else {
        drop_push(2 - kept, "result");
      }
      emit_goto(next);
    };
    scope([&] {
      line("Object* result = nullptr;");
      if (use_smis) {
        std::string check = smi_check(info, left, right);
        if (!check.empty()) check += " && ";
        if_likely(cat(check, helper, "(", left, ", ", right, ", &result)"), finish);
      }
      if (use_floats) {
        std::string check = info.are_floats ? "" : cat("native_are_doubles(", left, ", ", right, ") && ");
        std::string value = cat("native_double_value(", left, ") ", float_op, " native_double_value(", right, ")");
        if_likely(cat(check, "native_box_double(c, ", value, ", &result)"), finish);
      }
    });
  }
  flush_stack();
  emit_operation(bcp, next, opcode);
}

// The values that are tracked instead of being on the stack.

void NativeGenerator::track(const std::string& text) {
  tracked_.push_back({ -1, text, false, -1 });
}

void NativeGenerator::track_local(int index) {
  int size = static_cast<int>(tracked_.size());
  if (index < size) {
    tracked_.push_back(tracked_[size - 1 - index]);
  } else {
    tracked_.push_back({ index - size + pending_drops_, "", false, -1 });
  }
}

void NativeGenerator::pop_tracked(int count) {
  while (count > 0 && !tracked_.empty()) {
    tracked_.pop_back();
    count--;
  }
  pending_drops_ += count;
}

// Writes everything but the given number of values to the stack. Returns how
// many values are left, which is less if the rest are on the stack already.
// Most code can't use unboxed doubles, so it has to say that it can.
int NativeGenerator::keep_on_top(int count, bool allow_doubles) {
  int size = static_cast<int>(tracked_.size());
  int kept = std::min(count, size);
  if (!allow_doubles) {
    for (int i = size - kept; i < size; i++) {
      if (tracked_[i].is_double) kept = 0;
    }
  }
  int written = size - kept;
  if (pending_drops_ != 0) drop(pending_drops_);
  for (int i = 0; i < written; i++) {
    if (tracked_[i].is_double) {
      emit_box(tracked_[i].text);
    } else {
      push(tracked_[i].at(i - pending_drops_));
    }
  }
  tracked_.erase(tracked_.begin(), tracked_.begin() + written);
  for (auto& value : tracked_) {
    if (value.slot >= 0) value.slot += written - pending_drops_;
  }
  pending_drops_ = 0;
  return kept;
}

void NativeGenerator::flush_stack() {
  keep_on_top(0);
}

// The value at the given index after a call to keep_on_top.
std::string NativeGenerator::operand(int index, int kept) const {
  if (index < kept) return tracked_[tracked_.size() - 1 - index].at(0);
  return stack_at(index - kept);
}

// The double at the given index after a call to keep_on_top.
std::string NativeGenerator::double_operand(int index, int kept) const {
  if (index < kept && tracked_[tracked_.size() - 1 - index].is_double) {
    return tracked_[tracked_.size() - 1 - index].text;
  }
  return cat("native_double_value(", operand(index, kept), ")");
}

// Integers are done right here. Overflowing into a large integer needs the
// runtime, but it doesn't run any Toit code, so it's a plain call.
void NativeGenerator::emit_int_operation(uint8* bcp, Opcode opcode, const char* helper) {
  Operands info = operands(bcp);
  int kept = keep_on_top(2);
  auto slow_path = [&] {
    auto saved = tracked_;
    flush_stack();
    line(cat("NATIVE_RUNTIME_CALL(native_call_int_stub(sp, c, ", opcode, "));"));
    tracked_ = saved;
  };
  if (info.can_be_smis && (info.is_likely || is_hot_site(bcp))) {
    std::string left = operand(1, kept);
    std::string right = operand(0, kept);
    std::string check = smi_check(info, left, right);
    if (!check.empty()) check += " && ";
    scope([&] {
      line("Object* result = nullptr;");
      line(cat("if (NATIVE_LIKELY(", check, helper, "(", left, ", ", right, ", &result))) {"));
      if (kept == 2) {
        push("result");
      } else {
        drop_push(2 - kept, "result");
      }
      line("} else {");
      slow_path();
      line("}");
    });
  } else {
    slow_path();
  }
  pop_tracked(kept);
}

// Known floats stay unboxed for as long as nothing else needs to see them. If
// an operand is an object nobody else can see, we keep the result in that.
void NativeGenerator::emit_float_operation(uint8* bcp, const char* float_op) {
  // If both operands are tracked, the stack doesn't change, so what's below them
  // can stay where it is too.
  int kept = tracked_.size() > 2 ? 2 : keep_on_top(2, true);
  std::string value = cat(double_operand(1, kept), " ", float_op, " ", double_operand(0, kept));
  auto reused = current_info_->reused_floats.find(bcp);
  if (reused != current_info_->reused_floats.end() && reused->second >= kept) {
    bool reuses_left = reused->second == 1;
    line(cat("native_set_double_value(", operand(reused->second, kept), ", ", value, ");"));
    if (reuses_left) {
      if (kept == 0) drop(1);
      pop_tracked(kept);
    } else {
      stack_at_put(1, stack_at(0));
      drop(1);
    }
    return;
  }
  std::string name = cat("d", double_count_++);
  line(cat("double ", name, " = ", value, ";"));
  pop_tracked(2);
  tracked_.push_back({ -1, name, true, -1 });
}

// Boxing only needs the runtime when new space is full. Code that isn't marked
// as hot can still be called from loops, and the stub is much slower than this.
void NativeGenerator::emit_box(const std::string& value) {
  std::string slow_path = cat("NATIVE_RUNTIME_CALL(native_call_double_stub(sp, c, ", value, "));");
  scope([&] {
    line("Object* box = nullptr;");
    line(cat("if (NATIVE_LIKELY(native_box_double(c, ", value, ", &box))) {"));
    push("box");
    line("} else {");
    line(slow_path);
    line("}");
  });
}

void NativeGenerator::emit_relational(uint8* bcp, uint8* next, Opcode opcode, const char* op) {
  Operands operands = this->operands(bcp);
  bool is_merged = current_info_->merged_comparisons.count(bcp) != 0;
  int kept = (is_merged || operands.are_floats) ? keep_on_top(2, operands.are_floats) : 0;
  std::string left = operand(1, kept);
  std::string right = operand(0, kept);
  std::string smi_compare = cat("NATIVE_COMPARE_SMIS(", left, ", ", op, ", ", right, ")");
  if (operands.are_ints || operands.are_floats) {
    std::string compare = smi_compare;
    if (operands.are_floats) {
      compare = cat(double_operand(1, kept), " ", op, " ", double_operand(0, kept));
    } else if (!operands.are_smis()) {
      compare = cat("NATIVE_COMPARE_INTS(", smi_check(operands, left, right), ", ", left, ", ", op, ", ", right, ")");
    }
    if (is_merged) {
      // There is no need to create a boolean just to branch on it. The code
      // that is branched to can be right here, where it could shadow the name.
      Opcode next_opcode = static_cast<Opcode>(*next);
      std::string taken = cat("taken", nesting_);
      scope([&] {
        line(cat("bool ", taken, " = ", compare, ";"));
        pop_tracked(kept);
        if (kept != 2) drop(2 - kept);
        std::string condition = next_opcode == BRANCH_IF_TRUE ? taken : "!" + taken;
        emit_branch(next + Utils::read_unaligned_uint16(next + 1), condition, false, null);
      });
    } else if (operands.are_floats) {
      scope([&] {
        line(cat("bool result = ", compare, ";"));
        pop_tracked(2);
        flush_stack();
        push(boolean("result"));
      });
    } else {
      drop_push(2, boolean(compare));
    }
    return;
  }
  // Comparisons are too small for the check to matter for the size.
  if (operands.can_be_smis) {
    if_likely(smi_check(operands), [&] {
      line(cat("bool result = ", smi_compare, ";"));
      emit_fast_result(next, "result");
    });
  }
  emit_operation(bcp, next, opcode);
}

// Finishes the fast path of a comparison that can also take a slow path. The
// slow path produces a boolean and continues at the next bytecode, but
// if that is a branch, the fast path can go directly to where it goes.
void NativeGenerator::emit_fast_result(uint8* next, const std::string& result) {
  Opcode next_opcode = static_cast<Opcode>(*next);
  if (branches_after_comparison(next)) {
    uint8* target = next + Utils::read_unaligned_uint16(next + 1);
    uint8* fall_through = next + BRANCH_IF_TRUE_LENGTH;
    bool on_true = next_opcode == BRANCH_IF_TRUE;
    drop(2);
    if_(result, [&] {
      emit_goto(on_true ? target : fall_through);
    });
    tail_call(label(on_true ? fall_through : target));
    return;
  }
  drop_push(2, boolean(result));
  emit_goto(next);
}

void NativeGenerator::emit_bit_operation(uint8* bcp, uint8* next, Opcode opcode, const char* op, const char* helper) {
  if (operands(bcp).are_smis()) {
    // Smis have a zero tag, so we can work directly on the tagged values.
    drop_push(2, cat("NATIVE_OBJECT(NATIVE_WORD(STACK_AT(1)) ", op, " NATIVE_WORD(STACK_AT(0)))"));
    return;
  }
  emit_arithmetic(bcp, next, opcode, helper);
}

// The runtime has to look at the class of the receiver to find out what it is
// dealing with. The propagated types tell us which kinds of collections the
// receiver can be, so we only generate code for those. If there is just one
// possibility, it doesn't even need a check.
std::vector<NativeGenerator::Collection> NativeGenerator::collections_at(uint8* bcp, int stack_offset) const {
  std::vector<Collection> result;
  std::vector<TypeSet> input = types_->input(bci(bcp));
  if (static_cast<int>(input.size()) != stack_offset + 1 || input[0].is_block()) return result;
  bool is_certain = input[0].size(TypeSet::words_per_type(program_)) == 1;
  // It's worth the code in hot places, and everywhere the types are precise
  // enough for it to be small.
  if (!is_certain && !is_hot_site(bcp)) return result;
  std::string receiver = stack_at(stack_offset);
  auto add = [&](Smi* id, const char* name) {
    int class_id = Smi::value(id);
    if (!input[0].contains(class_id)) return;
    std::string guard = is_certain
        ? std::string()
        : "native_class_id(" + receiver + ", SMI_ID) == " + std::to_string(class_id) + " && ";
    result.push_back({ name, guard });
  };
  add(program_->list_class_id(), is_hot_site(bcp) ? "large_list" : "list");
  add(program_->array_class_id(), "array");
  add(program_->byte_array_class_id(), "byte_array");
  add(program_->string_class_id(), "string");
  return result;
}

void NativeGenerator::emit_at(uint8* bcp, uint8* next) {
  for (auto& collection : collections_at(bcp, 1)) {
    emit_result_if(cat(collection.guard, "native_", collection.name, "_at(c, STACK_AT(1), STACK_AT(0), &result)"), 2, next);
  }
  emit_operation(bcp, next, INVOKE_AT);
}

void NativeGenerator::emit_at_put(uint8* bcp, uint8* next) {
  for (auto& collection : collections_at(bcp, 2)) {
    if (strcmp(collection.name, "string") == 0) continue;
    if (strcmp(collection.name, "byte_array") == 0) {
      emit_result_if(cat(collection.guard, "native_byte_array_at_put(STACK_AT(2), STACK_AT(1), STACK_AT(0), &result)"), 3, next);
      continue;
    }
    if_likely(cat(collection.guard, "native_", collection.name, "_at_put(c, STACK_AT(2), STACK_AT(1), STACK_AT(0), ",
        needs_write_barrier(bcp, 2) ? "true" : "false", ")"), [&] {
      drop_push(3, "STACK_AT(0)");
      emit_goto(next);
    });
  }
  emit_operation(bcp, next, INVOKE_AT_PUT);
}

void NativeGenerator::emit_size(uint8* bcp, uint8* next) {
  for (auto& collection : collections_at(bcp, 0)) {
    if (strcmp(collection.name, "string") == 0) {
      emit_result_if(cat(collection.guard, "native_string_size(STACK_AT(0), &result)"), 1, next);
      continue;
    }
    // The size of a list is a field. It's the same for big lists.
    if (strcmp(collection.name, "list") != 0 && strcmp(collection.name, "large_list") != 0) continue;
    if_likely(cat(collection.guard, "native_is_smi(native_field(STACK_AT(0), 1))"), [&] {
      stack_at_put(0, "native_field(STACK_AT(0), 1)");
      emit_goto(next);
    });
  }
  emit_operation(bcp, next, INVOKE_SIZE);
}

void NativeGenerator::emit_branch(uint8* target, const std::string& condition, bool is_back, uint8* entry) {
  auto branch = [&] {
    if (is_back) {
      if_unlikely("NativeRuntime::is_preempted(c)", [&] {
        emit_runtime("preempt", address_of(label(target)), pruned_entry(bci(entry) - Method::entry_offset()));
      });
    }
    emit_goto(target);
  };
  if (condition.empty()) {
    branch();
  } else {
    if_(condition, branch);
  }
}

bool NativeGenerator::next_is_float_operation(uint8* next) const {
  Opcode opcode = static_cast<Opcode>(*next);
  bool is_arithmetic = opcode == INVOKE_ADD || opcode == INVOKE_SUB || opcode == INVOKE_MUL || opcode == INVOKE_DIV;
  return next < current_end_ && is_arithmetic && operands(next).are_floats;
}

// Returns the code for finding out if the value is true. Most of the time
// the types leave only one way to be false.
std::string NativeGenerator::truth_of(uint8* bcp, const std::string& value) const {
  std::vector<TypeSet> input = types_->input(bci(bcp));
  if (input.size() != 1 || input[0].is_block()) return cat("native_is_true(c, ", value, ")");
  bool can_be_false = input[0].contains(Smi::value(program_->false_class_id()));
  bool can_be_null = input[0].contains(Smi::value(program_->null_class_id()));
  if (can_be_false && can_be_null) return cat("native_is_true(c, ", value, ")");
  return cat(value, can_be_false ? " != c->false_object" : " != c->null_object");
}

// Returns the value on top of the stack for a branch that consumes it.
std::string NativeGenerator::pop_for_branch() {
  int kept = keep_on_top(1);
  std::string value = kept == 1 ? operand(0, 1) : "POP()";
  pop_tracked(kept);
  return value;
}

// Stores only need to tell the garbage collector about pointers to new objects.
bool NativeGenerator::needs_write_barrier(uint8* bcp, int index) const {
  std::vector<TypeSet> input = types_->input(bci(bcp));
  if (static_cast<int>(input.size()) <= index || input[index].is_block()) return true;
  TypeSet::Iterator it(input[index], TypeSet::words_per_type(program_));
  while (it.has_next()) {
    int id = it.next();
    bool is_immediate = id == Smi::value(program_->smi_class_id()) ||
        id == Smi::value(program_->null_class_id()) ||
        id == Smi::value(program_->true_class_id()) ||
        id == Smi::value(program_->false_class_id());
    if (!is_immediate) return true;
  }
  return false;
}

void NativeGenerator::emit_load_field(int field) {
  if (keep_on_top(1) == 1) {
    std::string object = operand(0, 1);
    pop_tracked(1);
    push(field_of(object, field));
  } else {
    stack_at_put(0, field_of(stack_at(0), field));
  }
}

// The bodies of 'repeat' and 'do' are blocks. The code here runs each time the
// block returns, which leaves its result on top of the stack. Below that is
// the current index, the frame and the arguments.
void NativeGenerator::emit_loop_intrinsic(uint8* bcp, uint8* next, bool is_array) {
  int arguments = 1 + Interpreter::FRAME_SIZE;
  drop(1);
  scope([&] {
    line("Object* current = STACK_AT(0);");
    line(cat("Object* block = ", stack_at(arguments), ";"));
    if_(cat("NATIVE_WORD(current) >= NATIVE_WORD(", stack_at(arguments + 1), ")"), [&] {
      if_("current == native_smi(0)", [&] {
        // The block is never called, so nothing has checked its arguments.
        stack_at_put(0, "native_smi(1)");
        push("block");
        push(return_address(label(next)));
        line("NativeFn check = NATIVE_FN(*NativeRuntime::from_block(c, block));");
        tail_call("check", address_of(label(bcp)), "NATIVE_CHECK_LOOP_BLOCK", "t");
      });
      drop(1);
      line("POP();  // The frame marker.");
      line("NativeFn next = NATIVE_FN(POP());");
      drop(is_array ? 2 : 1);
      stack_at_put(0, "c->null_object");
      tail_call("next");
    });
    stack_at_put(0, "NATIVE_OBJECT(NATIVE_WORD(current) + NATIVE_WORD(native_smi(1)))");
    if (is_array) {
      line(cat("Object* element = *native_array_slot(", stack_at(arguments + 2), ", static_cast<uintptr_t>(native_smi_value(current)));"));
    }
    push("block");
    line("NATIVE_SPLIT_STORES();");
    push(is_array ? "element" : "current");
    line("NativeFn target = NATIVE_FN(*NativeRuntime::from_block(c, block));");
    tail_call("target", address_of(label(bcp)), 2, "t");
  });
}

void NativeGenerator::emit_store_field(const char* instance, int field, bool needs_barrier) {
  const char* store = needs_barrier ? "native_set_field(c, " : "native_set_field_no_barrier(";
  line(cat(store, instance, ", ", field, ", value);"));
}

// Returns a condition for whether the value passes a type check. The types tell
// us which classes the value can have, and we only have to tell those apart.
// Often that means comparing with null, or knowing the answer already.
std::string NativeGenerator::typecheck_condition(uint8* bcp, const std::string& value, bool is_interface, int encoded) const {
  bool is_nullable = (encoded & 1) != 0;
  int index = encoded >> 1;
  int null_id = Smi::value(program_->null_class_id());
  int smi_id = Smi::value(program_->smi_class_id());
  auto passes = [&](int id) {
    if (is_nullable && id == null_id) return true;
    if (is_interface) return has_method(id, program_->interface_check_offsets[index]);
    return program_->class_check_ids[2 * index] <= id && id < program_->class_check_ids[2 * index + 1];
  };

  std::vector<TypeSet> input = types_->input(bci(bcp));
  bool is_known = input.size() == 1 && !input[0].is_block();
  // These are sorted.
  std::vector<int> passing;
  std::vector<int> failing;
  for (int id = 0; id < program_->class_bits.length(); id++) {
    if (is_known && !input[0].contains(id)) continue;
    (passes(id) ? passing : failing).push_back(id);
  }
  if (failing.empty()) return "true";
  if (passing.empty()) return "false";

  auto is_only = [](const std::vector<int>& ids, int id) { return ids.size() == 1 && ids[0] == id; };
  std::string is_null = value + " == c->null_object";
  if (is_only(passing, null_id)) return is_null;
  if (is_only(failing, null_id)) return value + " != c->null_object";
  if (is_only(passing, smi_id)) return "native_is_smi(" + value + ")";
  if (is_only(failing, smi_id)) return "!native_is_smi(" + value + ")";

  auto passing_is_range = [&] {
    return std::none_of(failing.begin(), failing.end(), [&](int id) { return passing.front() < id && id < passing.back(); });
  };
  std::string null_check;
  auto null_probe = std::find(passing.begin(), passing.end(), null_id);
  if (null_probe != passing.end() && !passing_is_range()) {
    passing.erase(null_probe);
    null_check = is_null + " || ";
  }
  if (!passing_is_range()) {
    ASSERT(is_interface);
    return cat(null_check, "NativeRuntime::is_interface(c, ", value, ", ", program_->interface_check_offsets[index], ")");
  }
  int first = passing.front();
  int last = passing.back();
  bool can_be_smi = !is_known || input[0].contains(smi_id);
  std::string id = class_id_expression(value, can_be_smi);
  if (first == last) return cat(null_check, id, " == ", first);
  if (failing.front() > last) return cat(null_check, id, " <= ", last);
  if (failing.back() < first) return cat(null_check, id, " >= ", first);
  return cat(null_check, "native_is_between(", id, ", ", first, ", ", last, ")");
}

void NativeGenerator::emit_is(uint8* bcp, bool is_interface, int encoded) {
  stack_at_put(0, boolean(typecheck_condition(bcp, stack_at(0), is_interface, encoded)));
}

void NativeGenerator::emit_as(uint8* bcp, uint8* next, int stack_offset, bool is_interface, int encoded) {
  std::string condition = typecheck_condition(bcp, stack_at(stack_offset), is_interface, encoded);
  if (condition != "true") {
    if_unlikely("!(" + condition + ")", [&] {
      // The failure consumes the value.
      if (static_cast<Opcode>(*bcp) == AS_LOCAL) push(stack_at(stack_offset));
      emit_runtime_next("as_failure", next, bci(next));
    });
  }
  emit_goto(next);
}

void NativeGenerator::emit_tail_frame_move(int height, int outer_arity, int call_arity) {
  int parameter_start = height + Interpreter::FRAME_SIZE + outer_arity;
  spill();
  scope([&] {
    line(cat("Object* return_address = sp[", (height + 1), "];"));
    line(cat("memmove(sp + ", (parameter_start - call_arity), ", sp, ", call_arity, " * sizeof(Object*));"));
    line(cat("sp += ", (parameter_start - call_arity), ";"));
    line("*(--sp) = return_address;");
    line("*(--sp) = c->frame_marker;");
  });
  reload();
}

// Returns whether the code for the bytecode knows about values that haven't
// been written to the stack. All other bytecodes get to see the whole stack.
bool NativeGenerator::uses_tracked_stack(const MethodInfo& info, uint8* bcp) const {
  switch (static_cast<Opcode>(*bcp)) {
    case LOAD_LOCAL:
    case LOAD_LOCAL_WIDE:
    case LOAD_LOCAL_0:
    case LOAD_LOCAL_1:
    case LOAD_LOCAL_2:
    case LOAD_LOCAL_3:
    case LOAD_LOCAL_4:
    case LOAD_LOCAL_5:
    case LOAD_LITERAL:
    case LOAD_LITERAL_WIDE:
    case LOAD_NULL:
    case LOAD_SMI_0:
    case LOAD_SMIS_0:
    case LOAD_SMI_1:
    case LOAD_SMI_U8:
    case LOAD_SMI_U16:
    case LOAD_SMI_U32:
    case LOAD_FIELD:
    case LOAD_FIELD_WIDE:
    case LOAD_OUTER:
    case POP:
    case POP_1:
    case BRANCH_IF_TRUE:
    case BRANCH_IF_FALSE:
    case BRANCH_IF_NOT_NULL:
    case INVOKE_ADD:
    case INVOKE_SUB:
    case INVOKE_MUL:
    case INVOKE_BIT_SHL:
    case INVOKE_BIT_SHR:
    case INVOKE_BIT_USHR:
    case INVOKE_DIV:
    case INVOKE_MOD:
      return true;
    case INVOKE_BIT_OR:
    case INVOKE_BIT_XOR:
    case INVOKE_BIT_AND:
      return !operands(bcp).are_smis();
    case INVOKE_EQ:
    case INVOKE_LT:
    case INVOKE_LTE:
    case INVOKE_GT:
    case INVOKE_GTE:
      return info.merged_comparisons.count(bcp) != 0 || operands(bcp).are_floats;
    case INVOKE_STATIC:
    case INVOKE_VIRTUAL:
    case INVOKE_VIRTUAL_GET: {
      auto probe = info.inlined_calls.find(bcp);
      return probe != info.inlined_calls.end() && probe->second.is_primitive;
    }
    default:
      return false;
  }
}

void NativeGenerator::emit_opcode(const MethodInfo& info, uint8* bcp) {
  Opcode opcode = static_cast<Opcode>(*bcp);
  int length = opcode_length[opcode];
  uint8* next = bcp + length;
  int byte1 = bcp[1];
  int wide1 = Utils::read_unaligned_uint16(bcp + 1);

  // Some of the bytecodes have a wide variant that only differs in the encoding.
  auto arg = [&](Opcode wide) { return (opcode == wide) ? wide1 : byte1; };

  if (!uses_tracked_stack(info, bcp)) flush_stack();

  switch (opcode) {
    case LOAD_LOCAL:
    case LOAD_LOCAL_WIDE:
      track_local(arg(LOAD_LOCAL_WIDE));
      break;
    case LOAD_LOCAL_0:
    case LOAD_LOCAL_1:
    case LOAD_LOCAL_2:
    case LOAD_LOCAL_3:
    case LOAD_LOCAL_4:
    case LOAD_LOCAL_5:
      track_local(opcode - LOAD_LOCAL_0);
      break;
    case POP_LOAD_LOCAL:
      stack_at_put(0, stack_at((byte1 + 1)));
      break;
    case STORE_LOCAL:
      stack_at_put(byte1, stack_at(0));
      break;
    case STORE_LOCAL_POP:
      stack_at_put(byte1, stack_at(0));
      drop(1);
      break;
    case LOAD_OUTER:
      // Only floats read their operands once, which makes it worth it to leave it
      // to the operation to load it.
      if (next_is_float_operation(next) && !tracked_.empty() && tracked_.back().slot >= 0 && tracked_.back().outer < 0) {
        tracked_.back().outer = byte1;
      } else {
        flush_stack();
        line(cat("STACK_AT_PUT(0, NativeRuntime::from_block(c, STACK_AT(0))[", byte1, "]);"));
      }
      break;
    case STORE_OUTER:
      scope([&] {
        line("Object* value = POP();");
        line(cat("NativeRuntime::from_block(c, STACK_AT(0))[", byte1, "] = value;"));
        stack_at_put(0, "value");
      });
      break;
    case LOAD_FIELD:
    case LOAD_FIELD_WIDE:
      emit_load_field(arg(LOAD_FIELD_WIDE));
      break;
    case LOAD_FIELD_LOCAL:
      push(field_of(stack_at(byte1 & 0x0f), byte1 >> 4));
      break;
    case POP_LOAD_FIELD_LOCAL:
      stack_at_put(0, field_of(stack_at((byte1 & 0x0f) + 1), byte1 >> 4));
      break;
    case STORE_FIELD:
    case STORE_FIELD_WIDE:
      scope([&] {
        line("Object* value = POP();");
        emit_store_field("STACK_AT(0)", arg(STORE_FIELD_WIDE), needs_write_barrier(bcp, 1));
        stack_at_put(0, "value");
      });
      break;
    case STORE_FIELD_POP:
      scope([&] {
        line("Object* value = POP();");
        emit_store_field("POP()", byte1, needs_write_barrier(bcp, 1));
      });
      break;
    case LOAD_LITERAL:
    case LOAD_LITERAL_WIDE:
      track(cat("c->literals[", arg(LOAD_LITERAL_WIDE), "]"));
      break;
    case LOAD_NULL:
      track("c->null_object");
      break;
    case LOAD_SMI_0:
      track(smi(0));
      break;
    case LOAD_SMIS_0:
      for (int i = 0; i < byte1; i++) track(smi(0));
      break;
    case LOAD_SMI_1:
      track(smi(1));
      break;
    case LOAD_SMI_U8:
      track(smi(byte1));
      break;
    case LOAD_SMI_U16:
      track(smi(wide1));
      break;
    case LOAD_SMI_U32:
      track(smi(Utils::read_unaligned_uint32(bcp + 1)));
      break;
    case LOAD_METHOD: {
      int id = Utils::read_unaligned_uint32(bcp + 1);
      Method target(program_->bytecodes, id);
      if (target.is_block_method()) {
        // The function pointer looks like a smi to the garbage collector.
        push(return_address(block_entry_label(id)));
      } else {
        push(smi(pruned_id(id)));
      }
      break;
    }
    case LOAD_GLOBAL_VAR:
    case LOAD_GLOBAL_VAR_WIDE:
      line(cat("PUSH(c->globals[", arg(LOAD_GLOBAL_VAR_WIDE), "]);"));
      break;
    case LOAD_GLOBAL_VAR_DYNAMIC:
      emit_runtime_next("load_global_dynamic", next, 0);
      break;
    case LOAD_GLOBAL_VAR_LAZY:
    case LOAD_GLOBAL_VAR_LAZY_WIDE: {
      int index = arg(LOAD_GLOBAL_VAR_LAZY_WIDE);
      scope([&] {
        line(cat("Object* value = c->globals[", index, "];"));
        if_("native_is_instance(value) && native_heap_class_id(value) == c->lazy_initializer_class_id", [&] {
          push(smi(index));
          push("value");
          emit_call(method_id(program_->run_global_initializer()), next);
        });
        push("value");
      });
      emit_goto(next);
      break;
    }
    case STORE_GLOBAL_VAR:
    case STORE_GLOBAL_VAR_WIDE:
      line(cat("c->globals[", arg(STORE_GLOBAL_VAR_WIDE), "] = STACK_AT(0);"));
      break;
    case STORE_GLOBAL_VAR_DYNAMIC:
      emit_runtime_next("store_global_dynamic", next, 0);
      break;
    case LOAD_BLOCK:
      line(cat("PUSH(NativeRuntime::to_block(c, sp + ", (byte1 - 1), "));"));
      break;
    case LOAD_OUTER_BLOCK:
      line(cat("STACK_AT_PUT(0, NativeRuntime::to_block(c, &NativeRuntime::from_block(c, STACK_AT(0))[", byte1, "]));"));
      break;
    case POP:
      pop_tracked(byte1);
      break;
    case POP_1:
      pop_tracked(1);
      break;
    case ALLOCATE:
    case ALLOCATE_WIDE:
      emit_runtime_next("allocate", next, arg(ALLOCATE_WIDE));
      break;
    case IS_CLASS:
    case IS_CLASS_WIDE:
      emit_is(bcp, false, arg(IS_CLASS_WIDE));
      break;
    case IS_INTERFACE:
    case IS_INTERFACE_WIDE:
      emit_is(bcp, true, arg(IS_INTERFACE_WIDE));
      break;
    case AS_CLASS:
    case AS_CLASS_WIDE:
      emit_as(bcp, next, 0, false, arg(AS_CLASS_WIDE));
      break;
    case AS_INTERFACE:
    case AS_INTERFACE_WIDE:
      emit_as(bcp, next, 0, true, arg(AS_INTERFACE_WIDE));
      break;
    case AS_LOCAL:
      // The class index has no room for a bit that says if null is allowed.
      emit_as(bcp, next, byte1 >> 5, false, (byte1 & 0x1f) << 1);
      break;
    case INVOKE_STATIC:
      if (emit_inlined_leaf(info, bcp) || emit_number_primitive(bcp)) break;
      emit_call(program_->dispatch_table[wide1], next);
      break;
    case INVOKE_STATIC_TAIL: {
      int id = program_->dispatch_table[wide1];
      Method target(program_->bytecodes, id);
      emit_tail_frame_move(bcp[3], bcp[4], target.arity());
      tail_call(method_label(id));
      break;
    }
    case INVOKE_BLOCK:
      scope([&] {
        line(cat("Object** block = NativeRuntime::from_block(c, STACK_AT(", (byte1 - 1), "));"));
        line("NativeFn target = NATIVE_FN(*block);");
        tail_call("target", address_of(label(next)), byte1, "t");
      });
      break;
    case INVOKE_LAMBDA_TAIL:
      emit_runtime("lambda_tail", address_of(label(next)), byte1);
      break;
    case INVOKE_INITIALIZER_TAIL:
      emit_runtime("initializer_tail", "nullptr", static_cast<word>(bcp[2]) << 16 | bcp[1]);
      break;
    case INVOKE_VIRTUAL:
    case INVOKE_VIRTUAL_WIDE:
      if (emit_inlined_leaf(info, bcp) || emit_number_primitive(bcp)) break;
      emit_virtual(bcp, next, arg(INVOKE_VIRTUAL_WIDE), Utils::read_unaligned_uint16(bcp + (opcode == INVOKE_VIRTUAL ? 2 : 3)));
      break;
    case INVOKE_VIRTUAL_GET:
      if (emit_inlined_accessor(bcp, next) || emit_inlined_leaf(info, bcp) || emit_number_primitive(bcp)) break;
      emit_virtual(bcp, next, 0, wide1);
      break;
    case INVOKE_VIRTUAL_SET:
      if (emit_inlined_accessor(bcp, next) || emit_inlined_leaf(info, bcp)) break;
      emit_virtual(bcp, next, 1, wide1);
      break;
    case INVOKE_ADD:
      emit_arithmetic(bcp, next, opcode, "native_add", "+");
      break;
    case INVOKE_SUB:
      emit_arithmetic(bcp, next, opcode, "native_sub", "-");
      break;
    case INVOKE_LT:
      emit_relational(bcp, next, opcode, "<");
      break;
    case INVOKE_LTE:
      emit_relational(bcp, next, opcode, "<=");
      break;
    case INVOKE_GT:
      emit_relational(bcp, next, opcode, ">");
      break;
    case INVOKE_GTE:
      emit_relational(bcp, next, opcode, ">=");
      break;
    case INVOKE_EQ:
      if (operands(bcp).are_ints || operands(bcp).are_floats) {
        emit_relational(bcp, next, opcode, "==");
      } else if (operands(bcp).is_likely || is_hot_site(bcp)) {
        scope([&] {
          line("int equals = native_equals(c, STACK_AT(1), STACK_AT(0));");
          if_likely("equals >= 0", [&] {
            emit_fast_result(next, "equals == 1");
          });
        });
        emit_operation(bcp, next, opcode);
      } else {
        emit_runtime_next("binary", next, opcode);
      }
      break;
    case INVOKE_BIT_OR:
      emit_bit_operation(bcp, next, opcode, "|", "native_bit_or");
      break;
    case INVOKE_BIT_XOR:
      emit_bit_operation(bcp, next, opcode, "^", "native_bit_xor");
      break;
    case INVOKE_BIT_AND:
      emit_bit_operation(bcp, next, opcode, "&", "native_bit_and");
      break;
    case INVOKE_MUL:
      emit_arithmetic(bcp, next, opcode, "native_mul", "*");
      break;
    case INVOKE_BIT_SHL:
      emit_arithmetic(bcp, next, opcode, "native_shl");
      break;
    case INVOKE_BIT_SHR:
      emit_arithmetic(bcp, next, opcode, "native_shr");
      break;
    case INVOKE_BIT_USHR:
      emit_arithmetic(bcp, next, opcode, "native_ushr");
      break;
    case INVOKE_DIV:
      emit_arithmetic(bcp, next, opcode, "native_div", "/");
      break;
    case INVOKE_MOD:
      emit_arithmetic(bcp, next, opcode, "native_mod");
      break;
    case INVOKE_AT:
      emit_at(bcp, next);
      break;
    case INVOKE_AT_PUT:
      emit_at_put(bcp, next);
      break;
    case INVOKE_SIZE:
      emit_size(bcp, next);
      break;
    case BRANCH:
      emit_goto(bcp + wide1);
      break;
    case BRANCH_IF_TRUE:
      emit_branch(bcp + wide1, truth_of(bcp, pop_for_branch()), false, null);
      break;
    case BRANCH_IF_FALSE:
      emit_branch(bcp + wide1, cat("!(", truth_of(bcp, pop_for_branch()), ")"), false, null);
      break;
    case BRANCH_IF_NOT_NULL:
      emit_branch(bcp + wide1, pop_for_branch() + " != c->null_object", false, null);
      break;
    case BRANCH_BACK:
    case BRANCH_BACK_IF_TRUE:
    case BRANCH_BACK_IF_FALSE:
    case BRANCH_BACK_IF_NOT_NULL: {
      uint8* entry = bcp - Utils::read_unaligned_uint16(bcp + 3);
      std::string truth = truth_of(bcp, "POP()");
      std::string condition;
      if (opcode == BRANCH_BACK_IF_TRUE) condition = truth;
      if (opcode == BRANCH_BACK_IF_FALSE) condition = cat("!(", truth, ")");
      if (opcode == BRANCH_BACK_IF_NOT_NULL) condition = "POP() != c->null_object";
      emit_branch(bcp - wide1, condition, true, entry);
      break;
    }
    case PRIMITIVE: {
      int index = Utils::read_unaligned_uint16(bcp + 2);
      emit_fast_primitive(byte1, index);
      word y = (static_cast<word>(index) << 16) | (byte1 << 8) | module_infos[byte1][index].arity;
      spill();
      tail_call("NativeRuntime::primitive", address_of(label(next)), y, "NATIVE_OBJECT(&" + primitive_name(byte1, index) + ")");
      break;
    }
    case THROW:
      emit_runtime("throw_exception", "nullptr", 0);
      break;
    case RETURN:
    case RETURN_NULL: {
      int offset = byte1;
      int arity = bcp[2];
      scope([&] {
        line(cat("Object* result = ", (opcode == RETURN ? "STACK_AT(0)" : "c->null_object"), ";"));
        line(cat("NativeFn next = NATIVE_FN(", stack_at(offset + 1), ");"));
        drop_push((offset + Interpreter::FRAME_SIZE + arity), "result");
        tail_call("next");
      });
      break;
    }
    case NON_LOCAL_RETURN:
      emit_runtime("non_local_return", "nullptr", static_cast<word>(byte1 & 0x0f) << 16 | (byte1 >> 4));
      break;
    case NON_LOCAL_RETURN_WIDE:
      emit_runtime("non_local_return", "nullptr",
          static_cast<word>(wide1) << 16 | Utils::read_unaligned_uint16(bcp + 3));
      break;
    case NON_LOCAL_BRANCH:
      emit_runtime("non_local_branch",
          "reinterpret_cast<void*>(" + std::to_string(pruned_branch_target(Utils::read_unaligned_uint32(bcp + 2))) + ")",
          byte1);
      break;
    case IDENTICAL:
      drop_push(2, "NativeRuntime::identical(c, STACK_AT(1), STACK_AT(0))");
      break;
    case LINK:
      spill();
      line("sp -= 4;");
      line("NativeRuntime::link(c, sp);");
      reload();
      break;
    case UNLINK:
      line("NativeRuntime::unlink(c, POP());");
      break;
    case UNWIND:
      emit_runtime_next("unwind", next, 0);
      break;
    case HALT:
      emit_runtime_next("halt", next, byte1);
      break;
    case INTRINSIC_SMI_REPEAT:
      emit_loop_intrinsic(bcp, next, false);
      break;
    case INTRINSIC_ARRAY_DO:
      emit_loop_intrinsic(bcp, next, true);
      break;
    case INTRINSIC_HASH_DO:
      emit_runtime_next("hash_do", bcp, 0);
      break;
    case INTRINSIC_HASH_FIND:
      // This is an optimization. If it fails, the code that follows does the work.
      drop(7);
      break;
    case ILLEGAL_END:
      UNREACHABLE();
  }
}

std::string generate_native_code(Program* program, TypeDatabase* types, std::vector<int> methods) {
  NativeGenerator generator(program, types, methods);
  return generator.generate();
}

} // namespace toit::compiler
} // namespace toit
