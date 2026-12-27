// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

#pragma once

#include "../top.h"

#if defined(TOIT_WINDOWS)

#include <windows.h>
#include <vector>

namespace toit {

// Reads the standard input of the program for all its users: `io.stdin` and
// `pipe.stdin` of the host package, each in any number of Toit processes.
//
// Standard handles are typically synchronous (non-overlapped), so reading
// requires a dedicated thread. There must be only one: Windows serializes the
// operations on a synchronous handle, and a thread that waits for the read of
// another thread can't be canceled.
//
// The thread only reads when a user asks for data. A user that just has opened
// the standard input doesn't take data from the others.
class StandardInputReader {
 public:
  static const int BUFFER_SIZE = 64 * KB;

  static StandardInputReader* instance();

  // Adds a user, identified by an event that is signaled when `prepare_read`
  // should be called again.
  // Takes ownership of the handle, which must be a duplicate of the standard
  // input or INVALID_HANDLE_VALUE.
  void attach(HANDLE event, HANDLE handle);

  // Removes a user. Data that has been read, but not consumed, is kept for the
  // other current and future users.
  void detach(HANDLE event);

  // Checks if data, EOF, or an error is ready without consuming the buffer, so
  // the caller can allocate a Toit ByteArray first (allowing GC retries).
  // Returns:
  //   > 0: number of buffered bytes currently available.
  //   0: EOF.
  //   -1: no data yet; a read of up to `size` bytes has been requested.
  //   -2: OS error; *out_error is set to the Win32 error code.
  int prepare_read(int size, DWORD* out_error);

  // Copies up to `max_length` buffered bytes into `destination`.
  // Returns 0 if another user has consumed the data in the meantime.
  int consume(uint8* destination, int max_length);

 private:
  StandardInputReader();

  static DWORD __attribute__((stdcall)) thread_entry(void* data);
  void entry();
  bool has_result_locked() const;
  void close_handle_locked();

  // How long to try to cancel a read before leaving it to the thread.
  static const int CANCEL_TIMEOUT_MS = 100;

  CRITICAL_SECTION cs_;
  CONDITION_VARIABLE changed_;
  std::vector<HANDLE> users_;
  HANDLE handle_ = INVALID_HANDLE_VALUE;
  bool is_console_ = false;
  HANDLE thread_ = NULL;

  // The size of the requested read, or 0.
  DWORD requested_ = 0;
  bool reading_ = false;
  uint32 read_id_ = 0;

  uint8 buffer_[BUFFER_SIZE];
  DWORD buffered_offset_ = 0;
  DWORD buffered_length_ = 0;
  bool eof_ = false;
  DWORD error_ = 0;
};

}  // namespace toit

#endif  // TOIT_WINDOWS
