// Copyright (C) 2018 Toitware ApS.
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

#include "program.h"
#include "objects_inline.h"
#include "snapshot.h"

namespace toit {

int Program::absolute_bci_from_bcp(uint8* bcp) const {
  return bcp - bytecodes.data();
}

const String* Program::sdk_version_of_image(const void* image, word size) {
  if (size < static_cast<word>(sizeof(Program))) return null;
  uword start = reinterpret_cast<uword>(image);
  uword end = start + size;
  const Program* program = reinterpret_cast<const Program*>(image);
  const Object* root = program->roots_[app_sdk_version_INDEX];
  if (!is_heap_object(root)) return null;
  uword address = reinterpret_cast<uword>(root) - HeapObject::HEAP_TAG;
  if (!Utils::is_aligned(address, WORD_SIZE)) return null;
  // Every string takes at least two words.
  if (address < start || address >= end || end - address < 2 * WORD_SIZE) return null;
  if (!is_smi(*reinterpret_cast<Object* const*>(address))) return null;
  if (!is_string(root)) return null;
  const String* version = static_cast<const String*>(root);
  // Longer strings are stored outside of the object. No version is that long.
  if (!version->content_on_heap()) return null;
  word length = version->length();
  if (length < 0 || length > String::max_internal_size_in_program()) return null;
  if (static_cast<uword>(String::internal_allocation_size(length)) > end - address) return null;
  String::Bytes content(version);
  if (!Utils::is_valid_utf_8(content.address(), length)) return null;
  return version;
}

#ifndef TOIT_EMBEDDED

void Program::write(SnapshotWriter* st) {
  st->write_external_list_uint16(class_bits);
  // From now on, it's safe to just refer to classes by their id.
  global_variables.write(st);
  literals.write(st);

  st->write_cardinal(ROOT_COUNT);
  for (int i = 0; i < ROOT_COUNT; i++) {
    st->write_object(roots_[i]);
  }
  st->write_cardinal(BUILTIN_CLASS_IDS_COUNT);
  for (int i = 0; i < BUILTIN_CLASS_IDS_COUNT; i++) {
    st->write_object(_builtin_class_ids[i]);
  }
  st->write_cardinal(INVOKE_BYTECODE_COUNT);
  for (int i = 0; i < INVOKE_BYTECODE_COUNT; i++) {
    // The value might be one negative value -1 so we adjust it with +1 to make it a cardinal.
    st->write_cardinal(invoke_bytecode_offsets_[i] + 1);
  }
  st->write_cardinal(ENTRY_POINTS_COUNT);
  for (int i = 0; i < ENTRY_POINTS_COUNT; i++) {
    // The value might be one negative value -1 so we adjust it with +1 to make it a cardinal.
    st->write_cardinal(entry_point_indexes_[i] + 1);
  }
  st->write_external_list_uint16(class_check_ids);
  st->write_external_list_uint16(interface_check_offsets);
  st->write_external_list_int32(dispatch_table);
  st->write_external_list_uint8(bytecodes);
  st->write_cardinal(global_max_stack_height_);
  // The source-mapping is not serialized into the snapshot.
}

void Program::read(SnapshotReader* st) {
  class_bits = st->read_external_list_uint16();
  st->register_class_bits(class_bits.data(), class_bits.length());
  global_variables.read(st);
  literals.read(st);

  // The snapshot is untrusted. Format violations mark the reader as
  // failed, and the caller discards the image. Only the format is checked:
  // the bytecodes and the indexes in the tables are not validated.
  // ROOTS table.
  uword nof_roots = st->read_cardinal();
  if (nof_roots != ROOT_COUNT) st->fail("invalid root count");
  for (int i = 0; i < ROOT_COUNT; i++) roots_[i] = st->read_object();
  // Builtin classes.
  uword nof_builtin_classes = st->read_cardinal();
  if (nof_builtin_classes != BUILTIN_CLASS_IDS_COUNT) st->fail("invalid builtin class count");
  for (int i = 0; i < BUILTIN_CLASS_IDS_COUNT; i++) {
    Object* id = st->read_object();
    if (!is_smi(id)) {
      st->fail("builtin class id is not a smi");
      id = Smi::zero();
    }
    _builtin_class_ids[i] = Smi::cast(id);
  }
  // INVOKE_BYTECODE_COUNT table.
  uword nof_invoke_bytecodes = st->read_cardinal();
  if (nof_invoke_bytecodes != INVOKE_BYTECODE_COUNT) st->fail("invalid invoke bytecode count");
  for (int i = 0; i < INVOKE_BYTECODE_COUNT; i++) {
    // The read value must be readjusted with -1.
    invoke_bytecode_offsets_[i] = st->read_cardinal() - 1;
  }
  // ENTRY_POINTS_COUNT table.
  uword nof_entry_points = st->read_cardinal();
  if (nof_entry_points != ENTRY_POINTS_COUNT) st->fail("invalid entry point count");
  for (int i = 0; i < ENTRY_POINTS_COUNT; i++) {
    // The read value must be readjusted with -1.
    entry_point_indexes_[i] = st->read_cardinal() - 1;
  }
  class_check_ids = st->read_external_list_uint16();
  interface_check_offsets = st->read_external_list_uint16();
  dispatch_table = st->read_external_list_int32();
  bytecodes = st->read_external_list_uint8();
  global_max_stack_height_ = st->read_cardinal();
  // The source-mapping was not serialized into the snapshot and is therefore
  // kept as `null`.
}

#endif  // TOIT_EMBEDDED

void Program::do_roots(RootCallback* callback) {
  callback->do_roots(roots_, ROOT_COUNT);
  global_variables.do_roots(callback);
  literals.do_roots(callback);
}

ProgramUsage Program::usage() {
  ProgramUsage total("program", sizeof(Program));
  total.add_external(tables_size());
  ProgramUsage h = heap_.usage("program object heap");
  total.add(&h);
  total.add_external(4 + dispatch_table.length() * 4);  // Length + dispatch entries.
  total.add_external(4 + bytecodes.length());  // Length + bytecodes.
  return total;
}

int Program::number_of_unused_dispatch_table_entries() {
  int count = 0;
  for (int i = 0; i < dispatch_table.length(); i++) {
    if (dispatch_table[i] == -1) count++;
  }
  return count;
}

Program::Program(const uint8* id, int size)
    : FlashAllocation(id, size)
    , invoke_bytecode_offsets_()
    , roots_()
    , entry_point_indexes_() {
  if (id) {
    memcpy(snapshot_uuid_, id, UUID_SIZE);
  } else {
    memset(snapshot_uuid_, 0, UUID_SIZE);
  }
}

void Program::do_pointers(PointerCallback* callback) {
  global_variables.do_pointers(callback);
  literals.do_pointers(callback);

  callback->object_table(roots_, ROOT_COUNT);
  callback->c_address(reinterpret_cast<void**>(&roots_));
  callback->c_address(reinterpret_cast<void**>(&dispatch_table.data()));
  callback->c_address(reinterpret_cast<void**>(&bytecodes.data()));
  callback->c_address(reinterpret_cast<void**>(&class_check_ids.data()));
  callback->c_address(reinterpret_cast<void**>(&interface_check_offsets.data()));
  callback->c_address(reinterpret_cast<void**>(&class_bits.data()));

  heap_.do_pointers(this, callback);
}

}  // namespace toit
