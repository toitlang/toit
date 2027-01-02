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
import http
import io
import net

import .pack
import ..file-system-view

export Pack

open-repository url/string -> Repository:
  return Repository url

class Repository:
  url/string
  // The URL that the server redirected us to. Equal to $url if it didn't.
  location_/string
  capabilities/Map

  constructor .url:
    if not url.contains "://":
      url = url.starts-with "localhost" ? "http://$url" : "https://$url"
    server-info := protocol_.load-server-info url
    location_ = server-info.location
    capabilities = server-info.capabilities

  clone --binary ref-hash/string -> ByteArray:
    if not binary: throw "INVALID_ARGUMENT"
    return protocol_.load-pack capabilities location_ ref-hash

  clone ref-hash/string -> Pack:
    return Pack (clone --binary ref-hash) ref-hash

  head -> string:
    refs := protocol_.load-refs location_
    return refs[HEAD-INDICATOR_]

  refs -> Map:
    return protocol_.load-refs location_

protocol_ ::= GitProtocol_
UPLOAD-PACK-REQUEST-CONTENT-TYPE_ ::= "application/x-git-upload-pack-request"
HEAD-INDICATOR_ ::= "HEAD"

class ServerInfo_:
  location/string
  capabilities/Map

  constructor --.location --.capabilities:

// See: git help protocol-v2
//      git help protocol-http
class GitProtocol_:
  static INFO-REFS-SUFFIX_ ::= "/info/refs?service=git-upload-pack"
  static REDIRECT-STATUS-CODES_ ::= {301, 302, 303, 307, 308}
  static MAX-REDIRECTS_ ::= 10
  static MAX-ATTEMPTS_ ::= 3
  static RETRY-DELAY-MS_ ::= 500
  // Longer than the timeout of a TLS handshake.
  static RETRY-PERIOD-US_ ::= 15_000_000

  network_/net.Client? := ?
  client_/http.Client? := ?
  server-info-cache_/Map  // From URL to $ServerInfo_.
  version-2-header_/http.Headers

  constructor:
    // Install the trusted roots so that we can talk to registries and download
    // packages over HTTPS. This is a lazily initialized global, so this runs
    // once, and only if we actually end up using the network.
    certificate-roots.install-all-trusted-roots
    network_ = net.open
    client_ = http.Client network_
    server-info-cache_ = {:}
    version-2-header_ = http.Headers.from-map {"Git-Protocol": "version=2"}

  close -> none:
    if client_:
      client_.close
      client_ = null

    if network_:
      network_.close
      network_ = null


  /**
  Loads the information about the repository at the given $url.

  Servers may redirect this request. For example, because the repository was
    moved, or because the canonical URL ends with ".git". As described in
    'git help protocol-http', all later requests must go to the new location.
    Servers don't necessarily redirect these.
  */
  load-server-info url/string -> ServerInfo_:
    return server-info-cache_.get url --init=:
      request-url := ""
      lines := request_ url:
        request-url = "$url$INFO-REFS-SUFFIX_"
        redirects := 0
        response/http.Response? := null
        while true:
          response = client_.get
              --uri=request-url
              --headers=version-2-header_
              --no-follow-redirects
          if not REDIRECT-STATUS-CODES_.contains response.status-code: break
          if redirects++ == MAX-REDIRECTS_: throw "Too many redirects for $url"
          request-url = redirected-url_ request-url (response.headers.single "Location")
        response

      capabilities := {:}
      lines.do:
        if it is ByteArray:
          capability/string := it.to-string
          // The value may contain "=" as well.
          equals := capability.index-of "="
          if equals > 0:
            capabilities[capability[..equals]] = capability[equals + 1..]

      location := request-url.trim --right INFO-REFS-SUFFIX_
      ServerInfo_ --location=location --capabilities=capabilities

  static redirected-url_ url/string location/string? -> string:
    if location and location.starts-with "/" and not location.starts-with "//":
      // Relative to the current host.
      host-start := (url.index-of "://") + 3
      location = "$url[..url.index-of "/" host-start]$location"
    if not location or not location.ends-with INFO-REFS-SUFFIX_ or
        not location.contains "://":
      throw "Invalid redirect of $url to $location"
    if url.starts-with "https:" and not location.starts-with "https:":
      throw "Insecure redirect of $url to $location"
    return location

  /**
  Returns the lines of the response to a request to the repository at $url.

  Calls $send to send the request. Sends it again if the connection fails, or
    if the server reports a problem on its side. None of the requests of this
    class changes anything on the server.
  */
  request_ url/string [send] -> List:
    start := Time.monotonic-us
    for attempt := 1; true; attempt++:
      response/http.Response? := null
      lines/List? := null
      error := catch --unwind=(: is-last-attempt_ attempt start):
        response = send.call
        if response.status-code == http.STATUS-OK: lines = parse-response_ response
      if lines: return lines
      if not error:
        is-server-error := response.status-code >= http.STATUS-INTERNAL-SERVER-ERROR
        if not is-server-error or (is-last-attempt_ attempt start):
          throw "Invalid repository $url, $response.status-message"
      // Use a new connection. Otherwise the client first waits for the rest of the
      // failed response, which fails again or never comes.
      client_.close
      sleep --ms=RETRY-DELAY-MS_ * attempt

  static is-last-attempt_ attempt/int start/int -> bool:
    // Don't let users wait for several timeouts if they aren't connected.
    return attempt == MAX-ATTEMPTS_ or Time.monotonic-us - start > RETRY-PERIOD-US_

  load-refs url/string -> Map:
    lines := request_ url:
      client_.post (pack-command_ "ls-refs" [] [])
          --uri="$url/git-upload-pack"
          --headers=version-2-header_
          --content-type=UPLOAD-PACK-REQUEST-CONTENT-TYPE_

    if lines.is-empty: throw "Invalid refs response for $url"
    refs := Map
    lines.do:
      if it == FLUSH-PACKET: return refs
      if it is ByteArray:
        line/string := it.to-string.trim
        space := line.index-of " "
        tag := line[space + 1..]
        hash := line[0..space]
        refs[tag] = hash

    throw "Missing flush packet from server"

  load-pack capabilities/Map url/string ref-hash/string -> ByteArray:
    if ref-hash == "": throw "Invalid hash"
    arguments := ["no-progress", "want $ref-hash"]
    if capabilities.contains "fetch" and capabilities["fetch"].contains "shallow": arguments.add "deepen 1"
    arguments.add "done"
    lines := request_ url:
      client_.post (pack-command_ "fetch" ["object-format=sha1", "agent=toit"] arguments)
          --uri="$url/git-upload-pack"
          --headers=version-2-header_
          --content-type=UPLOAD-PACK-REQUEST-CONTENT-TYPE_

    reading-data-lines := false
    buffer := io.Buffer
    lines.do:
      if not reading-data-lines:
        if it is ByteArray and it.to-string.trim == "packfile":
          reading-data-lines = true
      else:
        if it is int:
          if it == FLUSH-PACKET: return buffer.bytes
          else if it == DELIMITER-PACKET: // ignore
          else if it == RESPONSE-END-PACKET: // ignore
          else: throw "Unknown special packet ($it) from server"
        else if it is ByteArray:
          if it[0] == 1: buffer.write it 1
          else if it[0] == 2: // Ignore progress.
          else if it[0] == 3: throw "Fatal error from server"
          else: throw "Unknown stream code $it[0] received from server"
        else: unreachable

    throw "Missing flush packet from server"

  pack-command_ command/string capabilities/List arguments/List -> ByteArray:
    buffer := io.Buffer
    pack-line_ buffer "command=$command"
    if not capabilities.is-empty:
      capabilities.do: pack-line_ buffer it
      pack-delim_ buffer
    arguments.do: pack-line_ buffer it
    pack-flush_ buffer
    return buffer.bytes

  pack-line_ buffer/io.Buffer data/string:
    buffer.write "$(%04x data.size+5)"
    buffer.write data
    buffer.write "\n"

  pack-delim_ buffer/io.Buffer:
    buffer.write "0001"

  pack-flush_ buffer/io.Buffer:
    buffer.write "0000"

  static FLUSH-PACKET ::= 0
  static DELIMITER-PACKET ::= 1
  static RESPONSE-END-PACKET ::= 2
  parse-response_ response/http.Response -> List:
    buffer := io.Reader.adapt response.body
    lines := []
    while true:
      if not buffer.try-ensure-buffered 4: return lines
      length := int.parse --radix=16 (buffer.read-bytes 4)
      if length < 4:
        lines.add length
        continue
      if not buffer.try-ensure-buffered length:
        throw "Premature end of input"
      lines.add (buffer.read-bytes length - 4)


class GitFileSystemView implements FileSystemView:
  content_/Map

  constructor .content_:

  get --path/List -> any:
    if path.is-empty: return null
    if path.size == 1: return get path[0]

    element := content_.get path[0]
    if not element is Map: return null

    return (GitFileSystemView element).get --path=path[1..]

  get key/string -> any:
    element := content_.get key
    if element is Map: return GitFileSystemView element
    return element

  list -> Map:
    return content_.map: | k v | if v is Map: GitFileSystemView v else: k
