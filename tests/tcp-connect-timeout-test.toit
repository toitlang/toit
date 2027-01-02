// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Tests that a TCP connect that times out closes its socket.

import expect show *
import host.directory
import net
import net.modules.tcp as tcp-module
import system

main:
  // The test counts the open sockets in /proc.
  if system.platform != system.PLATFORM-LINUX: return

  network := net.open
  // Nobody accepts the connections of this server. Once its backlog is full, the
  // kernel ignores new connections, and connecting takes until the timeout.
  server := tcp-module.TcpServerSocket network 1
  server.listen "127.0.0.1" 0
  port := server.local-address.port

  connected := []
  timeouts := 0
  while timeouts < 5:
    before := count-sockets
    exception := catch:
      with-timeout --ms=200:
        connected.add (network.tcp-connect "127.0.0.1" port)
    if exception:
      expect-equals DEADLINE-EXCEEDED-ERROR exception
      timeouts++
      // Another thread closes the file descriptor. Don't poll for that: the
      // allocations could trigger a GC, whose finalizers hide a leak.
      sleep --ms=100
      expect-equals before count-sockets
    else:
      expect connected.size < 100

  connected.do: it.close
  server.close
  network.close

count-sockets -> int:
  result := 0
  stream := directory.DirectoryStream "/proc/self/fd"
  while stream.next: result++
  stream.close
  return result
