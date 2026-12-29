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
The network policy of a sandboxed container (experimental): which
  destinations it may connect to, and how much it may use the network.

This file is the whole policy decision and limiter of the sandbox network
  provider (services/sandbox_network/): it does no I/O, and everything a
  sandbox can reach goes through $NetworkGrant.allows (before a name is
  resolved), $NetworkGrant.address-allowed (for the address the provider
  resolved), $NetworkGrant.pins-for (the roots a TLS connection may verify
  with), $NetworkGrant.open-connection and $NetworkGrant.take-bytes.

The policy is given by whoever starts the container, as entry 11 of the
  launch policy (`containers.start --network`); the system process checks
  its shape and size and hands it to the provider. It is "all" (every
  destination, no limits), "public" (every public address, no limits), or

```
[rules, connections, attempts-per-minute, bytes-per-second, bytes-per-day,
 response-bytes, timeout-ms, require-pins]
```

Each limit is an int; -1 (or a missing entry) means the default below, 0
  means no limit. require-pins is 1 or 0.

A rule is a string `HOST:PORTS`, `HOST:PORTS/PATH`, optionally followed by
  `#PIN`:
- HOST is a DNS name (`api.example.com`), a name with a wildcard first
  label (`*.example.com`, which matches `a.example.com` and
  `a.b.example.com` but not `example.com`), or an IPv4 address.
- PORTS is a port (`443`) or a range (`8000-8099`).
- PATH (optional, starting with `/`) only applies to HTTP requests
  (variant H): the request path must start with it. Rules with a PATH
  never allow sockets (variant S), because the provider can't see what a
  socket client sends.
- PIN is the SHA-256 of the DER form of a root certificate (64 hex
  digits): a TLS connection the rule allows may only verify with that
  root.

Addresses that aren't public (loopback, private, link-local, carrier-grade
  NAT, multicast, reserved; see $is-public-address) are only allowed if a
  rule names the address itself (an IPv4 HOST) and covers the port: a name
  that is allowed but resolves to such an address is denied. "all" allows
  them; "public" doesn't.
*/

NETWORK-ALL ::= "all"
NETWORK-PUBLIC ::= "public"

MAX-RULES ::= 16
MAX-RULE-SIZE ::= 192
MAX-HOST-SIZE ::= 253

// Defaults and upper bounds of the limits, in the order of the policy list.
LIMIT-DEFAULTS_ ::= [2, 20, 16 * 1024, 10 * 1024 * 1024, 1024 * 1024, 30_000]
LIMIT-MIN_ ::= [1, 1, 1024, 1, 1, 100]
LIMIT-MAX_ ::= [8, 600, 1024 * 1024, 1 << 30, 1 << 30, 300_000]

class Rule_:
  host/string            // Lower case; a leading "*." for wildcards.
  ip/ByteArray?          // The address, if the host is an IPv4 address.
  from/int
  to/int
  path/string?
  pin/ByteArray?         // SHA-256 of a root certificate's DER form.

  constructor .host .ip .from .to .path .pin:

  matches-host name/string -> bool:
    if host.starts-with "*.": return name.ends-with host[1..] and name.size > host.size - 1
    return name == host

  covers-port port/int -> bool:
    return from <= port <= to

  covers-path path-or-null/string? -> bool:
    if not path: return true
    if not path-or-null: return false  // Sockets: the provider can't check.
    return path-or-null.starts-with path

  matches name/string port/int path/string? -> bool:
    return (matches-host name) and (covers-port port) and (covers-path path)

/**
The limiter state of a network policy's rates and budgets (connection
  attempts per minute, bytes per second, bytes per day): kept per image by
  the provider and shared by the image's containers, so a container that
  restarts, or a second container of the image, doesn't get fresh limits.
  It lives in the provider's memory: a reboot (or a restart of the
  provider) starts it again.
*/
class NetworkBudget:
  static DAY-US_ ::= 24 * 3600 * 1_000_000

  attempt-credit-us_/int := 60_000_000  // At most a minute; an attempt costs 60 s / limit.
  attempt-time-us_/int := ?
  byte-credit_/int? := null    // In bytes * 1_000_000; at most one second of bytes; null: full.
  byte-time-us_/int := ?
  day-start-us_/int := ?
  day-bytes_/int := 0

  constructor:
    now := Time.monotonic-us
    attempt-time-us_ = now
    byte-time-us_ = now
    day-start-us_ = now

  /** Takes an attempt; throws NETWORK_QUOTA_EXCEEDED beyond $attempts-per-minute. */
  take-attempt attempts-per-minute/int -> none:
    if attempts-per-minute == 0: return
    now := Time.monotonic-us
    attempt-credit-us_ = min 60_000_000 (attempt-credit-us_ + now - attempt-time-us_)
    attempt-time-us_ = now
    cost := 60_000_000 / attempts-per-minute
    if attempt-credit-us_ < cost: throw "NETWORK_QUOTA_EXCEEDED"
    attempt-credit-us_ -= cost

  /** See $NetworkGrant.take-bytes. */
  take-bytes n/int --bytes-per-second/int --bytes-per-day/int -> int:
    if bytes-per-day == 0 and bytes-per-second == 0: return 0
    now := Time.monotonic-us
    if bytes-per-day != 0:
      if now - day-start-us_ >= DAY-US_:
        day-start-us_ = now
        day-bytes_ = 0
      if day-bytes_ + n > bytes-per-day: throw "NETWORK_QUOTA_EXCEEDED"
      day-bytes_ += n
    if bytes-per-second == 0: return 0
    capacity := bytes-per-second * 1_000_000
    credit := byte-credit_ or capacity
    credit = min capacity (credit + (now - byte-time-us_) * bytes-per-second)
    byte-time-us_ = now
    credit -= n * 1_000_000
    byte-credit_ = credit
    if credit >= 0: return 0
    return (-credit / bytes-per-second + 999) / 1000

class NetworkGrant:
  // Null for "all" and "public".
  rules_/List?
  all_/bool := false
  max-connections/int        // 0: no limit of the policy.
  attempts-per-minute/int    // 0: no limit.
  bytes-per-second/int       // 0: no limit.
  bytes-per-day/int          // 0: no limit.
  response-bytes/int         // 0: no limit.
  timeout-ms/int             // 0: no limit.
  require-pins/bool := false

  // The connections open under this grant (one container's).
  connections_/int := 0
  // The rates and budgets (shared by the containers of an image).
  budget/NetworkBudget

  /**
  Parses a network policy. Throws INVALID_ARGUMENT or WRONG_OBJECT_TYPE if
    it is malformed. Its size is bounded by $MAX-RULES and $MAX-RULE-SIZE.

  The connection limit is this grant's (the provider has one grant per
    container); the rates and budgets are kept in $budget (the provider
    shares one per image; default: a new one).
  */
  constructor policy/any --budget/NetworkBudget?=null:
    this.budget = budget or NetworkBudget
    limits/List := ?
    if policy == NETWORK-ALL or policy == NETWORK-PUBLIC:
      rules_ = null
      all_ = policy == NETWORK-ALL
      limits = [0, 0, 0, 0, 0, 0]
    else:
      if policy is not List or policy.is-empty or policy.size > 8: throw "INVALID_ARGUMENT"
      rules := policy[0]
      if rules is not List: throw "WRONG_OBJECT_TYPE"
      if rules.size > MAX-RULES: throw "INVALID_ARGUMENT"
      rules_ = rules.map: parse-rule_ it
      limits = List 6: | i |
        value := i + 1 < policy.size ? policy[i + 1] : -1
        if value is not int: throw "WRONG_OBJECT_TYPE"
        if value == -1:
          LIMIT-DEFAULTS_[i]
        else if value == 0:
          0
        else:
          if not LIMIT-MIN_[i] <= value <= LIMIT-MAX_[i]: throw "INVALID_ARGUMENT"
          value
      pins := policy.size > 7 ? policy[7] : 0
      if pins is not int: throw "WRONG_OBJECT_TYPE"
      require-pins = pins != 0
    max-connections = limits[0]
    attempts-per-minute = limits[1]
    bytes-per-second = limits[2]
    bytes-per-day = limits[3]
    response-bytes = limits[4]
    timeout-ms = limits[5]

  /** Whether the grant has no limits: the provider skips the limiter. */
  is-unlimited -> bool:
    return bytes-per-second == 0 and bytes-per-day == 0

  /**
  Whether a rule allows connecting to $host (a name or an IPv4 address, as
    the client gave it) at $port; for HTTP requests $path is the request
    path, for sockets null. This is decided before the name is resolved.
  */
  allows host/string port/int --path/string? -> bool:
    if not is-valid-host_ host or not 1 <= port <= 65535: return false
    if path and not is-plain-path_ path: return false
    rules := rules_
    if not rules: return true
    name := host.to-ascii-lower
    return rules.any: | rule/Rule_ | rule.matches name port path

  /**
  Whether the provider may connect to the $address (4 bytes) at $port that
    it resolved for an allowed name: public addresses are allowed, others
    only if a rule names them (or the policy is "all").
  */
  address-allowed address/ByteArray port/int -> bool:
    if address.size != 4: return false
    if all_ or is-public-address address: return true
    rules := rules_
    if not rules: return false
    return rules.any: | rule/Rule_ |
      rule.ip == address and (rule.covers-port port)

  /**
  The roots a TLS connection to $host at $port (and $path) may verify with:
    null if any root of the client will do, otherwise the list of pinned
    SHA-256 fingerprints (empty: TLS isn't allowed, because the policy
    requires pins and no matching rule has one).
  */
  pins-for host/string port/int --path/string? -> List?:
    rules := rules_
    if not rules: return null
    name := host.to-ascii-lower
    pins := []
    unpinned := false
    rules.do: | rule/Rule_ |
      if rule.matches name port path:
        if rule.pin: pins.add rule.pin
        else: unpinned = true
    if unpinned and not require-pins: return null
    return pins

  /**
  Takes a connection: throws NETWORK_QUOTA_EXCEEDED if the container has
    $max-connections open or tried more than $attempts-per-minute times in
    the last minute. Every call counts as an attempt.
  */
  open-connection -> none:
    if max-connections != 0 and connections_ >= max-connections:
      throw "NETWORK_QUOTA_EXCEEDED"
    budget.take-attempt attempts-per-minute
    connections_++

  /** Gives back a connection taken with $open-connection. */
  close-connection -> none:
    connections_--

  /**
  Accounts for $n bytes sent or received. Throws NETWORK_QUOTA_EXCEEDED if that
    exceeds $bytes-per-day in the current day (the first day starts when the
    $budget is created). Returns how many milliseconds the caller must wait
    before it transfers them, so that the rate stays below
    $bytes-per-second (with a burst of one second).
  */
  take-bytes n/int -> int:
    return budget.take-bytes n --bytes-per-second=bytes-per-second --bytes-per-day=bytes-per-day

  connections -> int:
    return connections_


/**
Whether the IPv4 $address is a public unicast address: not in 0/8, 10/8,
  100.64/10, 127/8, 169.254/16, 172.16/12, 192.0.0/24, 192.0.2/24,
  192.168/16, 198.18/15, 198.51.100/24, 203.0.113/24, or 224/3 (multicast,
  reserved, broadcast).
*/
is-public-address address/ByteArray -> bool:
  a := address[0]
  b := address[1]
  c := address[2]
  if a == 0 or a == 10 or a == 127 or a >= 224: return false
  if a == 100 and b & 0xc0 == 64: return false
  if a == 169 and b == 254: return false
  if a == 172 and b & 0xf0 == 16: return false
  if a == 192 and b == 0 and (c == 0 or c == 2): return false
  if a == 192 and b == 168: return false
  if a == 198 and (b & 0xfe == 18 or (b == 51 and c == 100)): return false
  if a == 203 and b == 0 and c == 113: return false
  return true

/** Parses a dotted IPv4 address; null if $host isn't one. */
parse-ipv4 host/string -> ByteArray?:
  parts := host.split "."
  if parts.size != 4: return null
  result := ByteArray 4
  for i := 0; i < 4; i++:
    part/string := parts[i]
    if part.is-empty or part.size > 3: return null
    value := 0
    part.do --runes: | c |
      if not '0' <= c <= '9': return null
      value = value * 10 + c - '0'
    if value > 255: return null
    result[i] = value
  return result

parse-rule_ rule/any -> Rule_:
  if rule is not string: throw "WRONG_OBJECT_TYPE"
  if rule.size > MAX-RULE-SIZE: throw "INVALID_ARGUMENT"
  pin/ByteArray? := null
  hash := rule.index-of "#"
  if hash >= 0:
    pin = parse-pin_ rule[hash + 1..]
    rule = rule[..hash]
  path/string? := null
  slash := rule.index-of "/"
  if slash >= 0:
    path = rule[slash..]
    rule = rule[..slash]
    if not is-plain-path_ path: throw "INVALID_ARGUMENT"
  colon := rule.index-of ":"
  if colon <= 0: throw "INVALID_ARGUMENT"
  host := rule[..colon].to-ascii-lower
  ports := rule[colon + 1..]
  dash := ports.index-of "-"
  from := parse-port_ (dash < 0 ? ports : ports[..dash])
  to := dash < 0 ? from : parse-port_ ports[dash + 1..]
  if from > to: throw "INVALID_ARGUMENT"
  wildcard := host.starts-with "*."
  if not is-valid-host_ (wildcard ? host[2..] : host): throw "INVALID_ARGUMENT"
  ip := wildcard ? null : parse-ipv4 host
  return Rule_ host ip from to path pin

// 64 hex digits: the SHA-256 of a root certificate.
parse-pin_ text/string -> ByteArray:
  if text.size != 64: throw "INVALID_ARGUMENT"
  result := ByteArray 32
  text.do --runes: | c |
    if not ('0' <= c <= '9' or 'a' <= c <= 'f' or 'A' <= c <= 'F'): throw "INVALID_ARGUMENT"
  for i := 0; i < 32; i++:
    result[i] = int.parse text[i * 2..i * 2 + 2] --radix=16
  return result

parse-port_ text/string -> int:
  if text.is-empty or text.size > 5: throw "INVALID_ARGUMENT"
  value := 0
  text.do --runes: | c |
    if not '0' <= c <= '9': throw "INVALID_ARGUMENT"
    value = value * 10 + c - '0'
  if not 1 <= value <= 65535: throw "INVALID_ARGUMENT"
  return value

// A host name or IPv4 address: letters, digits, '-' and '.', no empty
// labels.
is-valid-host_ host/string -> bool:
  if host.is-empty or host.size > MAX-HOST-SIZE: return false
  if host.starts-with "." or host.ends-with "." or host.contains "..": return false
  host.do --runes: | c |
    if not ('a' <= c <= 'z' or 'A' <= c <= 'Z' or '0' <= c <= '9' or c == '-' or c == '.'):
      return false
  return true

// A request path that a server can't interpret as a different path:
// printable ASCII without spaces, backslashes, dot segments or encoded
// dots and slashes.
is-plain-path_ path/string -> bool:
  if not path.starts-with "/" or path.size > 2048: return false
  path.do --runes: | c |
    if c <= ' ' or c >= 0x7f or c == '\\': return false
  lower := path.to-ascii-lower
  if lower.contains "%2e" or lower.contains "%2f" or lower.contains "%5c": return false
  segments := (path.split "?")[0].split "/"
  return not (segments.any: it == "." or it == "..")
