// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
The limits of the sandbox storage provider (services/sandbox_storage) for
  all namespaces together. Its backing is a flash partition that every
  bucket of the device shares (on a classic ESP32 the 64 KB NVS partition,
  trusted buckets included), so a per-namespace quota alone let sandboxes:
  - fill it: one namespace per image, with no bound on their sum, and never
    deleted, not even when the image was uninstalled;
  - wear it out: every change rewrites the namespace, without a rate limit;
  - grow the provider's memory: every namespace ever used stayed in RAM;
  - see a value the flash never got: a change was made in RAM before it was
    written, and stayed after the write failed.

Calls the provider's handler directly, with identities, installed images,
  a clock and a backing of the test.
*/

import expect show *
import system.containers show ContainerIdentity
import system.api.sandbox-storage show SandboxStorageService DEFAULT-MAX-BYTES
import uuid
import system
import system.storage
import ...services.sandbox_storage.storage_service show *

GET ::= SandboxStorageService.GET-INDEX
SET ::= SandboxStorageService.SET-INDEX
REMOVE ::= SandboxStorageService.REMOVE-INDEX
CLEAR ::= SandboxStorageService.CLEAR-INDEX

identity name/string --stamp/int=0 -> ContainerIdentity:
  return ContainerIdentity
      --id=(uuid.Uuid.uuid5 "sandbox-storage-limits-test" name)
      --stamp=(ByteArray 16: stamp)

/** A backing that fails every write while $failing is set. */
class FlakyBacking extends MemoryStorageBacking:
  failing := false
  writes := 0
  written-bytes := 0
  save name/string record/ByteArray? -> none:
    if failing: throw "FLASH_WRITE_FAILED"
    writes++
    if record: written-bytes += record.size
    super name record

class Setup:
  backing := FlakyBacking
  identities := {:}  // Map<int, ContainerIdentity>, by group id.
  installed := {}    // Ids (strings) of the installed images.
  now := 0
  provider/SandboxStorageProvider? := null

  constructor --limits/StorageLimits --quota/StorageQuota=(StorageQuota):
    provider = create limits quota

  create limits/StorageLimits quota/StorageQuota -> SandboxStorageProvider:
    return SandboxStorageProvider
        --backing=backing
        --default-quota=quota
        --limits=limits
        --identity-lookup=(:: | gid | identities.get gid)
        --installed-lookup=(:: installed)
        --clock=(:: now)

  /** Registers the container $gid of the installed image $name. */
  add gid/int name/string --stamp/int=0 -> none:
    id := identity name --stamp=stamp
    identities[gid] = id
    installed.add id.stringify

  call gid/int index/int arguments/any -> any:
    return provider.handle index arguments --gid=gid --client=0

main:
  test-device-cap
  test-namespace-count
  test-write-rate
  test-uninstalled-deleted
  test-other-installation
  test-cache-bounded
  test-failed-write
  test-write-burst-per-start
  test-memory-on-small-devices
  test-legacy-records-removed
  print "sandbox-storage-limits-test OK"

/** All namespaces together are bounded, not only each one. */
test-device-cap:
  setup := Setup --limits=(StorageLimits --max-total-bytes=3000)
      --quota=(StorageQuota --max-bytes=2000 --max-value-bytes=2000)
  setup.add 1 "a"
  setup.add 2 "b"
  setup.call 1 SET ["k", ByteArray 1500]
  // A second namespace of the same size would pass its own quota.
  expect-throw "STORAGE_QUOTA_EXCEEDED": setup.call 2 SET ["k", ByteArray 1500]
  setup.call 2 SET ["k", ByteArray 1000]
  expect setup.provider.total-bytes <= 3000
  // Freeing space in one lets the other grow.
  setup.call 1 CLEAR null
  setup.call 2 SET ["k", ByteArray 1900]

test-namespace-count:
  setup := Setup --limits=(StorageLimits --max-namespaces=2)
  setup.add 1 "a"
  setup.add 2 "b"
  setup.add 3 "c"
  setup.call 1 SET ["k", #[1]]
  setup.call 2 SET ["k", #[2]]
  expect-throw "STORAGE_QUOTA_EXCEEDED": setup.call 3 SET ["k", #[3]]
  // Reading creates nothing.
  expect-null (setup.call 3 GET "k")
  expect-equals 2 setup.provider.namespaces.size

/** Flash writes are bounded per hour, per namespace and for the device. */
test-write-rate:
  setup := Setup --limits=(StorageLimits --write-bytes-per-hour=4000 --namespace-write-bytes-per-hour=2500)
  setup.add 1 "a"
  setup.add 2 "b"
  writes := 0
  exception := catch:
    1000.repeat:
      setup.call 1 SET ["k", ByteArray 100]
      writes++
  expect-equals "STORAGE_RATE_EXCEEDED" exception
  expect 10 < writes < 25
  // The device budget has 4000 - 2500 left for the other namespace.
  other := 0
  exception = catch:
    1000.repeat:
      setup.call 2 SET ["k", ByteArray 100]
      other++
  expect-equals "STORAGE_RATE_EXCEEDED" exception
  expect 5 < other < writes
  // After an hour the budgets are full again.
  setup.now += 3_600_000_000
  setup.call 1 SET ["k", ByteArray 100]
  setup.call 2 SET ["k", ByteArray 100]
  // A failed write is not retried for free: the value stays.
  expect-equals 100 (setup.call 1 GET "k").size

/** The namespace of an uninstalled image is deleted. */
test-uninstalled-deleted:
  setup := Setup --limits=(StorageLimits --max-total-bytes=3000)
      --quota=(StorageQuota --max-bytes=2000 --max-value-bytes=2000)
  setup.add 1 "a"
  setup.add 2 "b"
  setup.call 1 SET ["k", ByteArray 1500]
  setup.call 2 SET ["k", ByteArray 1000]
  // "a" is uninstalled: the next write that needs the space deletes it.
  setup.installed.remove (identity "a").stringify
  setup.call 2 SET ["k", ByteArray 1900]
  expect-equals [(identity "b").stringify] setup.provider.namespaces
  expect-not (setup.backing.names.contains (identity "a").stringify)
  // A new provider (a reboot) deletes namespaces of uninstalled images at
  // its first request.
  setup.add 3 "c"
  setup.call 3 SET ["k", #[3]]
  setup.installed.remove (identity "b").stringify
  setup.provider = setup.create StorageLimits StorageQuota
  expect-null (setup.call 3 GET "nothing")
  expect-equals [(identity "c").stringify] setup.provider.namespaces
  expect-not (setup.backing.names.contains (identity "b").stringify)

/** Another installation of an image with the same id gets nothing. */
test-other-installation:
  setup := Setup --limits=StorageLimits
  setup.add 1 "a" --stamp=1
  setup.call 1 SET ["token", "secret".to-byte-array]
  // "a" is uninstalled and an image with its id installed: another stamp.
  setup.add 2 "a" --stamp=2
  expect-null (setup.call 2 GET "token")
  // Also after a reboot (not from the cache).
  setup.provider = setup.create StorageLimits StorageQuota
  expect-null (setup.call 2 GET "token")
  setup.call 1 SET ["token", "secret".to-byte-array]
  setup.provider = setup.create StorageLimits StorageQuota
  expect-null (setup.call 2 GET "token")

/** The provider keeps a bounded number of bytes of entries in RAM. */
test-cache-bounded:
  limits := StorageLimits
      --cache-bytes=1000
      --max-namespaces=40
      --max-total-bytes=100_000
      --write-burst-bytes=64 * 1024
  setup := Setup --limits=limits
  30.repeat:
    setup.add it "app-$it"
    setup.call it SET ["k", ByteArray 300]
    expect setup.provider.cached-bytes <= 1000
  // Every namespace is still there.
  30.repeat:
    expect-equals 300 (setup.call it GET "k").size
    expect setup.provider.cached-bytes <= 1000

/** A change whose write fails is not seen afterwards. */
test-failed-write:
  setup := Setup --limits=StorageLimits
  setup.add 1 "a"
  setup.call 1 SET ["k", #[1]]
  setup.backing.failing = true
  expect-throw "FLASH_WRITE_FAILED": setup.call 1 SET ["k", #[2]]
  expect-throw "FLASH_WRITE_FAILED": setup.call 1 SET ["new", #[3]]
  expect-throw "FLASH_WRITE_FAILED": setup.call 1 REMOVE "k"
  expect-equals #[1] (setup.call 1 GET "k")
  expect-null (setup.call 1 GET "new")
  setup.backing.failing = false
  setup.call 1 SET ["k", #[4]]
  expect-equals #[4] (setup.call 1 GET "k")

/**
The write budgets start with a small burst when the provider starts, not
  full: they started with an hour's worth (64 KB for the device) at every
  boot, so a device that rebooted often wrote 64 KB per boot. Now a boot
  adds at most the burst (DEFAULT-WRITE-BURST-BYTES, 6 KB) to what the
  hourly rate allows; checked against 8 KB of records written here.
*/
test-write-burst-per-start:
  setup := Setup --limits=StorageLimits
  setup.add 1 "a"
  10.repeat: | boot |
    // A reboot: a new provider on the same flash.
    setup.provider = setup.create StorageLimits (StorageQuota)
    before := setup.backing.written-bytes
    exception := catch:
      100.repeat:
        setup.call 1 SET ["k$(it % 8)", ByteArray 400]
    expect-equals "STORAGE_RATE_EXCEEDED" exception
    written := setup.backing.written-bytes - before
    print "boot $boot: $written bytes written"
    expect written <= 8 * 1024
  // The budget refills over time: the hourly rate after an hour.
  setup.now += 3_600_000_000
  setup.call 1 SET ["k0", ByteArray 400]

/**
The provider's memory on a classic ESP32: a change of a namespace holds its
  entries, the encoded record and the message to the system process. The
  record was encoded twice (by the provider and again by the bucket), and
  the default namespace quota (16 KB) made that about 58-74 KB at the peak
  on a device with about 82 KB free. Now the record is encoded once (the
  bucket stores the provider's encoding as it is) and the default quota on
  a classic ESP32 is 4 KB.
*/
test-memory-on-small-devices:
  // Every small device (a classic ESP32, an EC618: FreeRTOS; Zephyr) gets
  // 4 KB; an EC618 got the hosts' 16 KB.
  expect-equals 4 * 1024 (default-max-bytes --platform=system.PLATFORM-FREERTOS)
  expect-equals 4 * 1024 (default-max-bytes --platform=system.PLATFORM-ZEPHYR)
  expect-equals DEFAULT-MAX-BYTES (default-max-bytes --platform=system.PLATFORM-LINUX)
  expect-equals DEFAULT-MAX-BYTES (default-max-bytes --platform=system.PLATFORM-MACOS)
  expect-equals DEFAULT-MAX-BYTES (default-max-bytes --platform=system.PLATFORM-WINDOWS)
  bucket := storage.Bucket.open --ram "sandbox-storage-limits-test"
  setup := Setup --limits=StorageLimits
  setup.add 1 "a"
  provider := SandboxStorageProvider
      --backing=(BucketStorageBacking bucket)
      --default-quota=StorageQuota
      --limits=StorageLimits
      --identity-lookup=(:: | gid | setup.identities.get gid)
      --installed-lookup=(:: setup.installed)
  provider.handle SET ["k", #[1, 2]] --gid=1 --client=0
  // The bucket holds the namespace's record, not an encoding of it.
  stored := bucket.get "ns/$((setup.identities[1] as ContainerIdentity).stringify)"
  expect stored is List
  expect-equals #[1, 2] (provider.handle GET "k" --gid=1 --client=0)
  bucket.close

/**
The first version of the provider named namespaces by group id ("gid-N");
  its records stayed in the bucket, outside the limits, and nothing read or
  removed them. The provider removes "gid-0" to "gid-255" once.
*/
test-legacy-records-removed:
  setup := Setup --limits=StorageLimits
  setup.backing.save "gid-0" (ByteArray 3000)
  setup.backing.save "gid-3" (ByteArray 3000)
  setup.backing.save "gid-255" (ByteArray 3000)
  setup.add 1 "a"
  setup.call 1 SET ["k", #[1]]
  expect-null (setup.backing.load "gid-0")
  expect-null (setup.backing.load "gid-3")
  expect-null (setup.backing.load "gid-255")
  // Once: a later start doesn't probe again.
  writes := setup.backing.writes
  setup.provider = setup.create StorageLimits StorageQuota
  setup.call 1 GET "k"
  expect-equals writes setup.backing.writes
