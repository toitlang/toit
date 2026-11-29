// Copyright (C) 2026 Toit contributors.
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

/**
Variant S of the sandbox network provider (experimental): TCP streams,
  optionally with TLS run by the provider (with the client's roots), to
  destinations the container's network policy allows.
*/

import system.api.sandbox-network show SandboxSocketService

import .core
import .policy

class SandboxSocketServiceProvider extends SandboxNetworkProvider:
  constructor core/SandboxNetworkCore:
    super "system/sandbox-network/socket" core
    provides SandboxSocketService.SELECTOR --handler=this

  handle-open index/int arguments/any --gid/int --client/int -> any:
    if index != SandboxSocketService.CONNECT-INDEX: throw "INVALID_ARGUMENT"
    if arguments is not List or arguments.size != 5: throw "WRONG_OBJECT_TYPE"
    host := arguments[0]
    port := arguments[1]
    use-tls := arguments[2]
    ids := arguments[3]
    token := arguments[4]
    if host is not string or port is not int or use-tls is not bool
        or (ids != null and ids is not List) or token is not int:
      throw "WRONG_OBJECT_TYPE"
    grant := core.grant gid
    // Sockets: rules with a path never apply.
    if not grant.allows host port --path=null: throw "NETWORK_DENIED"
    roots := use-tls ? (core.tls-roots client ids grant host port --path=null) : []
    return open-stream_ grant client token --tls=use-tls:
      SandboxConnection this client core grant host port use-tls --roots=roots
