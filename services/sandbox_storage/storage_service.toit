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
  new id and starts with an empty namespace; so does a reinstall of the
  image at another offset (another stamp).

Limits:
- Per namespace ($StorageQuota): bytes (keys and values), keys, key size,
  value size.
- For all namespaces together ($StorageLimits): bytes, the number of
  namespaces, and the bytes written to flash per hour (the wear bound; also
  per namespace; the budgets start with a small burst at every start of the
  provider, so a reboot adds at most that burst). The flash partition is
  shared with every other bucket of the device, trusted ones included.
- The namespaces of images that are no longer installed are deleted when
  the provider starts and when a limit is reached.
- The provider keeps at most $StorageLimits.cache-bytes of entries in RAM
  and handles one request at a time, so its memory is the cache plus one
  namespace being changed: its entries, the value of the request, the
  encoded record and the message that carries it to the system process
  (the bucket stores the record as it is, without encoding it again):
  about three times the namespace quota plus a value, about 16 KB with
  the small devices' default quota of 4 KB ($default-max-bytes), about
  52 KB with 16 KB (the hosts' default). The system process holds one more copy of the record
  while it writes it. The provider has no heap quota of its own unless
  its launcher gives it one (`containers.start --quotas`); a provider
  started at boot has none.

Every change rewrites the namespace's record (one flash bucket entry).
*/

import encoding.tison
import monitor
import system
import system.containers show ContainerIdentity ContainerIdentityCache images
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
The default $StorageQuota.max-bytes on the given $platform (see
  `system.platform`): $SMALL-DEVICE-MAX-BYTES on a small device (FreeRTOS:
  every ESP32 and the EC618; Zephyr), $DEFAULT-MAX-BYTES on a host.

A small device's free heap (on a classic ESP32 without PSRAM about 82 KB
  with the system and a few containers, on an EC618 less) must hold the
  provider's copy of a namespace while it is changed (about three times
  the namespace) and the system process's copy of its record. A device
  with more memory (an ESP32 with PSRAM) may configure more ("max-bytes").
*/
default-max-bytes --platform/string=system.platform -> int:
  if platform == system.PLATFORM-FREERTOS or platform == system.PLATFORM-ZEPHYR:
    return SMALL-DEVICE-MAX-BYTES
  return DEFAULT-MAX-BYTES

/** The default namespace quota on a small device (see $default-max-bytes). */
SMALL-DEVICE-MAX-BYTES ::= 4 * 1024

/** Default device-wide byte limit of all namespaces together. */
DEFAULT-MAX-TOTAL-BYTES ::= 24 * 1024
/** Default maximum number of namespaces. */
DEFAULT-MAX-NAMESPACES ::= 16
/** Default bytes written to flash per hour, all namespaces together. */
DEFAULT-WRITE-BYTES-PER-HOUR ::= 64 * 1024
/** Default bytes written to flash per hour by one namespace. */
DEFAULT-NAMESPACE-WRITE-BYTES-PER-HOUR ::= 32 * 1024
/**
Default bytes the write budgets hold when the provider starts (the device's
  and each namespace's, at most their hourly rate): enough for one record
  of a full namespace with the small devices' default quota.
*/
DEFAULT-WRITE-BURST-BYTES ::= 6 * 1024
/** Default bytes of entries kept in RAM. */
DEFAULT-CACHE-BYTES ::= 4 * 1024
/** Bytes counted for every namespace on top of its keys and values. */
NAMESPACE-OVERHEAD ::= 64

/**
The limits of the provider for all namespaces together.

The write budgets are token buckets: they hold at most the bytes of one
  hour, start with $write-burst-bytes when the provider starts (not full:
  a device that reboots often would get a full hour's worth at every boot)
  and refill continuously. A change is charged the size of the record it
  writes (and of the index when a namespace is created or deleted).

With the defaults the provider writes at most 64 KB per hour of uptime
  plus 6 KB per start of the provider (per boot). The NVS partition of a
  classic ESP32 (64 KB, 16 pages, about 100,000 erase cycles each) can take
  about 6 GB of writes, about 3 GB with NVS's own overhead and the other
  buckets' data: about 5 years at 64 KB per hour. A device that reboots
  every 30 s adds 720 KB per hour (about 5 months); one that reboots every
  5 s adds about 4 MB per hour (about a month).
*/
class StorageLimits:
  max-total-bytes/int
  max-namespaces/int
  write-bytes-per-hour/int
  namespace-write-bytes-per-hour/int
  write-burst-bytes/int
  cache-bytes/int

  constructor
      --.max-total-bytes/int=DEFAULT-MAX-TOTAL-BYTES
      --.max-namespaces/int=DEFAULT-MAX-NAMESPACES
      --.write-bytes-per-hour/int=DEFAULT-WRITE-BYTES-PER-HOUR
      --.namespace-write-bytes-per-hour/int=DEFAULT-NAMESPACE-WRITE-BYTES-PER-HOUR
      --.write-burst-bytes/int=DEFAULT-WRITE-BURST-BYTES
      --.cache-bytes/int=DEFAULT-CACHE-BYTES:
    if max-total-bytes < 0 or max-namespaces < 0 or write-bytes-per-hour < 0
        or namespace-write-bytes-per-hour < 0 or write-burst-bytes < 0 or cache-bytes < 0:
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

  // The bucket holds the records as they are (they are tison encodings):
  // the provider's encoding is the only one.
  load name/string -> ByteArray?:
    return bucket_.get-encoded "ns/$name"

  save name/string record/ByteArray? -> none:
    if record == null:
      bucket_.remove "ns/$name"
    else:
      bucket_.set-encoded "ns/$name" record

  close -> none:
    bucket_.close

/**
A namespace: the install stamp of the image that owns it and its entries
  (`Map<string, ByteArray>`).
*/
class Namespace_:
  stamp/ByteArray
  entries/Map
  bytes/int

  constructor .stamp .entries:
    bytes = used-bytes_ entries

  static used-bytes_ entries/Map -> int:
    total := 0
    entries.do: | k/string v/ByteArray |
      total += k.size + v.size
    return total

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

/** A token bucket of bytes per hour. */
class WriteBudget_:
  static US-PER-HOUR_ ::= 3_600_000_000

  capacity/int
  clock_/Lambda
  tokens_/int := 0
  last-us_/int := 0

  constructor .capacity .clock_ --initial/int:
    tokens_ = min capacity initial
    last-us_ = clock_.call

  available -> int:
    now := clock_.call
    if tokens_ >= capacity:
      last-us_ = now
      return tokens_
    added := (now - last-us_) * capacity / US-PER-HOUR_
    if added > 0:
      tokens_ = min capacity (tokens_ + added)
      last-us_ = now
    return tokens_

  is-full -> bool:
    return available >= capacity

  take bytes/int -> none:
    tokens_ -= bytes

class SandboxStorageProvider extends ServiceProvider implements ServiceHandler:
  // The backing name of the list of namespace names (never an image id).
  static INDEX-NAME_ ::= "index"
  // The backing name that records that the records of the first version
  // of the provider are removed (never an image id).
  static LEGACY-REMOVED-NAME_ ::= "legacy-removed"
  static LEGACY-GROUP-IDS_ ::= 256

  backing_/StorageBacking
  default-quota_/StorageQuota
  limits_/StorageLimits
  identities_/ContainerIdentityCache
  installed-lookup_/Lambda
  clock_/Lambda
  quotas_/Map ::= {:}

  mutex_ ::= monitor.Mutex
  loaded_/bool := false
  sizes_/Map ::= {:}         // Map<string, int>: the bytes of every stored namespace.
  cache_/Map ::= {:}         // Map<string, Namespace_>, least recently used first.
  cached-bytes_/int := 0
  budgets_/Map ::= {:}       // Map<string, WriteBudget_>, per namespace.
  device-budget_/WriteBudget_

  /**
  Creates the provider.

  The $identity-lookup maps a group id to the `ContainerIdentity` of its
    container, or null (default: the system process, through
    `containers.identity-of`). The $installed-lookup returns the ids
    (strings) of the installed images (default: `containers.images`). The
    $clock returns monotonic microseconds. Tests give their own.
  */
  constructor
      --backing/StorageBacking=(MemoryStorageBacking)
      --default-quota/StorageQuota=(StorageQuota)
      --limits/StorageLimits=(StorageLimits)
      --identity-lookup/Lambda?=null
      --installed-lookup/Lambda?=null
      --clock/Lambda?=null:
    backing_ = backing
    default-quota_ = default-quota
    limits_ = limits
    identities_ = ContainerIdentityCache --lookup=identity-lookup
    installed-lookup_ = installed-lookup or (:: images.map: it.id.stringify)
    clock_ = clock or (:: Time.monotonic-us)
    device-budget_ = WriteBudget_ limits.write-bytes-per-hour clock_ --initial=limits.write-burst-bytes
    super "system/sandbox-storage" --major=0 --minor=1
    provides SandboxStorageService.SELECTOR --handler=this

  accepts-untrusted-clients -> bool:
    return true

  /** Sets a custom $quota for the namespace of the image with the given $id. */
  set-quota id/string quota/StorageQuota -> none:
    quotas_[id] = quota

  quota-for_ ns/string -> StorageQuota:
    return quotas_.get ns --if-absent=: default-quota_

  /** The bytes of all namespaces together, as counted for $StorageLimits.max-total-bytes. */
  total-bytes -> int:
    total := 0
    sizes_.do --values: total += it + NAMESPACE-OVERHEAD
    return total

  /** The namespaces stored (names: image ids). */
  namespaces -> List:
    return sizes_.keys

  /** The bytes of namespace entries kept in RAM. */
  cached-bytes -> int:
    return cached-bytes_

  /**
  Loads the index and the sizes of the namespaces, and deletes those of
    images that are no longer installed. Called with the mutex held, at the
    first request.
  */
  ensure-loaded_ -> none:
    if loaded_: return
    remove-legacy-records_
    names := []
    catch:
      decoded := tison.decode (backing_.load INDEX-NAME_)
      if decoded is List: names = decoded.filter: it is string
    names.do: | ns/string |
      namespace := Namespace_.decode (backing_.load ns)
      if namespace: sizes_[ns] = namespace.bytes
    loaded_ = true
    collect-garbage_ --force-index=(names.size != sizes_.size)

  /**
  Removes the records of the provider's first version, which named the
    namespaces by group id ("gid-0" to "gid-$(LEGACY-GROUP-IDS_ - 1)": the
    group ids of a boot with that many containers), once: then it records
    that it did ($LEGACY-REMOVED-NAME_). They are outside the limits and
    nothing reads them. Probing a name that isn't stored writes nothing.
  */
  remove-legacy-records_ -> none:
    if backing_.load LEGACY-REMOVED-NAME_: return
    LEGACY-GROUP-IDS_.repeat: | gid |
      legacy := "gid-$gid"
      if backing_.load legacy: backing_.save legacy null
    backing_.save LEGACY-REMOVED-NAME_ #[1]

  /**
  Deletes the namespaces of images that are no longer installed. Not
    charged to any write budget: it takes an uninstall.
  */
  collect-garbage_ --force-index/bool=false -> none:
    installed := {}
    installed-lookup_.call.do: installed.add it
    stale := sizes_.keys.filter: not installed.contains it
    stale.do: | ns/string |
      backing_.save ns null
      sizes_.remove ns
      uncache_ ns
      budgets_.remove ns
    if force-index or not stale.is-empty: save-index_

  save-index_ -> none:
    backing_.save INDEX-NAME_ (sizes_.is-empty ? null : tison.encode sizes_.keys)

  index-record-size_ -> int:
    return (tison.encode sizes_.keys).size

  /**
  The namespace of $identity: the cached or stored one if it was written by
    the same installation of the image, otherwise a new empty one (a stored
    namespace of another installation with the same id is deleted).
  */
  namespace-for_ identity/ContainerIdentity -> Namespace_:
    ns := identity.stringify
    cached/Namespace_? := cache_.get ns
    if cached and cached.stamp == identity.stamp:
      // Most recently used last.
      cache_.remove ns
      cache_[ns] = cached
      return cached
    stored := sizes_.contains ns ? Namespace_.decode (backing_.load ns) : null
    if sizes_.contains ns and (not stored or stored.stamp != identity.stamp):
      // Another installation of an image with this id wrote it: it never
      // goes to this one.
      uncache_ ns
      backing_.save ns null
      sizes_.remove ns
      save-index_
      stored = null
    result := stored or (Namespace_ identity.stamp {:})
    remember_ ns result
    return result

  remember_ ns/string namespace/Namespace_ -> none:
    uncache_ ns
    if namespace.bytes > limits_.cache-bytes: return
    while cached-bytes_ + namespace.bytes > limits_.cache-bytes:
      uncache_ cache_.first
    cache_[ns] = namespace
    cached-bytes_ += namespace.bytes

  uncache_ ns/string -> none:
    old/Namespace_? := cache_.get ns
    if not old: return
    cache_.remove ns
    cached-bytes_ -= old.bytes

  budget-for_ ns/string -> WriteBudget_:
    budgets_.get ns --if-present=: return it
    if budgets_.size >= 2 * limits_.max-namespaces + 2:
      // A full budget can go: a new one starts with less (the burst).
      full := null
      budgets_.do: | key budget/WriteBudget_ |
        if not full and budget.is-full: full = key
      if full == null: throw "STORAGE_RATE_EXCEEDED"
      budgets_.remove full
    budget := WriteBudget_ limits_.namespace-write-bytes-per-hour clock_ --initial=limits_.write-burst-bytes
    budgets_[ns] = budget
    return budget

  /**
  Replaces the entries of the namespace of $identity by $entries: checks
    the limits, charges the write budgets, writes the record, and only then
    changes what the provider keeps in RAM (so a failed write leaves the
    cache as the flash is).
  */
  commit_ identity/ContainerIdentity entries/Map -> none:
    ns := identity.stringify
    old-size/int? := sizes_.get ns
    updated := Namespace_ identity.stamp entries
    creating := old-size == null and not entries.is-empty
    deleting := old-size != null and entries.is-empty
    if old-size == null and entries.is-empty: return
    record/ByteArray? := null
    if not entries.is-empty:
      if creating and sizes_.size >= limits_.max-namespaces:
        collect-garbage_
        if sizes_.size >= limits_.max-namespaces: throw "STORAGE_QUOTA_EXCEEDED"
      if (total-after_ ns updated.bytes) > limits_.max-total-bytes:
        collect-garbage_
        if (total-after_ ns updated.bytes) > limits_.max-total-bytes: throw "STORAGE_QUOTA_EXCEEDED"
      record = updated.encode
    charge := record ? record.size : NAMESPACE-OVERHEAD
    if creating or deleting: charge += index-record-size_ + ns.size + 4
    budget := budget-for_ ns
    if budget.available < charge or device-budget_.available < charge:
      throw "STORAGE_RATE_EXCEEDED"
    budget.take charge
    device-budget_.take charge
    if creating:
      // The index first: an index entry without a record is dropped at the
      // next start, a record without an index entry would never be.
      sizes_[ns] = 0
      exception := catch: save-index_
      if exception:
        sizes_.remove ns
        throw exception
    backing_.save ns record
    if deleting:
      sizes_.remove ns
      uncache_ ns
      save-index_
      return
    sizes_[ns] = updated.bytes
    remember_ ns updated

  total-after_ ns/string bytes/int -> int:
    old-size/int? := sizes_.get ns
    return total-bytes - (old-size == null ? 0 : old-size + NAMESPACE-OVERHEAD) + bytes + NAMESPACE-OVERHEAD

  handle index/int arguments/any --gid/int --client/int -> any:
    identity := identities_.get gid
    quota := quota-for_ identity.stringify
    mutex_.do:
      ensure-loaded_
      return handle_ index arguments identity quota
    unreachable

  handle_ index/int arguments/any identity/ContainerIdentity quota/StorageQuota -> any:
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
      entries := (namespace-for_ identity).entries
      existing/ByteArray? := entries.get key
      if existing == null and entries.size >= quota.max-keys:
        throw "STORAGE_QUOTA_EXCEEDED"
      old-bytes := existing ? (key.size + existing.size) : 0
      new-bytes := key.size + value.size
      if (Namespace_.used-bytes_ entries) - old-bytes + new-bytes > quota.max-bytes:
        throw "STORAGE_QUOTA_EXCEEDED"
      updated := entries.copy
      updated[key] = value.copy
      commit_ identity updated
      return null
    if index == SandboxStorageService.REMOVE-INDEX:
      if arguments is not string: throw "WRONG_OBJECT_TYPE"
      key := check-key_ (arguments as string) quota
      entries := (namespace-for_ identity).entries
      if entries.contains key:
        updated := entries.copy
        updated.remove key
        commit_ identity updated
      return null
    if index == SandboxStorageService.KEYS-INDEX:
      result := []
      (namespace-for_ identity).entries.do --keys: result.add it
      return result
    if index == SandboxStorageService.STATS-INDEX:
      namespace := namespace-for_ identity
      return [namespace.bytes, quota.max-bytes, namespace.entries.size, quota.max-keys]
    if index == SandboxStorageService.CLEAR-INDEX:
      if not (namespace-for_ identity).entries.is-empty:
        commit_ identity {:}
      return null
    throw "INVALID_ARGUMENT"

  static check-key_ key/string quota/StorageQuota -> string:
    if key.is-empty or key.size > quota.max-key-bytes: throw "INVALID_ARGUMENT"
    return key
