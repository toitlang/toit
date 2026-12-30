// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
A client that doesn't process its messages can't take a sandboxed
  provider away from its other clients (see "Quotas" and "Threats tested"
  in docs/sandbox-policy.md).

Sandbox P provides a service (its launch policy grants it) to the trusted
  clients C and the driver. C registers with P and then spins without
  processing its messages. P sends C messages until C's mailbox refuses
  them: P's share of C's mailbox is full. P must still reply to the driver,
  print and use service discovery: its messages to other receivers don't
  count against its share of C's mailbox.

With one outbound budget per sender over all receivers (8d4f22061) the
  messages C held used up all of P's budget: P's print threw
  QUOTA_EXCEEDED, and its replies to every other client failed.

Only trusted clients can be the stuck client here: sandboxes never
  discover providers in sandboxes (see "Providing services is a
  privilege").
*/

import expect show *
import host.directory
import host.file
import system.containers
import system.services show ServiceSelector ServiceProvider ServiceHandler ServiceClient TAG-UNTRUSTED-PROVIDER
import system.api.service-discovery show ServiceDiscoveryServiceClient

ROLE-KEY ::= "role"
USER-MESSAGE-TYPE ::= 100
QUOTA ::= 8
QUOTAS ::= {"mailbox-messages": QUOTA}

interface TestService:
  static SELECTOR ::= ServiceSelector
      --uuid="5e0b7c3a-91d4-4f62-b8a1-2c7d9e4f6a13"
      --major=1
      --minor=0

  // Remembers the caller as the target of $fill.
  register -> none
  static REGISTER-INDEX ::= 0

  // Sends user messages to the registered caller until its mailbox refuses
  // them, then prints and uses service discovery. Returns how many messages
  // were sent.
  fill -> int
  static FILL-INDEX ::= 1

  ping value/int -> int
  static PING-INDEX ::= 2

restricted-selector -> ServiceSelector:
  selector := TestService.SELECTOR.restrict
  selector.allow --tag=TAG-UNTRUSTED-PROVIDER
  return selector

class TestClient extends ServiceClient implements TestService:
  constructor:
    // The provider is in a sandbox, so the client must opt in.
    super restricted-selector

  register -> none: invoke_ TestService.REGISTER-INDEX null
  fill -> int: return invoke_ TestService.FILL-INDEX null
  ping value/int -> int: return invoke_ TestService.PING-INDEX value

class TestProvider extends ServiceProvider implements TestService ServiceHandler:
  target/int? := null

  constructor:
    super "test/stuck-client" --major=1 --minor=0
    provides TestService.SELECTOR --handler=this

  handle index/int arguments/any --gid/int --client/int -> any:
    if index == TestService.REGISTER-INDEX:
      target = pid --client=client
      return null
    if index == TestService.FILL-INDEX: return fill
    if index == TestService.PING-INDEX: return ping arguments
    unreachable

  register -> none: unreachable

  fill -> int:
    sent := 0
    exception := catch:
      (QUOTA + 1).repeat:
        process-send_ target USER-MESSAGE-TYPE sent
        sent++
    expect-equals "QUOTA_EXCEEDED" exception
    print "P: printing while the stuck client holds its share"
    discovery := ServiceDiscoveryServiceClient
    discovery.open
    discovery.close
    return sent

  ping value/int -> int:
    return value + 1

main arguments:
  if arguments is Map:
    role := arguments[ROLE-KEY]
    if role == "p":
      (TestProvider).install
      while true: sleep --ms=1_000
    else if role == "c":
      run-c arguments["dir"]
    else:
      throw "Unknown role: $role"
    return
  run-driver

// The stuck client.
run-c dir/string -> none:
  client := TestClient
  client.open --timeout=(Duration --s=5)
  client.register
  file.write-contents "" --path="$dir/spinning"
  // Spin without yielding, so we don't process messages.
  while true: null

wait-for path/string -> none:
  deadline := Time.monotonic-us + 20_000_000
  while not file.is-file path:
    if Time.monotonic-us > deadline: throw "Timed out waiting for $path"
    sleep --ms=10

run-driver:
  dir := directory.mkdtemp "/tmp/mailbox-stuck-client-"
  try:
    p-stopped := false
    p-container := containers.start containers.current {ROLE-KEY: "p"}
        --untrusted
        --quotas=QUOTAS
        --may-provide-services
        --on-stopped=:: p-stopped = true
    p := TestClient
    p.open --timeout=(Duration --s=5)

    c := containers.start containers.current {ROLE-KEY: "c", "dir": dir}
    wait-for "$dir/spinning"
    // C doesn't process its messages: P fills its share of C's mailbox,
    // then prints, uses discovery, and replies to us.
    expect-equals QUOTA (with-timeout --ms=10_000: p.fill)
    // P keeps serving us.
    expect-equals 8 (with-timeout --ms=10_000: p.ping 7)
    expect-not p-stopped

    c.stop
    p.close
    p-container.stop
  finally:
    directory.rmdir --recursive --force dir
  print "OK"
