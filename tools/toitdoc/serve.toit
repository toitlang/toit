// Copyright (C) 2024 Toitware ApS.
//
// This library is free software; you can redistribute it and/or
// modify it under the terms of the GNU Lesser General Public
// License as published by the Free Software Foundation; version
// 2.1 only.
//
// This library is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
// Lesser General Public License for more details.
//
// The license can be found in the file `LICENSE` in the top level
// directory of this repository.

import certificate-roots
import cli show Cli DirectoryStore
import desktop
import host.directory
import host.file
import http
import http.server
import log
import net
import net.modules.tcp as tcp-module
import tar
import zlib

// Must be the same as in 'tests/toit/doc-test.toit'.
TOITDOC_WEB_VERSION ::= "v1.0.0"
TOITDOC_WEB_URI ::= "https://github.com/toitware/web-toitdocs/releases/download/$TOITDOC_WEB_VERSION/build.tar.gz"

get-content-type-from-extension path/string -> string:
  last-dot := path.index-of --last "."
  if last-dot == -1:
    return "application/octet-stream"
  extension := path[last-dot + 1..]
  if extension == "html": return "text/html"
  if extension == "css": return "text/css"
  if extension == "js": return "application/javascript"
  if extension == "json": return "application/json"
  if extension == "png": return "image/png"
  if extension == "svg": return "image/svg+xml"
  if extension == "ico": return "image/x-icon"
  if extension == "txt": return "text/plain"
  if extension == "map": return "application/json"
  if extension == "woff": return "font/woff"
  return "application/octet-stream"

/**
Finds the file for the given $resource in the $web-dir.

Returns the index file if there is no such file, since the web-app does its own
  routing.
Resources with ".." segments or paths resolving outside of $real-web-dir must
  not give access to files outside of the $web-dir.
*/
find-resource resource/string --web-dir/string --real-web-dir/string -> string:
  index-path := "$web-dir/index.html"
  if resource == "/" or not resource.starts-with "/" or resource.contains "\0":
    return index-path
  // On Windows, the backslash is a path separator, too.
  segments := (resource.replace --all "\\" "/").split "/"
  if segments.contains "..": return index-path
  resource-path := "$web-dir$resource"
  is-file := false
  if (catch: is-file = file.is-file resource-path) or not is-file:
    return index-path
  real-path/string? := null
  if (catch: real-path = directory.realpath resource-path) or not real-path:
    return index-path
  normalized-path := real-path.replace --all "\\" "/"
  if not normalized-path.starts-with "$real-web-dir/": return index-path
  return real-path

/**
Serves the web-app with the given $docs, a JSON-encoded toitdoc.
*/
serve docs/ByteArray --host/string="127.0.0.1" --port/int --open-browser/bool --cli/Cli:
  cache := cli.cache
  ui := cli.ui

  web-dir := cache.get-directory-path "toitdoc/$TOITDOC-WEB-VERSION": | store/DirectoryStore |
    store.with-tmp-directory: | dir/string |
      certificate-roots.install-all-trusted-roots
      network := net.open
      client := http.Client network
      response := client.get --uri=TOITDOC-WEB-URI
      if response.status-code != 200:
        ui.abort "Failed to download web-toitdocs."
      decoder := zlib.GzipDecoder
      task::
        try:
          while chunk := response.body.read:
            decoder.out.write chunk
        finally:
          decoder.out.close
          response.body.drain
          client.close
      try:
        tar.extract --reader=decoder.in --directory=dir
      finally:
        decoder.in.close

      store.move dir

  real-web-dir := (directory.realpath web-dir).replace --all "\\" "/"
  if real-web-dir.ends-with "/": real-web-dir = real-web-dir.trim --right "/"

  network := net.open
  // Listen on the requested host and port (0 picks a free port).
  tcp-socket := tcp-module.TcpServerSocket network
  tcp-socket.listen host port
  url-host := (host == "127.0.0.1" or host == "0.0.0.0" or host == "") ? "localhost" : host
  url := "http://$url-host:$tcp-socket.local-address.port/"
  ui.emit --result
    --text=:
      ui.wants-human
          ? "Serving toitdocs on $url."
          : url
    --structured=: { "url": url }

  if open-browser: desktop.open-browser url

  server := http.Server --max-tasks=20 --logger=ui.logger
  server.listen tcp-socket:: | request/http.RequestIncoming writer/http.ResponseWriter |
    resource := request.query.resource
    content/ByteArray := ?
    content-type/string := ?
    if resource == "/toitdoc.json":
      ui.emit --debug "Serving the toitdoc."
      content = docs
      content-type = "application/json"
    else:
      resource-path := find-resource resource --web-dir=web-dir --real-web-dir=real-web-dir
      ui.emit --debug "Serving $resource-path."
      content = file.read-contents resource-path
      content-type = get-content-type-from-extension resource-path
    content-size := content.size
    writer.headers.set "Content-Type" content-type
    writer.headers.set "Content-Length" content-size.stringify
    writer.out.write content
    writer.close

