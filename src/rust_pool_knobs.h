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

#pragma once

#include "top.h"

namespace toit {

// The knobs of the trusted heaps' page pool (TOIT_SANDBOX_RUST_GC,
// src/sandbox_gc.cc, read once from Kconfig or the environment). A header
// of its own so that the C++ proofs' harness (heap_quota_rust) and the
// layout probe of the devices' ABI use this declaration, not a copy.
struct RustPoolKnobs {
  int pages;
  int64 max_us;
  word keep_free;
  bool floor_release;
  bool keep_hard;
  bool reserve;
};

}  // namespace toit
