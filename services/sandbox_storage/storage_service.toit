// Copyright (C) 2026 Toit contributors.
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

/**
Trusted provider for $SandboxStorageService (experimental).

Isolates each sandboxed container's key-value store by container namespace
  (resolved from the VM-authenticated `--gid`, so a sandbox cannot forge or
  escape its namespace) and enforces per-container byte, value-size,
  key-size, and key-count quotas.
*/

import encoding.tison
import system.storage
import system.services show ServiceProvider ServiceHandler
import system.api.sandbox-storage show *

class StorageQuota:
  max-bytes/int
  max-keys/int
  max-key-bytes/int
  max-value-bytes/int

  constructor
      --.max-bytes/int=DEFAULT-MAX-BYTES
      --.max-keys/int=DEFAULT-MAX-KEYS
      --.max-key-bytes/int=DEFAULT-MAX-KEY-BYTES
      --.max-value-bytes/int=DEFAULT-MAX-VALUE-BYTES:
    if max-bytes < 0 or max-keys < 0 or max-key-bytes <= 0 or max-value-bytes < 0:
      throw "INVALID_ARGUMENT"

/** Persistence backend storing `Map<string, ByteArray>` per container namespace. */
interface StorageBacking:
  load namespace/string -> Map
  save namespace/string entries/Map -> none

/** In-memory backing store (survives container restarts/evictions within provider lifetime). */
class MemoryStorageBacking implements StorageBacking:
  namespaces_/Map ::= {:}

  load namespace/string -> Map:
    existing := namespaces_.get namespace
    if not existing: return {:}
    copy := {:}
    (existing as Map).do: | k v | copy[k] = (v as ByteArray).copy
    return copy

  save namespace/string entries/Map -> none:
    if entries.is-empty:
      namespaces_.remove namespace
      return
    copy := {:}
    entries.do: | k v | copy[k] = (v as ByteArray).copy
    namespaces_[namespace] = copy

/** `system.storage.Bucket`-backed store (survives container restarts and device reboots). */
class BucketStorageBacking implements StorageBacking:
  bucket_/storage.Bucket

  constructor .bucket_:

  load namespace/string -> Map:
    raw := bucket_.get "ns/$namespace"
    if raw is not ByteArray: return {:}
    decoded := null
    exception := catch: decoded = tison.decode (raw as ByteArray)
    if exception or decoded is not Map: return {:}
    result := {:}
    (decoded as Map).do: | k v |
      if k is string and v is ByteArray:
        result[k] = v
    return result

  save namespace/string entries/Map -> none:
    if entries.is-empty:
      bucket_.remove "ns/$namespace"
      return
    bucket_["ns/$namespace"] = tison.encode entries

  close -> none:
    bucket_.close

class SandboxStorageProvider extends ServiceProvider implements ServiceHandler:
  backing_/StorageBacking
  default-quota_/StorageQuota
  namespace-lookup_/Lambda?
  gid-namespaces_/Map ::= {:}
  quotas_/Map ::= {:}
  cache_/Map ::= {:}  // Map<string, Map<string, ByteArray>>

  constructor
      --backing/StorageBacking=(MemoryStorageBacking)
      --default-quota/StorageQuota=(StorageQuota)
      --namespace-lookup/Lambda?=null:
    backing_ = backing
    default-quota_ = default-quota
    namespace-lookup_ = namespace-lookup
    super "system/sandbox-storage" --major=0 --minor=1
    provides SandboxStorageService.SELECTOR --handler=this

  accepts-untrusted-clients -> bool:
    return true

  /** Maps a container's VM group id $gid to a persistent logical $namespace. */
  set-namespace gid/int namespace/string -> none:
    if namespace.is-empty: throw "INVALID_ARGUMENT"
    gid-namespaces_[gid] = namespace

  /** Sets a custom $quota for logical $namespace. */
  set-quota namespace/string quota/StorageQuota -> none:
    quotas_[namespace] = quota

  namespace-for_ gid/int -> string:
    if gid-namespaces_.contains gid: return gid-namespaces_[gid]
    if namespace-lookup_:
      ns := namespace-lookup_.call gid
      if ns is string and not (ns as string).is-empty: return ns
      throw "PERMISSION_DENIED"
    return "gid-$gid"

  quota-for_ namespace/string -> StorageQuota:
    return quotas_.get namespace --if-absent=: default-quota_

  entries-for_ namespace/string -> Map:
    return cache_.get namespace --init=: backing_.load namespace

  static used-bytes_ entries/Map -> int:
    total := 0
    entries.do: | k/string v/ByteArray |
      total += k.size + v.size
    return total

  handle index/int arguments/any --gid/int --client/int -> any:
    namespace := namespace-for_ gid
    quota := quota-for_ namespace
    if index == SandboxStorageService.GET-INDEX:
      if arguments is not string: throw "WRONG_OBJECT_TYPE"
      key := check-key_ (arguments as string) quota
      entries := entries-for_ namespace
      value := entries.get key
      return value ? (value as ByteArray).copy : null
    if index == SandboxStorageService.SET-INDEX:
      if arguments is not List or arguments.size != 2: throw "WRONG_OBJECT_TYPE"
      if arguments[0] is not string or arguments[1] is not ByteArray: throw "WRONG_OBJECT_TYPE"
      key := check-key_ (arguments[0] as string) quota
      value/ByteArray := arguments[1]
      if value.size > quota.max-value-bytes: throw "STORAGE_QUOTA_EXCEEDED"
      entries := entries-for_ namespace
      existing/ByteArray? := entries.get key
      if existing == null and entries.size >= quota.max-keys:
        throw "STORAGE_QUOTA_EXCEEDED"
      old-bytes := existing ? (key.size + existing.size) : 0
      new-bytes := key.size + value.size
      if (used-bytes_ entries) - old-bytes + new-bytes > quota.max-bytes:
        throw "STORAGE_QUOTA_EXCEEDED"
      entries[key] = value.copy
      backing_.save namespace entries
      return null
    if index == SandboxStorageService.REMOVE-INDEX:
      if arguments is not string: throw "WRONG_OBJECT_TYPE"
      key := check-key_ (arguments as string) quota
      entries := entries-for_ namespace
      if entries.contains key:
        entries.remove key
        backing_.save namespace entries
      return null
    if index == SandboxStorageService.KEYS-INDEX:
      entries := entries-for_ namespace
      result := []
      entries.do --keys: result.add it
      return result
    if index == SandboxStorageService.STATS-INDEX:
      entries := entries-for_ namespace
      return [used-bytes_ entries, quota.max-bytes, entries.size, quota.max-keys]
    if index == SandboxStorageService.CLEAR-INDEX:
      entries := entries-for_ namespace
      if not entries.is-empty:
        entries.clear
        backing_.save namespace entries
      return null
    throw "INVALID_ARGUMENT"

  static check-key_ key/string quota/StorageQuota -> string:
    if key.is-empty or key.size > quota.max-key-bytes: throw "INVALID_ARGUMENT"
    return key
