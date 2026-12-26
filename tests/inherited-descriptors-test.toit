// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.directory
import host.pipe
import net
import system

// Subprocesses must not inherit the sockets and directories of the program.
// Otherwise a port stays in use, and peers don't notice that a connection was
// closed, until the subprocess ends.

main:
  if system.platform == system.PLATFORM-WINDOWS: return

  network := net.open
  test-sockets network
  network.close
  if system.platform == system.PLATFORM-LINUX: test-descriptors

test-sockets network/net.Client:
  server := network.tcp-listen 0
  port := server.local-address.port
  client := network.tcp-connect "127.0.0.1" port
  accepted := server.accept
  udp := network.udp-open
  udp-port := udp.local-address.port

  process := pipe.fork "sleep" ["sleep", "60"]
  try:
    accepted.close
    with-timeout --ms=10_000: expect-null client.in.read
    client.close

    server.close
    server = retry: network.tcp-listen port
    server.close

    udp.close
    udp = retry: network.udp-open --port=udp-port
    udp.close
  finally:
    process.kill --hard
    process.wait

/** The descriptors are closed asynchronously, so the port might not be free yet. */
retry [block]:
  100.repeat:
    catch: return block.call
    sleep --ms=50
  return block.call

test-descriptors:
  directory.chdir "/"
  stream := directory.DirectoryStream "/"
  network := net.open
  server := network.tcp-listen 0
  udp := network.udp-open
  targets := pipe.backticks "sh" "-c" "for f in /proc/self/fd/*; do readlink \$f; done; true"
  stream.close
  server.close
  udp.close
  network.close
  // The program itself might have been started with other descriptors.
  before := pipe.backticks "sh" "-c" "for f in /proc/self/fd/*; do readlink \$f; done; true"
  expect-equals
      count_ before
      count_ targets

count_ output/string -> int:
  return (output.split "\n").size
