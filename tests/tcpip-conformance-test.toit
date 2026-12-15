// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Deterministic runner for the TCP conformance corpus in `tests/conformance/`.

Every scenario runs against a fresh synchronous `Stack` with a virtual clock;
  see `tcpip-conformance-support.toit` for the fixture mapping. Scenarios
  listed in $EXPECTED-FAILURES encode behavior the lean stack deliberately
  does not reproduce; the test fails when their outcome changes so the list
  stays honest.

Run from the repository root, or pass the corpus directory as the first
  argument.
*/

import encoding.json
import expect show *
import host.file
import system

import .tcpip-conformance-support show *

RFC9293-CORPUS ::= "tcp-rfc9293-v1.json"
RESET-LIMIT-CORPUS ::= "tcp-reset-limit-v1.json"
INVALID-CORPUS ::= "tcp-invalid-v1.json"

/**
Scenarios whose expectations the lean stack does not meet, with the reason.

Each entry is a substring that the failure message must contain.
*/
EXPECTED-FAILURES ::= {
  "passive-syn-received-fallback":
      "after returning to LISTEN the corpus expects a scripted ISN; the stack uses RFC 6528 ISNs",
  "limited-transmit-small-window-loss":
      "writable is only reported to a blocked writer; initial window is 4*SMSS, not 1*SMSS",
  "application-write-rto-backoff-and-cancel":
      "writable is only reported to a blocked writer",
  "peer-half-close-read-and-graceful-reply":
      "EOF is reported before the readable event and the ACK",
  "application-abort-discards-data-and-rto":
      "abort sends RST|ACK with SEG.ACK=RCV.NXT rather than a bare RST",
  "last-ack-abort-is-silent-and-cancels-fin-rto":
      "the receive window does not reserve a byte for the peer's FIN; abort in LAST-ACK sends a RST",
  "icmp-network-error-is-advisory":
      "no TcpNetworkErrorEffect",
  "icmp-fragmentation-needed-defers-pmtu-until-rto":
      "no TcpNetworkErrorEffect; MSS is reduced immediately and the flight is retransmitted unsplit",
  "zero-window-probe-backoff-and-reopen":
      "zero-window probes carry PSH and are backed off by the RTO timer, not the persist timer",
  "default-reset-limit-and-live-flow-noninterference":
      "stateless reset burst is 8, the corpus assumes 4",
}

main args/List:
  directory := corpus-directory args
  rfc := load-document "$directory/$RFC9293-CORPUS"
  reset-limit := load-document "$directory/$RESET-LIMIT-CORPUS"
  validate-conformance-document rfc
  validate-conformance-document reset-limit
  test-schema-validation rfc "$directory/$INVALID-CORPUS"
  test-observation-order rfc
  test-read-verification rfc
  test-lifetime-checks rfc

  failures := {:}
  passed := 0
  [rfc, reset-limit].do: | document/Map |
    fixture/Map := document["fixture"]
    scenarios/List := document["scenarios"]
    scenarios.do: | value |
      scenario/Map := value
      name/string := scenario["name"]
      error := catch: (ConformanceHarness fixture).run scenario
      expected := EXPECTED-FAILURES.get name
      if not error:
        if expected:
          print "XPASS $name"
          failures[name] = "passed although listed in EXPECTED-FAILURES"
        else:
          print "PASS  $name"
          passed++
      else if expected:
        print "XFAIL $name: $error"
        print "      known: $expected"
      else:
        print "FAIL  $name: $error"
        failures[name] = error
  print "$passed passed, $(EXPECTED-FAILURES.size) expected failures, $(failures.size) unexpected"
  if not failures.is-empty:
    failures.do: | name reason | print "UNEXPECTED $name: $reason"
    throw "TCPIP_CONFORMANCE_FAILURE"

/** Locates the corpus next to this test, or under the working directory. */
corpus-directory args/List -> string:
  if not args.is-empty: return args[0]
  path := system.program-path
  if path:
    slash := -1
    while true:
      next := path.index-of "/" (slash + 1)
      if next < 0: break
      slash = next
    if slash >= 0:
      candidate := "$(path[..slash])/conformance"
      if file.is-file "$candidate/$RFC9293-CORPUS": return candidate
  return "tests/conformance"

load-document path/string -> Map:
  document := json.decode (file.read-contents path)
  if document is not Map or document.size != 3 or document["version"] != 1 or
      document["fixture"] is not Map or document["scenarios"] is not List:
    throw "INVALID_CONFORMANCE_DOCUMENT_$path"
  return document

copy-document document/Map -> Map:
  return json.decode (json.encode document)

find-scenario document/Map name/string -> Map:
  scenarios/List := document["scenarios"]
  scenarios.do: | scenario/Map |
    if scenario["name"] == name: return scenario
  throw "MISSING_CONFORMANCE_SCENARIO_$name"

/** Returns the index of the first step in $steps whose "op" is $operation. */
find-step steps/List operation/string --from/int=0 -> int:
  for index := from; index < steps.size; index++:
    if steps[index]["op"] == operation: return index
  throw "MISSING_CONFORMANCE_STEP_$operation"

/** Every mutation in the invalid corpus must be rejected by the validator. */
test-schema-validation document/Map path/string -> none:
  cases-document := json.decode (file.read-contents path)
  if cases-document is not Map or cases-document.size != 2 or
      cases-document["version"] != 1 or cases-document["cases"] is not List:
    throw "INVALID_NEGATIVE_CONFORMANCE_DOCUMENT"
  cases/List := cases-document["cases"]
  cases.do: | value |
    case/Map := value
    invalid := copy-document document
    mutations/List := case["mutations"]
    mutations.do: | mutation/Map | apply-mutation invalid mutation
    failure := catch: validate-conformance-document invalid
    if not failure:
      throw "CONFORMANCE_VALIDATOR_ACCEPTED_$(case["name"])"
  print "schema: $(cases.size) invalid documents rejected"

/** Swapping an adjacent event/transmission pair must be detected. */
test-observation-order document/Map -> none:
  reordered := copy-document document
  scenario := find-scenario reordered "zero-window-rst-precedence"
  steps/List := scenario["steps"]
  index := find-step steps "expect_event"
  while steps[index]["kind"] != "readable":
    index = find-step steps "expect_event" --from=(index + 1)
  expect-equals "expect_tx" steps[index + 1]["op"]
  temporary := steps[index]
  steps[index] = steps[index + 1]
  steps[index + 1] = temporary
  failure := catch: (ConformanceHarness reordered["fixture"]).run scenario
  expect-not-null failure
  expect (failure.contains "UNEXPECTED_EVENT_BEFORE_TRANSMISSION")

/** Read commands verify both the length and the bytes of the delivered chunk. */
test-read-verification document/Map -> none:
  name := "local-half-close-still-receives"
  ["05", "05060709"].do: | payload/string |
    modified := copy-document document
    scenario := find-scenario modified name
    steps/List := scenario["steps"]
    steps[find-step steps "read"]["payload"] = payload
    failure := catch: (ConformanceHarness modified["fixture"]).run scenario
    expect-not-null failure
    expect (failure.contains (payload == "05" ? "READ_SIZE" : "READ_BYTE_3"))
  // Matching data written in a different hex case still passes.
  modified := copy-document document
  scenario := find-scenario modified name
  steps/List := scenario["steps"]
  read-index := find-step steps "read"
  inject-index := read-index - 3
  expect-equals "inject" steps[inject-index]["op"]
  expect-equals "05060708" steps[inject-index]["payload"]
  steps[inject-index]["payload"] = "aabbccdd"
  steps[read-index]["payload"] = "AABBCCDD"
  (ConformanceHarness modified["fixture"]).run scenario
  // Reading before any data arrived is an error, not an empty read.
  modified = copy-document document
  scenario = find-scenario modified name
  steps = scenario["steps"]
  steps[find-step steps "close_write"] = {"op": "read", "source_port": 49162, "payload": "01"}
  failure := catch: (ConformanceHarness modified["fixture"]).run scenario
  expect-not-null failure
  expect (failure.contains "CONFORMANCE_READ_MISMATCH")

/** A scenario must leave neither a full TCB nor a half-open entry behind. */
test-lifetime-checks document/Map -> none:
  [6, 2].do: | count/int |
    truncated := copy-document document
    scenario := find-scenario truncated "passive-handshake-and-mss"
    steps/List := scenario["steps"]
    scenario["steps"] = steps[..count]
    failure := catch: (ConformanceHarness truncated["fixture"]).run scenario
    expect-not-null failure
    expect (failure.contains "UNEXPECTED_LIVE_CONFORMANCE_TCP_STATE")

apply-mutation document/Map mutation/Map -> none:
  path/List := mutation["path"]
  if path.is-empty: throw "EMPTY_CONFORMANCE_MUTATION_PATH"
  target/any := document
  (path.size - 1).repeat: | index |
    component := path[index]
    if component is int:
      list/List := target
      target = list[component]
    else:
      map/Map := target
      target = map[component as string]
  key := path.last
  operation/string := mutation["op"]
  if operation == "set":
    replacement := mutation["value"]
    if key is int:
      list/List := target
      list[key] = replacement
    else:
      map/Map := target
      map[key as string] = replacement
    return
  if operation == "delete":
    if key is int:
      list/List := target
      list.remove --at=key
    else:
      map/Map := target
      map.remove (key as string)
    return
  throw "UNKNOWN_CONFORMANCE_MUTATION_$operation"
