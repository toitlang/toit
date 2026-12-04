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

// A diagnostic map of the system heap's pages (Kconfig TOIT_HEAP_PAGE_MAP).
// Nothing here is compiled without the option.

#include "top.h"

#if defined(TOIT_ESP32) && defined(CONFIG_TOIT_HEAP_PAGE_MAP)

#include <esp_heap_caps.h>
#include <stdio.h>
#include <string.h>

#include "heap_report.h"
#include "os.h"
#include "page_map_esp32.h"

namespace toit {

// One character per 4 KB page of the heap's address range (lowest to highest
// address of the heap capabilities' regions):
//   '_'  not part of the heap (static data between regions)
//   '.'  a free page of the page allocator (a block for a large malloc)
//   upper case: a page allocation (one or more whole pages) by its tag:
//        T Toit heap page, W wifi, U untagged (ESP-IDF, the WiFi driver),
//        E external byte array, X external string, B tls/bignum, L lwip,
//        S thread/spawn, O thread/other, V event source, M misc, ? other
//   lower case: a page of the small-allocation arenas, by the tag with the
//        largest allocation on it; ',' when 3 KB or more of it are free
// The cmpctmalloc page allocator is first fit from the lowest address, for
// the Toit heap pages, the large mallocs and the arenas of small ones alike.
static const int MAX_PAGES = 128;
static const int KIND_UNSEEN = 0;
static const int KIND_FREE_PAGE = 1;
static const int KIND_PAGE_ALLOCATION = 2;
static const int KIND_ARENA = 3;

struct PageMapCollector {
  uword base;
  int count;
  uint8 kind[MAX_PAGES];
  uint8 type[MAX_PAGES];
  uint16 free_bytes[MAX_PAGES];
  uint16 best_bytes[MAX_PAGES];
};

static PageMapCollector collector;
static char line[MAX_PAGES + 1];

static const char* TYPE_LETTERS = "MEBXT5.LH?VOSUW";

static bool collect(void* self, void* tag, void* address, size_t size) {
  auto c = reinterpret_cast<PageMapCollector*>(self);
  int type = compute_allocation_type(reinterpret_cast<word>(tag));
  uword start = reinterpret_cast<uword>(address);
  uword end = start + size;
  if (start < c->base) return false;
  bool page_aligned = (start & (TOIT_PAGE_SIZE - 1)) == 0 && (size & (TOIT_PAGE_SIZE - 1)) == 0 && size > 0;
  if (page_aligned && type != HEAP_OVERHEAD_MALLOC_TAG) {
    // A run of free pages or a page allocation (the page allocator's
    // callbacks come first; the arenas' allocations are never page
    // aligned with a page multiple as size).
    for (uword p = start; p < end; p += TOIT_PAGE_SIZE) {
      int i = (p - c->base) / TOIT_PAGE_SIZE;
      if (i >= c->count) break;
      c->kind[i] = type == FREE_MALLOC_TAG ? KIND_FREE_PAGE : KIND_PAGE_ALLOCATION;
      c->type[i] = type;
    }
    return false;
  }
  // Something inside an arena of small allocations (or its overhead): split
  // it over the pages it touches.
  for (uword p = start; p < end; ) {
    uword page_end = (p & ~(TOIT_PAGE_SIZE - 1)) + TOIT_PAGE_SIZE;
    uword chunk_end = end < page_end ? end : page_end;
    int i = (p - c->base) / TOIT_PAGE_SIZE;
    if (i >= c->count) break;
    if (c->kind[i] == KIND_UNSEEN) c->kind[i] = KIND_ARENA;
    uword bytes = chunk_end - p;
    if (c->kind[i] == KIND_ARENA) {
      if (type == FREE_MALLOC_TAG) {
        uword f = c->free_bytes[i] + bytes;
        c->free_bytes[i] = f > 0xffff ? 0xffff : f;
      } else if (type != HEAP_OVERHEAD_MALLOC_TAG && bytes > c->best_bytes[i]) {
        c->best_bytes[i] = bytes;
        c->type[i] = type;
      }
    }
    p = chunk_end;
  }
  return false;
}

void page_map_print(const char* marker) {
  int caps = OS::toit_heap_caps_flags_for_heap();
  multi_heap_info_t info;
  heap_caps_get_info(&info, caps);
  if (info.lowest_address == null) return;
  memset(&collector, 0, sizeof(collector));
  collector.base = reinterpret_cast<uword>(info.lowest_address) & ~(TOIT_PAGE_SIZE - 1);
  uword top = reinterpret_cast<uword>(info.highest_address);
  int count = (top - collector.base + TOIT_PAGE_SIZE - 1) / TOIT_PAGE_SIZE;
  collector.count = count > MAX_PAGES ? MAX_PAGES : count;
  for (int i = 0; i < collector.count; i++) collector.type[i] = NULL_MALLOC_TAG;
  heap_caps_iterate_tagged_memory_areas(&collector, null, &collect, ITERATE_ALL_ALLOCATIONS | ITERATE_UNALLOCATED, caps);
  for (int i = 0; i < collector.count; i++) {
    int type = collector.type[i];
    char letter = type < NUMBER_OF_MALLOC_TAGS ? TYPE_LETTERS[type] : '?';
    char c;
    switch (collector.kind[i]) {
      case KIND_FREE_PAGE: c = '.'; break;
      case KIND_PAGE_ALLOCATION:
        c = letter;
        break;
      case KIND_ARENA:
        c = collector.free_bytes[i] >= 3 * KB ? ',' : (letter >= 'A' && letter <= 'Z' ? letter - 'A' + 'a' : letter);
        break;
      default: c = '_'; break;
    }
    line[i] = c;
  }
  line[collector.count] = '\0';
  printf("[page-map] %s @%x free=%u largest=%u %s\n", marker ? marker : "",
         static_cast<unsigned>(collector.base),
         static_cast<unsigned>(info.total_free_bytes),
         static_cast<unsigned>(info.largest_free_block), line);
}

}  // namespace toit

#endif  // TOIT_ESP32 && CONFIG_TOIT_HEAP_PAGE_MAP
