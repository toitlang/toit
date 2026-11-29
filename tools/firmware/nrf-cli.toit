// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by the LGPL-2.1 license in LICENSE.

import cli
import crypto.sha256
import encoding.hex
import encoding.json
import host.directory
import host.file
import uuid show Uuid

import .host-serial
import .nrf-deploy as deploy
import .nrf-flash as flash
import .nrf-openocd

openocd-options -> List:
  return [
    cli.OptionPath "openocd" --help="Override the bundled OpenOCD executable.",
    cli.OptionPath "openocd-config" --help="Override the nRF5340 OpenOCD configuration.",
    cli.OptionPath "openocd-scripts" --help="Override the OpenOCD scripts directory.",
    cli.OptionPath "log-dir" --help="Keep SWD logs and validated binaries in this directory.",
    cli.OptionString "expect" --help="Require a marker from the serial console.",
    cli.OptionString "seconds" --help="Limit serial console capture to this many seconds.",
  ]

flash-options -> List:
  return openocd-options + [
    cli.OptionPath "binary" --help="Flash an nRF5340 application binary or two-core TAR bundle.",
    cli.OptionPath "network-image" --help="Supply a matching network binary when flashing a raw application.",
    cli.OptionInt "adapter-speed" --default=250 --help="Set the nRF5340 SWD clock in kHz.",
    cli.OptionString "stop-after" --help="End the nRF5340 serial capture at this marker.",
    cli.Flag "stop-after-expected" --help="Wait for --expect before honoring --stop-after.",
  ]

flash-firmware invocation/cli.Invocation images/flash.FlashImages -> none:
  ui := invocation.cli.ui
  port := invocation["port"]
  expected := invocation["expect"]
  stop := invocation["stop-after"]
  gated := invocation["stop-after-expected"] or false
  seconds := capture-timeout_ invocation --default=15
  if (expected or stop) and not port: throw "Console markers require --port"
  if (expected or stop) and seconds == 0: throw "Console markers require a positive capture duration"
  if gated and (not stop or not expected):
    throw "--stop-after-expected requires --stop-after and --expect"
  if invocation["config"] or invocation["partitions"] or not invocation["partition"].is-empty:
    throw "ESP32 configuration and partition options do not apply to nRF5340"
  speed := invocation["adapter-speed"]
  if speed <= 0: throw "Adapter speed must be positive"
  openocd := openocd_ invocation
  log-dir := invocation["log-dir"] or "build/nrf5340"
  with-console_ port invocation["baud"]: |console/HostSerial?|
    images.program openocd log-dir --adapter-speed=speed
    if console:
      capture_ console "$log-dir/console.log" seconds
          --expected=expected
          --stop=stop
          --gated=gated
          --echo=(not ui.wants-structured)
  if ui.wants-structured:
    ui.emit --result {"log_dir": directory.realpath log-dir}

deploy-command -> cli.Command:
  return cli.Command "deploy"
      --help="Manage nRF5340 containers in application flash through OpenOCD."
      --options=(openocd-options + [
        cli.OptionPath "firmware" --required --help="Exact running nRF5340 application binary.",
        cli.OptionPath "port" --short-name="p" --help="Identified nRF5340 serial console device.",
        cli.OptionInt "baud" --help="Serial console speed. Defaults to 115200 baud.",
      ])
      --subcommands=[
        cli.Command "list"
            --help="Verify firmware and list the storage allocations."
            --run=:: deploy-to-device_ it,
        cli.Command "install"
            --help="Install a relocatable 32-bit Toit image."
            --options=[
              cli.Flag "run-boot" --default=true --help="Run the container on boot.",
              cli.Flag "critical" --default=false --help="Mark the container as critical.",
              cli.OptionString "data" --default="0" --help="Set unsigned 32-bit container metadata.",
            ]
            --rest=[cli.OptionPath "image" --required]
            --run=:: |invocation| deploy-to-device_ invocation --image=invocation["image"],
        cli.Command "uninstall"
            --help="Remove an installed container by UUID."
            --rest=[cli.OptionString "identity" --required]
            --run=:: |invocation| deploy-to-device_ invocation --identity=invocation["identity"],
      ]

deploy-to-device_ invocation/cli.Invocation
    --image/string?=null --identity/string?=null -> none:
  ui := invocation.cli.ui
  exception := catch:
    if invocation["envelope"]: throw "Use --firmware for deployment"
    port := invocation["port"]
    expected := invocation["expect"]
    if expected and (not port or not (image or identity)):
      throw "--expect requires --port and a deployment operation that resets the target"
    seconds := capture-timeout_ invocation --default=10
    if expected and seconds == 0: throw "Console markers require a positive capture duration"
    firmware := flash.read-firmware invocation["firmware"] flash.APPLICATION-FLASH-SIZE
    target := deploy.DeploymentFirmware firmware
    install/deploy.DeploymentImage? := null
    uninstall/Uuid? := null
    flags := 0
    data := 0
    if image:
      if invocation["run-boot"]: flags |= 1
      if invocation["critical"]: flags |= 2
      data-value := invocation["data"]
      data = data-value.starts-with "0x"
          ? (int.parse data-value[2..] --radix=16)
          : (int.parse data-value)
      if not 0 <= data <= 0xffffffff: throw "--data must be an unsigned 32-bit integer"
      encoded := flash.read-firmware image (target.geometry.registry-capacity / 128 * 132)
      install = deploy.DeploymentImage encoded target.sdk target.geometry
    if identity: uninstall = Uuid.parse identity
    openocd := openocd_ invocation
    logs := invocation["log-dir"] or "build/nrf5340-deploy"
    directory.mkdir --recursive logs
    absolute := directory.realpath logs
    tcl-path absolute
    run-dir := directory.mkdtemp "$absolute/run-"
    reference := "$run-dir/firmware-reference.bin"
    file.write-contents firmware --path=reference
    result/Map := {:}
    error := catch:
      with-console_ port invocation["baud"]: |console/HostSerial?|
        result = openocd.with-debugger "$run-dir/openocd.log": |debug/Debugger|
          deploy.operate debug reference target.sdk target.geometry run-dir
              --install=install
              --uninstall=uninstall
              --flags=flags
              --data=data
        result["log_dir"] = run-dir
        result["sdk_uuid"] = target.sdk.stringify
        result["firmware_sha256"] = hex.encode (sha256.sha256 firmware)
        file.write-contents (json.encode result) --path="$run-dir/result.json"
        if console:
          capture_ console "$run-dir/console.log" seconds
              --expected=expected
              --stop=expected
              --echo=(not ui.wants-structured)
    if error:
      file.write-contents (json.encode {"error": "$error"}) --path="$run-dir/error.json"
      halt := (file.is-file "$run-dir/not-resumed.txt") ? "; target was not resumed" : ""
      throw "$error$halt; logs=$run-dir"
    if ui.wants-structured:
      ui.emit --result result
    else:
      ui.emit --result "$(result["action"]): verified; changed=$(result["changed"]); logs=$run-dir"
      result["allocations"].do: |allocation/Map|
        kind := allocation["kind"]
        id := allocation["id"]
        address := allocation["address"]
        size := allocation["size"]
        stored-flags := allocation["flags"]
        compatible := allocation["compatible"]
        ui.emit --result "$kind $id 0x$(%x address) $size bytes flags=0x$(%02x stored-flags) compatible=$compatible"
  if exception: ui.abort "$exception"

openocd_ invocation/cli.Invocation -> OpenOcd:
  return OpenOcd
      --executable=invocation["openocd"]
      --config=invocation["openocd-config"]
      --scripts=invocation["openocd-scripts"]

capture-timeout_ invocation/cli.Invocation --default/int -> int:
  seconds := invocation["seconds"]
  if not seconds: return default * 1000
  value := float.parse seconds
  if not 0 <= value < ((int.MAX - Time.monotonic-us) / 1_000_000): throw "--seconds must be a nonnegative duration"
  return (value * 1000).to-int

with-console_ port/string? baud/int? [block]:
  if baud and not port: throw "--baud requires --port for nRF5340"
  if not port: return block.call null
  console := HostSerial port --baud=(baud or 115200)
  try:
    console.discard-input
    return block.call console
  finally:
    console.close

capture_ console/HostSerial log-path/string milliseconds/int
    --expected/string?=null --stop/string?=null --gated/bool=false --echo/bool=true -> none:
  seen := not expected
  log := file.Stream.for-write log-path
  try:
    if milliseconds > 0:
      exception := catch:
        with-timeout --ms=milliseconds:
          while line := console.read-line:
            log.out.write "$line\n"
            if echo: print line
            if expected and line.contains expected: seen = true
            if stop and line.contains stop and (not gated or seen): break
      if exception and exception != DEADLINE-EXCEEDED-ERROR: throw exception
    if not seen: throw "Missing expected console marker: $expected"
  finally:
    log.close
