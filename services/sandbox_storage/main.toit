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
Installable trusted provider container for $SandboxStorageService
  (experimental).
*/

import encoding.json
import encoding.tison
import system.assets
import system.storage
import system.api.sandbox-storage show *

import .storage-service

main arguments:
  config := arguments is Map ? arguments : ((asset_ "storage") or {:})
  if config is not Map: config = {:}
  scheme := config.get "scheme" --if-absent=: "flash"
  path := config.get "path" --if-absent=: "sandbox-storage"
  quota := StorageQuota
      --max-bytes=(config.get "max-bytes" --if-absent=: default-max-bytes)
      --max-keys=(config.get "max-keys" --if-absent=: DEFAULT-MAX-KEYS)
      --max-key-bytes=(config.get "max-key-bytes" --if-absent=: DEFAULT-MAX-KEY-BYTES)
      --max-value-bytes=(config.get "max-value-bytes" --if-absent=: DEFAULT-MAX-VALUE-BYTES)
  backing/StorageBacking := scheme == "memory"
      ? MemoryStorageBacking
      : BucketStorageBacking (storage.Bucket.open --scheme=scheme --path=path)
  limits := StorageLimits
      --max-total-bytes=(config.get "max-total-bytes" --if-absent=: DEFAULT-MAX-TOTAL-BYTES)
      --max-namespaces=(config.get "max-namespaces" --if-absent=: DEFAULT-MAX-NAMESPACES)
      --write-bytes-per-hour=(config.get "write-bytes-per-hour" --if-absent=: DEFAULT-WRITE-BYTES-PER-HOUR)
      --namespace-write-bytes-per-hour=(config.get "namespace-write-bytes-per-hour"
          --if-absent=: DEFAULT-NAMESPACE-WRITE-BYTES-PER-HOUR)
      --write-burst-bytes=(config.get "write-burst-bytes" --if-absent=: DEFAULT-WRITE-BURST-BYTES)
      --cache-bytes=(config.get "cache-bytes" --if-absent=: DEFAULT-CACHE-BYTES)
  provider := SandboxStorageProvider --backing=backing --default-quota=quota --limits=limits
  provider.install
  while true: sleep --ms=1_000_000

asset_ name/string -> any:
  catch:
    value := assets.decode.get name
    if value is not ByteArray: return value
    tison-value := null
    exception := catch: tison-value = tison.decode value
    if not exception: return tison-value
    return json.decode value
  return null
