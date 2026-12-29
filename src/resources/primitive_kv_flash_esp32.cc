// Copyright (C) 2021 Toitware ApS.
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

#if defined(TOIT_ESP32)

#include <nvs_flash.h>

#include "../resource.h"
#include "../objects_inline.h"
#include "../process.h"

namespace toit {
const size_t MAX_KEY_LENGTH_ = 15;
class PersistentResourceGroup : public ResourceGroup {
 public:
  TAG(PersistentResourceGroup);
  PersistentResourceGroup(nvs_handle handle, Process* process)
      : ResourceGroup(process, null)
      , handle_(handle) {}

  ~PersistentResourceGroup() {
    nvs_close(handle_);
  }

  nvs_handle handle() { return handle_; }

 private:
  nvs_handle handle_;
};

bool is_valid_key(const char* key, Process* process) {
  if (key[0] == '\0' || strlen(key) > MAX_KEY_LENGTH_) return false;
  if (!process->is_privileged() && key[0] == '_') return false;
  return true;
}

MODULE_IMPLEMENTATION(flash_kv, MODULE_FLASH_KV)

// These primitives run in the system process for the clients of the storage
// service: an allocation failure fails the call (see
// ObjectHeap::set_allocation_failure_recoverable) instead of restarting the
// device. The mark covers the VM's allocations, not those NVS makes itself.
// It comes before ARGS, which copies cstring arguments: a failed copy is such
// a failure too.
#define RECOVERABLE_ALLOCATION_FAILURE process->object_heap()->set_allocation_failure_recoverable()

PRIMITIVE(init) {
  RECOVERABLE_ALLOCATION_FAILURE;
  ARGS(cstring, partition, cstring, name, bool, read_only)
  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  AllowThrowingNew issue_961;

  esp_err_t err = nvs_flash_init_partition(partition);
  if (err != ESP_OK) {
    return Primitive::os_error(err, process);
  }

  nvs_handle handle;
  err = nvs_open_from_partition(partition, name, read_only ? NVS_READONLY : NVS_READWRITE, &handle);
  if (err != ESP_OK) {
    return Primitive::os_error(err, process);
  }

  PersistentResourceGroup* resource_group = _new PersistentResourceGroup(handle, process);
  if (!resource_group) {
    // The resource group has not adopted the successfully opened handle.
    nvs_close(handle);
    FAIL(MALLOC_FAILED);
  }

  proxy->set_external_address(resource_group);
  return proxy;
}

PRIMITIVE(read_bytes) {
  RECOVERABLE_ALLOCATION_FAILURE;
  ARGS(PersistentResourceGroup, resource_group, cstring, key);
  if (!is_valid_key(key, process)) FAIL(INVALID_ARGUMENT);
  size_t length;
  esp_err_t err = nvs_get_blob(resource_group->handle(), key, null, &length);
  if (err == ESP_ERR_NVS_NOT_FOUND) {
    return process->null_object();
  } else if (err != ESP_OK) {
    return Primitive::os_error(err, process);
  }

  ByteArray* array = process->allocate_byte_array(length);
  if (array == null) FAIL(ALLOCATION_FAILED);

  ByteArray::Bytes bytes(array);
  err = nvs_get_blob(resource_group->handle(), key, bytes.address(), &length);
  if (err == ESP_ERR_NVS_NOT_FOUND) {
    return process->null_object();
  } else if (err != ESP_OK) {
    return Primitive::os_error(err, process);
  }

  // The two NVS reads take separate locks. A concurrent writer can shrink the
  // blob, yielding ESP_OK with fewer bytes than the allocated array. Do not
  // return the unwritten tail; report the same error as a growing blob.
  if (length != static_cast<size_t>(bytes.length())) {
    return Primitive::os_error(ESP_ERR_NVS_INVALID_LENGTH, process);
  }

  return array;
}

PRIMITIVE(write_bytes) {
  RECOVERABLE_ALLOCATION_FAILURE;
  ARGS(PersistentResourceGroup, resource_group, cstring, key, Blob, value);
  if (!is_valid_key(key, process)) FAIL(INVALID_ARGUMENT);
  // The NVS code does not check for malloc failure.  See
  // https://github.com/toitware/toit/issues/961
  AllowThrowingNew issue_961;

  esp_err_t err = nvs_set_blob(resource_group->handle(), key, value.address(), value.length());
  if (err != ESP_OK) return Primitive::os_error(err, process);

  err = nvs_commit(resource_group->handle());
  if (err != ESP_OK) return Primitive::os_error(err, process);

  return process->null_object();
}

PRIMITIVE(delete) {
  RECOVERABLE_ALLOCATION_FAILURE;
  ARGS(PersistentResourceGroup, resource_group, cstring, key);
  if (!is_valid_key(key, process)) FAIL(INVALID_ARGUMENT);
  esp_err_t err = nvs_erase_key(resource_group->handle(), key);
  if (err == ESP_OK) {
    err = nvs_commit(resource_group->handle());
    if (err != ESP_OK) return Primitive::os_error(err, process);
  } else if (err != ESP_ERR_NVS_NOT_FOUND) {
    return Primitive::os_error(err, process);
  }

  return process->null_object();
}

PRIMITIVE(erase) {
  ARGS(cstring, name);

  esp_err_t err = nvs_flash_erase_partition(name);
  if (err != ESP_OK) {
    return Primitive::os_error(err, process);
  }

  return process->null_object();
}

} // namespace toit

#endif  // defined(TOIT_ESP32)
