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
import host.directory
import host.file
import host.os
import host.pipe
import io
import system
import system show platform
import tar
import zlib

import .combine
import .native-recipe
import .sdk
import .sources

/**
The native support is an entry in the envelope that has what it takes to link
  native firmware: the libraries, and a recipe with the commands. It is a tar
  file, which is gzipped in ESP32 envelopes.
*/
AR-ENTRY-NATIVE-SUPPORT ::= "\$native-support"

NATIVE-SUPPORT-VERSION ::= 3

// The most native programs that firmware can have, with the system program.
// See MAX_REGISTERED_PROGRAMS in src/native.cc.
MAX-NATIVE-PROGRAMS_ ::= 32

KIND-HOST_ ::= "host"

/** The binary and the ELF file of native ESP32 firmware. */
class NativeEsp32Firmware:
  bin/ByteArray
  elf/ByteArray
  constructor --.bin --.elf:

/**
Builds native ESP32 firmware for the $envelope from the $plan, for the
  given $chip.

The generated code is linked with the native support of the envelope. The
  snapshots of the programs that are native code are replaced in the
  envelope, but only in memory.

The compiler is esp-clang from the ESP-IDF tools, a clang++ in the PATH that
  can compile for RISC-V, version 15 or later of the GCC of ESP-IDF, or the one
  that TOIT_CXX gives. The linker is
  the one of the RISC-V toolchain of ESP-IDF, or the one that
  TOIT_NATIVE_LINKER gives.
*/
build-native-esp32-firmware envelope/Envelope plan/ContainerPlan -> NativeEsp32Firmware
    --chip/string
    --esptool/List?
    --ui/cli.Ui:
  support := envelope.entries.get AR-ENTRY-NATIVE-SUPPORT
  if not support:
    ui.abort "The envelope doesn't have native support. ESP32-C3 and ESP32-C6 envelopes get it when they are built with 'ESP32_NATIVE_SUPPORT=1'."
  recipe := read-native-support-recipe support --ui=ui
  check-native-support recipe --envelope=envelope --chip=chip --ui=ui
  // Find the tools before doing any of the work.
  cxx := find-riscv-compiler_ --ui=ui
  linker := find-riscv-linker_ --version=recipe["toolchain"] --ui=ui
  compile-flags := recipe["compile"]
  if not is-clang_ cxx: compile-flags = without-clang-flags compile-flags
  if not esptool:
    ui.abort "Native firmware needs esptool. Install it, or set ESPTOOL_PATH."

  return with-native-support_ support --ui=ui: | support-dir/string tmp-dir/string |
    elf := "$tmp-dir/firmware.elf"
    bin := "$tmp-dir/firmware.bin"
    objects := compile-native-code_ envelope plan
        --compiler=[cxx] + compile-flags
        --tmp-dir=tmp-dir
        --ui=ui

    link := link-arguments_ recipe objects --plan=plan --support-dir=support-dir --output=elf
    // The link command is long, so it is passed in a response file.
    response := "$tmp-dir/link.rsp"
    file.write-contents --path=response
        (link.map: quote-response-argument_ it).join "\n"
    run-tool_ [linker, "@$response"] --ui=ui

    elf2image := recipe["elf2image"].map: | argument/string |
      substitute_ argument { "{elf}": elf, "{output}": bin }
    run-tool_ esptool + elf2image --ui=ui
    NativeEsp32Firmware --bin=(file.read-contents bin) --elf=(file.read-contents elf)

/**
Builds the native 'run-image' executable for the host $envelope from the
  $plan.

The snapshots of the programs that are native code are replaced in the
  envelope, but only in memory, and the system program gets one. Their images
  are in the startup images, like the images of other containers, and the
  executable runs the system image from there.

The generated code is compiled with clang++ for the target of the native
  support, or with the compiler that TOIT_CXX gives. Native support
  for another architecture links with the sysroot that TOIT_SYSROOT gives.
*/
build-native-host-firmware envelope/Envelope plan/ContainerPlan --ui/cli.Ui -> ByteArray:
  support := envelope.entries.get AR-ENTRY-NATIVE-SUPPORT
  if not support:
    ui.abort "The envelope doesn't have native support. Add it with 'toit tool firmware native-support add'."
  recipe := read-native-support-recipe support --ui=ui
  check-native-support recipe --envelope=envelope --chip=null --ui=ui
  compiler := [os.env.get "TOIT_CXX" or "clang++"] + recipe["target-flags"]
  link-flags := []
  if sysroot-name := recipe.get "sysroot":
    sysroot := os.env.get "TOIT_SYSROOT"
    if not sysroot:
      ui.abort """
          Native firmware for $recipe["target"] needs the sysroot it was built with.
          Download $((recipe.get "sysroot-url") or sysroot-name), unpack it, and set TOIT_SYSROOT to its folder."""
    compiler.add "--sysroot=$sysroot"
    link-flags.add "-fuse-ld=lld"

  return with-native-support_ support --ui=ui: | support-dir/string tmp-dir/string |
    objects := compile-native-code_ envelope plan
        --compiler=compiler + recipe["compile"] + ["-O2"]
        --tmp-dir=tmp-dir
        --ui=ui
    executable := "$tmp-dir/run-image"
    link := link-arguments_ recipe objects --plan=plan --support-dir=support-dir --output=executable
    run-tool_ compiler + link-flags + ["-o", executable] + link --ui=ui
    file.read-contents executable

/**
Compiles the system program of the $envelope and the programs in the $plan to
  native code with the given C++ $compiler command, and returns the paths of
  the object files.

The code is the code of firmware, which has the images of the programs
  elsewhere. Their snapshots replace the ones in the envelope, because their
  images have the headers of the methods instead of the bytecodes.
*/
compile-native-code_ envelope/Envelope plan/ContainerPlan --compiler/List --tmp-dir/string --ui/cli.Ui -> List:
  if plan.separate.size + 1 > MAX-NATIVE-PROGRAMS_:
    ui.abort """
        Native firmware can have at most $(MAX-NATIVE-PROGRAMS_ - 1) containers that are compiled on their own, but there are $plan.separate.size.
        Use --combine to combine them with the system program."""
  objects := []
  system := compile-to-object_ SYSTEM-CONTAINER-NAME envelope --id="system" --compiler=compiler --tmp-dir=tmp-dir --ui=ui:
    | arguments/List |
      // The system program mostly waits for things, so on its own it only
      // has to be small.
      if plan.combined.is-empty: arguments.add "--native-cold"
      compile-system-program plan.combined --envelope=envelope --tmp-dir=tmp-dir --ui=ui arguments
  objects.add system

  index := 0
  plan.separate.do: | name/string archive/ByteArray |
    id := "container-$(index++)"
    object := compile-to-object_ name envelope --id=id --compiler=compiler --tmp-dir=tmp-dir --ui=ui:
      | arguments/List |
        root := "$tmp-dir/separate/$id"
        unpacked := unpack-source-archive archive --root=root
        // The sources are shown with the paths they had when they were installed.
        run-compiler ["-O2", "--source-root", root] + arguments + ["$root$unpacked["entry"]"]
            --package-cache-paths=(unpacked["package-cache-paths"].map: "$root$it")
            --error="Compiling container '$name' to native code failed."
            --ui=ui
    objects.add object
    save-snapshot-for-decoding envelope.entries[name] --ui=ui
  return objects

/**
Compiles the container with the given $name to an object file, and returns
  its path.

Calls the $generate block with the compiler arguments that generate the C++
  code and the snapshot of the container.

The files are named after the $id. The name comes from the envelope, so it
  must not be used in paths.
*/
compile-to-object_ name/string envelope/Envelope --id/string --compiler/List --tmp-dir/string --ui/cli.Ui [generate] -> string:
  source := "$tmp-dir/$(id).cc"
  snapshot := "$tmp-dir/$(id).snapshot"
  object := "$tmp-dir/$(id).o"
  generate.call ["--native-firmware", snapshot, "-o", source]
  envelope.entries[name] = read-compiled-snapshot snapshot --envelope=envelope --ui=ui
  run-tool_ compiler + ["-c", source, "-o", object] --ui=ui
  return object

/**
Returns the arguments of the link command in the $recipe of native support
  that is unpacked in $support-dir, with the given $objects of the generated
  code. The firmware is linked with the bytecode loop, or with the stub that
  replaces it if the $plan has no interpreter.
*/
link-arguments_ recipe/Map objects/List -> List
    --plan/ContainerPlan
    --support-dir/string
    --output/string:
  bytecodes := recipe["bytecodes"]
  link := []
  recipe["link"].do: | argument/string |
    if not plan.has-interpreter and argument == bytecodes["library"]: argument = bytecodes["stub"]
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

run-tool_ arguments/List --ui/cli.Ui -> none:
  exit-code := null
  exception := catch: exit-code = pipe.run-program arguments
  if exception: ui.abort "Building native firmware failed. Couldn't run $(arguments[0]): $exception"
  if exit-code != 0: ui.abort "Building native firmware failed: $(arguments[0])"

find-riscv-compiler_ --ui/cli.Ui -> string:
  if path := os.env.get "TOIT_CXX": return path
  if path := find-idf-tool_ "esp-clang" "clang++": return path
  // Other builds of clang work too, if they can compile for RISC-V.
  catch:
    if (pipe.backticks "clang++" "--print-targets").contains "riscv32": return "clang++"
  // The code is larger than with clang.
  if path := find-idf-tool_ "riscv32-esp-elf" NATIVE-LINKER:
    if is-new-gcc_ path: return path
  if is-new-gcc_ NATIVE-LINKER: return NATIVE-LINKER
  ui.abort """
      Native firmware needs a clang++ that can compile for RISC-V, or GCC 15 or later from ESP-IDF.
      Install LLVM, or run 'idf_tools.py install esp-clang' from ESP-IDF, or set TOIT_CXX."""
  unreachable

/** Whether the $compiler is a GCC that guarantees tail calls. */
is-new-gcc_ compiler/string -> bool:
  catch:
    version := (pipe.backticks compiler "-dumpversion").trim
    return (int.parse (version.split ".").first) >= 15
  return false

/**
Whether the $compiler is a clang.

If it can't run, we find out when we compile with it.
*/
is-clang_ compiler/string -> bool:
  catch: return (pipe.backticks compiler "--version").contains "clang"
  return true

/**
Finds the linker of the RISC-V toolchain with the given $version.

The firmware is linked with the C and C++ libraries of the toolchain, so it must
  be the one that the libraries in the native support were built with.
*/
find-riscv-linker_ --version/string --ui/cli.Ui -> string:
  if path := os.env.get "TOIT_NATIVE_LINKER": return path
  if path := find-idf-tool_ "riscv32-esp-elf" NATIVE-LINKER --version=version: return path
  catch:
    output := pipe.backticks NATIVE-LINKER "--version"
    // The output has the version in parentheses, like '(crosstool-NG esp-14.2.0_20241119)'.
    if output.contains "($(version))" or output.contains " $(version))": return NATIVE-LINKER
  ui.abort """
      Native firmware for this envelope needs version $version of the RISC-V toolchain of ESP-IDF.
      Run 'idf_tools.py install riscv32-esp-elf@$version' from ESP-IDF, or set TOIT_NATIVE_LINKER."""
  unreachable

/**
Finds the $executable of the $tool that is installed with ESP-IDF's
  'idf_tools.py', or returns null if there is none.

Finds the given $version, or the newest one if it is null.
*/
find-idf-tool_ tool/string executable/string --version/string?=null -> string?:
  tools := os.env.get "IDF_TOOLS_PATH"
  if not tools:
    home := os.env.get (platform == system.PLATFORM-WINDOWS ? "USERPROFILE" : "HOME")
    if not home: return null
    tools = "$home/.espressif"
  versions-dir := "$tools/tools/$tool"
  if not file.is-directory versions-dir: return null
  path-for := : | name/string | "$versions-dir/$name/$tool/bin/$executable$EXECUTABLE-EXTENSION"
  if version:
    path := path-for.call version
    return file.is-file path ? path : null
  versions := (directory-entries_ versions-dir).filter: file.is-file (path-for.call it)
  if versions.is-empty: return null
  versions.sort --in-place: | a/string b/string | compare-tool-versions a b
  return path-for.call versions.last

/**
Compares the names of tool versions of ESP-IDF, like 'esp-14.2.0_20241119' and
  'esp-2022r1-11.2.0'.

The older names start with the year of the release, so they come first.
*/
compare-tool-versions a/string b/string -> int:
  numbers := : | name/string |
    result := []
    in-number := false
    name.do: | c/int? |
      if c and '0' <= c <= '9':
        if not in-number: result.add 0
        result[result.size - 1] = result.last * 10 + c - '0'
        in-number = true
      else:
        in-number = false
    is-old := not result.is-empty and 2000 <= result.first < 3000
    [is-old ? 0 : 1] + result
  a-numbers/List := numbers.call a
  b-numbers/List := numbers.call b
  for i := 0; i < a-numbers.size and i < b-numbers.size; i++:
    result := a-numbers[i].compare-to b-numbers[i]
    if result != 0: return result
  return a-numbers.size.compare-to b-numbers.size

directory-entries_ path/string -> List:
  result := []
  stream := directory.DirectoryStream path
  try:
    while name := stream.next: result.add name
  finally:
    stream.close
  return result

/**
Unpacks the native $support, and calls the $block with the folder it is in
  and with a folder for temporary files. Both are gone afterwards.
*/
with-native-support_ support/ByteArray --ui/cli.Ui [block]:
  tmp-dir := directory.mkdtemp "/tmp/toit-firmware-native-"
  try:
    support-dir := "$tmp-dir/native-support"
    directory.mkdir support-dir
    exception := catch:
      read-native-support_ support: tar.extract --reader=it --directory=support-dir
    if exception: ui.abort "The native support of the envelope is damaged ($exception)."
    // The tools must not read the recipe, so all other files can be checked.
    file.delete "$support-dir/recipe.json"
    check-support-files_ support-dir --ui=ui
    return block.call support-dir tmp-dir
  finally:
    directory.rmdir --recursive tmp-dir

/** Checks that the native $support can be unpacked and only has files for the linker. */
check-native-support-files support/ByteArray --ui/cli.Ui -> none:
  with-native-support_ support --ui=ui: null

/** Checks the files that the linker reads. See $check-native-file. */
check-support-files_ folder/string --ui/cli.Ui -> none:
  (directory-entries_ folder).do: | name/string |
    path := "$folder/$name"
    if file.is-directory path:
      check-support-files_ path --ui=ui
    else:
      is-macos := platform == system.PLATFORM-MACOS
      check-native-file name (file.read-contents path) --allow-universal=is-macos: | message/string |
        ui.abort "The native support of the envelope isn't valid: $message."

/** Returns the recipe of the native $support. */
read-native-support-recipe support/ByteArray --ui/cli.Ui -> Map:
  exception := catch:
    read-native-support_ support: | reader/io.Reader |
      (tar.Reader reader).do: | header/tar.Header content/ByteArray |
        if header.name == "recipe.json": return json.decode content
  ui.abort "The native support is damaged ($(exception or "it has no recipe"))."
  unreachable

/** Calls the $block with a reader for the tar file of the native $support. */
read-native-support_ support/ByteArray [block] -> none:
  is-gzipped := support.size >= 2 and support[0] == 0x1f and support[1] == 0x8b
  if not is-gzipped:
    block.call (io.Reader support)
    return
  decoder := zlib.GzipDecoder
  // The block doesn't have to read everything, and the writer must not wait
  // for it forever.
  writer := task::
    try:
      decoder.out.write support
    finally:
      decoder.out.close
  try:
    block.call decoder.in
  finally:
    decoder.in.close
    writer.cancel

/**
Checks that native support with the given $recipe fits the $envelope.

The $chip is the chip of an ESP32 envelope.
*/
check-native-support recipe/Map --envelope/Envelope --chip/string? --ui/cli.Ui -> none:
  if recipe["version"] != NATIVE-SUPPORT-VERSION:
    ui.abort "The native support has version $recipe["version"], but $NATIVE-SUPPORT-VERSION is supported."
  if recipe["sdk-version"] != envelope.sdk-version:
    ui.abort "The native support is for $recipe["sdk-version"], but the envelope is for $envelope.sdk-version."
  // The envelope can come from anywhere, and must not run code on this machine.
  check-native-recipe recipe --is-host=envelope.is-host: | message/string |
    ui.abort "The native support of the envelope isn't valid: $message."
  if envelope.is-host:
    if (recipe.get "kind") != KIND-HOST_ or recipe["word-size"] != envelope.word-size:
      ui.abort "The native support isn't for this host envelope."
  else if recipe["chip"] != chip:
    ui.abort "The native support is for $recipe["chip"], but the envelope is for $chip."

// The toitlang/sysroots release that host envelopes for other architectures
// are built with. See SYSROOT_URL in the Makefile.
SYSROOTS-VERSION_ ::= "v1.6.0"

/**
Packs the native support of a host envelope from the $native-directory of the
  SDK that built it.

The native support has the libraries of the native runtime and a recipe with
  the flags from the SDK's native.flags. Its firmware is linked with the
  main function of 'run-image' instead of the one of native executables, and
  with the bytecode loop instead of the stub, so it can also run containers
  that aren't native code.
*/
pack-host-native-support native-directory/string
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
  link.add "-fno-lto"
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
    "kind": KIND-HOST_,
    "word-size": envelope.word-size,
    "target": target,
    "target-flags": target-flags,
    "compile": compile,
    "link": ["{native}"] + link,
    "bytecodes": { "library": library, "stub": stub },
  }
  if sysroot:
    recipe["sysroot"] = sysroot
    recipe["sysroot-url"] = "$SYSROOTS-URL$SYSROOTS-VERSION_/sysroot-$(sysroot).tar.gz"

  // A plain tar. The envelope is compressed as a whole when it is published.
  buffer := io.Buffer
  writer := tar.Writer buffer
  // The recipe comes first, so it can be read without the rest.
  writer.add "recipe.json" (json.encode recipe)
  lib-directory := "$native-directory/lib"
  names := (directory-entries_ lib-directory).filter: it.ends-with ".a"
  names.sort --in-place
  names.do: | name/string |
    writer.add "lib/$name" (file.read-contents "$lib-directory/$name")
  writer.close
  return buffer.bytes
