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

import net
import system.api.sandbox-network show network-policy-list

import .core
import .http-service
import .socket-service

/**
Installs the sandbox network services (variant S with $socket, variant H
  with $http) in this process and serves them until the process ends.

The $network policy applies to every client: "all", "public", a list of
  rules, or a map of rules and limits (see `network-policy-list` in the
  system.api.sandbox-network library); null allows nothing. The limits are
  kept per client container.

The $profile ("small", "normal", or null for the default: small when the
  system has less than $Profile.SMALL-DEVICE-FREE bytes free at the start)
  sets the provider's own bounds, and $settings change single values of it
  (see $Profile.with-settings).

The process must run as a trusted container: it uses the network itself
  (sockets, DNS, TLS). Tests give a fake network ($open-network) and free
  memory ($free-memory).
*/
run-sandbox-network --network/any
    --policies/Map?=null
    --policy-lookup/Lambda?=null
    --default-roots/List=[]
    --socket/bool=true --http/bool=true
    --profile/any=null
    --settings/Map?=null
    --open-network/Lambda=(:: net.open)
    --free-memory/Lambda=(:: system-free-memory)
    -> none:
  selected := Profile.select profile --free=free-memory.call
  if settings: selected = selected.with-settings settings
  if selected.heap > 0: set-max-heap-size_ selected.heap
  catch: print_ "[sandbox network: profile $selected]"
  converted-policies/Map? := null
  if policies:
    converted-policies = {:}
    policies.do: | gid p |
      converted-policies[gid] = p == null ? null : network-policy-list p
  core := SandboxNetworkCore
      --policy=(network == null ? null : network-policy-list network)
      --policies=converted-policies
      --policy-lookup=policy-lookup
      --default-roots=default-roots
      --profile=selected
      --open-network=open-network
      --free-memory=free-memory
  if selected.open-first: open-first_ core
  if socket: (SandboxSocketServiceProvider core).install
  if http: (SandboxHttpServiceProvider core).install
  // The providers serve requests in tasks of their own; keep the process.
  while true: sleep --ms=1_000_000

/**
Opens the network before the services are offered (trying for at most
  $OPEN-FIRST-MS; otherwise the first connection opens it), and lets it
  close if no connection comes.
*/
open-first_ core/SandboxNetworkCore -> none:
  deadline := Time.monotonic-us + OPEN-FIRST-MS * 1000
  while Time.monotonic-us < deadline:
    exception := catch: core.network
    if not exception: break
    sleep --ms=2_000
  core.schedule-idle-close

OPEN-FIRST-MS ::= 30_000
