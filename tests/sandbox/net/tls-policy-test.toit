// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
The provider's policy and the clients' roots for TLS, in both variants (the
  host side of the device test, opentoit-sandbox-artifacts/net-device-tls):
- the host list applies to TLS as to plain TCP: a destination it doesn't
  name is refused (NETWORK_DENIED) before anything is connected (the
  servers see no connection), a name it doesn't list before it is resolved;
- "all" allows TLS to every destination, and the certificate is still
  verified for the name;
- a server certificate that doesn't chain to a root the client brought is
  rejected (TLS_FAILED), one that chains to it (a CA's root, not the
  server's own certificate) is accepted;
- a client that brings no roots gets TLS_NO_ROOTS, before anything is
  connected;
- isolation: while another sandbox holds the right root in the provider (the
  roots are stored once for all clients), a sandbox without it can't use
  it: not with all its roots (it has none: TLS_NO_ROOTS), not with the other
  sandbox's root ids (INVALID_ARGUMENT), not with a wrong root of its own
  (TLS_FAILED); bringing the root itself works;
- a TLS connection is refused (NETWORK_QUOTA_EXCEEDED) while the system has
  less free memory than the profile's TLS minimum, while plain TCP still
  works (the provider sees a fake free-memory figure).
*/

import expect show *
import monitor
import net
import net.sandbox
import net.sandbox-http
import net.tcp
import net.x509
import tls
import .net-util
import .test-certificate
import ....services.sandbox-network.provider show run-sandbox-network

TLS-LOW-MEMORY-ROLE ::= "tls-low-memory-provider"

main args:
  if args is Map and args["role"] == TLS-LOW-MEMORY-ROLE:
    // Above the small profile's minimum for connections (20 KB), below its
    // minimum for TLS (32 KB).
    run-sandbox-network --network=args["network"] --profile="small"
        --settings={"heap": 0, "open-first": false}
        --free-memory=:: 25 * 1024
    return
  run-test args --roles={
    "list": :: | arguments/Map |
      allowed := arguments["allowed"]
      other := arguments["other"]
      network := sandbox.open
      network.add-root-certificate TEST-CERTIFICATE
      // Plain and TLS alike: the port the list doesn't name.
      expect-equals "NETWORK_DENIED" (catch: network.tcp-connect "127.0.0.1" other)
      expect-equals "NETWORK_DENIED" (catch: network.with-tls.tcp-connect "127.0.0.1" other)
      expect-equals "NETWORK_DENIED" (catch: network.with-tls.tcp-connect "localhost" other)
      // A name the list doesn't have isn't resolved.
      expect-equals "NETWORK_DENIED" (catch: network.with-tls.tcp-connect "tls-denied.example.com" 443)
      client := sandbox-http.open
      client.add-root-certificate TEST-CERTIFICATE
      expect-equals "NETWORK_DENIED" (catch: client.get "https://localhost:$other/small")
      expect-equals "NETWORK_DENIED" (catch: client.get "https://tls-denied.example.com/")
      // The allowed destination.
      echo network.with-tls "localhost" allowed
      response := client.get "https://localhost:$arguments["https"]/small"
      expect-equals "hello" response.body.read-all.to-string
      response.close,

    "all": :: | arguments/Map |
      network := sandbox.open
      network.add-root-certificate TEST-CERTIFICATE
      echo network.with-tls "localhost" arguments["allowed"]
      echo network.with-tls "localhost" arguments["other"]
      // Still verified for the name.
      expect-equals "TLS_FAILED" (catch: network.with-tls.tcp-connect "127.0.0.1" arguments["other"])
      client := sandbox-http.open
      client.add-root-certificate TEST-CERTIFICATE
      response := client.get "https://localhost:$arguments["https"]/small"
      expect-equals "hello" response.body.read-all.to-string
      response.close,

    "chain": :: | arguments/Map |
      ca-port := arguments["ca"]
      network := sandbox.open
      network.add-root-certificate TEST-CERTIFICATE
      expect-equals "TLS_FAILED" (catch: network.with-tls.tcp-connect "localhost" ca-port)
      ca := network.add-root-certificate CA-ROOT-CERTIFICATE
      echo (network.with-tls --roots=[ca]) "localhost" ca-port
      // The CA's root doesn't make the self-signed server trusted.
      expect-equals "TLS_FAILED" (catch: (network.with-tls --roots=[ca]).tcp-connect "localhost" arguments["allowed"])
      other := sandbox.open
      other.add-root-certificate OTHER-CERTIFICATE
      expect-equals "TLS_FAILED" (catch: other.with-tls.tcp-connect "localhost" ca-port),

    "no-roots": :: | arguments/Map |
      network := sandbox.open
      expect-equals "TLS_NO_ROOTS" (catch: network.with-tls.tcp-connect "localhost" arguments["allowed"])
      client := sandbox-http.open
      expect-equals "TLS_NO_ROOTS" (catch: client.get "https://localhost:$arguments["https"]/small")
      // Plain TCP doesn't need roots.
      echo network "127.0.0.1" arguments["plain"],

    "holder": :: | arguments/Map |
      network := sandbox.open
      id := network.add-root-certificate TEST-CERTIFICATE
      expect-equals 1 id
      echo network.with-tls "localhost" arguments["allowed"]
      // Holds the root (and the session) until the driver stops it.
      while true: sleep --ms=100,

    "intruder": :: | arguments/Map |
      allowed := arguments["allowed"]
      network := sandbox.open
      expect-equals "TLS_NO_ROOTS" (catch: network.with-tls.tcp-connect "localhost" allowed)
      // The holder's root has id 1 in the holder's session, not in this one.
      expect-equals "INVALID_ARGUMENT" (catch: (network.with-tls --roots=[1]).tcp-connect "localhost" allowed)
      client := sandbox-http.open
      expect-equals "TLS_NO_ROOTS" (catch: client.get "https://localhost:$arguments["https"]/small")
      expect-equals "INVALID_ARGUMENT" (catch: client.request "GET" "https://localhost:$arguments["https"]/small" --roots=[1])
      wrong := network.add-root-certificate OTHER-CERTIFICATE
      expect-equals "TLS_FAILED" (catch: network.with-tls.tcp-connect "localhost" allowed)
      expect-equals "INVALID_ARGUMENT" (catch: (network.with-tls --roots=[wrong + 1]).tcp-connect "localhost" allowed)
      // Bringing the root itself works (stored once, used for this client's
      // own connection).
      network.add-root-certificate TEST-CERTIFICATE
      echo network.with-tls "localhost" allowed,

    "tls-low-memory": :: | arguments/Map |
      network := sandbox.open
      network.add-root-certificate TEST-CERTIFICATE
      expect-equals "NETWORK_QUOTA_EXCEEDED" (catch: network.with-tls.tcp-connect "localhost" arguments["allowed"])
      client := sandbox-http.open
      client.add-root-certificate TEST-CERTIFICATE
      expect-equals "NETWORK_QUOTA_EXCEEDED" (catch: client.get "https://localhost:$arguments["https"]/small")
      // Plain TCP is still allowed.
      echo network "127.0.0.1" arguments["plain"],
  }:
    self-signed := TlsEchoServer (tls.Certificate (x509.Certificate.parse TEST-CERTIFICATE) TEST-KEY)
    other := TlsEchoServer (tls.Certificate (x509.Certificate.parse TEST-CERTIFICATE) TEST-KEY)
    ca-signed := TlsEchoServer (tls.Certificate (x509.Certificate.parse CA-SIGNED-CERTIFICATE) CA-SIGNED-KEY)
    https := HttpServer --certificate=(tls.Certificate (x509.Certificate.parse TEST-CERTIFICATE) TEST-KEY)
    plain := EchoServer
    ports := {
      "allowed": self-signed.port,
      "other": other.port,
      "ca": ca-signed.port,
      "https": https.port,
      "plain": plain.port,
    }
    list := []
    [self-signed.port, ca-signed.port, https.port, plain.port].do: | port |
      list.add "localhost:$port"
      list.add "127.0.0.1:$port"

    expect-sandbox "list" ports --network=list
    // Nothing reached the server of the port the list doesn't name.
    expect-equals 0 other.accepted
    expect-sandbox "all" ports --network="all"
    expect-equals 2 other.accepted
    expect-sandbox "chain" ports --network=list
    accepted := self-signed.accepted + https.requests
    expect-sandbox "no-roots" ports --network=list
    // Nothing was connected for the TLS attempts without roots.
    expect-equals accepted self-signed.accepted + https.requests

    echoed := self-signed.echoed
    holder := start-sandbox "holder" ports --network=list
    with-timeout --ms=10_000:
      while self-signed.echoed == echoed: sleep --ms=20
    expect-sandbox "intruder" ports --network=list
    holder.stop

    // The provider with a fake free-memory figure.
    stop-provider
    provider := start-provider --network=list --role=TLS-LOW-MEMORY-ROLE
    expect-equals 0 (run-sandbox "tls-low-memory" ports)
    provider.stop

    self-signed.close
    other.close
    ca-signed.close
    https.close
    plain.close

/** Sends a line over a socket of $network to $host:$port and expects it back. */
echo network/sandbox.SandboxNetwork host/string port/int -> none:
  socket := network.tcp-connect host port
  socket.out.write "ping"
  expect-equals "ping" socket.in.read.to-string
  socket.close

/** A TLS echo server on the loopback interface that counts its connections. */
class TlsEchoServer:
  network_/net.Client
  socket_/tcp.ServerSocket
  port/int
  accepted/int := 0  // TCP connections accepted.
  echoed/int := 0    // Connections that completed a handshake and echoed.
  task_/Task? := null

  constructor certificate/tls.Certificate:
    network_ = net.open
    socket_ = network_.tcp-listen 0
    port = socket_.local-address.port
    task_ = task::
      catch:
        while true:
          client := socket_.accept
          if not client: continue
          accepted++
          task::
            catch:
              secure := tls.Socket.server client --certificate=certificate
              secure.handshake
              echoed++
              while data := secure.in.read: secure.out.write data
              secure.out.close
            client.close

  close -> none:
    task_.cancel
    socket_.close
    network_.close
