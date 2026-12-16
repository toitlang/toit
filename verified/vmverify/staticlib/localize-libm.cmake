# Copyright (C) 2026 Toit contributors.
#
# This library is free software; you can redistribute it and/or
# modify it under the terms of the GNU Lesser General Public
# License as published by the Free Software Foundation; version
# 2.1 only.
#
# This library is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
# Lesser General Public License for more details.
#
# The license can be found in the file `LICENSE` in the top level
# directory of this repository.

# Copies the device library (libtoit_rust.a) with the C math functions of
# Rust's compiler_builtins (sin, pow, fmod, floor, ...: weak definitions,
# a port of musl's libm) made local, so that the firmware links newlib's
# libm for them, as without the core.
#
# Without this the linker takes compiler_builtins' weak definitions, since
# the Rust archive comes before libm: the C++ primitives (math.pow, sin,
# the float formatting) then ran Rust's versions, which were 5.7 KB larger
# on the classic ESP32 (fmod alone 2.5 KB plus a 2.6 KB 128-bit division)
# and can differ from newlib in the last bit. The Rust code's own calls
# (floor, ceil, trunc, sqrt, fmod) are undefined references in the core's
# object and resolve to libm. The memory and soft-float helpers stay: the
# ROM's (memcpy, __adddf3, ...) win over them anyway.
#
# With -DLOOP_IN_IRAM=ON (Kconfig TOIT_VERIFIED_CORE_LOOP_IN_IRAM) it also
# renames the sections of the core's run loop (`step::run_loop`: its code
# and, on Xtensa, its literals to .iram1.*, its jump table to .dram1.*), so
# that ESP-IDF's linker script places them in IRAM and DRAM, as
# CONFIG_TOIT_INTERPRETER_IN_IRAM does for the C++ interpreter. On the
# hardware the loop running from flash thrashes the flash cache: on the
# classic ESP32 the json benchmark took 1.84 s from flash and 0.48 s from
# IRAM (format 1 / C++: 0.36 s); docs/format2-migration.md, "Devices:
# hardware results".
#
# Usage: cmake -DNM=... -DOBJCOPY=... [-DOBJDUMP=... -DLOOP_IN_IRAM=ON]
#              -DINPUT=in.a -DOUTPUT=out.a -P localize-libm.cmake

execute_process(
  COMMAND "${NM}" "${INPUT}"
  OUTPUT_VARIABLE nm_output
  ERROR_QUIET
  RESULT_VARIABLE nm_result)
if (NOT nm_result EQUAL 0)
  message(FATAL_ERROR "${NM} ${INPUT} failed")
endif()
string(REPLACE "\n" ";" nm_lines "${nm_output}")
set(symbols)
foreach (line IN LISTS nm_lines)
  # Weak definitions with a C name that is not a compiler helper (__*) or a
  # memory function.
  if (line MATCHES " W ([a-z][a-z0-9_]*)$")
    set(name "${CMAKE_MATCH_1}")
    if (NOT name MATCHES "^(memcmp|memcpy|memmove|memset|bcmp|strlen)$")
      list(APPEND symbols "${name}")
    endif()
  endif()
endforeach()
list(REMOVE_DUPLICATES symbols)
set(args)
foreach (name IN LISTS symbols)
  list(APPEND args "--localize-symbol=${name}")
endforeach()
if (LOOP_IN_IRAM)
  execute_process(
    COMMAND "${OBJDUMP}" -h "${INPUT}"
    OUTPUT_VARIABLE objdump_output
    ERROR_QUIET
    RESULT_VARIABLE objdump_result)
  if (NOT objdump_result EQUAL 0)
    message(FATAL_ERROR "${OBJDUMP} -h ${INPUT} failed")
  endif()
  string(REPLACE "\n" ";" objdump_lines "${objdump_output}")
  set(loop_text_found FALSE)
  foreach (line IN LISTS objdump_lines)
    # The Rust (v0) mangled name of toit_verified_core::step::run_loop.
    if (line MATCHES " (\\.(text|literal|rodata|srodata)\\.[^ ]*18toit_verified_core4step8run_loop) ")
      set(section "${CMAKE_MATCH_1}")
      set(kind "${CMAKE_MATCH_2}")
      if (kind STREQUAL "text")
        list(APPEND args "--rename-section=${section}=.iram1.toit_run_loop")
        set(loop_text_found TRUE)
      elseif (kind STREQUAL "literal")
        list(APPEND args "--rename-section=${section}=.iram1.toit_run_loop.literal")
      else()
        list(APPEND args "--rename-section=${section}=.dram1.toit_run_loop")
      endif()
    endif()
  endforeach()
  if (NOT loop_text_found)
    message(FATAL_ERROR "LOOP_IN_IRAM: no section of step::run_loop in ${INPUT}")
  endif()
endif()
# IRAM_FUNCTIONS (Kconfig TOIT_VERIFIED_CORE_IRAM_FUNCTIONS): more functions
# of the library for IRAM, each given by the end of its mangled name: a C
# name (toit_v2_run) or the v0-mangled path inside the crate (for
# toit_verified_core::rhash::op_hash_find_v: 5rhash14op_hash_find_v; the
# spec crate's functions the core calls likewise, e.g.
# toit_spec::v2::image::x_layout: 2v25image8x_layout). The
# hot paths outside the loop on the boards: docs/format2-migration.md,
# "Devices: hardware results".
if (IRAM_FUNCTIONS)
  if (NOT objdump_lines)
    execute_process(
      COMMAND "${OBJDUMP}" -h "${INPUT}"
      OUTPUT_VARIABLE objdump_output
      ERROR_QUIET
      RESULT_VARIABLE objdump_result)
    if (NOT objdump_result EQUAL 0)
      message(FATAL_ERROR "${OBJDUMP} -h ${INPUT} failed")
    endif()
    string(REPLACE "\n" ";" objdump_lines "${objdump_output}")
  endif()
  string(REPLACE "," ";" iram_functions "${IRAM_FUNCTIONS}")
  foreach (function IN LISTS iram_functions)
    set(found FALSE)
    foreach (line IN LISTS objdump_lines)
      if (line MATCHES " (\\.(text|literal|rodata|srodata)\\.([^ ]*(18toit_verified_core|9toit_spec))?${function}) ")
        set(section "${CMAKE_MATCH_1}")
        set(kind "${CMAKE_MATCH_2}")
        if (kind STREQUAL "text")
          list(APPEND args "--rename-section=${section}=.iram1.toit_core.${function}")
          set(found TRUE)
        elseif (kind STREQUAL "literal")
          list(APPEND args "--rename-section=${section}=.iram1.toit_core.${function}.literal")
        else()
          list(APPEND args "--rename-section=${section}=.dram1.toit_core.${function}")
        endif()
      endif()
    endforeach()
    if (NOT found)
      # A renamed function only loses its placement (a warning, so that
      # changes inside the core do not break the device build).
      message(WARNING "IRAM_FUNCTIONS: no section for ${function} in ${INPUT}")
    endif()
  endforeach()
endif()
# EXPERIMENTAL measurement builds only (Kconfig
# TOIT_SANDBOX_RUST_GC_EXPERIMENT_IRAM, verified/gc/DEVICE-GEN.md stage 6):
# -DGC_IRAM_FUNCTIONS=<list> moves functions of the proved collector
# (crate toit_gc) to IRAM, with their literals: each comma-separated entry
# is a regular expression, either for a C name of the crate (an entry that
# starts with toit_gc_, matched as the whole section name after .text.:
# toit_gc_collect_minor, toit_gc_[a-z_]+) or for the v0-mangled path in the
# crate (an entry that starts with a digit, matched after the crate's name:
# 6itrace8trace_ip; [0-9][A-Za-z0-9_]* takes every out-of-line function of
# the crate). Empty (every other build): nothing changes here.
if (GC_IRAM_FUNCTIONS)
  if (NOT objdump_lines)
    execute_process(
      COMMAND "${OBJDUMP}" -h "${INPUT}"
      OUTPUT_VARIABLE objdump_output
      ERROR_QUIET
      RESULT_VARIABLE objdump_result)
    if (NOT objdump_result EQUAL 0)
      message(FATAL_ERROR "${OBJDUMP} -h ${INPUT} failed")
    endif()
    string(REPLACE "\n" ";" objdump_lines "${objdump_output}")
  endif()
  string(REPLACE "," ";" gc_functions "${GC_IRAM_FUNCTIONS}")
  set(gc_renamed)
  foreach (function IN LISTS gc_functions)
    if (function MATCHES "^toit_gc_")
      set(pattern "${function}")
    elseif (function MATCHES "^[0-9]")
      set(pattern "[^ ]*7toit_gc${function}")
    else()
      message(FATAL_ERROR "GC_IRAM_FUNCTIONS: '${function}' starts neither with toit_gc_ nor with a digit")
    endif()
    set(found FALSE)
    foreach (line IN LISTS objdump_lines)
      if (line MATCHES " (\\.(text|literal)\\.(${pattern})) ")
        set(section "${CMAKE_MATCH_1}")
        set(kind "${CMAKE_MATCH_2}")
        set(name "${CMAKE_MATCH_3}")
        list(FIND gc_renamed "${section}" seen)
        if (seen GREATER -1)
          continue()
        endif()
        list(APPEND gc_renamed "${section}")
        if (kind STREQUAL "text")
          list(APPEND args "--rename-section=${section}=.iram1.toit_gc.${name}")
          set(found TRUE)
        else()
          list(APPEND args "--rename-section=${section}=.iram1.toit_gc.${name}.literal")
        endif()
      endif()
    endforeach()
    if (NOT found)
      message(WARNING "GC_IRAM_FUNCTIONS: no section for ${function} in ${INPUT}")
    endif()
  endforeach()
endif()
execute_process(
  COMMAND "${OBJCOPY}" ${args} "${INPUT}" "${OUTPUT}.tmp"
  RESULT_VARIABLE objcopy_result)
if (NOT objcopy_result EQUAL 0)
  message(FATAL_ERROR "${OBJCOPY} failed on ${INPUT}")
endif()
file(RENAME "${OUTPUT}.tmp" "${OUTPUT}")
