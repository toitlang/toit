// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import http
import net

import ...tools.pkg.git.git

/**
Tests that the capabilities of a git server are only used for that server.
*/

packet-line str/string -> string:
  return "$(%04x str.size + 4)$str"

with-server network/net.Client capabilities/List [block]:
  socket := network.tcp-listen 0
  server := http.Server
  server-task := task --background::
    server.listen socket:: | request/http.RequestIncoming writer/http.ResponseWriter |
      writer.out.write (packet-line "version 2\n")
      capabilities.do: writer.out.write (packet-line "$it\n")
      writer.out.write "0000"
      writer.close
  try:
    block.call "http://localhost:$socket.local-address.port/repo"
  finally:
    server-task.cancel
    socket.close

main:
  network := net.open
  with-server network ["fetch=shallow wait-for-done", "x=a=b"]: | url1 |
    with-server network ["fetch=filter"]: | url2 |
      capabilities1 := (open-repository url1).capabilities
      capabilities2 := (open-repository url2).capabilities
      expect-equals "shallow wait-for-done" capabilities1["fetch"].trim
      expect-equals "a=b" capabilities1["x"].trim
      expect-equals "filter" capabilities2["fetch"].trim
  network.close
