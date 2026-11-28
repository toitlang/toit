// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
The device smoke test's client loop on the host, for memory measurements
  (opentoit-sandbox-artifacts/net-device-fixes).

Usage: soak.toit MODE N [key=value...]
  MODE: S (a hand-written HTTP/1.0 GET over variant S, read until the end),
    H (variant H, the body read with read-all), HS (variant H, the body
    read in chunks).
  N: the requests to make in total (over all runs of the client).
  body=BYTES: the size of the response body (default 16384).
  quota=BYTES: the sandbox's heap quota (default 131072, the device's).
  profile=small|normal: the provider's profile (default: the provider's
    own choice).
  provider-heap=BYTES: the provider's heap quota (default 4 MB).
  sample-ms=MS: how often the driver samples the heaps (default 2000).
Run it with the device's memory levels on a simulated system heap, for
  example (a 32-bit host build with 4 KB pages):

  toit.run -Xsandbox_heap_floor=16384 -Xsandbox_system_heap=49152 soak.toit S 10000

The driver restarts the client when it ends before N requests (as the
  device test's controller does) and prints the heaps of the client and the
  provider after a collection, and the provider's open connections.
*/

import net
import net.sandbox
import net.sandbox-http
import system
import system.containers
import system.api.sandbox-network show SandboxNetworkClient SandboxSocketService SandboxStream
import ..net-util
import ...sandbox show provider-ids
import .....services.sandbox-network.provider show run-sandbox-network

main args:
  if args is Map:
    if args["role"] == PROVIDER-ROLE:
      run-sandbox-network --network=args["network"] --profile=args["profile"] --settings=args["settings"]
      return
    run-client args
    return
  mode := args[0]
  total := int.parse args[1]
  options := {:}
  args[2..].do: | arg/string |
    eq := arg.index-of "="
    options[arg[..eq]] = arg[eq + 1..]
  body := int.parse (options.get "body" --if-absent=: "16384")
  quota := int.parse (options.get "quota" --if-absent=: "131072")
  sample-ms := int.parse (options.get "sample-ms" --if-absent=: "2000")
  measure := options.contains "measure"
  provider-heap := int.parse (options.get "provider-heap" --if-absent=: "4000000")
  profile := options.get "profile"
  // set.KEY=VALUE: a setting of the provider (see Profile.with-settings).
  settings := {:}
  options.do: | key/string value/string |
    if key.starts-with "set.":
      settings[key[4..]] = value == "true" or value == "false" ? value == "true" : int.parse value

  server := HttpServer
  port := server.port
  provider := containers.start containers.current
      {"role": PROVIDER-ROLE, "network": "all", "profile": profile, "settings": settings}
      --quotas={"heap": provider-heap}
  wait-for-provider
  provider-pid := (provider-ids SOCKET-SERVICE)[0]
  stats-client := SandboxNetworkClient SandboxSocketService.SELECTOR
  stats-client.open

  done := 0
  runs := 0
  exits := {:}
  client-max-live := 0
  client-max-reserved := 0
  provider-max-live := 0
  provider-max-connections := 0
  start := Time.monotonic-us
  while done < total and runs < (measure ? 1 : 50):
    runs++
    container := containers.start containers.current
        {"role": "client", "mode": mode, "n": total - done, "port": port, "body": body, "measure": measure}
        --untrusted=(not measure)
        --services="all"
        --quotas=(measure ? null : {"heap": quota})
    pid := find-pid container.gid
    sampler := task --background::
      while true:
        sleep --ms=sample-ms
        c := pid ? system.process-stats --gc container.gid pid : null
        p := system.process-stats --gc provider.gid provider-pid
        s := stats-client.stats
        connections := s[s.size - 1]
        if c:
          client-max-live = max client-max-live c[system.STATS-INDEX-ALLOCATED-MEMORY]
          client-max-reserved = max client-max-reserved c[system.STATS-INDEX-RESERVED-MEMORY]
        if p: provider-max-live = max provider-max-live p[system.STATS-INDEX-ALLOCATED-MEMORY]
        provider-max-connections = max provider-max-connections connections
        print "SAMPLE t=$((Time.monotonic-us - start) / 1_000_000) run=$runs server-requests=$server.requests client-live=$(c ? c[system.STATS-INDEX-ALLOCATED-MEMORY] : "-") client-reserved=$(c ? c[system.STATS-INDEX-RESERVED-MEMORY] : "-") provider-live=$(p ? p[system.STATS-INDEX-ALLOCATED-MEMORY] : "-") provider-reserved=$(p ? p[system.STATS-INDEX-RESERVED-MEMORY] : "-") connections=$connections"
    code := container.wait
    sampler.cancel
    exits["$code"] = (exits.get "$code" --if-absent=: 0) + 1
    // The server counts every request that reached it; failed requests of
    // a run count as not done.
    done = server.requests
    print "RUN $runs exit=$code server-requests=$server.requests"
    if code != 0: sleep --ms=200
  elapsed := (Time.monotonic-us - start) / 1_000
  s := stats-client.stats
  print "SUMMARY mode=$mode requests=$server.requests runs=$runs exits=$exits ms=$elapsed client-max-live=$client-max-live client-max-reserved=$client-max-reserved provider-max-live=$provider-max-live provider-max-connections=$provider-max-connections connections-at-end=$s[s.size - 1]"
  stats-client.close
  server.close
  provider.stop

// The process of the container with the group id $gid.
find-pid gid/int -> int?:
  10.repeat:
    2000.repeat: | pid |
      if system.process-stats gid pid: return pid
    sleep --ms=10
  return null

run-client args/Map -> none:
  mode := args["mode"]
  n := args["n"]
  port := args["port"]
  body := args["body"]
  host := "127.0.0.1"
  errors := {:}
  fetch/Lambda := ?
  if mode == "S":
    network := sandbox.open --timeout=(Duration --s=5)
    fetch = ::
      socket := network.tcp-connect host port
      try:
        socket.out.write "GET /big?n=$body HTTP/1.0\r\nHost: $host\r\n\r\n"
        socket.out.close
        total := 0
        while chunk := socket.in.read: total += chunk.size
        if total < body: throw "short response $total"
      finally:
        socket.close
  else:
    client := sandbox-http.open --timeout=(Duration --s=5)
    fetch = ::
      response := client.get "http://$host:$port/big?n=$body"
      try:
        size := 0
        if mode == "HS":
          while chunk := response.body.read: size += chunk.size
        else:
          size = response.body.read-all.size
        if size != body: throw "wrong size $size"
      finally:
        response.close
  measure := args.get "measure"
  if measure:
    // Trusted: the heap after a collection at rest and the bytes allocated
    // per request.
    fetch.call
    idle := (system.process-stats --gc)[system.STATS-INDEX-ALLOCATED-MEMORY]
    before := (system.process-stats)[system.STATS-INDEX-BYTES-ALLOCATED-IN-OBJECT-HEAP]
    10.repeat: fetch.call
    per-request := ((system.process-stats)[system.STATS-INDEX-BYTES-ALLOCATED-IN-OBJECT-HEAP] - before) / 10
    print "MEASURE mode=$mode idle-live=$idle allocated-per-request=$per-request calls=$SandboxNetworkClient.calls notifications=$SandboxStream.notifications"
    // Leak check: the heap after a collection after more requests.
    3.repeat: | round |
      (n / 3).repeat: fetch.call
      live := (system.process-stats --gc)[system.STATS-INDEX-ALLOCATED-MEMORY]
      print "MEASURE after $((round + 1) * (n / 3)) more requests: idle-live=$live"
    return
  ok := 0
  n.repeat: | i |
    exception := catch: fetch.call
    if exception:
      key := "$exception"
      if key == "NETWORK_QUOTA_EXCEEDED" and not errors.contains key:
        catch: print "CLIENT first NETWORK_QUOTA_EXCEEDED at $i: retried=$SandboxStream.retried deferred=$SandboxStream.deferred-closes last-close-error=$SandboxStream.last-close-error"
      errors[key] = (errors.get key --if-absent=: 0) + 1
      // As the device test's client.
      catch: sleep --ms=200
    else:
      ok++
    if (i + 1) % 1000 == 0: catch: print "CLIENT $(i + 1) ok=$ok errors=$errors"
  print "CLIENT done ok=$ok errors=$errors retried=$SandboxStream.retried deferred-closes=$SandboxStream.deferred-closes lost-closes=$SandboxStream.lost-closes last-close-error=$SandboxStream.last-close-error"
