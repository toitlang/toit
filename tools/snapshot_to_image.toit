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

import crypto.sha256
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
UNTRUSTED-FLAG   ::= "untrusted"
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
          - 'id': The image ID (for an untrusted image only with one machine
            flag).
          - 'images': A list of images, each with the following entries:
            - 'id': The image ID (only for an untrusted image).
            - 'flags': A list of flags used to build the image. Either `-m32` or `-m64`.
            - 'bytes': The image bytes as a byte array.

        If an assets file is provided, it will be included in the image.

        A format-2 snapshot's shipped certificate (verified/spec/format/
        18-shipped-certificate.md) is appended after the program and the
        assets as a trailing block (the installer verifies the program with
        it, and keeps it for an untrusted program, so that a firmware update
        can verify the program again); --no-certificate leaves it out. The
        block is padded to its page end with erased bytes (0xff): its
        verdict log.

        An image with a certificate (from a snapshot compiled with
        `toit compile --untrusted`), or any image with --untrusted, is built
        to be installed untrusted: its ID is its content ID, the first 16
        bytes of the SHA-256 of the image (the relocatable bytes, with the
        assets and the certificate block, its erased padding included) with
        the 16 bytes of the ID zeroed. The system refuses to install an
        untrusted image whose ID is not its content ID, so an untrusted
        image's ID names its bytes. The ID differs between word sizes, so
        each image in the UBJSON output has its own 'id'.
        """
      --rest=[cli.Option SNAPSHOT-FILE]
      --options=[
          cli.Flag M32-FLAG --short-name="m32" --help="Build a 32-bit image.",
          cli.Flag M64-FLAG --short-name="m64" --help="Build a 64-bit image.",
          cli.OptionEnum FORMAT-OPTION ["binary", "ubjson"] --required --help="Output format.",
          cli.Option OUTPUT-OPTION --short-name="o" --required --help="Output file.",
          cli.Option ASSETS-OPTION --help="Path to assets file.",
          cli.Flag CERTIFICATE-FLAG --default=true --help="Include the shipped certificate of a format-2 snapshot.",
          cli.Flag UNTRUSTED-FLAG --default=false --help="Build an image to install untrusted (implied by a certificate): its ID is its content ID.",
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
  certificate := (invocation[CERTIFICATE-FLAG] and snapshot-bundle.certificate)
      ? snapshot-bundle.certificate.bytes
      : null
  // An image built to be installed untrusted: the certificate is what a
  //   device needs to install an untrusted image, and only a snapshot
  //   compiled for an untrusted container has one. Other images keep the
  //   ID derived from the snapshot, as they always had.
  untrusted := invocation[UNTRUSTED-FLAG] or certificate != null
  // The ID of an untrusted image is its content ID, written into the image
  //   after it is built with a zero ID.
  id := untrusted
      ? Uuid (ByteArray Uuid.SIZE)
      : image-id --snapshot-uuid=snapshot-uuid --assets=assets

  output := untrusted ? {:} : { "id": id.stringify }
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
    if untrusted:
      bytes := buffer.bytes
      this-id := content-id bytes --word-size=word-size
      bytes.replace (content-id-offset --word-size=word-size) this-id.to-byte-array
      if machine-word-sizes.size == 1: output["id"] = this-id.stringify
      images.add { "id": this-id.stringify, "flags": [machine], "bytes": bytes }
    else:
      images.add { "flags": [machine], "bytes": buffer.bytes }

  out := file.Stream.for-write output-path
  writer := io.Writer.adapt out
  if format == "binary":
    writer.write output["images"].first["bytes"]
  else:
    writer.write (ubjson.encode output)
  out.close

/**
The offset of the image ID in an image file (the relocatable format): the
  header follows the relocation bits of the first chunk (one word), and the
  ID follows the header's marker and checksum (src/flash_allocation.h).
*/
content-id-offset --word-size/int -> int:
  return word-size + 8

/**
The content ID of the image file $bytes: the first 16 bytes of the SHA-256
  of $bytes with the 16 bytes of the ID (at $content-id-offset) zeroed.

The system process computes the same digest over the bytes it is given to
  install (system/flash/image_writer.toit) and refuses an untrusted image
  whose ID differs, so an untrusted image's ID can't be chosen: it names
  the program, its assets and its certificate, for one word size.
*/
content-id bytes/ByteArray --word-size/int -> Uuid:
  offset := content-id-offset --word-size=word-size
  sha := sha256.Sha256
  sha.add bytes 0 offset
  sha.add (ByteArray Uuid.SIZE)
  sha.add bytes (offset + Uuid.SIZE) bytes.size
  return Uuid sha.get[..Uuid.SIZE]

/**
The marker of the trailing certificate block of an image ("TCB1"): larger
  than any assets length, so the block is told apart from assets
  (src/resources/image.cc, writer_commit).
*/
CERTIFICATE-BLOCK-MARKER ::= 0x3142_4354

/**
The size of a record of the verdict log (src/flash_allocation.h,
  VERDICT_RECORD_SIZE).
*/
VERDICT-RECORD-SIZE ::= 16

/**
The trailing certificate block: the marker, the length, the certificate,
  padded to full flash pages with erased bytes (0xff).

The padding is the block's verdict log (src/flash_allocation.h,
  FLAGS_PROGRAM_VERDICT_LOG_MASK): its $VERDICT-RECORD-SIZE-byte slots from
  the first such boundary after the certificate to the end of the last
  page, where a device records that a later firmware verified the program
  again. The log never adds a page (a firmware that counts fewer pages could
  give them to another image): a certificate that ends in the last 15 bytes
  of a page leaves no slot, and the image gets no log. The device takes the
  log only if every byte of it is erased when the image is installed.
*/
certificate-block certificate/ByteArray -> ByteArray:
  size := (8 + certificate.size + 4095) & -4096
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
