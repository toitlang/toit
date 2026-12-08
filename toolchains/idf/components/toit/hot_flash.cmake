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

# The hot flash code (Kconfig TOIT_PIN_HOT_FLASH_CODE): the linker script
# and the entry list that hot_flash_check.sh checks the link against, both
# generated from hot_flash_functions.txt. Used by this component's
# CMakeLists.txt and, in script mode, by the self-test of
# hot_flash_check.sh.
#
# The list: one section-name glob per line (the part after ".text."), '#'
# starts a comment. "f1:" / "f2:" restrict a line to firmware whose programs
# are format 1 / format 2 (the hot C++ helpers differ: format 2 has the
# verified core's, format 1 the C++ interpreter's), "f2v:" to format-2
# firmware with the install-time verifier (Kconfig TOIT_SANDBOX). "f2g:"
# lines name the proved collector's hot functions for firmware that
# collects every process with it (Kconfig TOIT_SANDBOX_RUST_GC_PIN): they
# go into a second output section after the first one (with their own
# literals, which ld puts at the start of their section), so that the
# first section's functions keep their addresses.
#
# A glob may be prefixed with '?' (after the tag): the entry is optional,
# hot_flash_check.sh does not fail the build when it places nothing (a
# function that exists only in some firmware configurations). The '?' is
# not part of the glob.
#
# toit_hot_flash_generate(LIST FORMAT SANDBOX GC_PIN OVERRIDE LD_OUT ENTRIES_OUT)
#   LIST: hot_flash_functions.txt. FORMAT: 1 or 2. SANDBOX, GC_PIN: booleans
#   (Kconfig TOIT_SANDBOX, TOIT_SANDBOX_RUST_GC_PIN). OVERRIDE: the
#   comma-separated list of Kconfig TOIT_HOT_FLASH_FUNCTIONS (non-empty:
#   used instead of the lines of LIST for the first section). Writes the
#   linker script LD_OUT and the entry list ENTRIES_OUT, one line per entry
#   in the order of the script's statements: "SECTION GROUP OPTIONAL GLOB"
#   (OPTIONAL is 1 for '?' entries; the group is "hot" for the first
#   section and "gc" for the second).
function(toit_hot_flash_generate list format sandbox gc_pin override ld_out entries_out)
  file(STRINGS "${list}" lines)
  set(hot "")
  set(hot_opt "")
  set(gc "")
  set(gc_opt "")
  if (NOT "${override}" STREQUAL "")
    string(REPLACE "," ";" ovr "${override}")
    foreach (f IN LISTS ovr)
      list(APPEND hot "${f}")
    endforeach()
  endif()
  foreach (line IN LISTS lines)
    string(REGEX REPLACE "#.*" "" line "${line}")
    string(STRIP "${line}" line)
    set(is_gc FALSE)
    if (line MATCHES "^f2g:(.*)$")
      if (NOT (format STREQUAL "2" AND gc_pin))
        continue()
      endif()
      set(is_gc TRUE)
      string(STRIP "${CMAKE_MATCH_1}" line)
    elseif (line MATCHES "^f([12])(v?):(.*)$")
      if (NOT CMAKE_MATCH_1 STREQUAL "${format}")
        continue()
      endif()
      if (CMAKE_MATCH_2 STREQUAL "v" AND NOT sandbox)
        continue()
      endif()
      set(line "${CMAKE_MATCH_3}")
      string(STRIP "${line}" line)
    endif()
    if (line STREQUAL "")
      continue()
    endif()
    if (is_gc)
      list(APPEND gc "${line}")
    elseif ("${override}" STREQUAL "")
      list(APPEND hot "${line}")
    endif()
  endforeach()

  set(entries_text "")
  set(hot_body "")
  set(gc_body "")
  foreach (kind IN ITEMS hot gc)
    set(body "")
    foreach (f IN LISTS ${kind})
      string(STRIP "${f}" f)
      set(optional 0)
      if (f MATCHES "^\\?(.*)$")
        set(optional 1)
        string(STRIP "${CMAKE_MATCH_1}" f)
      endif()
      if (f STREQUAL "")
        continue()
      endif()
      # A C++ constructor or destructor (C1/C2, D0/D1/D2) emitted in a
      # comdat group has its literals in the group's section (C5/D5).
      # A literal left behind in .flash.text fails the link ("l32r:
      # literal placed after use"): remove such an entry.
      set(lit "")
      if (f MATCHES "[CD][0-2]E")
        string(REGEX REPLACE "([CD])[0-2]E" "\\15E" f5 "${f}")
        set(lit " .literal.${f5}")
      endif()
      string(APPEND body "    *(.literal.${f} .literal.${f}.* .literal.${f}$*${lit})\n    *(.text.${f} .text.${f}.* .text.${f}$*)\n")
      if (kind STREQUAL "hot")
        string(APPEND entries_text "toit_hot hot ${optional} ${f}\n")
      else()
        string(APPEND entries_text "toit_hot_gc gc ${optional} ${f}\n")
      endif()
    endforeach()
    set(${kind}_body "${body}")
  endforeach()
  # The check reads the statements of the script in the order of the entry
  # list: the first section's, then the second's.
  set(gc_section "")
  if (NOT gc_body STREQUAL "")
    set(gc_section "  .flash.toit_hot_gc :\n  {\n    _toit_hot_gc_flash_start = ABSOLUTE(.);\n${gc_body}    _toit_hot_gc_flash_end = ABSOLUTE(.);\n  } > default_code_seg\n")
  endif()
  file(CONFIGURE OUTPUT "${ld_out}" CONTENT
"/* Generated by the toit component (Kconfig TOIT_PIN_HOT_FLASH_CODE,
   TOIT_HOT_FLASH_FUNCTIONS). */
SECTIONS
{
  .flash.toit_hot :
  {
    _toit_hot_flash_start = ABSOLUTE(.);
${hot_body}    _toit_hot_flash_end = ABSOLUTE(.);
  } > default_code_seg
${gc_section}}
INSERT BEFORE .flash.text;
" @ONLY)
  file(CONFIGURE OUTPUT "${entries_out}" CONTENT "${entries_text}" @ONLY)
endfunction()

# Script mode (the self-test): cmake -DLIST=... -DFORMAT=2 -DSANDBOX=ON
#   -DGC_PIN=OFF [-DOVERRIDE=...] -DLD_OUT=... -DENTRIES_OUT=... -P hot_flash.cmake
if (CMAKE_SCRIPT_MODE_FILE STREQUAL CMAKE_CURRENT_LIST_FILE)
  if (NOT DEFINED OVERRIDE)
    set(OVERRIDE "")
  endif()
  toit_hot_flash_generate("${LIST}" "${FORMAT}" "${SANDBOX}" "${GC_PIN}" "${OVERRIDE}" "${LD_OUT}" "${ENTRIES_OUT}")
endif()
