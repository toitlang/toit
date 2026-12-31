// Copyright (C) 2026 Toit contributors.
//
// This library is free software; you can redistribute it and/or
// modify it under the terms of the GNU Lesser General Public
// License as published by the Free Software Foundation; version
// 2.1 only. See LICENSE in the top level directory.

#include "type_primitive.h"

namespace toit {
namespace compiler {

MODULE_TYPES(dvp, MODULE_DVP)

TYPE_PRIMITIVE_BYTE_ARRAY(init)
TYPE_PRIMITIVE_BYTE_ARRAY(create)
TYPE_PRIMITIVE_NULL(destroy)
TYPE_PRIMITIVE_NULL(start)
TYPE_PRIMITIVE_NULL(stop)
TYPE_PRIMITIVE_NULL(configure)

TYPE_PRIMITIVE(acquire_frame) {
  result.add_array(program);
  result.add_null(program);
  failure.add_string(program);
}

TYPE_PRIMITIVE_NULL(release_frame)
TYPE_PRIMITIVE_INT(dropped_frame_count)

}  // namespace toit::compiler
}  // namespace toit
