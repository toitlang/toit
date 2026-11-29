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

// The page size of a host build with the devices' memory behavior: a 32-bit
// host build (toolchains/host32.cmake) configured with the CMake option
// TOIT_HOST_SMALL_PAGES uses the 4kB object-heap pages of the devices
// instead of the 32kB of host builds, so device memory problems (heap
// shapes, stack growth, the sandbox heap floor) can be reproduced on the
// host. Included only by src/top.h, only with that option: a default build
// never sees this file, so the proved and rendered sources are the same
// text with or without it.
//
// tools/host-small-pages.sh builds such a VM and runs the sandbox tests on it.

#pragma once

#ifndef TOIT_HOST_SMALL_PAGES
#error "src/top_small_pages.h is only for builds with TOIT_HOST_SMALL_PAGES"
#endif
#if !defined(BUILD_32) || defined(TOIT_FREERTOS)
#error "TOIT_HOST_SMALL_PAGES is for 32-bit host builds (toolchains/host32.cmake)"
#endif

static const int TOIT_PAGE_SIZE_LOG2 = TOIT_PAGE_SIZE_LOG2_32;
