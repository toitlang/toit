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

#include "type_primitive.h"

namespace toit {
namespace compiler {

MODULE_TYPES(raw_wifi, MODULE_RAW_WIFI)

TYPE_PRIMITIVE_ANY(init)
TYPE_PRIMITIVE_ANY(open)
TYPE_PRIMITIVE_ANY(close)
TYPE_PRIMITIVE_ANY(read)
TYPE_PRIMITIVE_ANY(release)
TYPE_PRIMITIVE_ANY(write)
TYPE_PRIMITIVE_ANY(status)
TYPE_PRIMITIVE_ANY(connect)
TYPE_PRIMITIVE_ANY(reconnect)
TYPE_PRIMITIVE_ANY(ipv4_ready)
TYPE_PRIMITIVE_ANY(stats)
TYPE_PRIMITIVE_ANY(ap_info)
TYPE_PRIMITIVE_ANY(scan_start)
TYPE_PRIMITIVE_ANY(scan_state)
TYPE_PRIMITIVE_ANY(scan_read)
TYPE_PRIMITIVE_ANY(scan_cancel)
TYPE_PRIMITIVE_NULL(set_receive_limit)

} // namespace compiler
} // namespace toit
