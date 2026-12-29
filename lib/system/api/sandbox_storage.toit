// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

/**
Capability-scoped persistent key-value storage service for sandboxed
  containers (experimental).

A sandboxed container cannot use `system.storage` directly because its
  namespaces are global to the device. This service is provided by a
  trusted container (`services/sandbox_storage/`) that scopes every key
  and quota to the identity of the caller's image (the provider maps the
  VM-reported `--gid` of a call to the image through the system process;
  see `ContainerIdentity` in the system.containers library) and enforces
  per-image byte and key quotas. Containers of the same installed image
  share their storage.
*/

import system.services show ServiceSelector ServiceClient

/**
Default per-container total storage quota in bytes (keys + values); the
  provider uses 4 KB on small devices, every FreeRTOS or Zephyr device
  (`default-max-bytes` in services/sandbox_storage/storage_service.toit).
*/
DEFAULT-MAX-BYTES ::= 16 * 1024
/** Default maximum number of keys per container. */
DEFAULT-MAX-KEYS ::= 64
/** Default maximum key size in bytes. */
DEFAULT-MAX-KEY-BYTES ::= 64
/** Default maximum value size in bytes. */
DEFAULT-MAX-VALUE-BYTES ::= 4 * 1024

interface SandboxStorageService:
  static SELECTOR ::= ServiceSelector
      --uuid="c9a2e1d5-8f3b-4d66-ab42-6e7f8a9b0c03"
      --major=0
      --minor=1

  get key/string -> ByteArray?
  static GET-INDEX ::= 0

  set key/string value/ByteArray -> none
  static SET-INDEX ::= 1

  remove key/string -> none
  static REMOVE-INDEX ::= 2

  keys -> List
  static KEYS-INDEX ::= 3

  /** Returns [bytes-used, max-bytes, key-count, max-keys]. */
  stats -> List
  static STATS-INDEX ::= 4

  clear -> none
  static CLEAR-INDEX ::= 5

/**
Opens a session with the sandbox storage provider, waiting up to $timeout;
  throws "Sandbox storage unavailable" if no provider is available or the
  container is not permitted to use it.
*/
open-sandbox-storage --timeout/Duration=(Duration --ms=100) -> SandboxStorageClient:
  deadline := Time.monotonic-us + timeout.in-us
  while true:
    remaining := deadline - Time.monotonic-us
    client := SandboxStorageClient
    exception := catch --unwind=(: remaining <= 0 or (it != "NO_SUCH_PROCESS" and it != "Cannot disambiguate")):
      return client.open --timeout=(Duration --us=(max 0 remaining)) --if-absent=:
        throw "Sandbox storage unavailable"
    sleep --ms=20

class SandboxStorageClient extends ServiceClient implements SandboxStorageService:
  static SELECTOR ::= SandboxStorageService.SELECTOR

  constructor selector/ServiceSelector=SELECTOR:
    assert: selector.matches SELECTOR
    super selector

  get key/string -> ByteArray?:
    return invoke_ SandboxStorageService.GET-INDEX key

  set key/string value/ByteArray -> none:
    // Send a copy so large byte arrays aren't neutered in the caller.
    invoke_ SandboxStorageService.SET-INDEX [key, value.copy]

  remove key/string -> none:
    invoke_ SandboxStorageService.REMOVE-INDEX key

  keys -> List:
    return invoke_ SandboxStorageService.KEYS-INDEX null

  stats -> List:
    return invoke_ SandboxStorageService.STATS-INDEX null

  clear -> none:
    invoke_ SandboxStorageService.CLEAR-INDEX null
