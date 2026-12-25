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
UNAVAILABLE ::= response "503 Service Unavailable" ""
NOT-FOUND ::= response "404 Not Found" ""

/**
Sends the given $responses, one for each connection.
An empty response only closes the connection.
*/
serve server/tcp.ServerSocket responses/List -> none:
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
    socket.close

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
