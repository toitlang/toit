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
import host.file
import host.os
import host.pipe
import system
import system show platform

EXECUTABLE-EXTENSION ::= platform == system.PLATFORM-WINDOWS ? ".exe" : ""

/**
Finds the 'lib/toit' folder of the SDK.

The firmware tool is in the 'bin' folder of the SDK, which is next to it.
*/
find-sdk-lib -> string:
  if sdk-lib := os.env.get "TOIT_SDK_LIB": return sdk-lib
  program-path := system.program-path
  if platform == system.PLATFORM-WINDOWS: program-path = program-path.replace --all "\\" "/"
  segments := program-path.split "/"
  bin := segments[..segments.size - 1].join "/"
  return "$bin/../lib/toit"

/** The path of the 'toit' executable of the SDK. */
toit-path -> string:
  return "$find-sdk-lib/../../bin/toit$EXECUTABLE-EXTENSION"

/** The path of the compiler of the SDK. */
compiler-path -> string:
  return "$find-sdk-lib/bin/toit.compile$EXECUTABLE-EXTENSION"

/**
Runs the compiler of the SDK with the given $arguments.

The compiler finds the packages in the given $package-cache-paths, or in the
  usual places if there are none.
*/
run-compiler arguments/List --package-cache-paths/List=[] --error/string --ui/cli.Ui -> none:
  separator := platform == system.PLATFORM-WINDOWS ? ";" : ":"
  environment := package-cache-paths.is-empty
      ? null
      : { "TOIT_PACKAGE_CACHE_PATHS": package-cache-paths.join separator }
  exit-code := pipe.run-program --environment=environment [compiler-path] + arguments
  if exit-code != 0: ui.abort error

/**
The path of the source of the system program for ESP32 envelopes, or for host
  envelopes if $is-host is true. Host envelopes run it with the 'run-image'
  executable.
*/
system-source-path --is-host/bool --ui/cli.Ui -> string:
  extension := is-host ? "host/run-image.toit" : "esp32/boot.toit"
  path := "$find-sdk-lib/system-sources/system/extensions/$extension"
  if not file.is-file path:
    ui.abort "The SDK doesn't have the sources of the system program ($path)."
  return path
