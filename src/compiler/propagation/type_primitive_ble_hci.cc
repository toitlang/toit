// Copyright (C) 2026 Toit contributors.
//
// This library is free software; you can redistribute it and/or
// modify it under the terms of the GNU Lesser General Public
// License as published by the Free Software Foundation; version
// 2.1 only.
//
// The license can be found in the file `LICENSE` in the top level
// directory of this repository.

#include "type_primitive.h"

namespace toit {
namespace compiler {

MODULE_TYPES(ble_hci, MODULE_BLE_HCI)

TYPE_PRIMITIVE_BYTE_ARRAY(init)
TYPE_PRIMITIVE_BYTE_ARRAY(open)
TYPE_PRIMITIVE_BYTE_ARRAY(open_management)

TYPE_PRIMITIVE(receive) {
  result.add_byte_array(program);
  result.add_null(program);
  failure.add_string(program);
}

TYPE_PRIMITIVE_BOOL(send)
TYPE_PRIMITIVE_NULL(close)

TYPE_PRIMITIVE(diagnostics) {
  result.add_byte_array(program);
  result.add_null(program);
  failure.add_string(program);
}

TYPE_PRIMITIVE(test) {
  result.add_array(program);
  result.add_smi(program);
  failure.add_string(program);
}

TYPE_PRIMITIVE(tx_power) {
  result.add_smi(program);
  result.add_null(program);
  failure.add_string(program);
}

} // namespace toit::compiler
} // namespace toit
