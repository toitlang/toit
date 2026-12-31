// Copyright (C) 2022 Toitware ApS.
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

import bitmap
import crypto.sha256 as crypto
import io
import io show LITTLE-ENDIAN
import system
import system show platform
import uuid show *

import encoding.json
import encoding.hex
import encoding.ubjson
import encoding.tison

import system.assets

import ar
import cli
import host.directory
import host.file
import host.os
import host.pipe
import partition-table show *
import semver
import tar

import ..system.extensions.host.run-image-boot-sh
import .ec618.slot-reloc show SlotRelocTable
import .firmware.combine as firmware-combine
import .firmware.ec618 as firmware-ec618
import .firmware.native as firmware-native
import .firmware.sources as firmware-sources
import .firmware.zephyr as firmware-zephyr
import .firmware.nrf-cli as firmware-nrf-cli
import .firmware.nrf-flash as firmware-nrf-flash
import .firmware.image-details as image-details
import .image
import .snapshot
import .snapshot-to-image

ENVELOPE-FORMAT-VERSION-ESP32-HOST ::= 8
ENVELOPE-FORMAT-VERSION-EC618      ::= 1000
// 1001 and 1002 are used by the pending RP2350 and RP2040 ports.
ENVELOPE-FORMAT-VERSION-ZEPHYR     ::= 1003
ENVELOPE-FORMAT-VERSION-ZEPHYR-NRF5340 ::= 1004

AR-ENTRY-ZEPHYR-FIRMWARE-BIN ::= "\$zephyr-fw.bin"
AR-ENTRY-ZEPHYR-NETWORK-BIN ::= "\$zephyr-net.bin"

WORD-SIZE-ESP32 ::= 4
WORD-SIZE-EC618 ::= firmware-ec618.WORD-SIZE

// Shared AR entries.
AR-ENTRY-INFO       ::= "\$envelope"
AR-ENTRY-METADATA   ::= "\$metadata"
AR-ENTRY-PROPERTIES ::= "\$properties"

META-SDK-VERSION ::= "sdk-version"
META-WORD-SIZE   ::= "word-size"
META-KIND        ::= "kind"

// ESP32 AR entries.
AR-ENTRY-ESP32-FIRMWARE-BIN   ::= "\$firmware.bin"
AR-ENTRY-ESP32-FIRMWARE-ELF   ::= "\$firmware.elf"
AR-ENTRY-ESP32-BOOTLOADER-BIN ::= "\$bootloader.bin"
AR-ENTRY-ESP32-PARTITIONS-BIN ::= "\$partitions.bin"
AR-ENTRY-ESP32-OTADATA-BIN    ::= "\$otadata.bin"
AR-ENTRY-ESP32-FLASHING-JSON  ::= "\$flashing.json"

AR-ENTRY-ESP32-FILE-MAP ::= {
  "firmware.bin"    : AR-ENTRY-ESP32-FIRMWARE-BIN,
  "firmware.elf"    : AR-ENTRY-ESP32-FIRMWARE-ELF,
  "bootloader.bin"  : AR-ENTRY-ESP32-BOOTLOADER-BIN,
  "partitions.bin"  : AR-ENTRY-ESP32-PARTITIONS-BIN,
  "otadata.bin"     : AR-ENTRY-ESP32-OTADATA-BIN,
  "flashing.json"   : AR-ENTRY-ESP32-FLASHING-JSON,
}

// Host AR entries.
AR-ENTRY-HOST-RUN-IMAGE ::= "\$run-image"

// EC618 AR entries.
AR-ENTRY-EC618-FIRMWARE-BIN ::= "\$ec618-fw.bin"
// The CP (modem-core) image. Bundled so `flash` can program a matching
// CP — a mismatched CP resets the chip a few seconds after the modem is
// enabled.
AR-ENTRY-EC618-CP-BIN ::= "\$ec618-cp.bin"
// The "SRL3" dual-slot relocation table (built by tools/ec618/gen-slot-reloc.toit
// from the canonical neutral-base link). Carried in the envelope so `extract` can place the
// bundled extension inside the VM slot and relocate it with the VM body
// using one relocation pass. Every EC618 envelope must carry this entry.
AR-ENTRY-EC618-RELOC ::= "\$ec618-reloc.bin"
// The VM's writable-.data init image (the per-slot data region, built by
// tools/ec618/gen-slot-reloc.toit alongside the reloc table). Each firmware
// carries its OWN .data so an A!=B OTA boots correct VM state: the bytes ride
// inside the slot after the VM body+extension (verbatim, never relocated), and
// the device copies the active slot's copy to __vm_data_start at boot. Its size
// must equal the relocation table's data_size. (The AR
// name must stay <=16 chars, like the other entries.)
AR-ENTRY-EC618-VM-DATA ::= "\$ec618-data.bin"

SYSTEM-CONTAINER-NAME ::= firmware-combine.SYSTEM-CONTAINER-NAME

OPTION-ENVELOPE     ::= "envelope"
OPTION-OUTPUT       ::= "output"
OPTION-OUTPUT-SHORT ::= "o"

require-envelope_ invocation/cli.Invocation -> string:
  path := invocation[OPTION-ENVELOPE]
  if not path: invocation.cli.ui.abort "Missing required option '--envelope'."
  return path

PROPERTY-CONTAINER-FLAGS ::= "\$container-flags"
// The sources of the containers that are installed from source. They can be
// combined with the system program when the firmware is extracted (see
// 'extract --combine' and $Envelope.container-sources).
AR-ENTRY-CONTAINER-SOURCES ::= "\$sources"

IMAGE-FLAG-RUN-BOOT     ::= 1 << 0
IMAGE-FLAG-RUN-CRITICAL ::= 1 << 1
IMAGE-FLAG-HAS-ASSETS   ::= 1 << 7

is-snapshot-bundle bits/ByteArray -> bool:
  catch: return SnapshotBundle.is-bundle-content bits
  return false

/**
Decodes the snapshot $content of the file $path.
Aborts if the file is damaged, for example because it is incomplete.
*/
decode-snapshot-bundle content/ByteArray --path/string --ui/cli.Ui -> SnapshotBundle:
  exception := catch: return SnapshotBundle path content
  ui.abort "The snapshot '$path' is damaged ($exception)."
  unreachable

pad bits/ByteArray alignment/int -> ByteArray:
  size := bits.size
  padded-size := round-up size alignment
  return bits + (ByteArray padded-size - size)

read-file path/string --ui/cli.Ui -> ByteArray:
  exception := catch:
    return file.read-contents path
  ui.abort "Failed to open '$path' for reading ($exception)."
  unreachable

read-file path/string --ui/cli.Ui [block]:
  stream/file.Stream? := null
  exception := catch: stream = file.Stream.for-read path
  if not stream:
    ui.abort "Failed to open '$path' for reading ($exception)."
  try:
    block.call (io.Reader.adapt stream)
  finally:
    stream.close

/**
Reads the device configuration, which is a JSON or a UBJSON file.

Returns the configuration encoded as UBJSON.
*/
read-config path/string --ui/cli.Ui -> ByteArray:
  content := read-file path --ui=ui
  exception := catch: ubjson.decode content
  if not exception: return content
  exception = catch: return ubjson.encode (json.decode content)
  ui.abort "The config '$path' is neither valid JSON nor valid UBJSON ($exception)."
  unreachable

write-file path/string --ui/cli.Ui [block] -> none:
  stream/file.Stream? := null
  exception := catch: stream = file.Stream.for-write path
  if not stream:
    ui.abort "Failed to open '$path' for writing ($exception)."
  try:
    writer := io.Writer.adapt stream
    block.call writer
  finally:
    stream.close

main arguments/List:
  firmware-cmd := build-command --legacy-create-layout
  firmware-cmd.run arguments

build-command --legacy-create-layout/bool=false -> cli.Command:
  firmware-cmd := cli.Command "firmware"
      --help="""
        Manipulate firmware envelopes.

        An envelope is an artifact that bundles native firmware images with Toit containers.
        This command can be used to create, inspect, extract, and manipulate envelopes.
        """
      --options=[
        cli.OptionPath OPTION-ENVELOPE
            --short-name="e"
            --help="Set the envelope to work on."
      ]
  if legacy-create-layout:
    // Preserve the standalone tool's historical spelling. The SDK command
    // uses the unambiguous `toit tool firmware create esp32` hierarchy.
    firmware-cmd.add (create-esp32-cmd --name="create")
    firmware-cmd.add (create-ec618-cmd --name="create-ec618")
    firmware-cmd.add (create-zephyr-cmd --name="create-zephyr")
  else:
    firmware-cmd.add create-cmd
  firmware-cmd.add extract-cmd
  firmware-cmd.add flash-cmd
  firmware-cmd.add firmware-nrf-cli.deploy-command
  firmware-cmd.add container-cmd
  firmware-cmd.add native-support-cmd
  firmware-cmd.add property-cmd
  firmware-cmd.add show-cmd
  firmware-cmd.add tool-cmd
  return firmware-cmd

create-cmd -> cli.Command:
  options := AR-ENTRY-ESP32-FILE-MAP.map: | key/string value/string |
    cli.OptionPath key
        --help="Set the $key part."
        --required=(key == "firmware.bin")
  cmd := cli.Command "create"
      --help="""
        Create a firmware envelope of the specified kind.
        """
  cmd.add (create-esp32-cmd --name="esp32")
  cmd.add create-ec618-cmd
  cmd.add create-host-cmd
  cmd.add create-zephyr-cmd
  return cmd

create-esp32-cmd --name/string -> cli.Command:
  options := AR-ENTRY-ESP32-FILE-MAP.map: | key/string value/string |
    cli.OptionPath key
        --help="Set the $key part."
        --required=(key == "firmware.bin")
  return cli.Command name
      --help="""
        Create a firmware envelope from a native firmware image.

        Add the Toit system snapshot to the envelope with the 'firmware.bin' option.
        """
      --options=options.values + [
        cli.OptionPath "system.snapshot"
            --extensions=[".snapshot"]
            --required,
      ]
      --run=:: create-envelope-esp32 it

create-envelope-esp32 invocation/cli.Invocation -> none:
  output-path := require-envelope_ invocation
  input-path := invocation["firmware.bin"]

  ui := invocation.cli.ui

  firmware-bin-data := read-file input-path --ui=ui
  binary := Esp32Binary firmware-bin-data
  binary.remove-drom-extension firmware-bin-data

  system-snapshot-content := read-file invocation["system.snapshot"] --ui=ui
  system-snapshot := SnapshotBundle system-snapshot-content

  entries := {
    AR-ENTRY-ESP32-FIRMWARE-BIN: binary.bits,
    SYSTEM-CONTAINER-NAME: system-snapshot-content,
    AR-ENTRY-PROPERTIES: json.encode {
      PROPERTY-CONTAINER-FLAGS: {
        SYSTEM-CONTAINER-NAME: IMAGE-FLAG-RUN-BOOT | IMAGE-FLAG-RUN-CRITICAL
      }
    }
  }

  AR-ENTRY-ESP32-FILE-MAP.do: | key/string value/string |
    if key == "firmware.bin": continue.do
    filename := invocation.parameters[key]
    if filename: entries[value] = read-file filename --ui=ui

  envelope := Envelope.create entries
      --sdk-version=system-snapshot.sdk-version
      --kind=Envelope.KIND-ESP32
      --word-size=WORD-SIZE-ESP32
  envelope.store output-path --ui=ui

create-ec618-cmd --name/string="ec618" -> cli.Command:
  return cli.Command name
      --help="""
        Create a firmware envelope from an EC618 firmware binary.

        The firmware binary is the AP binary produced by the EC618 build.
        """
      --options=[
        cli.OptionPath "firmware.bin"
            --help="Set the firmware binary (the AP image)."
            --required,
        cli.OptionPath "cp.bin"
            --help="Set the CP (modem-core) image, so 'flash' can program a matching CP."
            --required,
        cli.OptionPath "reloc.bin"
            --help="Set the required dual-slot relocation table (slot-reloc.bin)."
            --required,
        cli.OptionPath "data.bin"
            --help="Set the per-slot VM .data init image (slot-data.bin) carried inside each slot.",
        cli.OptionPath "system.snapshot"
            --required,
      ]
      --run=:: create-envelope-ec618 it

create-envelope-ec618 invocation/cli.Invocation -> none:
  output-path := require-envelope_ invocation
  input-path := invocation["firmware.bin"]

  ui := invocation.cli.ui

  firmware-bin-data := read-file input-path --ui=ui
  system-snapshot-content := read-file invocation["system.snapshot"] --ui=ui
  system-snapshot := SnapshotBundle system-snapshot-content

  reloc := read-file invocation["reloc.bin"] --ui=ui
  reloc-table := SlotRelocTable.parse reloc
  firmware-ec618.validate-envelope-base firmware-bin-data reloc-table

  // For EC618, we include the raw firmware binary without stripping
  // DROM extensions (no ESP32-style segment parsing needed). This is the
  // complete AP image, including the exact base verified above.
  entries := {
    AR-ENTRY-EC618-FIRMWARE-BIN: firmware-bin-data,
    SYSTEM-CONTAINER-NAME: system-snapshot-content,
    AR-ENTRY-PROPERTIES: json.encode {
      PROPERTY-CONTAINER-FLAGS: {
        SYSTEM-CONTAINER-NAME: IMAGE-FLAG-RUN-BOOT | IMAGE-FLAG-RUN-CRITICAL,
      },
    },
  }

  entries[AR-ENTRY-EC618-CP-BIN] = read-file invocation["cp.bin"] --ui=ui

  entries[AR-ENTRY-EC618-RELOC] = reloc

  data-path := invocation["data.bin"]
  if data-path:
    data := read-file data-path --ui=ui
    if data.size != reloc-table.data-size:
      ui.abort "EC618 relocation table requires 0x$(%x reloc-table.data-size) bytes of VM .data, but '$data-path' contains 0x$(%x data.size)."
    entries[AR-ENTRY-EC618-VM-DATA] = data
  else if reloc-table.data-size != 0:
    ui.abort "EC618 relocation table requires a VM .data image; pass --data.bin."

  envelope := Envelope.create entries
      --sdk-version=system-snapshot.sdk-version
      --kind=Envelope.KIND-EC618
      --word-size=WORD-SIZE-EC618
  envelope.store output-path --ui=ui

create-zephyr-cmd --name/string="zephyr" -> cli.Command:
  return cli.Command name
      --help="Create an envelope from a 32-bit Zephyr firmware with a final Toit extension."
      --options=[
        cli.OptionPath "firmware.bin" --required,
        cli.OptionPath "system.snapshot" --required,
        cli.OptionPath "network.bin"
            --help="Include the matching nRF5340 network-core controller.",
      ]
      --run=:: create-envelope-zephyr it

create-envelope-zephyr invocation/cli.Invocation -> none:
  ui := invocation.cli.ui
  binary := read-file invocation["firmware.bin"] --ui=ui
  layout := firmware-zephyr.Layout binary
  content := read-file invocation["system.snapshot"] --ui=ui
  snapshot := SnapshotBundle content
  if layout.sdk-uuid != (sdk-version-uuid --sdk-version=snapshot.sdk-version):
    ui.abort "Zephyr firmware and system snapshot use different SDKs."
  entries := {
    AR-ENTRY-ZEPHYR-FIRMWARE-BIN: binary,
    SYSTEM-CONTAINER-NAME: content,
    AR-ENTRY-PROPERTIES: json.encode {
      PROPERTY-CONTAINER-FLAGS: {
        SYSTEM-CONTAINER-NAME: IMAGE-FLAG-RUN-BOOT | IMAGE-FLAG-RUN-CRITICAL,
      },
    },
  }
  if network-path := invocation["network.bin"]:
    validate-nrf5340-envelope-layout_ binary layout
    network := read-file network-path --ui=ui
    firmware-zephyr.validate-nrf5340-controller network
    entries[AR-ENTRY-ZEPHYR-NETWORK-BIN] = network
  envelope := Envelope.create entries
      --sdk-version=snapshot.sdk-version
      --kind=Envelope.KIND-ZEPHYR
      --word-size=4
  envelope.store (require-envelope_ invocation) --ui=ui

validate-nrf5340-envelope-layout_ binary/ByteArray layout/firmware-zephyr.Layout -> none:
  geometry := firmware-nrf-flash.validate-application binary --scan-size=layout.extension-offset
  if layout.load-address != geometry.code-address or layout.limit != geometry.code-address + geometry.code-size:
    throw "Zephyr envelope and nRF5340 code partition layouts disagree."

create-host-cmd -> cli.Command:
  return cli.Command "host"
      --help="""
        Create a firmware envelope for the host system.
        """
      --options=[
        cli.OptionPath "run-image"
            --help="Path to the run-image executable."
            --required,
        cli.OptionInt "word-size"
            --required,
      ]
      --run=:: create-envelope-host it

create-envelope-host invocation/cli.Invocation -> none:
  output-path := require-envelope_ invocation

  word-size := invocation["word-size"]
  run-image-path := invocation["run-image"]

  ui := invocation.cli.ui
  run-image-bytes := read-file run-image-path --ui=ui

  entries := {
    AR-ENTRY-HOST-RUN-IMAGE: run-image-bytes,
  }

  // TODO(florian): we are using the sdk-version of the firmware-tool.
  // That's almost always correct, but we should verify that the
  // run-image has the same version.
  envelope := Envelope.create entries
      --sdk-version=system.app-sdk-version
      --kind=Envelope.KIND-HOST
      --word-size=word-size
  envelope.store output-path --ui=ui

container-cmd -> cli.Command:
  cmd := cli.Command "container"
      --help="Manipulate Toit containers in a firmware envelope."
  option-output := cli.OptionPath OPTION-OUTPUT
      --short-name=OPTION-OUTPUT-SHORT
      --help="Set the output envelope."
  option-name := cli.Option "name"
      --type="string"
      --required

  cmd.add
      cli.Command "install"
          --help="""
            Add a container to the envelope.

            The container runs a snapshot, an image, or a program that is compiled
              from source. The envelope keeps the sources of programs and of the
              packages they use, unless they are installed with --strip-sources, so they can
              be combined with the system program and compiled to native code when
              the firmware is extracted. See 'extract --combine'. Anyone who gets the
              envelope can read the sources.
            """
          --aliases=["add"]
          --options=[
            option-output,
            cli.OptionPath "assets"
                --help="Add assets to the container.",
            cli.OptionEnum "trigger" ["none", "boot"]
                --help="Trigger the container to run automatically."
                --default="boot",
            cli.Flag "critical"
                --help="Reboot system if the container terminates.",
            cli.Flag "strip-sources"
                --help="Don't keep the sources of a program, so it can't be combined with the system program or compiled to native code when the firmware is extracted.",
          ]
          --rest=[
            option-name,
            cli.OptionPath "image"
                --help="A snapshot, an image, or the source of a program (.toit)."
                --required,
          ]
          --run=:: container-install it

  cmd.add
      cli.Command "extract"
          --help="Extract a container from the envelope."
          --options=[
            cli.Option "output"
                --help="Set the output file name."
                --short-name="o"
                --required,
            cli.OptionEnum "part" ["image", "assets"]
                --help="Pick the part of the container to extract."
                --required
          ]
          --rest=[option-name]
          --run=:: container-extract it

  cmd.add
      cli.Command "uninstall"
          --help="Remove a container from the envelope."
          --aliases=["remove"]
          --options=[ option-output ]
          --rest=[ option-name ]
          --run=:: container-uninstall it

  cmd.add
      cli.Command "list"
          --help="""
            List the containers in the envelope.

            If no output file is given or the output is '-', the list is printed to stdout.
            When printed to a file, the list is in JSON format.
            """
          --options=[
            cli.Option "output"
                --help="Set the output file name."
                --short-name="o",
          ]
          --run=:: container-list it

  return cmd

read-assets path/string? --ui/cli.Ui -> ByteArray?:
  if not path: return null
  data := read-file path --ui=ui
  // Try decoding the assets to verify that they
  // have the right structure.
  exception := catch:
    assets.decode data
    return data
  ui.abort "Failed to decode the assets in '$path'."
  unreachable

decode-image data/ByteArray --word-size/int -> ImageHeader:
  out := io.Buffer
  output := BinaryRelocatedOutput out 0x12345678 --word-size=word-size
  output.write data
  decoded := out.bytes
  return ImageHeader decoded --word-size=word-size

get-container-name invocation/cli.Invocation -> string:
  ui := invocation.cli.ui
  name := invocation["name"]
  if name.starts-with "\$" or name.starts-with "+":
    ui.abort "Cannot install container with a name that starts with \$ or +."
  if name.size == 0:
    ui.abort "Cannot install container with an empty name."
  if name.size > 14:
    ui.abort "Cannot install container with a name longer than 14 characters."
  return name

is-system-name name/string -> bool:
  // Normally names should have at least a character, but to avoid
  // out-of-bound errors we allow empty names here.
  return name.size == 0 or name[0] == '$'

is-container-name name/string -> bool:
  if not 0 < name.size <= 14: return false
  first := name[0]
  return first != '$' and first != '+'

container-install invocation/cli.Invocation -> none:
  ui := invocation.cli.ui
  name := get-container-name invocation
  if name == SYSTEM-CONTAINER-NAME: ui.abort "Cannot replace the system container."
  image-path := invocation["image"]
  assets-path := invocation["assets"]
  flag-bits := 0
  if invocation["trigger"] == "boot": flag-bits |= IMAGE-FLAG-RUN-BOOT
  if invocation["critical"]: flag-bits |= IMAGE-FLAG-RUN-CRITICAL

  // Programs are compiled to snapshots, and the envelope keeps their sources.
  source/ByteArray? := null
  image-data/ByteArray := ?
  if image-path.ends-with ".toit":
    if not file.is-file image-path: ui.abort "Program source not found: $image-path"
    // The snapshot is compiled from the archive, so its source map has the
    // paths of the archive instead of the paths on this machine.
    archive := firmware-sources.create-source-archive image-path --ui=ui
    image-data = firmware-sources.compile-snapshot-from-archive archive --ui=ui
    firmware-combine.save-snapshot-for-decoding image-data --ui=ui
    if not invocation["strip-sources"]: source = archive
  else:
    if invocation["strip-sources"]:
      ui.abort "Only programs that are installed from source can be stripped of their sources."
    image-data = read-file image-path --ui=ui
  assets-data := read-assets assets-path --ui=ui
  is-snapshot := is-snapshot-bundle image-data

  update-envelope invocation: | envelope/Envelope |
    if is-snapshot:
      bundle := decode-snapshot-bundle image-data --path=image-path --ui=ui
      if not bundle.has-source-map:
        ui.abort "Cannot install '$image-path', because it was compiled with '--strip'."
      if bundle.sdk-version != envelope.sdk-version:
        ui.abort "Snapshot was built by SDK $bundle.sdk-version, but envelope is for SDK $envelope.sdk-version."
    else:
      header := null
      catch: header = decode-image image-data --word-size=envelope.word-size
      if not header:
        ui.abort "Input is not a valid snapshot or image ('$image-path')."
      expected-system-uuid := sdk-version-uuid --sdk-version=envelope.sdk-version
      if header.system-uuid != expected-system-uuid:
        ui.emit --error "Image cannot be verified to have been built by SDK $envelope.sdk-version."
        ui.emit --error "Image is for $header.system-uuid, but envelope is $expected-system-uuid."
        ui.abort

    envelope.entries[name] = image-data
    if assets-data: envelope.entries["+$name"] = assets-data
    else: envelope.entries.remove "+$name"
    sources := envelope.container-sources
    if source: sources[name] = source
    else: sources.remove name
    envelope.container-sources = sources

    properties-update envelope: | properties/Map? |
      properties = properties or {:}
      flags := properties.get PROPERTY-CONTAINER-FLAGS --init=: {:}
      flags[name] = flag-bits
      properties

container-extract invocation/cli.Invocation -> none:
  input-path := require-envelope_ invocation
  ui := invocation.cli.ui
  name := get-container-name invocation
  entries := (Envelope.load input-path --ui=ui).entries
  part := invocation["part"]
  key := (part == "assets") ? "+$name" : name
  if not entries.contains key:
    invocation.cli.ui.abort "Container '$name' has no $part."
  entry := entries[key]
  write-file invocation["output"] --ui=ui: it.write entry

container-uninstall invocation/cli.Invocation -> none:
  ui := invocation.cli.ui
  name := get-container-name invocation
  update-envelope invocation: | envelope/Envelope |
    if not envelope.entries.contains name:
      ui.emit --warning "The envelope doesn't have a container '$name'."
    envelope.entries.remove name
    envelope.entries.remove "+$name"

    sources := envelope.container-sources
    sources.remove name
    envelope.container-sources = sources

    properties-update envelope: | properties/Map? |
      flags := properties and properties.get PROPERTY-CONTAINER-FLAGS
      if flags: flags.remove name
      properties

container-list invocation/cli.Invocation -> none:
  ui := invocation.cli.ui

  output-path := invocation[OPTION-OUTPUT]
  input-path := require-envelope_ invocation
  envelope := Envelope.load input-path --ui=ui
  entries := envelope.entries

  entries-json := build-entries-json envelope
  output := entries-json["containers"]

  if output-path:
    file.write-contents --path=output-path (json.encode output)
    return

  output-string := ""
  if ui.wants-human:
    output-string = json-to-human output: | chain/List |
      chain.size != 1
    ui.emit --result output-string
  else:
    ui.emit-map --result
        --title="Containers"
        output

build-entries-json envelope/Envelope -> Map:
  entries := envelope.entries
  word-size := envelope.word-size
  properties/Map? := entries.get AR-ENTRY-PROPERTIES
      --if-present=: json.decode it
  sources := envelope.container-sources
  flags := properties and properties.get PROPERTY-CONTAINER-FLAGS
  containers := {:}
  entries.do: | name/string content/ByteArray |
    if not is-container-name name: continue.do
    assets := entries.get "+$name"
    entry := extract-container name flags content --assets=assets --word-size=word-size
    map := {
      "kind": (is-snapshot-bundle content) ? "snapshot" : "image",
      "id"  : entry.id.to-string,
      "size": content.size,
    }
    if assets:
      map["assets"] = { "size": assets.size }
    if sources.contains name:
      map["source"] = true
    if entry.flags != 0:
      flag-names := []
      if (entry.flags & IMAGE-FLAG-RUN-BOOT) != 0:
        flag-names.add "trigger=boot"
      if (entry.flags & IMAGE-FLAG-RUN-CRITICAL) != 0:
        flag-names.add "critical"
      map["flags"] = flag-names
    containers[name] = map
  other-entries := {:}
  entries.do: | name/string content/ByteArray |
    if not is-system-name name: continue.do
    other-entries[name[1..]] = {
      "size": content.size,
    }
  return {
    "containers": containers,
    "entries": other-entries,
  }

/**
The options that decide how containers run. See $firmware-combine.ContainerPlan.
*/
container-plan-options_ -> List:
  return [
    cli.Flag "combine"
        --help="Compile the containers that have their sources into the system program, so they share the code of the SDK's libraries. This makes firmware smaller."
        --default=false,
    cli.Flag "native"
        --help="Compile the system program and the containers that have their sources to native code. The envelope must have native support."
        --default=false,
    cli.Flag "interpreter"
        --help="Keep the bytecode interpreter in native firmware, so it can run the containers that don't have their sources and install new ones. With --no-interpreter, all containers must have their sources."
        --default=true,
  ]

plan-containers_ invocation/cli.Invocation envelope/Envelope -> firmware-combine.ContainerPlan:
  return firmware-combine.ContainerPlan envelope
      --combine=invocation["combine"]
      --native=invocation["native"]
      --interpreter=invocation["interpreter"]
      --ui=invocation.cli.ui

/** Checks that envelopes that can't combine or compile containers aren't asked to. */
check-container-plan-options_ invocation/cli.Invocation envelope/Envelope -> none:
  if envelope.kind == Envelope.KIND-ESP32 or envelope.kind == Envelope.KIND-HOST: return
  if invocation["combine"] or invocation["native"] or not invocation["interpreter"]:
    invocation.cli.ui.abort "Only ESP32 and host envelopes support combining containers and native firmware."

/**
Compiles the containers of the ESP32 $envelope in the way that the options of
  the $invocation ask for.

The envelope gets the plan, and the system program and the firmware are
  replaced if necessary, but only in memory.
*/
compile-esp32-containers_ invocation/cli.Invocation envelope/Envelope -> none:
  ui := invocation.cli.ui
  entries := envelope.entries
  plan := plan-containers_ invocation envelope
  envelope.plan = plan
  if not plan.replaces-system-program: return
  firmware-combine.check-system-program envelope --ui=ui
  if plan.is-native:
    firmware := firmware-native.build-native-esp32-firmware envelope plan
        --chip=envelope.esp32-chip-name
        --esptool=find-esptool-or-null_
        --ui=ui
    entries[AR-ENTRY-ESP32-FIRMWARE-BIN] = firmware.bin
    entries[AR-ENTRY-ESP32-FIRMWARE-ELF] = firmware.elf
  else:
    entries[SYSTEM-CONTAINER-NAME] =
        firmware-combine.compile-system-with-programs plan.combined --envelope=envelope --ui=ui
  plan.combined.do --keys: entries.remove it
  firmware-combine.save-snapshot-for-decoding entries[SYSTEM-CONTAINER-NAME] --ui=ui

native-support-cmd -> cli.Command:
  cmd := cli.Command "native-support"
      --help="""
        Manage the native support of a firmware envelope.

        Envelopes with native support can extract native firmware, where the
          installed programs and the system program are compiled to native code
          (see 'extract --native').

        ESP32-C3 and ESP32-C6 envelopes get native support when they are built
          with 'make esp32c3 ESP32_NATIVE_SUPPORT=1' (or esp32c6).
          Host envelopes get it from the native folder of the SDK they were built
          with (lib/toit/native), with --directory and --target, or with --arch for
          envelopes with more than one architecture, like the one for macOS.
        """
  option-output := cli.OptionPath OPTION-OUTPUT
      --short-name=OPTION-OUTPUT-SHORT
      --help="Set the output envelope."
  cmd.add
      cli.Command "add"
          --help="Add native support to the envelope."
          --options=[
            option-output,
            cli.OptionPath "directory"
                --help="The native folder of the SDK of a host envelope (lib/toit/native).",
            cli.Option "target"
                --help="The target of a host envelope for clang, like 'aarch64-linux-gnu'.",
            cli.Option "arch"
                --help="An architecture of a host envelope with more than one, for clang's -arch, like 'arm64'."
                --multi,
            cli.Option "sysroot"
                --help="The toitlang/sysroots sysroot that a host envelope for another architecture links with, like 'aarch64'.",
          ]
          --rest=[
            cli.OptionPath "file"
                --help="The native support of an ESP32 envelope (native-support.tar.gz).",
          ]
          --run=:: native-support-add it
  cmd.add
      cli.Command "remove"
          --help="Remove the native support from the envelope."
          --options=[ option-output ]
          --run=:: native-support-remove it
  return cmd

native-support-add invocation/cli.Invocation -> none:
  ui := invocation.cli.ui
  path := invocation["file"]
  native-directory := invocation["directory"]
  if (path == null) == (native-directory == null):
    ui.abort "Give either the native support or the native folder of an SDK (--directory)."
  update-envelope invocation: | envelope/Envelope |
    support/ByteArray := ?
    if native-directory:
      if envelope.kind != Envelope.KIND-HOST:
        ui.abort "Only host envelopes get native support from the native folder of an SDK."
      target := invocation["target"]
      archs := invocation["arch"]
      if (target == null) == archs.is-empty:
        ui.abort "Native support for a host envelope needs either a target (--target) or architectures (--arch)."
      target-flags := target ? ["--target=$target"] : []
      archs.do: target-flags.add-all ["-arch", it]
      support = firmware-native.pack-host-native-support native-directory
          --target=(target or (archs.join "+"))
          --target-flags=target-flags
          --sysroot=invocation["sysroot"]
          --envelope=envelope
          --ui=ui
    else:
      if envelope.kind != Envelope.KIND-ESP32:
        ui.abort "Host envelopes get native support from the native folder of an SDK (--directory)."
      support = read-file path --ui=ui
    firmware-native.check-native-support (firmware-native.read-native-support-recipe support --ui=ui)
        --envelope=envelope
        --chip=(envelope.is-host ? null : envelope.esp32-chip-name)
        --ui=ui
    firmware-native.check-native-support-files support --ui=ui
    envelope.entries[firmware-native.AR-ENTRY-NATIVE-SUPPORT] = support

native-support-remove invocation/cli.Invocation -> none:
  update-envelope invocation: | envelope/Envelope |
    envelope.entries.remove firmware-native.AR-ENTRY-NATIVE-SUPPORT

property-cmd -> cli.Command:
  cmd := cli.Command "property"
      --help="Manipulate properties in a firmware envelope."

  option-output := cli.OptionPath OPTION-OUTPUT
      --short-name=OPTION-OUTPUT-SHORT
      --help="Set the output envelope."
  option-key := cli.Option "key"
      --type="string"
  option-key-required := cli.Option option-key.name
      --type=option-key.type
      --required

  cmd.add
      cli.Command "get"
          --rest=[ cli.Option "key" --type="string" ]
          --run=:: property-get it

  cmd.add
      cli.Command "remove"
          --options=[ option-output ]
          --rest=[ option-key-required ]
          --run=:: property-remove it

  cmd.add
      cli.Command "set"
          --options=[ option-output ]
          --rest=[ option-key-required, cli.Option "value" --multi --required ]
          --run=:: property-set it

  return cmd

property-get invocation/cli.Invocation -> none:
  input-path := require-envelope_ invocation
  key := invocation["key"]

  ui := invocation.cli.ui

  envelope := Envelope.load input-path --ui=ui
  if key == "sdk-version":
    ui.emit --result envelope.sdk-version
    return

  entries := envelope.entries
  entry := entries.get AR-ENTRY-PROPERTIES
  if not entry:
    if key: ui.emit --warning "No such property: $key"
    return

  properties := json.decode entry
  result := null
  if key:
    if properties.contains key:
      result = properties.get key
    else:
      ui.emit --warning "No such property: $key"
  else:
    filtered := properties.filter: not it.starts-with "\$"
    ui.emit --result (json.stringify filtered)
  if result != null:
    if ui.wants-structured:
      ui.emit --result result
    else:
      ui.emit --result (json.stringify result)

property-remove invocation/cli.Invocation -> none:
  properties-update-with-key invocation: | properties/Map? key/string |
    if not properties or not properties.contains key:
      invocation.cli.ui.emit --warning "No such property: $key"
    if properties: properties.remove key
    properties

property-set invocation/cli.Invocation -> none:
  value := invocation["value"].map:
    // Try to parse this as a JSON value, but treat it
    // as a string if it fails.
    element := it
    catch: element = json.parse element
    element
  if value.size == 1: value = value.first
  properties-update-with-key invocation: | properties/Map? key/string |
    if key == "uuid":
      exception := catch: Uuid.parse value
      if exception: invocation.cli.ui.abort "Not a valid UUID: '$value'."
    properties = properties or {:}
    properties[key] = value
    properties

properties-update envelope/Envelope [block] -> none:
  properties/Map? := envelope.entries.get AR-ENTRY-PROPERTIES
      --if-present=: json.decode it
  properties = block.call properties
  if properties: envelope.entries[AR-ENTRY-PROPERTIES] = json.encode properties

properties-update-with-key invocation/cli.Invocation [block] -> none:
  ui := invocation.cli.ui
  key/string := invocation["key"]
  if key.starts-with "\$": ui.abort "Property keys cannot start with \$."
  if key == "sdk-version": ui.abort "The 'sdk-version' property cannot be changed."
  update-envelope invocation: | envelope/Envelope |
    properties-update envelope: | properties/Map? |
      block.call properties key

extract-cmd -> cli.Command:
  return cli.Command "extract"
      --help="""
        Extracts the firmware image of the envelope to a file.

        The following formats are supported:
        For ESP32:
        - binary: the binary app partition. To use with 'esptool',
          you must specify the correct memory offset for the partition.
        - elf: the ELF file of the executable. This is typically used
          for debugging.
        - ubjson: a UBJSON encoding of the sections of the image.
        - image: the complete flash image (bootloader, partitions, and app).
          Can be flashed to address 0x0 using 'esptool', or run on QEMU/Wokwi.
        - qemu: a deprecated alias for 'image'.
        For Zephyr:
        - binary: the native firmware and bundled containers, linked at the
          load address recorded in its layout descriptor. Available only for
          application-only envelopes.
        - tar: an nRF5340 application/controller bundle for the board SWD tool.
          OTA and configuration are not supported yet.
        For host:
        - tar: a tar ball with a bash script to run the extracted firmware.
        - binary: the binary image of the firmware, which can be used for
          firmware upgrades.
        - ubjson: a UBJSON encoding suitable for incremental updates.

        The '--partition-table' and '--partition' option can only be used
        for ESP32 envelopes with format 'image'. The '--partition-table'
        replaces the partition table that is in the envelope, and the
        '--partition' option replaces partitions or adds custom partitions
        to the image. See the 'flash' command for more details.

        # QEMU
        It is recommended to use the `esp32-qemu` firmware, since it includes an
        ethernet driver that is compatible with QEMU.

        The generated image (say 'output.bin') can be run with the
        following command:

            qemu-system-xtensa \\
                -M esp32 \\
                -nographic \\
                -drive file=output.bin,format=raw,if=mtd \\
                -nic user,model=open_eth,hostfwd=tcp::2222-:1234 \\
                -s

        The '-nic' option is optional. In this example, the local port 2222 is
        forwarded to port 1234 in the QEMU image.

        # Wokwi
        After extracting the binary image, open the Wokwi editor and
        press F1. Then type "Upload firmware and start simulation".

        # Flashing
        You can flash a binary image to the ESP32 using the `esptool` tool.
        ```
        esptool.py write_flash 0 output.bin
        ```
        """
      --options=[
        cli.OptionPath OPTION-OUTPUT
            --short-name=OPTION-OUTPUT-SHORT
            --help="Set the output file."
            --required,
        cli.OptionPath "config",
        cli.OptionEnum "format" ["binary", "elf", "ubjson", "image", "qemu", "tar"]
            --help="Set the output format."
            --default="binary",
        cli.OptionPath "partitions"
            --help="Override the partition table of the envelope.",
        cli.OptionPatterns "partition"
            ["file:<name>=<path>", "empty:<name>=<size>"]
            --help="Replace the content of a partition or add a custom partition to the flashed image."
            --split-commas
            --multi,
      ] + container-plan-options_
      --run=:: extract it

extract invocation/cli.Invocation -> none:
  ui := invocation.cli.ui

  input-path := require-envelope_ invocation
  envelope := Envelope.load input-path --ui=ui

  config-path := invocation["config"]

  partition-table-path/string? := invocation["partitions"]
  partitions-args/List := invocation["partition"]
  if partition-table-path or not partitions-args.is-empty:
    if envelope.kind != Envelope.KIND-ESP32:
      ui.abort "The '--partition-table' and '--partition' options can only be used for ESP32 envelopes."
    if invocation["format"] != "image":
      ui.abort "The '--partition-table' and '--partition' options can only be used with the 'image' format."

  config-encoded := ByteArray 0
  if config-path:
    config-encoded = read-config config-path --ui=ui

  check-container-plan-options_ invocation envelope
  if envelope.kind == Envelope.KIND-ESP32:
    compile-esp32-containers_ invocation envelope
    extract-esp32 invocation envelope --config-encoded=config-encoded
  else if envelope.kind == Envelope.KIND-HOST:
    extract-host invocation envelope --config-encoded=config-encoded
  else if envelope.kind == Envelope.KIND-EC618:
    extract-ec618 invocation envelope --config-encoded=config-encoded
  else if envelope.kind == Envelope.KIND-ZEPHYR:
    if config-path: ui.abort "Zephyr firmware configuration is not supported yet."
    binary := extract-binary-zephyr envelope
    network := envelope.entries.get AR-ENTRY-ZEPHYR-NETWORK-BIN --if-absent=: null
    format := invocation["format"]
    if format == "binary":
      if network: ui.abort "This envelope includes a network controller; use --format=tar."
      write-file invocation[OPTION-OUTPUT] --ui=ui: it.write binary
    else if format == "tar":
      if not network: ui.abort "A two-core bundle requires a network controller."
      firmware-zephyr.validate-nrf5340-controller network
      layout := firmware-zephyr.Layout binary
      validate-nrf5340-envelope-layout_ binary layout
      manifest := firmware-nrf-flash.bundle-manifest binary network --scan-size=layout.extension-offset
      write-file invocation[OPTION-OUTPUT] --ui=ui: |output|
        writer := tar.Writer output
        writer.add "manifest.json" (json.encode manifest)
        writer.add "application.bin" binary
        writer.add "network.bin" network
        writer.close
    else:
      ui.abort "Zephyr supports binary or tar extraction."
  else:
    throw "unsupported kind: $(envelope.kind)"

extract-esp32 -> none
    invocation/cli.Invocation
    envelope/Envelope
    --config-encoded/ByteArray:
  output-path := invocation[OPTION-OUTPUT]

  ui := invocation.cli.ui

  format := invocation["format"]
  if format == "tar":
    ui.abort "The format '$format' is not supported for ESP32 envelopes."

  if format == "elf":
    if not config-encoded.is-empty:
      ui.emit --warning "Config is ignored when extracting elf file."
    write-file output-path --ui=ui: it.write (envelope.entries.get AR-ENTRY-ESP32-FIRMWARE-ELF)
    return

  if format == "qemu" or format == "image":
    if format == "qemu":
      ui.emit --warning "The 'qemu' format is deprecated, use 'image' instead."
    build-esp32-image invocation envelope
        --config-encoded=config-encoded
        --write=: | partitions _ flashing |
          write-partitions_ output-path partitions --flashing=flashing --ui=ui
    return

  firmware-bin := extract-binary-esp32 envelope --config-encoded=config-encoded

  if format == "binary":
    // The device can have other partitions than the envelope.
    partition-table := PartitionTable.decode envelope.entries[AR-ENTRY-ESP32-PARTITIONS-BIN]
    if message := too-big-message_ envelope firmware-bin --partition-size=partition-table.find-app.size:
      ui.emit --warning message
    write-file output-path --ui=ui: it.write firmware-bin
    return

  if not format == "ubjson":
    throw "unknown format: $(format)"

  binary := Esp32Binary firmware-bin
  parts := binary.parts firmware-bin
  output := {
    "parts"   : parts,
    "binary"  : firmware-bin,
  }
  write-file output-path --ui=ui: it.write (ubjson.encode output)

extract-host invocation/cli.Invocation envelope/Envelope --config-encoded/ByteArray:
  word-size := envelope.word-size
  output-path := invocation[OPTION-OUTPUT]
  system-uuid := sdk-version-uuid --sdk-version=envelope.sdk-version

  ui := invocation.cli.ui
  format := invocation["format"]
  if format != "tar" and format != "binary" and format != "ubjson":
    ui.abort "The format '$format' is not supported for host envelopes."

  entries := envelope.entries
  flags := get-flags envelope
  run-image := entries.get AR-ENTRY-HOST-RUN-IMAGE
  startup-images := {:}
  bundled-images := {:}
  name-to-uuid-mapping := {:}
  plan := plan-containers_ invocation envelope
  system-snapshot/ByteArray? := null
  if plan.is-native:
    run-image = firmware-native.build-native-host-firmware envelope plan --ui=ui
    system-snapshot = entries[SYSTEM-CONTAINER-NAME]
  else if plan.replaces-system-program:
    system-snapshot = firmware-combine.compile-system-with-programs plan.combined --envelope=envelope --ui=ui
  if system-snapshot: firmware-combine.save-snapshot-for-decoding system-snapshot --ui=ui

  entries.do: | name/string content/ByteArray |
    if not is-container-name name or name == SYSTEM-CONTAINER-NAME: continue.do
    if plan.combined.contains name: continue.do
    entry-assets := entries.get "+$name"
    container := extract-container name flags content
        --assets=entry-assets
        --word-size=word-size
        --id=(plan.ids.get name)
    uuid := container.id.to-string
    relocated := container.relocate
        --relocation-base=0 // Must be 0, since we add the relocation information back.
        --system-uuid=system-uuid
        --attach-assets
    // The image needs to be padded to page-size.
    relocated = pad relocated (1 << 12)
    relocatable := container.relocation-information.apply-to relocated
    if container.flags & IMAGE-FLAG-RUN-BOOT != 0 or container.flags & IMAGE-FLAG-RUN-CRITICAL != 0:
      startup-images[name] = relocatable
    else:
      bundled-images[name] = relocatable
    name-to-uuid-mapping[name] = uuid

  if system-snapshot:
    startup-images[HOST-SYSTEM-IMAGE-NAME_] = host-system-image_ envelope system-snapshot plan
        --flags=flags
        --system-uuid=system-uuid
    name-to-uuid-mapping[HOST-SYSTEM-IMAGE-NAME_] = HOST-SYSTEM-IMAGE-FILE_

  parts := []
  bits := io.Buffer

  // Reserve space for the header.
  header-size := 6 * 4
  bits.grow-by header-size
  parts.add { "type": "header", "from": 0, "to": header-size }

  part-start := bits.size
  bits.write run-image
  parts.add { "type": "run-image", "from": part-start, "to": bits.size }

  part-start = bits.size
  config-buffer := io.Buffer
  // Add the size to have a similar layout to the ESP32 binary.
  config-buffer.little-endian.write-uint32 config-encoded.size
  config-buffer.write config-encoded
  // Pad the config to 4 KB. This makes it less likely that the header (which includes
  // the config-part size) changes for different configurations.
  config-buffer.pad --alignment=(4 * 1024)
  bits.write config-buffer.bytes
  parts.add { "type": "config", "from": part-start, "to": bits.size }

  part-start = bits.size
  bits.write (ubjson.encode name-to-uuid-mapping)
  parts.add { "type": "name-to-uuid-mapping", "from": part-start, "to": bits.size }

  part-start = bits.size
  ar-writer := ar.ArWriter bits
  startup-images.do: | uuid/string image/ByteArray |
    ar-writer.add uuid image
  parts.add { "type": "startup-images", "from": part-start, "to": bits.size }

  part-start = bits.size
  ar-writer = ar.ArWriter bits
  bundled-images.do: | uuid/string image/ByteArray |
    ar-writer.add uuid image
  parts.add { "type": "bundled-images", "from": part-start, "to": bits.size }

  // Update the header with the parts offsets before computing the checksum.
  bits-le := bits.little-endian
  header-offset := 0
  parts.do: | part |
    bits-le.put-int32 --at=header-offset (part["to"] - part["from"])
    header-offset += 4
  if header-offset != header-size:
    throw "header size mismatch"

  part-start = bits.size
  checksum := crypto.sha256 bits.bytes
  bits.write checksum
  parts.add { "type": "checksum", "from": part-start, "to": bits.size }

  bits.close

  if format == "binary":
    write-file output-path --ui=ui: it.write bits.bytes
    return

  ubjson-data := {
    "parts": parts,
    "binary": bits.bytes,
  }
  encoded-ubjson := ubjson.encode ubjson-data
  if format == "ubjson":
    write-file output-path --ui=ui: it.write encoded-ubjson
    return

  assert: format == "tar"

  EXECUTABLE-PERMISSIONS := 0b111_101_000

  // For the "tar" output create a tarball.
  tar-bytes := io.Buffer
  tar-writer := tar.Writer tar-bytes
  tar-writer.add "boot.sh" BOOT-SH --permissions=EXECUTABLE-PERMISSIONS
  tar-writer.add "ota0/validated" ""
  tar-writer.add "ota0/run-image" run-image --permissions=EXECUTABLE-PERMISSIONS
  tar-writer.add "ota0/bits.bin" bits.bytes
  tar-writer.add "ota0/config.ubjson" config-encoded
  startup-images.do: | name/string image/ByteArray |
    uuid := name-to-uuid-mapping[name]
    tar-writer.add "ota0/startup-images/$uuid" image
  bundled-images.do: | name/string image/ByteArray |
    uuid := name-to-uuid-mapping[name]
    tar-writer.add "ota0/bundled-images/$uuid" image
  tar-writer.close
  tar-bytes.close

  write-file output-path --ui=ui: it.write tar-bytes.bytes

// Host firmware with programs combined with the system program has a system
// image of its own, which the 'run-image' executable runs instead of the one
// that is compiled into it. It is one of the startup images, under a name
// that isn't the name of a container, so firmware updates that are written
// by older firmware carry it along.
HOST-SYSTEM-IMAGE-NAME_ ::= "\$system"
HOST-SYSTEM-IMAGE-FILE_ ::= "system"

/**
Returns the relocatable image of the system program of the host $envelope
  from its $snapshot, which has the combined programs of the $plan compiled
  into it.
*/
host-system-image_ envelope/Envelope snapshot/ByteArray plan/firmware-combine.ContainerPlan -> ByteArray
    --flags/Map?
    --system-uuid/Uuid:
  system-assets := {:}
  // The 'run-image' executable installs its startup images with both flags, so
  // combined containers must have both too. Then the firmware is restarted or
  // rolled back if they fail.
  startup-flags := IMAGE-FLAG-RUN-BOOT | IMAGE-FLAG-RUN-CRITICAL
  combined-flags := flags and (flags.map: | _ value/int |
    value & startup-flags == 0 ? value : value | startup-flags)
  plan.add-combined-assets system-assets --entries=envelope.entries --flags=combined-flags
  system := extract-container SYSTEM-CONTAINER-NAME flags snapshot
      --assets=(system-assets.is-empty ? null : assets.encode system-assets)
      --word-size=envelope.word-size
  relocated := system.relocate
      --relocation-base=0
      --system-uuid=system-uuid
      --attach-assets
  relocated = pad relocated (1 << 12)
  return system.relocation-information.apply-to relocated

/**
Parses the flash size (a string like "16MB") from the flashing settings and
  returns it in bytes.
*/
parse-flash-size_ flash-size-string/string --ui/cli.Ui -> int:
  if not flash-size-string.ends-with "MB":
    ui.abort "Unexpected flash size '$flash-size-string'."
  return (int.parse flash-size-string[..flash-size-string.size - 2]) * 1024 * 1024

extract-ec618 -> none
    invocation/cli.Invocation
    envelope/Envelope
    --config-encoded/ByteArray:
  output-path := invocation[OPTION-OUTPUT]
  ui := invocation.cli.ui

  format := invocation["format"]
  if format != "binary" and format != "ubjson" and format != "image":
    ui.abort "Unsupported format for EC618 envelope: '$format'. Use 'binary', 'image' (binpkg), or 'ubjson'."

  firmware-bin := extract-binary-ec618 envelope --config-encoded=config-encoded --ui=ui

  if format == "image":
    // Produce a .binpkg (the EC618 flashable format), including the CP
    // (modem-core) zone when the envelope carries one.
    cp := envelope.entries.get AR-ENTRY-EC618-CP-BIN
    binpkg := convert-to-binpkg firmware-bin --cp=cp
    write-file output-path --ui=ui: it.write binpkg
    return

  if format == "binary":
    // The OTA payload: the active slot's CANONICAL firmware (table-first,
    // [ size ][ table ][ VM body + extension ]) — the exact bytes firmware.map
    // returns and the device FirmwareWriter consumes (relocate-on-write). This
    // matches the standard contract where `extract --format binary` is the
    // image that is OTA'd. The flashable whole-AP image is the 'image'/binpkg
    // format.
    reloc-table := envelope.entries.get AR-ENTRY-EC618-RELOC
        --if-present=: SlotRelocTable.parse it
        --if-absent=: ui.abort "EC618 envelope is missing its SRL3 relocation table."
    output := firmware-ec618.canonical-firmware firmware-bin reloc-table
    write-file output-path --ui=ui: it.write output
    return

  parts := firmware-ec618.parts firmware-bin
  output := {
    "parts"  : parts,
    "binary" : firmware-bin,
  }
  write-file output-path --ui=ui: it.write (ubjson.encode output)

extract-binary-zephyr envelope/Envelope -> ByteArray:
  if envelope.word-size != 4: throw "Zephyr envelopes require 32-bit images"
  entries := envelope.entries
  if not entries.contains SYSTEM-CONTAINER-NAME: throw "Zephyr requires the system container"
  binary := entries[AR-ENTRY-ZEPHYR-FIRMWARE-BIN]
  layout := firmware-zephyr.Layout binary
  if layout.sdk-uuid != (sdk-version-uuid --sdk-version=envelope.sdk-version):
    throw "Zephyr native firmware SDK does not match envelope metadata"
  flags := (get-flags envelope) or {:}
  containers := [null]
  image-names := {:}
  names := []
  entries.keys.do:
    if it != SYSTEM-CONTAINER-NAME and is-container-name it: names.add it
  names.add SYSTEM-CONTAINER-NAME
  names.do: |name/string|
    container-assets := entries.get "+$name"
    content := entries[name]
    if is-snapshot-bundle content:
      if (SnapshotBundle content).sdk-version != envelope.sdk-version:
        throw "Zephyr container '$name' uses a different SDK"
    else:
      if name == SYSTEM-CONTAINER-NAME: throw "Zephyr requires a system snapshot"
      if firmware-zephyr.validate-relocatable content layout.sdk-uuid:
        if entries.contains "+$name":
          throw "Zephyr container '$name' already includes assets"
        flags[name] = (flags.get name --if-absent=: 0) | IMAGE-FLAG-HAS-ASSETS
    if name == SYSTEM-CONTAINER-NAME and not image-names.is-empty:
      system-assets := container-assets ? (assets.decode container-assets) : {:}
      system-assets["images"] = tison.encode image-names
      container-assets = assets.encode system-assets
    entry := extract-container name flags content
        --word-size=4
        --assets=container-assets
    if name == SYSTEM-CONTAINER-NAME:
      containers[0] = entry
    else:
      containers.add entry
      image-names[name] = entry.id.to-byte-array
  return firmware-zephyr.build-image binary containers

extract-binary-ec618 envelope/Envelope --config-encoded/ByteArray --ui/cli.Ui -> ByteArray:
  containers := []
  entries := envelope.entries
  properties := entries.get AR-ENTRY-PROPERTIES
      --if-present=: json.decode it
      --if-absent=: {:}
  flags := get-flags envelope

  has-system-image := entries.contains SYSTEM-CONTAINER-NAME
  if has-system-image: containers.add null

  non-system-images := {:}
  entries.do: | name/string content/ByteArray |
    if name == SYSTEM-CONTAINER-NAME or not is-container-name name:
      continue.do
    assets-data := entries.get "+$name"
    entry := extract-container name flags content --assets=assets-data --word-size=envelope.word-size
    containers.add entry
    non-system-images[name] = entry.id.to-byte-array

  if has-system-image:
    name := SYSTEM-CONTAINER-NAME
    content := entries[name]
    system-assets := {:}
    if not non-system-images.is-empty: system-assets["images"] = tison.encode non-system-images
    assets-encoded := assets.encode system-assets
    containers[0] = extract-container name flags content --assets=assets-encoded --word-size=envelope.word-size

  firmware-bin := entries.get AR-ENTRY-EC618-FIRMWARE-BIN
  if not firmware-bin:
    throw "cannot find $AR-ENTRY-EC618-FIRMWARE-BIN entry in envelope '$envelope.path'"

  system-uuid/Uuid? := null
  if properties.contains "uuid":
    system-uuid = Uuid.parse properties["uuid"] --if-error=(: null)
  system-uuid = system-uuid or sdk-version-uuid --sdk-version=envelope.sdk-version

  reloc-table := entries.get AR-ENTRY-EC618-RELOC
      --if-present=: SlotRelocTable.parse it
      --if-absent=: ui.abort "EC618 envelope is missing its SRL3 relocation table."
  vm-data/ByteArray? := entries.get AR-ENTRY-EC618-VM-DATA

  return firmware-ec618.build-image
      --binary-input=firmware-bin
      --containers=containers
      --system-uuid=system-uuid
      --config-encoded=config-encoded
      --reloc-table=reloc-table
      --vm-data=vm-data

// The flash sizes (in MiB) that the ESP32 image header can encode. The index of
// a size is the value stored in the high nibble of the 'spi_size' header byte.
FLASH-SIZES-MB_ ::= [1, 2, 4, 8, 16, 32, 64, 128]

/**
Returns the smallest flash size (in bytes) that the ESP32 supports and that is
  big enough to hold a partition table reaching up to $used-bytes.
*/
flash-size-covering_ used-bytes/int --ui/cli.Ui -> int:
  FLASH-SIZES-MB_.do: | mb/int |
    size := mb * 0x100000
    if used-bytes <= size: return size
  ui.abort "Partition table reaches 0x$(%x used-bytes), which is bigger than the largest supported flash size."
  unreachable

/**
Updates the '--flash_size'/'--flash-size' value in the 'write_flash_args' of the
  $flashing settings to $size-string.
*/
update-write-flash-size_ flashing/Map size-string/string -> none:
  args := flashing.get "write_flash_args"
  if not args: return
  for i := 0; i < args.size - 1; i++:
    if args[i] == "--flash_size" or args[i] == "--flash-size":
      args[i + 1] = size-string

/**
Detects the flash size (in bytes) of the device on $port by asking 'esptool'.
Returns null if the size could not be determined.

This is best-effort: it parses the human-readable 'esptool flash-id' output,
  which may change between esptool versions. Callers must treat a null result as
  "unknown" and continue -- the flash size that actually ends up on the device
  is taken from the partition table (see $build-esp32-image), not from here, so a
  broken detection only skips the early sanity check, it never breaks flashing.

Both stdout and stderr are captured (different esptool versions print the line
  on different streams), and the exit code is ignored. The 'flash-id' output is
  small, so the two pipes are drained sequentially, guarded by a timeout in case
  one stream ever emits more than fits in its buffer (which would otherwise
  deadlock the sequential drain).
*/
detect-flash-size_ esptool/List --port/string --chip/string -> int?:
  command := esptool + ["--port", port, "--chip", chip, "flash-id"]
  output/string? := null
  catch:
    process := pipe.fork --use-path --create-stdout --create-stderr command[0] command
    stdout-stream/pipe.Stream := process.stdout
    stderr-stream/pipe.Stream := process.stderr
    try:
      with-timeout --ms=30_000:
        out := stdout-stream.in.read-all
        err := stderr-stream.in.read-all
        output = "$(out ? out.to-string : "")$(err ? err.to-string : "")"
    finally:
      stdout-stream.close
      stderr-stream.close
      process.wait
  if not output: return null
  // Look for a line like "Detected flash size: 16MB".
  marker := "Detected flash size:"
  marker-index := output.index-of marker
  if marker-index < 0: return null
  rest := output[marker-index + marker.size ..]
  mb-index := rest.index-of "MB"
  if mb-index < 0: return null
  mb := int.parse rest[..mb-index].trim --if-error=: return null
  return mb * 0x100000

/**
Returns the major version reported by 'esptool version'.

Esptool 4 prints both "esptool.py v4.x.y" and "4.x.y", while esptool 5
  similarly uses "esptool v5.x.y". Scan every whitespace-separated word so
  this keeps working with either form.
*/
esptool-major-version_ esptool/List -> int?:
  output := pipe.backticks (esptool + ["version"])
  (output.split "\n").do: | line/string |
    (line.trim.split " ").do: | word/string |
      candidate := word
      if candidate.starts-with "v": candidate = candidate[1..]
      version := semver.SemanticVersion.parse candidate --if-error=: null
      if version: return version.major
  return null

write-partitions_ output-path/string partitions/Map --flashing/Map --ui/cli.Ui:
  flash-size := parse-flash-size_ flashing["flash_settings"]["flash_size"] --ui=ui

  out-image := ByteArray flash-size
  partitions.do: | offset/int content/ByteArray |
    out-image.replace offset content
  write-file output-path --ui=ui: it.write out-image

build-esp32-image invocation/cli.Invocation envelope/Envelope --config-encoded/ByteArray [--write] -> none:
  cli := invocation.cli
  ui := cli.ui

  partition-table-path := invocation["partitions"]

  firmware-bin := extract-binary-esp32 envelope --config-encoded=config-encoded
  binary := Esp32Binary firmware-bin
  flashing := envelope.entries.get AR-ENTRY-ESP32-FLASHING-JSON
      --if-present=: json.decode it
      --if-absent=: ui.abort "Envelope is missing a 'flashing.json' entry."

  partition-table-bytes := partition-table-path
      ? read-file partition-table-path --ui=ui
      : envelope.entries.get AR-ENTRY-ESP32-PARTITIONS-BIN
  partition-table := PartitionTable.decode partition-table-bytes

  // Map the file:<name>=<path> and empty:<name>=<size> partitions
  // to entries in the partition table by allocating at the end
  // of the used part of the flash image.
  partitions := {:}
  parsed-partitions := invocation["partition"]
  parsed-partitions.do: | entry/Map |
    description := ?
    is-file := entry.contains "file"
    if is-file: description = entry["file"]
    else: description = entry["empty"]
    assign-index := description.index-of "="
    if assign-index < 0: ui.abort "Malformed partition description '$description'."
    name := description[..assign-index]
    if not (0 < name.size <= 15): ui.abort "Malformed partition name '$name'."
    if partitions.contains name: ui.abort "Duplicate partition named '$name'."
    value := description[assign-index + 1..]
    partition-content/ByteArray := ?
    if is-file:
      partition-content = read-file value --ui=ui
    else:
      size := int.parse value --if-error=:
        ui.abort "Malformed partition size '$value'."
      partition-content = ByteArray size
    partition-content = pad partition-content 4096

    existing-partition := partition-table.find --name=name
    if existing-partition:
      if existing-partition.size < partition-content.size:
        ui.abort "Partition '$name' is too big to fit in designated partition ($partition-content.size > $existing-partition.size)."
      partitions[existing-partition.offset] = partition-content
    else:
      offset := partition-table.find-first-free-offset
      partition := Partition
          --name=name
          --type=0x41
          --subtype=0
          --offset=partition-table.find-first-free-offset
          --size=partition-content.size
          --flags=0
      partitions[offset] = partition-content
      partition-table.add partition

  // The bootloader partition is not part of the partition-table.
  bootloader-bin := envelope.entries.get AR-ENTRY-ESP32-BOOTLOADER-BIN

  // Use the partition table as the source of truth for the flash size. The
  // bootloader stores the flash size in its image header, and the ROM rejects
  // the whole partition table -- causing a silent boot loop -- if a partition
  // extends beyond it. Pick the smallest supported flash size that fits the
  // partition table (but never smaller than the size the envelope was built
  // for) and stamp it into the bootloader header and the flashing settings. We
  // only touch the bootloader when the size actually changes. When flashing to
  // a real device the chip is additionally checked to be at least this big (see
  // the 'flash' command).
  envelope-flash-size := parse-flash-size_ flashing["flash_settings"]["flash_size"] --ui=ui
  needed-flash-size := flash-size-covering_ partition-table.find-first-free-offset --ui=ui
  if needed-flash-size > envelope-flash-size:
    flash-size-mb := needed-flash-size / 0x100000
    bootloader-binary := Esp32Binary bootloader-bin
    bootloader-binary.set-flash-size-mb flash-size-mb
    bootloader-bin = bootloader-binary.bits
    flashing["flash_settings"]["flash_size"] = "$(flash-size-mb)MB"
    update-write-flash-size_ flashing "$(flash-size-mb)MB"
  bootloader-offset := int.parse flashing["bootloader"]["offset"][2..] --radix=16
  partitions[bootloader-offset] = bootloader-bin

  // The partition-table partition is not part of the partition-table.
  partitions-bin := partition-table.encode
  partitions-offset := int.parse flashing["partition-table"]["offset"][2..] --radix=16
  partitions[partitions-offset] = partitions-bin

  otadata-partition := partition-table.find-otadata
  otadata-partition-offset := otadata-partition.offset
  otadata-bin := envelope.entries.get AR-ENTRY-ESP32-OTADATA-BIN
  partitions[otadata-partition-offset] = otadata-bin

  app-partition := partition-table.find-app  // Typically called ota_0.
  app-partition-offset := app-partition.offset
  if message := too-big-message_ envelope firmware-bin --partition-size=app-partition.size:
    ui.abort message
  partitions[app-partition-offset] = firmware-bin

  // The device alternates between the OTA partitions when it is updated.
  partition-table.partitions.do: | partition/Partition |
    is-ota := partition.type == Partition.TYPE-APP and
        PartitionTable.PARTITION-SUBTYPE-APP-OTA-0 <= partition.subtype < PartitionTable.PARTITION-SUBTYPE-APP-TEST
    if is-ota and firmware-bin.size > partition.size:
      ui.emit --warning
          "Partition '$partition.name' is too small for this firmware ($firmware-bin.size > $partition.size). The device can't be updated to a firmware of this size."

  chip := binary.chip-name
  write.call partitions chip flashing

/**
Returns a message that says that the firmware is too big for the app partition,
  and what to do about it, or null if it fits.
*/
too-big-message_ envelope/Envelope firmware-bin/ByteArray --partition-size/int -> string?:
  if firmware-bin.size <= partition-size: return null
  message := "Firmware is too big to fit in designated partition ($firmware-bin.size > $partition-size)."
  plan := envelope.plan
  if not plan or not plan.is-native: return message
  options := []
  // Containers that are native code on their own have their own copies of the
  // libraries.
  if not plan.separate.is-empty: options.add "--combine"
  if plan.has-interpreter: options.add "--no-interpreter"
  if options.is-empty: return message
  message += " Use $(options.join " and ") to make native firmware smaller"
  if plan.has-interpreter: message += " (without the interpreter, it only runs containers that have their sources)"
  return "$message."

/** Returns the command that runs esptool. Aborts if there is no esptool. */
find-esptool_ --ui/cli.Ui -> List:
  esptool := find-esptool-or-null_
  if esptool: return esptool
  ui.abort "Cannot find 'esptool'. Install it, or set the environment variable 'ESPTOOL_PATH' to its path."
  unreachable

find-esptool-or-null_ -> List?:
  bin-extension := ?
  bin-name := system.program-path
  if platform == system.PLATFORM-WINDOWS:
    bin-name = bin-name.replace --all "\\" "/"
    bin-extension = ".exe"
  else:
    bin-extension = ""

  if esptool-path := os.env.get "ESPTOOL_PATH":
    if esptool-path.ends-with ".py":
      return ["python3$bin-extension", esptool-path]
    return [esptool-path]

  list := bin-name.split "/"
  dir := list[..list.size - 1].join "/"
  if not bin-name.ends-with ".toit" and dir != "":
    // This executable is supposed to live in 'bin', whereas the esptool is in 'lib/toit/bin'.
    esptool := "$dir/../lib/toit/bin/esptool$bin-extension"
    if file.is-file esptool:
      return [esptool]
  // Try to find esptool in PATH.
  esptool := "esptool$bin-extension"
  catch:
    pipe.backticks esptool "version"
    // Succeeded, so just return it.
    return [esptool]
  // An exception was thrown.
  // Try to find esptool.py in PATH.
  if system.platform != system.PLATFORM-WINDOWS:
    exit-value := pipe.system "esptool.py version > /dev/null 2>&1"
    if exit-value == 0:
      location := pipe.backticks "/bin/sh" "-c" "command -v esptool.py"
      return ["python3", location.trim]
  return null

find-ectool_ --ui/cli.Ui -> string:
  bin-extension := ?
  bin-name := system.program-path
  if platform == system.PLATFORM-WINDOWS:
    bin-name = bin-name.replace --all "\\" "/"
    bin-extension = ".exe"
  else:
    bin-extension = ""

  if ectool-path := os.env.get "ECTOOL_PATH":
    return ectool-path

  // Look next to the firmware binary.
  list := bin-name.split "/"
  dir := list[..list.size - 1].join "/"
  if dir != "":
    ectool := "$dir/ectool$bin-extension"
    if file.is-file ectool: return ectool
    // Also look in third_party/ectool/.
    ectool = "$dir/../third_party/ectool/ectool$bin-extension"
    if file.is-file ectool: return ectool

  // Try to find ectool in PATH.
  ectool := "ectool$bin-extension"
  if platform != system.PLATFORM-WINDOWS:
    location := pipe.backticks "/bin/sh" "-c" "command -v $ectool || true"
    if location.trim != "": return location.trim
  else:
    catch:
      pipe.backticks ectool "--help"
      return ectool
  ui.abort "Cannot find 'ectool'. Install it, or set the environment variable 'ECTOOL_PATH' to its path."
  unreachable

tool-cmd -> cli.Command:
  return cli.Command "tool"
      --help="Provides information about used external tools."
      --subcommands=[
        esptool-cmd,
        ectool-cmd,
      ]

esptool-cmd -> cli.Command:
  return cli.Command "esptool"
      --aliases=["esp-tool", "esp_tool"]
      --help="Prints the path and version of the found esptool."
      --examples=[
        cli.Example "Print the path and version of the found esptool."
            --arguments="-e ignored-envelope"
      ]
      --run=:: esptool it

esptool invocation/cli.Invocation -> none:
  ui := invocation.cli.ui
  esptool := find-esptool_ --ui=ui
  command := esptool.join " "
  version := pipe.backticks (esptool + ["version"])

  if ui.wants-structured:
    ui.emit --result {"command": esptool, "version": version}
  else if ui.wants-human:
    ui.emit --result "Command: $esptool\nVersion: $version"
  else:
    ui.emit --result "$command\n$version"

ectool-cmd -> cli.Command:
  return cli.Command "ectool"
      --help="Prints the path of the found ectool."
      --examples=[
        cli.Example "Print the path of the found ectool."
            --arguments="-e ignored-envelope",
      ]
      --run=:: ectool-info it

ectool-info invocation/cli.Invocation -> none:
  ui := invocation.cli.ui
  ectool := find-ectool_ --ui=ui
  if ui.wants-structured:
    ui.emit --result {"command": ectool}
  else:
    ui.emit --result "Command: $ectool"

flash-cmd -> cli.Command:
  return cli.Command "flash"
      --help="""
          Flash a firmware envelope to a device.

          The partition table is extracted from the envelope unless the
          '--partitions' option is used.

          The '--partition' option can be used to replace the content of existing
          partitions or to add custom partitions to the flashed image. If a
          partition with the given name exists, its content is replaced with the
          provided data. Otherwise, the partition is added on top of the partitions
          that are specified in the (potentially overridden) partition table.
          Newly added partitions are of type 0x41, subtype 0, and have no flags.

          Uses Espressif's esptool.py to flash the image. Use
          'ESPTOOL_PATH' to specify the path to the esptool.py script if you don't
          want to use the bundled version.

          nRF5340 firmware is flashed with OpenOCD. Supply an envelope, or a raw
          application binary or two-core TAR bundle through --binary. Use --port
          to capture the optional serial console.
          """
      --options=([
        cli.OptionPath "config",
        cli.OptionPath "port"
            --short-name="p",
        cli.OptionInt "baud"
            --help="Serial speed. Defaults to 921600 for ESP32 and 115200 for the nRF5340 console.",
        cli.OptionEnum "chip" ["esp32", "esp32c3", "esp32c6", "esp32p4", "esp32s2", "esp32s3"]
            --hidden
            --help="Deprecated. Don't use this option.",
        cli.OptionPatterns "partition"
            ["file:<name>=<path>", "empty:<name>=<size>"]
            --help="Replace the content of a partition or add a custom partition to the flashed image."
            --split-commas
            --multi,
        cli.OptionPath "partitions"
            --help="Override the partition table.",
      ] + container-plan-options_ + (firmware-nrf-cli.flash-options))
      --run=:: flash it

flash invocation/cli.Invocation -> none:
  input-path := invocation[OPTION-ENVELOPE]
  config-path := invocation["config"]
  port := invocation["port"]
  baud := invocation["baud"] or 921600
  partition-table-path := invocation["partitions"]

  ui := invocation.cli.ui

  if invocation["chip"]:
    ui.emit --warning "The 'chip' option is deprecated and should not be used."

  if binary-path := invocation["binary"]:
    if input-path: ui.abort "Choose either --envelope or --binary."
    exception := catch:
      images := firmware-nrf-flash.FlashImages.from-files binary-path --network-path=invocation["network-image"]
      firmware-nrf-cli.flash-firmware invocation images
    if exception: ui.abort "$exception"
    return
  if invocation["network-image"]: ui.abort "--network-image requires --binary."
  envelope := Envelope.load (require-envelope_ invocation) --ui=ui

  check-container-plan-options_ invocation envelope
  if envelope.kind == Envelope.KIND-ZEPHYR:
    exception := catch:
      binary := extract-binary-zephyr envelope
      layout := firmware-zephyr.Layout binary
      validate-nrf5340-envelope-layout_ binary layout
      network := envelope.entries.get AR-ENTRY-ZEPHYR-NETWORK-BIN
      images := firmware-nrf-flash.FlashImages binary --network=network --scan-size=layout.extension-offset
      firmware-nrf-cli.flash-firmware invocation images
    if exception: ui.abort "$exception"
    return

  if not port: ui.abort "Missing required option '--port'."

  if envelope.kind == Envelope.KIND-EC618:
    flash-ec618 invocation envelope
    return

  if envelope.kind != Envelope.KIND-ESP32:
    ui.abort "Only ESP32, EC618 and nRF5340 envelopes can be flashed."

  if platform != system.PLATFORM-WINDOWS:
    stat := file.stat port
    if not stat: ui.abort "The port '$port' doesn't exist. Is the device connected?"
    if stat[file.ST-TYPE] != file.CHARACTER-DEVICE: ui.abort "Not a serial port: '$port'."

  // Resolve the external tool before building the image or creating temporary
  // partition files, so a missing esptool fails without leaving file output.
  esptool := find-esptool_ --ui=ui

  config-encoded := ByteArray 0
  if config-path:
    config-encoded = read-config config-path --ui=ui

  compile-esp32-containers_ invocation envelope
  build-esp32-image invocation envelope --config-encoded=config-encoded
      --write=: | partitions/Map chip/string flashing/Map |
        tmp := directory.mkdtemp "/tmp/toit-flash-"
        try:
          partition-args := []
          partitions.do: | offset/int contents/ByteArray |
            tmp-file := "$tmp/partition-$offset"
            write-file tmp-file --ui=ui: it.write contents
            partition-args.add "0x$(%x offset)"
            partition-args.add tmp-file

          esptool-major := esptool-major-version_ esptool
          if not esptool-major:
            ui.abort "Could not determine the esptool version."
          if esptool-major < 5:
            ui.abort "Esptool 5 or newer is required, but found version $esptool-major."

          // Verify that the device's flash is big enough for the partition
          // table. 'build-esp32-image' derived the required flash size from the
          // partition table and stored it in the flashing settings.
          // Any serial interaction with an ESP32-S2 using its integrated USB
          // peripheral takes it out of manually entered download mode. Running
          // 'flash-id' here would therefore make the port disappear before the
          // actual 'write-flash' command gets a chance to open it.
          if chip != "esp32s2":
            required-flash-size := parse-flash-size_ flashing["flash_settings"]["flash_size"] --ui=ui
            detected-flash-size := detect-flash-size_ esptool --port=port --chip=chip
            if detected-flash-size and detected-flash-size < required-flash-size:
              ui.abort "The partition table needs $(required-flash-size / 0x100000)MB of flash, but the device only has $(detected-flash-size / 0x100000)MB."
            if not detected-flash-size:
              ui.emit --warning "Could not determine the device's flash size; skipping the flash-size check."
          before-args := flashing["extra_esptool_args"]["before"]
          after-args := flashing["extra_esptool_args"]["after"]
          write-flash-args := flashing["write_flash_args"]
          before-args = before-args.replace --all "default_reset" "default-reset"
          before-args = before-args.replace --all "no_reset" "no-reset"
          after-args = after-args.replace --all "hard_reset" "hard-reset"
          after-args = after-args.replace --all "no_reset" "no-reset"
          write-flash-args.map --in-place:
            if it == "--flash_mode": "--flash-mode"
            else if it == "--flash_size": "--flash-size"
            else if it == "--flash_freq": "--flash-freq"
            else: it

          code := pipe.run-program esptool + [
            "--port", port,
            "--baud", "$baud",
            "--chip", chip,
            "--before", before-args,
            "--after", after-args
          ] + ["write-flash"] + write-flash-args + partition-args
          if code != 0: exit 1
        finally:
          directory.rmdir --recursive tmp

flash-ec618 invocation/cli.Invocation envelope/Envelope -> none:
  ui := invocation.cli.ui
  config-path := invocation["config"]
  port := invocation["port"]

  // Resolve the external tool before building the image or creating the
  // temporary binpkg, so a missing ectool fails without leaving file output.
  ectool := find-ectool_ --ui=ui

  config-encoded := ByteArray 0
  if config-path:
    config-encoded = read-config config-path --ui=ui

  firmware-bin := extract-binary-ec618 envelope --config-encoded=config-encoded --ui=ui

  // Program the CP (modem-core) image when the envelope carries one. A CP
  // that does not match the AP PLAT resets the chip a few seconds after the
  // modem is enabled, so flashing the matching CP is the default.
  // TODO(florian): add a command-line flag to skip the CP burn (e.g. for
  // faster iteration when the CP is known to already match).
  cp := envelope.entries.get AR-ENTRY-EC618-CP-BIN
  burn-cp := cp ? "y" : "n"

  binpkg := convert-to-binpkg firmware-bin --cp=cp
  tmp := directory.mkdtemp "/tmp/toit-flash-"
  try:
    binpkg-path := "$tmp/toit.binpkg"
    write-file binpkg-path --ui=ui: it.write binpkg

    code := pipe.run-program [ectool, "burn", "--burn_bl", "n", "--burn_cp", burn-cp, "-f", binpkg-path]
    if code != 0: exit 1
  finally:
    directory.rmdir --recursive tmp

/**
Builds one .binpkg zone record: a 364-byte image header followed by the
zone's data.

The image header carries the application $name at offset 0, the data size
at offset 76, and the subsystem identifier ($subsystem, e.g. "AP" or "CP")
at offset 336. ectool burns each zone to a fixed address derived from the
subsystem, so the other header fields can stay zero.
*/
binpkg-zone --name/string --subsystem/string data/ByteArray -> ByteArray:
  IMAGE-HEADER-SIZE ::= 364
  image-header := ByteArray IMAGE-HEADER-SIZE
  image-header.replace 0 name.to-byte-array
  LITTLE-ENDIAN.put-uint32 image-header 76 data.size
  image-header.replace 336 subsystem.to-byte-array
  return image-header + data

/**
Converts a raw AP firmware binary to .binpkg format, optionally appending
a CP (modem-core) zone.

The binpkg format is a 52-byte (zero-filled) file header followed by one
or more zones, each a 364-byte image header plus the zone's data.
*/
convert-to-binpkg firmware-bin/ByteArray --cp/ByteArray?=null --app-name/string="toit" -> ByteArray:
  BINPKG-HEADER-SIZE ::= 52
  result := (ByteArray BINPKG-HEADER-SIZE) + (binpkg-zone --name=app-name --subsystem="AP" firmware-bin)
  if cp: result += binpkg-zone --name="cp" --subsystem="CP" cp
  return result

get-flags envelope/Envelope -> Map?:
  properties := envelope.entries.get AR-ENTRY-PROPERTIES
      --if-present=: json.decode it
  return properties and properties.get PROPERTY-CONTAINER-FLAGS

extract-binary-esp32 envelope/Envelope --config-encoded/ByteArray -> ByteArray:
  containers ::= []
  entries := envelope.entries
  plan := envelope.plan
  properties := entries.get AR-ENTRY-PROPERTIES
      --if-present=: json.decode it
      --if-absent=: {:}
  flags := get-flags envelope

  // The system image, if any, must be the first image, so
  // we reserve space for it in the list of containers.
  has-system-image := entries.contains SYSTEM-CONTAINER-NAME
  if has-system-image: containers.add null

  // Compute relocatable images for all the non-system containers.
  non-system-images := {:}
  entries.do: | name/string content/ByteArray |
    if name == SYSTEM-CONTAINER-NAME or not is-container-name name:
      continue.do  // Skip.
    assets := entries.get "+$name"
    // Containers that are compiled to native code keep the ids they have
    // when they run their bytecodes.
    entry := extract-container name flags content
        --assets=assets
        --word-size=envelope.word-size
        --id=(plan and plan.ids.get name)
    containers.add entry
    non-system-images[name] = entry.id.to-byte-array

  if has-system-image:
    name := SYSTEM-CONTAINER-NAME
    content := entries[name]
    // TODO(kasper): Take any other system assets into account.
    system-assets := {:}
    // Encode any WiFi information.
    properties.get "wifi" --if-present=: system-assets["wifi"] = tison.encode it
    if plan:
      plan.add-combined-assets system-assets
          --entries=entries
          --flags=(properties.get PROPERTY-CONTAINER-FLAGS)
      plan.combined.do --keys: | container/string |
        non-system-images[container] = plan.ids[container].to-byte-array
    // Encode any non-system image names.
    if not non-system-images.is-empty: system-assets["images"] = tison.encode non-system-images
    // Encode the system assets and add them to the container.
    assets-encoded := assets.encode system-assets
    containers[0] = extract-container name flags content --assets=assets-encoded --word-size=envelope.word-size

  firmware-bin := entries.get AR-ENTRY-ESP32-FIRMWARE-BIN
  if not firmware-bin:
    throw "cannot find $AR-ENTRY-ESP32-FIRMWARE-BIN entry in envelope '$envelope.path'"

  system-uuid/Uuid? := null
  if properties.contains "uuid":
    system-uuid = Uuid.parse properties["uuid"] --if-error=(: null)
  system-uuid = system-uuid or sdk-version-uuid --sdk-version=envelope.sdk-version

  return extract-binary-content
      --binary-input=firmware-bin
      --containers=containers
      --system-uuid=system-uuid
      --config-encoded=config-encoded

/**
Extracts the container with the given $name and $content.

The image of a snapshot gets an id that is computed from the snapshot and
  its $assets, unless it is given as $id.
*/
extract-container -> ContainerEntry
    name/string flags/Map? content/ByteArray
    --word-size/int
    --assets/ByteArray?
    --id/Uuid?=null:
  header/ImageHeader := ?
  relocatable/ByteArray := ?
  if is-snapshot-bundle content:
    snapshot-bundle := SnapshotBundle name content
    snapshot-uuid ::= snapshot-bundle.uuid
    program := snapshot-bundle.decode
    image := build-image program word-size
        --system-uuid=Uuid.NIL
        --snapshot-uuid=snapshot-uuid
        --id=(id or (image-id --snapshot-uuid=snapshot-uuid --assets=assets))
    header = ImageHeader image.all-memory --word-size=word-size
    if header.snapshot-uuid != snapshot-uuid: throw "corrupt snapshot uuid encoding"
    relocatable = image.build-relocatable
  else:
    header = decode-image content --word-size=word-size
    relocatable = content
  flag-bits := flags and flags.get name
  flag-bits = flag-bits or 0
  return ContainerEntry header.id name relocatable --flags=flag-bits --assets=assets --word-size=word-size

update-envelope invocation/cli.Invocation [block] -> none:
  input-path := require-envelope_ invocation
  output-path := invocation[OPTION-OUTPUT]
  if not output-path: output-path = input-path

  ui := invocation.cli.ui

  existing := Envelope.load input-path --ui=ui
  block.call existing

  envelope := Envelope.create existing.entries
      --sdk-version=existing.sdk-version
      --kind=existing.kind
      --word-size=existing.word-size
  envelope.store output-path --ui=ui

extract-binary-content -> ByteArray
    --binary-input/ByteArray
    --containers/List
    --system-uuid/Uuid
    --config-encoded/ByteArray:
  binary := Esp32Binary binary-input
  image-count := containers.size
  image-table := ByteArray 8 * image-count

  table-address := binary.extend-drom-address
  relocation-base := table-address + 5 * 4 + image-table.size
  images := []
  index := 0
  containers.do: | container/ContainerEntry |
    image-size := container.relocated-size

    LITTLE-ENDIAN.put-uint32 image-table index * 8
        relocation-base
    LITTLE-ENDIAN.put-uint32 image-table index * 8 + 4
        image-size
    image-bits := container.relocate
        --relocation-base=relocation-base
        --system-uuid=system-uuid
        --attach-assets
    images.add image-bits
    relocation-base += image-bits.size
    index++

  // Build the DROM extension by adding a header in front of the
  // table entries. The header will be patched later when we know
  // the total sizes.
  extension-header := ByteArray 5 * 4
  LITTLE-ENDIAN.put-uint32 extension-header (0 * 4) 0x98dfc301
  LITTLE-ENDIAN.put-uint32 extension-header (3 * 4) image-count
  extension := extension-header + image-table
  images.do: extension += it

  // Now add the device-specific configurations at the end.
  used-size := extension.size
  config-size := ByteArray 4
  LITTLE-ENDIAN.put-uint32 config-size 0 config-encoded.size
  extension += config-size
  extension += config-encoded

  // If the encoded config is small, we make sure to reserve
  // more space so the config area is guaranteed to be useful
  // for slightly larger configs without changing the free
  // size in the header. Usually, the padding we do after this
  // is more than enough, but we want a guarantee to have some
  // space available.
  reserved := 1024 - config-encoded.size
  if reserved > 0: extension += ByteArray reserved

  // Segment data must be word aligned. The flash-mapped segments that
  // follow keep their alignment within the flash pages because the
  // binary lays out its segments again (see $Esp32Binary.patch-extend-drom),
  // so there is no need to pad to a full flash page.
  extension = pad extension 4
  free-size := extension.size - used-size

  // Update the extension header.
  checksum := 0xb3147ee9
  LITTLE-ENDIAN.put-uint32 extension (1 * 4) used-size
  LITTLE-ENDIAN.put-uint32 extension (2 * 4) free-size
  4.repeat: checksum ^= LITTLE-ENDIAN.uint32 extension (it * 4)
  LITTLE-ENDIAN.put-uint32 extension (4 * 4) checksum

  binary.patch-extend-drom system-uuid table-address extension
  return binary.bits

show-cmd -> cli.Command:
  return cli.Command "show"
      --help="Show the contents of the given firmware envelope."
      --options=[
        cli.OptionEnum "output-format" ["human", "json"]
            --default="human",
        cli.Flag "all"
            --help="Show all information, including non-container entries."
            --short-name="a",
        cli.OptionPath "output"
            --help="Write output to the given file."
            --short-name="o",
      ]
      --run=:: show it

show invocation/cli.Invocation -> none:
  input-path := require-envelope_ invocation
  output-path := invocation["output"]
  output-format := invocation["output-format"]
  show-all := invocation["all"]

  ui := invocation.cli.ui

  envelope := Envelope.load input-path --ui=ui
  kind-string := ?
  if envelope.kind == Envelope.KIND-ESP32:
    kind-string = Envelope.KIND-STRING-ESP32
  else if envelope.kind == Envelope.KIND-EC618:
    kind-string = Envelope.KIND-STRING-EC618
  else if envelope.kind == Envelope.KIND-HOST:
    kind-string = Envelope.KIND-STRING-HOST
  else if envelope.kind == Envelope.KIND-ZEPHYR:
    kind-string = Envelope.KIND-STRING-ZEPHYR
  else:
    unreachable

  result := {
    "envelope-format-version": envelope.version_,
    "kind": kind-string,
    "sdk-version": envelope.sdk-version,
  }

  if envelope.kind == Envelope.KIND-ESP32:
    firmware-bin := extract-binary-esp32 envelope --config-encoded=#[]
    binary := Esp32Binary firmware-bin
    result["chip"] = binary.chip-name

  if envelope.kind == Envelope.KIND-ESP32 or envelope.kind == Envelope.KIND-HOST:
    // Native firmware can be extracted from envelopes with native support.
    has-support := envelope.entries.contains firmware-native.AR-ENTRY-NATIVE-SUPPORT
    result["native"] = has-support ? "supported" : "not supported"

  // Add the containers after the chip name for esthetical reasons.
  entries-json := build-entries-json envelope
  result["containers"] = entries-json["containers"]

  if show-all:
    result["entries"] = entries-json["entries"]

  if output-path:
    write-file output-path --ui=ui: it.write (json.encode result)
    return

  output := ""
  if ui.wants-human:
    output = json-to-human result: | chain/List |
      chain.size != 2 or (chain[0] != "containers" and chain[0] != "entries")
    ui.emit --result output
  else:
    ui.emit-map --result result

capitalize_ str/string -> string:
  if str == "": return ""
  return str[..1].to-ascii-upper + str[1..]

humanize-key_ key/string -> string:
  parts := key.split "-"
  parts.map --in-place: it == "sdk" ? "SDK" : it
  parts[0] = capitalize_ parts[0]
  return parts.join " "

json-to-human o/any --indentation/int=0 --skip-indentation/bool=false --chain/List=[] [should-humanize] -> string:
  result := ""
  if o is Map:
    o.do: | key/string value |
      new-chain := chain + [key]
      human-key := (should-humanize.call new-chain) ? (humanize-key_ key) : key
      if not skip-indentation:
        result += " " * indentation
      else:
        skip-indentation = false
      result += "$human-key: "
      if value is not Map and value is not List:
        result += "$value\n"
      else:
        result += "\n"
        result += json-to-human value --indentation=(indentation + 2) --chain=new-chain should-humanize
  else if o is List:
    o.do: | value |
      if not skip-indentation:
        result += " " * indentation
      else:
        skip-indentation = false
      result += "-"
      if value is Map:
        result += " "
        result += json-to-human value --indentation=(indentation + 2) --skip-indentation --chain=chain should-humanize
      else if value is List:
        result += "\n"
        result += json-to-human value --indentation=(indentation + 2) --chain=chain should-humanize
      else:
        result += " $value\n"
  else:
    if not skip-indentation:
      result += " " * indentation
    else:
      skip-indentation = false
    result += "$o\n"

  return result

class Envelope implements firmware-combine.Envelope:
  static MARKER ::= 0x0abeca70

  static KIND-ESP32 ::= 0
  static KIND-HOST  ::= 1
  static KIND-EC618 ::= 2
  // 3 and 4 are used by the pending RP2350 and RP2040 ports.
  static KIND-ZEPHYR ::= 5

  static KIND-STRING-ESP32 ::= "esp32"
  static KIND-STRING-HOST  ::= "host"
  static KIND-STRING-EC618 ::= "ec618"
  static KIND-STRING-ZEPHYR ::= "zephyr"

  static INFO-ENTRY-MARKER-OFFSET   ::= 0
  static INFO-ENTRY-VERSION-OFFSET  ::= 4
  static INFO-ENTRY-SIZE            ::= 8

  version_/int

  path/string? ::= null
  sdk-version/string
  kind/int
  word-size/int
  entries/Map ::= {:}

  static load path/string --ui/cli.Ui -> Envelope:
    read-file path --ui=ui: | reader/io.Reader |
      exception := catch: return Envelope.load_ path reader
      ui.abort "Not a valid envelope: '$path' ($exception)."
    unreachable

  constructor.load_ .path/string reader/io.Reader:
    version_ = -1
    sdk-version = ""
    kind = -1
    word-size = -1
    ar := ar.ArReader reader
    while file := ar.next:
      if file.name == AR-ENTRY-INFO:
        version_ = validate file.content
      else if file.name == AR-ENTRY-METADATA:
        metadata := json.decode file.content
        sdk-version = metadata[META-SDK-VERSION]
        kind-string := metadata[META-KIND]
        if kind-string == KIND-STRING-ESP32:
          kind = KIND-ESP32
        else if kind-string == KIND-STRING-HOST:
          kind = KIND-HOST
        else if kind-string == KIND-STRING-EC618:
          kind = KIND-EC618
        else if kind-string == KIND-STRING-ZEPHYR:
          kind = KIND-ZEPHYR
        else:
          throw "unsupported kind: $kind-string"
        word-size = metadata[META-WORD-SIZE]
      else:
        entries[file.name] = file.content
    if version_ == -1: throw "missing info entry"
    if sdk-version == "": throw "missing or corrupt metadata entry"
    if kind == KIND-ZEPHYR:
      if (version_ != ENVELOPE-FORMAT-VERSION-ZEPHYR and
          version_ != ENVELOPE-FORMAT-VERSION-ZEPHYR-NRF5340) or word-size != 4:
        throw "Invalid Zephyr envelope version or word size"
      if (entries.contains AR-ENTRY-ZEPHYR-NETWORK-BIN) !=
          (version_ == ENVELOPE-FORMAT-VERSION-ZEPHYR-NRF5340):
        throw "Zephyr envelope version and controller contents disagree"

  /**
  The source archives of the containers that are installed from source, as a map
    from container names to archives.

  They are stored with the uuids of the snapshots that they were compiled to.
    Older versions of the firmware tool can replace or uninstall containers, but
    they don't know about the sources. The archives that don't belong to the
    snapshot of their container are left out.
  */
  container-sources -> Map:
    result := {:}
    entries.get AR-ENTRY-CONTAINER-SOURCES --if-present=: | encoded/ByteArray |
      (tison.decode encoded).do: | name/string source/Map |
        if (snapshot-uuid_ name) == source["snapshot"]: result[name] = source["archive"]
    return result

  /** Sets the source archives. The containers must have been installed already. */
  container-sources= sources/Map -> none:
    if sources.is-empty:
      entries.remove AR-ENTRY-CONTAINER-SOURCES
      return
    encoded := sources.map: | name/string archive/ByteArray |
      { "snapshot": snapshot-uuid_ name, "archive": archive }
    entries[AR-ENTRY-CONTAINER-SOURCES] = tison.encode encoded

  snapshot-uuid_ name/string -> ByteArray?:
    content := entries.get name
    if not content or not is-snapshot-bundle content: return null
    return (SnapshotBundle name content).uuid.to-byte-array

  // How the containers run when the firmware is extracted, or null if that
  // hasn't been decided.
  plan/firmware-combine.ContainerPlan? := null

  is-host -> bool:
    return kind == KIND-HOST

  container-names -> List:
    return entries.keys.filter: (is-container-name it) and it != SYSTEM-CONTAINER-NAME

  esp32-chip-name -> string:
    return (Esp32Binary entries[AR-ENTRY-ESP32-FIRMWARE-BIN]).chip-name

  constructor.create .entries --.sdk-version --.kind --.word-size:
    version_ = ENVELOPE-FORMAT-VERSION-ESP32-HOST
    if kind == KIND-EC618:
      version_ = ENVELOPE-FORMAT-VERSION-EC618
    else if kind == KIND-ZEPHYR:
      version_ = ENVELOPE-FORMAT-VERSION-ZEPHYR
      if entries.contains AR-ENTRY-ZEPHYR-NETWORK-BIN:
        version_ = ENVELOPE-FORMAT-VERSION-ZEPHYR-NRF5340

  store path/string --ui/cli.Ui -> none:
    write-file path --ui=ui: | writer/io.Writer |
      ar := ar.ArWriter writer

      // Add the envelope info entry.
      info := ByteArray INFO-ENTRY-SIZE
      LITTLE-ENDIAN.put-uint32 info INFO-ENTRY-MARKER-OFFSET MARKER
      LITTLE-ENDIAN.put-uint32 info INFO-ENTRY-VERSION-OFFSET version_
      ar.add AR-ENTRY-INFO info

      kind-string := ""
      if kind == KIND-ESP32:
        kind-string = KIND-STRING-ESP32
      else if kind == KIND-HOST:
        kind-string = KIND-STRING-HOST
      else if kind == KIND-EC618:
        kind-string = KIND-STRING-EC618
      else if kind == KIND-ZEPHYR:
        kind-string = KIND-STRING-ZEPHYR
      else:
        throw "unsupported kind: $(kind)"

      metadata := json.encode {
        META-SDK-VERSION: sdk-version,
        META-KIND: kind-string,
        META-WORD-SIZE: word-size,
      }
      ar.add AR-ENTRY-METADATA metadata

      // Add all other entries.
      entries.do: | name/string content/ByteArray |
        ar.add name content

  static validate info/ByteArray -> int:
    if info.size < INFO-ENTRY-SIZE:
      throw "malformed info entry"
    marker := LITTLE-ENDIAN.uint32 info 0
    version := LITTLE-ENDIAN.uint32 info 4
    if marker != MARKER:
      throw "malformed info entry"
    if version != ENVELOPE-FORMAT-VERSION-ESP32-HOST and
        version != ENVELOPE-FORMAT-VERSION-EC618 and
        version != ENVELOPE-FORMAT-VERSION-ZEPHYR and
        version != ENVELOPE-FORMAT-VERSION-ZEPHYR-NRF5340:
      throw "unsupported version $version"
    return version

class RelocationInformation:
  relocation-bytes/ByteArray
  word-size/int  // In bytes.

  constructor.from relocatable/ByteArray --.word-size:
    chunk-size := get-relocatable-chunk-byte-size --word-size=word-size
    chunk-count := ceil_ relocatable.size chunk-size
    relocation-bytes = ByteArray chunk-count * word-size
    for i := 0; i < chunk-count; i++:
      relocation-bytes.replace (i * word-size) relocatable[i * chunk-size..i * chunk-size + word-size]

  /**
  Applies the relocation information to the given relocated $image.

  The provided $image may be bigger than the original relocatable image from which
    the relocation information was extracted. In that case the extra bytes are
    assumed not to contain pointers.
  */
  apply-to image/ByteArray -> ByteArray:
    relocatable-chunk-size := get-relocatable-chunk-byte-size --word-size=word-size
    relocated-chunk-size := get-relocated-chunk-byte-size --word-size=word-size
    result := ByteArray (ceil_ image.size relocated-chunk-size) * relocatable-chunk-size

    image-offset := 0
    result-offset := 0
    relocation-offset := 0
    // We are attaching assets to the image, so for some parts of the image we
    // don't always have relocation information. Just use a zero-filled word.
    no-relocation-bytes := ByteArray word-size
    List.chunk-up 0 image.size relocated-chunk-size: | from/int to/int chunk-size/int |
      chunk := image[from..to]
      image-offset += chunk-size

      relocation-info := relocation-offset < relocation-bytes.size
          ? relocation-bytes[relocation-offset..relocation-offset + word-size]
          : no-relocation-bytes
      relocation-offset += word-size

      result.replace result-offset relocation-info
      result-offset += relocation-info.size
      result.replace result-offset chunk
      result-offset += chunk-size

    return result

  static relocated-size relocatable-size/int --word-size/int -> int:
    relocatable-chunk-size := get-relocatable-chunk-byte-size --word-size=word-size
    relocated-chunk-size := get-relocated-chunk-byte-size --word-size=word-size
    chunk-count := ceil_ relocatable-size relocatable-chunk-size
    // One word of every chunk is used for relocation information.
    return chunk-count * relocated-chunk-size

  static get-relocatable-chunk-byte-size --word-size/int -> int:
    word-bit-size := word-size * 8
    // One word for the relocation-information, followed by one word for each bit of it.
    chunk-word-size := 1 + word-bit-size
    return chunk-word-size * word-size

  static get-relocated-chunk-byte-size --word-size/int -> int:
    word-bit-size := word-size * 8
    return word-size * word-bit-size

ceil_ x/int y/int -> int:
  return (x + y - 1) / y

class ContainerEntry implements firmware-ec618.Container firmware-zephyr.Container:
  id/Uuid
  name/string
  flags/int
  relocatable/ByteArray
  assets/ByteArray?
  word-size/int

  constructor .id .name .relocatable --.flags --.assets --.word-size:

  relocated-size -> int:
    return relocatable.size - (RelocationInformation.relocated-size relocatable.size --word-size=word-size)

  /**
  Relocates the container to the given $relocation-base and updates the header.

  Also attaches the container's assets if $attach-assets is true.

  The header is updated with the given $system-uuid and the container's $flags.
  */
  relocate --relocation-base/int --attach-assets/bool --system-uuid/Uuid -> ByteArray:
    out := io.Buffer
    output := BinaryRelocatedOutput out relocation-base --word-size=word-size
    output.write relocatable
    image-bits := out.bytes
    image-bits = pad image-bits 4

    image-header ::= ImageHeader image-bits --word-size=word-size
    image-header.system-uuid = system-uuid
    image-header.flags = flags

    if attach-assets and assets:
      image-header.flags |= IMAGE-FLAG-HAS-ASSETS
      assets-size := ByteArray 4
      LITTLE-ENDIAN.put-uint32 assets-size 0 assets.size
      image-bits += assets-size
      image-bits += assets
      image-bits = pad image-bits 4

    return image-bits

  relocation-information -> RelocationInformation:
    return RelocationInformation.from relocatable --word-size=word-size

class ImageHeader:
  static MARKER-OFFSET_        ::= 0
  static ID-OFFSET_            ::= 8
  static METADATA-OFFSET_      ::= 24
  static UUID-OFFSET_          ::= 32

  static MARKER_ ::= 0xdeadface

  header_/ByteArray
  word-size/int

  constructor image/ByteArray --.word-size:
    header_ = validate image --word-size=word-size

  static snapshot-uuid-offset_ word-size/int -> int:
    return 48 + 7 * 2 * word-size  // 7 tables and lists.

  static header-size_ word-size/int -> int:
    return (snapshot-uuid-offset_ word-size) + Uuid.SIZE

  flags -> int:
    return header_[METADATA-OFFSET_]

  flags= value/int -> none:
    header_[METADATA-OFFSET_] = value

  id -> Uuid:
    return read-uuid_ ID-OFFSET_

  snapshot-uuid -> Uuid:
    return read-uuid_ (snapshot-uuid-offset_ word-size)

  system-uuid -> Uuid:
    return read-uuid_ UUID-OFFSET_

  system-uuid= value/Uuid -> none:
    write-uuid_ UUID-OFFSET_ value

  read-uuid_ offset/int -> Uuid:
    return Uuid header_[offset .. offset + Uuid.SIZE]

  write-uuid_ offset/int value/Uuid -> none:
    header_.replace offset value.to-byte-array

  static validate image/ByteArray --word-size/int -> ByteArray:
    if image.size < (header-size_ word-size): throw "image too small"
    marker := LITTLE-ENDIAN.uint32 image MARKER-OFFSET_
    if marker != MARKER_: throw "image has wrong marker ($(%x marker) != $(%x MARKER_))"
    return image[0..(header-size_ word-size)]

/*
The image format is as follows:

  typedef struct {
    uint8_t magic;              /*!< Magic word ESP_IMAGE_HEADER_MAGIC */
    uint8_t segment_count;      /*!< Count of memory segments */
    uint8_t spi_mode;           /*!< flash read mode (esp_image_spi_mode_t as uint8_t) */
    uint8_t spi_speed: 4;       /*!< flash frequency (esp_image_spi_freq_t as uint8_t) */
    uint8_t spi_size: 4;        /*!< flash chip size (esp_image_flash_size_t as uint8_t) */
    uint32_t entry_addr;        /*!< Entry address */
    uint8_t wp_pin;             /*!< WP pin when SPI pins set via efuse (read by ROM bootloader,
                                * the IDF bootloader uses software to configure the WP
                                * pin and sets this field to 0xEE=disabled) */
    uint8_t spi_pin_drv[3];     /*!< Drive settings for the SPI flash pins (read by ROM bootloader) */
    esp_chip_id_t chip_id;      /*!< Chip identification number */
    uint8_t min_chip_rev;       /*!< Minimum chip revision supported by image */
    uint8_t reserved[8];        /*!< Reserved bytes in additional header space, currently unused */
    uint8_t hash_appended;      /*!< If 1, a SHA256 digest "simple hash" (of the entire image) is appended after the checksum.
                                * Included in image length. This digest
                                * is separate to secure boot and only used for detecting corruption.
                                * For secure boot signed images, the signature
                                * is appended after this (and the simple hash is included in the signed data). */
  } __attribute__((packed)) esp_image_header_t;

See https://docs.espressif.com/projects/esp-idf/en/latest/api-reference/system/app_image_format.html
for more details on the format.
*/

interface AddressMap:
  drom-map-start -> int
  drom-map-end -> int
  irom-map-start -> int
  irom-map-end -> int

// See <chiptype>/include/soc/soc.h for these constants.
// drom-map-start is the constant SOC_DROM_LOW.
// drom-map-end is the constant SOC_DROM_HIGH.
// irom-map-start is the constant SOC_IROM_LOW.
// irom-map-end is the constant SOC_IROM_HIGH.
class Esp32AddressMap implements AddressMap:
  drom-map-start ::= 0x3f400000
  drom-map-end   ::= 0x3f800000
  irom-map-start ::= 0x400d0000
  irom-map-end   ::= 0x40400000

class Esp32C3AddressMap implements AddressMap:
  drom-map-start ::= 0x3c000000
  drom-map-end   ::= 0x3c800000
  irom-map-start ::= 0x42000000
  irom-map-end   ::= 0x42800000

class Esp32C6AddressMap implements AddressMap:
  // TODO(florian): the DROM/IROM map is dependent on SOC_MMU_PAGE_SIZE which
  // can be configured through sdkconfig.
  drom-map-start ::= 0x42000000
  drom-map-end   ::= 0x43000000
  irom-map-start ::= 0x42000000
  irom-map-end   ::= 0x43000000

class Esp32P4AddressMap implements AddressMap:
  drom-map-start ::= 0x40000000
  drom-map-end   ::= 0x44000000
  irom-map-start ::= 0x40000000
  irom-map-end   ::= 0x44000000

class Esp32S2AddressMap implements AddressMap:
  drom-map-start ::= 0x3f000000
  drom-map-end   ::= 0x3ff80000
  irom-map-start ::= 0x40080000
  irom-map-end   ::= 0x40800000

class Esp32S3AddressMap implements AddressMap:
  drom-map-start ::= 0x3c000000
  drom-map-end   ::= 0x3e000000
  irom-map-start ::= 0x42000000
  irom-map-end   ::= 0x44000000

class Esp32Binary:
  static MAGIC-OFFSET_         ::= 0
  static SEGMENT-COUNT-OFFSET_ ::= 1
  static SPI-SIZE-OFFSET_      ::= 3
  static CHIP-ID-OFFSET_       ::= 12
  static HASH-APPENDED-OFFSET_ ::= 23
  static HEADER-SIZE_          ::= 24
  static MAX-SEGMENTS_         ::= 16  // ESP_IMAGE_MAX_SEGMENTS.
  static MMU-PAGE-SIZE_        ::= 0x10000

  static ESP-IMAGE-HEADER-MAGIC_ ::= 0xe9
  static ESP-CHECKSUM-MAGIC_     ::= 0xef

  // Chip IDs are defined in Kconfig ('IDF_FIRMWARE_CHIP_ID').
  static ESP-CHIP-ID-ESP32    ::= 0x0000  // Chip ID: ESP32.
  static ESP-CHIP-ID-ESP32-C3 ::= 0x0005  // Chip ID: ESP32-C3.
  static ESP-CHIP-ID-ESP32-C6 ::= 0x000d  // Chip ID: ESP32-C6.
  static ESP-CHIP-ID-ESP32-H2 ::= 0x000a  // Chip ID: ESP32-H2.
  static ESP-CHIP-ID-ESP32-P4 ::= 0x0012  // Chip ID: ESP32-P4.
  static ESP-CHIP-ID-ESP32-S2 ::= 0x0002  // Chip ID: ESP32-S2.
  static ESP-CHIP-ID-ESP32-S3 ::= 0x0009  // Chip ID: ESP32-S3.

  static CHIP-ADDRESS-MAPS_ ::= {
      ESP-CHIP-ID-ESP32    : Esp32AddressMap,
      ESP-CHIP-ID-ESP32-C3 : Esp32C3AddressMap,
      ESP-CHIP-ID-ESP32-C6 : Esp32C6AddressMap,
      ESP-CHIP-ID-ESP32-P4 : Esp32P4AddressMap,
      ESP-CHIP-ID-ESP32-S2 : Esp32S2AddressMap,
      ESP-CHIP-ID-ESP32-S3 : Esp32S3AddressMap,
  }

  static CHIP-NAMES_ ::= {
      ESP-CHIP-ID-ESP32    : "esp32",
      ESP-CHIP-ID-ESP32-C3 : "esp32c3",
      ESP-CHIP-ID-ESP32-C6 : "esp32c6",
      ESP-CHIP-ID-ESP32-H2 : "esp32h2",
      ESP-CHIP-ID-ESP32-P4 : "esp32p4",
      ESP-CHIP-ID-ESP32-S2 : "esp32s2",
      ESP-CHIP-ID-ESP32-S3 : "esp32s3",
  }

  header_/ByteArray
  segments_/List := ?
  chip-id_/int
  address-map_/AddressMap

  constructor bits/ByteArray:
    header_ = bits[0..HEADER-SIZE_]
    if bits[MAGIC-OFFSET_] != ESP-IMAGE-HEADER-MAGIC_:
      throw "cannot handle binary file: magic is wrong"
    chip-id_ = bits[CHIP-ID-OFFSET_]
    if not CHIP-ADDRESS-MAPS_.contains chip-id_:
      throw "unsupported chip id: $chip-id_"
    address-map_ = CHIP-ADDRESS-MAPS_[chip-id_]
    offset := HEADER-SIZE_
    segments_ = List header_[SEGMENT-COUNT-OFFSET_]:
      segment := read-segment_ bits offset
      offset = segment.end
      segment

  chip-name -> string:
    return CHIP-NAMES_[chip-id_]

  /**
  Sets the flash size (in MiB) stored in the image header.
  The $size-mb must be one of the sizes the ESP32 image format supports (see
    $FLASH-SIZES-MB_). The change is reflected in the bytes returned by $bits.
  */
  set-flash-size-mb size-mb/int -> none:
    nibble := FLASH-SIZES-MB_.index-of size-mb
    if nibble < 0: throw "unsupported flash size: $(size-mb)MB"
    header_[SPI-SIZE-OFFSET_] = (header_[SPI-SIZE-OFFSET_] & 0x0f) | (nibble << 4)

  bits -> ByteArray:
    // The total size of the resulting byte array must be
    // padded so it has 16-byte alignment. We place the
    // the XOR-based checksum as the last byte before that
    // boundary.
    end := segments_.last.end
    xor-checksum-offset/int := (round-up end + 1 16) - 1
    size := xor-checksum-offset + 1
    sha-checksum-offset/int? := null
    if hash-appended:
      sha-checksum-offset = size
      size += 32
    // Construct the resulting byte array and write the segments
    // into it. While we do that, we also compute the XOR-based
    // checksum and store it at the end.
    result := ByteArray size
    result.replace 0 header_
    xor-checksum := ESP-CHECKSUM-MAGIC_
    segments_.do: | segment/Esp32BinarySegment |
      xor-checksum ^= segment.xor-checksum
      write-segment_ result segment
    result[xor-checksum-offset] = xor-checksum
    // Update the SHA256 checksum if necessary.
    if sha-checksum-offset:
      sha-checksum := crypto.sha256 result 0 sha-checksum-offset
      result.replace sha-checksum-offset sha-checksum
    return result

  parts bits/ByteArray -> List:
    drom := find-last-drom-segment_
    if not drom: throw "cannot find drom segment"
    result := []
    extension-size := compute-drom-extension-size_ drom
    // The segments before the last DROM segment is part of the
    // original binary, so we combine them into one part.
    unextended-size := extension-size[0] + Esp32BinarySegment.HEADER-SIZE_
    offset := collect-part_ result "binary" --from=0 --to=(drom.offset + unextended-size)
    // The container images are stored in the beginning of the DROM segment extension.
    extension-used := extension-size[1]
    offset = collect-part_ result "images" --from=offset --size=extension-used
    // The config part is the free space in the DROM segment extension.
    extension-free := extension-size[2]
    offset = collect-part_ result "config" --from=offset --size=extension-free
    // The segments that follow the last DROM segment are part of the
    // original binary, so we combine them into one part.
    size-no-checksum := bits.size - 1
    if hash-appended: size-no-checksum -= 32
    offset = collect-part_ result "binary" --from=drom.end --to=size-no-checksum
    // Always add the checksum as a separate part.
    collect-part_ result "checksum" --from=offset --to=bits.size
    return result

  static collect-part_ parts/List type/string --from/int --size/int -> int:
    return collect-part_ parts type --from=from --to=(from + size)

  static collect-part_ parts/List type/string --from/int --to/int -> int:
    parts.add { "type": type, "from": from, "to": to }
    return to

  hash-appended -> bool:
    return header_[HASH-APPENDED-OFFSET_] == 1

  extend-drom-address -> int:
    drom := find-last-drom-segment_
    if not drom: throw "cannot append to non-existing DROM segment"
    return drom.address + drom.size

  patch-extend-drom system-uuid/Uuid table-address/int bits/ByteArray -> none:
    if (bits.size & 3) != 0: throw "cannot extend with unaligned data"
    // We look for the last DROM segment, because it will grow into
    // unused virtual memory, so we can extend that without relocating
    // other segments (which we don't know how to).
    drom := find-last-drom-segment_
    if not drom: throw "cannot append to non-existing DROM segment"
    transform-drom-segment_ drom --extended=drom.address --unextended-size=drom.size: | segment/ByteArray |
      patch-details-esp32 segment system-uuid table-address
      segment + bits

  remove-drom-extension bits/ByteArray -> none:
    drom := find-last-drom-segment_
    if not drom: return
    extension-size := compute-drom-extension-size_ drom
    transform-drom-segment_ drom: it[..extension-size[0]]

  static compute-drom-extension-size_ drom/Esp32BinarySegment -> List:
    details-offset := find-details-offset-esp32 drom.bits
    unextended-end-address := LITTLE-ENDIAN.uint32 drom.bits details-offset
    if unextended-end-address == 0: return [drom.size, 0, 0]
    unextended-size := unextended-end-address - drom.address
    extension-size := drom.size - unextended-size
    if extension-size < 5 * 4: throw "malformed drom extension (size)"
    marker := LITTLE-ENDIAN.uint32 drom.bits unextended-size
    if marker != 0x98dfc301: throw "malformed drom extension (marker)"
    checksum := 0
    5.repeat: checksum ^= LITTLE-ENDIAN.uint32 drom.bits unextended-size + 4 * it
    if checksum != 0xb3147ee9: throw "malformed drom extension (checksum)"
    used := LITTLE-ENDIAN.uint32 drom.bits unextended-size + 4
    free := LITTLE-ENDIAN.uint32 drom.bits unextended-size + 8
    return [unextended-size, used, free]

  transform-drom-segment_ drom/Esp32BinarySegment --extended/int?=null --unextended-size/int?=null [block] -> none:
    // Run through all the segments and transform the DROM one.
    // If the DROM segment changed size, the segments that follow
    // it must be laid out again.
    transformed := block.call drom.bits
    if transformed.size == drom.size:
      index := segments_.index-of drom
      segments_[index] = Esp32BinarySegment transformed
          --offset=drom.offset
          --address=drom.address
      return
    segments := segments_.map: | segment/Esp32BinarySegment |
      segment == drom
          ? Esp32BinarySegment transformed --offset=0 --address=drom.address
          : segment
    lay-out_ segments --extended=extended --unextended-size=unextended-size

  is-flash-mapped_ address/int -> bool:
    return (address-map_.drom-map-start <= address < address-map_.drom-map-end) or
        (address-map_.irom-map-start <= address < address-map_.irom-map-end)

  static pad-extended-drom_ bits/ByteArray extra/int --unextended-size/int? -> ByteArray:
    padded := bits + (ByteArray extra)
    if unextended-size and bits.size - unextended-size >= 5 * 4:
      marker := LITTLE-ENDIAN.uint32 padded unextended-size
      if marker == 0x98dfc301:
        checksum := 0
        5.repeat: checksum ^= LITTLE-ENDIAN.uint32 padded unextended-size + 4 * it
        if checksum == 0xb3147ee9:
          used := LITTLE-ENDIAN.uint32 padded unextended-size + 4
          free := LITTLE-ENDIAN.uint32 padded unextended-size + 8
          if unextended-size + used + free == bits.size:
            new-free := free + extra
            old-checksum := LITTLE-ENDIAN.uint32 padded unextended-size + 16
            new-checksum := old-checksum ^ free ^ new-free
            LITTLE-ENDIAN.put-uint32 padded (unextended-size + 8) new-free
            LITTLE-ENDIAN.put-uint32 padded (unextended-size + 16) new-checksum
    return padded

  /**
  Assigns new flash offsets to the given $segments.

  The flash-mapped segments (DROM and IROM) keep their order and are placed at
    the first offset that has the right alignment within a flash page. The gaps
    in front of them are filled with the RAM-loaded segments, which are split
    where necessary. This is what esptool does when it builds the image, and it
    means that the image only grows by the bytes that are added to a segment,
    instead of by whole flash pages.

  Pre-existing zero-address padding segments are discarded and regenerated only
    where needed.

  If $extended is not null, the segment loaded at $extended is the DROM segment
    that was extended. Its end is only followed by unused bytes, so it may be
    padded when a gap is too small to hold a segment. If $unextended-size is
    also given and the extension starts with a valid DROM extension header, its
    free size and checksum are updated to cover the added padding.
  */
  lay-out_ segments/List --extended/int?=null --unextended-size/int?=null -> none:
    pending := []  // The RAM-loaded segments. Adjacent ones are merged.
    fixed := []    // The flash-mapped segments.
    segments.do: | segment/Esp32BinarySegment |
      if segment.address == 0:
        // Discard pre-existing padding segments; fresh ones are added below
        // if a gap cannot be filled with RAM-loaded segments.
        continue.do
      else if is-flash-mapped_ segment.address:
        fixed.add segment
      else if not pending.is-empty and pending.last.address + pending.last.size == segment.address:
        last/Esp32BinarySegment := pending.last
        pending[pending.size - 1] = Esp32BinarySegment (last.bits + segment.bits)
            --offset=0
            --address=last.address
      else:
        pending.add segment

    result := []
    offset := HEADER-SIZE_
    add := : | bits/ByteArray address/int |
      segment := Esp32BinarySegment bits --offset=offset --address=address
      result.add segment
      offset = segment.end

    fixed.do: | segment/Esp32BinarySegment |
      data-offset := offset + Esp32BinarySegment.HEADER-SIZE_
      gap := (segment.address - data-offset) % MMU-PAGE-SIZE_
      if gap < 0: gap += MMU-PAGE-SIZE_
      if gap == 4 or gap == 8:
        // The gap cannot hold a segment with its header.
        if extended and not result.is-empty and result.last.address == extended:
          last/Esp32BinarySegment := result.last
          result.resize result.size - 1
          offset = last.offset
          padded := pad-extended-drom_ last.bits gap --unextended-size=unextended-size
          add.call padded last.address
          gap = 0
        else:
          gap += MMU-PAGE-SIZE_
      // Prefer whole segments, in their original order.
      index := 0
      while index < pending.size and gap > 0:
        candidate/Esp32BinarySegment := pending[index]
        rest := gap - Esp32BinarySegment.HEADER-SIZE_ - candidate.size
        if rest == 0 or rest >= Esp32BinarySegment.HEADER-SIZE_ + 4:
          add.call candidate.bits candidate.address
          pending.remove --at=index
          gap = rest
        else:
          index++
      if gap > 0:
        // Split the first segment that is big enough.
        size := gap - Esp32BinarySegment.HEADER-SIZE_
        index = -1
        pending.size.repeat:
          if index < 0 and pending[it].size > size: index = it
        if index >= 0:
          candidate/Esp32BinarySegment := pending[index]
          add.call candidate.bits[..size] candidate.address
          pending[index] = Esp32BinarySegment candidate.bits[size..]
              --offset=0
              --address=candidate.address + size
        else:
          // Not enough RAM-loaded data. The bootloader skips segments
          // with a load address of zero.
          add.call (ByteArray size) 0
      add.call segment.bits segment.address

    pending.do: | segment/Esp32BinarySegment |
      add.call segment.bits segment.address
    if result.size > MAX-SEGMENTS_:
      throw "too many segments: $result.size"
    segments_ = result
    header_[SEGMENT-COUNT-OFFSET_] = result.size

  find-last-drom-segment_ -> Esp32BinarySegment?:
    last := null
    segments_.do: | segment/Esp32BinarySegment |
      address := segment.address
      if not address-map_.drom-map-start <= address < address-map_.drom-map-end: continue.do
      if not last or address > last.address: last = segment
    return last

  static read-segment_ bits/ByteArray offset/int -> Esp32BinarySegment:
    address := LITTLE-ENDIAN.uint32 bits
        offset + Esp32BinarySegment.LOAD-ADDRESS-OFFSET_
    size := LITTLE-ENDIAN.uint32 bits
        offset + Esp32BinarySegment.DATA-LENGTH-OFFSET_
    start := offset + Esp32BinarySegment.HEADER-SIZE_
    return Esp32BinarySegment bits[start..start + size]
        --offset=offset
        --address=address

  static write-segment_ bits/ByteArray segment/Esp32BinarySegment -> none:
    offset := segment.offset
    LITTLE-ENDIAN.put-uint32 bits
        offset + Esp32BinarySegment.LOAD-ADDRESS-OFFSET_
        segment.address
    LITTLE-ENDIAN.put-uint32 bits
        offset + Esp32BinarySegment.DATA-LENGTH-OFFSET_
        segment.size
    bits.replace (offset + Esp32BinarySegment.HEADER-SIZE_) segment.bits

class Esp32BinarySegment:
  static LOAD-ADDRESS-OFFSET_ ::= 0
  static DATA-LENGTH-OFFSET_  ::= 4
  static HEADER-SIZE_         ::= 8

  bits/ByteArray
  offset/int
  address/int

  constructor .bits --.offset --.address:

  size -> int:
    return bits.size

  end -> int:
    return offset + HEADER-SIZE_ + size

  xor-checksum -> int:
    // XOR all the bytes together using blit.
    result := #[0]
    bitmap.blit bits result bits.size
        --destination-pixel-stride=0
        --operation=bitmap.XOR
    return result[0]

  stringify -> string:
    return "len 0x$(%05x size) load 0x$(%08x address) file_offs 0x$(%08x offset)"

// The DROM segment contains a section where we patch in the image details.
patch-details-esp32 bits/ByteArray unique-id/Uuid table-address/int -> none:
  // Patch the binary at the offset we compute by searching for
  // the magic markers. We store the programs table address and
  // the uuid.
  bundled-programs-table-address := ByteArray 4
  LITTLE-ENDIAN.put-uint32 bundled-programs-table-address 0 table-address
  offset := find-details-offset-esp32 bits
  bits.replace (offset + 0) bundled-programs-table-address
  bits.replace (offset + 4) unique-id.to-byte-array

// Searches for two magic numbers that surround the image details area.
// This is the area in the image that is patched with the details.
// The exact location of this area can depend on a future SDK version
// so we don't know it exactly.
find-details-offset-esp32 bits/ByteArray -> int:
  return image-details.find-offset bits --word-size=WORD-SIZE-ESP32
