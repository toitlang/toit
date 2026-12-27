// Copyright (C) 2022 Toitware ApS.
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

#ifdef TOIT_WINDOWS

#include "windows.h"
#include "winbase.h"
#include <tchar.h>
#include <cstdio>

#include "../objects.h"
#include "../objects_inline.h"

#include "../event_sources/event_win.h"

#include "../error_win.h"

namespace toit {

const int kReadState = 1 << 0;
const int kErrorState = 1 << 1;
const int kWriteState = 1 << 2;

static const int READ_BUFFER_SIZE = 1 << 16;

class UartResource : public WindowsResource {
public:
  TAG(UartResource);
  UartResource(ResourceGroup* group, HANDLE uart, HANDLE read_event, HANDLE write_event, HANDLE error_event)
      : WindowsResource(group)
      , uart_(uart) {
    read_overlapped_.set_event(read_event);
    write_overlapped_.set_event(write_event);
    comm_events_overlapped_.set_event(error_event);

    set_state(kWriteState);

    if (!issue_read_request()) {
      error_code_ = GetLastError();
    }

    if (!issue_comm_events_request()) {
      error_code_ = GetLastError();
    }
  }

  ~UartResource() override {
    if (write_buffer_) free(write_buffer_);
  }

  HANDLE uart() { return uart_; }
  bool rts() const { return rts_; }
  bool dtr() const { return dtr_; }
  void set_rts(bool rts) { rts_ = rts; }
  void set_dtr(bool dtr) { dtr_ = dtr; }
  char* read_buffer() { return read_data_; }
  DWORD read_count() const { return read_count_; }
  bool ready_for_write() const { return write_ready_; }
  bool ready_for_read() const { return read_ready_ != 0; }
  bool has_error() const { return error_code_ != ERROR_SUCCESS; }
  DWORD error_code() const { return error_code_; }

  void do_close() override {
    read_overlapped_.cancel_and_wait(uart_);
    write_overlapped_.cancel_and_wait(uart_);
    // Also keeps the completion from writing to event_mask_.
    comm_events_overlapped_.cancel_and_wait(uart_);
    CloseHandle(uart_);
    CloseHandle(read_overlapped_.event());
    CloseHandle(write_overlapped_.event());
    CloseHandle(comm_events_overlapped_.event());
  }

  std::vector<HANDLE> events() override {
    return std::vector<HANDLE>({
                                   read_overlapped_.event(),
                                   write_overlapped_.event(),
                                   comm_events_overlapped_.event()
    });
  }

  bool issue_comm_events_request() {
    bool succeeded = WaitCommEvent(uart_, &event_mask_, comm_events_overlapped_.get());
    return comm_events_overlapped_.issued(succeeded, GetLastError());
  }

  bool issue_read_request() {
    read_ready_ = false;
    read_count_ = 0;
    bool success = ReadFile(uart_, read_data_, READ_BUFFER_SIZE, &read_count_, read_overlapped_.get());
    return read_overlapped_.issued(success, GetLastError());
  }

  bool receive_read_response() {
    return GetOverlappedResult(uart_, read_overlapped_.get(), &read_count_, false);
  }

  // Reports success as soon as the write is queued. Closing the port cancels
  // a write that is still pending, so its data can be lost.
  bool send(const uint8* buffer, word length) {
    // The caller must ensure that the previous write has completed before
    // calling send again. If write_ready_ is false, the previous WriteFile
    // is still using write_buffer_ and freeing it would be a use-after-free.
    ASSERT(write_ready_);
    if (write_buffer_ != null) free(write_buffer_);

    write_ready_ = false;

    // We need to copy the buffer out to a long-lived heap object
    write_buffer_ = static_cast<char*>(malloc(length));
    if (write_buffer_ == null) {
      write_ready_ = true;
      SetLastError(ERROR_NOT_ENOUGH_MEMORY);
      return false;
    }
    memcpy(write_buffer_, buffer, length);

    DWORD tmp;
    bool send_result = WriteFile(uart_, write_buffer_, length, &tmp, write_overlapped_.get());
    if (!write_overlapped_.issued(send_result, GetLastError())) {
      // Nothing was started, so no event will tell us that we can write again.
      write_ready_ = true;
      return false;
    }
    return true;
  }

  uint32_t on_event(HANDLE event, uint32_t state) override {
    if (event == read_overlapped_.event()) {
      read_ready_ = true;
      state |= kReadState;
    } else if (event == write_overlapped_.event()) {
      write_ready_ = true;
      state |= kWriteState;
    } else if (event == comm_events_overlapped_.event()) {
      DWORD tmp;
      bool succeeded = GetOverlappedResult(uart_, comm_events_overlapped_.get(), &tmp, false);
      if (!succeeded) {
        error_code_ = GetLastError();
      } else {
        if (event_mask_ & EV_ERR) {
          DWORD errors;
          ClearCommError(uart_, &errors, NULL);
          state |= kErrorState;
        }
        if (event_mask_ & EV_TXEMPTY) {
          // The hardware FIFO drained. Wake any flush() waiter.
          state |= kWriteState;
        }

        if (!issue_comm_events_request()) {
          error_code_ = GetLastError();
        }
      }
    }
    return state;
  }

 private:
  HANDLE uart_;
  bool rts_ = false;
  bool dtr_ = false;

  char read_data_[READ_BUFFER_SIZE]{};
  WindowsOverlapped read_overlapped_;
  DWORD read_count_ = 0;
  bool read_ready_ = false;

  WindowsOverlapped write_overlapped_;
  char* write_buffer_ = null;
  bool write_ready_ = true;

  WindowsOverlapped comm_events_overlapped_;
  DWORD event_mask_ = 0;

  DWORD error_code_ = ERROR_SUCCESS;
};

class UartResourceGroup : public ResourceGroup {
public:
  TAG(UartResourceGroup);
  explicit UartResourceGroup(Process* process, EventSource* event_source)
      : ResourceGroup(process, event_source) {}

private:
  uint32_t on_event(Resource* resource, word data, uint32_t state) override {
    return reinterpret_cast<WindowsResource*>(resource)->on_event(
        reinterpret_cast<HANDLE>(data),
        state);
  }
};

MODULE_IMPLEMENTATION(uart, MODULE_UART);

PRIMITIVE(init) {
  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  auto resource_group = _new UartResourceGroup(process, WindowsEventSource::instance());
  if (!resource_group) FAIL(MALLOC_FAILED);

  if (!WindowsEventSource::instance()->use()) {
    resource_group->tear_down();
    WINDOWS_ERROR;
  }

  proxy->set_external_address(resource_group);
  return proxy;
}

PRIMITIVE(create) {
  FAIL(UNIMPLEMENTED);
}

PRIMITIVE(create_console) {
  FAIL(UNIMPLEMENTED);
}

PRIMITIVE(create_path) {
  ARGS(UartResourceGroup, resource_group, cstring, path, int, baud_rate, int, data_bits, int, stop_bits, int, parity);

  if (data_bits < 5 || data_bits > 8) FAIL(INVALID_ARGUMENT);
  if (stop_bits < 1 || stop_bits > 3) FAIL(INVALID_ARGUMENT);
  if (parity < 1 || parity > 3) FAIL(INVALID_ARGUMENT);
  if (baud_rate <= 0) FAIL(INVALID_ARGUMENT);
  if (strlen(path) > 5) FAIL(INVALID_ARGUMENT); // Support up to COM99

  ByteArray* resource_proxy = process->object_heap()->allocate_proxy();
  if (resource_proxy == null) FAIL(ALLOCATION_FAILED);

  char serial_name[10];
  sprintf(serial_name,R"(\\.\%s)", path);
  HANDLE uart = CreateFile(serial_name,
                           GENERIC_READ | GENERIC_WRITE,
                           0,      //  must be opened with exclusive-access
                           NULL,   //  default security attributes
                           OPEN_EXISTING, //  must use OPEN_EXISTING
                           FILE_FLAG_OVERLAPPED,      //   overlapped I/O
                           NULL ); //  hTemplate must be NULL for comm devices

  if (uart == INVALID_HANDLE_VALUE) WINDOWS_ERROR;

  DCB dcb{};
  dcb.DCBlength = sizeof(DCB);
  dcb.fBinary = true;
  dcb.BaudRate = baud_rate;
  dcb.fDtrControl = DTR_CONTROL_ENABLE;
  dcb.fRtsControl = RTS_CONTROL_ENABLE;

  if (stop_bits == 1) {
    dcb.StopBits = ONESTOPBIT;
  } else if (stop_bits == 2) {
    dcb.StopBits = ONE5STOPBITS;
  } else {
    dcb.StopBits = TWOSTOPBITS;
  }

  dcb.ByteSize = data_bits;

  if (parity == 1) {
    dcb.fParity = false;
  } else if (parity == 2) {
    dcb.fParity = true;
    dcb.Parity = EVENPARITY;
  } else {
    dcb.fParity = true;
    dcb.Parity = ODDPARITY;
  }

  bool success = SetCommState(uart, &dcb);

  if (!success) {
    close_handle_keep_errno(uart);
    WINDOWS_ERROR;
  }

  // Setup timeouts.
  // With overlapped I/O, ReadFile itself returns immediately
  // (ERROR_IO_PENDING), so the primitive never blocks.
  // The MAXDWORD/MAXDWORD/1 combination means: if bytes are already
  // buffered return them immediately; otherwise wait until at least
  // one byte arrives, then return all available bytes at once.
  // This avoids 0-byte completions entirely and works for both fast
  // bursts and slow streams.
  // Write never times out.
  COMMTIMEOUTS comm_timeouts{};
  comm_timeouts.ReadIntervalTimeout = MAXDWORD;
  comm_timeouts.ReadTotalTimeoutMultiplier = MAXDWORD;
  comm_timeouts.ReadTotalTimeoutConstant = 1;
  success = SetCommTimeouts(uart, &comm_timeouts);
  if (!success) {
    close_handle_keep_errno(uart);
    WINDOWS_ERROR;
  }

  // Setup Mask
  success = SetCommMask(uart, EV_ERR | EV_RXCHAR | EV_TXEMPTY);
  if (!success) {
    close_handle_keep_errno(uart);
    WINDOWS_ERROR;
  }

  HANDLE read_event = CreateEvent(NULL, true, false, NULL);
  if (read_event == INVALID_HANDLE_VALUE) {
    close_handle_keep_errno(uart);
    WINDOWS_ERROR;
  }

  HANDLE write_event = CreateEvent(NULL, true, false, NULL);
  if (write_event == INVALID_HANDLE_VALUE) {
    close_handle_keep_errno(uart);
    close_handle_keep_errno(read_event);
    WINDOWS_ERROR;
  }

  HANDLE error_event = CreateEvent(NULL, true, false, NULL);
  if (error_event == INVALID_HANDLE_VALUE) {
    close_handle_keep_errno(uart);
    close_handle_keep_errno(read_event);
    close_handle_keep_errno(write_event);
    WINDOWS_ERROR;
  }

  auto uart_resource = _new UartResource(resource_group, uart, read_event, write_event, error_event);
  if (!uart_resource) {
    close_handle_keep_errno(uart);
    close_handle_keep_errno(read_event);
    close_handle_keep_errno(write_event);
    close_handle_keep_errno(error_event);
    FAIL(MALLOC_FAILED);
  }

  uart_resource->set_dtr(true);
  uart_resource->set_rts(true);

  resource_group->register_resource(uart_resource);

  resource_proxy->set_external_address(uart_resource);

  return resource_proxy;
}

PRIMITIVE(close) {
  ARGS(UartResourceGroup, resource_group, UartResource, uart_resource);
  resource_group->unregister_resource(uart_resource);
  uart_resource_proxy->clear_external_address();
  return process->null_object();
}

PRIMITIVE(get_baud_rate) {
  ARGS(UartResource, uart_resource);
  DCB dcb{};
  dcb.DCBlength = sizeof(DCB);

  bool success = GetCommState(uart_resource->uart(), &dcb);
  if (!success) WINDOWS_ERROR;

  return Primitive::integer(dcb.BaudRate, process);
}

PRIMITIVE(set_baud_rate) {
  ARGS(UartResource, uart_resource, int, baud_rate);
  DCB dcb{};
  dcb.DCBlength = sizeof(DCB);
  bool success = GetCommState(uart_resource->uart(), &dcb);
  if (!success) WINDOWS_ERROR;

  dcb.BaudRate = baud_rate;
  success = SetCommState(uart_resource->uart(), &dcb);
  if (!success) WINDOWS_ERROR;

  return process->null_object();
}

// Writes the data to the UART.
// Does not support break.
PRIMITIVE(write) {
  ARGS(UartResource, uart_resource, Blob, data, int, from, int, to, int, break_length);
  if (break_length > 0) FAIL(INVALID_ARGUMENT);

  if (from < 0 || from > to || to > data.length()) FAIL(OUT_OF_RANGE);
  if (break_length < 0) FAIL(OUT_OF_RANGE);

  if (uart_resource->has_error()) return windows_error(process, uart_resource->error_code());
  if (!uart_resource->ready_for_write()) return Smi::from(0);

  uword size = to - from;
  if (!uart_resource->send(data.address() + from, size)) WINDOWS_ERROR;
  return Smi::from(size);
}

PRIMITIVE(wait_tx) {
  ARGS(UartResource, uart_resource);
  if (uart_resource->has_error()) return windows_error(process, uart_resource->error_code());
  // If a WriteFile is still pending, the data hasn't even reached the OS
  // output queue yet. Wait for the write completion (kWriteState) first.
  if (!uart_resource->ready_for_write()) return BOOL(false);

  DWORD errors;
  COMSTAT comstat;
  if (!ClearCommError(uart_resource->uart(), &errors, &comstat)) WINDOWS_ERROR;
  // cbOutQue is the OS output queue. When it reaches 0 the kernel has handed
  // the data to the driver; the EV_TXEMPTY notification is what tells us the
  // hardware FIFO has fully drained, but for non-zero queue depths we just
  // return false and let Toit wait for kWriteState.
  return BOOL(comstat.cbOutQue == 0);
}

PRIMITIVE(read) {
  ARGS(UartResource, uart_resource);

  if (uart_resource->has_error()) return windows_error(process, uart_resource->error_code());
  if (!uart_resource->ready_for_read()) return process->null_object();
  if (!uart_resource->receive_read_response()) WINDOWS_ERROR;

  DWORD available = uart_resource->read_count();
  if (available == 0) {
    // A 0-byte completion can happen on cancellation, device removal, or
    // certain virtual COM driver behaviors. We must always re-arm the read,
    // otherwise no future read_overlapped event will fire and Toit will
    // wait forever on READ-STATE_.
    if (!uart_resource->issue_read_request()) WINDOWS_ERROR;
    return process->null_object();
  }

  ByteArray* array = process->allocate_byte_array(static_cast<int>(available));
  if (array == null) FAIL(ALLOCATION_FAILED);

  memcpy(ByteArray::Bytes(array).address(), uart_resource->read_buffer(), available);
  if (!uart_resource->issue_read_request()) WINDOWS_ERROR;
  return array;
}

const int CONTROL_FLAG_DTR = 1 << 1;            /* data terminal ready */
const int CONTROL_FLAG_RTS = 1 << 2;            /* request to send */
const int CONTROL_FLAG_CTS = 1 << 5;            /* clear to send */
const int CONTROL_FLAG_CAR = 1 << 6;            /* carrier detect */
const int CONTROL_FLAG_RNG = 1 << 7;            /* ring */
const int CONTROL_FLAG_DSR = 1 << 8;            /* data set ready */

PRIMITIVE(set_control_flags) {
  ARGS(UartResource, uart_resource, int, flags);
  HANDLE uart = uart_resource->uart();

  if ((flags & CONTROL_FLAG_DTR) && !uart_resource->dtr()) {
    if (!EscapeCommFunction(uart, SETDTR)) return Primitive::os_error(errno, process);
  } else if (!(flags & CONTROL_FLAG_DTR) && uart_resource->dtr()) {
    if (!EscapeCommFunction(uart, CLRDTR)) return Primitive::os_error(errno, process);
  }
  uart_resource->set_dtr((flags & CONTROL_FLAG_DTR) != 0);

  if ((flags & CONTROL_FLAG_RTS) && !uart_resource->rts()) {
    if (!EscapeCommFunction(uart, SETRTS)) return Primitive::os_error(errno, process);
  } else if (!(flags & CONTROL_FLAG_RTS) && uart_resource->rts()){
    if (!EscapeCommFunction(uart, CLRRTS)) return Primitive::os_error(errno, process);
  }
  uart_resource->set_rts((flags & CONTROL_FLAG_RTS) != 0);

  return process->null_object();
}

PRIMITIVE(get_control_flags) {
  ARGS(UartResource, uart_resource);

  int flags = 0;
  if (uart_resource->dtr()) flags |= CONTROL_FLAG_DTR;
  if (uart_resource->rts()) flags |= CONTROL_FLAG_RTS;

  DWORD modem_stats;
  if (GetCommModemStatus(uart_resource->uart(), &modem_stats)) {
    if (modem_stats & MS_CTS_ON) flags |= CONTROL_FLAG_CTS;
    if (modem_stats & MS_DSR_ON) flags |= CONTROL_FLAG_DSR;
    if (modem_stats & MS_RING_ON) flags |= CONTROL_FLAG_RNG;
    if (modem_stats & MS_RLSD_ON) flags |= CONTROL_FLAG_CAR;
  }

  return Smi::from(flags);
}

PRIMITIVE(errors) {
  ARGS(UartResource, uart_resource);
  USE(uart_resource);
  return Smi::from(0);
}

}
#endif
