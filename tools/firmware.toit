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
import encoding.yaml

import system.assets

import ar
import cli
import fs
import fs.posix
import fs.xdg
import host.directory
import host.file
import host.os
import host.pipe
import partition-table show *
import semver
import tar
import zlib

import ..system.extensions.host.run-image-boot-sh
import .ec618.slot-reloc show SlotRelocTable
import .firmware.ec618 as firmware-ec618
import .firmware.zephyr as firmware-zephyr
import .firmware.nrf-cli as firmware-nrf-cli
import .firmware.nrf-flash as firmware-nrf-flash
import .firmware.image-details as image-details
import .firmware.native-recipe
import .image
import .lsp.server.compiler as lsp
import .lsp.server.documents show Documents
import .lsp.server.file-server show FileServerProtocol
import .lsp.server.project-uri show compute-project-uri
import .lsp.server.repro show write-repro
import .lsp.server.uri-path-translator as translator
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

SYSTEM-CONTAINER-NAME ::= "system"

OPTION-ENVELOPE     ::= "envelope"
OPTION-OUTPUT       ::= "output"
OPTION-OUTPUT-SHORT ::= "o"

require-envelope_ invocation/cli.Invocation -> string:
  path := invocation[OPTION-ENVELOPE]
  if not path: invocation.cli.ui.abort "Missing required option '--envelope'."
  return path

PROPERTY-CONTAINER-FLAGS ::= "\$container-flags"
// The sources of the containers that are installed from source, as a map
// from container names to source archives. They can be combined with the
// system program when the firmware is extracted (see 'extract --combine').
AR-ENTRY-CONTAINER-SOURCES ::= "\$sources"
// The native support, which has what it takes to link native firmware.
// Envelopes with it support extracting native firmware. It is a gzipped
// tar file.
AR-ENTRY-NATIVE-SUPPORT ::= "\$native-support"

IMAGE-FLAG-RUN-BOOT     ::= 1 << 0
IMAGE-FLAG-RUN-CRITICAL ::= 1 << 1
IMAGE-FLAG-HAS-ASSETS   ::= 1 << 7

is-snapshot-bundle bits/ByteArray -> bool:
  catch: return SnapshotBundle.is-bundle-content bits
  return false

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
              packages they use, unless they are installed with --strip, so they can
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
            cli.Flag "strip"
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
    archive := create-source-archive image-path --ui=ui
    image-data = compile-snapshot-from-archive_ archive --ui=ui
    if not invocation["strip"]: source = archive
  else:
    if invocation["strip"]:
      ui.abort "Only programs that are installed from source can be stripped of their sources."
    image-data = read-file image-path --ui=ui
  assets-data := read-assets assets-path --ui=ui
  is-snapshot := is-snapshot-bundle image-data

  update-envelope invocation: | envelope/Envelope |
    if is-snapshot:
      bundle := SnapshotBundle name image-data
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
  name := get-container-name invocation
  update-envelope invocation: | envelope/Envelope |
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

  entries-json := build-entries-json entries --word-size=envelope.word-size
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

build-entries-json entries/Map --word-size/int -> Map:
  properties/Map? := entries.get AR-ENTRY-PROPERTIES
      --if-present=: json.decode it
  sources := entries.get AR-ENTRY-CONTAINER-SOURCES
      --if-present=: tison.decode it
      --if-absent=: {:}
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
Creates a source archive for the program at the given $path.

The archive has the sources of the program and of the packages it uses,
  but not the sources of the SDK, so the program can be compiled again when
  the firmware is extracted.

The paths in the archive are the ones of the compiler, so they always have
  slashes, like '/C:/my-app' on Windows. Use the functions of fs.posix for them.
*/
create-source-archive path/string --ui/cli.Ui -> ByteArray:
  sdk-lib := find-sdk-lib_
  compiler := compiler-path_ sdk-lib
  entry := fs.to-slash (fs.to-absolute path)
  // The SDK is the folder that has the 'lib/toit' folder.
  sdk-path := fs.to-slash (fs.dirname (fs.dirname (fs.to-absolute sdk-lib)))
  protocol := FileServerProtocol.local compiler sdk-path Documents
  analyzer := lsp.Compiler compiler 30_000 --protocol=protocol
  entry-uri := translator.to-uri entry
  project-uri := compute-project-uri --uri=entry-uri
  result := analyzer.analyze [entry-uri] --project-uri=project-uri
  if not result: ui.abort "Analyzing $path failed."
  if not result.diagnostics-without-position.is-empty:
    ui.abort "Analyzing $path failed: $(result.diagnostics-without-position.join "\n")"
  buffer := io.Buffer
  write-repro
      --writer=buffer
      --compiler-flags=(analyzer.build-run-flags --project-uri=project-uri)
      --compiler-input=(json.stringify [translator.to-path entry-uri --to-compiler])
      --info="toit/archive"
      --protocol=protocol
      --cwd-path=(fs.to-slash directory.cwd)
      --include-sdk=false
  // The archive has the paths of the compiler, like '/C:/my-app' on Windows.
  project-root := translator.to-path project-uri --to-compiler
  return relocate-source-archive_ (prune-lock-files_ buffer.bytes) --project-root=project-root

/**
Moves the files in the source $archive away from the absolute paths they had
  on the machine that installed the program.

The paths would tell anyone who gets the envelope how that machine is
  organized, including the name of the user. The files of the program are
  moved to a folder that is named after the folder of its project, and each
  package cache to a folder of its own, so the stack traces of the program
  show paths like '/my-app/src/main.toit'.

If the program isn't in a project, then the $project-root is the root of the
  file system.
*/
relocate-source-archive_ archive/ByteArray --project-root/string -> ByteArray:
  entries := read-source-archive_ archive
  is-file := : | name/string | name.starts-with "/" and not name.starts-with "/<"

  cache-paths := []
  sdk-path/string? := null
  entries.do: | entry/List |
    if entry[0] == "/<package-cache-paths>":
      cache-paths = ((fs.to-slash entry[1].to-string).split "\n").filter: it != ""
    else if entry[0] == "/<sdk-path>":
      sdk-path = (fs.to-slash entry[1].to-string).trim --right "/"
  // The archive doesn't have the files of the SDK, but its metadata has the
  // folders of the SDK that the compiler looked at.
  is-sdk := : | path/string | sdk-path != null and sdk-path != "" and (is-below_ path sdk-path)
  cache-paths = cache-paths.map: | path/string | path.trim --right "/"

  // The files of the program are in the folder that has the project and all
  // the files that aren't in a package cache.
  directories := []
  if not is-root_ project-root: directories.add (project-root.trim --right "/")
  entries.do: | entry/List |
    name/string := entry[0]
    if (is-file.call name) and not (cache-paths.any: is-below_ name it):
      directories.add (posix.dirname name)
  root := common-directory_ directories
  base := posix.basename root
  if is-root_ root: base = "program"

  moves := []  // Of [from, to] pairs, the most specific first.
  cache-paths.size.repeat: | i/int | moves.add [cache-paths[i], "/.package-caches/$i"]
  moves.add [root, "/$base"]
  relocate := : | path/string | relocate-path_ (fs.to-slash path) moves

  result := entries.map: | entry/List |
    name/string := entry[0]
    content/ByteArray := entry[1]
    if is-file.call name:
      [relocate.call name, content]
    else if name == "/<compiler-input>":
      inputs := (json.decode content).map: relocate.call it
      [name, json.encode inputs]
    else if name == "/<package-cache-paths>":
      relocated := cache-paths.map: relocate.call it
      [name, (relocated.join "\n").to-byte-array]
    else if name == "/<meta>":
      meta := json.decode content
      files := {:}
      meta["files"].do: | path/string value |
        if not is-sdk.call (fs.to-slash path): files[relocate.call path] = value
      directories-meta := {:}
      meta["directories"].do: | path/string value |
        if not is-sdk.call (fs.to-slash path): directories-meta[relocate.call path] = value
      [name, json.encode { "files": files, "directories": directories-meta }]
    else if name == "/<compiler-flags>":
      flags := content.to-string.split "\n"
      flags = flags.map: | flag/string | flag.starts-with "/" ? relocate.call flag : flag
      [name, (flags.join "\n").to-byte-array]
    else if name == "/<cwd>":
      [name, "/$base".to-byte-array]
    else if name == "/<sdk-path>":
      // The sources of the SDK aren't in the archive.
      [name, "/.sdk/".to-byte-array]
    else:
      [name, content]

  buffer := io.Buffer
  writer := tar.Writer buffer
  result.do: | entry/List | writer.add entry[0] entry[1]
  writer.close
  return buffer.bytes

/**
Reads the source $archive and returns a list of [name, content] pairs.

On Windows, some of the names can have backslashes, for example the ones of
  the files in the package cache. They are replaced with slashes.
*/
read-source-archive_ archive/ByteArray -> List:
  entries := []
  (tar.Reader (io.Reader archive)).do: | header/tar.Header content/ByteArray |
    entries.add [fs.to-slash header.name, content]
  return entries

/**
Whether the $path is the root of the file system, like '/', or '/C:' and
  '/C:/' on Windows.
*/
is-root_ path/string -> bool:
  path = path.trim --right "/"
  return path == "" or (path.size == 3 and path.ends-with ":")

is-below_ path/string directory/string -> bool:
  return path == directory or path.starts-with "$directory/"

/**
Returns the $path moved by the first of the $moves, a list of [from, to]
  pairs, that it is below, or the $path itself if there is none.
*/
relocate-path_ path/string moves/List -> string:
  moves.do: | move/List |
    from/string := move[0]
    if from == "/":
      return "$move[1]$path"
    if is-below_ path from:
      return "$move[1]$path[from.size..]"
  return path

/** Returns the deepest directory that has all the $directories. */
common-directory_ directories/List -> string:
  if directories.is-empty: return "/"
  common/List := directories[0].split "/"
  directories.do: | directory/string |
    segments := directory.split "/"
    length := 0
    while length < common.size and length < segments.size and common[length] == segments[length]:
      length++
    common = common[..length]
  result := common.join "/"
  return result == "" ? "/" : result

/**
Removes the packages that the program doesn't use from the lock files in the
  source $archive.

The archive only has the files that the program uses, but the lock files can
  have more packages, for example when the program shares the lock file of
  a project with other programs. The compiler reports packages that it can't
  find, even if they aren't used, so they are removed. A package is used if
  the archive has files in its source folder.
*/
prune-lock-files_ archive/ByteArray -> ByteArray:
  entries := read-source-archive_ archive
  files := entries.filter: | entry/List | entry[0].starts-with "/" and not entry[0].starts-with "/<"
  file-names := files.map: | entry/List | entry[0]
  changed := false
  entries.do: | entry/List |
    name/string := entry[0]
    if not name.ends-with "/package.lock": continue.do
    pruned := prune-lock-file_ entry[1] --lock-dir=(posix.dirname name) --file-names=file-names
    if pruned:
      entry[1] = pruned
      changed = true
  if not changed: return archive
  buffer := io.Buffer
  writer := tar.Writer buffer
  entries.do: | entry/List | writer.add entry[0] entry[1]
  writer.close
  return buffer.bytes

/**
Returns the $lock file without the packages that don't have files in the
  given $file-names, or null if it doesn't change.
*/
prune-lock-file_ lock/ByteArray --lock-dir/string --file-names/List -> ByteArray?:
  decoded := yaml.decode lock
  if decoded is not Map: return null
  packages := decoded.get "packages"
  if packages is not Map: return null
  has-files := : | prefix/string | file-names.any: | name/string | name.starts-with prefix
  used := {}
  packages.do: | id/string entry |
    if entry is not Map: continue.do
    if path := entry.get "path":
      if has-files.call "$(posix.clean "$lock-dir/$path/src")/": used.add id
    else if (entry.contains "url") and (entry.contains "version"):
      folder := "/$entry["url"]/$entry["version"]/src/"
      found := file-names.any: | name/string | name.contains folder
      if found: used.add id
  if used.size == packages.size: return null
  keep-prefixes := : | prefixes |
    result := {:}
    if prefixes is Map:
      prefixes.do: | prefix target |
        if used.contains target: result[prefix] = target
    result
  result := {:}
  decoded.do: | key value |
    if key == "packages":
      kept := {:}
      packages.do: | id/string entry |
        if not used.contains id: continue.do
        if entry is Map and entry.contains "prefixes":
          entry = entry.copy
          entry["prefixes"] = keep-prefixes.call entry["prefixes"]
        kept[id] = entry
      result[key] = kept
    else if key == "prefixes":
      result[key] = keep-prefixes.call value
    else:
      result[key] = value
  return yaml.encode result

/**
Compiles the system program of the $envelope with the programs in the
  given $sources combined with it, and returns the snapshot.

The $sources map container names to source archives. They are unpacked
  into a directory of their own, so they don't clash, and their package
  caches are moved along with them.
*/
compile-system-with-programs sources/Map --envelope/Envelope --ui/cli.Ui -> ByteArray:
  tmp-dir := directory.mkdtemp "/tmp/toit-firmware-programs-"
  try:
    output := "$tmp-dir/system.snapshot"
    compile-system-with-programs_ sources
        --system-source=(system-source-path_ --kind=envelope.kind)
        --tmp-dir=tmp-dir
        --ui=ui
        ["-w", output]
    return read-compiled-snapshot_ output --envelope=envelope --ui=ui
  finally:
    directory.rmdir --recursive tmp-dir

/**
Compiles the system program with the programs in the given $sources
  combined with it, using the given $output-arguments, like '-w <path>'.
*/
compile-system-with-programs_ sources/Map
    --system-source/string=system-source-path_
    --tmp-dir/string
    --ui/cli.Ui
    output-arguments/List -> none:
  sdk-lib := find-sdk-lib_
  if not file.is-file system-source:
    ui.abort "The SDK doesn't have the sources of the system program ($system-source)."
  arguments := [compiler-path_ sdk-lib, "-O2"]
  cache-paths := []
  // The names of the containers come from the envelope, so they must not be
  // used in paths.
  index := 0
  sources.do --values: | archive/ByteArray |
    root := "$tmp-dir/sources/$(index++)"
    unpacked := unpack-source-archive_ archive --root=root
    // The sources are shown with the paths they had when they were installed.
    arguments.add-all ["--combine-root", root, "--combine", "$root$unpacked["entry"]"]
    unpacked["package-cache-paths"].do: cache-paths.add "$root$it"
  arguments.add-all output-arguments
  arguments.add system-source
  // Packages with the same URL and version are the same, so all programs
  // can use all the package caches.
  environment := cache-paths.is-empty
      ? null
      : { "TOIT_PACKAGE_CACHE_PATHS": cache-paths.join (platform == system.PLATFORM-WINDOWS ? ";" : ":") }
  exit-code := pipe.run-program --environment=environment arguments
  if exit-code != 0: ui.abort "Compiling the system program failed."

read-compiled-snapshot_ path/string --envelope/Envelope --ui/cli.Ui -> ByteArray:
  snapshot := file.read-contents path
  bundle := SnapshotBundle SYSTEM-CONTAINER-NAME snapshot
  if bundle.sdk-version != envelope.sdk-version:
    ui.abort "The SDK is $bundle.sdk-version, but the envelope is for $envelope.sdk-version."
  return snapshot

/**
Builds native firmware for the $envelope, with the programs in the given
  $sources combined with the system program and compiled to native code.

The generated code is linked with the native support of the envelope, and the
  firmware, its ELF file, and the system program in the envelope are
  replaced. The firmware has the bytecode interpreter, unless $interpreter
  is false. The envelope isn't changed on disk.
*/
build-native-firmware_ envelope/Envelope sources/Map
    --separate/Map
    --interpreter/bool
    --ui/cli.Ui -> none:
  entries := envelope.entries
  if envelope.kind != Envelope.KIND-ESP32:
    ui.abort "Only ESP32 envelopes support native firmware."
  support := entries.get AR-ENTRY-NATIVE-SUPPORT
  if not support:
    ui.abort "The envelope doesn't have native support. Build it with 'ESP32_NATIVE_SUPPORT=1'."
  recipe := native-support-recipe_ support
  check-native-support_ recipe --envelope=envelope --ui=ui
  // Find the tools before doing any of the work.
  cxx := find-native-tool_ "TOIT_NATIVE_CXX" "esp-clang/*/esp-clang/bin/clang++"
      --name="esp-clang"
      --install="Install it with 'idf_tools.py install esp-clang' from ESP-IDF"
      --ui=ui
  linker := find-native-tool_ "TOIT_NATIVE_LINKER" "riscv32-esp-elf/*/riscv32-esp-elf/bin/$NATIVE-LINKER"
      --name="the RISC-V toolchain of ESP-IDF"
      --install="Install the tools of ESP-IDF"
      --ui=ui
  esptool/List? := null
  catch: esptool = find-esptool_
  if not esptool:
    ui.abort "Native firmware needs esptool. Install it, or set ESPTOOL_PATH."

  tmp-dir := directory.mkdtemp "/tmp/toit-firmware-native-"
  try:
    support-dir := "$tmp-dir/native-support"
    directory.mkdir support-dir
    unpack-native-support_ support --directory=support-dir

    elf := "$tmp-dir/firmware.elf"
    bin := "$tmp-dir/firmware.bin"
    sources-cc := generate-native-code_ envelope sources --separate=separate --tmp-dir=tmp-dir --ui=ui
    objects := sources-cc.map: | cc/string |
      object := "$(cc).o"
      run-native-tool_ [cxx] + recipe["compile"] + ["-c", cc, "-o", object] --ui=ui
      object

    link := native-link-arguments_ recipe objects
        --interpreter=interpreter
        --support-dir=support-dir
        --output=elf
    // The link command is long, so it is passed in a response file.
    response := "$tmp-dir/link.rsp"
    file.write-contents --path=response
        (link.map: quote-response-argument_ it).join "\n"
    run-native-tool_ [linker, "@$response"] --ui=ui

    elf2image := recipe["elf2image"].map: | argument/string |
      substitute_ argument { "{elf}": elf, "{output}": bin }
    run-native-tool_ esptool + elf2image --ui=ui

    entries[AR-ENTRY-ESP32-FIRMWARE-BIN] = file.read-contents bin
    entries[AR-ENTRY-ESP32-FIRMWARE-ELF] = file.read-contents elf
  finally:
    directory.rmdir --recursive tmp-dir

/**
Builds the native 'run-image' executable of the firmware of the host
  $envelope, with the programs in the given $sources combined with the system
  program, and the programs in $separate compiled to native code on their own.

The system program and the separate containers get the snapshots of their
  native code in the envelope (in memory). Their images are in the startup
  images, like the images of other containers, and the executable runs the
  system image from there.

The generated code is compiled with clang++ for the target of the native
  support, or with the compiler that TOIT_NATIVE_CXX gives. Native support
  for another architecture links with the sysroot that TOIT_SYSROOT gives.
*/
build-native-host-firmware_ envelope/Envelope sources/Map
    --separate/Map
    --interpreter/bool
    --ui/cli.Ui -> ByteArray:
  entries := envelope.entries
  support := entries.get AR-ENTRY-NATIVE-SUPPORT
  if not support:
    ui.abort "The envelope doesn't have native support."
  recipe := native-support-recipe_ support
  check-native-support_ recipe --envelope=envelope --ui=ui
  cxx := os.env.get "TOIT_NATIVE_CXX" or "clang++"
  target-flags := recipe["target-flags"].copy
  link-flags := []
  if sysroot-name := recipe.get "sysroot":
    sysroot := os.env.get "TOIT_SYSROOT"
    if not sysroot:
      ui.abort """
          Native firmware for $recipe["target"] needs the sysroot it was built with.
          Download $((recipe.get "sysroot-url") or sysroot-name), unpack it, and set TOIT_SYSROOT to its folder."""
    target-flags.add "--sysroot=$sysroot"
    link-flags.add "-fuse-ld=lld"

  tmp-dir := directory.mkdtemp "/tmp/toit-firmware-native-"
  try:
    support-dir := "$tmp-dir/native-support"
    directory.mkdir support-dir
    unpack-native-support_ support --directory=support-dir

    sources-cc := generate-native-code_ envelope sources --separate=separate --tmp-dir=tmp-dir --ui=ui
    objects := sources-cc.map: | cc/string |
      object := "$(cc).o"
      run-native-tool_ [cxx] + target-flags + recipe["compile"] + ["-O2", "-c", cc, "-o", object] --ui=ui
      object

    executable := "$tmp-dir/run-image"
    link := native-link-arguments_ recipe objects
        --interpreter=interpreter
        --support-dir=support-dir
        --output=executable
    run-native-tool_ [cxx] + target-flags + link-flags + ["-o", executable] + link --ui=ui
    return file.read-contents executable
  finally:
    directory.rmdir --recursive tmp-dir

// The most native programs that firmware can have, with the system program.
// See MAX_REGISTERED_PROGRAMS in src/native.cc.
MAX-NATIVE-PROGRAMS_ ::= 32

/**
Writes the C++ code of the system program of the $envelope with the programs
  in the given $sources combined with it, and of the programs in $separate,
  which are compiled on their own. Returns the paths of the C++ files.

The code is the code of firmware, which has the images of the programs
  elsewhere. Their snapshots replace the ones in the envelope, because their
  images have the headers of the methods instead of the bytecodes.
*/
generate-native-code_ envelope/Envelope sources/Map
    --separate/Map
    --tmp-dir/string
    --ui/cli.Ui -> List:
  if separate.size + 1 > MAX-NATIVE-PROGRAMS_:
    ui.abort """
        Native firmware can have at most $(MAX-NATIVE-PROGRAMS_ - 1) containers that are compiled on their own, but there are $separate.size.
        Use --combine to combine them with the system program."""
  entries := envelope.entries
  system-cc := "$tmp-dir/system.cc"
  system-snapshot := "$tmp-dir/system.snapshot"
  output-arguments := ["--native-firmware", system-snapshot, "-o", system-cc]
  // The system program mostly waits for things, so on its own it only has to
  // be small.
  if sources.is-empty: output-arguments.add "--native-cold"
  compile-system-with-programs_ sources
      --system-source=(system-source-path_ --kind=envelope.kind)
      --tmp-dir=tmp-dir
      --ui=ui
      output-arguments
  entries[SYSTEM-CONTAINER-NAME] = read-compiled-snapshot_ system-snapshot --envelope=envelope --ui=ui
  result := [system-cc]

  // The names come from the envelope, so they must not be used in paths.
  index := 0
  separate.do: | name/string archive/ByteArray |
    id := "container-$(index++)"
    root := "$tmp-dir/separate/$id"
    unpacked := unpack-source-archive_ archive --root=root
    container-cc := "$tmp-dir/$(id).cc"
    container-snapshot := "$tmp-dir/$(id).snapshot"
    arguments := [
      compiler-path_ find-sdk-lib_, "-O2",
      // The sources are shown with the paths they had when they were installed.
      "--source-root", root,
      "--native-firmware", container-snapshot, "-o", container-cc,
      "$root$unpacked["entry"]",
    ]
    cache-paths := unpacked["package-cache-paths"].map: "$root$it"
    environment := cache-paths.is-empty
        ? null
        : { "TOIT_PACKAGE_CACHE_PATHS": cache-paths.join (platform == system.PLATFORM-WINDOWS ? ";" : ":") }
    exit-code := pipe.run-program --environment=environment arguments
    if exit-code != 0: ui.abort "Compiling container '$name' to native code failed."
    result.add container-cc
    entries[name] = read-compiled-snapshot_ container-snapshot --envelope=envelope --ui=ui
    save-snapshot-for-decoding_ entries[name] --ui=ui
  return result

/**
Returns the arguments of the link command in the $recipe of native support
  that is unpacked in $support-dir, with the given $objects of the generated
  code. The firmware is linked with the bytecode loop, unless $interpreter is
  false, and then with the stub that replaces it.
*/
native-link-arguments_ recipe/Map objects/List
    --interpreter/bool
    --support-dir/string
    --output/string -> List:
  bytecodes := recipe["bytecodes"]
  link := []
  recipe["link"].do: | argument/string |
    if not interpreter and argument == bytecodes["library"]: argument = bytecodes["stub"]
    if argument == "{native}":
      link.add-all objects
    else:
      link.add (substitute_ argument { "{support}": support-dir, "{output}": output })
  return link

// Quotes an argument for a GCC response file, where a backslash escapes
// the next character, also in quotes.
quote-response-argument_ argument/string -> string:
  escaped := (argument.replace --all "\\" "\\\\").replace --all "'" "\\'"
  return "'$escaped'"

substitute_ argument/string replacements/Map -> string:
  replacements.do: | from/string to/string |
    argument = argument.replace --all from to
  return argument

run-native-tool_ arguments/List --ui/cli.Ui -> none:
  exit-code := pipe.run-program arguments
  if exit-code != 0: ui.abort "Building native firmware failed: $(arguments[0])"

/**
Finds a tool for building native firmware.

The tool is given by the environment variable $variable, or it is found
  in the ESP-IDF tools, using the $pattern, which can have one '*' for a
  version. The newest version is used. If it isn't found, the message tells
  how to $install the tool with the given $name.
*/
find-native-tool_ variable/string pattern/string --name/string --install/string --ui/cli.Ui -> string:
  if path := os.env.get variable: return path
  tools := os.env.get "IDF_TOOLS_PATH"
  if not tools:
    home := os.env.get "HOME"
    tools = home ? "$home/.espressif" : null
  if tools:
    star := pattern.index-of "*"
    base := "$tools/tools/$pattern[..star]"
    rest := pattern[star + 1..]
    if file.is-directory base:
      versions := []
      stream := directory.DirectoryStream base
      try:
        while version := stream.next:
          if file.is-file "$base$version$rest": versions.add version
      finally:
        stream.close
      if not versions.is-empty:
        versions.sort --in-place
        return "$base$versions.last$rest"
  ui.abort "Native firmware needs $name. $install, or set $variable."
  unreachable

/**
Unpacks the native $support into the given $directory, and returns its recipe.
*/
unpack-native-support_ support/ByteArray --directory/string -> Map:
  if not is-gzip_ support:
    tar.extract --reader=(io.Reader support) --directory=directory
    return json.decode (file.read-contents "$directory/recipe.json")
  decoder := zlib.GzipDecoder
  writer := task::
    try:
      decoder.out.write support
    finally:
      decoder.out.close
  try:
    tar.extract --reader=decoder.in --directory=directory
  finally:
    decoder.in.close
    writer.cancel
  return json.decode (file.read-contents "$directory/recipe.json")

/**
Returns the recipe of the native $support without unpacking the rest.
*/
native-support-recipe_ support/ByteArray -> Map:
  if not is-gzip_ support:
    (tar.Reader (io.Reader support)).do: | header/tar.Header content/ByteArray |
      if header.name == "recipe.json": return json.decode content
    throw "Native support without a recipe"
  decoder := zlib.GzipDecoder
  // The recipe is the first file, so the reader stops before the writer has
  // written everything, and the writer must not wait for it forever.
  writer := task::
    try:
      decoder.out.write support
    finally:
      decoder.out.close
  try:
    reader := tar.Reader decoder.in
    reader.do: | header/tar.Header content/ByteArray |
      if header.name == "recipe.json": return json.decode content
  finally:
    decoder.in.close
    writer.cancel
  throw "Native support without a recipe"

NATIVE-SUPPORT-VERSION ::= 2

// The native support of ESP32 envelopes is gzipped, and the native support of
// host envelopes is a plain tar.
is-gzip_ bytes/ByteArray -> bool:
  return bytes.size >= 2 and bytes[0] == 0x1f and bytes[1] == 0x8b

check-native-support_ recipe/Map --envelope/Envelope --ui/cli.Ui -> none:
  if recipe["version"] != NATIVE-SUPPORT-VERSION:
    ui.abort "The native support has version $recipe["version"], but $NATIVE-SUPPORT-VERSION is supported."
  if recipe["sdk-version"] != envelope.sdk-version:
    ui.abort "The native support is for $recipe["sdk-version"], but the envelope is for $envelope.sdk-version."
  if envelope.kind == Envelope.KIND-HOST:
    if (recipe.get "kind") != Envelope.KIND-STRING-HOST or recipe["word-size"] != envelope.word-size:
      ui.abort "The native support isn't for this host envelope."
    return
  // The envelope can come from anywhere, and must not run code on this machine.
  check-native-recipe recipe: | message/string |
    ui.abort "The native support of the envelope isn't valid: $message."
  chip := (Esp32Binary envelope.entries[AR-ENTRY-ESP32-FIRMWARE-BIN]).chip-name
  if recipe["chip"] != chip:
    ui.abort "The native support is for $recipe["chip"], but the envelope is for $chip."

native-support-cmd -> cli.Command:
  cmd := cli.Command "native-support"
      --help="""
        Manage the native support of a firmware envelope.

        Envelopes with native support can extract native firmware, where the
          installed programs and the system program are compiled to native code
          (see 'extract --native').

        ESP32-C3 and ESP32-C6 envelopes get native support from
          'make esp32c3 ESP32_NATIVE_SUPPORT=1' (or esp32c6).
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
      support = pack-host-native-support_ native-directory
          --target=(target or (archs.join "+"))
          --target-flags=target-flags
          --sysroot=invocation["sysroot"]
          --envelope=envelope
          --ui=ui
    else:
      if envelope.kind != Envelope.KIND-ESP32:
        ui.abort "Host envelopes get native support from the native folder of an SDK (--directory)."
      support = read-file path --ui=ui
    check-native-support_ (native-support-recipe_ support) --envelope=envelope --ui=ui
    envelope.entries[AR-ENTRY-NATIVE-SUPPORT] = support

// The toitlang/sysroots release that host envelopes for other architectures
// are built with. See TOITLANG_SYSROOTS in the Makefile.
SYSROOTS-URL_ ::= "https://github.com/toitlang/sysroots/releases/download/v1.6.0"

/**
Packs the native support of a host envelope from the $native-directory of the
  SDK that built it.

The native support has the libraries of the native runtime and a recipe with
  the flags from the SDK's native.flags. Its firmware is linked with the
  main function of 'run-image' instead of the one of native executables, and
  with the bytecode loop instead of the stub, so it can also run containers
  that aren't native code.
*/
pack-host-native-support_ native-directory/string
    --target/string
    --target-flags/List
    --sysroot/string?
    --envelope/Envelope
    --ui/cli.Ui -> ByteArray:
  flags-path := "$native-directory/native.flags"
  if not file.is-file flags-path: ui.abort "Not the native folder of an SDK: $native-directory"
  lines := (file.read-contents flags-path).to-string.split "\n"
  split := : | line/string | (line.split " ").filter: it != ""
  compile := split.call lines[0]
  link := split.call lines[1]
  // The system program of the firmware is generated when it is extracted.
  link = link.filter: it != "@SDK@/system.o" and it != "@SDK@/system.cc"
  link = link.map: it.replace --all "@SDK@" "{support}"
  entry := "{support}/lib/libtoit_native_entry.a"
  stub := "{support}/lib/libtoit_no_bytecodes.a"
  library := "{support}/lib/libtoit_native_bytecodes.a"
  if not link.contains entry or not link.contains stub:
    ui.abort "The native folder of the SDK is too old for native firmware: $native-directory"
  link = link.map: | argument/string |
    if argument == entry: "{support}/lib/libtoit_native_run_image.a"
    else if argument == stub: library
    else: argument
  recipe := {
    "version": NATIVE-SUPPORT-VERSION,
    "sdk-version": envelope.sdk-version,
    "kind": Envelope.KIND-STRING-HOST,
    "word-size": envelope.word-size,
    "target": target,
    "target-flags": target-flags,
    "compile": compile,
    "link": ["{native}"] + link,
    "bytecodes": { "library": library, "stub": stub },
  }
  if sysroot:
    recipe["sysroot"] = sysroot
    recipe["sysroot-url"] = "$SYSROOTS-URL_/sysroot-$(sysroot).tar.gz"

  // A plain tar. The envelope is compressed as a whole when it is published.
  buffer := io.Buffer
  writer := tar.Writer buffer
  // The recipe comes first, so it can be read without the rest.
  writer.add "recipe.json" (json.encode recipe)
  lib-directory := "$native-directory/lib"
  names := []
  stream := directory.DirectoryStream lib-directory
  try:
    while name := stream.next:
      if name.ends-with ".a": names.add name
  finally:
    stream.close
  names.sort --in-place
  names.do: | name/string |
    writer.add "lib/$name" (file.read-contents "$lib-directory/$name")
  writer.close
  return buffer.bytes

native-support-remove invocation/cli.Invocation -> none:
  update-envelope invocation: | envelope/Envelope |
    envelope.entries.remove AR-ENTRY-NATIVE-SUPPORT

/**
Unpacks the source $archive below the $root directory, and returns its
  entry path and its package cache paths, relative to the $root.

Throws if one of the paths isn't below the $root.
*/
unpack-source-archive_ archive/ByteArray --root/string -> Map:
  entry/string? := null
  cache-paths/List := []
  reader := tar.Reader (io.Reader archive)
  reader.do: | header/tar.Header content/ByteArray |
    name := header.name
    if name == "/<compiler-input>":
      entry = (json.decode content)[0]
    else if name == "/<package-cache-paths>":
      cache-paths = (content.to-string.split "\n").filter: it != ""
    else if name.starts-with "/" and not name.starts-with "/<":
      check-archive-path_ name
      path := "$root$name"
      directory.mkdir --recursive (fs.dirname path)
      file.write-contents content --path=path
  if not entry: throw "Source archive without an entry"
  check-archive-path_ entry
  cache-paths.do: check-archive-path_ it
  return { "entry": entry, "package-cache-paths": cache-paths }

check-archive-path_ path/string -> none:
  segments := (platform == system.PLATFORM-WINDOWS ? (path.replace --all "\\" "/") : path).split "/"
  if not path.starts-with "/" or segments.contains "..": throw "Invalid path in source archive: $path"

/**
Combines the containers of the $envelope that have their sources with the
  system program, if $combine is true. They run from the system program
  instead of their own snapshots. With $native, the system program and the
  combined containers are compiled to native code. Native firmware keeps
  the bytecode interpreter, so it can run the other containers, unless
  $interpreter is false. The envelope isn't changed on disk.
*/
combine-containers_ envelope/Envelope --combine/bool --native/bool --interpreter/bool --ui/cli.Ui -> none:
  if not interpreter and not native:
    ui.abort "Only native firmware can leave out the interpreter. Use --native too."
  if not combine and not native: return
  entries := envelope.entries
  sources := envelope.container-sources
  combined := combine ? sources : {:}
  // With --native, the containers that have their sources, but aren't
  // combined, are compiled to native code on their own.
  separate := {:}
  if native:
    sources.do: | name/string archive/ByteArray |
      if not combined.contains name: separate[name] = archive
  if not interpreter:
    entries.do --keys: | name/string |
      if is-container-name name and name != SYSTEM-CONTAINER-NAME and not sources.contains name:
        ui.abort "Firmware without the interpreter can only run containers that are compiled to native code, but '$name' has no sources."
  if combine and combined.is-empty:
    ui.emit --warning "There are no containers with sources to combine."
    if not native: return
  check-system-program_ envelope --ui=ui
  // The containers that run native code or from the system program keep the
  // ids they have when they run from their snapshots.
  sources.do --keys: | name/string |
    if not combined.contains name and not separate.contains name: continue.do
    id := image-id
        --snapshot-uuid=(SnapshotBundle name entries[name]).uuid
        --assets=entries.get "+$name"
    if combined.contains name:
      envelope.combined-containers[name] = id
      entries.remove name
    else:
      envelope.native-containers[name] = id
  if native:
    build-native-firmware_ envelope combined --separate=separate --interpreter=interpreter --ui=ui
  else:
    entries[SYSTEM-CONTAINER-NAME] = compile-system-with-programs combined --envelope=envelope --ui=ui
  save-snapshot-for-decoding_ entries[SYSTEM-CONTAINER-NAME] --ui=ui

/**
Checks that the system program of the $envelope is the one in the SDK.

Combining containers and compiling to native code compile the system program
  of the SDK again, so they would replace other system programs. The
  envelope's system program is compiled with 'toit compile --snapshot -O2',
  so compiling the one in the SDK the same way gives the same snapshot.
*/
check-system-program_ envelope/Envelope --ui/cli.Ui -> none:
  system := envelope.entries.get SYSTEM-CONTAINER-NAME
  if not system or not is-snapshot-bundle system:
    ui.abort "The envelope has no system program to compile again."
  tmp-dir := directory.mkdtemp "/tmp/toit-firmware-system-"
  try:
    output := "$tmp-dir/system.snapshot"
    exit-code := pipe.run-program [
      toit-path_ find-sdk-lib_, "compile", "--snapshot", "-O2", "-o", output, system-source-path_,
    ]
    if exit-code != 0: ui.abort "Compiling the system program of the SDK failed."
    expected := (SnapshotBundle SYSTEM-CONTAINER-NAME (file.read-contents output)).uuid
    if (SnapshotBundle SYSTEM-CONTAINER-NAME system).uuid != expected:
      ui.abort "The envelope has a system program of its own. Only envelopes with the system program of the SDK can combine containers or be compiled to native code."
  finally:
    directory.rmdir --recursive tmp-dir

/**
Saves the $snapshot where 'toit decode' looks for snapshots, so it can decode
  the stack traces of the programs in it. Combined containers run in the
  system program, which is compiled when the firmware is extracted, so this
  is the only place where its snapshot exists.
*/
save-snapshot-for-decoding_ snapshot/ByteArray --ui/cli.Ui -> none:
  state-home := xdg.state-home
  if not state-home: return
  dir := fs.join state-home "toit" "snapshots"
  path := fs.join dir "$((SnapshotBundle SYSTEM-CONTAINER-NAME snapshot).uuid).snapshot"
  exception := catch:
    directory.mkdir --recursive dir
    file.write-contents snapshot --path=path
  if exception:
    ui.emit --warning "Couldn't save the snapshot of the system program for decoding ($exception)."
  else:
    ui.emit --verbose "Saved the snapshot of the system program for decoding: $path"

/**
Compiles the program in the source $archive to a snapshot with the compiler
  of the SDK, and returns it.

The snapshot is the one 'toit compile --snapshot -O2' makes. Containers in
  firmware stay in flash, so they are optimized for size and speed. Their ids
  are the ids of the images of these snapshots, so installing the same
  program compiled the same way, for example with 'jag container install
  -O2', finds the image in the firmware. The id doesn't depend on where the
  sources are, and with '--source-root', the source map has the paths in the
  archive and the SDK instead of the paths on this machine.
*/
compile-snapshot-from-archive_ archive/ByteArray --ui/cli.Ui -> ByteArray:
  tmp-dir := directory.mkdtemp "/tmp/toit-firmware-snapshot-"
  try:
    root := "$tmp-dir/sources"
    unpacked := unpack-source-archive_ archive --root=root
    output := "$tmp-dir/program.snapshot"
    // The same compilation as 'toit compile --snapshot -O2'. The source map
    // has the paths in the archive.
    arguments := [
      compiler-path_ find-sdk-lib_, "-O2",
      "--source-root", root,
      "-w", output,
      "$root$unpacked["entry"]",
    ]
    cache-paths := unpacked["package-cache-paths"].map: "$root$it"
    environment := cache-paths.is-empty
        ? null
        : { "TOIT_PACKAGE_CACHE_PATHS": cache-paths.join (platform == system.PLATFORM-WINDOWS ? ";" : ":") }
    exit-code := pipe.run-program --environment=environment arguments
    if exit-code != 0: ui.abort "Compiling $unpacked["entry"] failed."
    return file.read-contents output
  finally:
    directory.rmdir --recursive tmp-dir

// The source of the system program of the SDK for envelopes of the given
// $kind. Host envelopes run it with the 'run-image' executable.
system-source-path_ --kind/int=Envelope.KIND-ESP32 -> string:
  if kind == Envelope.KIND-HOST:
    return "$find-sdk-lib_/system-sources/system/extensions/host/run-image.toit"
  return "$find-sdk-lib_/system-sources/system/extensions/esp32/boot.toit"

toit-path_ sdk-lib/string -> string:
  return "$sdk-lib/../../bin/toit$(platform == system.PLATFORM-WINDOWS ? ".exe" : "")"

compiler-path_ sdk-lib/string -> string:
  return "$sdk-lib/bin/toit.compile$(platform == system.PLATFORM-WINDOWS ? ".exe" : "")"

// Finds the 'lib/toit' folder of the SDK. The executable is supposed to live
// in 'bin', so it is next to it.
find-sdk-lib_ -> string:
  if sdk-lib := os.env.get "TOIT_SDK_LIB":
    return sdk-lib
  bin-name := system.program-path
  if platform == system.PLATFORM-WINDOWS: bin-name = bin-name.replace --all "\\" "/"
  list := bin-name.split "/"
  dir := list[..list.size - 1].join "/"
  return "$dir/../lib/toit"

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
  if not entry: return

  properties := json.decode entry
  result := null
  if key:
    if properties.contains key:
      result = properties.get key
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
      if exception: throw "cannot parse uuid: $value ($exception)"
    properties = properties or {:}
    properties[key] = value
    properties

properties-update envelope/Envelope [block] -> none:
  properties/Map? := envelope.entries.get AR-ENTRY-PROPERTIES
      --if-present=: json.decode it
  properties = block.call properties
  if properties: envelope.entries[AR-ENTRY-PROPERTIES] = json.encode properties

properties-update-with-key invocation/cli.Invocation [block] -> none:
  key/string := invocation["key"]
  if key.starts-with "\$": throw "property keys cannot start with \$"
  if key == "sdk-version": throw "cannot update sdk-version property"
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
        cli.Flag "combine"
            --help="Combine the containers that have their sources with the system program, so they share code."
            --default=false,
        cli.Flag "native"
            --help="Compile the system program and the containers that have their sources to native code. The envelope must have native support."
            --default=false,
        cli.Flag "interpreter"
            --help="Keep the bytecode interpreter in native firmware, so it can run the containers that don't have their sources and install new ones. With --no-interpreter, all containers must have their sources."
            --default=true,
      ]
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
    config-encoded = read-file config-path --ui=ui
    exception := catch: ubjson.decode config-encoded
    if exception: config-encoded = ubjson.encode (json.decode config-encoded)

  if envelope.kind == Envelope.KIND-ESP32:
    combine-containers_ envelope
        --combine=invocation["combine"]
        --native=invocation["native"]
        --interpreter=invocation["interpreter"]
        --ui=ui
    extract-esp32 invocation envelope --config-encoded=config-encoded
  else if envelope.kind != Envelope.KIND-HOST and
      (invocation["combine"] or invocation["native"] or not invocation["interpreter"]):
    ui.abort "Only ESP32 and host envelopes support combining containers and native firmware."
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
    throw "unsupported format for ESP32 envelope: '$format'"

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

  format := invocation["format"]
  if format != "tar" and format != "binary" and format != "ubjson":
    throw "unsupported format for host envelope: '$format'"

  ui := invocation.cli.ui
  entries := envelope.entries
  flags := get-flags envelope
  run-image := entries.get AR-ENTRY-HOST-RUN-IMAGE
  startup-images := {:}
  bundled-images := {:}
  name-to-uuid-mapping := {:}
  // With --combine, the containers that have their sources are compiled
  // into the system program. With --native, the system program and the
  // containers that have their sources are compiled to native code, and
  // the ones that aren't combined are compiled on their own.
  combine := invocation["combine"]
  native := invocation["native"]
  interpreter := invocation["interpreter"]
  if not interpreter and not native:
    ui.abort "Only native firmware can leave out the interpreter. Use --native too."
  sources := envelope.container-sources
  combined/Map := combine ? sources : {:}
  separate := {:}
  if native:
    sources.do: | name/string archive/ByteArray |
      if not combined.contains name: separate[name] = archive
  if combine and combined.is-empty:
    ui.emit --warning "There are no containers with sources to combine."
  if not interpreter:
    entries.do --keys: | name/string |
      if is-container-name name and not sources.contains name:
        ui.abort "Firmware without the interpreter can only run containers that are compiled to native code, but '$name' has no sources."
  // The containers keep the ids they have when they run from their snapshots,
  // also when their snapshots are replaced by the ones of their native code.
  ids := {:}
  sources.do --keys: | name/string |
    if combined.contains name or separate.contains name:
      ids[name] = image-id
          --snapshot-uuid=(SnapshotBundle name entries[name]).uuid
          --assets=entries.get "+$name"
  system-snapshot/ByteArray? := null
  if native:
    run-image = build-native-host-firmware_ envelope combined
        --separate=separate
        --interpreter=interpreter
        --ui=ui
    system-snapshot = entries[SYSTEM-CONTAINER-NAME]
  else if not combined.is-empty:
    system-snapshot = compile-system-with-programs combined --envelope=envelope --ui=ui
  if system-snapshot: save-snapshot-for-decoding_ system-snapshot --ui=ui

  entries.do: | name/string content/ByteArray |
    if not is-container-name name or name == SYSTEM-CONTAINER-NAME: continue.do
    if combined.contains name: continue.do
    entry-assets := entries.get "+$name"
    container := extract-container name flags content
        --assets=entry-assets
        --word-size=word-size
        --id=(ids.get name)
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
    startup-images[HOST-SYSTEM-IMAGE-NAME_] = host-system-image_ envelope system-snapshot combined
        --ids=ids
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
  from its $snapshot, which has the programs in $combined compiled into it.

The image has the system assets that describe the containers that run the
  combined programs, with the given $ids.
*/
host-system-image_ envelope/Envelope snapshot/ByteArray combined/Map
    --ids/Map
    --flags/Map?
    --system-uuid/Uuid -> ByteArray:
  entries := envelope.entries
  description := []
  index := 0
  combined.do --keys: | name/string |
    id/Uuid := ids[name]
    description.add name
    description.add index++
    description.add ((flags and flags.get name) or 0)
    // The system program gives the containers their assets.
    description.add (entries.get "+$name")
    description.add id.to-byte-array
  system-assets := description.is-empty
      ? null
      : assets.encode { "combined": tison.encode description }
  system := extract-container SYSTEM-CONTAINER-NAME flags snapshot
      --assets=system-assets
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
  if firmware-bin.size > app-partition.size:
    ui.abort "Firmware is too big to fit in designated partition ($firmware-bin.size > $app-partition.size)"
  partitions[app-partition-offset] = firmware-bin

  chip := binary.chip-name
  write.call partitions chip flashing

find-esptool_ -> List:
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
  throw "cannot find esptool"

find-ectool_ -> string:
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
  throw "cannot find ectool"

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
  esptool := find-esptool_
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
  ectool := find-ectool_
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
        cli.Flag "combine"
            --help="Combine the containers that have their sources with the system program, so they share code."
            --default=false,
        cli.Flag "native"
            --help="Compile the system program and the containers that have their sources to native code. The envelope must have native support."
            --default=false,
        cli.Flag "interpreter"
            --help="Keep the bytecode interpreter in native firmware, so it can run the containers that don't have their sources and install new ones. With --no-interpreter, all containers must have their sources."
            --default=true,
        cli.OptionPath "partitions"
            --help="Override the partition table.",
      ] + (firmware-nrf-cli.flash-options))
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
    if not stat or stat[file.ST-TYPE] != file.CHARACTER-DEVICE:
      throw "cannot open port '$port'"

  // Resolve the external tool before building the image or creating temporary
  // partition files, so a missing esptool fails without leaving file output.
  esptool := find-esptool_

  config-encoded := ByteArray 0
  if config-path:
    config-encoded = read-file config-path --ui=ui
    exception := catch: ubjson.decode config-encoded
    if exception: config-encoded = ubjson.encode (json.decode config-encoded)

  combine-containers_ envelope
      --combine=invocation["combine"]
      --native=invocation["native"]
      --interpreter=invocation["interpreter"]
      --ui=ui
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
  ectool := find-ectool_

  config-encoded := ByteArray 0
  if config-path:
    config-encoded = read-file config-path --ui=ui
    exception := catch: ubjson.decode config-encoded
    if exception: config-encoded = ubjson.encode (json.decode config-encoded)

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
        --id=(envelope.native-containers.get name)
    containers.add entry
    non-system-images[name] = entry.id.to-byte-array

  if has-system-image:
    name := SYSTEM-CONTAINER-NAME
    content := entries[name]
    // TODO(kasper): Take any other system assets into account.
    system-assets := {:}
    // Encode any WiFi information.
    properties.get "wifi" --if-present=: system-assets["wifi"] = tison.encode it
    // The combined containers are described with the index of their program
    // in the system program.
    combined := envelope.combined-containers
    if not combined.is-empty:
      container-flags := (properties.get PROPERTY-CONTAINER-FLAGS) or {:}
      description := []
      index := 0
      combined.do: | container/string id/Uuid |
        description.add container
        description.add index++
        description.add ((container-flags.get container) or 0)
        // The system program gives the containers their assets.
        description.add (entries.get "+$container")
        description.add id.to-byte-array
        non-system-images[container] = id.to-byte-array
      system-assets["combined"] = tison.encode description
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
    // Native firmware can be extracted from envelopes with native support.
    result["native"] = (envelope.entries.contains AR-ENTRY-NATIVE-SUPPORT) ? "supported" : "not supported"

  // Add the containers after the chip name for esthetical reasons.
  entries-json := build-entries-json envelope.entries --word-size=envelope.word-size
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

class Envelope:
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

  constructor.load .path/string --ui/cli.Ui:
    version_ = -1
    sdk-version = ""
    kind = -1
    word-size = -1
    read-file path --ui=ui: | reader/io.Reader |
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
    if version_ == -1: throw "cannot open envelope - missing info entry"
    if sdk-version == "": throw "cannot open envelope - missing or corrupt metadata entry"
    if kind == KIND-ZEPHYR:
      if (version_ != ENVELOPE-FORMAT-VERSION-ZEPHYR and
          version_ != ENVELOPE-FORMAT-VERSION-ZEPHYR-NRF5340) or word-size != 4:
        throw "Invalid Zephyr envelope version or word size"
      if (entries.contains AR-ENTRY-ZEPHYR-NETWORK-BIN) !=
          (version_ == ENVELOPE-FORMAT-VERSION-ZEPHYR-NRF5340):
        throw "Zephyr envelope version and controller contents disagree"

  // The source archives of the containers that are installed from source,
  // as a map from container names to archives.
  container-sources -> Map:
    result := {:}
    entries.get AR-ENTRY-CONTAINER-SOURCES --if-present=: | encoded/ByteArray |
      // Decoded maps can't grow, so we copy them.
      (tison.decode encoded).do: | name/string source/ByteArray | result[name] = source
    return result

  container-sources= sources/Map -> none:
    if sources.is-empty: entries.remove AR-ENTRY-CONTAINER-SOURCES
    else: entries[AR-ENTRY-CONTAINER-SOURCES] = tison.encode sources

  // The containers that are combined with the system program when the
  // firmware is extracted, in the order they are combined in, with their
  // image ids.
  combined-containers / Map := {:}  // Map<string, Uuid>.

  // The containers that are compiled to native code on their own when the
  // firmware is extracted, with their image ids.
  native-containers / Map := {:}  // Map<string, Uuid>.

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
      throw "cannot open envelope - malformed"
    marker := LITTLE-ENDIAN.uint32 info 0
    version := LITTLE-ENDIAN.uint32 info 4
    if marker != MARKER:
      throw "cannot open envelope - malformed"
    if version != ENVELOPE-FORMAT-VERSION-ESP32-HOST and
        version != ENVELOPE-FORMAT-VERSION-EC618 and
        version != ENVELOPE-FORMAT-VERSION-ZEPHYR and
        version != ENVELOPE-FORMAT-VERSION-ZEPHYR-NRF5340:
      throw "cannot open envelope - unsupported version $version"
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
