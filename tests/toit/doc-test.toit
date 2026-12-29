// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import encoding.json
import expect show *
import host.directory
import host.file
import host.pipe
import net
import system

import .utils

// Must be the same as in 'tools/toitdoc/serve.toit'.
TOITDOC-WEB-VERSION ::= "v1.0.0"

main args:
  toit-exe := ToitExecutable args

  with-tmp-dir: | tmp-dir/string |
    src-dir := "$tmp-dir/src"
    directory.mkdir src-dir
    file.write-contents --path="$src-dir/foo.toit" """
      /** Documented. */
      foo:
      """

    test-serve toit-exe tmp-dir src-dir
    test-serve-host-override toit-exe tmp-dir src-dir
    test-symbolic-link-cycle toit-exe tmp-dir src-dir

test-symbolic-link-cycle toit-exe/ToitExecutable tmp-dir/string src-dir/string:
  // Creating symbolic links requires special permissions on Windows.
  if system.platform == system.PLATFORM-WINDOWS: return

  output := "$tmp-dir/doc.json"
  build := :
    toit-exe.backticks ["doc", "build", "--exclude-sdk", "-o", output, src-dir]
    file.read-contents output

  expected := build.call
  expect (expected.to-string.contains "Documented.")
  file.link --source="$src-dir/loop" --target=src-dir
  file.link --file --source="$src-dir/self" --target="$src-dir/self"
  expect-equals expected build.call
  file.delete "$src-dir/loop"
  file.delete "$src-dir/self"

test-serve toit-exe/ToitExecutable tmp-dir/string src-dir/string:
  // Provide a web-app, so that the server doesn't need to download it.
  cache-dir := "$tmp-dir/cache"
  web-dir := "$cache-dir/toit/toitdoc/$TOITDOC-WEB-VERSION"
  directory.mkdir --recursive "$web-dir/static"
  file.write-contents --path="$web-dir/index.html" "the index"
  file.write-contents --path="$web-dir/static/app.js" "the app"
  // The secret is not in the web directory.
  secret-path := "$cache-dir/toit/toitdoc/secret.txt"
  file.write-contents --path=secret-path "the secret"
  if system.platform != system.PLATFORM-WINDOWS:
    file.link --source="$web-dir/escape.txt" --target=secret-path

  process := pipe.fork
      --use-path
      --create-stdout
      --environment={"XDG_CACHE_HOME": cache-dir, "TOIT_CACHE_DIR": "$cache-dir/toit"}
      toit-exe.toit-exe_
      [
        toit-exe.toit-exe_, "doc", "serve", "--output-format", "json",
        "--no-open-browser", "--exclude-sdk", src-dir,
      ]
  try:
    url/string := (json.decode-stream process.stdout.in)["url"]
    expect (url.starts-with "http://localhost:")
    port := int.parse (url.trim --right "/")[(url.index-of --last ":") + 1..]

    expect-equals "the index" (get port "/")
    expect-equals "the app" (get port "/static/app.js")
    // The web-app does the routing.
    expect-equals "the index" (get port "/some/library")
    docs := get port "/toitdoc.json"
    expect (docs.contains "Documented.")

    [
      "/../secret.txt",
      "/static/../../secret.txt",
      "/%2e%2e/secret.txt",
      "/..%2Fsecret.txt",
      "/..\\secret.txt",
      "/..%5Csecret.txt",
    ].do: | path/string |
      expect-equals "the index" (get port path)
    if system.platform != system.PLATFORM-WINDOWS:
      expect-equals "the index" (get port "/escape.txt")
  finally:
    pipe.kill_ process.pid 9
    process.wait

test-serve-host-override toit-exe/ToitExecutable tmp-dir/string src-dir/string:
  cache-dir := "$tmp-dir/cache"
  process := pipe.fork
      --use-path
      --create-stdout
      --environment={"XDG_CACHE_HOME": cache-dir, "TOIT_CACHE_DIR": "$cache-dir/toit"}
      toit-exe.toit-exe_
      [
        toit-exe.toit-exe_, "doc", "serve", "--host", "0.0.0.0",
        "--output-format", "json", "--no-open-browser", "--exclude-sdk", src-dir,
      ]
  try:
    url/string := (json.decode-stream process.stdout.in)["url"]
    expect (url.starts-with "http://localhost:")
    port := int.parse (url.trim --right "/")[(url.index-of --last ":") + 1..]
    expect-equals "the index" (get port "/")
  finally:
    pipe.kill_ process.pid 9
    process.wait

/**
Gets the resource at the given $path.

Doesn't use an HTTP client, since it could normalize the path.
*/
get port/int path/string -> string:
  network := net.open
  socket := network.tcp-connect "127.0.0.1" port
  try:
    socket.out.write "GET $path HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
    size := 0
    while true:
      line := socket.in.read-line
      if line == "": break
      if line.to-ascii-lower.starts-with "content-length:":
        size = int.parse line["content-length:".size..].trim
    return socket.in.read-string size
  finally:
    socket.close
    network.close
