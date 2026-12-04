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

// The VM headers whose structs device-check.sh's layout probe measures
// (README, "The device ABI"): the declarations of the struct types the
// model-checker jobs' code uses (device-mc-check.sh, used-types.txt) and of
// the records listed `probe` in device-layout.txt. A type declared in a .cc
// file or in a header not listed here is reported as not probed (and must
// be listed when its layout differs with the devices' alignment).

#include <stddef.h>
#include "top.h"
#include "objects.h"
#include "objects_inline.h"
#include "os.h"
#include "mutex.h"
#include "utils.h"
#include "flash_allocation.h"
#include "heap.h"
#include "heap_roots.h"
#include "process.h"
#include "process_group.h"
#include "rust_pool_knobs.h"
#include "program.h"
#include "program_memory.h"
#include "primitive_policy.h"
#include "profiler.h"
#include "out_of_memory.h"
#include "os_page_extent.h"
#include "scheduler.h"
#include "interpreter.h"
#include "interpreter_v2.h"
#include "messaging.h"
#include "encoder.h"
#include "resource.h"
#include "snapshot.h"
#include "vm.h"
#include "event_sources/timer.h"
#include "third_party/dartino/object_memory.h"
#include "third_party/dartino/two_space_heap.h"
#include "third_party/dartino/gc_metadata.h"
#include "third_party/dartino/mark_sweep.h"
