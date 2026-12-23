// Copyright (C) 2024 Toitware ApS.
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

import crypto.sha1
import encoding.hex
import host.file
import host.directory
import io
import io show BIG-ENDIAN
import system
import zlib

import ..file-system-view
import .git

class Pack:
  version/int
  binary-data_/ByteArray
  content_ := {:}

  constructor .binary-data_ ref-hash/string:
    // See: git help format-pack.
    if "PACK" != binary-data_[0..4].to-string-non-throwing:
      throw "Invalid pack file"
    version = BIG-ENDIAN.uint32 binary-data_ 4
    if version > 2: throw "Unsuported pack version $version"

    content_ = parse-binary-data_ binary-data_ ref-hash

  /**
  Expands the pack file to the given location $path on disk.
  */
  expand path/string:
    expand_ path content_

  /**
  Saves the compressed pack file to the given location $path on disk.
  */
  save path/string:
    file.write-contents binary-data_ --path=path

  /**
  A file-system view of this pack.
  Returns the extracted data as a memory structure, where each entry in the map represents
    either a file or a directory. If the value is a $Map then the entry is a sub-directory and
    if the value is a $ByteArray, the entry is a file. In either case, the key is the name of
    the file/directory.
  */
  content -> FileSystemView: return GitFileSystemView content_

  static expand_ path m/Map:
    directory.mkdir --recursive path
    m.do: | name/string value/any |
      file-name := "$path/$name"
      if value is ByteArray:
        stats := file.stat file-name
        if not stats: // TODO: Implement overwrite, including a chmod in host.file.
          file.write-contents value --path="$path/$name"
      else:
        expand_ "$path/$name" value

  static TYPE-COMMIT_ ::= 1
  static TYPE-TREE_ ::= 2
  static TYPE-BLOB_ ::= 3
  static TYPE-TAG_ ::= 4
  static TYPE-OFS-DELTA_ ::= 6
  static TYPE-REF-DELTA_ ::= 7

  static TYPE-NAMES_ ::= {
    TYPE-COMMIT_: "commit",
    TYPE-TREE_: "tree",
    TYPE-BLOB_: "blob",
    TYPE-TAG_: "tag",
  }

  static parse-binary-data_ binary-data/ByteArray ref-hash/string -> Map:
    num-entries := BIG-ENDIAN.uint32 binary-data 8

    offset := 12
    objects := {:}
    num-entries.repeat:
      uncompress-size := 0
      entry-type/int? := null
      header-shift := 4

      while true:
        header-byte := binary-data[offset++]
        if not entry-type:
          entry-type = (header-byte & 0b111_0000) >> 4
          uncompress-size = header-byte & 0b1111
        else:
          uncompress-size |= (header-byte & 0b0111_1111) << header-shift
          header-shift += 7
        if header-byte& 0b1000_0000 == 0: break

      if entry-type == TYPE-OFS-DELTA_:
        throw "Unsupported delta type: ofs"

      base/PackObject_? := null
      if entry-type == TYPE-REF-DELTA_:
        base-hash := binary-data[offset..offset + 20]
        offset += 20
        base = objects.get base-hash
        if not base: throw "Missing delta base $(hex.encode base-hash)"
      else if not TYPE-NAMES_.contains entry-type:
        throw "Unknown entry type: $entry-type"

      read := read-uncompressed_ uncompress-size binary-data[offset..]
      offset += read[0]
      data/ByteArray := read[1]

      type := entry-type
      if base:
        // A delta has the type of its base. Git also uses deltas for trees and
        // commits.
        type = base.type
        data = extract-refs_ base.data data

      objects[hash-entry TYPE-NAMES_[type] data.size data] = PackObject_ type data

    return build-tree objects (find-top-tree_ objects ref-hash)

  /**
  Finds the hash of the tree that belongs to the given $ref-hash.
  The $ref-hash is either the hash of a commit, or the one of an annotated tag.
  */
  static find-top-tree_ objects/Map ref-hash/string -> ByteArray:
    hash := ref-hash
    while true:
      object/PackObject_? := objects.get (hex.decode hash)
      if object and object.type == TYPE-COMMIT_:
        // The commit starts with "tree <hash>".
        return hex.decode object.data[5..45].to-string
      if not object or object.type != TYPE-TAG_:
        throw "Commit $ref-hash not found in pack file"
      // The tag starts with "object <hash>".
      hash = object.data[7..47].to-string

  static read-uncompressed_ uncompressed-size/int input/ByteArray -> List:
    decoder := zlib.Decoder
    try:
      buffer := io.Buffer
      written := 0

      while true:
        written += decoder.out.try-write input[written..]
        buffer.write (decoder.in.read --no-wait)
        if buffer.size >= uncompressed-size: break

      if buffer.size != uncompressed-size:
        throw "Invalid entry, expected $uncompressed-size bytes, but got $buffer.size"
      return [written, buffer.bytes]
    finally:
      decoder.out.close

  static read-size-encoding_ data -> List:
    offset := 0
    shift := 0
    size := 0
    while true:
      byte := data[offset++]
      size |= (byte & 0b0111_1111) << shift
      shift += 7
      if byte & 0b1000_0000 == 0: break
    return [offset, size]

  static extract-refs_ base-data/ByteArray delta-data/ByteArray -> ByteArray:
    read := read-size-encoding_ delta-data
    offset := read[0]
    base-size := read[1]

    read = read-size-encoding_ delta-data[offset..]
    offset += read[0]
    reconstructed-size := read[1]
    if base-size != base-data.size: throw "Invalid delta base size"

    buffer := io.Buffer
    while offset < delta-data.size:
      control := delta-data[offset++]
      if control & 0b1000_0000 == 0:
        size := control & 0b0111_1111
        buffer.write delta-data[offset..offset+size]
        offset += size
      else:
        base-offset := 0
        size := 0
        4.repeat:
          if control & (1 << it) != 0:
            base-offset += delta-data[offset++] << 8 * it
        3.repeat:
          if control & (0b1_0000 << it) != 0:
            size += delta-data[offset++] << 8 * it
        // The format uses 0 for the most common large size.
        if size == 0: size = 0x10000
        buffer.write base-data[base-offset..base-offset+size]

    if buffer.size != reconstructed-size:
      throw "Invalid delta, expected $reconstructed-size bytes, but got $buffer.size"
    return buffer.bytes

  static build-tree objects/Map tree-hash/ByteArray -> Map:
    object/PackObject_? := objects.get tree-hash
    if not object or object.type != TYPE-TREE_:
      throw "Tree $(hex.encode tree-hash) not found in pack file"
    node := {:}
    (TreeEntry_.parse object.data).do: | entry/TreeEntry_ |
      entry.check-name
      if entry.is-submodule:
        // The commit of a submodule is in a different repository.
        // Interpret as empty dir.
        node[entry.name] = {:}
      else if entry.is-directory:
        node[entry.name] = build-tree objects entry.hash
      else:
        file/PackObject_? := objects.get entry.hash
        if not file or file.type != TYPE-BLOB_:
          throw "File $entry.name ($(hex.encode entry.hash)) not found in pack file"
        node[entry.name] = file.data
    return node

  static hash-entry type/string size/int data/ByteArray -> ByteArray:
    s := sha1.Sha1
    s.add type
    s.add " $size\0"
    s.add data
    return s.get


/** An object of a pack file, after deltas have been applied. */
class PackObject_:
  type/int
  data/ByteArray

  constructor .type .data:

class TreeEntry_:
  hash/ByteArray
  name/string
  permission/string

  constructor .permission .name .hash:

  is-directory -> bool: return permission == "40000"

  is-submodule -> bool: return permission == "160000"

  /**
  Checks that the entry stays inside the directory it is extracted to.
  */
  check-name -> none:
    if name == "" or name == "." or name == ".." or name.contains "/" or
        (system.platform == system.PLATFORM-WINDOWS and name.contains "\\"):
      throw "Invalid file name in repository: '$name'"

  // https://stackoverflow.com/questions/14790681/what-is-the-internal-format-of-a-git-tree-object:
  //  (?<tree>  tree (?&SP) (?&decimal) \0 (?&entry)+ )
  //  (?<entry> (?&octal) (?&SP) (?&strnull) (?&sha1bytes) )
  //
  //  (?<strnull>   [^\0]+ \0)
  //  (?<sha1bytes> (?s: .{20}))
  //  (?<decimal>   [0-9]+)
  //  (?<octal>     [0-7]+)
  //  (?<SP>        \x20)
  // Except in the pack file, the preample  (?<tree>  tree (?&SP) (?&decimal) \0 is not nescessary and thus not included,
  // so the code just parses (?&entry)+
  static parse data/ByteArray -> List:
    i := 0
    parsed := []

    while i < data.size:
      start := i
      while data[i] != ' ': i++
      permissions := data[start..i].to-string
      i++
      start = i
      while data[i] != 0: i++
      name := data[start..i].to-string
      i++
      hash := data[i..i+20]
      parsed.add (TreeEntry_ permissions name hash)
      i += 20
    return parsed

  stringify:
    return "$(%-6s permission) $(%-22s name) $(hex.encode hash)"
