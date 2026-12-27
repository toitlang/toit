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

/**
Checks the recipes for native firmware.

The native support of an envelope has a recipe with the arguments for the
  compiler, the linker, and esptool. Envelopes can come from anywhere, and
  these tools can run code that an argument gives them, like the plugins and
  the specs files of compilers. Extracting firmware must not run code from the
  envelope, so only arguments that are known to be harmless are allowed.

If a build of the SDK needs a new argument, it must be added here. Adding
  native support to an envelope does the check too, so it fails early.
*/

/** Where the sysroots of host envelopes for other architectures come from. */
SYSROOTS-URL ::= "https://github.com/toitlang/sysroots/releases/download/"

/** The only linker that recipes can use. */
NATIVE-LINKER ::= "riscv32-esp-elf-g++"

COMPILE-FLAGS_ ::= {
  "-O0", "-O1", "-O2", "-O3", "-Os", "-Oz",
  "-fdata-sections",
  "-ffreestanding",
  "-ffunction-sections",
  "-fno-asynchronous-unwind-tables",
  "-fno-exceptions",
  "-fno-rtti",
  "-fno-unwind-tables",
  "-marm",
  "-msoft-float",
  "-w",
}

// Flags that are followed by a plain value, without a space.
COMPILE-PREFIXES_ ::= [
  "--target=", "-Wno-", "-mabi=", "-march=", "-mcpu=", "-mfloat-abi=", "-mfpu=", "-mtune=", "-std=",
]

// '-Xclang' passes any argument on to the compiler, so the whole sequence
// has to match.
FORCED-ATOMICS_ ::= ["-Xclang", "-target-feature", "-Xclang", "+forced-atomics"]

LINK-FLAGS_ ::= {
  "{native}",
  "--specs=nosys.specs",
  "-fno-lto",
  "-fno-rtti",
  "-nostartfiles",
  "-pthread",
  "-s",
  "-static",
  "-static-libgcc",
  "-static-libstdc++",
  "-Wl,--as-needed",
  "-Wl,--end-group",
  "-Wl,--gc-sections",
  "-Wl,--no-warn-rwx-segments",
  "-Wl,--no-whole-archive",
  "-Wl,--start-group",
  "-Wl,--warn-common",
  "-Wl,--whole-archive",
  "-Wl,-S",
  "-Wl,-dead_strip",
  "-Wl,-dead_strip_dylibs",
  "-Wl,-no_compact_unwind",
  "-Wl,-x",
}

LINK-PREFIXES_ ::= [
  "-Wl,--undefined=", "-Wl,--wrap=", "-l", "-mabi=", "-march=", "-mcpu=", "-mtune=",
]

ELF2IMAGE-OPTIONS_ ::= {
  "--elf-sha256-offset",
  "--flash-freq",
  "--flash-mmu-page-size",
  "--flash-mode",
  "--flash-size",
  "--flash_freq",
  "--flash_mode",
  "--flash_size",
  "--max-rev-full",
  "--min-rev",
  "--min-rev-full",
}

/**
Checks that the given $recipe only has arguments that are allowed.

Calls $on-error with a message if it doesn't. The block must not return.
*/
check-native-recipe recipe/Map --is-host/bool [on-error] -> none:
  if is-host:
    check-target-flags_ recipe["target-flags"] on-error
    // Users are asked to download the sysroot.
    if url := recipe.get "sysroot-url":
      if not url.starts-with SYSROOTS-URL or not is-plain-path_ url[SYSROOTS-URL.size..]:
        on-error.call "unknown sysroot '$url'"
  else:
    if recipe["linker"] != NATIVE-LINKER: on-error.call "unknown linker '$recipe["linker"]'"
    check-elf2image_ recipe["elf2image"] on-error
    // The code in the archives of the native support must not be compiled by
    // the linker, because it could have options for the compiler.
    if not recipe["link"].contains "-fno-lto": on-error.call "missing linker argument '-fno-lto'"
  check-compile-flags_ recipe["compile"] on-error
  check-link-flags_ recipe["link"] on-error
  ["library", "stub"].do: | key/string |
    path := recipe["bytecodes"][key]
    if not is-support-path_ path: on-error.call "invalid library '$path'"

check-target-flags_ flags/List [on-error] -> none:
  i := 0
  while i < flags.size:
    flag/string := flags[i++]
    if flag == "-arch":
      if i < flags.size and is-plain_ flags[i++]: continue
    else if has-plain-value_ flag ["--target="]:
      continue
    on-error.call "target argument '$flag' isn't allowed"

check-compile-flags_ flags/List [on-error] -> none:
  i := 0
  while i < flags.size:
    flag/string := flags[i]
    if flag == "-Xclang":
      end := i + FORCED-ATOMICS_.size
      if end <= flags.size and flags[i..end] == FORCED-ATOMICS_:
        i = end
        continue
    else if COMPILE-FLAGS_.contains flag or has-plain-value_ flag COMPILE-PREFIXES_:
      i++
      continue
    on-error.call "compiler argument '$flag' isn't allowed"

check-link-flags_ flags/List [on-error] -> none:
  i := 0
  while i < flags.size:
    flag/string := flags[i++]
    if LINK-FLAGS_.contains flag or has-plain-value_ flag LINK-PREFIXES_: continue
    if is-support-path_ flag: continue
    if flag.starts-with "-L" and is-support-path_ flag[2..]: continue
    if flag.starts-with "-Wl,--defsym=":
      definition := flag["-Wl,--defsym=".size..].split "="
      if definition.size == 2 and (definition.every: is-plain_ it): continue
    else if i < flags.size:
      value/string := flags[i]
      is-valid := false
      if flag == "-o": is-valid = value == "{output}"
      else if flag == "-u" or flag == "-framework": is-valid = is-plain_ value
      else if flag == "-T": is-valid = value.ends-with ".ld" and (is-plain_ value or is-support-path_ value)
      if is-valid:
        i++
        continue
    on-error.call "linker argument '$flag' isn't allowed"

check-elf2image_ arguments/List [on-error] -> none:
  // Without this, esptool could do something else, like erasing a device.
  if arguments.size < 3 or arguments[0] != "--chip" or not is-plain_ arguments[1] or arguments[2] != "elf2image":
    on-error.call "esptool must be used for 'elf2image'"
  i := 3
  while i < arguments.size:
    argument/string := arguments[i++]
    if argument == "{elf}": continue
    if i < arguments.size:
      value/string := arguments[i++]
      if argument == "-o" and value == "{output}": continue
      if ELF2IMAGE-OPTIONS_.contains argument and is-plain_ value: continue
    on-error.call "esptool argument '$argument' isn't allowed"

has-plain-value_ argument/string prefixes/List -> bool:
  return prefixes.any: | prefix/string |
    argument.starts-with prefix and is-plain_ argument[prefix.size..]

/**
Whether the $value is a simple name or number.

It can't be a path or an option, and it can't have a comma, which would start
  another argument of the linker.
*/
is-plain_ value/string -> bool:
  if value == "" or value[0] == '-': return false
  value.do: | c/int? |
    if not c: continue.do  // Part of a multi-byte character, which was rejected already.
    if 'a' <= c <= 'z' or 'A' <= c <= 'Z' or '0' <= c <= '9': continue.do
    if c != '_' and c != '-' and c != '+' and c != '.': return false
  return true

/** Whether the $path is in the folder that the native support is unpacked to. */
is-support-path_ path/string -> bool:
  prefix := "{support}/"
  return path.starts-with prefix and is-plain-path_ path[prefix.size..]

is-plain-path_ path/string -> bool:
  return (path.split "/").every: | segment/string |
    is-plain_ segment and segment != "." and segment != ".."
