// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
The image ids `toit tool snapshot-to-image` writes.

An image for a trusted container (from a snapshot without a certificate,
  or built with --no-certificate, and without --untrusted) is what the tool
  always wrote: the id comes from the snapshot's uuid and the assets
  (`image-id` in tools/image.toit), one id for every word size, a
  top-level "id" in the UBJSON output and images with only "flags" and
  "bytes". Clients such as the Artemis CLI build with
  `--format=ubjson -m32 -m64` and parse the top-level "id". A version of
  the tool gave every image its content id and dropped the top-level "id"
  for two word sizes: such clients failed for every program.

An image to install untrusted (with the certificate of a snapshot compiled
  with `toit compile --untrusted`, or with --untrusted) has its content id:
  the first 16 bytes of the SHA-256 of the image file with the id's 16
  bytes zeroed. It differs between word sizes, so every image has its own
  "id"; the top-level "id" is there only for one word size.
*/

import crypto.sha256 show Sha256
import encoding.ubjson
import expect show *
import host.file
import uuid show Uuid

import .utils
import ...tools.image show image-id
import ...tools.snapshot show SnapshotBundle

main args:
  toit-exe := ToitExecutable args

  with-tmp-dir: | tmp-dir/string |
    src-path := "$tmp-dir/hello.toit"
    file.write-contents --path=src-path """
      main: print "hello world"
      """
    assets-path := "$tmp-dir/assets.bin"
    file.write-contents --path=assets-path #[1, 2, 3, 4, 5]

    trusted-snapshot := "$tmp-dir/trusted.snapshot"
    toit-exe.backticks ["compile", "-o", trusted-snapshot, "--snapshot", src-path]
    untrusted-snapshot := "$tmp-dir/untrusted.snapshot"
    toit-exe.backticks ["compile", "--untrusted", "-o", untrusted-snapshot, "--snapshot", src-path]
    expect-null (SnapshotBundle.from-file trusted-snapshot).certificate
    expect-not-null (SnapshotBundle.from-file untrusted-snapshot).certificate

    build := : | snapshot/string format/string flags/List |
      out := "$tmp-dir/out-$(random)"
      toit-exe.backticks (["tool", "snapshot-to-image", "-o", out, "--format=$format"] + flags + [snapshot])
      file.read-contents out

    // Images for trusted containers: the old ids and shape.
    [[trusted-snapshot, []], [untrusted-snapshot, ["--no-certificate"]]].do: | variant/List |
      snapshot/string := variant[0]
      [null, assets-path].do: | assets/string? |
        extra := variant[1] + (assets ? ["--assets=$assets"] : [])
        expected := image-id
            --snapshot-uuid=(SnapshotBundle.from-file snapshot).uuid
            --assets=(assets ? file.read-contents assets : null)
        both := ubjson.decode (build.call snapshot "ubjson" (["-m32", "-m64"] + extra))
        expect-equals ["id", "images"] both.keys.sort
        expect-equals expected.stringify both["id"]
        expect-equals 2 both["images"].size
        [4, 8].do: | word-size/int |
          flag := "-m$(word-size * 8)"
          binary := build.call snapshot "binary" ([flag] + extra)
          one := ubjson.decode (build.call snapshot "ubjson" ([flag] + extra))
          expect-equals ["id", "images"] one.keys.sort
          expect-equals expected.stringify one["id"]
          expect-equals 1 one["images"].size
          image := one["images"][0]
          expect-equals ["bytes", "flags"] image.keys.sort
          expect-equals [flag] image["flags"]
          expect-equals binary image["bytes"]
          expect-equals expected (id-in binary --word-size=word-size)
          if not assets:
            // (With assets the second word size of one run gets them
            // wrapped twice: an older bug, not about ids.)
            from-both := (both["images"].filter: it["flags"] == [flag])[0]
            expect-equals ["bytes", "flags"] from-both.keys.sort
            expect-equals binary from-both["bytes"]

    // Images to install untrusted: content ids, with a certificate or with
    // --untrusted.
    [[untrusted-snapshot, []], [trusted-snapshot, ["--untrusted"]]].do: | variant/List |
      snapshot/string := variant[0]
      extra/List := variant[1]
      ids := {:}
      [4, 8].do: | word-size/int |
        flag := "-m$(word-size * 8)"
        binary := build.call snapshot "binary" ([flag] + extra)
        id := id-in binary --word-size=word-size
        expect-equals (content-id binary --word-size=word-size) id
        ids[word-size] = id
        one := ubjson.decode (build.call snapshot "ubjson" ([flag] + extra))
        expect-equals ["id", "images"] one.keys.sort
        expect-equals id.stringify one["id"]
        expect-equals ["bytes", "flags", "id"] one["images"][0].keys.sort
        expect-equals id.stringify one["images"][0]["id"]
        expect-equals binary one["images"][0]["bytes"]
      expect-not-equals ids[4] ids[8]
      both := ubjson.decode (build.call snapshot "ubjson" (["-m32", "-m64"] + extra))
      expect-equals ["images"] both.keys.sort
      both["images"].do: | image/Map |
        word-size := image["flags"] == ["-m32"] ? 4 : 8
        expect-equals ["bytes", "flags", "id"] image.keys.sort
        expect-equals ids[word-size].stringify image["id"]
        expect-equals ids[word-size] (id-in image["bytes"] --word-size=word-size)

  print "snapshot-to-image-ids-test OK"

/** The id in the header of the image file $bytes (after the relocation word, the marker and the checksum). */
id-in bytes/ByteArray --word-size/int -> Uuid:
  return Uuid bytes[word-size + 8 .. word-size + 24]

content-id bytes/ByteArray --word-size/int -> Uuid:
  offset := word-size + 8
  sha := Sha256
  sha.add bytes 0 offset
  sha.add (ByteArray 16)
  sha.add bytes (offset + 16) bytes.size
  return Uuid sha.get[..16]
