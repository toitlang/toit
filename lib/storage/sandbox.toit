// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

/**
Persistent, quota-bounded key-value storage for sandboxed containers
  (experimental).

```
import storage.sandbox

main:
  bucket := sandbox.open
  try:
    count := (bucket.get "boots") or 0
    bucket["boots"] = count + 1
  finally:
    bucket.close
```
*/

import encoding.json
import system.api.sandbox-storage show *

/**
Opens the container's isolated persistent storage bucket.

Throws "Sandbox storage unavailable" if the container may not use
  $SandboxStorageService or no provider is running.
*/
open --timeout/Duration=(Duration --ms=100) -> SandboxBucket:
  client := open-sandbox-storage --timeout=timeout
  return SandboxBucket.internal_ client

/**
A key-value bucket backed by $SandboxStorageService, isolated per image:
  the containers of one installed image share it, no other container sees
  it. It survives restarts and reboots. After the image is uninstalled it
  is deleted (at the storage provider's next start or when a limit is
  reached). An update of the application (a new image) and a reinstall of
  the image at another place in flash start empty.
*/
class SandboxBucket:
  client_/SandboxStorageClient

  constructor.internal_ .client_:

  /**
  Returns the decoded value stored under $key.
  Throws "key not found" if $key is not present.
  */
  operator [] key/string -> any:
    return get key --if-absent=: throw "key not found"

  /**
  Encodes $value as JSON and stores it under $key.
  Throws STORAGE_QUOTA_EXCEEDED if storing the entry would exceed the
    container's byte, value-size, or key-count quota or the device-wide
    limits of the provider, STORAGE_RATE_EXCEEDED if the provider's flash
    write budget is used up (it refills over an hour), or INVALID_ARGUMENT
    if $key is empty or exceeds the maximum key size.
  */
  operator []= key/string value/any -> none:
    set-bytes key (json.encode value)

  get key/string -> any:
    return get key --if-absent=: null

  get key/string [--if-absent] -> any:
    bytes := get-bytes key
    if not bytes: return if-absent.call
    return json.decode bytes

  /** Returns the raw bytes stored under $key, or null if absent. */
  get-bytes key/string -> ByteArray?:
    return client_.get key

  /** Stores raw $value bytes under $key. */
  set-bytes key/string value/ByteArray -> none:
    client_.set key value

  /** Removes $key if present. */
  remove key/string -> none:
    client_.remove key

  /** Removes all keys in this container's bucket. */
  clear -> none:
    client_.clear

  /** Returns the list of keys currently stored in this container's bucket. */
  keys -> List:
    return client_.keys

  /** Total bytes (keys + values) currently used by this container's bucket. */
  bytes-used -> int:
    return client_.stats[0]

  /** Maximum bytes permitted for this container's bucket. */
  max-bytes -> int:
    return client_.stats[1]

  /** Number of keys currently stored in this container's bucket. */
  key-count -> int:
    return client_.stats[2]

  /** Maximum number of keys permitted for this container's bucket. */
  max-keys -> int:
    return client_.stats[3]

  /** Closes the storage service session. */
  close -> none:
    client_.close
