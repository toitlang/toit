// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net
import net.tcp

import ...tools.pkg.git.git

/**
Tests that a short problem with the connection or the server doesn't make the
  package manager fail.
*/

HASH ::= "0123456789abcdef0123456789abcdef01234567"

packet-line str/string -> string:
  return "$(%04x str.size + 4)$str"

response status/string body/string -> string:
  return "HTTP/1.1 $status\r\nContent-Length: $body.size\r\nConnection: close\r\n\r\n$body"

INFO ::= response "200 OK" "$(packet-line "version 2\n")$(packet-line "ls-refs\n")0000"
REFS ::= response "200 OK" "$(packet-line "$HASH HEAD\n")0000"
// The connection ends in the middle of a chunk.
INCOMPLETE-CHUNK ::= "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1e\r\n000eversion 2\n"
// The server doesn't send the announced body, and keeps the connection open.
STALLED ::= "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 100\r\n\r\n"
UNAVAILABLE ::= response "503 Service Unavailable" ""
NOT-FOUND ::= response "404 Not Found" ""

/**
Sends the given $responses, one for each connection.
An empty response only closes the connection. The server doesn't close the
  connection after the response $STALLED.
*/
serve server/tcp.ServerSocket responses/List -> none:
  // Keeps the sockets alive, so that they aren't closed by a garbage collection.
  open-sockets := []
  while not responses.is-empty:
    socket := server.accept
    data := responses.first
    responses.remove --at=0
    // Read the whole request. Otherwise closing the socket resets the connection.
    request := ""
    while not request.contains "\r\n\r\n": request += socket.in.read.to-string
    if request.starts-with "POST":
      while not request.contains "\r\n0\r\n" and not request.ends-with "0000":
        request += socket.in.read.to-string
    if data != "": socket.out.write data
    if data == STALLED: open-sockets.add socket
    else: socket.close

with-server responses/List [block]:
  network := net.open
  server := network.tcp-listen 0
  serve-task := task --background:: serve server responses
  try:
    block.call "http://localhost:$server.local-address.port/repo"
    // All responses were needed.
    expect responses.is-empty
  finally:
    serve-task.cancel
    server.close
    network.close

main:
  // The connection is closed before there is a response.
  with-server ["", INFO, "", REFS]: | url/string |
    expect-equals HASH (open-repository url).head

  // The response is incomplete.
  with-server [INFO[..INFO.size - 6], INFO, REFS]: | url/string |
    expect-equals HASH (open-repository url).head

  with-server [INCOMPLETE-CHUNK, INCOMPLETE-CHUNK, INFO, REFS]: | url/string |
    expect-equals HASH (open-repository url).head

  // The rest of a failed response never comes.
  with-server [STALLED, INFO, REFS]: | url/string |
    with-timeout --ms=10_000:
      expect-equals HASH (open-repository url).head

  // The server is overloaded.
  with-server [UNAVAILABLE, UNAVAILABLE, INFO, UNAVAILABLE, REFS]: | url/string |
    expect-equals HASH (open-repository url).head

  // Persistent problems are still reported.
  with-server [UNAVAILABLE, UNAVAILABLE, UNAVAILABLE]: | url/string |
    expect-throw "Invalid repository $url, Service Unavailable": open-repository url
  with-server ["", "", ""]: | url/string |
    expect-throw "UNEXPECTED_END_OF_READER": open-repository url

  // Errors that don't go away are reported immediately.
  with-server [NOT-FOUND]: | url/string |
    expect-throw "Invalid repository $url, Not Found": open-repository url
