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

#include "top.h"

#ifdef TOIT_WINDOWS
#include "windows.h"
#include "objects.h"
#include "objects_inline.h"
#include <cstdio>
#include <cstdarg>
namespace toit {

static Object* custom_error(Process* process, const char* txt) {
  String* error = process->allocate_string(txt);
  if (error == null) FAIL(ALLOCATION_FAILED);
  return Primitive::mark_as_error(error);
}

Object* windows_error(Process* process, DWORD err) {
  if (err == ERROR_FILE_NOT_FOUND ||
      err == ERROR_PATH_NOT_FOUND ||
      err == ERROR_INVALID_NAME ||
      err == ERROR_INVALID_DRIVE ||
      err == ERROR_DIRECTORY ||
      err == ERROR_DEV_NOT_EXIST) {
    FAIL(FILE_NOT_FOUND);
  }
  if (err == ERROR_TOO_MANY_OPEN_FILES ||
      err == ERROR_SHARING_BUFFER_EXCEEDED ||
      err == ERROR_TOO_MANY_NAMES ||
      err == ERROR_NO_PROC_SLOTS ||
      err == ERROR_TOO_MANY_SEMAPHORES) {
    FAIL(QUOTA_EXCEEDED);
  }
  if (err == ERROR_ACCESS_DENIED ||
      err == ERROR_WRITE_PROTECT ||
      err == ERROR_NETWORK_ACCESS_DENIED) {
    FAIL(PERMISSION_DENIED);
  }
  if (err == ERROR_INVALID_HANDLE) {
    FAIL(ALREADY_CLOSED);
  }
  if (err == ERROR_NOT_ENOUGH_MEMORY ||
      err == ERROR_OUTOFMEMORY) {
    FAIL(MALLOC_FAILED);
  }
  if (err == ERROR_BAD_COMMAND ||
      err == ERROR_INVALID_PARAMETER) {
    FAIL(INVALID_ARGUMENT);
  }
  if (err == ERROR_FILE_EXISTS ||
      err == ERROR_ALREADY_ASSIGNED ||
      err == ERROR_ALREADY_EXISTS) {
    FAIL(ALREADY_EXISTS);
  }
  if (err == ERROR_NO_DATA) {
    return custom_error(process, "Broken pipe");
  }
  // The texts of the system are in the language of the system. Use the texts of
  // the other platforms for errors that programs need to recognize.
  if (err == WSAECONNREFUSED) {
    return custom_error(process, "Connection refused");
  }
  // Windows also reports an aborted connection when the peer has reset it.
  if (err == WSAECONNRESET ||
      err == WSAECONNABORTED) {
    return custom_error(process, "Connection reset by peer");
  }
  LPVOID lpMsgBuf = NULL;
  FormatMessage(
      FORMAT_MESSAGE_ALLOCATE_BUFFER |
      FORMAT_MESSAGE_FROM_SYSTEM |
      FORMAT_MESSAGE_IGNORE_INSERTS,
      NULL,
      err,
      MAKELANGID(LANG_NEUTRAL, SUBLANG_DEFAULT),
      reinterpret_cast<LPTSTR>(&lpMsgBuf),
      0, NULL );
  if (lpMsgBuf) {
    String* error = process->allocate_string((LPCTSTR) lpMsgBuf);
    LocalFree(lpMsgBuf);
    if (error == null) FAIL(ALLOCATION_FAILED);
    return Primitive::mark_as_error(error);
  } else {
    char buf[80];
    snprintf(buf, 80, "Low-level win32 error: %lu", err);
    return custom_error(process, buf);
  }
}

Object* windows_error(Process* process) {
  return windows_error(process, GetLastError());
}

void close_keep_errno(SOCKET socket) {
  DWORD err = GetLastError();
  closesocket(socket);
  SetLastError(err);
}

void close_handle_keep_errno(HANDLE handle) {
  DWORD err = GetLastError();
  CloseHandle(handle);
  SetLastError(err);
}

}

#endif // TOIT_WINDOWS
