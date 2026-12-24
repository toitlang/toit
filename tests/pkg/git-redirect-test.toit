// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import http
import net

import ...tools.pkg.git.git

/**
Tests repositories that have a different location than the given URL.

Like GitLab, the server of this test only redirects the first request, and
  rejects all others that use the old URL.
*/

HASH ::= "0123456789abcdef0123456789abcdef01234567"

packet-line str/string -> string:
  return "$(%04x str.size + 4)$str"

INFO-REFS ::= "/info/refs?service=git-upload-pack"

// From path to the target of the redirect.
REDIRECTS ::= {
  "/moved": "/group/repo",
  "/group/repo": "BASE/group/repo.git",
  "/loop": "/loop",
}

handle request/http.RequestIncoming writer/http.ResponseWriter --base/string -> none:
  request.drain
  path := request.path
  if path == "/bad$INFO-REFS":
    writer.headers.set "Location" "/login"
    writer.write-headers 302
  else if path == "/group/repo.git$INFO-REFS":
    writer.out.write (packet-line "version 2\n")
    writer.out.write (packet-line "ls-refs\n")
    writer.out.write "0000"
  else if path == "/group/repo.git/git-upload-pack":
    writer.out.write (packet-line "$HASH HEAD\n")
    writer.out.write "0000"
  else if path.ends-with INFO-REFS and REDIRECTS.contains (path.trim --right INFO-REFS):
    target/string := REDIRECTS[path.trim --right INFO-REFS]
    writer.headers.set "Location" "$(target.replace "BASE" base)$INFO-REFS"
    writer.write-headers 301
  else:
    writer.write-headers 422
  writer.close

main:
  network := net.open
  socket := network.tcp-listen 0
  base := "http://localhost:$socket.local-address.port"
  server-task := task --background::
    (http.Server).listen socket:: | request/http.RequestIncoming writer/http.ResponseWriter |
      handle request writer --base=base
  try:
    ["group/repo.git", "group/repo", "moved"].do: | path/string |
      repository := open-repository "$base/$path"
      expect-equals HASH repository.head
      // The user still sees the original URL.
      expect-equals "$base/$path" repository.url

    expect-throw "Too many redirects for $base/loop":
      open-repository "$base/loop"
    expect-throw "Invalid redirect of $base/bad$INFO-REFS to $base/login":
      open-repository "$base/bad"
  finally:
    server-task.cancel
    socket.close
    network.close
