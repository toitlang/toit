// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license in tests/LICENSE.

import cli
import host.pipe

import .fixture-host

TEARDOWN ::= "VM teardown complete"
BOOT ::= "[toit] Zephyr VM starting"
RUN-ERROR ::= "[toit] VM exited: reason=4 value="
RETRY ::= "[toit] restarting after VM error in 1000 ms"
SYSTEM-ON ::= "[toit] System ON sleep for "
SYSTEM-OFF ::= "[toit] System OFF wake-pin="
WAKE-SEPARATOR ::= "\x1f"

main args/List:
  command := cli.Command "check-gpio"
      --help="Run a paired nRF5340 test with acknowledgements from the wired ESP32 fixture."
      --options=[
        cli.OptionString "esp-serial" --required,
        cli.OptionString "nrf-serial" --required,
        cli.OptionString "image" --default="$REPOSITORY-DIR/build/zephyr-nrf5340/zephyr/zephyr.bin",
        cli.OptionString "log-dir" --default="$REPOSITORY-DIR/build/nrf5340-gpio",
        cli.OptionString "expect" --default="NRF5340 GPIO PASS",
        cli.OptionString "require-marker" --multi,
        cli.Flag "native" --help="Run a native probe without VM teardown.",
        cli.OptionInt "release-pin" --default=13,
        cli.OptionInt "seconds" --default=45,
        cli.Flag "allow-reboots",
        cli.OptionString "boot-marker" --default=BOOT,
        cli.OptionInt "expected-vm-error" --multi,
        cli.OptionInt "error-release-pin" --multi,
        cli.OptionString "wake-on" --multi --type="MARKER COMMAND"
            --help="Wait 500 ms after MARKER, then send COMMAND to the fixture.",
        cli.OptionInt "sleep-release-pin" --multi,
        cli.OptionInt "min-sleep-ms" --default=0,
        cli.OptionString "cleanup-command" --multi,
        cli.OptionString "toit" --default=sdk-executable,
      ] + openocd-options
      --run=:: run it
  command.run (normalize-wake-arguments args)

normalize-wake-arguments args/List -> List:
  normalized := []
  index := 0
  while index < args.size:
    arg/string := args[index++]
    if arg == "--wake-on":
      if index + 1 >= args.size or args[index].starts-with "--" or args[index + 1].starts-with "--":
        throw "--wake-on requires a marker and a command"
      arg = "--wake-on=$(args[index])$WAKE-SEPARATOR$(args[index + 1])"
      index += 2
    normalized.add arg
  return normalized

run invocation/cli.Invocation -> none:
  require-distinct-ports invocation["esp-serial"] invocation["nrf-serial"]
  if invocation["seconds"] <= 0 or invocation["min-sleep-ms"] < 0: throw "Invalid timeout"
  run := PairedRun invocation
  fixture := Fixture invocation["esp-serial"]
  try:
    run.execute fixture
  finally: |is-exception _|
    if is-exception:
      catch: fixture.close
    else:
      fixture.close

class PairedRun:
  arguments_/cli.Invocation
  expect_/string
  allow-reboots_/bool
  missing-markers_/Set
  expected-errors_/List
  wake-commands_/List
  boot-marker_/string
  passed_ := false
  teardown_ := false
  sequence_ := 1
  requests_ := 0
  boots_ := 0
  error-pending_ := false
  restart-at_/int? := null
  sleep-at_/int? := null

  constructor .arguments_:
    expect_ = arguments_["expect"]
    boot-marker_ = arguments_["boot-marker"]
    allow-reboots_ = arguments_["allow-reboots"]
    missing-markers_ = {}
    arguments_["require-marker"].do: missing-markers_.add it
    expected-errors_ = arguments_["expected-vm-error"]
    wake-commands_ = arguments_["wake-on"].map: |arg/string|
      pair := arg.split WAKE-SEPARATOR
      if pair.size != 2 or pair[0].is-empty or pair[1].is-empty:
        throw "--wake-on requires a marker and a command"
      pair

  execute fixture/Fixture -> none:
    if allow-reboots_:
      // Outputs retain the test phase across nRF resets.
      [13, 32, 33].do: fixture.command "CONFIG $it OUT 0"
    fixture.command "CONFIG 27 OUT 0"
    stop := arguments_["native"] ? expect_ : TEARDOWN
    executable/string := arguments_["toit"]
    command := [
      executable, "tool", "firmware", "flash",
      "--binary=$(arguments_["image"])",
      "--port=$(arguments_["nrf-serial"])",
      "--log-dir=$(arguments_["log-dir"])",
      "--expect=$expect_", "--seconds=$(arguments_["seconds"])",
      "--stop-after=$stop",
    ] + (openocd-arguments arguments_)
    if allow-reboots_: command.add "--stop-after-expected"
    child := pipe.fork executable command --create-stdout
    output/pipe.Stream := child.stdout
    try:
      with-timeout --ms=(arguments_["seconds"] + 180) * 1_000:
        while line := output.in.read-line:
          pipe.print-to-stdout line
          on-line_ line.trim fixture
        child.wait
        if child.exit-code != 0: throw "Firmware flash or console capture failed"
    finally:
      try:
        finish-child child --grace-ms=10_000
      finally:
        output.close

    if not passed_ or (not arguments_["native"] and not teardown_):
      throw "Missing pass or teardown evidence for $expect_"
    if not missing-markers_.is-empty: throw "Missing required console markers: $missing-markers_"
    if not expected-errors_.is-empty or error-pending_: throw "Missing expected VM error or recovery boot"
    if not wake-commands_.is-empty: throw "Missing expected power-off markers"
    if sleep-at_ != null: throw "Timed sleep did not reboot"
    arguments_["cleanup-command"].do: fixture.command it
    fixture.check-released [arguments_["release-pin"]] "Process teardown left an nRF output driving high"
    summary := allow-reboots_ ? ", $boots_ boots observed" : ""
    pipe.print-to-stdout "Paired test PASS ($requests_ fixture requests, output released$summary)"

  on-line_ line/string fixture/Fixture -> none:
    missing-markers_.to-list.do: |marker/string|
      if line.contains marker: missing-markers_.remove marker
    if line.contains "Zephyr boot program failed:": throw "Target test raised an exception"
    count-sleep_ line fixture
    if not wake-commands_.is-empty and line.contains wake-commands_[0][0]:
      command/string := (wake-commands_.remove --at=0)[1]
      sleep --ms=500
      fixture.command command
      pipe.print-to-stdout "Wake command after 500 ms: $command"
    error-index := line.index-of RUN-ERROR
    if error-index >= 0:
      code := int.parse line[error-index + RUN-ERROR.size..]
      if expected-errors_.is-empty or code != (expected-errors_.remove --at=0):
        throw "Unexpected target VM error: $code"
      error-pending_ = true
    if line.contains TEARDOWN and error-pending_:
      fixture.check-released arguments_["error-release-pin"] "VM error teardown left a peripheral pin driven"
      pipe.print-to-stdout "Error teardown released peripheral pins PASS"
    if line.contains RETRY:
      if not error-pending_: throw "Restart without an expected VM error"
      restart-at_ = Time.monotonic-us
    if allow-reboots_ and line.contains boot-marker_: observe-boot_ fixture
    if line.starts-with "GPIO REQUEST ": acknowledge_ line fixture
    passed_ = passed_ or line.contains expect_
    teardown_ = teardown_ or line.contains TEARDOWN

  count-sleep_ line/string fixture/Fixture -> none:
    timed := line.contains SYSTEM-ON
    if timed: sleep-at_ = Time.monotonic-us
    if not timed and not line.contains SYSTEM-OFF: return
    pins/List := arguments_["sleep-release-pin"]
    if pins.is-empty: return
    fixture.check-released pins "VM teardown left a peripheral pin driven before sleep"
    pipe.print-to-stdout "Sleep teardown released peripheral pins PASS"

  observe-boot_ fixture/Fixture -> none:
    if started := sleep-at_:
      elapsed := (Time.monotonic-us - started) / 1_000
      if elapsed < arguments_["min-sleep-ms"]: throw "Timed sleep was too short: $(elapsed)ms"
      pipe.print-to-stdout "Timed sleep before reboot: $(elapsed)ms"
      sleep-at_ = null
    if error-pending_:
      if restart-at_ == null or Time.monotonic-us - restart-at_ < 700_000:
        throw "Missing VM error restart backoff"
      error-pending_ = false
      restart-at_ = null
    boots_++
    sequence_ = 1
    teardown_ = false
    fixture.command "CONFIG 27 OUT 0"

  acknowledge_ line/string fixture/Fixture -> none:
    fields := line.split " "
    if fields.size < 4: throw "Malformed GPIO request: $line"
    sequence := int.parse fields[2]
    if sequence != sequence_: throw "Unexpected request sequence: $sequence"
    sequence_++
    requests_++
    if fields[3] == "CHECK":
      if fields.size != 6: throw "Malformed GPIO check: $line"
      pin := int.parse fields[4]
      expected := int.parse fields[5]
      values := fixture.read-pins
      if not values.contains pin or values[pin] != expected:
        throw "GPIO mismatch: $line, ESP32 reports $values"
    else:
      fixture.command (fields[3..].join " ")
    fixture.command "CONFIG 27 OUT $(sequence & 1)"
