// Copyright (C) 2026 Toit contributors.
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

import cli
import encoding.json
import encoding.yaml
import fs
import fs.posix
import host.directory
import host.file
import host.os
import io
import system
import system show platform
import tar

import ..lsp.server.compiler as lsp
import ..lsp.server.documents show Documents
import ..lsp.server.file-server show FileServerProtocol
import ..lsp.server.project-uri show compute-project-uri
import ..lsp.server.repro show write-repro
import ..lsp.server.uri-path-translator as translator
import .sdk

// Source archives have the sources of a program and of the packages it uses,
// in the format of the repros of the language server. They only have the entries
// that we need for compiling the program again: the files, the path of the
// program, and the paths of the package caches.
COMPILER-INPUT-ENTRY_ ::= "/<compiler-input>"
PACKAGE-CACHE-PATHS-ENTRY_ ::= "/<package-cache-paths>"

/**
Creates a source archive for the program at the given $path.

The archive has the sources of the program and of the packages it uses,
  but not the sources of the SDK, so the program can be compiled again when
  the firmware is extracted.

The paths in the archive are the ones of the compiler, so they always have
  slashes, like '/C:/my-app' on Windows. Use the functions of fs.posix for them.
*/
create-source-archive path/string --ui/cli.Ui -> ByteArray:
  entry := fs.to-slash (fs.to-absolute path)
  // The SDK is the folder that has the 'lib/toit' folder.
  sdk-path := fs.to-slash (fs.dirname (fs.dirname (fs.to-absolute find-sdk-lib)))
  protocol := FileServerProtocol.local compiler-path sdk-path Documents
  analyzer := lsp.Compiler compiler-path 30_000 --protocol=protocol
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
Unpacks the source $archive below the $root directory, and returns its
  entry path and its package cache paths, relative to the $root.

Throws if one of the paths isn't below the $root.
*/
unpack-source-archive archive/ByteArray --root/string -> Map:
  entry/string? := null
  cache-paths/List := []
  reader := tar.Reader (io.Reader archive)
  reader.do: | header/tar.Header content/ByteArray |
    name := header.name
    if name == COMPILER-INPUT-ENTRY_:
      entry = (json.decode content)[0]
    else if name == PACKAGE-CACHE-PATHS-ENTRY_:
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
compile-snapshot-from-archive archive/ByteArray --ui/cli.Ui -> ByteArray:
  tmp-dir := directory.mkdtemp "/tmp/toit-firmware-snapshot-"
  try:
    root := "$tmp-dir/sources"
    unpacked := unpack-source-archive archive --root=root
    output := "$tmp-dir/program.snapshot"
    // The same compilation as 'toit compile --snapshot -O2'. The source map
    // has the paths in the archive.
    run-compiler
        --package-cache-paths=(unpacked["package-cache-paths"].map: "$root$it")
        --error="Compiling $unpacked["entry"] failed."
        --ui=ui
        ["-O2", "--source-root", root, "-w", output, "$root$unpacked["entry"]"]
    return file.read-contents output
  finally:
    directory.rmdir --recursive tmp-dir

/**
Moves the files in the source $archive away from the absolute paths they had
  on the machine that installed the program.

The paths would tell anyone who gets the envelope how that machine is
  organized, including the name of the user. The files of the program are
  moved to a folder that is named after the folder of its project, and each
  package cache to a folder of its own, so the stack traces of the program
  show paths like '/my-app/src/main.toit'.

The program can also use files outside its project, like local packages. Then the
  folder that has all of them is called 'program', and the home folder of the
  user is called 'home' if it is below that.

If the program isn't in a project, then the $project-root is the root of the
  file system.
*/
relocate-source-archive_ archive/ByteArray --project-root/string --home/string?=home-directory_ -> ByteArray:
  entries := read-source-archive_ archive
  is-file := : | name/string | name.starts-with "/" and not name.starts-with "/<"

  cache-paths := []
  entries.do: | entry/List |
    if entry[0] == PACKAGE-CACHE-PATHS-ENTRY_:
      cache-paths = ((fs.to-slash entry[1].to-string).split "\n").filter: it != ""
  cache-paths = cache-paths.map: | path/string | path.trim --right "/"

  // The files of the program are in the folder that has the project and all
  // the files that aren't in a package cache.
  project-root = is-root_ project-root ? "/" : project-root.trim --right "/"
  directories := []
  if project-root != "/": directories.add project-root
  entries.do: | entry/List |
    name/string := entry[0]
    if (is-file.call name) and not (cache-paths.any: is-below_ name it):
      directories.add (posix.dirname name)
  root := common-directory_ directories
  has-own-name := root == project-root and not is-root_ root and root != home
  base := has-own-name ? posix.basename root : "program"

  moves := []  // Of [from, to] pairs, the most specific first.
  cache-paths.size.repeat: | i/int | moves.add [cache-paths[i], "/.package-caches/$i"]
  if home and home != root and is-below_ home root:
    // Replacing the last segment doesn't change how deep the files are, so
    // imports with dots still work.
    moves.add [home, posix.join (posix.dirname (relocate-path_ home [[root, "/$base"]])) "home"]
  moves.add [root, "/$base"]
  relocate := : | path/string | relocate-path_ (fs.to-slash path) moves

  buffer := io.Buffer
  writer := tar.Writer buffer
  entries.do: | entry/List |
    name/string := entry[0]
    content/ByteArray := entry[1]
    if is-file.call name:
      if (posix.basename name) == "package.lock":
        content = relocate-lock-file_ content --lock-dir=(posix.dirname name) relocate
      writer.add (relocate.call name) content
    else if name == COMPILER-INPUT-ENTRY_:
      writer.add name (json.encode ((json.decode content).map: relocate.call it))
    else if name == PACKAGE-CACHE-PATHS-ENTRY_:
      writer.add name ((cache-paths.map: relocate.call it).join "\n")
  writer.close
  return buffer.bytes

/** The home folder of the user in the form of the paths of the compiler, or null. */
home-directory_ -> string?:
  home := os.env.get (platform == system.PLATFORM-WINDOWS ? "USERPROFILE" : "HOME")
  if not home or home == "": return null
  home = (translator.to-path (translator.to-uri home) --to-compiler).trim --right "/"
  return is-root_ home ? null : home

/**
Returns the $lock file with paths to local packages that work after its folder
  and the packages have been moved by the $relocate block.
*/
relocate-lock-file_ lock/ByteArray --lock-dir/string [relocate] -> ByteArray:
  decoded := yaml.decode lock
  packages := decoded is Map ? decoded.get "packages" : null
  if packages is not Map: return lock
  changed := false
  new-dir := relocate.call lock-dir
  packages.map --in-place: | _ entry |
    path := entry is Map ? entry.get "path" : null
    new-path := path
    if path:
      relocated := relocate.call (local-package-path_ path --lock-dir=lock-dir)
      // On Windows, the result of 'posix.to-relative' can have backslashes.
      new-path = fs.to-slash (posix.to-relative relocated --base=new-dir)
    if new-path != path:
      entry = entry.copy
      entry["path"] = new-path
      changed = true
    entry
  return changed ? yaml.encode decoded : lock

/** Returns the absolute path of the local package with the $path in the lock file in $lock-dir. */
local-package-path_ path/string --lock-dir/string -> string:
  path = fs.to-slash path
  // The compiler has a slash in front of the drive on Windows.
  if path.size >= 2 and path[1] == ':': path = "/$path"
  return posix.clean ((posix.is-absolute path) ? path : "$lock-dir/$path")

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
  return directory == "/" or path == directory or path.starts-with "$directory/"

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
      if has-files.call "$(local-package-path_ path --lock-dir=lock-dir)/src/": used.add id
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
