// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license in tests/LICENSE.

import cli
import encoding.json
import fs
import host.file
import host.pipe

import .fixture-host
import .fixture-partitions show backup-partitions
import ....tools.firmware.nrf-deploy show DeploymentFirmware scan-storage
import ....tools.firmware.nrf-openocd show OpenOcd

// Source stem, expected marker suffix, release pin, capture seconds, cleanup.
SUITES ::= {
  "gpio": ["gpio", "GPIO", 13, 60, []],
  "uart": ["uart", "UART", 32, 90, []],
  "uart-flow": ["uart-flow", "UART FLOW", 18, 90, []],
  "i2c": ["i2c", "I2C", 21, 120, ["I2C_CHECK 1024", "I2C_CLOSE"]],
  "i2c-read": ["i2c-read", "I2C READ", 21, 90, []],
  "spi": ["spi", "SPI", 4, 120, ["SPI_CHECK"]],
  "adc": ["adc", "ADC", 13, 90, ["IDLE"]],
  "pwm": ["pwm-paired", "PWM PAIRED", 13, 180, ["PWM_RELEASE 13", "PWM_RELEASE 32", "PWM_RELEASE 18", "PWM_RELEASE 23"]],
}

main args/List:
  command := cli.Command "check-peripherals"
      --help="Package and run the wired nRF5340 suites, then restore normal application firmware."
      --options=[
        cli.OptionString "toit" --required --help="SDK matching the envelope.",
        cli.OptionString "envelope" --required,
        cli.OptionString "log-dir" --required --help="New evidence directory.",
        cli.OptionString "tests" --multi --split-commas
            --help="Select suites by name. Defaults to all suites.",
        cli.Flag "prepare-only",
        cli.OptionString "restore-image",
        cli.OptionString "esp-serial",
        cli.OptionString "nrf-serial",
      ] + openocd-options
      --run=:: run it
  command.run (normalize-tests_ args)

normalize-tests_ args/List -> List:
  // Accept the original --tests name1 name2 spelling as well as repeated options.
  result := []
  index := 0
  while index < args.size:
    argument/string := args[index++]
    if argument == "--tests":
      if index >= args.size or args[index].starts-with "-": throw "--tests requires a suite name"
      while index < args.size and not args[index].starts-with "-":
        result.add "--tests=$(args[index++])"
    else:
      result.add argument
  return result

run arguments/cli.Invocation -> none:
  prepare-only/bool := arguments["prepare-only"]
  if not prepare-only:
    if not (arguments["restore-image"] and arguments["esp-serial"] and arguments["nrf-serial"]):
      throw "Hardware runs require --restore-image, --esp-serial and --nrf-serial"
    require-distinct-ports arguments["esp-serial"] arguments["nrf-serial"]
  runner := PeripheralRun arguments
  runner.prepare
  if not prepare-only: runner.qualify

class PeripheralRun:
  arguments_/cli.Invocation
  host_/string
  output_/string
  suites_/List
  records_/Map := {:}
  errors_/List := []
  result_/Map

  constructor .arguments_:
    host_ = fs.to-absolute arguments_["toit"]
    output_ = fs.to-absolute arguments_["log-dir"]
    selected/List := arguments_["tests"]
    suites_ = selected.is-empty ? SUITES.keys : (set-from-list_ selected).to-list
    suites_.do: |name/string|
      if not SUITES.contains name: throw "Unknown suite: $name"
    result_ = {"passed": false, "prepared": false, "suites": records_, "errors": errors_}

  prepare -> none:
    create-output-directory output_
    try:
      base := "$output_/system.envelope"
      frozen := file.read-contents arguments_["envelope"]
      file.write-contents frozen --path=base
      metadata := json.parse (pipe.backticks (firmware_ base ["show", "--output-format=json"]))
      if metadata["kind"] != "zephyr" or metadata["envelope-format-version"] != 1003:
        throw "Peripheral qualification requires an application-only Zephyr envelope"
      result_["sdk_version"] = metadata["sdk-version"]
      result_["input_envelope_sha256"] = digest frozen
      containers := metadata["containers"]
      if containers is Map: containers = containers.keys
      (containers as List).do: |name/string|
        if name == "system": continue.do
        // Use a count in the log filename so names from the envelope never become paths.
        command_ "remove-$(containers.index-of name)" (firmware_ base ["container", "uninstall", name])
      suites_.do: |name/string|
        stem/string := SUITES[name][0]
        marker/string := SUITES[name][1]
        source := "$FIXTURE-DIR/$(stem)-nrf5340.toit"
        snapshot := "$output_/$(name).snapshot"
        packaged := "$output_/$(name).envelope"
        image := "$output_/$(name).bin"
        command_ "$(name)-compile" [host_, "compile", "-s", "-o", snapshot, source]
        command_ "$(name)-package" (firmware_ base ["container", "install", name, snapshot, "-o", packaged])
        command_ "$(name)-extract" (firmware_ packaged ["extract", "-o", image])
        records_[name] = {
          "passed": false,
          "status": "prepared",
          "source": "tests/hw/nrf5340/$(stem)-nrf5340.toit",
          "source_sha256": digest (file.read-contents source),
          "image_sha256": digest (file.read-contents image),
          "marker": "NRF5340 $marker PASS",
        }
      result_["prepared"] = true
    finally: |is-exception error|
      if is-exception: errors_.add "$error"
      save_
    pipe.print-to-stdout "Packaged $records_.size peripheral suites against $(result_["sdk_version"])"

  qualify -> none:
    restore := "$output_/restore.bin"
    restore-data := file.read-contents arguments_["restore-image"]
    file.write-contents restore-data --path=restore
    target := DeploymentFirmware restore-data
    geometry := target.geometry
    suites_.do: |name/string|
      suite := DeploymentFirmware (file.read-contents "$output_/$(name).bin")
      if suite.sdk != target.sdk or
          suite.geometry.code-address != geometry.code-address or suite.geometry.code-size != geometry.code-size or
          suite.geometry.storage-address != geometry.storage-address or suite.geometry.storage-size != geometry.storage-size or
          suite.geometry.settings-address != geometry.settings-address or suite.geometry.settings-size != geometry.settings-size:
        throw "The restore image and the fixture image '$name' must use the same SDK and partitions"
    result_["restore_image_sha256"] = digest restore-data
    openocd := OpenOcd
        --executable=arguments_["openocd"]
        --config=arguments_["openocd-config"]
        --scripts=arguments_["openocd-scripts"]
    before := backup-partitions openocd geometry output_ "before"
    active := (scan-storage before[1] target.sdk geometry).any:
      it["kind"] == "program" and it["compatible"] and (it["flags"] & 1) != 0
    if active: throw "Remove the fixture's installed auto-start containers before running wired qualification"
    result_["before_sha256"] = {"settings": digest before[0], "storage": digest before[1]}
    save_
    pipe.print-to-stdout "Persistent partitions backed up"
    try:
      suites_.do: |name/string| run-suite_ name
    finally:
      // Restore both after success and after a failed suite. Persistent
      // partitions are read back for comparison, never overwritten.
      error := catch:
        pipe.print-to-stdout "Restoring normal application"
        command_ "restore" ([
          host_, "tool", "firmware", "flash", "--binary=$restore",
          "--port=$(arguments_["nrf-serial"])", "--log-dir=$output_/restoration",
          "--expect=[toit] Zephyr VM starting", "--seconds=5",
        ] + (openocd-arguments arguments_))
        result_["restored"] = true
        after := backup-partitions openocd geometry output_ "after"
        result_["settings_preserved"] = before[0] == after[0]
        result_["storage_preserved"] = before[1] == after[1]
        if not (result_["settings_preserved"] and result_["storage_preserved"]):
          throw "Persistent partitions changed during peripheral qualification"
      if error: errors_.add "Restoration/verification: $error"
      result_["passed"] = errors_.is-empty and (records_.values.every: it["passed"])
      save_
    if not result_["passed"]: throw "Peripheral qualification failed; see $output_/summary.json"
    pipe.print-to-stdout "All selected peripheral suites passed; normal firmware restored and persistent data preserved"

  run-suite_ name/string -> none:
    pipe.print-to-stdout "Running $name"
    record/Map := records_[name]
    spec/List := SUITES[name]
    record["status"] = "running"
    save_
    command := [
      host_, "run", "$FIXTURE-DIR/check-gpio.toit", "--", "--toit=$host_",
      "--esp-serial=$(arguments_["esp-serial"])", "--nrf-serial=$(arguments_["nrf-serial"])",
      "--image=$output_/$(name).bin", "--log-dir=$output_/$name",
      "--expect=$(record["marker"])", "--release-pin=$(spec[2])", "--seconds=$(spec[3])",
    ] + (openocd-arguments arguments_)
    spec[4].do: command.add "--cleanup-command=$it"
    try:
      command_ "$(name)-run" command --timeout-ms=(spec[3] + 200) * 1_000
      log := (file.read-contents "$output_/$(name)-run.log").to-string
      prefix := "Paired test PASS ("
      suffix := " fixture requests, output released"
      start := log.index-of prefix
      if start < 0 or not log.contains record["marker"] or not log.contains "VM teardown complete":
        throw "Missing completion evidence for $name"
      rest := log[start + prefix.size..]
      end := rest.index-of suffix
      if end < 0: throw "Missing fixture request count for $name"
      requests := int.parse rest[..end]
      record["fixture_requests"] = requests
      record["status"] = "passed"
      record["passed"] = true
      pipe.print-to-stdout "$name PASS ($requests fixture requests)"
    finally: |is-exception error|
      if is-exception:
        record["status"] = "failed"
        errors_.add "$error"
      save_

  command_ label/string command/List --timeout-ms/int=120_000 -> none:
    log := "$output_/$(label).log"
    if (run-logged command log --timeout-ms=timeout-ms) != 0:
      throw "$label failed; see $log"

  firmware_ envelope/string command/List -> List:
    return [host_, "tool", "firmware", "--envelope=$envelope"] + command

  save_ -> none:
    file.write-contents "$(json.stringify result_)\n" --path="$output_/summary.json"

set-from-list_ values/List -> Set:
  result := {}
  values.do: result.add it
  return result
