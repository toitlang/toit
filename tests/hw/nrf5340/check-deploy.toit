// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license in tests/LICENSE.

import cli
import encoding.json
import fs
import host.directory
import host.file
import host.pipe
import uuid show Uuid

import .fixture-host
import ....tools.firmware.nrf-deploy as deploy
import ....tools.firmware.nrf-openocd show Debugger OpenOcd

INTERRUPTED ::= "Injected interruption before storage header commit"

main args/List:
  command := cli.Command "check-deploy"
      --help="Verify SWD deployment against an already-flashed system-only nRF5340 image."
      --options=[
        cli.OptionString "firmware" --required,
        cli.OptionString "serial" --required,
        cli.OptionString "log-dir" --default="$REPOSITORY-DIR/build/nrf5340-deploy/check",
        cli.OptionString "toit" --default=sdk-executable,
      ] + openocd-options
      --run=:: |arguments| (DeployCheck arguments).run
  command.run args

class DeployCheck:
  arguments_/cli.Invocation
  host_/string
  firmware_/string
  output_/string
  target_/deploy.DeploymentFirmware

  constructor .arguments_:
    host_ = arguments_["toit"]
    firmware_ = fs.to-absolute arguments_["firmware"]
    output_ = fs.to-absolute arguments_["log-dir"]
    target_ = deploy.DeploymentFirmware (file.read-contents firmware_)

  run -> none:
    directory.mkdir --recursive output_
    images := prepare_
    first/deploy.DeploymentImage := images["v1"]
    second/deploy.DeploymentImage := images["v2"]

    // A previous interrupted test may have left a test program installed.
    command_ "cleanup-v1" ["uninstall", first.id.stringify]
    command_ "cleanup-v2" ["uninstall", second.id.stringify]
    baseline := command_ "baseline" ["list"]
    baseline-bytes := storage_ baseline
    own-data := ["flash:bucket", "flash:region"].map:
      (Uuid.uuid5 it "nrf-deploy").stringify
    preserved := baseline["allocations"].filter: not own-data.contains it["id"]

    wrong := file.read-contents "$output_/v1.image"
    wrong[36] ^= 1
    file.write-contents wrong --path="$output_/wrong-sdk.image"
    command_ "wrong-sdk" ["install", "$output_/wrong-sdk.image"] --failure="SDK does not match"
    if file.is-directory "$output_/wrong-sdk": throw "SDK rejection contacted the target"
    wrong-firmware := file.read-contents firmware_
    wrong-firmware[0x100] ^= 1
    wrong-path := "$output_/wrong-firmware.bin"
    file.write-contents wrong-firmware --path=wrong-path
    command_ "wrong-firmware" ["list"] --reference=wrong-path --failure="Error:"

    interrupt_ first
    after-fault := command_ "after-interruption" ["list"]
    if (after-fault["allocations"].any: it["id"] == first.id.stringify):
      throw "Interrupted upload became visible"
    pipe.print-to-stdout "Interrupted upload remained unpublished PASS"

    first-install := command_ "install-v1" ["install", "$output_/v1.image"] --expect="NRF5340 DEPLOY v1 PASS"
    again := command_ "repeat-v1" ["install", "$output_/v1.image"] --expect="NRF5340 DEPLOY v1 PASS"
    if not first-install["changed"] or again["changed"] or first-install["address"] != again["address"] or
        again["storage_before_sha256"] != again["storage_after_sha256"]:
      throw "Install or idempotent reinstall changed unexpected storage"
    command_ "changed-flags" ["install", "$output_/v1.image", "--critical"] --failure="different content or flags"
    command_ "no-space" ["install", "$output_/large.image"] --failure="No contiguous space"
    removed := command_ "remove-v1" ["uninstall", first.id.stringify]
    removed-again := command_ "remove-v1-again" ["uninstall", first.id.stringify]
    if not removed["changed"] or removed-again["changed"]: throw "Uninstall was not idempotent"
    second-install := command_ "install-v2" ["install", "$output_/v2.image"] --expect="NRF5340 DEPLOY v2 PASS"
    if not second-install["changed"]: throw "Second application was not installed"
    command_ "remove-v2" ["uninstall", second.id.stringify]

    final := command_ "final" ["list"]
    final-bytes := storage_ final
    preserved.do: |allocation/Map|
      start/int := allocation["offset"]
      at := start + allocation["size"]
      if final-bytes[start..at] != baseline-bytes[start..at]:
        throw "Changed unrelated allocation $(allocation["id"])"
    identifiers := [first.id.stringify, second.id.stringify]
    if (final["allocations"].any: identifiers.contains it["id"]):
      throw "Test images remain installed"
    pipe.print-to-stdout "NRF5340 DEPLOYMENT PASS ($preserved.size unrelated allocations preserved, native firmware unchanged)"

  prepare_ -> Map:
    snapshot := "$output_/app.snapshot"
    compile_ ["compile", "-s", "-o", snapshot, "$FIXTURE-DIR/deploy-nrf5340.toit"]
    payload := "$output_/payload.bin"
    file.write-contents (ByteArray 5_003: (it * 13 + 9) & 255) --path=payload
    images := {:}
    ["v1", "v2", "large"].do: |version/string|
      text := "$output_/$(version).txt"
      assets := "$output_/$(version).assets"
      image := "$output_/$(version).image"
      file.write-contents version --path=text
      // A retry may reuse the evidence directory.
      if file.is-file assets: file.delete assets
      compile_ ["tool", "assets", "-e", assets, "create"]
      compile_ ["tool", "assets", "-e", assets, "add", "version", text]
      compile_ ["tool", "assets", "-e", assets, "add", "payload", payload]
      if version == "large":
        padding := "$output_/padding.bin"
        file.write-contents (ByteArray 48 * 1_024) --path=padding
        compile_ ["tool", "assets", "-e", assets, "add", "padding", padding]
      compile_ [
        "tool", "snapshot-to-image", "--format=binary", "-m32", "--assets", assets,
        "-o", image, snapshot,
      ]
      images[version] = deploy.DeploymentImage (file.read-contents image) target_.sdk target_.geometry
    return images

  compile_ command/List -> none:
    if (pipe.run-program [host_] + command) != 0: throw "Failed to build fixture: $command"

  command_ label/string operation/List
      --expect/string?=null --failure/string?=null --reference/string=firmware_ -> Map?:
    log-dir := "$output_/$label"
    command := [
      host_, "tool", "firmware", "--output-format=json", "deploy", "--firmware=$reference",
      "--log-dir=$log-dir",
    ] + (openocd-arguments arguments_)
    if expect:
      command.add-all ["--port=$(arguments_["serial"])", "--expect=$expect", "--seconds=20"]
    command.add-all operation
    out := "$output_/$(label).stdout"
    err := "$output_/$(label).stderr"
    code := run-logged command out --stderr-path=err
    stdout := (file.read-contents out).to-string
    stderr := (file.read-contents err).to-string
    if failure:
      if code == 0 or not (stdout.contains failure or stderr.contains failure):
        throw "Expected rejection for $label, see $out and $err"
      pipe.print-to-stdout "$label: expected rejection PASS"
      return null
    if code != 0: throw "Deployment failed for $label, see $out and $err"
    result := json.parse stdout
    pipe.print-to-stdout "$label: changed=$(result["changed"]) PASS"
    return result

  interrupt_ image/deploy.DeploymentImage -> none:
    fault := "$output_/before-commit"
    held := "$fault/list-while-halted"
    directory.mkdir --recursive held
    openocd := OpenOcd
        --executable=arguments_["openocd"]
        --config=arguments_["openocd-config"]
        --scripts=arguments_["openocd-scripts"]
    openocd.with-debugger "$fault/openocd.log": |debug/Debugger|
      interrupted := catch:
        deploy.operate (BeforeCommit debug) firmware_ target_.sdk target_.geometry fault --install=image
      if interrupted != INTERRUPTED: throw "Expected a deliberate interruption before commit, got $interrupted"
      if not file.is-file "$fault/not-resumed.txt": throw "Missing evidence of halted device"
      deploy.operate debug firmware_ target_.sdk target_.geometry held
      if (debug.call "nrf53.cpuapp curstate") != "halted": throw "Listing unexpectedly resumed the target"
      storage := file.read-contents "$fault/storage-before.bin"
      offset := deploy.free-slot (deploy.scan-storage storage target_.sdk target_.geometry)
          image.size
          target_.geometry.registry-capacity
      words := deploy.read-words debug (target_.geometry.storage-address + offset) (deploy.HEADER-SIZE / 4)
      if (words.any: it != 0xffffffff): throw "An interrupted upload wrote its header"
      debug.call "reset run"

  storage_ result/Map -> ByteArray:
    return file.read-contents "$(result["log_dir"])/storage-after.bin"

class BeforeCommit implements Debugger:
  debugger_/Debugger

  constructor .debugger_:

  healthy -> bool: return debugger_.healthy

  call text/string -> string:
    if text.starts-with "flash write_image {": throw INTERRUPTED
    return debugger_.call text
