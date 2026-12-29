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

#include "top.h"

#ifdef TOIT_WINDOWS

#include <windows.h>

#include "flash_registry.h"
#include "flash_allocation.h"

namespace toit {

static const word ALLOCATION_SIZE = 64 * MB;

// An aligned (FLASH_PAGE_SIZE) view into the allocations_malloced, or the
// view of the file.
uint8* FlashRegistry::allocations_memory_ = null;
static void* allocations_malloced = null;

static bool is_file_backed = false;
static HANDLE registry_file = INVALID_HANDLE_VALUE;

static word dirty_start = ALLOCATION_SIZE;
static word dirty_end = 0;

static bool is_dirty() {
  return dirty_start < dirty_end;
}

static void mark_dirty(word offset, word size) {
  dirty_start = Utils::min(dirty_start, offset);
  dirty_end = Utils::max(dirty_end, offset + size);
}

// Returns the value of the environment variable, or null if it isn't set.
// The caller must free the result.
static wchar_t* get_environment_variable(const wchar_t* name) {
  DWORD size = GetEnvironmentVariableW(name, null, 0);
  if (size == 0) return null;
  wchar_t* result = unvoid_cast<wchar_t*>(malloc(size * sizeof(wchar_t)));
  if (GetEnvironmentVariableW(name, result, size) != size - 1) {
    free(result);
    return null;
  }
  return result;
}

static uint8* map_file(const wchar_t* path) {
  registry_file = CreateFileW(path,
                              GENERIC_READ | GENERIC_WRITE,
                              FILE_SHARE_READ | FILE_SHARE_WRITE,
                              null,
                              OPEN_ALWAYS,
                              FILE_ATTRIBUTE_NORMAL,
                              null);
  if (registry_file == INVALID_HANDLE_VALUE) {
    FATAL("Cannot open '%ls' for file-backed memory for FlashRegistry (error %lu)", path, GetLastError());
  }
  // Extends the file if it is smaller than the registry.
  HANDLE mapping = CreateFileMappingW(registry_file, null, PAGE_READWRITE, 0, ALLOCATION_SIZE, null);
  if (mapping == null) {
    FATAL("Cannot map '%ls' for FlashRegistry (error %lu)", path, GetLastError());
  }
  void* result = MapViewOfFile(mapping, FILE_MAP_ALL_ACCESS, 0, 0, ALLOCATION_SIZE);
  if (result == null) {
    FATAL("Cannot map '%ls' for FlashRegistry (error %lu)", path, GetLastError());
  }
  // The view keeps the mapping alive.
  CloseHandle(mapping);
  return unvoid_cast<uint8*>(result);
}

void FlashRegistry::set_up() {
  ASSERT(allocations_malloced == null);
  ASSERT(allocations_memory() == null);

  wchar_t* path = get_environment_variable(L"TOIT_FLASH_REGISTRY_FILE");
  if (path != null) {
    // Views are aligned to 64KB, so they are also aligned to FLASH_PAGE_SIZE.
    allocations_memory_ = map_file(path);
    is_file_backed = true;
    free(path);
    return;
  }

  allocations_malloced = malloc(ALLOCATION_SIZE + FLASH_PAGE_SIZE);
  // Align the memory to FLASH_PAGE_SIZE.
  // Note that we allocated FLASH_PAGE_SIZE more than necessary, so we could do this.
  allocations_memory_ = Utils::round_up(unvoid_cast<uint8*>(allocations_malloced), FLASH_PAGE_SIZE);
}

void FlashRegistry::tear_down() {
  if (is_file_backed) {
    UnmapViewOfFile(allocations_memory_);
    CloseHandle(registry_file);
    registry_file = INVALID_HANDLE_VALUE;
    is_file_backed = false;
  }
  allocations_memory_ = null;
  free(allocations_malloced);
  allocations_malloced = null;
}

void FlashRegistry::flush() {
  if (!is_file_backed || !is_dirty()) return;
  // FlushViewOfFile doesn't wait until the data is on the disk, but
  // FlushFileBuffers does.
  if (!FlushViewOfFile(allocations_memory_ + dirty_start, dirty_end - dirty_start) ||
      !FlushFileBuffers(registry_file)) {
    fprintf(stderr, "FlashRegistry::flush failed (error %lu)\n", GetLastError());
  }
  dirty_start = ALLOCATION_SIZE;
  dirty_end = 0;
}

word FlashRegistry::allocations_scan_end() {
  return allocations_size();
}

int FlashRegistry::allocations_size() {
  return ALLOCATION_SIZE;
}

int FlashRegistry::erase_chunk(word offset, word size) {
  ASSERT(Utils::is_aligned(offset, FLASH_PAGE_SIZE));
  size = Utils::round_up(size, FLASH_PAGE_SIZE);
  memset(region(offset, size), 0xff, size);
  mark_dirty(offset, size);
  flush();
  return size;
}

bool FlashRegistry::write_chunk(const void* chunk, word offset, word size) {
  uint8* destination = region(offset, size);
  const uint8* source = static_cast<const uint8*>(chunk);
  for (word i = 0; i < size; i++) destination[i] &= source[i];
  mark_dirty(offset, size);
  return true;
}

bool FlashRegistry::erase_flash_registry() {
  ASSERT(allocations_memory() != null);
  FlashRegistry::erase_chunk(0, allocations_size());
  return true;
}

} // namespace toit

#endif // defined(TOIT_WINDOWS)
