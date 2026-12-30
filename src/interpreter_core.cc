// Copyright (C) 2023 Toitware ApS.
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

#include "interpreter.h"
#include "process.h"
#include "objects_inline.h"

#include <cmath> // isnan, isinf

namespace toit {

// The vector of a large array is a large array itself if it has more than
// ARRAYLET_SIZE entries. Each level divides the size by ARRAYLET_SIZE, so
// even a large array whose size is the largest Smi has fewer levels than
// this. The vector is an ordinary field, though, and the fast path gives up
// on deeper nesting instead of recursing without bound.
static const int MAX_LARGE_ARRAY_DEPTH = 8;

// Perform a fast at. Return whether the fast at was performed. The return
// value is in the value parameter. The depth is the number of large arrays
// whose vector led to the receiver.
bool Interpreter::fast_at(Process* process, Object* receiver, Object* arg, bool is_put, Object** value, int depth) {
  if (!is_smi(arg)) return false;

  word n = Smi::value(arg);
  if (n < 0) return false;

  ByteArray* byte_array = null;
  Array* array = null;
  word length = 0;

  if (is_instance(receiver)) {
    Instance* instance = Instance::cast(receiver);
    Smi* class_id = instance->class_id();
    Program* program = process->program();
    Object* array_object;
    // Note: Assignment in condition.
    if (class_id == program->list_class_id() && is_array(array_object = instance->at(Instance::LIST_ARRAY_INDEX))) {
      // The backing storage in a list can be either an array -- or a
      // large array. Only optimize here if it isn't large.
      array = Array::cast(array_object);
      Object* size_object = instance->at(Instance::LIST_SIZE_INDEX);
      if (!is_smi(size_object)) return false;
      length = Smi::value(size_object);
      if (length > array->length()) return false;
    } else if (class_id == program->byte_array_slice_class_id()) {
      if (!(is_smi(instance->at(Instance::BYTE_ARRAY_SLICE_FROM_INDEX)) &&
            is_smi(instance->at(Instance::BYTE_ARRAY_SLICE_TO_INDEX  )))) {
        return false;
      }

      word from = Smi::value(instance->at(Instance::BYTE_ARRAY_SLICE_FROM_INDEX));
      word to = Smi::value(instance->at(Instance::BYTE_ARRAY_SLICE_TO_INDEX));
      if (from < 0) return false;
      n = from + n;
      if (n >= to) return false;
      // The index is checked against the length of the backing byte array below.

      Object* data = instance->at(Instance::BYTE_ARRAY_SLICE_BYTE_ARRAY_INDEX);
      if (is_byte_array(data)) {
        byte_array = ByteArray::cast(data);
      } else if (is_instance(data)) {
        Instance* data_instance = Instance::cast(data);
        if (data_instance->class_id() != program->byte_array_cow_class_id() ||
            (is_put && data_instance->at(Instance::BYTE_ARRAY_COW_IS_MUTABLE_INDEX) == program->false_object())) {
          return false;
        }
        Object* backing = data_instance->at(Instance::BYTE_ARRAY_COW_BACKING_INDEX);
        if (!is_byte_array(backing)) return false;
        byte_array = ByteArray::cast(backing);
      } else {
        return false;
      }
    } else if (class_id == program->large_array_class_id() || class_id == program->list_class_id()) {
      Object* size_object;
      Object* vector_object;
      if (class_id == program->large_array_class_id()) {
        size_object = instance->at(Instance::LARGE_ARRAY_SIZE_INDEX);
        vector_object = instance->at(Instance::LARGE_ARRAY_VECTOR_INDEX);
      } else {
        // List backed by large array.
        size_object = instance->at(Instance::LIST_SIZE_INDEX);
        Object* large_array_object = instance->at(Instance::LIST_ARRAY_INDEX);
        if (!is_instance(large_array_object)) return false;
        Instance* large_array = Instance::cast(large_array_object);
        if (large_array->class_id() != program->large_array_class_id()) return false;
        vector_object = large_array->at(Instance::LARGE_ARRAY_VECTOR_INDEX);
      }
      word size;
      if (is_smi(size_object)) {
        size = Smi::value(size_object);
      } else {
        return false;
      }
      if (n >= size) return false;
      word index = n / Array::ARRAYLET_SIZE;
      n = n % Array::ARRAYLET_SIZE;
      Object* arraylet;
      if (is_array(vector_object)) {
        // The common case. Avoid the recursive calls: they cost more than
        // the access itself.
        Array* vector = Array::cast(vector_object);
        if (index >= vector->length()) return false;
        arraylet = vector->at(index);
      } else {
        // Very large arrays have a large array as vector. Require it to be
        // smaller than this one, so that the recursion terminates.
        if (depth >= MAX_LARGE_ARRAY_DEPTH) return false;
        if (!is_instance(vector_object)) return false;
        Instance* vector = Instance::cast(vector_object);
        if (vector->class_id() != program->large_array_class_id()) return false;
        Object* vector_size = vector->at(Instance::LARGE_ARRAY_SIZE_INDEX);
        if (!is_smi(vector_size) || Smi::value(vector_size) >= size) return false;
        if (!fast_at(process, vector_object, Smi::from(index), /* is_put = */ false, &arraylet, depth + 1)) {
          return false;
        }
      }
      if (!is_array(arraylet)) return false;
      array = Array::cast(arraylet);
      length = array->length();
    } else if (class_id == program->byte_array_cow_class_id()) {
      if (is_put && instance->at(Instance::BYTE_ARRAY_COW_IS_MUTABLE_INDEX) == program->false_object()) return false;
      Object* backing = instance->at(Instance::BYTE_ARRAY_COW_BACKING_INDEX);
      if (!is_byte_array(backing)) return false;
      byte_array = ByteArray::cast(backing);
    } else if (class_id == program->list_slice_class_id()) {
      Object* from_object = instance->at(Instance::LIST_SLICE_FROM_INDEX);
      Object* to_object = instance->at(Instance::LIST_SLICE_TO_INDEX);
      if (!is_smi(from_object) || !is_smi(to_object)) return false;
      word from = Smi::value(from_object);
      if (from < 0 || n >= Smi::value(to_object) - from) return false;
      // The underlying list can be of any class that extends List, but
      // everything else is rare. It is never a slice, so this doesn't recurse
      // any further. The list could have become smaller, so it checks the index
      // again.
      Object* list = instance->at(Instance::LIST_SLICE_LIST_INDEX);
      if (!is_instance(list) || Instance::cast(list)->class_id() != program->list_class_id()) return false;
      return fast_at(process, list, Smi::from(from + n), is_put, value);
    } else {
      return false;
    }
  } else if (is_byte_array(receiver)) {
    byte_array = ByteArray::cast(receiver);
  } else if (is_array(receiver)) {
    array = Array::cast(receiver);
    length = array->length();
  } else {
    return false;
  }

  if (array != null) {
    if (n >= length) return false;

    if (is_put) {
      array->at_put(n, *value);
      return true;
    } else {
      (*value) = array->at(n);
      return true;
    }
  } else if (byte_array != null &&
       (!byte_array->has_external_address() ||
        byte_array->external_tag() == RawByteTag ||
        (!is_put && byte_array->external_tag() == MappedFileTag))) {
    ByteArray::Bytes bytes(byte_array);
    if (!bytes.is_valid_index(n)) return false;

    if (is_put) {
      if (!is_smi(*value)) return false;

      uint8 byte_value = (uint8) Smi::value(*value);
      bytes.at_put(n, byte_value);
      (*value) = Smi::from(byte_value);
      return true;
    } else {
      (*value) = Smi::from(bytes.at(n));
      return true;
    }
  }
  return false;
}

bool Interpreter::fast_size(Process* process, Object* receiver, Smi** result) {
  if (is_instance(receiver)) {
    Instance* instance = Instance::cast(receiver);
    Smi* class_id = instance->class_id();
    Program* program = process->program();
    if (class_id == program->list_class_id()) {
      Object* size_object = instance->at(Instance::LIST_SIZE_INDEX);
      if (!is_smi(size_object)) return false;
      *result = Smi::cast(size_object);
      return true;
    } else if (class_id == program->byte_array_slice_class_id()) {
      if (!(is_smi(instance->at(Instance::BYTE_ARRAY_SLICE_FROM_INDEX)) &&
            is_smi(instance->at(Instance::BYTE_ARRAY_SLICE_TO_INDEX  )))) {
        return false;
      }

      word from = Smi::value(instance->at(Instance::BYTE_ARRAY_SLICE_FROM_INDEX));
      word to = Smi::value(instance->at(Instance::BYTE_ARRAY_SLICE_TO_INDEX));
      if (from < 0 || from > to) return false;
      *result = Smi::from(to - from);
      return true;
    } else if (class_id == program->large_array_class_id()) {
      Object* size_object = instance->at(Instance::LARGE_ARRAY_SIZE_INDEX);
      if (!is_smi(size_object)) return false;
      *result = Smi::cast(size_object);
      return true;
    } else if (class_id == program->byte_array_cow_class_id()) {
      Object* backing = instance->at(Instance::BYTE_ARRAY_COW_BACKING_INDEX);
      if (!is_byte_array(backing)) return false;
      ByteArray::Bytes bytes(ByteArray::cast(backing));
      *result = Smi::from(bytes.length());
      return true;
    } else if (class_id == program->list_slice_class_id()) {
      Object* from_object = instance->at(Instance::LIST_SLICE_FROM_INDEX);
      Object* to_object = instance->at(Instance::LIST_SLICE_TO_INDEX);
      if (!is_smi(from_object) || !is_smi(to_object)) return false;
      word from = Smi::value(from_object);
      word to = Smi::value(to_object);
      if (from < 0 || from > to) return false;
      *result = Smi::from(to - from);
      return true;
    } else {
      return false;
    }
  } else if (is_byte_array(receiver)) {
    ByteArray::Bytes bytes(ByteArray::cast(receiver));
    *result = Smi::from(bytes.length());
    return true;
  } else if (is_array(receiver)) {
    Array* array = Array::cast(receiver);
    *result = Smi::from(array->length());
    return true;
  } else {
    return false;
  }
}

int Interpreter::compare_ints(int64 lhs_int, int64 rhs_int) {
  if (lhs_int < rhs_int) {
    return SIMPLE_LESS;
  } else if (lhs_int == rhs_int) {
    return SIMPLE_EQUAL;
  } else {
    return SIMPLE_GREATER;
  }
}

int Interpreter::compare_numbers(Object* lhs, Object* rhs) {
  int64 lhs_int = 0;
  int64 rhs_int = 0;
  bool lhs_is_int;
  bool rhs_is_int;
  if (is_smi(lhs)) {
    lhs_is_int = true;
    lhs_int = Smi::value(lhs);
  } else if (is_large_integer(lhs)) {
    lhs_is_int = true;
    lhs_int = LargeInteger::cast(lhs)->value();
  } else {
    lhs_is_int = false;
  }
  if (is_smi(rhs)) {
    rhs_is_int = true;
    rhs_int = Smi::value(rhs);
  } else if (is_large_integer(rhs)) {
    rhs_is_int = true;
    rhs_int = LargeInteger::cast(rhs)->value();
  } else {
    rhs_is_int = false;
  }
  // Handle two ints.
  if (lhs_is_int && rhs_is_int) {
    return compare_ints(lhs_int, rhs_int);
  }
  // At least one is a double, so we convert to double.
  double lhs_double;
  double rhs_double;
  if (lhs_is_int) {
    lhs_double = static_cast<double>(lhs_int);
  } else if (is_double(lhs)) {
    lhs_double = Double::cast(lhs)->value();
  } else {
    return COMPARE_FAILED;
  }
  if (rhs_is_int) {
    rhs_double = static_cast<double>(rhs_int);
  } else if (is_double(rhs)) {
    rhs_double = Double::cast(rhs)->value();
  } else {
    return COMPARE_FAILED;
  }
  if (lhs_double < rhs_double) {  // Never true for NaNs.
    return SIMPLE_LESS;
  }
  if (lhs_double > rhs_double) {  // Never true for NaNs.
    return SIMPLE_GREATER;
  }
  if (lhs_double != rhs_double) {  // Must be NaNs involved.
    if (std::isnan(lhs_double)) {
      if (std::isnan(rhs_double)) {
        return COMPARE_RESULT_ZERO | COMPARE_FLAG_LESS_FOR_MIN;
      }
      return COMPARE_RESULT_PLUS_1 | COMPARE_FLAG_LESS_FOR_MIN;
    }
    ASSERT(std::isnan(rhs_double));
    return COMPARE_RESULT_MINUS_1;
  }
  // We only get this far if the doubles are equal.
  // Special treatment for plus/minus zero.
  if (lhs_double == 0.0) {
    if (std::signbit(lhs_double) == std::signbit(rhs_double)) {
      return SIMPLE_EQUAL;
    } else if (std::signbit(lhs_double)) {
      return COMPARE_RESULT_MINUS_1 | COMPARE_FLAG_LESS_EQUAL | COMPARE_FLAG_EQUAL | COMPARE_FLAG_GREATER_EQUAL | COMPARE_FLAG_LESS_FOR_MIN;
    } else {
      return COMPARE_RESULT_PLUS_1 | COMPARE_FLAG_LESS_EQUAL | COMPARE_FLAG_EQUAL | COMPARE_FLAG_GREATER_EQUAL;
    }
  }
  // They compared equal, non-zero, non-NaN, but we need to be careful if
  // one of them originally was an integer.  We know the other had no
  // fractional part and was in the 64 bit signed range (otherwise they
  // would not have tested equal), but it could be that they only appear
  // equal because precision was lost in the conversion to double.
  if (!lhs_is_int && !rhs_is_int) return SIMPLE_EQUAL;

  // Things get a bit strange near the limits of the 64 bit signed range.
  // Decimal             Nearest IEEE value  Hex of IEEE value     JS prints as
  // 9223372036854775295 9223372036854774784 0x7fff_ffff_ffff_f800 9223372036854775000
  // 9223372036854775296 9223372036854775808 0x8000_0000_0000_0000 9223372036854776000
  // 9223372036854776832 9223372036854775808 0x8000_0000_0000_0000 9223372036854776000
  // 9223372036854776833 9223372036854777856 0x8000_0000_0000_0800 9223372036854778000
  int64 the_int = lhs_is_int ? lhs_int : rhs_int;

  const int64 SHORTCUT_LIMIT = 0x20000000000000LL;
  if (-SHORTCUT_LIMIT <= the_int && the_int <= SHORTCUT_LIMIT) return SIMPLE_EQUAL;  // Optimization.

  double the_double = lhs_is_int ? rhs_double : lhs_double;

  if (the_double <= -9223372036854778e3) {
    return lhs_is_int ? SIMPLE_GREATER : SIMPLE_LESS;  // The double is below int.MIN, so they cannot be equal.
  }
  if (the_double >= 9223372036854776e3) {
    return lhs_is_int ? SIMPLE_LESS : SIMPLE_GREATER;  // The double is above int.MAX, so they cannot be equal.
  }
  // We now know the static casts can't fail, because we are in range.
  if (lhs_is_int) {
    return compare_ints(lhs_int, static_cast<int64>(rhs_double));
  } else {
    return compare_ints(static_cast<int64>(lhs_double), rhs_int);
  }
}

// Two ways to return:
// * Returns a negative Smi:
//     We should call the block.
//       The negative Smi indicates our progress in traversing the backing.
//       The entry_return indicates the element to pass to the block.
// * Returns another object:
//     We should return from the entire method with this value.
//       A positive Smi indicates our progress so far.
//       A null indicates we are done.
Object* Interpreter::hash_do(Program* program, Object* current, Object* backing, int step, Object* block_on_stack, Object** entry_return, bool check_block) {
  word c = 0;
  if (!is_smi(current)) {
    // First time.
    if (!is_instance(backing)) {
      // Normally the backing is null (empty map) or a list instance.
      // However a newly deserialized map has an array instead.
      if (!is_array(backing)) {
        return program->null_object();  // We are done.
      }
      if (step < 0) {
        // Start at the end of the array.
        c = Array::cast(backing)->length() + step;
      }
    } else {
      Instance* backing_list = Instance::cast(backing);
      if (backing_list->class_id() != program->list_class_id()) {
        return program->null_object();  // We are done.
      }
      if (step < 0) {
        // Start at the end of the list.
        Object* size = backing_list->at(Instance::LIST_SIZE_INDEX);
        if (!is_smi(size)) return program->null_object();  // We are done.
        c = Smi::value(size) + step;
      }
    }
    // Native blocks drop the arguments they don't need when they are called.
    if (check_block) {
      Smi* block = Smi::cast(*from_block(Smi::cast(block_on_stack)));
      Method target = Method(program->bytecodes, Smi::value(block));
      if ((step & 1) != 0) {
        ASSERT(step == 1 || step == -1);
        // Block for set should take 1 argument.
        if (target.arity() != 2) {
          return Smi::from(c);  // Bail out at this point.
        }
      } else {
        ASSERT(step == 2 || step == -2);
        // Block for map should take 1 or two arguments.
        if (!(2 <= target.arity() && target.arity() <= 3)) {
          return Smi::from(c);  // Bail out at this point.
        }
      }
    }
  } else {
    // Subsequent entries to the bytecode.
    c = Smi::value(current);
    c += step;
  }

  static const word INVALID_TOMBSTONE = -1;
  Object* first_tombstone_object = null;
  word first_tombstone = INVALID_TOMBSTONE;
  word tombstones_skipped = 0;
  while (true) {
    Object* entry;
    // This can fail if the user makes big changes to the collection in the
    // do block.  We don't support this, but we also don't want to crash.
    // We also hit out-of-range at the end of the iteration.
    bool in_range = fast_at(process_, backing, Smi::from(c), false, &entry);
    if (!in_range) {
      return program->null_object();  // Done - success.
    }
    if (is_smi(entry) || HeapObject::cast(entry)->class_id() != program->tombstone_class_id()) {
      if (first_tombstone != INVALID_TOMBSTONE && tombstones_skipped > 10) {
        // Too many tombstones in a row.
        Object* distance = Instance::cast(first_tombstone_object)->at(Instance::TOMBSTONE_DISTANCE_INDEX);
        word new_distance = c - first_tombstone;
        if (!is_smi(distance) || distance == Smi::from(0) || !Smi::is_valid(new_distance)) {
          // We can't overwrite the distance on a 0 instance of Tombstone_,
          // because it's the singleton instance, used many places.
          // Bail out to Toit code to fix this.
          return Smi::from(first_tombstone);  // Index to start from in Toit code.
        }
        ASSERT(!(-10 <= new_distance && new_distance <= 10));
        Instance::cast(first_tombstone_object)->at_put(0, Smi::from(new_distance));
      }
      *entry_return = entry;
      return Smi::from(-c - 1);  // Call block.
    } else {
      if (first_tombstone == INVALID_TOMBSTONE) {
        first_tombstone = c;
        first_tombstone_object = entry;
        tombstones_skipped = 0;
      } else {
        tombstones_skipped++;
      }
      Object* skip = Instance::cast(entry)->at(Instance::TOMBSTONE_DISTANCE_INDEX);
      if (is_smi(skip)) {
        word distance = Smi::value(skip);
        if (distance != 0 && (distance ^ step) >= 0) { // If signs match.
          c += distance;
          continue;  // Skip the increment of c below.
        }
      }
    }
    c += step;
  }
}

} // namespace toit
