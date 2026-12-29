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

Isolates the key-value store of each container by the identity of its image
  (see `ContainerIdentity` in the system.containers library): the provider
  learns the group id of every request from the VM (the `--gid` of a service
  call, which the sender can't choose) and asks the system process for the
  image of that group. A group id is a per-boot counter in load order, so it
  can't key data that outlives the boot: after a reboot with another set of
  containers, it names another container.

A namespace is named by the image id and records the install stamp of the
  image that wrote it. A container of an image with the same id but another
  stamp (the image was uninstalled and an image with its id installed in its
  place) finds the namespace deleted, not the old data. Every container of
  the same installed image shares the namespace; it survives restarts of the
  containers and reboots. An update of an application is a new image with a
  new id and starts with an empty namespace.

Enforces per-namespace byte, value-size, key-size, and key-count quotas.
*/

import encoding.tison
import system.containers show ContainerIdentity ContainerIdentityCache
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

/**
Persistence backend storing one record (a byte array) per name.
*/
interface StorageBacking:
  /** The record stored under $name, or null. */
  load name/string -> ByteArray?
  /** Stores $record under $name; removes the name if $record is null. */
  save name/string record/ByteArray? -> none

/** In-memory backing store (survives container restarts within the provider's lifetime). */
class MemoryStorageBacking implements StorageBacking:
  records_/Map ::= {:}

  load name/string -> ByteArray?:
    record := records_.get name
    return record and (record as ByteArray).copy

  save name/string record/ByteArray? -> none:
    if record == null:
      records_.remove name
    else:
      records_[name] = record.copy

  /** The names stored (for tests). */
  names -> List:
    return records_.keys

/** `system.storage.Bucket`-backed store (survives container restarts and device reboots). */
class BucketStorageBacking implements StorageBacking:
  bucket_/storage.Bucket

  constructor .bucket_:

  load name/string -> ByteArray?:
    raw := bucket_.get "ns/$name"
    return raw is ByteArray ? raw : null

  save name/string record/ByteArray? -> none:
    if record == null:
      bucket_.remove "ns/$name"
    else:
      bucket_["ns/$name"] = record

  close -> none:
    bucket_.close

/**
A namespace: the install stamp of the image that owns it and its entries
  (`Map<string, ByteArray>`).
*/
class Namespace_:
  stamp/ByteArray
  entries/Map

  constructor .stamp .entries:

  static decode record/ByteArray? -> Namespace_?:
    if record == null: return null
    decoded := null
    exception := catch: decoded = tison.decode record
    if exception or decoded is not List or decoded.size != 2: return null
    stamp := decoded[0]
    raw := decoded[1]
    if stamp is not ByteArray or raw is not Map: return null
    entries := {:}
    (raw as Map).do: | k v |
      if k is string and v is ByteArray: entries[k] = v
    return Namespace_ stamp entries

  encode -> ByteArray:
    return tison.encode [stamp, entries]

class SandboxStorageProvider extends ServiceProvider implements ServiceHandler:
  backing_/StorageBacking
  default-quota_/StorageQuota
  identities_/ContainerIdentityCache
  quotas_/Map ::= {:}
  cache_/Map ::= {:}  // Map<string, Namespace_>

  /**
  Creates the provider.

  The $identity-lookup maps a group id to the `ContainerIdentity` of its
    container, or null (default: the system process, through
    `containers.identity-of`). Tests give one of their own.
  */
  constructor
      --backing/StorageBacking=(MemoryStorageBacking)
      --default-quota/StorageQuota=(StorageQuota)
      --identity-lookup/Lambda?=null:
    backing_ = backing
    default-quota_ = default-quota
    identities_ = ContainerIdentityCache --lookup=identity-lookup
    super "system/sandbox-storage" --major=0 --minor=1
    provides SandboxStorageService.SELECTOR --handler=this

  accepts-untrusted-clients -> bool:
    return true

  /** Sets a custom $quota for the namespace of the image with the given $id. */
  set-quota id/string quota/StorageQuota -> none:
    quotas_[id] = quota

  quota-for_ name/string -> StorageQuota:
    return quotas_.get name --if-absent=: default-quota_

  /**
  The namespace of $identity: the cached or stored one if it was written by
    the same installation of the image, otherwise a new empty one (a stored
    namespace of another installation with the same id is deleted).
  */
  namespace-for_ identity/ContainerIdentity -> Namespace_:
    ns := identity.stringify
    cached/Namespace_? := cache_.get ns
    if cached and cached.stamp == identity.stamp: return cached
    stored := Namespace_.decode (backing_.load ns)
    if stored and stored.stamp != identity.stamp:
      // Another installation of an image with this id wrote it: it never
      // goes to this one.
      backing_.save ns null
      stored = null
    result := stored or (Namespace_ identity.stamp {:})
    cache_[ns] = result
    return result

  save_ name/string namespace/Namespace_ -> none:
    backing_.save name (namespace.entries.is-empty ? null : namespace.encode)

  static used-bytes_ entries/Map -> int:
    total := 0
    entries.do: | k/string v/ByteArray |
      total += k.size + v.size
    return total

  handle index/int arguments/any --gid/int --client/int -> any:
    identity := identities_.get gid
    ns := identity.stringify
    quota := quota-for_ ns
    if index == SandboxStorageService.GET-INDEX:
      if arguments is not string: throw "WRONG_OBJECT_TYPE"
      key := check-key_ (arguments as string) quota
      value := (namespace-for_ identity).entries.get key
      return value ? (value as ByteArray).copy : null
    if index == SandboxStorageService.SET-INDEX:
      if arguments is not List or arguments.size != 2: throw "WRONG_OBJECT_TYPE"
      if arguments[0] is not string or arguments[1] is not ByteArray: throw "WRONG_OBJECT_TYPE"
      key := check-key_ (arguments[0] as string) quota
      value/ByteArray := arguments[1]
      if value.size > quota.max-value-bytes: throw "STORAGE_QUOTA_EXCEEDED"
      namespace := namespace-for_ identity
      entries := namespace.entries
      existing/ByteArray? := entries.get key
      if existing == null and entries.size >= quota.max-keys:
        throw "STORAGE_QUOTA_EXCEEDED"
      old-bytes := existing ? (key.size + existing.size) : 0
      new-bytes := key.size + value.size
      if (used-bytes_ entries) - old-bytes + new-bytes > quota.max-bytes:
        throw "STORAGE_QUOTA_EXCEEDED"
      entries[key] = value.copy
      save_ ns namespace
      return null
    if index == SandboxStorageService.REMOVE-INDEX:
      if arguments is not string: throw "WRONG_OBJECT_TYPE"
      key := check-key_ (arguments as string) quota
      namespace := namespace-for_ identity
      if namespace.entries.contains key:
        namespace.entries.remove key
        save_ ns namespace
      return null
    if index == SandboxStorageService.KEYS-INDEX:
      result := []
      (namespace-for_ identity).entries.do --keys: result.add it
      return result
    if index == SandboxStorageService.STATS-INDEX:
      entries := (namespace-for_ identity).entries
      return [used-bytes_ entries, quota.max-bytes, entries.size, quota.max-keys]
    if index == SandboxStorageService.CLEAR-INDEX:
      namespace := namespace-for_ identity
      if not namespace.entries.is-empty:
        namespace.entries.clear
        save_ ns namespace
      return null
    throw "INVALID_ARGUMENT"

  static check-key_ key/string quota/StorageQuota -> string:
    if key.is-empty or key.size > quota.max-key-bytes: throw "INVALID_ARGUMENT"
    return key
