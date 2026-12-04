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

// The knob record of the trusted heaps' page pool (src/sandbox_gc.cc's
// RustPoolKnobs, member for member), for heap_quota_rust, which does not
// include sandbox_gc.cc. A header of its own so that the layout probe
// measures it in every configuration (device-layout.txt, `unit`): its 64-bit
// member is 8-aligned on the devices, and the ILP32-abi jobs run with that
// layout.

#pragma once

#include "top.h"

namespace toit {

struct RustPoolKnobs {
  int pages;
  int64 max_us;
  word keep_free;
  bool floor_release;
  bool keep_hard;
  bool reserve;
};

}  // namespace toit
