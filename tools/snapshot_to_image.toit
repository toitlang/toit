// Copyright (C) 2019 Toitware ApS.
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

/**
This program reads a snapshot, converts it into an image
  and dumps the content as a binary file or a source file to
  be read by the GNU assembler. Binary image outputs are left
  relocatable.
*/

import .image
import .snapshot
import .firmware show pad

import .firmware.relocation show RelocatedOutput BinaryRelocatedOutput
export RelocatedOutput BinaryRelocatedOutput

import encoding.ubjson
import io
import io show LITTLE-ENDIAN
import system
import uuid show *

import host.file
import cli

M32-FLAG         ::= "machine-32-bit"
M64-FLAG         ::= "machine-64-bit"
OUTPUT-OPTION    ::= "output"
FORMAT-OPTION    ::= "format"
ASSETS-OPTION    ::= "assets"
CERTIFICATE-FLAG ::= "certificate"
SNAPSHOT-FILE    ::= "snapshot-file"

build-command -> cli.Command:
  cmd := cli.Command "snapshot-to-image"
      --help="""
        Converts a snapshot into an image.

        Images are word-size specific. If built with `-m32`, the image
        will be 32-bit, and if built with `-m64`, the image will be 64-bit.
        When compiling to a binary (--format=binary), exactly one of these flags
        must be provided. When compiling to UBJSON (--format=ubjson), both flags
        may be provided, in which case the image will be compiled to both
        word sizes.

        The binary format produces a single relocatable image.
        The UBJSON format produces a dictionary with the following entries:
          - 'id': The image ID.
          - 'images': A list of images, each with the following entries:
            - 'flags': A list of flags used to build the image. Either `-m32` or `-m64`.
            - 'bytes': The image bytes as a byte array.

        If an assets file is provided, it will be included in the image.

        A format-2 snapshot's shipped certificate (verified/spec/format/
        18-shipped-certificate.md) is appended after the program and the
        assets as a trailing block (the installer verifies the program with
        it, and keeps it for an untrusted program, so that a firmware update
        can verify the program again); --no-certificate leaves it out. It is
        not part of the image ID.
        """
      --rest=[cli.Option SNAPSHOT-FILE]
      --options=[
          cli.Flag M32-FLAG --short-name="m32" --help="Build a 32-bit image.",
          cli.Flag M64-FLAG --short-name="m64" --help="Build a 64-bit image.",
          cli.OptionEnum FORMAT-OPTION ["binary", "ubjson"] --required --help="Output format.",
          cli.Option OUTPUT-OPTION --short-name="o" --required --help="Output file.",
          cli.Option ASSETS-OPTION --help="Path to assets file.",
          cli.Flag CERTIFICATE-FLAG --default=true --help="Include the shipped certificate of a format-2 snapshot.",
        ]
      --run=:: snapshot-to-image it
  return cmd

main args:
  cmd := build-command
  cmd.run args

snapshot-to-image invocation/cli.Invocation:
  output-path/string? := invocation[OUTPUT-OPTION]
  format := invocation[FORMAT-OPTION]

  ui := invocation.cli.ui

  machine-word-sizes := []
  if invocation[M32-FLAG]:
    machine-word-sizes.add 4
  if invocation[M64-FLAG]:
    machine-word-sizes.add 8
  if machine-word-sizes.is-empty:
    machine-word-sizes.add system.BYTES-PER-WORD

  if format == "binary" and machine-word-sizes.size > 1:
    ui.abort "More than one machine flag provided"

  snapshot-path/string := invocation[SNAPSHOT-FILE]
  snapshot-bundle := SnapshotBundle.from-file snapshot-path
  snapshot-uuid ::= snapshot-bundle.uuid
  program := snapshot-bundle.decode
  system-uuid ::= sdk-version-uuid --sdk-version=snapshot-bundle.sdk-version
  assets-path := invocation[ASSETS-OPTION]
  assets := assets-path ? file.read-contents assets-path : null
  id := image-id --snapshot-uuid=snapshot-uuid --assets=assets
  certificate := (invocation[CERTIFICATE-FLAG] and snapshot-bundle.certificate)
      ? snapshot-bundle.certificate.bytes
      : null

  output := { "id": id.stringify }
  machine-word-sizes.do: | word-size/int |
    image := build-image program word-size
        --system-uuid=system-uuid
        --snapshot-uuid=snapshot-uuid
        --id=id
    buffer := io.Buffer
    buffer.write image.build-relocatable
    if assets:
      // Send the assets prefixed with the size and make sure
      // to round up to full "flash" pages.
      assets-size := ByteArray 4
      LITTLE-ENDIAN.put-uint32 assets-size 0 assets.size
      assets = pad (assets-size + assets) 4096
      // Encode the assets with dummy relocation information for
      // every chunk. The assets do not need relocation, but it
      // is simpler to just use the same image format for the
      // asset pages.
      chunk-size := word-size * 8 * word-size
      no-relocation := ByteArray word-size
      List.chunk-up 0 assets.size chunk-size: | from to |
        buffer.write no-relocation
        buffer.write assets[from..to]
    if certificate:
      write-unrelocated buffer (certificate-block certificate) --word-size=word-size
    images := output.get "images" --init=: []
    machine := "-m$(word-size * 8)"
    images.add { "flags": [machine], "bytes": buffer.bytes }

  out := file.Stream.for-write output-path
  writer := io.Writer.adapt out
  if format == "binary":
    writer.write output["images"].first["bytes"]
  else:
    writer.write (ubjson.encode output)
  out.close

/**
The marker of the trailing certificate block of an image ("TCB1"): larger
  than any assets length, so the block is told apart from assets
  (src/resources/image.cc, writer_commit).
*/
CERTIFICATE-BLOCK-MARKER ::= 0x3142_4354

/**
The size of a record of the verdict log, and the least room the padding of
  the certificate block leaves for the log (src/flash_allocation.h,
  VERDICT_RECORD_SIZE and VERDICT_LOG_MIN).
*/
VERDICT-RECORD-SIZE ::= 16
VERDICT-LOG-MIN ::= 4 * VERDICT-RECORD-SIZE

/**
The trailing certificate block: the marker, the length, the certificate,
  padded to full flash pages with erased bytes (0xff).

The padding is the block's verdict log (src/flash_allocation.h,
  FLAGS_PROGRAM_VERDICT_LOG_MASK): from the first 16-byte boundary after the
  certificate it has at least $VERDICT-LOG-MIN bytes, so a device can record
  there that a later firmware verified the program again. The device takes
  the log only if every byte of it is erased when the image is installed.
*/
certificate-block certificate/ByteArray -> ByteArray:
  log-start := (8 + certificate.size + VERDICT-RECORD-SIZE - 1) & -VERDICT-RECORD-SIZE
  size := (log-start + VERDICT-LOG-MIN + 4095) & -4096
  block := ByteArray size --initial=0xff
  LITTLE-ENDIAN.put-uint32 block 0 CERTIFICATE-BLOCK-MARKER
  LITTLE-ENDIAN.put-uint32 block 4 certificate.size
  block.replace 8 certificate
  return block

/** Writes  in the relocatable image format without relocations. */
write-unrelocated buffer/io.Buffer bytes/ByteArray --word-size/int -> none:
  chunk-size := word-size * 8 * word-size
  no-relocation := ByteArray word-size
  List.chunk-up 0 bytes.size chunk-size: | from to |
    buffer.write no-relocation
    buffer.write bytes[from..to]

sdk-version-uuid --sdk-version/string -> Uuid:
  return sdk-version.is-empty
      ? Uuid.uuid5 "$random" "$Time.now-$Time.monotonic-us"
      : Uuid.uuid5 "toit:sdk-version" sdk-version
