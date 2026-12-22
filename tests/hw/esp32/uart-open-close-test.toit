// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests opening, closing, and misusing UART ports.

No external wiring is needed.
*/

import expect show *
import uart

import .test
import .variants

PIN1 ::= Variant.CURRENT.unconnected-pin1
PIN2 ::= Variant.CURRENT.unconnected-pin2
PIN3 ::= Variant.CURRENT.connected1-pin1
PIN4 ::= Variant.CURRENT.connected1-pin2

HAMMER-DURATION ::= Duration --s=8

main:
  run-test: test

test:
  test-same-pin
  test-write-without-tx
  test-concurrent-open

test-same-pin:
  expect-throw "INVALID_ARGUMENT": uart.Port --tx=PIN1 --rx=PIN1 --baud-rate=115200
  // The pins are still available.
  port := uart.Port --tx=PIN1 --rx=PIN2 --baud-rate=115200
  port.close

test-write-without-tx:
  port := uart.Port --tx=null --rx=PIN1 --baud-rate=115200
  with-timeout --ms=2_000:
    expect-throw "UNSUPPORTED": port.out.write "hello"
  port.close

/**
Two processes open and close ports as fast as they can.

Occupies ports first, so that the processes compete for a single one. An open may
  only fail because the port is in use.
*/
test-concurrent-open:
  ports := []
  pins := Variant.CURRENT.rmt-resource-test-pins.filter:
    it != PIN1 and it != PIN2 and it != PIN3 and it != PIN4
  error := null
  while not error:
    error = catch: ports.add (uart.Port --tx=null --rx=pins[ports.size] --baud-rate=115200)
  expect-equals "ALREADY_IN_USE" error
  ports.remove-last.close

  spawn:: hammer PIN3 PIN4
  hammer PIN1 PIN2
  // Give the other process time to finish.
  sleep --ms=1_000
  ports.do: it.close

hammer tx/int rx/int:
  opened := 0
  end := Time.monotonic-us + HAMMER-DURATION.in-us
  while Time.monotonic-us < end:
    port/uart.Port? := null
    error := catch: port = uart.Port --tx=tx --rx=rx --baud-rate=115200
    if port:
      opened++
      port.close
    else:
      expect-equals "ALREADY_IN_USE" error
  print "opened $opened times"
  expect opened > 0
