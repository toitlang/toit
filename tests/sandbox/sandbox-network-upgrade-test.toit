// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

/**
Tests the T3.2 sandbox network upgrades without external packages or real
  network sockets:
  1. Per-image destination policies (static map + dynamic set-policy /
     clear-policy), keyed by image id, not by group id.
  2. Shared firmware default roots fallback (with pin filtering and
     backwards-compatible TLS_NO_ROOTS when empty).
  3. HTTP/1.1 keep-alive connection pooling across sequential requests
     (tcp-connect count == 1 for 3 keep-alive requests, new connection on
     Connection: close, per-gid isolation, stale keep-alive retry, and
     quota eviction of idle pooled sockets).
  4. net.Interface conformance of net.sandbox.SandboxNetwork.
*/

import crypto.sha256
import encoding.hex
import expect show *
import io
import monitor
import net
import net.sandbox
import net.sandbox-http
import net.tcp
import net.udp
import system.containers show ContainerIdentity
import uuid
import system.api.sandbox-network show network-policy-list SandboxHttpService SandboxSocketService
import ...services.sandbox_network.core show SandboxNetworkCore Profile
import ...services.sandbox_network.http_service show SandboxHttpServiceProvider
import ...services.sandbox_network.socket_service show SandboxSocketServiceProvider

// Minimal in-process bidirectional byte pipe for FakeTcpSocket.
class BytePipe_:
  chunks_/List := []
  closed_/bool := false
  signal_ ::= monitor.Signal

  write data/ByteArray -> none:
    if closed_: throw "CLOSED"
    if data.is-empty: return
    chunks_.add data.copy
    signal_.raise

  close -> none:
    closed_ = true
    signal_.raise

  read --max-size/int?=null -> ByteArray?:
    signal_.wait: not chunks_.is-empty or closed_
    if chunks_.is-empty: return null
    chunk/ByteArray := chunks_[0]
    if max-size != null and chunk.size > max-size:
      chunks_[0] = chunk[max-size..]
      return chunk[..max-size]
    chunks_.remove --at=0
    return chunk

class PipeSocket_ extends Object with io.CloseableInMixin io.CloseableOutMixin implements tcp.Socket:
  rx_/BytePipe_
  tx_/BytePipe_
  peer-address/net.SocketAddress
  closed/bool := false

  constructor .rx_ .tx_ .peer-address:

  local-address -> net.SocketAddress:
    return net.SocketAddress (net.IpAddress #[127, 0, 0, 1]) 12345

  no-delay -> bool:
    return true

  no-delay= value/bool -> none:

  mtu -> int:
    return 1500

  read -> ByteArray?:
    return read_

  read_ -> ByteArray?:
    return rx_.read

  write data/io.Data from/int=0 to/int=data.byte-size -> int:
    return try-write_ data from to

  try-write_ data/io.Data from/int to/int -> int:
    if closed: throw "CLOSED"
    bytes := ByteArray (to - from)
    data.write-to-byte-array bytes --at=0 from to
    tx_.write bytes
    return bytes.size

  close-write -> none:
    out.close

  close-writer_ -> none:
    tx_.close

  close-reader_ -> none:
    rx_.close

  close -> none:
    closed = true
    rx_.close
    tx_.close
    mark-reader-closed_
    mark-writer-closed_

class PipeReader_ extends io.Reader:
  pipe_/BytePipe_
  constructor .pipe_:
  read_ -> ByteArray?:
    return pipe_.read

// Fake net.Interface that serves deterministic HTTP/1.1 responses in-process
// and counts TCP connections opened.
class FakeHttpNetwork_ implements net.Interface:
  connect-count/int := 0
  request-count/int := 0
  close-after-next/bool := false
  fail-next-idle/bool := false
  last-server-c2s_/BytePipe_? := null
  last-server-s2c_/BytePipe_? := null
  closed_/bool := false

  name -> string: return "fake"
  address -> net.IpAddress: return net.IpAddress #[127, 0, 0, 1]
  is-closed -> bool: return closed_
  on-closed lambda/Lambda? -> none:
  udp-open --port/int?=null -> udp.Socket: throw "UNSUPPORTED"
  tcp-listen port/int -> tcp.ServerSocket: throw "UNSUPPORTED"
  close -> none: closed_ = true

  resolve host/string -> List:
    // Map test hosts to routable public IPv4 addresses (RFC 5737 is non-public).
    if host == "api-a.example.test": return [net.IpAddress #[93, 184, 216, 34]]
    if host == "api-b.example.test": return [net.IpAddress #[93, 184, 216, 35]]
    if host == "shared.example.test": return [net.IpAddress #[93, 184, 216, 36]]
    return [net.IpAddress #[93, 184, 216, 37]]

  tcp-connect host/string port/int -> tcp.Socket:
    return tcp-connect (net.SocketAddress (resolve host)[0] port)

  tcp-connect address/net.SocketAddress -> tcp.Socket:
    connect-count++
    conn-id := connect-count
    c2s := BytePipe_
    s2c := BytePipe_
    last-server-c2s_ = c2s
    last-server-s2c_ = s2c
    client-socket := PipeSocket_ s2c c2s address
    task --background:: serve-http_ conn-id c2s s2c
    return client-socket

  drop-last-idle -> none:
    if last-server-s2c_: last-server-s2c_.close
    if last-server-c2s_: last-server-c2s_.close

  serve-http_ conn-id/int c2s/BytePipe_ s2c/BytePipe_ -> none:
    reader := PipeReader_ c2s
    catch:
      try:
        while true:
          // Read request head until \r\n\r\n.
          idx := reader.index-of '\n'
          if idx < 0: return
          req-line := (reader.read-bytes idx + 1).to-string.trim --right
          parts := req-line.split " "
          path := parts.size >= 2 ? parts[1] : "/"
          content-length := 0
          while true:
            hidx := reader.index-of '\n'
            if hidx < 0: return
            hline := (reader.read-bytes hidx + 1).to-string.trim --right
            if hline.is-empty: break
            if hline.to-ascii-lower.starts-with "content-length:":
              content-length = int.parse hline[15..].trim
          if content-length > 0:
            reader.read-bytes content-length
          request-count++
          body := "conn=$conn-id req=$request-count path=$path"
          should-close := close-after-next or path == "/close"
          close-after-next = false
          conn-hdr := should-close ? "Connection: close\r\n" : "Connection: keep-alive\r\n"
          resp := "HTTP/1.1 200 OK\r\n$conn-hdr" + "Content-Length: $body.size\r\n\r\n$body"
          s2c.write resp.to-byte-array
          if should-close:
            s2c.close
            return
      finally:
        c2s.close
        s2c.close

// The identity of a fake image $name.
image-identity name/string -> ContainerIdentity:
  return ContainerIdentity --id=(uuid.Uuid.uuid5 "sandbox-network-upgrade-test" name) --stamp=(ByteArray 16)

image-id name/string -> string:
  return (image-identity name).stringify

// Group ids 101, 102 and 103 run the images "a", "b" and "c"; 104 runs "a"
// too (a restarted container); others run "z".
fake-identities_ := :: | gid/int |
  if gid == 101 or gid == 104: image-identity "a"
  else if gid == 102: image-identity "b"
  else if gid == 103: image-identity "c"
  else: image-identity "z"

test-per-gid-policies -> none:
  fake := FakeHttpNetwork_
  // Policies are keyed by image id; group ids are refused.
  expect-throw "INVALID_ARGUMENT":
    SandboxNetworkCore --policy=null --policies={101: null} --identity-lookup=fake-identities_
  core := SandboxNetworkCore
      --policy=(network-policy-list ["shared.example.test:80"])
      --policies={
        image-id "a": network-policy-list ["api-a.example.test:80"],
        image-id "b": network-policy-list ["api-b.example.test:80"],
        image-id "c": null,
      }
      --identity-lookup=fake-identities_
      --open-network=(:: fake)
      --free-memory=(:: 1024 * 1024)

  g101 := core.grant 101
  expect (g101.allows "api-a.example.test" 80 --path="/v1")
  expect-not (g101.allows "api-b.example.test" 80 --path="/v1")
  expect-not (g101.allows "shared.example.test" 80 --path="/v1")

  g102 := core.grant 102
  expect (g102.allows "api-b.example.test" 80 --path="/v1")
  expect-not (g102.allows "api-a.example.test" 80 --path="/v1")

  // Explicit null override denies everything even though default allows shared.
  expect-throw "NETWORK_DENIED": core.grant 103

  // A restarted container (a new gid) of image "a" gets its policy, with a
  // connection limit of its own and the image's rates and budgets.
  g104 := core.grant 104
  expect (g104.allows "api-a.example.test" 80 --path="/v1")
  expect-not (identical g101 g104)
  expect-identical g101.budget g104.budget
  expect-not (identical g101.budget g102.budget)

  // Unlisted image falls back to default policy.
  g999 := core.grant 999
  expect (g999.allows "shared.example.test" 80 --path="/v1")
  expect-not (g999.allows "api-a.example.test" 80 --path="/v1")

  // Dynamic set-policy / clear-policy updates cached grants immediately.
  core.set-policy (image-id "a") (network-policy-list ["api-b.example.test:80"])
  g101-updated := core.grant 101
  expect (g101-updated.allows "api-b.example.test" 80 --path="/v1")
  expect-not (g101-updated.allows "api-a.example.test" 80 --path="/v1")

  core.clear-policy (image-id "a")
  g101-cleared := core.grant 101
  expect (g101-cleared.allows "shared.example.test" 80 --path="/v1")
  expect-not (g101-cleared.allows "api-b.example.test" 80 --path="/v1")

test-default-roots -> none:
  fake-der-1 := #[0x30, 0x82, 0x01, 0x01, 0x11, 0x22, 0x33, 0x44]
  fake-der-2 := #[0x30, 0x82, 0x01, 0x01, 0x55, 0x66, 0x77, 0x88]
  pin-1 := hex.encode (sha256.sha256 fake-der-1)

  // Default (no firmware default roots): backwards-compatible TLS_NO_ROOTS.
  core-empty := SandboxNetworkCore
      --policy=(network-policy-list ["api-a.example.test:443"])
      --identity-lookup=fake-identities_
      --free-memory=(:: 1024 * 1024)
  g-empty := core-empty.grant 1
  expect-throw "TLS_NO_ROOTS":
    core-empty.tls-roots 1 null g-empty "api-a.example.test" 443 --path="/"

  // With shared firmware default roots: fallback works and respects pins.
  core-shared := SandboxNetworkCore
      --policy=(network-policy-list {
        "allow": ["api-a.example.test:443#$pin-1", "api-b.example.test:443"],
      })
      --default-roots=[fake-der-1, fake-der-2]
      --identity-lookup=fake-identities_
      --free-memory=(:: 1024 * 1024)
  g-shared := core-shared.grant 1
  // Unpinned destination gets both firmware roots.
  roots-b := core-shared.tls-roots 1 null g-shared "api-b.example.test" 443 --path="/"
  expect-equals 2 roots-b.size
  // Pinned destination filters firmware roots to the pinned one only.
  roots-a := core-shared.tls-roots 1 null g-shared "api-a.example.test" 443 --path="/"
  expect-equals 1 roots-a.size
  expect-equals fake-der-1 roots-a[0].der
  // If client explicitly registers its own root, client roots take precedence.
  id := (core-shared.roots-of 1).add fake-der-2.size 0 fake-der-2
  roots-client := core-shared.tls-roots 1 null g-shared "api-b.example.test" 443 --path="/"
  expect-equals 1 roots-client.size
  expect-equals fake-der-2 roots-client[0].der
  // Explicit id selection works as before.
  roots-id := core-shared.tls-roots 1 [id] g-shared "api-b.example.test" 443 --path="/"
  expect-equals 1 roots-id.size
  expect-equals fake-der-2 roots-id[0].der

test-http-keep-alive-and-net-interface -> none:
  fake := FakeHttpNetwork_
  core := SandboxNetworkCore
      --policy=(network-policy-list {
        "allow": ["api-a.example.test:80", "api-b.example.test:80"],
        "connections": 2,
      })
      --profile=(Profile.NORMAL.with --max-connections=2 --min-free=0 --tls-min-free=0 --idle-close-ms=0)
      --open-network=(:: fake)
      --free-memory=(:: 1024 * 1024)
  http-provider := SandboxHttpServiceProvider core
  socket-provider := SandboxSocketServiceProvider core
  http-provider.install
  socket-provider.install
  try:
    // 1. Verify SandboxNetwork implements net.Interface.
    sn := sandbox.open --timeout=(Duration --s=2)
    try:
      expect (sn is net.Interface)
      iface/net.Interface := sn
      expect-equals "sandbox" iface.name
      expect-equals "0.0.0.0" iface.address.stringify
      expect-not iface.is-closed
      expect-throw "UNSUPPORTED": iface.resolve "api-a.example.test"
      expect-throw "UNSUPPORTED": iface.udp-open
      expect-throw "UNSUPPORTED": iface.tcp-listen 8080
      closed-notified := false
      iface.on-closed (:: closed-notified = true)
      iface.close
      expect iface.is-closed
      expect closed-notified
    finally:
      sn.close

    // 2. HTTP/1.1 keep-alive connection reuse across 3 sequential requests.
    client := sandbox-http.open --timeout=(Duration --s=2)
    try:
      r1 := client.get "http://api-a.example.test/one"
      b1 := r1.body.read-all.to-string
      r1.close
      expect-equals 200 r1.status-code
      expect-equals "conn=1 req=1 path=/one" b1
      expect-equals 1 fake.connect-count

      r2 := client.get "http://api-a.example.test/two"
      b2 := r2.body.read-all.to-string
      r2.close
      expect-equals 200 r2.status-code
      expect-equals "conn=1 req=2 path=/two" b2
      // Still 1 TCP connection!
      expect-equals 1 fake.connect-count

      r3 := client.get "http://api-a.example.test/three"
      b3 := r3.body.read-all.to-string
      r3.close
      expect-equals 200 r3.status-code
      expect-equals "conn=1 req=3 path=/three" b3
      expect-equals 1 fake.connect-count

      // 3. Server sends Connection: close -> not pooled, next request opens conn=2.
      r4 := client.get "http://api-a.example.test/close"
      b4 := r4.body.read-all.to-string
      r4.close
      expect-equals "conn=1 req=4 path=/close" b4
      expect-equals 1 fake.connect-count

      r5 := client.get "http://api-a.example.test/after-close"
      b5 := r5.body.read-all.to-string
      r5.close
      expect-equals "conn=2 req=5 path=/after-close" b5
      expect-equals 2 fake.connect-count

      // 4. Stale pooled keep-alive socket (peer closes while idle) retries
      //    transparently on GET and opens conn=3.
      fake.drop-last-idle
      r6 := client.get "http://api-a.example.test/after-stale"
      b6 := r6.body.read-all.to-string
      r6.close
      expect-equals "conn=3 req=6 path=/after-stale" b6
      expect-equals 3 fake.connect-count

      // 5. Opening connections to a second host evicts idle pooled sockets
      //    when max-connections (2) would otherwise be exceeded.
      r7 := client.get "http://api-b.example.test/b1"
      b7 := r7.body.read-all.to-string
      r7.close
      expect-equals "conn=4 req=7 path=/b1" b7

      // Pool now holds 2 idle connections (api-a + api-b), at max-connections=2.
      // Opening a third distinct host/port via a fresh socket must evict an
      // idle pooled socket instead of throwing NETWORK_QUOTA_EXCEEDED!
      r8 := client.get "http://api-b.example.test/close"
      b8 := r8.body.read-all.to-string
      r8.close
      expect-equals "conn=4 req=8 path=/close" b8
    finally:
      client.close
  finally:
    http-provider.uninstall
    socket-provider.uninstall

main:
  test-per-gid-policies
  test-default-roots
  test-http-keep-alive-and-net-interface
  print "sandbox network upgrade ok"
