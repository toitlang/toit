// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license in tests/LICENSE.

import cli
import encoding.json
import host.file
import host.pipe

import .fixture-host
import .wiring show WIRES
import ....tools.firmware.nrf-deploy show read-words
import ....tools.firmware.nrf-openocd show TclDebugger

GPIO ::= [0x5084_2500, 0x5084_2800]
ADC ::= 0x5000_e000
BUFFER ::= 0x2007_ff00
TO-NRF ::= "ESP32 -> nRF"
TO-ESP ::= "nRF -> ESP32"

main args/List:
  command := cli.Command "check-wiring"
      --help="Check the ESP32 wiring fixture against nRF5340 registers through OpenOCD."
      --options=[
        cli.OptionString "serial" --required,
        cli.OptionInt "tcl-port" --default=16_666,
        cli.OptionString "report" --required,
      ]
      --run=:: run it
  command.run args

run arguments/cli.Invocation -> none:
  report := {:}
  try:
    check-wiring_ arguments["serial"] arguments["tcl-port"] report
  finally: |is-exception error|
    if is-exception: report["error"] = "$error"
    file.write-contents "$(json.stringify report)\n" --path=arguments["report"]

check-wiring_ serial/string tcl-port/int report/Map -> none:
  fixture := Fixture serial
  try:
    debugger := TclDebugger.connect tcl-port
    try:
      app := Registers debugger
      saved := {:}
      was-running := (debugger.call "nrf53.cpuapp curstate") == "running"
      try:
        debugger.call "halt"
        debugger.call "wait_halt 2000"
        WIRES.do: |wire/List|
          address := pin-address_ wire[1] wire[2]
          saved[address] = app.read address
        digital-passed := check-digital_ app fixture report
        if not digital-passed:
          report["ADC"] = "Skipped: correct digital continuity before driving DAC outputs"
          throw "Digital continuity failed"
        if not check-adc_ app fixture report: throw "ADC wiring check failed"
      finally:
        try:
          fixture.command "IDLE"
        finally:
          saved.do: |address/int value/int| app.write address value
          if was-running: debugger.call "resume"
    finally:
      debugger.close
  finally: |is-exception _|
    if is-exception:
      catch: fixture.close
    else:
      fixture.close

pin-address_ port/int pin/int -> int:
  return GPIO[port] + 0x200 + 4 * pin

check-digital_ app/Registers fixture/Fixture report/Map -> bool:
  all-bits := (1 << WIRES.size) - 1
  patterns := [0, all-bits] + (List WIRES.size: 1 << it) + (List WIRES.size: all-bits ^ (1 << it))
  passed := true
  [TO-NRF, TO-ESP].do: |direction/string|
    failures := []
    fixture.command "IDLE"
    patterns.do: |mask/int|
      WIRES.size.repeat: |index/int|
        wire/List := WIRES[index]
        pull := 0
        if direction == TO-ESP: pull = mask & (1 << index) != 0 ? 12 : 4
        app.write (pin-address_ wire[1] wire[2]) pull
      if direction == TO-NRF: fixture.command "PATTERN $mask"
      sleep --ms=30
      observed := 0
      if direction == TO-NRF:
        inputs := GPIO.map: app.read it + 0x10
        WIRES.size.repeat: |index/int|
          wire/List := WIRES[index]
          observed |= ((inputs[wire[1]] >> wire[2]) & 1) << index
      else:
        values := fixture.read-pins
        WIRES.size.repeat: |index/int|
          pin/int := WIRES[index][3]
          if not values.contains pin: throw "Missing ESP32 readback on GPIO$pin"
          observed |= values[pin] << index
      if observed != mask:
        wrong := []
        WIRES.size.repeat: |index/int|
          if (observed ^ mask) & (1 << index) != 0: wrong.add WIRES[index][0]
        failures.add {"expected": mask, "observed": observed, "wires": wrong}
    report[direction] = {"patterns": patterns.size, "failures": failures}
    pipe.print-to-stdout "$direction: $(patterns.size - failures.size)/$patterns.size patterns passed"
    failures.do: pipe.print-to-stdout "  $(json.stringify it)"
    if not failures.is-empty: passed = false
  fixture.command "IDLE"
  return passed

check-adc_ app/Registers fixture/Fixture report/Map -> bool:
  if (app.read ADC + 0x500) != 0 or (app.read ADC + 0x400) != 0:
    throw "SAADC already active"
  subscriptions := List 4: 0x80 + 4 * it
  events := List 22: 0x100 + 4 * it
  publications := List 22: 0x180 + 4 * it
  channels := List 32: 0x510 + 4 * it
  offsets := subscriptions + events + publications + [0x300, 0x500] +
      channels + [0x5f0, 0x5f4, 0x5f8, 0x62c, 0x630]
  saved := {:}
  offsets.do: saved[it] = app.read ADC + it
  scratch := app.read BUFFER
  results := []
  report["ADC"] = results
  try:
    WIRES.do: |wire/List| app.write (pin-address_ wire[1] wire[2]) 2
    (subscriptions + publications + [0x300]).do: app.write (ADC + it) 0
    8.repeat: |channel/int|
      base := ADC + 0x510 + 16 * channel
      app.write base (channel < 2 ? channel + 1 : 0)
      app.write (base + 4) 0
      // Select 40 us acquisition, gain 1/6, and 0.6 V internal reference.
      app.write (base + 8) (5 << 16)
    [
      [0x5f0, 2], [0x5f4, 0], [0x5f8, 0], [0x62c, BUFFER], [0x630, 2], [0x500, 1],
    ].do: |pair/List| app.write (ADC + pair[0]) pair[1]
    app.write (ADC + 0x110) 0
    app.write (ADC + 0x0c) 1
    app.wait-adc 0x110
    [0, 500, 1_000, 1_500, 2_000, 2_500, 3_000].do: |first/int|
      second := 3_000 - first
      requested := [first, second]
      fixture.command "DAC $first $second"
      sleep --ms=50
      [0x100, 0x104, 0x114].do: app.write (ADC + it) 0
      app.write ADC 1
      app.wait-adc 0x100
      app.write (ADC + 4) 1
      app.wait-adc 0x104
      if (app.read ADC + 0x634) != 2: throw "Unexpected SAADC sample count"
      raw := app.read BUFFER
      measured := [millivolts_ (raw & 0xffff), millivolts_ ((raw >> 16) & 0xffff)]
      passed := (requested[0] - measured[0]).abs <= 200 and (requested[1] - measured[1]).abs <= 200
      results.add {"requested_mV": requested, "measured_mV": measured, "passed": passed}
      pipe.print-to-stdout "DAC $requested mV -> ADC $measured mV: $(passed ? "PASS" : "FAIL")"
      app.write (ADC + 8) 1
      app.wait-adc 0x114
  finally:
    try:
      fixture.command "IDLE"
    finally:
      app.write (ADC + 8) 1
      app.write (ADC + 0x500) 0
      saved.do: |offset/int value/int| app.write (ADC + offset) value
      app.write BUFFER scratch
  return results.every: it["passed"]

millivolts_ value/int -> float:
  signed := value < 0x8000 ? value : value - 0x1_0000
  return (signed * 36_000.0 / 4_096).round / 10.0

class Registers:
  debugger_/TclDebugger

  constructor .debugger_:

  read address/int -> int:
    return with-timeout --ms=5_000: (read-words debugger_ address 1)[0]

  write address/int value/int -> none:
    with-timeout --ms=5_000: debugger_.call "nrf53.cpuapp write_memory $address 32 {$value}"

  wait-adc offset/int -> none:
    deadline := Time.monotonic-us + 3_000_000
    while (read ADC + offset) == 0:
      if Time.monotonic-us >= deadline: throw "Timed out on SAADC event $(%x offset)"
      sleep --ms=10
