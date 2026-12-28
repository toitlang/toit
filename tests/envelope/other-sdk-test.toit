// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that a container of another SDK is neither installed nor started.

It has other bytecodes and primitives, and would crash or do arbitrary things.
*/

import expect show *
import host.file
import host.pipe
import io show LITTLE-ENDIAN
import system

import .other-sdk-source as source
import .util show EnvelopeTest with-test

ERROR ::= "Container was built with SDK $source.OTHER-VERSION, but this system needs SDK $source.VERSION"

main args:
  with-test args: | test/EnvelopeTest |
    test.install --name="installer" --source-path="./other-sdk-source.toit"
    test.extract-to-dir --dir-path=test.tmp-dir

    snapshot := "$test.tmp-dir/hello.snapshot"
    test.compile --path=snapshot --source="""main: print "hello from the container" """
    image := "$test.tmp-dir/hello.image"
    build-image test snapshot image

    print "Same SDK"
    output := boot test {source.ACTION: "install", source.IMAGE: image}
    expect (output.contains "images: 2")
    id := (output.split "installed: ")[1][..36]
    output = boot test {source.ACTION: "start", source.ID: id}
    expect (output.contains "hello from the container")
    expect (output.contains "exit code: 0")

    // On Windows, the flash registry is only in memory.
    if system.platform != system.PLATFORM-WINDOWS:
      print "Start with another SDK"
      // As if the firmware had been updated since the installation.
      output = boot test {
        source.ACTION: "start",
        source.ID: id,
        source.REGISTRY: "$test.tmp-dir/flash-registry",
      }
      expect (output.contains "error: $ERROR")
      expect-not (output.contains "hello from the container")

    print "Install from another SDK"
    if system.platform != system.PLATFORM-WINDOWS:
      file.delete "$test.tmp-dir/flash-registry"
    file.delete "$test.tmp-dir/ota0/installed-images/$id"
    source.replace-version snapshot
    build-image test snapshot image
    output = boot test {source.ACTION: "install", source.IMAGE: image}
    expect (output.contains "error: $ERROR")
    expect-not (output.contains "installed:")
    expect (output.contains "images: 1")

    print "Install without a version"
    // For example, because the other SDK lays out programs differently.
    // Every word of relocation bits is followed by one word per bit.
    bits := test.word-size * 8
    no-version := ByteArray 4 * 4096 / bits * (bits + 1)
    // The size in pages, at offset 30 of the header. The first word has relocation bits.
    LITTLE-ENDIAN.put-uint16 no-version (test.word-size + 30) 4
    file.write-contents --path=image no-version
    output = boot test {source.ACTION: "install", source.IMAGE: image}
    expect (output.contains "error: Container was built with an unknown SDK")
    expect (output.contains "images: 1")

build-image test/EnvelopeTest snapshot/string image/string -> none:
  exit-code := pipe.run-program [
    test.toit-bin, "tool", "snapshot-to-image",
    test.word-size == 4 ? "-m32" : "-m64",
    "--format", "binary",
    "-o", image,
    snapshot,
  ]
  expect-equals 0 exit-code

/** Runs the boot script and returns its combined output. */
boot test/EnvelopeTest env/Map -> string:
  output := test.boot-backticks test.tmp-dir --env=env --merge-stderr
  print output
  return output
