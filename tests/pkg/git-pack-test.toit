// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import crypto.sha1
import encoding.hex
import expect show *
import io
import zlib

import ...tools.pkg.git.pack

/**
Tests the parsing of git pack files.

The tests construct small packs, since git decides on its own when to use
  which kind of delta.
*/

COMMIT ::= 1
TREE ::= 2
BLOB ::= 3
TAG ::= 4
REF-DELTA ::= 7

NAMES ::= {COMMIT: "commit", TREE: "tree", BLOB: "blob", TAG: "tag"}

class PackBuilder:
  entries_ := io.Buffer
  count_ := 0

  /** Adds an object and returns its hash. */
  add type/int data/ByteArray -> ByteArray:
    add-entry_ type data
    return hash type data

  /** Adds an object as delta to the object with the hash $base. */
  add-delta --base/ByteArray delta/ByteArray -> none:
    add-entry_ REF-DELTA delta --base=base

  add-commit tree/ByteArray -> ByteArray:
    return add COMMIT "tree $(hex.encode tree)\nauthor a <a> 0 +0000\n\nmsg\n".to-byte-array

  static hash type/int data/ByteArray -> ByteArray:
    s := sha1.Sha1
    s.add "$NAMES[type] $data.size\0"
    s.add data
    return s.get

  add-entry_ type/int data/ByteArray --base/ByteArray?=null -> none:
    count_++
    size := data.size
    byte := (type << 4) | (size & 0xf)
    size >>= 4
    while size != 0:
      entries_.write-byte (byte | 0x80)
      byte = size & 0x7f
      size >>= 7
    entries_.write-byte byte
    if base: entries_.write base
    encoder := zlib.Encoder
    compressed := io.Buffer
    task::
      encoder.out.write data
      encoder.out.close
    while chunk := encoder.in.read: compressed.write chunk
    entries_.write compressed.bytes

  bytes -> ByteArray:
    buffer := io.Buffer
    buffer.write "PACK"
    buffer.big-endian.write-int32 2
    buffer.big-endian.write-int32 count_
    buffer.write entries_.bytes
    return buffer.bytes

tree-entry permission/string name/string hash/ByteArray -> ByteArray:
  return "$permission $name\0".to-byte-array + hash

delta-size size/int -> ByteArray:
  result := io.Buffer
  while size >= 0x80:
    result.write-byte ((size & 0x7f) | 0x80)
    size >>= 7
  result.write-byte size
  return result.bytes

main:
  test-large-copy
  test-invalid-delta
  test-tree-delta
  test-annotated-tag
  test-missing-objects
  test-submodule
  test-invalid-names

test-large-copy:
  builder := PackBuilder
  base := ByteArray 0x10000 + 10: it * 7 + (it >> 8)
  base-hash := builder.add BLOB base
  // A copy of 0x10000 bytes doesn't have any size bytes.
  // Starts at offset 5 (one offset byte).
  delta := (delta-size base.size) + (delta-size 0x10000 + 2) + #[0x81, 5, 2, 'x', 'y']
  builder.add-delta --base=base-hash delta
  expected := base[5..0x10000 + 5] + #['x', 'y']
  tree := builder.add TREE
      (tree-entry "100644" "a" base-hash) + (tree-entry "100644" "b" (PackBuilder.hash BLOB expected))
  commit := builder.add-commit tree
  content := (Pack builder.bytes (hex.encode commit)).content
  expect-equals base (content.get "a")
  expect-equals expected (content.get "b")

test-invalid-delta:
  builder := PackBuilder
  base-hash := builder.add BLOB "hello".to-byte-array
  // Claims to be 9 bytes long, but only has 2.
  builder.add-delta --base=base-hash #[5, 9, 2, 'x', 'y']
  tree := builder.add TREE (tree-entry "100644" "a" base-hash)
  commit := builder.add-commit tree
  expect-throw "Invalid delta, expected 9 bytes, but got 2":
    Pack builder.bytes (hex.encode commit)

test-tree-delta:
  builder := PackBuilder
  blob := builder.add BLOB "hello".to-byte-array
  dir1 := tree-entry "100644" "one" blob
  dir1-hash := builder.add TREE dir1
  added := tree-entry "100644" "two" blob
  dir2 := dir1 + added
  // Copy the whole base, then add the second entry.
  delta := #[dir1.size, dir2.size, 0x90, dir1.size, added.size] + added
  builder.add-delta --base=dir1-hash delta
  tree := builder.add TREE
      (tree-entry "40000" "dir1" dir1-hash) + (tree-entry "40000" "dir2" (PackBuilder.hash TREE dir2))
  commit := builder.add-commit tree
  content := (Pack builder.bytes (hex.encode commit)).content
  expect-equals 1 (content.get "dir1").list.size
  expect-equals 2 (content.get "dir2").list.size
  expect-equals "hello" (content.get --path=["dir2", "two"]).to-string

test-annotated-tag:
  builder := PackBuilder
  blob := builder.add BLOB "hello".to-byte-array
  tree := builder.add TREE (tree-entry "100644" "a" blob)
  commit := builder.add-commit tree
  tag := builder.add TAG "object $(hex.encode commit)\ntype commit\ntag v1.0.0\n\nmsg\n".to-byte-array
  content := (Pack builder.bytes (hex.encode tag)).content
  expect-equals "hello" (content.get "a").to-string

test-missing-objects:
  missing := ByteArray 20: it
  builder := PackBuilder
  tree := builder.add TREE (tree-entry "100644" "a" missing)
  commit := builder.add-commit tree
  expect-throw "File a ($(hex.encode missing)) not found in pack file":
    Pack builder.bytes (hex.encode commit)
  expect-throw "Commit $(hex.encode missing) not found in pack file":
    Pack builder.bytes (hex.encode missing)

test-submodule:
  builder := PackBuilder
  tree := builder.add TREE (tree-entry "160000" "sub" (ByteArray 20: it))
  commit := builder.add-commit tree
  content := (Pack builder.bytes (hex.encode commit)).content
  expect (content.get "sub").list.is-empty

test-invalid-names:
  ["..", ".", "a/b"].do: | name/string |
    builder := PackBuilder
    blob := builder.add BLOB "hello".to-byte-array
    tree := builder.add TREE (tree-entry "100644" name blob)
    commit := builder.add-commit tree
    expect-throw "Invalid file name in repository: '$name'":
      Pack builder.bytes (hex.encode commit)
