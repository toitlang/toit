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

#include "../top.h"

#if defined(TOIT_WINDOWS)

#include <algorithm>
#include <fcntl.h>
#include <io.h>
#include <sys/types.h>
#include <windows.h>

#include "../error_win.h"
#include "../objects.h"
#include "../objects_inline.h"
#include "../primitive_file.h"
#include "subprocess.h"
#include "../vm.h"

namespace toit {

enum {
  PIPE_READ  = 1 << 0,
  PIPE_WRITE = 1 << 1,
  PIPE_CLOSE = 1 << 2,
  PIPE_ERROR = 1 << 3,
};

static const int READ_BUFFER_SIZE = 1 << 16;

class HandlePipeResource;
class StandardInputPipeResource;
class WritePipeResource;

// Must only be called while holding OS::global_mutex() and only when `fd` has
// not already been closed (to avoid UCRT invalid-parameter aborts in
// _get_osfhandle/_close).
static void close_original_standard_fd_locked(const Locker& locker, int fd) {
  USE(locker);
  DWORD std_id;
  switch (fd) {
    case 0: std_id = STD_INPUT_HANDLE; break;
    case 1: std_id = STD_OUTPUT_HANDLE; break;
    case 2: std_id = STD_ERROR_HANDLE; break;
    default: return;
  }
  intptr_t os_handle = _get_osfhandle(fd);
  if (os_handle == -1 || os_handle == -2) return;
  HANDLE original = reinterpret_cast<HANDLE>(os_handle);
  if (GetStdHandle(std_id) == original) {
    SetStdHandle(std_id, INVALID_HANDLE_VALUE);
  }
  _close(fd);
}

class HandlePipeResource : public WindowsResource {
 public:
  TAG(PipeResource);
  HandlePipeResource(ResourceGroup* resource_group, HANDLE handle, HANDLE event)
      : WindowsResource(resource_group), handle_(handle) {
    overlapped_.set_event(event);
  }

  HANDLE handle() { return handle_; }

  int standard_fd() const { return standard_fd_; }
  void set_standard_fd(int fd) { standard_fd_ = fd; }
  int take_standard_fd() {
    int fd = standard_fd_;
    standard_fd_ = -1;
    return fd;
  }

  std::vector<HANDLE> events() override {
    return std::vector<HANDLE>( { overlapped_.event() } );
  }

  void do_close() override {
    overlapped_.cancel_and_wait(handle_);
    CloseHandle(handle_);
    CloseHandle(overlapped_.event());
  }

  WindowsOverlapped& overlapped() { return overlapped_; }

  virtual WritePipeResource* as_write_pipe() { return null; }
  virtual Object* read(Process* process) { FAIL(INVALID_ARGUMENT); }

 private:
  HANDLE handle_;
  WindowsOverlapped overlapped_;
  int standard_fd_ = -1;
};

// Shared, demand-driven reader for standard input (fd 0).
//
// Windows standard handles are typically synchronous (non-overlapped), so
// reading requires a dedicated thread. Using a single shared reader that only
// issues ReadFile when a process actually calls `read` lets multiple Toit
// processes open `pipe.stdin` without an idle process stealing input from a
// process that reads.
class StandardInputReader {
 public:
  static StandardInputReader* instance() {
    Locker locker(OS::global_mutex());
    if (instance_ == null) {
      instance_ = _new StandardInputReader();
    }
    return instance_;
  }

  // Takes ownership of `dup_handle` (closing it if another handle is already
  // held by this reader).
  void attach(StandardInputPipeResource* resource, HANDLE dup_handle) {
    bool close_extra = false;
    EnterCriticalSection(&cs_);
    while (stopping_) {
      SleepConditionVariableCS(&cv_, &cs_, INFINITE);
    }
    if (dup_handle_ == INVALID_HANDLE_VALUE) {
      dup_handle_ = dup_handle;
    } else {
      close_extra = true;
    }
    resources_.push_back(resource);
    LeaveCriticalSection(&cs_);
    if (close_extra) {
      CloseHandle(dup_handle);
    }
  }

  void detach(StandardInputPipeResource* resource, bool reset_state) {
    HANDLE thread_to_join = NULL;
    HANDLE handle_to_close = INVALID_HANDLE_VALUE;

    EnterCriticalSection(&cs_);
    resources_.erase(std::remove(resources_.begin(), resources_.end(), resource), resources_.end());
    if (resources_.empty()) {
      read_requested_ = false;
      if (thread_ != NULL && !stopping_) {
        stopping_ = true;
        thread_to_join = thread_;
        WakeAllConditionVariable(&cv_);
      } else if (reset_state) {
        buffered_offset_ = 0;
        buffered_length_ = 0;
        eof_ = false;
        error_ = 0;
      }
      handle_to_close = dup_handle_;
      dup_handle_ = INVALID_HANDLE_VALUE;
    }
    LeaveCriticalSection(&cs_);

    if (thread_to_join != NULL) {
      CancelSynchronousIo(thread_to_join);
      while (WaitForSingleObject(thread_to_join, 10) == WAIT_TIMEOUT) {
        CancelSynchronousIo(thread_to_join);
      }
      CloseHandle(thread_to_join);
      EnterCriticalSection(&cs_);
      thread_ = NULL;
      if (reset_state) {
        buffered_offset_ = 0;
        buffered_length_ = 0;
        eof_ = false;
        error_ = 0;
      }
      stopping_ = false;
      WakeAllConditionVariable(&cv_);
      LeaveCriticalSection(&cs_);
    }
    if (handle_to_close != INVALID_HANDLE_VALUE) {
      CloseHandle(handle_to_close);
    }
  }

  // Checks if data, EOF, or an error is ready without consuming the buffer, so
  // the caller can allocate a Toit ByteArray first (allowing GC retries).
  // Returns:
  //   > 0: number of buffered bytes currently available.
  //   0: EOF.
  //   -1: no data yet; a read has been requested on the reader thread.
  //   -2: OS error; *out_error is set to the Win32 error code.
  int prepare_read(DWORD* out_error) {
    EnterCriticalSection(&cs_);
    if (buffered_length_ > buffered_offset_) {
      int available = static_cast<int>(buffered_length_ - buffered_offset_);
      LeaveCriticalSection(&cs_);
      return available;
    }
    if (eof_) {
      LeaveCriticalSection(&cs_);
      return 0;
    }
    if (error_ != 0) {
      *out_error = error_;
      error_ = 0;
      LeaveCriticalSection(&cs_);
      return -2;
    }
    if (thread_ == NULL) {
      stopping_ = false;
      thread_ = CreateThread(NULL, 0, reader_thread_entry, this, 0, NULL);
      if (thread_ == NULL) {
        *out_error = GetLastError();
        LeaveCriticalSection(&cs_);
        return -2;
      }
    }
    read_requested_ = true;
    WakeAllConditionVariable(&cv_);
    LeaveCriticalSection(&cs_);
    return -1;
  }

  // Copies up to `max_length` buffered bytes into `destination`.
  int consume(uint8* destination, int max_length) {
    EnterCriticalSection(&cs_);
    DWORD available = buffered_length_ - buffered_offset_;
    DWORD count = Utils::min<DWORD>(available, static_cast<DWORD>(max_length));
    if (count > 0) {
      memcpy(destination, buffer_ + buffered_offset_, count);
      buffered_offset_ += count;
      if (buffered_offset_ == buffered_length_) {
        buffered_offset_ = 0;
        buffered_length_ = 0;
      }
    }
    LeaveCriticalSection(&cs_);
    return static_cast<int>(count);
  }

 private:
  StandardInputReader() {
    InitializeCriticalSection(&cs_);
    InitializeConditionVariable(&cv_);
  }

  static DWORD __attribute__((stdcall)) reader_thread_entry(void* data) {
    reinterpret_cast<StandardInputReader*>(data)->reader_loop();
    return 0;
  }

  void notify_all_locked();

  void reader_loop() {
    EnterCriticalSection(&cs_);
    while (!stopping_) {
      while (!stopping_ && (!read_requested_ || buffered_length_ > buffered_offset_ || eof_ || error_ != 0)) {
        SleepConditionVariableCS(&cv_, &cs_, INFINITE);
      }
      if (stopping_) break;

      HANDLE handle = dup_handle_;
      LeaveCriticalSection(&cs_);

      DWORD read_count = 0;
      BOOL success = ReadFile(handle, buffer_, READ_BUFFER_SIZE, &read_count, NULL);
      DWORD last_error = success ? 0 : GetLastError();

      EnterCriticalSection(&cs_);
      read_requested_ = false;
      // Commit any bytes or EOF already consumed from stdin before checking
      // stopping_, so a tear_down() racing with ReadFile does not drop data
      // for a subsequent process.
      if (success) {
        if (read_count == 0) {
          eof_ = true;
        } else {
          buffered_offset_ = 0;
          buffered_length_ = read_count;
        }
      } else if (last_error == ERROR_BROKEN_PIPE || last_error == ERROR_HANDLE_EOF) {
        eof_ = true;
      } else if (last_error != ERROR_OPERATION_ABORTED) {
        error_ = last_error;
      }
      if (stopping_) break;
      notify_all_locked();
    }
    LeaveCriticalSection(&cs_);
  }

  static StandardInputReader* instance_;

  CRITICAL_SECTION cs_;
  CONDITION_VARIABLE cv_;
  std::vector<StandardInputPipeResource*> resources_;
  HANDLE dup_handle_ = INVALID_HANDLE_VALUE;
  HANDLE thread_ = NULL;
  bool stopping_ = false;
  bool read_requested_ = false;
  char buffer_[READ_BUFFER_SIZE]{};
  DWORD buffered_offset_ = 0;
  DWORD buffered_length_ = 0;
  bool eof_ = false;
  DWORD error_ = 0;
};

StandardInputReader* StandardInputReader::instance_ = null;

class ReadPipeResource : public HandlePipeResource {
 public:
  ReadPipeResource(ResourceGroup* resource_group, HANDLE handle, HANDLE event)
      : HandlePipeResource(resource_group, handle, event) {}
};

class OverlappedReadPipeResource : public ReadPipeResource {
 public:
  OverlappedReadPipeResource(ResourceGroup* resource_group, HANDLE handle, HANDLE event)
      : ReadPipeResource(resource_group, handle, event) {
    issue_read_request();
  }

  uint32_t on_event(HANDLE event, uint32_t state) override {
    read_ready_ = true;
    return state | PIPE_READ;
  }

  bool issue_read_request() {
    read_ready_ = false;
    read_count_ = 0;
    bool success = ReadFile(handle(), read_data_, READ_BUFFER_SIZE, &read_count_, overlapped().get());
    return overlapped().issued(success, GetLastError());
  }

  bool receive_read_response() {
    bool overlapped_result = GetOverlappedResult(handle(), overlapped().get(), &read_count_, false);
    return overlapped_result;
  }

  Object* read(Process* process) override {
    if (pipe_ended_) return process->null_object();
    if (!read_ready_) return Smi::from(-1);

    ByteArray* array = process->allocate_byte_array(READ_BUFFER_SIZE, true);
    if (array == null) FAIL(ALLOCATION_FAILED);

    if (!receive_read_response()) {
      if (GetLastError() == ERROR_BROKEN_PIPE) return process->null_object();
      WINDOWS_ERROR;
    }

    // A read count of 0 means EOF.
    if (read_count_ == 0) return process->null_object();

    array->resize_external(process, read_count_);

    memcpy(ByteArray::Bytes(array).address(), read_data_, read_count_);

    if (!issue_read_request()) {
      if (GetLastError() != ERROR_BROKEN_PIPE) WINDOWS_ERROR;
      pipe_ended_ = true;
    }

    return array;
  }

 private:
  char read_data_[READ_BUFFER_SIZE]{};
  DWORD read_count_ = 0;
  bool read_ready_ = false;
  bool pipe_ended_ = false;
};

class StandardInputPipeResource : public ReadPipeResource {
 public:
  StandardInputPipeResource(ResourceGroup* resource_group, HANDLE event)
      : ReadPipeResource(resource_group, INVALID_HANDLE_VALUE, event) {
    // Signal PIPE_READ initially so the first `read_` call invokes
    // PRIMITIVE(read), which lazily triggers the shared StandardInputReader.
    set_state(PIPE_READ);
  }

  uint32_t on_event(HANDLE event, uint32_t state) override {
    return state | PIPE_READ;
  }

  void do_close() override {
    CloseHandle(overlapped().event());
  }

  Object* read(Process* process) override {
    while (true) {
      DWORD error = 0;
      int available = StandardInputReader::instance()->prepare_read(&error);
      if (available == -1) return Smi::from(-1);
      if (available == 0) return process->null_object();
      if (available == -2) {
        SetLastError(error);
        WINDOWS_ERROR;
      }

      ByteArray* array = process->allocate_byte_array(available, true);
      if (array == null) FAIL(ALLOCATION_FAILED);

      int count = StandardInputReader::instance()->consume(ByteArray::Bytes(array).address(), available);
      if (count == 0) continue;
      if (count < available) {
        array->resize_external(process, count);
      }
      return array;
    }
  }
};

void StandardInputReader::notify_all_locked() {
  for (auto resource : resources_) {
    SetEvent(resource->overlapped().event());
  }
}

class WritePipeResource : public HandlePipeResource {
 public:
  WritePipeResource(ResourceGroup* resource_group, HANDLE handle, HANDLE event)
      : HandlePipeResource(resource_group, handle, event) {
    set_state(PIPE_WRITE);
  }

  ~WritePipeResource() override {
    if (write_buffer_ != null) free(write_buffer_);
  }

  uint32_t on_event(HANDLE event, uint32_t state) override {
    write_ready_ = true;
    return state | PIPE_WRITE;
  }

  WritePipeResource* as_write_pipe() override { return this; }

  bool ready_for_write() const { return write_ready_; }

  // The write primitive preserves its queued-count result for older host
  // packages. New callers must use write_result before reporting success.
  bool send(const uint8* buffer, word length) {
    if (write_buffer_ != null) free(write_buffer_);

    write_ready_ = false;

    // We need to copy the buffer out to a long-lived heap object.
    write_buffer_ = static_cast<char*>(malloc(length));
    if (write_buffer_ == null) {
      write_ready_ = true;
      SetLastError(ERROR_NOT_ENOUGH_MEMORY);
      return false;
    }
    memcpy(write_buffer_, buffer, length);

    DWORD tmp;
    bool send_result = WriteFile(handle(), write_buffer_, length, &tmp, overlapped().get());
    return overlapped().issued(send_result, GetLastError());
  }

 private:
  char* write_buffer_ = null;
  bool write_ready_ = true;
};

class PipeResourceGroup : public ResourceGroup {
 public:
  TAG(PipeResourceGroup);
  PipeResourceGroup(Process* process, EventSource* event_source) : ResourceGroup(process, event_source) {}

  static long next_pipe_serial_number() {
    return InterlockedIncrement(&pipe_serial_number_);
  }

  enum AcquireStandardResult {
    ACQUIRE_OK,
    ACQUIRE_INVALID_TYPE,
    ACQUIRE_WIN_ERROR,
  };

  // Atomically checks that standard `fd` is still open and is a pipe/char
  // handle, duplicates it (non-inheritable), and increments its active count.
  static AcquireStandardResult acquire_standard_fd(int fd, HANDLE* out_dup, DWORD* out_error) {
    ASSERT(0 <= fd && fd <= 2);
    Locker locker(OS::global_mutex());
    if (standard_fd_closed_[fd]) {
      *out_error = ERROR_INVALID_HANDLE;
      return ACQUIRE_WIN_ERROR;
    }
    intptr_t os_handle = _get_osfhandle(fd);
    if (os_handle == -1 || os_handle == -2) {
      *out_error = ERROR_INVALID_HANDLE;
      return ACQUIRE_WIN_ERROR;
    }
    HANDLE handle = reinterpret_cast<HANDLE>(os_handle);
    int type = GetFileType(handle);
    if (type != FILE_TYPE_PIPE && type != FILE_TYPE_CHAR) {
      return ACQUIRE_INVALID_TYPE;
    }
    if (!DuplicateHandle(GetCurrentProcess(),
                         handle,
                         GetCurrentProcess(),
                         out_dup,
                         0,
                         FALSE,
                         DUPLICATE_SAME_ACCESS)) {
      *out_error = GetLastError();
      return ACQUIRE_WIN_ERROR;
    }
    standard_pipe_counts_[fd]++;
    return ACQUIRE_OK;
  }

  // Reverts acquire_standard_fd() if resource construction fails before
  // registration.
  static void release_failed_standard_fd(int fd) {
    ASSERT(0 <= fd && fd <= 2);
    Locker locker(OS::global_mutex());
    ASSERT(standard_pipe_counts_[fd] > 0);
    standard_pipe_counts_[fd]--;
  }

  static bool is_standard_fd_a_tty(int fd) {
    ASSERT(0 <= fd && fd <= 2);
    Locker locker(OS::global_mutex());
    if (standard_fd_closed_[fd]) return false;
    intptr_t os_handle = _get_osfhandle(fd);
    if (os_handle == -1 || os_handle == -2) return false;
    DWORD tmp;
    return GetConsoleMode(reinterpret_cast<HANDLE>(os_handle), &tmp) != 0;
  }

  static void unregister_standard_fd(HandlePipeResource* resource, bool close_original) {
    int fd = -1;
    bool was_last = false;
    { Locker locker(OS::global_mutex());
      fd = resource->take_standard_fd();
      if (fd >= 0) {
        ASSERT(fd <= 2);
        ASSERT(standard_pipe_counts_[fd] > 0);
        was_last = (--standard_pipe_counts_[fd] == 0);
        if (close_original && was_last && !standard_fd_closed_[fd]) {
          standard_fd_closed_[fd] = true;
          close_original_standard_fd_locked(locker, fd);
        }
      }
    }
    if (fd < 0) return;

    if (fd == 0) {
      StandardInputReader::instance()->detach(
          static_cast<StandardInputPipeResource*>(resource),
          /*reset_state=*/close_original && was_last);
    }
  }

  // If the process ends without closing the pipe, then the original standard
  // handle stays open so that other processes and `print` can still use it.
  void tear_down() override {
    for (auto it : resources()) {
      unregister_standard_fd(static_cast<HandlePipeResource*>(it), /*close_original=*/false);
    }
    ResourceGroup::tear_down();
  }

 protected:
  uint32_t on_event(Resource* resource, word data, uint32_t state) override {
    return reinterpret_cast<WindowsResource*>(resource)->on_event(
        reinterpret_cast<HANDLE>(data),
        state);
  }

 private:
  // Protected by OS::global_mutex().
  static int standard_pipe_counts_[3];
  static bool standard_fd_closed_[3];
  static volatile long pipe_serial_number_;
};

int PipeResourceGroup::standard_pipe_counts_[3] = { 0, 0, 0 };
bool PipeResourceGroup::standard_fd_closed_[3] = { false, false, false };
volatile long PipeResourceGroup::pipe_serial_number_ = 0;

MODULE_IMPLEMENTATION(pipe, MODULE_PIPE)

PRIMITIVE(init) {
  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  auto resource_group = _new PipeResourceGroup(process, WindowsEventSource::instance());
  if (!resource_group) FAIL(MALLOC_FAILED);

  if (!WindowsEventSource::instance()->use()) {
    resource_group->tear_down();
    WINDOWS_ERROR;
  }

  proxy->set_external_address(resource_group);
  return proxy;
}

PRIMITIVE(close) {
  ARGS(HandlePipeResource, fd_resource, PipeResourceGroup, resource_group);

  resource_group->unregister_standard_fd(fd_resource, /*close_original=*/true);
  resource_group->unregister_resource(fd_resource);

  fd_resource_proxy->clear_external_address();

  return process->null_object();
}

// Create a writable or readable pipe, as used for stdin/stdout/stderr of a child process.
// result[0]: Resource
// result[1]: file descriptor for child process.
PRIMITIVE(create_pipe) {
  ARGS(PipeResourceGroup, resource_group, bool, input);
  ByteArray* resource_proxy = process->object_heap()->allocate_proxy();
  if (resource_proxy == null) FAIL(ALLOCATION_FAILED);
  Array* array = process->object_heap()->allocate_array(2, Smi::zero());
  if (array == null) FAIL(ALLOCATION_FAILED);

  HANDLE event = CreateEvent(NULL, true, false, NULL);
  if (event == INVALID_HANDLE_VALUE) WINDOWS_ERROR;

  char pipe_name_buffer[MAX_PATH];
  snprintf(pipe_name_buffer,
           MAX_PATH,
           R"(\\.\Pipe\Toit.%08lx.%08lx)",
           GetCurrentProcessId(),
           PipeResourceGroup::next_pipe_serial_number()
  );

  SECURITY_ATTRIBUTES security_attributes;

  // Set the bInheritHandle flag so pipe handles are inherited.
  security_attributes.nLength = sizeof(SECURITY_ATTRIBUTES);
  security_attributes.bInheritHandle = input;
  security_attributes.lpSecurityDescriptor = NULL;

  // 'input' is from the point of view of the child process.
  int read_overlap_flag = input ? 0 : FILE_FLAG_OVERLAPPED;
  int write_overlap_flag = input ? FILE_FLAG_OVERLAPPED : 0;

  HANDLE read = CreateNamedPipe(
      pipe_name_buffer,
      PIPE_ACCESS_INBOUND | read_overlap_flag,
      PIPE_TYPE_BYTE | PIPE_WAIT,
      1,             // Number of pipes.
      8192,          // Out buffer size.
      8192,          // In buffer size..
      0,             // Default timeout (50 ms).
      &security_attributes
  );

  if (read == INVALID_HANDLE_VALUE) {
    close_handle_keep_errno(event);
    WINDOWS_ERROR;
  }

  security_attributes.bInheritHandle = !input;

  HANDLE write = CreateFileA(
      pipe_name_buffer,
      GENERIC_WRITE,
      0,                         // No sharing
      &security_attributes,
      OPEN_EXISTING,
      FILE_ATTRIBUTE_NORMAL | write_overlap_flag,
      NULL                       // Template file
  );

  if (write == INVALID_HANDLE_VALUE) {
    close_handle_keep_errno(event);
    close_handle_keep_errno(read);
    WINDOWS_ERROR;
  }

  HandlePipeResource* pipe_resource;
  if (input) pipe_resource = _new WritePipeResource(resource_group, write, event);
  else pipe_resource = _new OverlappedReadPipeResource(resource_group, read, event);

  if (!pipe_resource) {
    CloseHandle(read);
    CloseHandle(write);
    CloseHandle(event);
    FAIL(MALLOC_FAILED);
  }

  resource_group->register_resource(pipe_resource);

  resource_proxy->set_external_address(pipe_resource);

  array->at_put(0, resource_proxy);
  // Windows handles are actually limited to 24 bit so this should work
  // OK.
  array->at_put(1, Smi::from(reinterpret_cast<word>(input ? read : write)));

  return array;
}

class CopyPipeState {
 public:
  CopyPipeState(HANDLE from, HANDLE to) : from_(from), to_(to) {}

  ~CopyPipeState() {
    CloseHandle(from_);
    CloseHandle(to_);
  }

  DWORD copy_loop() {
    char buffer[4096];
    DWORD read_count;
    DWORD write_count;
    while (ReadFile(from_, buffer, sizeof(buffer), &read_count, NULL) && read_count > 0) {
      DWORD offset = 0;
      while (offset < read_count) {
        if (!WriteFile(to_, buffer + offset, read_count - offset, &write_count, NULL)) {
          return 1;
        }
        offset += write_count;
      }
    }
    return 0;
  }

 private:
  HANDLE from_;
  HANDLE to_;
};

static DWORD __attribute__((stdcall)) copy_pipe_thread(void* data) {
  auto state = reinterpret_cast<CopyPipeState*>(data);
  DWORD result = state->copy_loop();
  delete state;
  return result;
}

// The threads that copy data to stdout and stderr, and that might not have ended
// yet. Protected by the global mutex.
static std::vector<HANDLE> output_threads;

// The writer only knows that its data is in the pipe to the copying thread. When
// the program ends, that thread may still have to write it to the real output.
static void wait_for_output_threads() {
  // All resources are closed at this point, so the threads end once they have
  // copied everything.
  for (auto thread : output_threads) WaitForSingleObject(thread, INFINITE);
}

static void add_output_thread(HANDLE thread) {
  static bool is_registered = false;
  Locker locker(OS::global_mutex());
  if (!is_registered) {
    is_registered = true;
    atexit(wait_for_output_threads);
  }
  // Release the ones that have ended, so that they don't accumulate if many Toit
  // processes use the standard pipes.
  for (size_t i = output_threads.size(); i > 0; i--) {
    HANDLE other = output_threads[i - 1];
    if (WaitForSingleObject(other, 0) != WAIT_OBJECT_0) continue;
    CloseHandle(other);
    output_threads.erase(output_threads.begin() + i - 1);
  }
  output_threads.push_back(thread);
}

PRIMITIVE(fd_to_pipe) {
  ARGS(PipeResourceGroup, resource_group, int, fd);

  ByteArray* resource_proxy = process->object_heap()->allocate_proxy();
  if (resource_proxy == null) FAIL(ALLOCATION_FAILED);

  // We have no way to detect the direction of the file descriptor, so
  // we assume they are used in the traditional directions: 0 - stdin,
  // 1 - stdout, 2 - stderr.
  if (fd < 0 || fd > 2) FAIL(INVALID_ARGUMENT);

  HANDLE event = CreateEvent(NULL, true, false, NULL);
  if (event == NULL || event == INVALID_HANDLE_VALUE) WINDOWS_ERROR;

  HANDLE dup_handle = INVALID_HANDLE_VALUE;
  DWORD acquire_error = 0;
  auto acquire_result = PipeResourceGroup::acquire_standard_fd(fd, &dup_handle, &acquire_error);
  if (acquire_result == PipeResourceGroup::ACQUIRE_INVALID_TYPE) {
    CloseHandle(event);
    FAIL(INVALID_ARGUMENT);  // Ceci n'est pas une pipe.
  }
  if (acquire_result == PipeResourceGroup::ACQUIRE_WIN_ERROR) {
    CloseHandle(event);
    SetLastError(acquire_error);
    WINDOWS_ERROR;
  }

  HandlePipeResource* pipe_resource;

  if (fd == 0) {
    auto stdin_resource = _new StandardInputPipeResource(resource_group, event);
    ASSERT(stdin_resource);  // Can't fail on host platforms.
    StandardInputReader::instance()->attach(stdin_resource, dup_handle);
    pipe_resource = stdin_resource;
  } else {
    // Standard handles are typically synchronous (non-overlapped), and Windows
    // has no way to switch an existing handle to overlapped mode. Create an
    // overlapped named pipe and copy bytes to the duplicated standard handle in
    // a detached background thread.
    char pipe_name_buffer[MAX_PATH];
    snprintf(pipe_name_buffer,
             MAX_PATH,
             R"(\\.\Pipe\Toit.%08lx.%08lx)",
             GetCurrentProcessId(),
             PipeResourceGroup::next_pipe_serial_number()
    );
    HANDLE read = CreateNamedPipe(
        pipe_name_buffer,
        PIPE_ACCESS_INBOUND,
        PIPE_TYPE_BYTE | PIPE_WAIT,
        1,             // Number of pipes.
        8192,          // Out buffer size.
        8192,          // In buffer size.
        0,             // Default timeout (50 ms).
        NULL           // Security attributes.
    );
    if (read == INVALID_HANDLE_VALUE) {
      DWORD error = GetLastError();
      CloseHandle(dup_handle);
      CloseHandle(event);
      PipeResourceGroup::release_failed_standard_fd(fd);
      SetLastError(error);
      WINDOWS_ERROR;
    }
    HANDLE write = CreateFileA(
        pipe_name_buffer,
        GENERIC_WRITE,
        0,                         // No sharing.
        NULL,                      // Security attributes.
        OPEN_EXISTING,
        FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OVERLAPPED,
        NULL                       // Template file.
    );
    if (write == INVALID_HANDLE_VALUE) {
      DWORD error = GetLastError();
      CloseHandle(dup_handle);
      CloseHandle(event);
      CloseHandle(read);
      PipeResourceGroup::release_failed_standard_fd(fd);
      SetLastError(error);
      WINDOWS_ERROR;
    }
    CopyPipeState* state = _new CopyPipeState(read, dup_handle);
    ASSERT(state);  // Can't fail on host platforms.
    HANDLE thread = CreateThread(NULL, 0, copy_pipe_thread, state, 0, NULL);
    if (thread == NULL) {
      DWORD error = GetLastError();
      CloseHandle(event);
      CloseHandle(write);
      delete state;  // Closes read and dup_handle.
      PipeResourceGroup::release_failed_standard_fd(fd);
      SetLastError(error);
      WINDOWS_ERROR;
    }
    // The thread is on its own from here on, so closing the pipe never blocks the
    // VM. Only the end of the program waits for it.
    add_output_thread(thread);
    pipe_resource = _new WritePipeResource(resource_group, write, event);
    ASSERT(pipe_resource);  // Can't fail on host platforms.
  }

  pipe_resource->set_standard_fd(fd);

  resource_proxy->set_external_address(pipe_resource);
  resource_group->register_resource(pipe_resource);

  return resource_proxy;
}

PRIMITIVE(is_a_tty) {
  ARGS(HandlePipeResource, pipe_resource);

  int standard_fd = pipe_resource->standard_fd();
  if (standard_fd >= 0) {
    return BOOL(PipeResourceGroup::is_standard_fd_a_tty(standard_fd));
  }

  DWORD tmp;
  const BOOL success = GetConsoleMode(pipe_resource->handle(), &tmp);
  return BOOL(success);
}

PRIMITIVE(fd) {
  ARGS(HandlePipeResource, handle_resource);

  return Smi::from(reinterpret_cast<word>(handle_resource->handle()));
}


PRIMITIVE(write) {
  ARGS(HandlePipeResource, pipe_resource, Blob, data, int, from, int, to);
  WritePipeResource* write_resource = pipe_resource->as_write_pipe();
  if (!write_resource) FAIL(INVALID_ARGUMENT);

  const uint8* tx = data.address();
  if (from < 0 || from > to || to > data.length()) FAIL(OUT_OF_RANGE);
  tx += from;

  if (!write_resource->ready_for_write()) return Smi::from(0);

  if (!write_resource->send(tx, to - from)) WINDOWS_ERROR;

  return Smi::from(to - from);
}

// Returns null while a queued write is pending. Waiting happens in Toit, so
// neither the scheduler thread nor the event thread blocks on a slow reader.
PRIMITIVE(write_result) {
  ARGS(HandlePipeResource, pipe_resource, int, written);
  WritePipeResource* write_resource = pipe_resource->as_write_pipe();
  if (!write_resource) FAIL(INVALID_ARGUMENT);
  USE(written);
  DWORD count;
  if (!GetOverlappedResult(write_resource->handle(), write_resource->overlapped().get(), &count, FALSE)) {
    if (GetLastError() == ERROR_IO_INCOMPLETE) return process->null_object();
    WINDOWS_ERROR;
  }
  return Smi::from(count);
}

PRIMITIVE(read) {
  ARGS(HandlePipeResource, read_resource);
  return read_resource->read(process);
}

HANDLE handle_from_object(Object* object, DWORD std_handle) {
  if (is_smi(object)) {
    int fd = static_cast<int>(Smi::value(object));
    if (fd == -1) return GetStdHandle(std_handle);
    return reinterpret_cast<HANDLE>(fd);
  } else if (is_byte_array(object)) {
    ByteArray* array = ByteArray::cast(object);
    if (!array->has_external_address()) return INVALID_HANDLE_VALUE;
    if (array->external_tag() != IntResource::tag) return INVALID_HANDLE_VALUE;
    return reinterpret_cast<HANDLE>(array->as_external<IntResource>()->id());
  }
  return INVALID_HANDLE_VALUE;
}

bool is_inherited(Object* object) {
  return is_smi(object) && static_cast<int>(Smi::value(object)) == -1;
}
const int MAX_COMMAND_LINE_LENGTH = 32768;

// Forks and execs a program (optionally found using the PATH environment
// variable.  The given file descriptors should be open file descriptors.  They
// are attached to the stdin, stdout and stderr of the launched program, and
// are closed in the parent program.  If you pass -1 for any of these then the
// forked program inherits the stdin/out/err of this Toit program.
static Object* fork_helper(
    Process* process,
    SubprocessResourceGroup* resource_group,
    bool use_path,
    Object* in_object,
    Object* out_object,
    Object* err_object,
    int fd_3,
    int fd_4,
    Array* arguments,
    Object* environment_object) {
  if (arguments->length() > 1000000) FAIL(OUT_OF_BOUNDS);

  Object* null_object = process->null_object();
  Array* environment = null;
  if (environment_object != null_object) {
    if (!is_array(environment_object)) FAIL(INVALID_ARGUMENT);
    environment = Array::cast(environment_object);

    // Validate environment array.
    if (environment->length() >= 0x100000 || (environment->length() & 1) != 0) FAIL(OUT_OF_BOUNDS);
    for (int i = 0; i < environment->length(); i++) {
      Blob blob;
      Object* element = environment->at(i);
      bool is_key = (i & 1) == 0;
      if (!is_key && element == process->null_object()) continue;
      if (!element->byte_content(process->program(), &blob, STRINGS_ONLY)) FAIL(WRONG_OBJECT_TYPE);
      if (blob.length() == 0) FAIL(INVALID_ARGUMENT);
      const uint8* str = blob.address();
      if (is_key && memchr(str, '=', blob.length()) != null) FAIL(INVALID_ARGUMENT);  // Key can't contain "=".
    }
  }

  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  // FD_3 and FD_4 is not supported on Windows.
  if (fd_3 != -1 || fd_4 != -1) FAIL(INVALID_ARGUMENT);

  // Clearing environment not supported on windows, yet.
  if (!use_path) FAIL(INVALID_ARGUMENT);

  WideCharAllocationManager allocation(process);
  auto command_line = allocation.wcs_alloc(MAX_COMMAND_LINE_LENGTH + 1);

  int pos = 0;
  for (int i = 0; i < arguments->length(); i++) {
    const wchar_t* format = (i != arguments->length() - 1) ? L"%ls " : L"%ls";
    Blob argument;
    if (!arguments->at(i)->byte_content(process->program(), &argument, STRINGS_ONLY)) {
      FAIL(WRONG_OBJECT_TYPE);
    }
    WideCharAllocationManager allocation(process);
    auto utf_16_argument = allocation.to_wcs(&argument);

    // The caller (pipe.toit's windows-escape_) already quotes arguments that
    // contain spaces or quotes, but passes an empty argument through unchanged.
    // Emit it as "" so it survives as a distinct argument instead of vanishing
    // when the arguments are joined with spaces.
    if (argument.length() == 0) utf_16_argument = const_cast<wchar_t*>(L"\"\"");

    if (pos + wcslen(utf_16_argument) + wcslen(format) - 3 >= MAX_COMMAND_LINE_LENGTH) FAIL(OUT_OF_BOUNDS);
    pos += snwprintf(command_line + pos, MAX_COMMAND_LINE_LENGTH - pos, format, utf_16_argument);
  }

  // We allocate memory for the SubprocessResource early here so we can handle failure
  // and restart the primitive.  If we wait until after the fork, the
  // subprocess is already running, and it is too late to GC-and-retry.
  AllocationManager resource_allocation(process);
  if (resource_allocation.alloc(sizeof(SubprocessResource)) == null) {
    FAIL(ALLOCATION_FAILED);
  }

  PROCESS_INFORMATION process_information{};
  STARTUPINFOW startup_info{};

  startup_info.cb = sizeof(STARTUPINFOW);
  startup_info.hStdInput = handle_from_object(in_object, STD_INPUT_HANDLE);
  startup_info.hStdOutput = handle_from_object(out_object, STD_OUTPUT_HANDLE);
  startup_info.hStdError = handle_from_object(err_object, STD_ERROR_HANDLE);
  startup_info.dwFlags |= STARTF_USESTDHANDLES;

  const wchar_t* current_directory = current_dir(process);

  wchar_t* new_environment = NULL;
  if (environment) {
    uint16* old_environment = reinterpret_cast<uint16*>(GetEnvironmentStringsW());
    new_environment = reinterpret_cast<wchar_t*>(Utils::create_new_environment(process, old_environment, environment));
    FreeEnvironmentStringsW(reinterpret_cast<wchar_t*>(old_environment));
  }

  if (!CreateProcessW(NULL,
                      command_line,
                      NULL,
                      NULL,
                      TRUE,  // inherit handles.
                      CREATE_UNICODE_ENVIRONMENT,     // creation flags
                      new_environment,
                      current_directory,
                      &startup_info,
                      &process_information)) {
    if (new_environment) free(new_environment);
    WINDOWS_ERROR;
  }

  if (new_environment) free(new_environment);

  // Release any handles that are pipes and are parsed down to the child
  if (GetFileType(startup_info.hStdInput) == FILE_TYPE_PIPE && !is_inherited(in_object))
    CloseHandle(startup_info.hStdInput);
  if (GetFileType(startup_info.hStdOutput) == FILE_TYPE_PIPE && !is_inherited(out_object))
    CloseHandle(startup_info.hStdOutput);
  if (GetFileType(startup_info.hStdError) == FILE_TYPE_PIPE && !is_inherited(err_object))
    CloseHandle(startup_info.hStdError);

  if (!process_information.hProcess) {
    // We are running on Wine, and we have started a Linux executable,
    // which means we can't track when it terminates.  But we already
    // started the process.  We don't want to define yet another C++-thrown
    // exception for this marginal case, so we throw one of the standard
    // exceptions here, but also print a warning on stderr.
    fprintf(stderr, "Error: Running a Linux executable from Wine is not supported: '%ls'\n", command_line);
    FAIL(INVALID_ARGUMENT);
  }

  auto subprocess = new (resource_allocation.keep_result()) SubprocessResource(resource_group, process_information.hProcess);
  proxy->set_external_address(subprocess);

  resource_group->register_resource(subprocess);

  return proxy;
}

PRIMITIVE(fork) {
  ARGS(SubprocessResourceGroup, resource_group,
       bool, use_path,
       Object, in_obj,
       Object, out_obj,
       Object, err_obj,
       int, fd_3,
       int, fd_4,
       CStringBlob, command,
       Array, args);
  USE(command);  // Not used on Windows.
  return fork_helper(process, resource_group, use_path, in_obj, out_obj, err_obj,
                     fd_3, fd_4, args, process->null_object());
}

PRIMITIVE(fork2) {
  ARGS(SubprocessResourceGroup, resource_group,
       bool, use_path,
       Object, in_obj,
       Object, out_obj,
       Object, err_obj,
       int, fd_3,
       int, fd_4,
       CStringBlob, command,
       Array, args,
       Object, environment_object);
  USE(command);  // Not used on Windows.
  return fork_helper(process, resource_group, use_path, in_obj, out_obj, err_obj,
                     fd_3, fd_4, args, environment_object);
}

} // namespace toit

#endif // TOIT_LINUX or TOIT_BSD
