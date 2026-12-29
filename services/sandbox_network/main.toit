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
The sandbox network provider (experimental): an installable program that
  offers the sandbox socket and HTTP services (system.api.sandbox-network)
  to sandboxed containers. It is not part of the firmware: install it, as a
  trusted container, only on devices that run sandboxes that need the
  network.

Its network policy applies to every sandboxed client whose image has no
  policy of its own (the connection limit is per client container, the
  rates and budgets per image): "all", "public", a list of rules
  (`["api.example.com:443"]`), or a map of rules and limits (`{"allow":
  [...], "bytes-per-day": 1000000}`; see `network-policy-list` in the
  system.api.sandbox-network library). Without a policy it allows
  nothing. The policy comes from the container's arguments, a map with the
  key "network" (and optionally "services": ["socket"] or ["http"], and
  "policies": a map from image ids, see `ContainerIdentity` in the
  system.containers library, to policies of their own), or,
  for a container installed in the firmware envelope (which starts without
  arguments), from its asset "network" (JSON):

```
toit compile --snapshot -o sandbox-network.snapshot services/sandbox_network/main.toit
echo '"public"' > network.json
toit tool assets -e sandbox-network.assets create
toit tool assets -e sandbox-network.assets add --format=tison network network.json
toit tool firmware -e firmware.envelope container install \
    --assets=sandbox-network.assets sandbox-network sandbox-network.snapshot
```

or from a trusted program, with a heap quota:

```
containers.start provider-image-id {"network": "public"} --quotas={"heap": 128 * 1024}
```

Sandboxes then use it when they may use its services:
  `containers.start id --untrusted --services="all"` (or the two service
  uuids, `SandboxSocketService.SELECTOR` and `SandboxHttpService.SELECTOR`).

The provider's own bounds come from a profile (see `Profile` in core.toit):
  "small" (2 connections in total, 1 KB chunks, one read buffer per
  connection, new connections refused below 20 KB of free system memory,
  new TLS connections below 32 KB, a heap quota of 24 KB on itself, the
  network opened before the services are offered) on devices with less
  than 192 KB free at its start, such as a classic ESP32; "normal" (8
  connections, 4 KB chunks, two read buffers, refused below 32 KB, TLS
  below 48 KB, no heap quota) otherwise. Both close the network after 30 s
  without connections. The key "profile" of the arguments ("small" or
  "normal") chooses one, and the keys "max-connections", "chunk-size",
  "read-buffers", "min-free", "tls-min-free", "idle-close-ms", "heap" (the
  heap quota, 0 for none) and "open-first" change single values. An
  envelope container takes them from its asset "provider" (a map, TISON or
  JSON, like the asset "network").

TLS runs in the provider, with the roots the client brings (see roots.toit):
  on a classic ESP32 a handshake takes about 25 KB for less than a second
  (mbedTLS and its record buffers outside the provider's heap, and the
  provider's heap), a session afterwards about 8 KB more than a plain
  connection (opentoit-sandbox-artifacts/net-device-tls).
*/

import encoding.json
import encoding.tison
import system.assets

import .provider

SETTINGS-KEYS_ ::= ["max-connections", "chunk-size", "read-buffers", "min-free", "tls-min-free",
    "idle-close-ms", "heap", "open-first"]

main arguments:
  config := arguments is Map ? arguments : ((asset_ "provider") or {:})
  if config is not Map: config = {:}
  network := config.get "network" --if-absent=: asset_ "network"
  raw-policies := config.get "policies" --if-absent=: asset_ "policies"
  policies/Map? := null
  if raw-policies is Map:
    policies = {:}
    // Keyed by image id (a group id names another container after a
    // reboot); the core refuses any other key.
    (raw-policies as Map).do: | key value |
      policies[key] = value
  raw-roots := config.get "default-roots" --if-absent=: asset_ "default-roots"
  default-roots/List := raw-roots is List ? (raw-roots as List) : []
  services := config.get "services" --if-absent=: ["socket", "http"]
  settings := {:}
  SETTINGS-KEYS_.do: | key | config.get key --if-present=: settings[key] = it
  run-sandbox-network --network=network
      --policies=policies
      --default-roots=default-roots
      --socket=(services.contains "socket")
      --http=(services.contains "http")
      --profile=(config.get "profile")
      --settings=settings

// The value of the container's asset $name, if any.
asset_ name/string -> any:
  catch:
    value := assets.decode.get name
    if value is not ByteArray: return value
    // `toit tool assets add --format=tison` (the documented install) stores
    // TISON; a JSON file added with `--format=binary` stores the JSON text.
    tison-value := null
    exception := catch: tison-value = tison.decode value
    if not exception: return tison-value
    return json.decode value
  return null
