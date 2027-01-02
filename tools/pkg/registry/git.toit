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

import ar show ArReader ArWriter ArFile
import encoding.ubjson
import encoding.yaml
import fs
import host.file
import io

import cli
import cli.cache show FileStore

import ..git
import ..file-system-view
import ..utils
import ..semantic-version
import .cache
import .description
import .registry

class GitRegistry extends Registry:
  static VERSION_ ::= "1.0.0"
  static VERSION-FILE_ ::= "VERSION"
  static PACK-FILE_ ::= "pack"
  static HASH-FILE_ ::= "hash"

  static DESCRIPTIONS-FORMAT-VERSION_ ::= 1
  static DESCRIPTIONS-VERSION-KEY_ ::= "version"
  static DESCRIPTIONS-HASH-KEY_ ::= "hash"
  static DESCRIPTIONS-KEY_ ::= "descriptions"

  url/string
  ref-hash/string
  content_/FileSystemView? := null
  // The hash of the pack that $content_ was loaded from.
  loaded-hash_/string? := null

  // The ref-hash is currently only used for testing.
  constructor name .url .ref-hash=HEAD-INDICATOR_ --ui/cli.Ui:
    super name --ui=ui

  operator == other -> bool:
    if not other is GitRegistry: return false
    return type == other.type and name == other.name and url == other.url and ref-hash == other.ref-hash

  type -> string: return "git"

  is-cached -> bool:
    return cache.contains cache-key_

  // The cache entry is a single AR file. The extension keeps it distinct from
  // the old directory-based cache (which was stored at "registry/git/$url"),
  // so existing users aren't hit by a "cache entry is a directory" error.
  cache-key_ -> string:
    return "registry/git/$(url).ar"

  // The cache entry with the parsed descriptions of the pack at $cache-key_.
  // Kept as a separate entry (instead of inside the AR file), so that older
  // versions of the pkg tool are not affected by it.
  descriptions-cache-key_ -> string:
    return "registry/git/$(url).descriptions"

  content -> FileSystemView:
    if not content_: content_ = load_
    return content_

  description-cache -> DescriptionUrlCache:
    if not description-cache_:
      description-cache_ = load-description-cache_
    return description-cache_

  /**
  Loads the parsed descriptions of this registry.

  Uses the cached parsed form if it matches the current registry
    content. Otherwise parses all description files from the $content
    and updates the cached parsed form, so that later invocations (in
    particular shell completions) don't need to parse them again.
  */
  load-description-cache_ -> DescriptionUrlCache:
    registry-content := content  // Also sets $loaded-hash_.
    key := descriptions-cache-key_
    hash := loaded-hash_
    cached/DescriptionUrlCache? := null
    cache-error := catch:
      encoded := cache.get key: | store/FileStore |
        descriptions := DescriptionUrlCache registry-content --ui=ui_
        store.save (encode-description-cache_ descriptions hash)
      decoded := ubjson.decode encoded
      if decoded[DESCRIPTIONS-VERSION-KEY_] == DESCRIPTIONS-FORMAT-VERSION_ and
          decoded[DESCRIPTIONS-HASH-KEY_] == hash:
        descriptions := decoded[DESCRIPTIONS-KEY_].map: | description-content/Map |
          Description description-content --path="<cached>" --ui=ui_
        cached = DescriptionUrlCache.filled descriptions
    if cache-error:
      ui_.emit --verbose "Unable to read parsed descriptions cache for registry $name: $cache-error"
    if cached: return cached

    result := DescriptionUrlCache registry-content --ui=ui_
    cache-error = catch:
      cache.update key: | old-path/string store/FileStore |
        store.save (encode-description-cache_ result hash)
    if cache-error:
      ui_.emit --verbose "Unable to update parsed descriptions cache for registry $name: $cache-error"
    return result

  encode-description-cache_ descriptions/DescriptionUrlCache hash/string -> ByteArray:
    return ubjson.encode {
      DESCRIPTIONS-VERSION-KEY_: DESCRIPTIONS-FORMAT-VERSION_,
      DESCRIPTIONS-HASH-KEY_: hash,
      DESCRIPTIONS-KEY_: descriptions.all-descriptions.map: | description/Description |
          description.to-json,
    }

  update-cache_ -> none
      --clear-cache/bool
      --sync/bool
      old-path/string?
      store/FileStore:
    hash := ref-hash or HEAD-INDICATOR_

    if clear-cache:
      // Act as if there was no old path, thus replacing the value.
      old-path=null

    repository/Repository? := null
    if old-path and file.is-file old-path:
      current-hash := hash
      if current-hash == HEAD-INDICATOR_:
        repository = open-repository url
        current-hash = repository.head
      old-contents := file.read-contents old-path
      old-hash/string := ?
      hash-file/ArFile? := null
      // Reading a damaged file throws.
      catch: hash-file = (ArReader (io.Reader old-contents)).find HASH-FILE_
      if not hash-file:
        ui_.emit --warning "Invalid cache entry for registry $name at $old-path (missing $HASH-FILE_)"
      else:
        old-hash = hash-file.contents.to-string
        if old-hash == current-hash:
          // No need to update.
          return

    if not repository: repository = open-repository url
    if hash == HEAD-INDICATOR_: hash = repository.head
    ui_.emit --debug "Updating cache for registry $name at $url ($hash)"

    // TODO(floitsch): when the repository gets larger (several MB), it might be faster
    // to let the git server calculate the delta objects instead of downloading the full
    // pack.
    pack-data := repository.clone --binary hash
    buffer := io.Buffer
    ar-writer := ArWriter buffer
    ar-writer.add VERSION-FILE_ VERSION_
    ar-writer.add HASH-FILE_ hash
    ar-writer.add PACK-FILE_ pack-data
    store.save buffer.bytes

  load_ --sync/bool=false --clear-cache/bool=false -> FileSystemView:
    key := cache-key_

    ar-contents/ByteArray := ?
    if sync or clear-cache:
      ar-contents = cache.update key: | old-path/string store/FileStore |
        update-cache_ --clear-cache=clear-cache --sync=sync old-path store
    else:
      // By just doing a 'get' we avoid taking a file lock on the cache.
      ar-contents = cache.get key: | store/FileStore |
        update-cache_ --clear-cache=clear-cache --sync=sync null store

    // The file might be damaged. For example, because the computer crashed.
    // If it was just downloaded, then loading it again wouldn't help.
    exception := catch --unwind=clear-cache:
      return load-from-ar_ ar-contents --key=key
    ui_.emit --warning "Invalid cache entry for registry $name at $key ($exception)"
    return load_ --clear-cache

  load-from-ar_ ar-contents/ByteArray --key/string -> FileSystemView:
    ar-reader := ArReader (io.Reader ar-contents)
    has-checked-version := false

    hash/string? := null
    while true:
      entry := ar-reader.next
      if not entry:
        ui_.emit --warning "Invalid cache entry for registry $name at $key"
        return load_ --clear-cache

      if entry.name == VERSION-FILE_:
        version-string := entry.contents.to-string
        if version-string != VERSION_:
          ui_.emit --info "Updating cache for registry $name at $key from version $version-string to $VERSION_"
          return load_ --clear-cache
        has-checked-version = true
        continue

      if not has-checked-version:
        ui_.emit --warning "Invalid cache entry for registry $name at $key (missing $VERSION-FILE_)"
        return load_ --clear-cache

      if entry.name == HASH-FILE_:
        hash = entry.contents.to-string
        continue

      if not hash:
        ui_.emit --warning "Invalid cache entry for registry $name at $key (missing $HASH-FILE_)"
        return load_ --clear-cache

      if entry.name == PACK-FILE_:
        pack := Pack entry.contents hash
        loaded-hash_ = hash
        return pack.content

      ui_.emit --warning "Ignoring unknown cache entry for registry $name at $key: $entry.name"

  sync --clear-cache/bool -> FileSystemView:
    content_ = load_ --sync --clear-cache=clear-cache
    // Parse the descriptions eagerly: this updates the cached parsed form if
    // necessary, so that later invocations don't need to parse all
    // description files again.
    description-cache_ = load-description-cache_
    return content_

  to-map -> Map:
    return  {
      "url": url,
      "type": type,
      "ref-hash": ref-hash
    }

  to-string -> string:
    return "$url ($type)"

  stringify -> string:
    return "GitRegistry(name: $name, url: $url, ref-hash: $ref-hash)"
