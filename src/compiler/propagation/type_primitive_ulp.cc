// Copyright (C) 2026 Toit contributors.
//
// This library is free software; you can redistribute it and/or
// modify it under the terms of the GNU Lesser General Public
// License as published by the Free Software Foundation; version
// 2.1 only. See LICENSE in the top level directory.


#include "type_primitive.h"

namespace toit {
namespace compiler {

MODULE_TYPES(ulp, MODULE_ULP)

TYPE_PRIMITIVE_SMI(memory_size)
TYPE_PRIMITIVE_SMI(target)
TYPE_PRIMITIVE_NULL(stop)
TYPE_PRIMITIVE_NULL(load)
TYPE_PRIMITIVE_NULL(start)

TYPE_PRIMITIVE(program_id) {
  result.add_int(program);
  result.add_null(program);
  failure.add_string(program);
}

TYPE_PRIMITIVE_BOOL(is_running)
TYPE_PRIMITIVE_NULL(attach)
TYPE_PRIMITIVE_SMI(read)
TYPE_PRIMITIVE_NULL(write)
TYPE_PRIMITIVE_NULL(configure_pin)
TYPE_PRIMITIVE_NULL(configure_adc)
TYPE_PRIMITIVE_NULL(enable_wakeup)

}  // namespace toit::compiler
}  // namespace toit
