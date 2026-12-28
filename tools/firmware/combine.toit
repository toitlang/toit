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
import encoding.tison
import fs
import fs.xdg
import host.directory
import host.file
import host.pipe
import uuid show Uuid

import ..image show image-id
import ..snapshot show SnapshotBundle
import .sdk
import .sources

SYSTEM-CONTAINER-NAME ::= "system"

/** What compiling the containers needs from the envelope they are in. */
interface Envelope:
  entries -> Map
  sdk-version -> string
  word-size -> int
  is-host -> bool
  /** The names of the containers, without the system program. */
  container-names -> List
  /** The source archives of the containers that have them, by name. */
  container-sources -> Map

/**
How the containers of an envelope run when its firmware is extracted.

The containers that aren't part of the plan run their images or snapshots.
*/
class ContainerPlan:
  /** The source archives of the containers that run in the system program. */
  combined/Map
  /** The source archives of the containers that are compiled to native code on their own. */
  separate/Map
  /**
  The ids of the containers that are $combined or $separate.

  They are the ids that the containers have when they run their snapshots.
  */
  ids/Map ::= {:}
  /** Whether the system program is compiled to native code too. */
  is-native/bool
  /** Whether the firmware can run bytecodes. */
  has-interpreter/bool

  constructor envelope/Envelope --combine/bool --native/bool --interpreter/bool --ui/cli.Ui:
    if not interpreter and not native:
      ui.abort "Only native firmware can leave out the interpreter. Use --native too."
    sources := envelope.container-sources
    is-native = native
    has-interpreter = interpreter
    combined = combine ? sources : {:}
    separate = native and not combine ? sources : {:}
    if combine or native:
      without-sources := envelope.container-names.filter: not sources.contains it
      if sources.is-empty and combine:
        ui.emit --warning "There are no containers with sources to combine."
      else if interpreter and not without-sources.is-empty:
        ui.emit --info "These containers have no sources, so they still run as bytecodes: $(without-sources.join ", ")."
    if not interpreter:
      envelope.container-names.do: | name/string |
        if not sources.contains name:
          ui.abort "Firmware without the interpreter can only run containers that are compiled to native code, but '$name' has no sources."
    [combined, separate].do: | containers/Map |
      containers.do --keys: | name/string |
        ids[name] = image-id
            --snapshot-uuid=(SnapshotBundle name envelope.entries[name]).uuid
            --assets=envelope.entries.get "+$name"

  /** Whether the system program has to be compiled again. */
  replaces-system-program -> bool:
    return is-native or not combined.is-empty

  /**
  Adds the descriptions and the assets of the $combined containers to the
    $system-assets.

  The containers are described in the order their programs are combined with
    the system program. Their assets are system assets of their own, so they can
    stay in flash. The $flags map container names to their flags.
  */
  add-combined-assets system-assets/Map --entries/Map --flags/Map? -> none:
    if combined.is-empty: return
    description := []
    combined.do --keys: | name/string |
      entries.get "+$name" --if-present=:
        system-assets["combined-assets-$description.size"] = it
      description.add {
        "flags": (flags and flags.get name) or 0,
        "id": ids[name].to-byte-array,
      }
    system-assets["combined"] = tison.encode description

/**
Compiles the system program of the $envelope with the programs in the
  given $sources combined with it, and returns the snapshot.
*/
compile-system-with-programs sources/Map --envelope/Envelope --ui/cli.Ui -> ByteArray:
  tmp-dir := directory.mkdtemp "/tmp/toit-firmware-programs-"
  try:
    output := "$tmp-dir/system.snapshot"
    compile-system-program sources --envelope=envelope --tmp-dir=tmp-dir --ui=ui ["-w", output]
    return read-compiled-snapshot output --envelope=envelope --ui=ui
  finally:
    directory.rmdir --recursive tmp-dir

/**
Compiles the system program of the $envelope with the programs in the given
  $sources combined with it, using the given $output-arguments, like
  '-w <path>'.

The $sources map container names to source archives. They are unpacked
  into a directory of their own, so they don't clash, and their package
  caches are moved along with them.
*/
compile-system-program sources/Map
    --envelope/Envelope
    --tmp-dir/string
    --ui/cli.Ui
    output-arguments/List -> none:
  arguments := ["-O2"]
  // Each program only uses the package caches below its own root.
  cache-paths := []
  // The names of the containers come from the envelope, so they must not be
  // used in paths.
  index := 0
  sources.do --values: | archive/ByteArray |
    root := "$tmp-dir/sources/$(index++)"
    unpacked := unpack-source-archive archive --root=root
    // The sources are shown with the paths they had when they were installed.
    arguments.add-all ["--combine-root", root, "--combine", "$root$unpacked["entry"]"]
    unpacked["package-cache-paths"].do: cache-paths.add "$root$it"
  arguments.add-all output-arguments
  arguments.add (system-source-path --is-host=envelope.is-host --ui=ui)
  run-compiler arguments
      --package-cache-paths=cache-paths
      --error="Compiling the system program failed."
      --ui=ui

/** Reads the snapshot at the given $path, and checks that it fits the $envelope. */
read-compiled-snapshot path/string --envelope/Envelope --ui/cli.Ui -> ByteArray:
  snapshot := file.read-contents path
  bundle := SnapshotBundle SYSTEM-CONTAINER-NAME snapshot
  if bundle.sdk-version != envelope.sdk-version:
    ui.abort "The SDK has version $bundle.sdk-version, but the envelope is for $envelope.sdk-version. Combining containers and native code need the SDK of the envelope."
  return snapshot

/**
Checks that the system program of the ESP32 $envelope is the one in the SDK.

Combining containers and compiling to native code compile the system program
  of the SDK again, so they would replace other system programs. The
  envelope's system program is compiled with 'toit compile --snapshot -O2',
  so compiling the one in the SDK the same way gives the same snapshot.
*/
check-system-program envelope/Envelope --ui/cli.Ui -> none:
  system := envelope.entries.get SYSTEM-CONTAINER-NAME
  is-snapshot := false
  catch: is-snapshot = system != null and SnapshotBundle.is-bundle-content system
  if not is-snapshot:
    ui.abort "The envelope has no system program to compile again."
  tmp-dir := directory.mkdtemp "/tmp/toit-firmware-system-"
  try:
    output := "$tmp-dir/system.snapshot"
    exit-code := pipe.run-program [
      toit-path, "compile", "--snapshot", "-O2", "-o", output,
      system-source-path --is-host=false --ui=ui,
    ]
    if exit-code != 0: ui.abort "Compiling the system program of the SDK failed."
    // This also checks that the envelope is for this version of the SDK.
    compiled := read-compiled-snapshot output --envelope=envelope --ui=ui
    expected := (SnapshotBundle SYSTEM-CONTAINER-NAME compiled).uuid
    if (SnapshotBundle SYSTEM-CONTAINER-NAME system).uuid != expected:
      ui.abort "The envelope has a system program of its own. Only envelopes with the system program of the SDK can combine containers or be compiled to native code."
  finally:
    directory.rmdir --recursive tmp-dir

/**
Saves the $snapshot where 'toit decode' looks for snapshots, so it can decode
  the stack traces of the programs in it.

The snapshots of containers that are installed from source, and of the system
  program that containers are combined with, don't exist anywhere else.
*/
save-snapshot-for-decoding snapshot/ByteArray --ui/cli.Ui -> none:
  state-home := xdg.state-home
  if not state-home: return
  dir := fs.join state-home "toit" "snapshots"
  path := fs.join dir "$((SnapshotBundle SYSTEM-CONTAINER-NAME snapshot).uuid).snapshot"
  exception := catch:
    directory.mkdir --recursive dir
    file.write-contents snapshot --path=path
  if exception:
    ui.emit --warning "Couldn't save the snapshot for decoding stack traces ($exception)."
  else:
    ui.emit --verbose "Saved the snapshot for decoding stack traces: $path"
