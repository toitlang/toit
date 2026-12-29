// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

#include "../top.h"

#if defined(TOIT_WINDOWS)

#include <algorithm>

#include "../utils.h"
#include "stdin_win.h"

namespace toit {

StandardInputReader* StandardInputReader::instance() {
  // Never deleted, as its thread can be blocked in a read until the program ends.
  static StandardInputReader* instance = _new StandardInputReader();
  return instance;
}

StandardInputReader::StandardInputReader() {
  InitializeCriticalSection(&cs_);
  InitializeConditionVariable(&changed_);
}

void StandardInputReader::attach(HANDLE event, HANDLE handle) {
  DWORD mode;
  bool is_console = GetConsoleMode(handle, &mode) != 0;
  EnterCriticalSection(&cs_);
  if (handle_ == INVALID_HANDLE_VALUE) {
    handle_ = handle;
    is_console_ = is_console;
    handle = INVALID_HANDLE_VALUE;
  }
  users_.push_back(event);
  LeaveCriticalSection(&cs_);
  if (handle != INVALID_HANDLE_VALUE) CloseHandle(handle);
}

void StandardInputReader::detach(HANDLE event) {
  EnterCriticalSection(&cs_);
  users_.erase(std::remove(users_.begin(), users_.end(), event), users_.end());
  if (users_.empty()) {
    requested_ = 0;
    // The next user finds out again. A console can continue after its EOF.
    eof_ = false;
    error_ = 0;
    // Nobody needs the read anymore. It would take the input from subprocesses,
    // and keep the handle open.
    // Reads of a console are not canceled: Windows would drop the next line.
    if (!is_console_) {
      // The thread might not have called ReadFile yet, so try repeatedly.
      // Give up if it doesn't help: if another program shares our standard input
      // and reads from it, then our read hasn't started and can't be canceled.
      // The thread then finishes the read whenever that is possible.
      uint32 id = read_id_;
      ULONGLONG deadline = GetTickCount64() + CANCEL_TIMEOUT_MS;
      while (users_.empty() && reading_ && read_id_ == id && GetTickCount64() < deadline) {
        CancelSynchronousIo(thread_);
        SleepConditionVariableCS(&changed_, &cs_, 5);
      }
    }
    if (users_.empty() && !reading_) close_handle_locked();
  }
  LeaveCriticalSection(&cs_);
}

int StandardInputReader::prepare_read(int size, DWORD* out_error) {
  ASSERT(size > 0);
  int result = -1;
  EnterCriticalSection(&cs_);
  if (buffered_length_ > buffered_offset_) {
    result = static_cast<int>(buffered_length_ - buffered_offset_);
  } else if (eof_) {
    result = 0;
  } else if (error_ != 0) {
    *out_error = error_;
    error_ = 0;
    result = -2;
  } else {
    if (thread_ == NULL) {
      thread_ = CreateThread(NULL, 0, thread_entry, this, 0, NULL);
    }
    if (thread_ == NULL) {
      *out_error = GetLastError();
      result = -2;
    } else {
      requested_ = Utils::max(requested_, static_cast<DWORD>(Utils::min(size, static_cast<int>(BUFFER_SIZE))));
      WakeAllConditionVariable(&changed_);
    }
  }
  LeaveCriticalSection(&cs_);
  return result;
}

int StandardInputReader::consume(uint8* destination, int max_length) {
  EnterCriticalSection(&cs_);
  DWORD count = Utils::min(buffered_length_ - buffered_offset_, static_cast<DWORD>(max_length));
  if (count > 0) memcpy(destination, buffer_ + buffered_offset_, count);
  buffered_offset_ += count;
  LeaveCriticalSection(&cs_);
  return static_cast<int>(count);
}

DWORD __attribute__((stdcall)) StandardInputReader::thread_entry(void* data) {
  reinterpret_cast<StandardInputReader*>(data)->entry();
  return 0;
}

bool StandardInputReader::has_result_locked() const {
  return buffered_length_ > buffered_offset_ || eof_ || error_ != 0;
}

void StandardInputReader::close_handle_locked() {
  if (handle_ != INVALID_HANDLE_VALUE) CloseHandle(handle_);
  handle_ = INVALID_HANDLE_VALUE;
  is_console_ = false;
}

void StandardInputReader::entry() {
  EnterCriticalSection(&cs_);
  while (true) {
    while (requested_ == 0 || has_result_locked()) {
      SleepConditionVariableCS(&changed_, &cs_, INFINITE);
    }

    HANDLE handle = handle_;
    DWORD size = requested_;
    reading_ = true;
    read_id_++;
    LeaveCriticalSection(&cs_);

    DWORD count = 0;
    BOOL success = ReadFile(handle, buffer_, size, &count, NULL);
    DWORD error = success ? ERROR_SUCCESS : GetLastError();

    EnterCriticalSection(&cs_);
    reading_ = false;
    if (error != ERROR_OPERATION_ABORTED) {
      requested_ = 0;
      // Data is also kept if there is no user anymore, so that a user that
      // disappears while input arrives doesn't make others lose it.
      buffered_offset_ = 0;
      buffered_length_ = count;
      if (!users_.empty()) {
        // The end of a pipe, when all of its writers are closed, is an error on
        // Windows.
        eof_ = count == 0 &&
            (success || error == ERROR_BROKEN_PIPE || error == ERROR_HANDLE_EOF);
        if (count == 0 && !eof_) error_ = error;
      }
    }
    if (users_.empty()) close_handle_locked();
    for (auto event : users_) SetEvent(event);
    WakeAllConditionVariable(&changed_);
  }
}

}  // namespace toit

#endif  // TOIT_WINDOWS
