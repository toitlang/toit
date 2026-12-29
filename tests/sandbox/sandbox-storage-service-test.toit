// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the tests/LICENSE file.

/**
Tests the capability-scoped sandbox_storage service (T3.2 Part B):
  1. Persistence across untrusted container restarts (a new gid of a
     container of the same image identity finds its namespace).
  2. Strict cross-container namespace isolation between untrusted
     containers A and B.
  3. Per-container byte, key-count, key-size, and value-size quota
     enforcement, accurate accounting on overwrite/remove/clear.
  4. Rejection of malformed RPC arguments from untrusted callers.
  5. A sandbox may not map group ids to image identities.

All containers run from this test's image, so the identities (the image id
  and stamp the provider gets from the system process in production, see
  sandbox-storage-identity-test.toit) are given by a lookup of the test: one
  per started container, by its group id.
*/

import expect show *
import storage.sandbox as sandbox-storage
import system.api.sandbox-storage show SandboxStorageService SandboxStorageClient
import system.containers
import system.api.containers show ContainerService
import uuid
import ...services.sandbox_storage.storage_service show SandboxStorageProvider MemoryStorageBacking StorageQuota Namespace_

ROLE-KEY ::= "role"

main arguments:
  if arguments is Map and arguments.contains ROLE-KEY:
    role := arguments[ROLE-KEY]
    if role == "a-write":
      run-a-write
    else if role == "a-read":
      run-a-read
    else if role == "b-isolated":
      run-b-isolated
    else if role == "c-quota":
      run-c-quota
    else if role == "d-malformed":
      run-d-malformed
    else if role == "e-identity":
      run-e-identity
    else:
      throw "unknown role: $role"
    return

  run-driver

// The identity of a fake image $name (a stamp of zeros).
identity-of-app name/string -> containers.ContainerIdentity:
  return containers.ContainerIdentity
      --id=(uuid.Uuid.uuid5 "sandbox-storage-service-test" name)
      --stamp=(ByteArray 16)

run-driver -> none:
  backing := MemoryStorageBacking
  // The identity of each started container, by its group id. A container
  // may call before $containers.start returned its group id: the lookup
  // waits for it.
  identities := {:}
  lookup := :: | gid/int |
    deadline := Time.monotonic-us + 5_000_000
    while not identities.contains gid and Time.monotonic-us < deadline: sleep --ms=5
    identities.get gid
  provider := SandboxStorageProvider
      --backing=backing
      --default-quota=(StorageQuota)
      --identity-lookup=lookup
  provider.set-quota (identity-of-app "app-c").stringify (StorageQuota --max-bytes=128 --max-keys=2 --max-key-bytes=16 --max-value-bytes=64)
  provider.install
  try:
    image := containers.current
    services := [SandboxStorageService.SELECTOR.uuid]
    start := : | role/string app/string |
      c := containers.start image {ROLE-KEY: role} --untrusted --services=services
      identities[c.gid] = identity-of-app app
      expect-equals 0 c.wait

    // 1. Container A writes state, then exits cleanly.
    start.call "a-write" "app-a"
    // 2. Container B has another identity: must NOT see A's keys.
    start.call "b-isolated" "app-b"
    // 3. Container A restarts (a new gid, the same identity): must read
    //    back its persisted data untouched by B.
    start.call "a-read" "app-a"
    // 4. Container C exercises tight byte, key, key-length, and value-length quotas.
    start.call "c-quota" "app-c"
    // 5. Container D sends malformed RPC arguments; provider rejects cleanly and stays alive.
    start.call "d-malformed" "app-d"
    // 6. A sandbox that may use the container service can't map group ids
    //    to identities.
    c := containers.start image {ROLE-KEY: "e-identity"} --untrusted
        --services=[ContainerService.SELECTOR.uuid]
    expect-equals 0 c.wait

    // Verify backing store still holds A's data intact after all runs.
    a-entries := (Namespace_.decode (backing.load (identity-of-app "app-a").stringify)).entries
    expect (a-entries.contains "counter")
    expect (a-entries.contains "blob")
    print "sandbox storage service ok"
  finally:
    provider.uninstall

run-a-write -> none:
  bucket := sandbox-storage.open --timeout=(Duration --s=2)
  try:
    expect-equals [] bucket.keys
    expect-equals 0 bucket.bytes-used
    expect-equals 0 bucket.key-count
    bucket["counter"] = 42
    bucket["cfg"] = {"mode": "sleep", "retries": 3}
    bucket.set-bytes "blob" #[1, 2, 3, 4, 5]
    expect-equals 3 bucket.key-count
    expect (bucket.bytes-used > 0)
  finally:
    bucket.close

run-b-isolated -> none:
  bucket := sandbox-storage.open --timeout=(Duration --s=2)
  try:
    expect-equals [] bucket.keys
    expect-equals null (bucket.get "counter")
    expect-equals null (bucket.get-bytes "blob")
    bucket["counter"] = 999
    expect-equals 999 bucket["counter"]
    expect-equals 1 bucket.key-count
  finally:
    bucket.close

run-a-read -> none:
  bucket := sandbox-storage.open --timeout=(Duration --s=2)
  try:
    expect-equals 42 bucket["counter"]
    cfg := bucket["cfg"]
    expect-equals "sleep" cfg["mode"]
    expect-equals 3 cfg["retries"]
    expect-equals #[1, 2, 3, 4, 5] (bucket.get-bytes "blob")
    expect-equals 3 bucket.key-count
    // Verify overwrite persists cleanly.
    bucket["counter"] = 43
    expect-equals 43 bucket["counter"]
  finally:
    bucket.close

run-c-quota -> none:
  bucket := sandbox-storage.open --timeout=(Duration --s=2)
  try:
    expect-equals 128 bucket.max-bytes
    expect-equals 2 bucket.max-keys

    // Empty key and oversized key (> 16 bytes) rejected.
    expect-throw "INVALID_ARGUMENT": bucket.set-bytes "" #[1]
    expect-throw "INVALID_ARGUMENT": bucket.set-bytes "12345678901234567" #[1]

    // Oversized value (> 64 bytes) rejected.
    expect-throw "STORAGE_QUOTA_EXCEEDED": bucket.set-bytes "k1" (ByteArray 65)

    // Write two keys totalling 2 + 60 + 2 + 60 = 124 bytes (<= 128).
    bucket.set-bytes "k1" (ByteArray 60)
    bucket.set-bytes "k2" (ByteArray 60)
    expect-equals 124 bucket.bytes-used
    expect-equals 2 bucket.key-count

    // 3rd key rejected by max-keys.
    expect-throw "STORAGE_QUOTA_EXCEEDED": bucket.set-bytes "k3" #[1]

    // Overwriting k2 with 64 bytes -> 2 + 60 + 2 + 64 = 128 (fits!).
    bucket.set-bytes "k2" (ByteArray 64)
    expect-equals 128 bucket.bytes-used

    // Shrinking k2 and adding a byte to k1: 2 + 61 + 2 + 64 = 129 -> rejected!
    expect-throw "STORAGE_QUOTA_EXCEEDED": bucket.set-bytes "k1" (ByteArray 61)

    // Remove frees space and key slot.
    bucket.remove "k1"
    expect-equals 66 bucket.bytes-used
    expect-equals 1 bucket.key-count
    bucket.set-bytes "k3" (ByteArray 60)
    expect-equals 128 bucket.bytes-used

    // Clear empties bucket completely.
    bucket.clear
    expect-equals 0 bucket.bytes-used
    expect-equals 0 bucket.key-count
    expect-equals [] bucket.keys
  finally:
    bucket.close

class RawStorageClient_ extends SandboxStorageClient:
  raw index/int args/any -> any:
    return invoke_ index args

run-d-malformed -> none:
  client := RawStorageClient_
  client.open --timeout=(Duration --s=2)
  try:
    expect-throw "WRONG_OBJECT_TYPE": client.raw SandboxStorageService.GET-INDEX 123
    expect-throw "WRONG_OBJECT_TYPE": client.raw SandboxStorageService.SET-INDEX "not-a-list"
    expect-throw "WRONG_OBJECT_TYPE": client.raw SandboxStorageService.SET-INDEX [123, #[1]]
    expect-throw "WRONG_OBJECT_TYPE": client.raw SandboxStorageService.SET-INDEX ["k", "not-bytes"]
    expect-throw "WRONG_OBJECT_TYPE": client.raw SandboxStorageService.REMOVE-INDEX 999
    expect-throw "INVALID_ARGUMENT": client.raw 99 null
    // Valid call still works after malformed attempts.
    client.set "ok" #[7]
    expect-equals #[7] (client.get "ok")
  finally:
    client.close

run-e-identity -> none:
  // The container service doesn't serve sandboxes (it isn't discovered);
  // its handler would refuse the call too.
  exception := catch: containers.identity-of 1
  expect (exception == "Cannot find service" or exception == "PERMISSION_DENIED")
